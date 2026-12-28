#if DEBUG
import Foundation
import ArrifyCore
@preconcurrency import AVFoundation

/// Deterministic simulator-only fixtures, excluded from Release/TestFlight builds.
@MainActor struct UITestAudioSession: PlaybackAudioSession {
    func activate() async throws {}
    func deactivate() async throws {}
}

actor UITestStore: CredentialStore {
    var credential: Credential?
    func load() -> Credential? { credential }
    func save(_ credential: Credential) { self.credential = credential }
    func clear() { credential = nil }
}
actor UITestTransport: HTTPTransport {
    // A simulator relaunch starts a new fixture account session. Keep downloads
    // and progress from earlier UI cases out of the next case's bookshelf.
    private let sessionID = ProcessInfo.processInfo.environment["ARRIFY_UI_TESTING"] == "1" ? UUID().uuidString : "fixture"
    private var bookPreferences: [String:Any] = ["visible":true,"continuous":false,"speed":1.0,"back_seconds":30,"forward_seconds":30]
    private var bookPosition = 40.0
    private var bookFinished = false
    private var bookStamp = 0
    private var bookEditionChanged = false
    private var bookDevice = ""
    private var bookEpoch = 1
    private var bookMarks: [[String:Any]] = []
    private var bookReadCount = 0
    private var oldBookRead: CheckedContinuation<Void,Never>?
    private var owner: String? = (ProcessInfo.processInfo.environment["ARRIFY_UI_REMOTE_OWNER"] == "1" || ProcessInfo.processInfo.environment["ARRIFY_UI_ROW_PLAYBACK"] == "1") ? "other-device" : nil
    private var playing = ProcessInfo.processInfo.environment["ARRIFY_UI_ROW_PLAYBACK"] == "1" ||
        (ProcessInfo.processInfo.environment["ARRIFY_UI_REMOTE_OWNER"] == "1" && ProcessInfo.processInfo.environment["ARRIFY_UI_REMOTE_OWNER_STATE"] != "paused")
    private var currentTrack = ProcessInfo.processInfo.environment["ARRIFY_UI_LONG_LIST"] == "1" ? 75 : 1
    private var largeQueueStart = 0
    private var largeQueueRevision = 1
    private var playbackContext = "null"
    private var repeatMode = "off"
    private var shuffle = false
    private var playlists: [[String: Any]] = ProcessInfo.processInfo.environment["ARRIFY_UI_PERSONAL_PLAYLIST"] == "1"
        ? [["id": "1", "kind": "playlists", "name": "Rain", "subtitle": "", "section": "personal", "track_count": 2]] : []
    private var favoriteIds: Set<Int> = []
    private var catalogFailures: Set<String> = []
    private var chartRequests = 0
    private let album = #"{"id":"aaaaaaaaaaaaaaaaaaaaaaaa","kind":"albums","name":"M!ssundaztood","subtitle":"P!nk","section":"","artwork":null,"track_count":2}"#
    private let station = #"{"id":"sirius-80son8","kind":"channels","name":"80s on 8","subtitle":"","section":"channels","artwork":null,"track_count":2}"#
    private let mix = #"{"id":"mood-feel-good","kind":"collections","name":"Feel Good Favorites","subtitle":"Familiar favorites","section":"moods","artwork":null,"track_count":2}"#
    private let songs = #"[{"id":1,"title":"Just Like a Pill","artist":"P!nk","album":"M!ssundaztood","artist_id":"bbbbbbbbbbbbbbbbbbbbbbbb","album_id":"aaaaaaaaaaaaaaaaaaaaaaaa","popularity":{"doubloons":2,"rising":true,"evidence":[{"source":"Fixture chart","url":"https://example.com/chart"}]}},{"id":2,"title":"Try","artist":"P!nk","album":"The Truth About Love"}]"#
    private var recoveryFailures: [String: Int] = [:]
    private var bookshelfReads = 0
    private var bookPageFailed = false
    private var seriesCoverReads: [Int:Int] = [:]
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url!.path
        if path.hasSuffix("/native/music-downloads/manifest"),
           let mode = ProcessInfo.processInfo.environment["ARRIFY_UI_MUSIC_DOWNLOADS"] {
            let body = (try JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            let requested = body["ids"] as? [Int]
            var tracks = try JSONSerialization.jsonObject(with: Data(songs.utf8)) as! [[String: Any]]
            if mode == "one-song" { tracks = [["id":1,"title":"Rainy Night","artist":"","album":"Rain"]] }
            if let requested { tracks = requested.compactMap { id in tracks.first { $0["id"] as? Int == id } } }
            let items: [[String: Any]] = tracks.map { track in
                let id = track["id"] as! Int
                return ["track_id":id,"track":track,"source_revision":String(repeating:"a",count:64),
                        "size_bytes":1920044,"mime_type":"audio/wav","duration_seconds":120,
                        "url":"/api/v1/native/music-downloads/audio/\(id)?download_grant=fixture.signature",
                        "url_expires":Date().timeIntervalSince1970 + 3600]
            }
            var item = try JSONSerialization.jsonObject(with: Data(album.utf8)) as! [String: Any]
            if mode == "one-song" { item["name"] = "Rain — Quiet Evenings and Peaceful Nights"; item["subtitle"] = ""; item["track_count"] = 1 }
            return HTTPResult(status:200,data:try JSONSerialization.data(withJSONObject:
                ["item":item,"revision":String(repeating:"a",count:32),"items":items,"total":items.count,"next_offset":NSNull()]))
        }
        if path.hasPrefix("/api/v1/audiobooks/cover/") {
            guard ProcessInfo.processInfo.environment["ARRIFY_UI_SERIES_ARTWORK"] == "1" else { return HTTPResult(status:200,data:UITestSeriesCovers.image(2)) }
            let number = Int(path.split(separator:"-").last ?? "") ?? 2
            seriesCoverReads[number,default:0] += 1
            let count = seriesCoverReads[number,default:0]
            if number == 1 && count <= 3 { return HTTPResult(status:200,data:Data("truncated image".utf8)) }
            let missingReads = ProcessInfo.processInfo.environment["ARRIFY_UI_SERIES_ARTWORK_REFRESH"] == "1" ? 2 : 1
            if [3,4].contains(number), count <= missingReads { return HTTPResult(status:404,data:Data()) }
            return HTTPResult(status:200,data:UITestSeriesCovers.image(number))
        }
        if path.hasSuffix("/audiobooks/library") {
            print("UI bookshelf request \(request.url!.query ?? "") reads=\(bookshelfReads) page-failed=\(bookPageFailed) paging-failure=\(ProcessInfo.processInfo.environment["ARRIFY_UI_BOOK_PAGE_FAILURE"] ?? "unset") recovery=\(ProcessInfo.processInfo.environment["ARRIFY_UI_SHELF_RECOVERY"] ?? "unset")")
        }
        if path.hasPrefix("/api/v1/audiobooks/"), ProcessInfo.processInfo.environment["ARRIFY_UI_AUDIOBOOKS"] == "1" {
            if path.hasSuffix("/play"), ProcessInfo.processInfo.environment["ARRIFY_UI_BOOK_EDITION_CONFLICT"] == "1", !bookEditionChanged {
                bookEditionChanged = true; bookPosition = 20; bookStamp += 1
                return HTTPResult(status:409,data:Data(#"{"error":{"code":"audiobook_edition_changed","message":"This audiobook changed. Your offline place is saved; download the current edition before syncing it."}}"#.utf8))
            }
            if path.hasSuffix("/library"), ProcessInfo.processInfo.environment["ARRIFY_UI_SHELF_RECOVERY"] == "1" {
                bookshelfReads += 1
                // Fail complete read-recovery waves. A wall-clock outage can
                // expire while a busy simulator is still delivering the gesture,
                // letting the read succeed before any reconnect state exists.
                if bookshelfReads == 1 || (3...14).contains(bookshelfReads) { throw URLError(.timedOut) }
            }
            let body = (try? JSONSerialization.jsonObject(with:request.httpBody ?? Data())) as? [String:Any] ?? [:]
            if path.hasSuffix("/preferences"), request.httpMethod == "POST" { bookPreferences.merge(body) { _,new in new } }
            if path.hasSuffix("/play") { bookDevice = body["device_id"] as? String ?? ""; owner = bookDevice; playing = false; bookEpoch += 1 }
            if path.hasSuffix("/progress") || path.hasSuffix("/offline-progress") { bookPosition = body["position"] as? Double ?? bookPosition; bookFinished = body["finished"] as? Bool ?? false; bookStamp += 1 }
            if path.hasSuffix("/offline-progress") { oldBookRead?.resume(); oldBookRead = nil }
            if path.hasSuffix("/bookmark") { bookMarks.append(["time":body["position"] ?? bookPosition,"title":body["title"] ?? "Bookmark"]) }
            let book: [String:Any] = ["id":"book-one","library_id":"books","title":"A Good Story","author":"A Writer","narrator":"A Reader","series":"Stories","authors":[["id":"writer-one","name":"A Writer"]],"series_entries":[["id":"series-one","name":"Stories","sequence":"2.5"]],"published_year":"2024","description":"A story worth listening to.","cover":"/api/v1/audiobooks/cover/book-one","source_revision":bookEditionChanged ? "updated" : "fixture","audio_revision":bookEditionChanged ? "updated-audio" : "fixture-audio","duration":120,"progress":["currentTime":bookPosition,"lastUpdate":bookStamp,"isFinished":bookFinished],
                "parts":[["index":0,"start":0,"duration":120,"size_bytes":1920044,"mime":"audio/wav","url":"/api/v1/audiobooks/stream/"+String(repeating:"a",count:43)+"/0"]],
                "chapters":[["title":"Beginning","start":0,"end":60],["title":"The next chapter","start":60,"end":120]],"bookmarks":bookMarks]
            let result: [String:Any]
            if path.hasSuffix("/status") { result = ["enabled":true,"preferences":bookPreferences] }
            else if path.hasSuffix("/library") {
                let scope = URLComponents(url:request.url!,resolvingAgainstBaseURL:false)?.queryItems?.first { $0.name == "series" }?.value
                if ProcessInfo.processInfo.environment["ARRIFY_UI_SERIES_ARTWORK"] == "1", scope == "series-one" {
                    let items: [[String:Any]] = (1...4).map { number in
                        var item = book
                        item["id"] = "series-art-\(number)"; item["title"] = "Series story \(number)"
                        item["cover"] = "/api/v1/audiobooks/cover/series-art-\(number)"
                        item["series_entries"] = [["id":"series-one","name":"Stories","sequence":String(number)]]
                        return item
                    }
                    return HTTPResult(status:200,data:try JSONSerialization.data(withJSONObject:["libraries":[["id":"books","name":"Books"]],"library_id":"books","items":items,"total":4,"next_page":NSNull()]))
                }
                if ProcessInfo.processInfo.environment["ARRIFY_UI_BOOK_PAGING"] == "1" {
                    let values = URLComponents(url:request.url!,resolvingAgainstBaseURL:false)?.queryItems ?? []
                    let page = Int(values.first { $0.name == "page" }?.value ?? "0") ?? 0
                    guard (0...2).contains(page) else { throw APIError.invalidResponse }
                    let filter = values.first { $0.name == "filter" }?.value ?? "all"
                    // A durable first-page boundary failure exercises explicit
                    // retry independently from automatic transient-read recovery.
                    if page == 1 && !bookPageFailed && ProcessInfo.processInfo.environment["ARRIFY_UI_BOOK_PAGE_FAILURE"] == "1" {
                        bookPageFailed = true
                        return HTTPResult(status:400,data:Data(#"{"error":{"code":"fixture_page_failure","message":"This page is temporarily unavailable."}}"#.utf8))
                    }
                    let items: [[String:Any]] = (page*12+1...min(36,(page+1)*12)).map { index in
                        var item = book
                        item["id"] = String(format:"book-page-%03d",index); item["title"] = String(format:"Story %03d",index)
                        item["progress"] = ["currentTime":filter == "started" ? 40 : filter == "finished" ? 120 : 0,"lastUpdate":0,"isFinished":filter == "finished"]
                        return item
                    }
                    return HTTPResult(status:200,data:try JSONSerialization.data(withJSONObject:["libraries":[["id":"books","name":"Books"]],"library_id":"books","items":items,"total":36,"next_page":page < 2 ? page+1 as Any : NSNull()]))
                }
                var listed = book
                if ProcessInfo.processInfo.environment["ARRIFY_UI_STALE_BOOK_PROGRESS"] == "1" { listed["progress"] = ["currentTime":40,"lastUpdate":0,"isFinished":false] }
                let filter = URLComponents(url:request.url!,resolvingAgainstBaseURL:false)?.queryItems?.first(where:{ $0.name == "filter" })?.value ?? "all"
                let state = bookFinished ? "finished" : bookPosition > 0 ? "started" : "unstarted"
                let items = ProcessInfo.processInfo.environment["ARRIFY_UI_STALE_BOOK_PROGRESS"] == "1" || !["started","unstarted","finished"].contains(filter) || filter == state ? [listed] : []
                result = ["libraries":[["id":"books","name":"Books"]],"library_id":"books","items":items,"total":items.count,"next_page":NSNull()]
            }
            else if path.hasSuffix("/authors") { result = ["items":[["id":"writer-one","name":"A Writer"]],"library_id":"books","total":1] }
            else if path.hasSuffix("/series") { result = ["items":[["id":"series-one","name":"Stories"]],"library_id":"books","total":1] }
            else if path.hasSuffix("/continue") {
                var listed = book
                let stale = ProcessInfo.processInfo.environment["ARRIFY_UI_STALE_BOOK_PROGRESS"] == "1"
                if stale { listed["progress"] = ["currentTime":40,"lastUpdate":0,"isFinished":false] }
                result = ["items":stale || bookPosition > 0 && !bookFinished ? [listed] : []]
            }
            else if path.contains("/book/") {
                if ProcessInfo.processInfo.environment["ARRIFY_UI_BOOK_PAGING"] == "1", let index = Int(path.split(separator:"-").last ?? "") {
                    var selected = book
                    selected["id"] = String(format:"book-page-%03d",index); selected["title"] = String(format:"Story %03d",index)
                    return HTTPResult(status:200,data:try JSONSerialization.data(withJSONObject:selected))
                }
                bookReadCount += 1
                if bookReadCount == 1, ProcessInfo.processInfo.environment["ARRIFY_UI_UNREAD_READ_RACE"] == "1" {
                    await withCheckedContinuation { oldBookRead = $0 }
                    try? await Task.sleep(for:.milliseconds(500))
                }
                result = book
            }
            else if path.hasSuffix("/play") || path.hasSuffix("/download") { result = ["book":book,"position":bookPosition,"lease":String(repeating:"a",count:43),"revision":1,"queue":[],"preferences":bookPreferences,"music_epoch":bookEpoch,"music_intent":1] }
            else if path.hasSuffix("/state") { result = ["book_id":"book-one","lease":String(repeating:"a",count:43),"device_id":bookDevice,"active":true,"position":bookPosition,"revision":1,"queue":[],"preferences":bookPreferences] }
            else if path.hasSuffix("/preferences") { result = bookPreferences }
            else { result = ["saved":true,"pending":false,"active":true,"remote_stamp":bookStamp] }
            return HTTPResult(status:200,data:try JSONSerialization.data(withJSONObject:result))
        }
        if ProcessInfo.processInfo.environment["ARRIFY_UI_READ_RECOVERY"] == "1", request.httpMethod == "GET",
           ["/api/v1/native/library", "/api/v1/native/favorites"].contains(path) {
            let failures = recoveryFailures[path, default: 0]
            let limit = path.hasSuffix("favorites") ? 4 : 1
            recoveryFailures[path] = failures + 1
            if failures < limit { throw URLError(.notConnectedToInternet) }
        }
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func parameter(_ name: String) -> String { query.first { $0.name == name }?.value ?? "" }
        if ProcessInfo.processInfo.environment["ARRIFY_UI_LARGE_LISTS"] == "1" {
            if path.hasSuffix("/native/playback"), request.httpMethod == "POST", let data = request.httpBody,
               let body = try JSONSerialization.jsonObject(with:data) as? [String:Any], body["action"] as? String == "queue_jump" {
                guard let index = body["index"] as? Int, index >= 0, index < 250-largeQueueStart,
                      body["expected_revision"] as? Int == largeQueueRevision else {
                    return HTTPResult(status:409,data:Data(#"{"error":{"code":"playback_changed","message":"Queue occurrence or revision changed."}}"#.utf8))
                }
                let acceptedRevision = largeQueueRevision
                largeQueueStart += index+1; largeQueueRevision += 1
                currentTrack = (largeQueueStart-1)%12+1
                print("UI_QUEUE_JUMP_ACCEPTED at=\(Date().timeIntervalSince1970) index=\(index) revision=\(acceptedRevision) selected=\(largeQueueStart) remaining=\(250-largeQueueStart)")
            }
            if largeQueueStart > 0, path.hasSuffix("/tracks/\(currentTrack)") {
                return HTTPResult(status:200,data:try JSONSerialization.data(withJSONObject:["track":["id":currentTrack,"title":"Queue occurrence \(largeQueueStart)","artist":"Fixture artist","album":"Album"]]))
            }
            if path.hasSuffix("/library/detail"), parameter("kind") == "playlists" {
                let offset = Int(parameter("offset")) ?? 0
                if offset == 100, !catalogFailures.contains("large-playlist-revision") {
                    catalogFailures.insert("large-playlist-revision")
                    return HTTPResult(status:409, data:Data(#"{"error":{"code":"catalog_changed","message":"This list changed."}}"#.utf8))
                }
                let rows = (offset..<min(180, offset+50)).map { position -> [String:Any] in
                    let id = position == 179 ? 180 : position % 12 + 1
                    return ["id":id, "title":position == 179 ? "Final playlist song" : "Repeated song \(id)", "artist":"Fixture artist", "album":"Album"]
                }
                let item: [String:Any] = ["id":"1", "kind":"playlists", "name":"Rain", "subtitle":"", "section":"personal", "track_count":180]
                return HTTPResult(status:200, data:try JSONSerialization.data(withJSONObject:["item":item,"items":rows,"total":180,"offset":offset,"revision":catalogFailures.contains("large-playlist-revision") ? "after" : "before","next_offset":offset+rows.count < 180 ? offset+rows.count as Any : NSNull()]))
            }
            if path.hasSuffix("/playback/queue") {
                let offset = Int(parameter("offset")) ?? 0
                let total = 250-largeQueueStart
                let rows = (min(offset,total)..<min(total, offset+100)).map { position in ["index":position,"track":["id":(largeQueueStart+position) % 12 + 1,"title":"Queue occurrence \(largeQueueStart+position+1)","artist":"Fixture artist","album":"Album"]] as [String:Any] }
                return HTTPResult(status:200, data:try JSONSerialization.data(withJSONObject:["items":rows,"revision":largeQueueRevision,"total":total,"next_offset":offset+rows.count < total ? offset+rows.count as Any : NSNull()]))
            }
            if path == "/api/v1/browse", parameter("page") == "1" {
                let offset = Int(parameter("offset")) ?? 0
                let rows = (offset..<min(60, offset+20)).map { position in ["id":position+1,"title":String(format:"Browse song %03d",position+1),"artist":"Fixture artist","album":"Album"] as [String:Any] }
                return HTTPResult(status:200, data:try JSONSerialization.data(withJSONObject:["name":"Pop","total":60,"next_offset":offset+rows.count,"indexing":false,"genre_counts":[],"tracks":rows]))
            }
        }
        if ProcessInfo.processInfo.environment["ARRIFY_UI_CATALOG_PAGING"] == "1",
           path.hasSuffix("/catalog") || path.hasSuffix("/library/detail") {
            let kind = parameter("kind").isEmpty ? "tracks" : parameter("kind")
            let anchor = Int(parameter("around"))
            let offset = anchor.map { max(0, $0 - 26) } ?? Int(parameter("offset")) ?? 0
            let detail = path.hasSuffix("/library/detail")
            let artist = parameter("artist")
            let longAlbums = kind == "albums" && ProcessInfo.processInfo.environment["ARRIFY_UI_ALBUM_LONG_SCROLL"] == "1"
            let catalogTotal = longAlbums ? 600 : 120
            let failureKey = kind + ":" + artist + ":" + String(offset)
            if !detail && artist.isEmpty && (offset == 0 || offset == 50), !catalogFailures.contains(failureKey) {
                catalogFailures.insert(failureKey)
                return HTTPResult(status: 429, data: Data(#"{"error":{"code":"rate_limited","message":"Retry shortly."}}"#.utf8))
            }
            if !detail, artist.isEmpty, offset == (longAlbums ? 500 : 100), anchor == nil {
                // A background import lands after ten album pages (or at the
                // third page in the shorter shared catalog fixture).
                // Returning page one here used to discard the user's position.
                return HTTPResult(status:409, data:Data(#"{"error":{"code":"catalog_changed","message":"Restart paging from the first page."}}"#.utf8))
            }
            func entry(_ id: Int, kind: String) -> [String: Any] {
                ["id": String(id), "kind": kind, "name": String(format: "Catalog %@ %03d", kind == "artists" ? "Artist" : "Album", id),
                 "subtitle": "Fixture artist", "section": "", "track_count": 1]
            }
            if detail {
                let id = Int(parameter("id")) ?? 1
                var row: [String: Any] = ["id": id, "title": "Album song \(id)", "artist": "Fixture artist", "album": "Album \(id)"]
                if ProcessInfo.processInfo.environment["ARRIFY_UI_ROTATION_ROWS"] == "1" {
                    row["title"] = "Album song \(id) — Long recording title for rotating album and artist details"
                    row["artist"] = "An artist with a longer display name"
                    row["popularity"] = ["doubloons": 3, "rising": true, "evidence": []]
                }
                return HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: ["item": entry(id, kind: kind), "items": [row], "total": 1, "offset": 0, "revision": "paging", "next_offset": NSNull()]))
            }
            let ids = artist.isEmpty ? Array((offset + 1)...min(catalogTotal, offset + 50)) : [Int(artist) ?? 1]
            let items: [[String: Any]] = ids.map { id in
                kind == "tracks" ? ["id": id, "title": String(format: "Catalog Song %03d", id), "artist": "Fixture artist", "album": "Album"] : entry(id, kind: kind)
            }
            let total = artist.isEmpty ? catalogTotal : 1
            return HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: ["items": items, "total": total, "offset": offset, "revision": "paging", "next_offset": offset + items.count < total ? offset + items.count as Any : NSNull()]))
        }
        if ProcessInfo.processInfo.environment["ARRIFY_UI_LONG_LIST"] == "1" {
            if path.hasSuffix("/catalog") && parameter("kind").isEmpty {
                let offset = Int(parameter("around")).map { max(0, $0 - 26) } ?? Int(parameter("offset")) ?? 0
                let rows = ((offset + 1)...min(120, offset + 50)).map { number -> [String: Any] in
                    var row: [String: Any] = ["id": number, "title": "Song \(number)", "artist": "Fixture artist", "album": "Album"]
                    if ProcessInfo.processInfo.environment["ARRIFY_UI_ROTATION_ROWS"] == "1" {
                        row["title"] = "Song \(number) — A long catalog title to exercise row reflow during rotation"
                        row["artist"] = "An artist with a longer display name"
                        row["popularity"] = ["doubloons": 3, "rising": true, "evidence": []]
                    }
                    return row
                }
                return HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: ["items": rows, "total": 120, "revision": "long-list", "offset": offset, "previous_offset": offset > 0 ? max(0, offset - 50) as Any : NSNull(), "next_offset": offset + rows.count < 120 ? offset + rows.count as Any : NSNull()]))
            }
            if path.contains("/tracks/") {
                return HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: ["track": ["id": currentTrack, "title": "Song \(currentTrack)", "artist": "Fixture artist", "album": "Album"]]))
            }
        }
        var value: String
        if path.hasSuffix("/native/account/delete") {
            let input = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            if input?["password"] as? String != "fixture" {
                return HTTPResult(status: 403, data: Data(#"{"error":{"code":"verification_failed","message":"The account details could not be verified."}}"#.utf8))
            }
            value = #"{"message":"Your account and personal data have been deleted. You are signed out on all devices."}"#
        } else if path.hasSuffix("/native/account/email") {
            value = #"{"message":"If the account is eligible, an email will arrive shortly. Check your inbox and spam folder."}"#
        } else if path.hasSuffix("/native/register") {
            value = #"{"message":"Account created. Check your email to verify your address. An administrator must also approve your account before you can listen."}"#
        } else if path == "/api/v1/browse/charts" {
            chartRequests += 1
            value = #"{"items":[{"title":"Unavailable fixture song","artist":"Fixture artist","rank":1,"request_key":"012345678901234567890123","track":null,"requested":null}],"source":"Fixture chart \#(chartRequests)","pending":false,"stale":false}"#
        } else if path == "/api/v1/browse/request" {
            value = #"{"available":false}"#
        } else if path == "/api/v1/browse" {
            if parameter("page") == "1" {
                if parameter("kind") == "albums" || parameter("kind") == "artists" {
                    value = #"{"name":"Pop","total":1,"next_offset":1,"indexing":false,"genre_counts":[],"items":[{"id":"aaaaaaaaaaaaaaaaaaaaaaaa","name":"M!ssundaztood","artist":"P!nk","tracks":2}]}"#
                } else {
                    value = "{\"name\":\"Pop\",\"total\":2,\"next_offset\":2,\"indexing\":false,\"genre_counts\":[],\"tracks\":\(songs)}"
                }
            } else { value = #"{"genres":[{"id":"pop","name":"Pop","count":2}],"decades":[{"id":"2000","name":"2000s","count":2}],"indexing":false,"error":false}"# }
        } else if path.hasSuffix("/local-presence") {
            return HTTPResult(status: 403, data: Data(#"{"error":{"code":"local_network_required","message":"The playing device is not available for local verification."}}"#.utf8))
        } else if path.hasSuffix("capabilities") {
            let server = ProcessInfo.processInfo.environment["ARRIFY_UI_SHARING"] == "1" ? String(repeating: "a", count: 32) : "fixture"
            value = #"{"server_id":"\#(server)","features":["rotating_refresh","refresh_recovery_v1","native_media_manifest_v1","native_catalog_v1","native_playback_v1","native_library_v1"]}"#
        } else if path.hasSuffix("/song-shares/resolve") {
            value = #"{"track":{"id":2,"title":"Try","artist":"P!nk","album":"The Truth About Love"}}"#
        } else if path.hasSuffix("/song-shares") {
            // Use the enrolled fixture origin, just as the real server does.
            // The production client must keep rejecting cross-origin links.
            var link = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            link.path = "/s/" + String(repeating: "a", count: 32) + "/" + String(repeating: "B", count: 43)
            link.query = nil; link.fragment = nil
            value = #"{"url":"\#(link.url!.absoluteString)","title":"Just Like a Pill","artist":"P!nk"}"#
        } else if path.hasSuffix("sessions") || path.hasSuffix("refresh") {
            value = #"{"access_token":"fixture","refresh_token":"fixture","expires_in":900,"refresh_expires_in":3600,"session_id":"\#(sessionID)"}"#
        } else if path.hasSuffix("/favorites") {
            if request.httpMethod == "POST", let body = request.httpBody,
               let values = try JSONSerialization.jsonObject(with: body) as? [String: Any],
               let id = values["track_id"] as? Int, let liked = values["liked"] as? Bool {
                if liked { favoriteIds.insert(id) } else { favoriteIds.remove(id) }
            }
            return HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: ["track_ids": favoriteIds.sorted()]))
        } else if path.hasSuffix("/playlists"), let body = request.httpBody,
                  let input = try JSONSerialization.jsonObject(with: body) as? [String: Any] {
            let item: [String: Any] = ["id": "1", "kind": "playlists", "name": input["name"] ?? "My mix", "subtitle": "", "section": "personal", "track_count": input["add_track_id"] == nil ? 0 : 1]
            playlists = [item]
            return HTTPResult(status: 200, data: try JSONSerialization.data(withJSONObject: item))
        } else if path.hasSuffix("/library") {
            let stations = (1...12).map { n in station.replacingOccurrences(of: "sirius-80son8", with: "station-\(n)").replacingOccurrences(of: "80s on 8", with: n == 1 ? "80s on 8" : "Station \(n)") }.joined(separator: ",")
            let featured = mix.replacingOccurrences(of: "mood-feel-good", with: "featured-drive").replacingOccurrences(of: "Feel Good Favorites", with: "Driving favourites").replacingOccurrences(of: "\"section\":\"moods\"", with: "\"section\":\"playlists\"")
            let personal = playlists.isEmpty ? "" : "," + String(data: try JSONSerialization.data(withJSONObject: playlists[0]), encoding: .utf8)!
            value = "{\"recent_tracks\":\(songs),\"home_albums\":[\(album)],\"items\":[\(stations),\(mix),\(featured)\(personal)],\"moods\":[{\"id\":\"feel-good\",\"name\":\"Feel Good\",\"description\":\"Sunshine, soul, and familiar favorites.\",\"color\":\"#244632\",\"slugs\":[\"mood-feel-good\"]}],\"tracks\":2,\"albums\":1,\"artists\":1}"
            if ProcessInfo.processInfo.environment["ARRIFY_UI_READ_RECOVERY"] == "1" {
                value = value.replacingOccurrences(of: "Just Like a Pill", with: "Home response \(recoveryFailures[path, default: 0])")
            }
        } else if path.hasSuffix("/library/detail") {
            if parameter("kind") == "favorites" {
                let items = (try JSONSerialization.jsonObject(with: Data(songs.utf8)) as! [[String: Any]]).filter { favoriteIds.contains($0["id"] as! Int) }
                let entry: [String: Any] = ["id":"liked", "kind":"favorites", "name":"Liked songs", "subtitle":"", "section":"personal", "track_count":items.count]
                return HTTPResult(status:200, data: try JSONSerialization.data(withJSONObject: ["item":entry, "items":items, "total":items.count, "revision":"fixture", "next_offset":NSNull()]))
            }
            let personal = playlists.first.flatMap { try? JSONSerialization.data(withJSONObject: $0) }.flatMap { String(data: $0, encoding: .utf8) } ?? album
            let item = parameter("kind") == "playlists" ? personal : parameter("kind") == "channels" ? station : parameter("kind") == "collections" ? mix : parameter("kind") == "artists" ? #"{"id":"bbbbbbbbbbbbbbbbbbbbbbbb","kind":"artists","name":"P!nk","subtitle":"","section":"","artwork":null,"track_count":2}"# : album
            value = "{\"item\":\(item),\"items\":\(songs),\"total\":2,\"revision\":\"fixture\",\"next_offset\":null}"
        } else if path.hasSuffix("catalog") {
            let text = parameter("q")
            let kind = parameter("kind")
            let identificationTitle = (ProcessInfo.processInfo.environment["ARRIFY_UI_IDENTIFICATION"] != nil
                || ProcessInfo.processInfo.environment["ARRIFY_UI_VOICE_SEARCH"] != nil) && kind.isEmpty
                && ["just like a pill", "try"].contains(text.lowercased())
            let matches = text.isEmpty || "pink".contains(text.lowercased()) || identificationTitle
            let artist = #"{"id":"bbbbbbbbbbbbbbbbbbbbbbbb","kind":"artists","name":"P!nk","subtitle":"","section":"","artwork":null,"track_count":2}"#
            let items = matches ? (kind == "albums" ? "[\(album)]" : kind == "artists" ? "[\(artist)]" : songs) : "[]"
            value = "{\"revision\":\"fixture\",\"items\":\(items),\"total\":\(matches ? 2 : 0),\"next_offset\":null}"
        } else if path.contains("/artwork/") || path.contains("/artist-artwork/") {
            return HTTPResult(status: 404, data: Data())
        } else if path == "/api/v1/discover/album" {
            value = #"{"album":{"name":"M!ssundaztood"},"items":[{"title":"Just Like a Pill","artist":"P!nk","local_track_id":1}]}"#
        } else if path.hasSuffix("/tracks/1") {
            value = #"{"track":{"id":1,"title":"Just Like a Pill","artist":"P!nk","album":"M!ssundaztood","artist_id":"bbbbbbbbbbbbbbbbbbbbbbbb","album_id":"aaaaaaaaaaaaaaaaaaaaaaaa"}}"#
        } else if path.hasSuffix("/tracks/2") {
            value = ProcessInfo.processInfo.environment["ARRIFY_UI_SHARING"] == "1"
                ? #"{"track":{"id":2,"title":"Try","artist":"P!nk","album":"The Truth About Love"}}"#
                : #"{"track":{"id":2,"title":"Family Portrait","artist":"P!nk","album":"M!ssundaztood"}}"#
        } else if path.hasSuffix("/playback/queue") {
            if ProcessInfo.processInfo.environment["ARRIFY_UI_ROW_PLAYBACK"] == "1" {
                value = #"{"revision":1,"total":2,"items":[{"index":0,"track":{"id":1,"title":"Just Like a Pill","artist":"P!nk","album":"M!ssundaztood"}},{"index":1,"track":{"id":2,"title":"Family Portrait","artist":"P!nk","album":"M!ssundaztood"}}],"next_offset":null}"#
            } else {
            value = #"{"revision":1,"total":1,"items":[{"index":0,"track":{"id":2,"title":"Family Portrait","artist":"P!nk","album":"M!ssundaztood"}}],"next_offset":null}"#
            }
        } else if path.hasSuffix("/manifest") {
            if ProcessInfo.processInfo.environment["ARRIFY_UI_SEARCH_LOCAL_PLAYBACK"] == "1" {
                let id = ProcessInfo.processInfo.environment["ARRIFY_UI_SHARING"] == "1" ? currentTrack : 1
                value = #"{"owner_epoch":1,"queue_revision":1,"retry_after_seconds":1,"items":[{"track_id":\#(id),"profile":"original","state":"ready","size_bytes":1920044,"mime_type":"audio/wav","url":"/api/v1/stream/\#(id)","source_revision":"fixture","duration_seconds":120}]}"#
            } else {
                value = #"{"owner_epoch":1,"queue_revision":1,"retry_after_seconds":5,"items":[{"track_id":1,"profile":"original","state":"queued"}]}"#
            }
        } else {
            if request.httpMethod == "POST", let data = request.httpBody,
               let body = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if ProcessInfo.processInfo.environment["ARRIFY_UI_LONG_LIST"] == "1", body["action"] as? String == "next" { currentTrack = 110 }
                if ProcessInfo.processInfo.environment["ARRIFY_UI_SHARING"] == "1" {
                    // This scenario selects a shared song and taps Next. The
                    // generic one-song fixture deliberately never navigates.
                    if body["action"] as? String == "play", let id = (body["ids"] as? [Int])?.first { currentTrack = id }
                    if body["action"] as? String == "next" { currentTrack = min(2, currentTrack + 1) }
                }
                if body["action"] as? String == "play" {
                    shuffle = body["shuffle"] as? Bool ?? false
                    if var source = body["source"] as? [String:String] {
                        source["name"] = "Fixture collection"
                        playbackContext = String(data: try JSONSerialization.data(withJSONObject: source), encoding: .utf8)!
                    } else { playbackContext = "null" }
                }
                owner = ProcessInfo.processInfo.environment["ARRIFY_UI_ROW_PLAYBACK"] == "1" ? "other-device" : body["device_id"] as? String
                if body["action"] as? String == "shuffle" { shuffle.toggle() }
                if let mode = body["mode"] as? String { repeatMode = mode }
                playing = body["action"] as? String != "pause"
            }
            let remoteState = ProcessInfo.processInfo.environment["ARRIFY_UI_REMOTE_OWNER_STATE"]
            let absentTrack = owner == nil || (owner == "other-device" && remoteState == "no-current")
            let ownerStatus = owner == "other-device" && remoteState == "stale" ? ",\"owner_active\":false" : ""
            value = "{\"context\":\(playbackContext),\"shuffle\":\(shuffle),\"repeat_mode\":\"\(repeatMode)\",\"queue_controls_available\":true,\"partial\":false,\"current_track_id\":\(absentTrack ? "null" : String(currentTrack)),\"position_seconds\":0,\"server_time\":1,\"queue_revision\":1,\"owner_device_id\":\(owner.map { "\"\($0)\"" } ?? "null"),\"owner_epoch\":\(bookEpoch),\"intent\":1,\"playing\":\(playing),\"observed\":\"\(playing && ProcessInfo.processInfo.environment["ARRIFY_UI_ROW_PLAYBACK"] == "1" ? "playing" : "paused")\",\"seek_target_seconds\":0,\"seek_intent\":0,\"play_id\":1,\"upcoming_track_ids\":[2]\(ownerStatus)}"
            if ProcessInfo.processInfo.environment["ARRIFY_UI_LARGE_LISTS"] == "1", largeQueueStart > 0 {
                value = value.replacingOccurrences(of:"\"queue_revision\":1",with:"\"queue_revision\":\(largeQueueRevision)")
                    .replacingOccurrences(of:"\"intent\":1",with:"\"intent\":\(largeQueueRevision)")
                    .replacingOccurrences(of:"\"play_id\":1",with:"\"play_id\":\(largeQueueRevision)")
                    .replacingOccurrences(of:"\"upcoming_track_ids\":[2]",with:"\"upcoming_track_ids\":\(largeQueueStart == 250 ? "[]" : "[\(largeQueueStart%12+1)]")")
            }
        }
        var response = ProcessInfo.processInfo.environment["ARRIFY_UI_LONG_TITLE"] == "1"
            ? value.replacingOccurrences(of: "Just Like a Pill", with: "A Very Long Song Title That Wraps Onto Two Lines in the Expanded Player During Keyboard Restoration")
            : value
        if ProcessInfo.processInfo.environment["ARRIFY_UI_ROW_LAYOUT"] == "1" {
            response = response.replacingOccurrences(of: "Just Like a Pill", with: "Tom and Jerry")
                .replacingOccurrences(of: "P!nk", with: "John Mayer")
                .replacingOccurrences(of: "\"doubloons\":2", with: "\"doubloons\":3")
        }
        return HTTPResult(status: 200, data: Data(response.utf8))
    }
}
enum UITestSeriesCovers {
    // Distinct solid covers let UI tests inspect the actual rendered pixels,
    // rather than a test-only accessibility claim that an image loaded.
    nonisolated static func image(_ number: Int) -> Data {
        let values = [
            "iVBORw0KGgoAAAANSUhEUgAAAFAAAABQCAIAAAABc2X6AAAAdklEQVR4nO3PQQ0AIBDAMKTg/40wJCCDZNdkAtZ19xnV+n4ADAwMDAwMPCbgesD1gOsB1wOuB1wPuB5wPeB6wPWA6wHXA64HXA+4HnA94HrA9YDrAdcDrgdcD7gecD3gesD1gOsB1wOuB1wPuB5wPeB6wPWA6z0x7SaVjdSRIgAAAABJRU5ErkJggg==",
            "iVBORw0KGgoAAAANSUhEUgAAAFAAAABQCAIAAAABc2X6AAAAdklEQVR4nO3PAQkAIBDAQKPYP441LGEMYX+wALu1zx3V+n4ADAwMDAwMPCbgesD1gOsB1wOuB1wPuB5wPeB6wPWA6wHXA64HXA+4HnA94HrA9YDrAdcDrgdcD7gecD3gesD1gOsB1wOuB1wPuB5wPeB6wPWA6z0MwpezzUVeuAAAAABJRU5ErkJggg==",
            "iVBORw0KGgoAAAANSUhEUgAAAFAAAABQCAIAAAABc2X6AAAAdUlEQVR4nO3PQQ0AIBDAMERgHLu8kEGyazIB67pnj2p9PwAGBgYGBgYeE3A94HrA9YDrAdcDrgdcD7gecD3gesD1gOsB1wOuB1wPuB5wPeB6wPWA6wHXA64HXA+4HnA94HrA9YDrAdcDrgdcD7gecD3gesD1Hst1iVnTUsfQAAAAAElFTkSuQmCC",
            "iVBORw0KGgoAAAANSUhEUgAAAFAAAABQCAIAAAABc2X6AAAAdklEQVR4nO3PAQkAIBDAQDMZwv49LGEMYX+wALt19h3V+n4ADAwMDAwMPCbgesD1gOsB1wOuB1wPuB5wPeB6wPWA6wHXA64HXA+4HnA94HrA9YDrAdcDrgdcD7gecD3gesD1gOsB1wOuB1wPuB5wPeB6wPWA6z3nzaz/rsrHpAAAAABJRU5ErkJggg=="
        ]
        return Data(base64Encoded:values[min(4,max(1,number))-1])!
    }
}
@MainActor enum UITestAudiobookAudio {
    nonisolated static func data(seconds: Double = 120) -> Data {
        precondition(seconds.isFinite && seconds > 0 && seconds <= 600)
        let frames = Int((8000*seconds).rounded()), payload = UInt32(frames*2)
        precondition(frames > 0)
        var data = Data(); data.reserveCapacity(44+Int(payload))
        func append<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of:&little) { data.append(contentsOf:$0) }
        }
        // Write a finalized PCM WAV header before exposing any bytes. AVAudioFile
        // writers can defer header finalization until their Objective-C lifetime ends.
        data.append(contentsOf:"RIFF".utf8); append(UInt32(36)+payload)
        data.append(contentsOf:"WAVEfmt ".utf8); append(UInt32(16))
        append(UInt16(1)); append(UInt16(1)); append(UInt32(8000)); append(UInt32(16000))
        append(UInt16(2)); append(UInt16(16)); data.append(contentsOf:"data".utf8); append(payload)
        data.append(Data(count:Int(payload)))
        return data
    }
    static func make(seconds: Double = 120) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try data(seconds:seconds).write(to:url,options:.atomic); return url
    }
}
/// Keep a real download delegate at 50% until the UI pauses it. No live network.
final class UITestBookDownloadProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.path.contains("/audiobooks/stream/") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let total = 1920044
        let response = HTTPURLResponse(url:url,statusCode:200,httpVersion:"HTTP/1.1",headerFields:["Content-Type":"audio/wav","Content-Length":String(total)])!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:Data(count:total/2))
    }
    override func stopLoading() {}
}

/// Exercise the real download delegate and receipt publication without a live
/// server. In-progress fixtures stay at 50%; the completed fixture delivers WAV.
final class UITestMusicDownloadProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.path.contains("/native/music-downloads/audio/") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let bytes = UITestAudiobookAudio.data()
        let response = HTTPURLResponse(url:url,statusCode:200,httpVersion:"HTTP/1.1",
            headerFields:["Content-Type":"audio/wav","Content-Length":String(bytes.count),"ETag":"\"fixture-audio\""])!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        if ProcessInfo.processInfo.environment["ARRIFY_UI_MUSIC_DOWNLOADS"] == "complete" {
            client?.urlProtocol(self,didLoad:bytes); client?.urlProtocolDidFinishLoading(self)
        } else { client?.urlProtocol(self,didLoad:bytes.prefix(bytes.count/2)) }
    }
    override func stopLoading() {}
}
#endif
