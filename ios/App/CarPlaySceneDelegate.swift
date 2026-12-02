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
    override init() { model=AppRuntime.model; super.init() }
    init(model: AppModel) { self.model=model; super.init() }

    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController) {
        controller=interfaceController
        interfaceController.setRootTemplate(messageTemplate("Opening Arrify…",detail:"Restoring your account."),animated:false,completion:nil)
        observeAccount()
        run { owner in
            await owner.model.restore()
            await owner.installRoot()
        }
    }
    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        invalidate(); controller=nil; roots=[]; scope=nil
        Task { await AppRuntime.setCarPlayActive(false) }
        // Route loss follows the existing audio interruption/disconnection policy.
        // Do not pause, resume, take ownership or activate audio merely for a scene.
    }
    func sceneDidBecomeActive(_ scene: UIScene) {
        Task { await AppRuntime.setCarPlayActive(true) }
        if !roots.isEmpty { run { await $0.refreshSelected() } }
    }
    func sceneWillResignActive(_ scene: UIScene) { Task { await AppRuntime.setCarPlayActive(false) } }
    private func invalidate() {
        generation=UUID()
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
        withObservationTracking {
            _ = model.signedIn; _ = model.restoring
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.controller != nil else { return }
                self.observeAccount()
                if !self.model.signedIn {
                    self.invalidate(); self.scope=nil; self.roots=[]
                    self.controller?.setRootTemplate(self.messageTemplate("Sign in on your iPhone", detail:"Open Arrify on your iPhone to connect your account."), animated:false, completion:nil)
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
            controller?.setRootTemplate(messageTemplate("Sign in on your iPhone", detail:"Open Arrify on your iPhone to connect your account."), animated:false, completion:nil)
            return
        }
        let token=generation, current=try? await model.api.sessionScope()
        guard generation==token, model.signedIn, controller != nil, let current else { return }
        if scope==current, !roots.isEmpty { return }
        generation=UUID()
        scope=current
        roots=Self.makeTabs()
        for template in roots {
            template.trailingNavigationBarButtons=[CPBarButton(title:"Refresh") { [weak self, weak template] _ in
                guard let self, let template else { return }
                self.run { await $0.loadRoot(template) }
            }]
        }
        if CPTabBarTemplate.maximumTabCount >= roots.count {
            let tabs=CPTabBarTemplate(templates:roots); tabs.delegate=self
            controller?.setRootTemplate(tabs,animated:false,completion:nil)
        } else {
            // Keep every category available even on a restricted vehicle display.
            let rows=roots.map { template in
                row(template.title ?? "Library", symbol:"chevron.right") { owner in
                    owner.controller?.pushTemplate(template,animated:true,completion:nil)
                    await owner.loadRoot(template)
                }
            }
            controller?.setRootTemplate(CPListTemplate(title:"Arrify",sections:[CPListSection(items:rows)]),animated:false,completion:nil)
        }
        if let first=roots.first { await loadRoot(first) }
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
                self.run { owner in
                    defer { completion() }
                    guard await owner.valid(token) else { return }
                    await action(owner)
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
        let close=CPAlertAction(title:"OK",style:.default) { [weak self] _ in self?.controller?.dismissTemplate(animated:true,completion:nil) }
        controller?.presentTemplate(CPAlertTemplate(titleVariants:[title + "\n" + detail],actions:[close]),animated:true,completion:nil)
    }
    private func showNowPlaying() {
        guard controller?.topTemplate !== CPNowPlayingTemplate.shared else { return }
        controller?.pushTemplate(CPNowPlayingTemplate.shared,animated:true,completion:nil)
    }
    private func render(_ rows: [CPListItem], in template: CPListTemplate, empty: String = "Nothing here yet") {
        template.emptyViewTitleVariants=[empty]
        template.updateSections(rows.isEmpty ? [] : [CPListSection(items:Array(rows.prefix(CPListTemplate.maximumItemCount)))])
    }
    private func loadRoot(_ template: CPListTemplate) async {
        let token=generation
        guard await valid(token) else { return }
        switch template.title {
        case "Stations", "Playlists":
            await model.library.refresh()
            guard await valid(token) else { return }
            let entries=(model.library.overview?.items ?? []).filter {
                template.title == "Stations" ? $0.kind == "channels" : $0.kind != "channels" && $0.section != "moods"
            }
            collections(entries,in:template,offset:0)
        case "Liked Songs":
            await tracks(LibrarySource(kind:"favorites",id:"liked"),in:template)
        case "Audiobooks":
            await model.books.refresh()
            guard await valid(token) else { return }
            var rows=[row("Continue Listening",symbol:"play.circle") { await $0.localBooks(resuming:true) },
                      row("Downloaded",detail:"Available offline",symbol:"arrow.down.circle") { await $0.localBooks(resuming:false) }]
            if model.books.visible { rows.append(row("Browse Audiobooks",symbol:"books.vertical") { await $0.browseBooks() }) }
            render(rows,in:template)
        default: break
        }
    }
    private func collections(_ entries: [LibraryEntry], in template: CPListTemplate, offset: Int) {
        let count=max(1,min(40,CPListTemplate.maximumItemCount-2)), end=min(entries.count,offset+count)
        var rows=entries.dropFirst(offset).prefix(count).map { entry in
            row(entry.name,detail:entry.subtitle,symbol:entry.kind == "channels" ? "antenna.radiowaves.left.and.right" : "music.note.list") { owner in
                if entry.kind == "channels" { await owner.playMusic(entry.source) }
                else {
                    let list=CPListTemplate(title:entry.name,sections:[])
                    owner.controller?.pushTemplate(list,animated:true,completion:nil)
                    await owner.tracks(entry.source,in:list)
                }
            }
        }
        if offset>0 { rows.append(row("Previous page",symbol:"chevron.left") { $0.collections(entries,in:template,offset:max(0,offset-count)) }) }
        if end<entries.count { rows.append(row("Next page",symbol:"chevron.right") { $0.collections(entries,in:template,offset:end) }) }
        if rows.isEmpty, model.library.error != nil { rows.append(row("Couldn’t load library",detail:"Tap to retry",symbol:"arrow.clockwise") { await $0.loadRoot(template) }) }
        render(rows,in:template)
    }
    private func tracks(_ source: LibrarySource, in template: CPListTemplate, offset: Int = 0, revision: String? = nil) async {
        let token=generation
        do {
            let page=try await model.api.detail(source,offset:offset,revision:revision)
            guard await valid(token) else { return }
            var rows=[row("Play",symbol:"play.fill") { await $0.playMusic(source) },
                      row("Shuffle",symbol:"shuffle") { await $0.playMusic(source,shuffle:true) }]
            // API windows are 50; retain the full response and page locally when a
            // vehicle imposes a smaller row limit, without dropping occurrences.
            trackPage(page,source:source,in:template,start:0,actions:&rows)
        } catch {
            guard await valid(token) else { return }
            render([row("Couldn’t load songs",detail:"Tap to reload this collection",symbol:"arrow.clockwise") { await $0.tracks(source,in:template) }],in:template)
        }
    }
    private func trackPage(_ page: LibraryDetail, source: LibrarySource, in template: CPListTemplate, start: Int, actions: inout [CPListItem]) {
        let count=max(1,min(40,CPListTemplate.maximumItemCount-4))
        var rows=actions
        rows += page.items.dropFirst(start).prefix(count).map { track in
            row(track.title,detail:track.artist) { await $0.playMusic(source,track:track.id) }
        }
        if start>0 { rows.append(row("Previous songs",symbol:"chevron.left") { owner in
            var header: [CPListItem]=[]; owner.trackPage(page,source:source,in:template,start:max(0,start-count),actions:&header)
        }) }
        if start+count<page.items.count { rows.append(row("More songs",symbol:"chevron.right") { owner in
            var header: [CPListItem]=[]; owner.trackPage(page,source:source,in:template,start:start+count,actions:&header)
        }) } else if let next=page.nextOffset { rows.append(row("Next page",symbol:"chevron.right") { await $0.tracks(source,in:template,offset:next,revision:page.revision) }) }
        render(rows,in:template,empty:"No saved songs")
    }
    private func playMusic(_ source: LibrarySource, track: Int? = nil, shuffle: Bool = false) async {
        await model.playback.play(source:source,trackId:track,shuffle:shuffle)
        guard model.signedIn, controller != nil, !Task.isCancelled else { return }
        if model.playback.needsTakeover {
            show("Playing on another device",detail:"Use Play Here in Arrify on your iPhone to transfer playback before selecting music here.")
        } else if let message=model.playback.message { show("Playback needs attention",detail:message) }
        else { showNowPlaying() }
    }
    private func localBooks(resuming: Bool) async {
        let values=resuming ? model.books.resumeBooks : model.books.downloads.records.values
            .filter { model.books.downloads.complete($0.book.id) }.map { model.books.presentation($0.book) }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        let list=CPListTemplate(title:resuming ? "Continue Listening" : "Downloaded",sections:[])
        controller?.pushTemplate(list,animated:true,completion:nil)
        bookPage(values,in:list,offset:0)
    }
    private func browseBooks(in existing: CPListTemplate? = nil, page: Int = 0) async {
        let list=existing ?? CPListTemplate(title:"Audiobooks",sections:[]), token=generation
        if existing == nil { controller?.pushTemplate(list,animated:true,completion:nil) }
        do {
            let result=try await model.api.audiobookLibrary(page:page)
            guard await valid(token) else { return }
            bookPage(result.items,in:list,offset:0,nextPage:result.nextPage)
        } catch {
            guard await valid(token) else { return }
            render([row("Couldn’t load audiobooks",detail:"Tap to retry; downloaded books remain available",symbol:"arrow.clockwise") { await $0.browseBooks(in:list,page:page) }],in:list)
        }
    }
    private func bookPage(_ books: [Audiobook], in list: CPListTemplate, offset: Int, nextPage: Int? = nil) {
        let count=max(1,min(40,CPListTemplate.maximumItemCount-2))
        var rows=books.dropFirst(offset).prefix(count).map { book in
            row(book.title,detail:book.author,symbol:model.books.downloads.complete(book.id) ? "arrow.down.circle" : "book.closed") { await $0.playBook(book) }
        }
        if offset>0 { rows.append(row("Previous books",symbol:"chevron.left") { $0.bookPage(books,in:list,offset:max(0,offset-count),nextPage:nextPage) }) }
        if offset+count<books.count { rows.append(row("More books",symbol:"chevron.right") { $0.bookPage(books,in:list,offset:offset+count,nextPage:nextPage) }) }
        else if let nextPage { rows.append(row("Next page",symbol:"chevron.right") { await $0.browseBooks(in:list,page:nextPage) }) }
        render(rows,in:list)
    }
    private func playBook(_ book: Audiobook) async {
        let token=generation
        if model.books.isCurrentBook(book.id) { model.books.resume() }
        else { model.books.play(book) }
        let deadline=Date().addingTimeInterval(25)
        while model.books.preparing, Date()<deadline, await valid(token) {
            do { try await Task.sleep(for:.milliseconds(100)) } catch { return }
        }
        guard await valid(token), model.books.book?.id == book.id else { return }
        if let message=model.books.message { show("Audiobook needs attention",detail:message) }
        else if model.books.active { showNowPlaying() }
        else { show("Audiobook is opening",detail:"Check Now Playing in a moment. Playback has not been restarted.") }
    }
}
