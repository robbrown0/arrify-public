@preconcurrency import CarPlay
import ArrifyCore
import Observation
import UIKit

/// CarPlay is another view of the existing app, never another playback engine.
@MainActor final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate, CPTabBarTemplateDelegate, CPSearchTemplateDelegate {
    private let model: AppModel
    private weak var controller: CPInterfaceController?
    private var generation=UUID()
    private var tasks: [UUID:Task<Void,Never>] = [:]
    private var roots: [CPListTemplate] = []
    private var scope: String?
    private var reads: [ObjectIdentifier:UUID] = [:]
    private var connection=UUID()
    private var artworkTasks: [ObjectIdentifier:[UUID:Task<Void,Never>]] = [:]
    private var recentBooks: [Audiobook] = []
    private var searchResults: CarPlaySearchResults?
    private var presentSearchResultsWhenReady=false
    override init() { model=AppRuntime.model; super.init() }
    init(model: AppModel) { self.model=model; super.init() }

    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController) {
        model.voiceSearch.setCarPlayConnected(true)
        model.songIdentification.setCarPlayConnected(true)
        invalidate(); connection=UUID(); roots=[]; scope=nil
        controller=interfaceController
        setRoot(messageTemplate("Opening Arrify…",detail:"Restoring your account."))
        observeAccount()
        run { owner in
            await owner.model.restore()
            await owner.installRoot()
        }
    }
    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        model.voiceSearch.setCarPlayConnected(false)
        model.songIdentification.setCarPlayConnected(false)
        invalidate(); connection=UUID(); controller=nil; roots=[]; scope=nil
        Task { await AppRuntime.setCarPlayActive(false) }
        // Route loss follows the existing audio interruption/disconnection policy.
        // Do not pause, resume, take ownership or activate audio merely for a scene.
    }
    func sceneDidBecomeActive(_ scene: UIScene) {
        Task { await AppRuntime.setCarPlayActive(true) }
        run { owner in
            if owner.roots.isEmpty { await owner.model.restore(); await owner.installRoot() }
            else { await owner.refreshSelected() }
        }
    }
    func sceneWillResignActive(_ scene: UIScene) { Task { await AppRuntime.setCarPlayActive(false) } }
    private func invalidate() {
        presentSearchResultsWhenReady=false
        searchResults?.cancel(); searchResults=nil
        generation=UUID(); reads.removeAll(); recentBooks=[]
        for values in artworkTasks.values { values.values.forEach { $0.cancel() } }; artworkTasks.removeAll()
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
    }
    private func run(_ action: @escaping @MainActor (CarPlaySceneDelegate) async -> Void) {
        let id=UUID()
        tasks[id]=Task { [weak self] in
            guard let self else { return }
            await action(self)
            self.tasks[id]=nil
        }
    }
    private func observeAccount() {
        let observedConnection=connection
        withObservationTracking {
            _ = model.signedIn; _ = model.restoring
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.controller != nil, self.connection==observedConnection else { return }
                self.observeAccount()
                if !self.model.signedIn {
                    self.invalidate(); self.scope=nil; self.roots=[]
                    self.setRoot(self.messageTemplate("Sign in on your iPhone", detail:"When safely parked, open Arrify on your iPhone to connect your account."))
                } else if !self.model.restoring {
                    self.run { await $0.installRoot() }
                }
            }
        }
    }
    private func valid(_ token: UUID) async -> Bool {
        guard generation==token, controller != nil, model.signedIn, !Task.isCancelled, let expectedScope=scope else { return false }
        let current=try? await model.api.sessionScope()
        return generation==token && scope==expectedScope && current==expectedScope
            && controller != nil && model.signedIn && !Task.isCancelled
    }
    private func installRoot() async {
        guard controller != nil else { return }
        guard model.signedIn else {
            setRoot(messageTemplate("Sign in on your iPhone", detail:"When safely parked, open Arrify on your iPhone to connect your account."))
            return
        }
        let token=generation, current=try? await model.api.sessionScope()
        guard generation==token, model.signedIn, controller != nil, let current else { return }
        if scope==current, !roots.isEmpty { return }
        generation=UUID(); reads.removeAll(); recentBooks=[]
        for values in artworkTasks.values { values.values.forEach { $0.cancel() } }; artworkTasks.removeAll()
        scope=current
        roots=Self.makeTabs()
        let rootGeneration=generation
        for template in roots {
            template.leadingNavigationBarButtons=[CPBarButton(title:"Connection") { [weak self] _ in
                guard let self else { return }
                self.show("Server connection",detail:self.model.playback.serverConnection.detail)
            }]
            template.trailingNavigationBarButtons=[CPBarButton(title:"Refresh") { [weak self, weak template] _ in
                guard let self, let template else { return }
                self.run { owner in
                    guard await owner.valid(rootGeneration) else { return }
                    await owner.loadRoot(template)
                }
            }]
            if template.tabTitle == "Audiobooks" {
                template.trailingNavigationBarButtons.insert(CPBarButton(title:"Library") { [weak self] _ in
                    self?.run { await $0.browseBooks() }
                },at:0)
            }
        }
        if CPTabBarTemplate.maximumTabCount >= roots.count {
            let tabs=CPTabBarTemplate(templates:roots); tabs.delegate=self
            setRoot(tabs,loadFirst:true)
        } else {
            // Keep every category available even on a restricted vehicle display.
            let rows=roots.map { template in
                row(template.tabTitle ?? template.title ?? "Library", symbol:"chevron.right") { [weak template] owner in
                    guard let template else { return }
                    guard await owner.push(template) else { return }
                    await owner.loadRoot(template)
                }
            }
            let list=CPListTemplate(title:"Arrify",sections:[])
            render(rows,in:list); setRoot(list,loadFirst:true)
        }
    }
    static func makeTabs() -> [CPListTemplate] {
        zip(["Channels","Audiobooks","Library","Search"],
            ["antenna.radiowaves.left.and.right","book.closed","music.note.list","magnifyingglass"]).map { title,symbol in
            let template=CPListTemplate(title:title == "Audiobooks" ? "Home":title,sections:[])
            template.tabTitle=title; template.tabImage=UIImage(systemName:symbol)
            if title == "Search" {
                template.tabTitle=nil; template.tabSystemItem = .search
                template.assistantCellConfiguration=CPAssistantCellConfiguration(position:.top,visibility:.always,assistantAction:.playMedia)
            }
            template.emptyViewTitleVariants=["Loading…"]
            return template
        }
    }
    func tabBarTemplate(_ tabBarTemplate: CPTabBarTemplate, didSelect selectedTemplate: CPTemplate) {
        presentSearchResultsWhenReady=false
        searchResults?.cancel(); searchResults=nil
        guard let template=selectedTemplate as? CPListTemplate else { return }
        run { await $0.loadRoot(template) }
    }
    private func refreshSelected() async {
        if let tab=controller?.rootTemplate as? CPTabBarTemplate, let list=tab.selectedTemplate as? CPListTemplate { await loadRoot(list) }
    }
    private func row(_ title: String, detail: String? = nil, symbol: String? = nil,
                     action: @escaping @MainActor (CarPlaySceneDelegate) async -> Void) -> CPListItem {
        let item=CPListItem(text:title,detailText:detail,image:symbol.flatMap(UIImage.init(systemName:)))
        let token=generation
        item.handler={ [weak self] _, completion in
            Task { @MainActor in
                guard let self else { completion(); return }
                let id=UUID()
                self.tasks[id]=Task { @MainActor [weak self] in
                    defer { completion() }
                    guard let self else { return }
                    defer { self.tasks[id]=nil }
                    guard await self.valid(token) else { return }
                    await action(self)
                }
            }
        }
        return item
    }
    private func messageTemplate(_ title: String, detail: String) -> CPListTemplate {
        let item=CPListItem(text:title,detailText:detail); item.isEnabled=false
        return CPListTemplate(title:"Arrify",sections:[CPListSection(items:[item])])
    }
    private func show(_ title: String, detail: String) {
        guard controller != nil, controller?.presentedTemplate == nil else { return }
        let close=CPAlertAction(title:"OK",style:.default) { [weak self] _ in self?.controller?.dismissTemplate(animated:true,completion:{ _,_ in }) }
        controller?.presentTemplate(CPAlertTemplate(titleVariants:[title + "\n" + detail],actions:[close]),animated:true,completion:{ _,_ in })
    }
    private func setRoot(_ template: CPTemplate, loadFirst: Bool = false) {
        // Always supply completion: CarPlay otherwise raises an exception on a
        // rejected transition. Log only a coarse outcome, never error userInfo.
        let token=generation
        controller?.setRootTemplate(template,animated:false) { [weak self] success,_ in
            Task { @MainActor in
                guard let self, self.generation==token else { return }
                if success {
                    if loadFirst, let first=self.roots.first {
                        self.run { owner in
                            guard await owner.valid(token) else { return }
                            await owner.loadRoot(first)
                        }
                    }
                } else {
                    // Permit another attempt on the next active event; never
                    // loop or retain a failed root as an installed interface.
                    self.roots=[]; self.scope=nil
                    PlaybackDiagnostics.event("carplay-root-rejected")
                }
            }
        }
    }
    private func push(_ template: CPTemplate) async -> Bool {
        let token=generation
        guard let controller, await valid(token) else { return false }
        do {
            let displayed=try await controller.pushTemplate(template,animated:true)
            guard displayed else { return false }
            return await valid(token)
        } catch {
            if await valid(token) { show("Couldn’t open this page",detail:"Go back and try again.") }
            return false
        }
    }
    private func showNowPlaying() async {
        guard controller?.topTemplate !== CPNowPlayingTemplate.shared else { return }
        _ = await push(CPNowPlayingTemplate.shared)
    }
    @discardableResult private func render(_ rows: [any CPListTemplateItem], in template: CPListTemplate, empty: String = "Nothing here yet") -> UUID {
        let read=beginRead(template)
        template.emptyViewTitleVariants=[empty]
        let limit=CPListTemplate.maximumItemCount
        if rows.count>limit {
            template.emptyViewTitleVariants=["Browsing is limited by this vehicle"]
            template.updateSections([])
        } else { template.updateSections(rows.isEmpty ? [] : [CPListSection(items:rows)]) }
        return read
    }
    struct ArtEntry {
        let title: String
        let subtitle: String
        let path: String?
        let symbol: String
        var fallbackPath: String? = nil
        let action: @MainActor (CarPlaySceneDelegate) async -> Void
    }
    struct ArtBinding {
        let path: String?
        var fallbackPath: String? = nil
        let maximum: CGSize
        let apply: @MainActor (UIImage) -> Void
    }
    enum ArtStyle { case tiles, books }
    private static var tileCount: Int {
        if #available(iOS 26.0,*), CPMaximumNumberOfGridImages>0 { return min(4,CPMaximumNumberOfGridImages) }
        return 1
    }
    private var carScale: CGFloat { controller?.carTraitCollection.displayScale ?? 2 }
    private func select(_ action: @escaping @MainActor (CarPlaySceneDelegate) async -> Void,
                        token: UUID, completion: @escaping () -> Void) {
        let id=UUID()
        tasks[id]=Task { @MainActor [weak self] in
            defer { completion() }
            guard let self else { return }
            defer { self.tasks[id]=nil }
            guard await self.valid(token) else { return }
            await action(self)
        }
    }
    func artworkRows(_ entries: [ArtEntry], heading: String?, style: ArtStyle,
                             openAll: (@MainActor (CarPlaySceneDelegate) async -> Void)? = nil) -> (rows:[any CPListTemplateItem],bindings:[ArtBinding]) {
        var rows:[any CPListTemplateItem]=[], bindings:[ArtBinding]=[]
        let token=generation, scale=carScale
        if #available(iOS 26.0,*), CPMaximumNumberOfGridImages>0 {
            for offset in stride(from:0,to:entries.count,by:Self.tileCount) {
                let page=Array(entries.dropFirst(offset).prefix(Self.tileCount))
                let maximum=style == .books ? CPListImageRowItemRowElement.maximumImageSize:CPListImageRowItemImageGridElement.maximumImageSize
                let images=page.map { CarPlayArtwork.placeholder(symbol:$0.symbol,maximum:maximum,scale:scale) }
                let item:CPListImageRowItem
                if style == .books {
                    let elements=zip(page,images).map { CPListImageRowItemRowElement(image:$0.1,title:$0.0.title,subtitle:$0.0.subtitle) }
                    item=CPListImageRowItem(text:offset == 0 ? heading:nil,elements:elements,allowsMultipleLines:true)
                } else {
                    let elements=zip(page,images).map { CPListImageRowItemImageGridElement(image:$0.1,imageShape:.roundedRectangle,title:$0.0.title,accessorySymbolName:nil) }
                    item=CPListImageRowItem(text:offset == 0 ? heading:nil,imageGridElements:elements,allowsMultipleLines:true)
                }
                item.listImageRowHandler={ [weak self] _,index,completion in
                    guard let self, page.indices.contains(index) else { completion(); return }
                    self.select(page[index].action,token:token,completion:completion)
                }
                if let openAll, offset==0 {
                    item.handler={ [weak self] _,completion in
                        guard let self else { completion(); return }
                        self.select(openAll,token:token,completion:completion)
                    }
                }
                for (index,entry) in page.enumerated() {
                    bindings.append(ArtBinding(path:entry.path,fallbackPath:entry.fallbackPath,maximum:maximum) { [weak item] image in
                        guard let item, item.elements.indices.contains(index) else { return }
                        let elements=item.elements
                        elements[index].image=image
                        // Reassignment is Apple's documented refresh mechanism.
                        item.elements=elements
                    })
                }
                rows.append(item)
            }
        } else {
            // iOS18–25 retain readable artwork rows rather than truncating a
            // legacy horizontal image row on a narrow car display.
            for entry in entries {
                let item=row(entry.title,detail:entry.subtitle,symbol:entry.symbol,action:entry.action)
                rows.append(item)
                bindings.append(ArtBinding(path:entry.path,fallbackPath:entry.fallbackPath,maximum:CPListItem.maximumImageSize) { [weak item] image in item?.setImage(image) })
            }
        }
        return (rows,bindings)
    }
    @discardableResult private func renderArtwork(_ entries: [ArtEntry], in template: CPListTemplate,
                                                  heading: String?, style: ArtStyle, navigation: [CPListItem] = []) -> UUID {
        let built=artworkRows(entries,heading:heading,style:style)
        let read=render(built.rows + navigation,in:template)
        for binding in built.bindings { loadArtwork(binding.path,fallback:binding.fallbackPath,in:template,read:read,maximum:binding.maximum,apply:binding.apply) }
        return read
    }
    private func loadArtwork(_ path: String?, fallback: String? = nil, in template: CPListTemplate, read: UUID, maximum: CGSize,
                             apply: @escaping @MainActor (UIImage) -> Void) {
        guard path?.isEmpty == false || fallback?.isEmpty == false else { return }
        let token=generation, key=ObjectIdentifier(template), scale=carScale
        let pixels=CarPlayArtwork.pixels(maximum:maximum,scale:scale)
        let id=UUID()
        artworkTasks[key,default:[:]][id]=Task { @MainActor [weak self,weak template] in
            guard let self, let template else { return }
            defer {
                self.artworkTasks[key]?[id]=nil
                if self.artworkTasks[key]?.isEmpty == true { self.artworkTasks[key]=nil }
            }
            guard await self.valid(token), self.reads[key]==read else { return }
            // Shared store bounds memory, disk retention, and concurrent HTTP
            // transfers; account credentials remain in the existing API client.
            guard let image=await CarPlayArtwork.load(path:path,fallback:fallback,valid:{
                await self.valid(token) && self.reads[key]==read
            },fetch:{ await self.model.playback.artworkStore.image($0,pixels:pixels) }) else { return }
            guard await self.valid(token), self.reads[key]==read else { return }
            apply(CarPlayArtwork.fitted(image,maximum:maximum,scale:scale))
        }
    }
    private func bookEntries(_ books: [Audiobook]) -> [ArtEntry] {
        books.map { book in ArtEntry(title:book.title,subtitle:book.author,path:book.cover,symbol:"book.closed") { await $0.playBook(book) } }
    }
    private func bookHome(in template: CPListTemplate) async {
        let token=generation
        let ready=await model.books.restoreLocalState()
        guard await valid(token) else { return }
        guard ready else { render([row("Saved books aren’t ready",detail:"Unlock your iPhone and tap to retry",symbol:"arrow.clockwise") { [weak template] owner in if let template { await owner.bookHome(in:template) } }],in:template); return }
        let read=renderBookHome(model.books.resumeBooks,recent:recentBooks,in:template,loading:true)
        // Read-only fetches do not alter audiobook preferences or playback and
        // never block already-restored offline books from being selected.
        let api=model.api
        async let continued=try? api.continueAudiobooks()
        async let added=try? api.audiobookLibrary(sort:"added")
        let (remote,recent)=await (continued,added)
        guard await valid(token), reads[ObjectIdentifier(template)]==read else { return }
        let resumes=Self.continueListening(authoritative:remote?.map(model.books.presentation),
            local:model.books.resumeBooks,hasPendingProgress:model.books.hasPendingProgress)
            .filter { !model.books.isUpdatingReadingState($0.id) }
        if let recent { recentBooks=recent.items }
        renderBookHome(resumes,recent:recentBooks,in:template,loading:false)
    }
    static func continueListening(authoritative: [Audiobook]?, local: [Audiobook],
                                  hasPendingProgress: (String) -> Bool) -> [Audiobook] {
        // A successful empty response is authoritative. Only genuinely unsynced
        // local progress may supplement it; a failed read keeps the offline list.
        var books=(authoritative ?? local).filter { $0.readingState == .started }
        guard authoritative != nil else { return books }
        var included=Set(books.map(\.id))
        for book in local where hasPendingProgress(book.id) && book.readingState == .started {
            if included.insert(book.id).inserted { books.append(book) }
        }
        return books
    }
    @discardableResult func renderBookHome(_ resumed: [Audiobook], recent: [Audiobook], in template: CPListTemplate, loading: Bool) -> UUID {
        let limit=CPListTemplate.maximumItemCount
        guard limit>=3 else { return render([],in:template,empty:"Browsing is limited by this vehicle") }
        let modern:Bool
        if #available(iOS 26.0,*), CPMaximumNumberOfGridImages>0 { modern=true } else { modern=false }
        let preview=modern ? Self.tileCount:min(4,max(0,(limit-3)/2))
        var rows:[any CPListTemplateItem]=[], bindings:[ArtBinding]=[]
        let sections:[(String,[Audiobook],@MainActor (CarPlaySceneDelegate) async -> Void)]=[
            ("Continue Listening",resumed,{ @MainActor (owner:CarPlaySceneDelegate) async in
                let list=CPListTemplate(title:"Continue Listening",sections:[])
                guard await owner.push(list) else { return }
                owner.bookPage(resumed,in:list,offset:0)
            }),
            ("Recently Added",recent,{ @MainActor (owner:CarPlaySceneDelegate) async in await owner.browseBooks(sort:"added") })]
        for (title,books,openAll) in sections {
            let built=artworkRows(bookEntries(Array(books.prefix(preview))),heading:title,style:.books,openAll:openAll)
            if !modern {
                rows.append(row(title,symbol:"chevron.right",action:openAll))
                rows += built.rows; bindings += built.bindings
            } else if built.rows.isEmpty {
                let item=CPListItem(text:title,detailText:loading ? "Loading…":(title == "Continue Listening" ? "No books in progress":"Connect to load recent books")); item.isEnabled=false
                rows.append(item)
            } else { rows += built.rows; bindings += built.bindings }
        }
        rows.append(row("Downloaded",detail:"Available offline",symbol:"arrow.down.circle") { await $0.localBooks(resuming:false) })
        let read=render(rows,in:template)
        for binding in bindings { loadArtwork(binding.path,fallback:binding.fallbackPath,in:template,read:read,maximum:binding.maximum,apply:binding.apply) }
        return read
    }
    private func loadRoot(_ template: CPListTemplate) async {
        let token=generation
        guard roots.contains(where:{ $0 === template }), await valid(token) else { return }
        if template.tabSystemItem == .search { renderSearch(in:template); return }
        switch template.tabTitle ?? template.title {
        case "Channels": await loadCollections(in:template,channels:true)
        case "Library":
            render([
                row("Downloads",detail:"Music saved on this iPhone",symbol:"arrow.down.circle") { owner in
                    let list=CPListTemplate(title:"Downloads",sections:[])
                    guard await owner.push(list) else { return }
                    let token=owner.generation
                    await owner.model.musicDownloads.configure()
                    guard await owner.valid(token) else { return }
                    owner.downloadedCollections(in:list)
                },
                row("Liked Songs",symbol:"heart.fill") { owner in
                    let list=CPListTemplate(title:"Liked Songs",sections:[])
                    guard await owner.push(list) else { return }
                    await owner.tracks(LibrarySource(kind:"favorites",id:"liked"),in:list)
                },
                row("Playlists",symbol:"music.note.list") { owner in
                    let list=CPListTemplate(title:"Playlists",sections:[])
                    guard await owner.push(list) else { return }
                    await owner.loadCollections(in:list,channels:false)
                }
            ],in:template)
        case "Audiobooks":
            await bookHome(in:template)
        default: break
        }
    }
    private func loadCollections(in template: CPListTemplate, channels: Bool) async {
        let token=generation, read=beginRead(template)
        await model.library.refresh()
        guard await valid(token), reads[ObjectIdentifier(template)]==read else { return }
        let entries=(model.library.overview?.items ?? []).filter {
            channels ? $0.kind == "channels" : $0.kind != "channels" && $0.section != "moods"
        }
        collections(entries,in:template,offset:0)
    }
    private func renderSearch(in template: CPListTemplate) {
        // Audio apps may use the native keyboard template starting in iOS27.
        // Siri stays available in this screen on every supported iOS version.
        if #available(iOS 27.0,*) {
            render([row("Search music and audiobooks",symbol:"keyboard") { await $0.openKeyboardSearch() }],in:template)
        } else { render([],in:template,empty:"Search with Siri") }
    }
    private func openKeyboardSearch() async {
        guard #available(iOS 27.0,*) else { return }
        let template=CPSearchTemplate(); template.delegate=self
        presentSearchResultsWhenReady=false
        searchResults?.cancel(); searchResults=nil
        guard await push(template) else { return }
        let token=generation
        searchResults=CarPlaySearchResults(search:{ [weak self] query in
            guard let self else { throw CancellationError() }
            return try await SiriMediaIntentHandler(model:self.model).candidates(for:.init(query:query))
        },valid:{ [weak self,weak template] in
            guard let self, let template, self.controller?.topTemplate === template else { return false }
            return await self.valid(token)
        })
    }
    func searchTemplate(_ searchTemplate: CPSearchTemplate, updatedSearchText searchText: String,
                        completionHandler: @escaping ([CPListItem]) -> Void) {
        guard controller?.topTemplate === searchTemplate, let searchResults else { completionHandler([]); return }
        presentSearchResultsWhenReady=false
        searchResults.update(searchText) { [weak self,weak searchTemplate] items in
            completionHandler(items)
            if let searchTemplate { self?.presentSearchResultsIfRequested(searchTemplate) }
        }
    }
    func searchTemplate(_ searchTemplate: CPSearchTemplate, selectedResult item: CPListItem,
                        completionHandler: @escaping () -> Void) {
        guard controller?.topTemplate === searchTemplate,
              let content=searchResults?.selection(for:item) else { completionHandler(); return }
        select({ await $0.playSearchResult(content) },token:generation,completion:completionHandler)
    }
    func searchTemplateSearchButtonPressed(_ searchTemplate: CPSearchTemplate) {
        guard controller?.topTemplate === searchTemplate else { return }
        presentSearchResultsWhenReady=true
        presentSearchResultsIfRequested(searchTemplate)
    }
    private func presentSearchResultsIfRequested(_ template: CPSearchTemplate) {
        guard presentSearchResultsWhenReady, controller?.topTemplate === template,
              let searchResults, !searchResults.isPending else { return }
        presentSearchResultsWhenReady=false
        let rows=searchResults.items.map { item -> CPListItem in
            guard let content=searchResults.selection(for:item) else {
                let message=CPListItem(text:item.text,detailText:item.detailText); message.isEnabled=false; return message
            }
            return row(content.title,detail:content.detail) { await $0.playSearchResult(content) }
        }
        let list=CPListTemplate(title:"Search Results",sections:[])
        render(rows,in:list,empty:"No matching music or audiobooks")
        run { _ = await $0.push(list) }
    }
    private func playSearchResult(_ content: SiriContentReference) async {
        let token=generation
        do {
            // Re-resolve the selected account-bound identifier and use the
            // same ownership/cache/player path as an explicit Siri request.
            try await model.performSiri(.playNamed(content))
            guard await valid(token) else { return }
            await showNowPlaying()
        } catch {
            guard await valid(token) else { return }
            show("Couldn’t play selection",detail:(error as? SiriPlaybackError)?.errorDescription ?? "Try again, or choose another result.")
        }
    }
    func collectionEntries(_ entries: [LibraryEntry]) -> [ArtEntry] {
        entries.map { entry in
            ArtEntry(title:entry.name,subtitle:entry.subtitle,path:entry.carplayArtwork ?? entry.artwork,symbol:entry.kind == "channels" ? "antenna.radiowaves.left.and.right":"music.note.list",fallbackPath:entry.artwork) { owner in
                if entry.kind == "channels" { await owner.playMusic(entry.source) }
                else {
                    let list=CPListTemplate(title:entry.name,sections:[])
                    guard await owner.push(list) else { return }
                    await owner.tracks(entry.source,in:list)
                }
            }
        }
    }
    private func collections(_ entries: [LibraryEntry], in template: CPListTemplate, offset: Int) {
        let tiles=Self.tileCount
        guard let count=CarPlayListPage.tileCapacity(limit:CPListTemplate.maximumItemCount,imagesPerRow:tiles) else { render([],in:template,empty:"Browsing is limited by this vehicle"); return }
        let selected=Array(entries.dropFirst(offset).prefix(count)), end=min(entries.count,offset+count)
        let values=collectionEntries(selected)
        var navigation:[CPListItem]=[]
        if offset>0 { navigation.append(row("Previous page",symbol:"chevron.left") { [weak template] owner in if let template { owner.collections(entries,in:template,offset:max(0,offset-count)) } }) }
        if end<entries.count { navigation.append(row("Next page",symbol:"chevron.right") { [weak template] owner in if let template { owner.collections(entries,in:template,offset:end) } }) }
        if selected.isEmpty, model.library.error != nil { navigation.append(row("Couldn’t load library",detail:"Tap to retry",symbol:"arrow.clockwise") { [weak template] owner in if let template { await owner.loadCollections(in:template,channels:template.tabTitle == "Channels") } }) }
        renderArtwork(values,in:template,heading:template.tabTitle ?? template.title,style:.tiles,navigation:navigation)
    }
    private func beginRead(_ template: CPListTemplate) -> UUID {
        let key=ObjectIdentifier(template)
        artworkTasks.removeValue(forKey:key)?.values.forEach { $0.cancel() }
        if reads.count>=128 {
            reads.removeAll()
            for values in artworkTasks.values { values.values.forEach { $0.cancel() } }; artworkTasks.removeAll()
        }
        let token=UUID(); reads[key]=token; return token
    }
    private func tracks(_ source: LibrarySource, in template: CPListTemplate, offset: Int = 0, revision: String? = nil, history: [Int] = []) async {
        let token=generation
        await model.musicDownloads.configure()
        guard await valid(token) else { return }
        // A saved collection's bytes and song list are already on this phone.
        // Do not probe the server before opening that exact downloaded snapshot.
        if let saved=model.musicDownloads.collection(for:source), model.musicDownloads.complete(saved),
           downloadedTrackPage(saved.id,in:template) { return }
        let read=beginRead(template)
        do {
            let page=try await model.api.detail(source,offset:offset,revision:revision)
            guard await valid(token), reads[ObjectIdentifier(template)]==read else { return }
            if let next=page.nextOffset, next<=offset { throw APIError.invalidResponse }
            // API windows are 50; retain the full response and page locally when a
            // vehicle imposes a smaller row limit, without dropping occurrences.
            trackPage(page,source:source,in:template,start:0,offset:offset,history:history)
        } catch {
            guard await valid(token), reads[ObjectIdentifier(template)]==read else { return }
            render([row("Couldn’t load songs",detail:"Tap to reload this collection",symbol:"arrow.clockwise") { [weak template] owner in if let template { await owner.tracks(source,in:template) } }],in:template)
        }
    }
    func downloadedCollections(in template: CPListTemplate, offset: Int = 0) {
        let saved=model.musicDownloads.sortedCollections.filter { model.musicDownloads.readyCount($0)>0 }
        guard let count=CarPlayListPage.capacity(limit:CPListTemplate.maximumItemCount,actions:0) else {
            render([],in:template,empty:"Browsing is limited by this vehicle"); return
        }
        let selected=Array(saved.dropFirst(offset).prefix(count))
        var rows=selected.map { collection in
            let ready=model.musicDownloads.readyCount(collection)
            return row(collection.item.name,detail:"\(ready) downloaded \(ready == 1 ? "song":"songs")",symbol:"arrow.down.circle") { owner in
                let list=CPListTemplate(title:collection.item.name,sections:[])
                guard await owner.push(list) else { return }
                if !owner.downloadedTrackPage(collection.id,in:list) {
                    owner.render([],in:list,empty:"No downloaded songs are available")
                }
            }
        }
        if offset>0 { rows.append(row("Previous page",symbol:"chevron.left") { [weak template] owner in
            if let template { owner.downloadedCollections(in:template,offset:max(0,offset-count)) }
        }) }
        if offset+count<saved.count { rows.append(row("Next page",symbol:"chevron.right") { [weak template] owner in
            if let template { owner.downloadedCollections(in:template,offset:offset+count) }
        }) }
        render(rows,in:template,empty:"Download music in Arrify on your iPhone")
    }
    @discardableResult func downloadedTrackPage(_ id: String, in template: CPListTemplate, offset: Int = 0) -> Bool {
        guard let saved=model.musicDownloads.collections[id] else { return false }
        let songs=saved.songs.filter { model.musicDownloads.isReady($0) }
        guard !songs.isEmpty else { return false }
        guard let count=CarPlayListPage.capacity(limit:CPListTemplate.maximumItemCount,actions:2) else {
            render([],in:template,empty:"Browsing is limited by this vehicle"); return true
        }
        var rows=[row("Play",symbol:"play.fill") { await $0.playDownloadedMusic(id) },
                  row("Shuffle",symbol:"shuffle") { await $0.playDownloadedMusic(id,shuffle:true) }]
        let selected=Array(songs.dropFirst(offset).prefix(count))
        let songRows=selected.map { song in
            row(song.track.playbackTitle,detail:song.track.artist,symbol:"arrow.down.circle") {
                await $0.playDownloadedMusic(id,startingKey:song.key)
            }
        }
        rows += songRows
        if offset>0 { rows.append(row("Previous songs",symbol:"chevron.left") { [weak template] owner in
            if let template { owner.downloadedTrackPage(id,in:template,offset:max(0,offset-count)) }
        }) }
        if offset+count<songs.count { rows.append(row("More songs",symbol:"chevron.right") { [weak template] owner in
            if let template { owner.downloadedTrackPage(id,in:template,offset:offset+count) }
        }) }
        let read=render(rows,in:template)
        for (song,item) in zip(selected,songRows) {
            loadArtwork(song.track.artwork,in:template,read:read,maximum:CPListItem.maximumImageSize) { [weak item] image in item?.setImage(image) }
        }
        return true
    }
    private func playDownloadedMusic(_ id: String, startingKey: String? = nil, shuffle: Bool = false) async {
        let token=generation
        guard let saved=model.musicDownloads.collections[id] else {
            show("Download unavailable",detail:"Choose another downloaded collection."); return
        }
        await model.playback.playDownloaded(saved,startingKey:startingKey,shuffled:shuffle)
        guard await valid(token) else { return }
        if let message=model.playback.message { show("Playback needs attention",detail:message) }
        else { await showNowPlaying() }
    }
    private func trackPage(_ page: LibraryDetail, source: LibrarySource, in template: CPListTemplate, start: Int, offset: Int, history: [Int]) {
        guard let count=CarPlayListPage.capacity(limit:CPListTemplate.maximumItemCount,actions:2) else { render([],in:template,empty:"Browsing is limited by this vehicle"); return }
        var rows=[row("Play",symbol:"play.fill") { await $0.playMusic(source) },
                  row("Shuffle",symbol:"shuffle") { await $0.playMusic(source,shuffle:true) }]
        let selected=Array(page.items.dropFirst(start).prefix(count))
        let trackRows=selected.map { track in
            row(track.playbackTitle,detail:track.artist,symbol:"music.note") { await $0.playMusic(source,track:track.id) }
        }
        rows += trackRows
        if start>0 { rows.append(row("Previous songs",symbol:"chevron.left") { [weak template] owner in
            guard let template else { return }; owner.trackPage(page,source:source,in:template,start:max(0,start-count),offset:offset,history:history)
        }) } else if let previous=history.last { rows.append(row("Previous page",symbol:"chevron.left") { [weak template] owner in
            if let template { await owner.tracks(source,in:template,offset:previous,revision:page.revision,history:Array(history.dropLast())) }
        }) }
        if start+count<page.items.count { rows.append(row("More songs",symbol:"chevron.right") { [weak template] owner in
            guard let template else { return }; owner.trackPage(page,source:source,in:template,start:start+count,offset:offset,history:history)
        }) } else if let next=page.nextOffset { rows.append(row("Next page",symbol:"chevron.right") { [weak template] owner in if let template { await owner.tracks(source,in:template,offset:next,revision:page.revision,history:Array((history+[offset]).suffix(128))) } }) }
        let read=render(rows,in:template,empty:"No saved songs")
        for (track,item) in zip(selected,trackRows) {
            loadArtwork(track.artwork,in:template,read:read,maximum:CPListItem.maximumImageSize) { [weak item] image in item?.setImage(image) }
        }
    }
    private func playMusic(_ source: LibrarySource, track: Int? = nil, shuffle: Bool = false) async {
        let token=generation
        await model.playback.play(source:source,trackId:track,shuffle:shuffle)
        guard await valid(token) else { return }
        if model.playback.needsTakeover {
            show("Playing on another device",detail:"When safely parked, use Play Here in Arrify on your iPhone to transfer playback.")
        } else if let message=model.playback.message { show("Playback needs attention",detail:message) }
        else { await showNowPlaying() }
    }
    private func localBooks(resuming: Bool) async {
        let token=generation
        let ready=await model.books.restoreLocalState()
        guard await valid(token) else { return }
        guard ready else { show("Saved books aren’t ready",detail:"Try again after unlocking your iPhone."); return }
        let values=resuming ? model.books.resumeBooks : model.books.downloads.records.values
            .filter { model.books.downloads.complete($0.book.id) }.map { model.books.presentation($0.book) }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        let list=CPListTemplate(title:resuming ? "Continue Listening" : "Downloaded",sections:[])
        guard await push(list) else { return }
        bookPage(values,in:list,offset:0)
    }
    private func browseBooks(in existing: CPListTemplate? = nil, page: Int = 0, sort: String = "title") async {
        let list=existing ?? CPListTemplate(title:sort == "added" ? "Recently Added":"Library",sections:[]), token=generation
        if existing == nil, !(await push(list)) { return }
        let read=beginRead(list)
        do {
            let result=try await model.api.audiobookLibrary(page:page,sort:sort)
            guard await valid(token), reads[ObjectIdentifier(list)]==read else { return }
            if let next=result.nextPage, next<=page { throw APIError.invalidResponse }
            bookPage(result.items,in:list,offset:0,nextPage:result.nextPage,serverPage:page,sort:sort)
        } catch {
            guard await valid(token), reads[ObjectIdentifier(list)]==read else { return }
            render([row("Couldn’t load audiobooks",detail:"Tap to retry; downloaded books remain available",symbol:"arrow.clockwise") { [weak list] owner in if let list { await owner.browseBooks(in:list,page:page,sort:sort) } }],in:list)
        }
    }
    private func bookPage(_ books: [Audiobook], in list: CPListTemplate, offset: Int, nextPage: Int? = nil, serverPage: Int? = nil, sort: String = "title") {
        guard let count=CarPlayListPage.capacity(limit:CPListTemplate.maximumItemCount) else { render([],in:list,empty:"Browsing is limited by this vehicle"); return }
        let selected=Array(books.dropFirst(offset).prefix(count))
        let bookRows=selected.map { book in
            row(book.title,detail:book.author,symbol:model.books.downloads.complete(book.id) ? "arrow.down.circle" : "book.closed") { await $0.playBook(book) }
        }
        var rows=bookRows
        if offset>0 { rows.append(row("Previous books",symbol:"chevron.left") { [weak list] owner in if let list { owner.bookPage(books,in:list,offset:max(0,offset-count),nextPage:nextPage,serverPage:serverPage,sort:sort) } }) }
        else if let serverPage, serverPage>0 { rows.append(row("Previous page",symbol:"chevron.left") { [weak list] owner in if let list { await owner.browseBooks(in:list,page:serverPage-1,sort:sort) } }) }
        if offset+count<books.count { rows.append(row("More books",symbol:"chevron.right") { [weak list] owner in if let list { owner.bookPage(books,in:list,offset:offset+count,nextPage:nextPage,serverPage:serverPage,sort:sort) } }) }
        else if let nextPage { rows.append(row("Next page",symbol:"chevron.right") { [weak list] owner in if let list { await owner.browseBooks(in:list,page:nextPage,sort:sort) } }) }
        let read=render(rows,in:list)
        for (book,item) in zip(selected,bookRows) {
            loadArtwork(book.cover,in:list,read:read,maximum:CPListItem.maximumImageSize) { [weak item] image in item?.setImage(image) }
        }
    }
    private func playBook(_ book: Audiobook) async {
        let token=generation
        let ready=await model.books.restoreLocalState()
        guard await valid(token) else { return }
        guard ready else { show("Saved progress isn’t ready",detail:"Try again after unlocking your iPhone."); return }
        if model.books.isCurrentBook(book.id) { model.books.resume() }
        else { model.books.play(book) }
        let deadline=Date().addingTimeInterval(25)
        while model.books.preparing, Date()<deadline, await valid(token) {
            do { try await Task.sleep(for:.milliseconds(100)) } catch { return }
        }
        guard await valid(token), model.books.book?.id == book.id else { return }
        if let message=model.books.message { show("Audiobook needs attention",detail:message) }
        else if model.books.active { await showNowPlaying() }
        else { show("Audiobook is opening",detail:"Check Now Playing in a moment. Playback has not been restarted.") }
    }
}

