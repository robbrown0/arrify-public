@preconcurrency import CarPlay
import ArrifyCore
import Observation
import UIKit

/// CarPlay is another view of the existing app, never another playback engine.
@MainActor final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate, CPTabBarTemplateDelegate {
    private let model: AppModel
    private weak var controller: CPInterfaceController?
    private var generation=UUID()
    private var tasks: [UUID:Task<Void,Never>] = [:]
    private var roots: [CPListTemplate] = []
    private var scope: String?
    private var reads: [ObjectIdentifier:UUID] = [:]
    private var connection=UUID()
    override init() { model=AppRuntime.model; super.init() }
    init(model: AppModel) { self.model=model; super.init() }

    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController) {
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
        generation=UUID(); reads.removeAll()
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
        generation=UUID(); reads.removeAll()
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
        }
        if CPTabBarTemplate.maximumTabCount >= roots.count {
            let tabs=CPTabBarTemplate(templates:roots); tabs.delegate=self
            setRoot(tabs,loadFirst:true)
        } else {
            // Keep every category available even on a restricted vehicle display.
            let rows=roots.map { template in
                row(template.title ?? "Library", symbol:"chevron.right") { [weak template] owner in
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
        zip(["Stations","Audiobooks","Playlists","Liked Songs"],
            ["antenna.radiowaves.left.and.right","book.closed","music.note.list","heart.fill"]).map { title,symbol in
            let template=CPListTemplate(title:title,sections:[])
            template.tabTitle=title; template.tabImage=UIImage(systemName:symbol)
            template.emptyViewTitleVariants=["Loading…"]
            return template
        }
    }
    func tabBarTemplate(_ tabBarTemplate: CPTabBarTemplate, didSelect selectedTemplate: CPTemplate) {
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
    private func render(_ rows: [CPListItem], in template: CPListTemplate, empty: String = "Nothing here yet") {
        _ = beginRead(template)
        template.emptyViewTitleVariants=[empty]
        let limit=CPListTemplate.maximumItemCount
        if rows.count>limit {
            template.emptyViewTitleVariants=["Browsing is limited by this vehicle"]
            template.updateSections([])
        } else { template.updateSections(rows.isEmpty ? [] : [CPListSection(items:rows)]) }
    }
    private func loadRoot(_ template: CPListTemplate) async {
        let token=generation
        guard roots.contains(where:{ $0 === template }), await valid(token) else { return }
        switch template.title {
        case "Stations", "Playlists":
            let read=beginRead(template)
            await model.library.refresh()
            guard await valid(token), reads[ObjectIdentifier(template)]==read else { return }
            let entries=(model.library.overview?.items ?? []).filter {
                template.title == "Stations" ? $0.kind == "channels" : $0.kind != "channels" && $0.section != "moods"
            }
            collections(entries,in:template,offset:0)
        case "Liked Songs":
            await tracks(LibrarySource(kind:"favorites",id:"liked"),in:template)
        case "Audiobooks":
            // Local downloads do not wait for a provider/network refresh.
            var rows=[row("Continue Listening",symbol:"play.circle") { await $0.localBooks(resuming:true) },
                      row("Downloaded",detail:"Available offline",symbol:"arrow.down.circle") { await $0.localBooks(resuming:false) }]
            rows.append(row("Browse Audiobooks",symbol:"books.vertical") { await $0.browseBooks() })
            render(rows,in:template)
        default: break
        }
    }
    private func collections(_ entries: [LibraryEntry], in template: CPListTemplate, offset: Int) {
        guard let count=CarPlayListPage.capacity(limit:CPListTemplate.maximumItemCount) else { render([],in:template,empty:"Browsing is limited by this vehicle"); return }
        let end=min(entries.count,offset+count)
        var rows=entries.dropFirst(offset).prefix(count).map { entry in
            row(entry.name,detail:entry.subtitle,symbol:entry.kind == "channels" ? "antenna.radiowaves.left.and.right" : "music.note.list") { owner in
                if entry.kind == "channels" { await owner.playMusic(entry.source) }
                else {
                    let list=CPListTemplate(title:entry.name,sections:[])
                    guard await owner.push(list) else { return }
                    await owner.tracks(entry.source,in:list)
                }
            }
        }
        if offset>0 { rows.append(row("Previous page",symbol:"chevron.left") { [weak template] owner in if let template { owner.collections(entries,in:template,offset:max(0,offset-count)) } }) }
        if end<entries.count { rows.append(row("Next page",symbol:"chevron.right") { [weak template] owner in if let template { owner.collections(entries,in:template,offset:end) } }) }
        if rows.isEmpty, model.library.error != nil { rows.append(row("Couldn’t load library",detail:"Tap to retry",symbol:"arrow.clockwise") { [weak template] owner in if let template { await owner.loadRoot(template) } }) }
        render(rows,in:template)
    }
    private func beginRead(_ template: CPListTemplate) -> UUID {
        if reads.count>=128 { reads.removeAll() }
        let token=UUID(); reads[ObjectIdentifier(template)]=token; return token
    }
    private func tracks(_ source: LibrarySource, in template: CPListTemplate, offset: Int = 0, revision: String? = nil, history: [Int] = []) async {
        let token=generation, read=beginRead(template)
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
    private func trackPage(_ page: LibraryDetail, source: LibrarySource, in template: CPListTemplate, start: Int, offset: Int, history: [Int]) {
        guard let count=CarPlayListPage.capacity(limit:CPListTemplate.maximumItemCount,actions:2) else { render([],in:template,empty:"Browsing is limited by this vehicle"); return }
        var rows=[row("Play",symbol:"play.fill") { await $0.playMusic(source) },
                  row("Shuffle",symbol:"shuffle") { await $0.playMusic(source,shuffle:true) }]
        rows += page.items.dropFirst(start).prefix(count).map { track in
            row(track.title,detail:track.artist) { await $0.playMusic(source,track:track.id) }
        }
        if start>0 { rows.append(row("Previous songs",symbol:"chevron.left") { [weak template] owner in
            guard let template else { return }; owner.trackPage(page,source:source,in:template,start:max(0,start-count),offset:offset,history:history)
        }) } else if let previous=history.last { rows.append(row("Previous page",symbol:"chevron.left") { [weak template] owner in
            if let template { await owner.tracks(source,in:template,offset:previous,revision:page.revision,history:Array(history.dropLast())) }
        }) }
        if start+count<page.items.count { rows.append(row("More songs",symbol:"chevron.right") { [weak template] owner in
            guard let template else { return }; owner.trackPage(page,source:source,in:template,start:start+count,offset:offset,history:history)
        }) } else if let next=page.nextOffset { rows.append(row("Next page",symbol:"chevron.right") { [weak template] owner in if let template { await owner.tracks(source,in:template,offset:next,revision:page.revision,history:Array((history+[offset]).suffix(128))) } }) }
        render(rows,in:template,empty:"No saved songs")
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
    private func browseBooks(in existing: CPListTemplate? = nil, page: Int = 0) async {
        let list=existing ?? CPListTemplate(title:"Audiobooks",sections:[]), token=generation
        if existing == nil, !(await push(list)) { return }
        let read=beginRead(list)
        do {
            let result=try await model.api.audiobookLibrary(page:page)
            guard await valid(token), reads[ObjectIdentifier(list)]==read else { return }
            if let next=result.nextPage, next<=page { throw APIError.invalidResponse }
            bookPage(result.items,in:list,offset:0,nextPage:result.nextPage,serverPage:page)
        } catch {
            guard await valid(token), reads[ObjectIdentifier(list)]==read else { return }
            render([row("Couldn’t load audiobooks",detail:"Tap to retry; downloaded books remain available",symbol:"arrow.clockwise") { [weak list] owner in if let list { await owner.browseBooks(in:list,page:page) } }],in:list)
        }
    }
    private func bookPage(_ books: [Audiobook], in list: CPListTemplate, offset: Int, nextPage: Int? = nil, serverPage: Int? = nil) {
        guard let count=CarPlayListPage.capacity(limit:CPListTemplate.maximumItemCount) else { render([],in:list,empty:"Browsing is limited by this vehicle"); return }
        var rows=books.dropFirst(offset).prefix(count).map { book in
            row(book.title,detail:book.author,symbol:model.books.downloads.complete(book.id) ? "arrow.down.circle" : "book.closed") { await $0.playBook(book) }
        }
        if offset>0 { rows.append(row("Previous books",symbol:"chevron.left") { [weak list] owner in if let list { owner.bookPage(books,in:list,offset:max(0,offset-count),nextPage:nextPage,serverPage:serverPage) } }) }
        else if let serverPage, serverPage>0 { rows.append(row("Previous page",symbol:"chevron.left") { [weak list] owner in if let list { await owner.browseBooks(in:list,page:serverPage-1) } }) }
        if offset+count<books.count { rows.append(row("More books",symbol:"chevron.right") { [weak list] owner in if let list { owner.bookPage(books,in:list,offset:offset+count,nextPage:nextPage,serverPage:serverPage) } }) }
        else if let nextPage { rows.append(row("Next page",symbol:"chevron.right") { [weak list] owner in if let list { await owner.browseBooks(in:list,page:nextPage) } }) }
        render(rows,in:list)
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