/// Typeahead is read-only. Complete superseded callbacks immediately, ignore
/// late responses and retain only selectable results for the current account.
@MainActor final class CarPlaySearchResults {
    typealias Completion = ([CPListItem]) -> Void
    private struct Request { let id: UUID; let complete: Completion }
    private let search: @MainActor (String) async throws -> [SiriContentReference]
    private let valid: @MainActor () async -> Bool
    private let debounce: @MainActor () async throws -> Void
    private var request: Request?
    private var task: Task<Void,Never>?
    private var references: [String:SiriContentReference] = [:]
    private(set) var items: [CPListItem] = []
    var isPending: Bool { request != nil }
    init(search: @escaping @MainActor (String) async throws -> [SiriContentReference],
         valid: @escaping @MainActor () async -> Bool,
         debounce: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for:.milliseconds(300)) }) {
        self.search=search; self.valid=valid; self.debounce=debounce
    }
    func selection(for item: CPListItem) -> SiriContentReference? {
        guard let token=item.userInfo as? String else { return nil }
        return references[token]
    }
    func cancel() {
        let previous=request; request=nil
        task?.cancel(); task=nil; items=[]; references=[:]
        previous?.complete([])
    }
    func update(_ input: String, completion: @escaping Completion) {
        let previous=request, previousTask=task, token=UUID()
        request=Request(id:token,complete:completion); task=nil; items=[]; references=[:]
        previousTask?.cancel(); previous?.complete([])
        // A completion may itself trigger a newer query or disconnect.
        guard request?.id == token else { return }
        let query=String(input.trimmingCharacters(in:.whitespacesAndNewlines).prefix(160))
        guard query.count>=2 else { finish([],token:token); return }
        task=Task { [weak self] in
            guard let self else { return }
            do {
                try await self.debounce()
                guard await self.current(token) else { self.finish([],token:token); return }
                let values=try await self.search(query)
                guard await self.current(token) else { self.finish([],token:token); return }
                let limit=min(6,max(0,CPListTemplate.maximumItemCount))
                let rows=Array(values.prefix(limit)).map { reference in
                    let item=CPListItem(text:reference.title,detailText:reference.detail)
                    let selection=UUID().uuidString
                    item.userInfo=selection; self.references[selection]=reference
                    return item
                }
                self.finish(rows,token:token)
            } catch {
                guard await self.current(token) else { self.finish([],token:token); return }
                let row=CPListItem(text:"Couldn’t search",detailText:"Try again in a moment."); row.isEnabled=false
                self.finish([row],token:token)
            }
        }
    }
    private func current(_ token: UUID) async -> Bool {
        guard request?.id == token, !Task.isCancelled else { return false }
        let allowed=await valid()
        return allowed && request?.id == token && !Task.isCancelled
    }
    private func finish(_ rows: [CPListItem], token: UUID) {
        guard let pending=request, pending.id == token else { return }
        request=nil; task=nil; items=rows
        if rows.isEmpty { references=[:] }
        pending.complete(rows)
    }
}
