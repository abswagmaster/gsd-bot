import Foundation

/// Firebase REST access. Notes live at notebooks/{notebook}/{date}/content.
enum FirebaseDB {
    static var baseURL = ProcessInfo.processInfo.environment["GSD_DB_URL"]
        ?? "https://get-shit-done-ea870-default-rtdb.firebaseio.com"

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 10
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    struct Reply {
        let status: Int
        let json: Any?
        let etag: String?
        var ok: Bool { status == 200 }
    }

    static func cleanKey(_ raw: String) -> String {
        String(raw.map { ".#$[]/".contains($0) ? "_" : $0 })
    }

    /// `path` is made of raw keys; each one is escaped here. Replies on main.
    static func send(
        _ method: String, _ path: [String], query: String = "", body: Any? = nil,
        ifMatch: String? = nil, _ done: @escaping (Reply) -> Void = { _ in }
    ) {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?%")
        let p = path.map { cleanKey($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? "_" }
            .joined(separator: "/")
        guard let url = URL(string: "\(baseURL)/\(p).json\(query)") else {
            done(Reply(status: 0, json: nil, etag: nil)); return
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if method == "GET", query.isEmpty { req.setValue("true", forHTTPHeaderField: "X-Firebase-ETag") }
        if let ifMatch { req.setValue(ifMatch, forHTTPHeaderField: "if-match") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body, options: .fragmentsAllowed)
        }
        session.dataTask(with: req) { data, response, _ in
            let http = response as? HTTPURLResponse
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) }
            let reply = Reply(
                status: json == nil && http?.statusCode == 200 ? 0 : http?.statusCode ?? 0,
                json: json, etag: http?.value(forHTTPHeaderField: "ETag"))
            DispatchQueue.main.async { done(reply) }
        }.resume()
    }

    // MARK: Notebook list

    static func fetchNotebookList(_ done: @escaping (_ live: [String], _ deleted: Set<String>) -> Void) {
        func keys(_ r: Reply) -> [String] { ((r.json as? [String: Any]) ?? [:]).keys.sorted() }
        send("GET", ["notebookList"]) { live in
            guard live.ok else { return }
            send("GET", ["deletedNotebooks"]) { dead in
                // A failed request must never look like "nothing was deleted".
                guard dead.ok else { return }
                done(keys(live), Set(keys(dead)))
            }
        }
    }

    static func registerNotebook(_ name: String) {
        if gsdBuildOutdated { return }
        send("PUT", ["notebookList", name], body: true) { _ in
            send("DELETE", ["deletedNotebooks", name])
        }
    }

    /// Leaves a marker so the other Macs remove their copy too.
    static func unregisterNotebook(_ name: String) {
        if gsdBuildOutdated { return }
        // Marker first: a Mac that finds the name missing from the list must
        // already be able to see that it was deleted, or it would add it back.
        send("PUT", ["deletedNotebooks", name], body: true) { _ in
            send("DELETE", ["notebookList", name])
            send("DELETE", ["notebooks", name])
        }
    }
}

/// One note and everything needed to sync it.
///
/// `base` is the last text this Mac and the server agreed on. Anything in
/// `text` that isn't in `base` is an edit still to be sent, and stays that way
/// (across restarts and offline stretches) until the server confirms it.
/// Uploads carry the server's version tag, so an upload based on an outdated
/// copy is refused and merged again instead of overwriting someone.
final class NoteDoc {
    let notebook: String
    let dateKey: String
    /// What an untouched note looks like. Never uploaded by itself.
    let blank: String
    private(set) var text: String
    private var base: String

    /// Called when other people's edits changed `text`.
    var onChange: ((String) -> Void)?
    /// Return false while the text can't be replaced (mid-accent/emoji input).
    var canReplaceText: () -> Bool = { true }
    var onReply: ((_ online: Bool) -> Void)?

    private let file: URL
    private let baseFile: URL
    private var uploading: String?
    private var confirmed = false
    private var busy = false
    private var again = false
    private var discarded = false

    var hasUnsentEdits: Bool { text != base }

    init(notebook: String, dateKey: String, blank: String, root: URL) {
        self.notebook = notebook
        self.dateKey = dateKey
        self.blank = blank
        file = root.appendingPathComponent(notebook).appendingPathComponent("\(dateKey).md")
        baseFile = root.appendingPathComponent(".sync").appendingPathComponent(notebook)
            .appendingPathComponent("\(dateKey).base")
        let saved = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        text = saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? blank : saved
        base = (try? String(contentsOf: baseFile, encoding: .utf8)) ?? text
    }

    func edit(_ new: String) { text = new }

    func saveToDisk() {
        guard !discarded, text != blank || base != blank else { return }
        let fm = FileManager.default
        // Fails on purpose if the notebook folder was deleted.
        guard fm.fileExists(atPath: file.deletingLastPathComponent().path) else { return }
        try? fm.createDirectory(at: baseFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Base first: a crash in between then looks like an unsent edit, not a lost one.
        try? base.write(to: baseFile, atomically: true, encoding: .utf8)
        try? text.write(to: file, atomically: true, encoding: .utf8)
    }

    /// The notebook was deleted: never write this note again.
    func discard() { discarded = true; onChange = nil }

    func sync() {
        guard !discarded else { return }
        guard !busy else { again = true; return }
        busy = true
        again = false
        FirebaseDB.send("GET", ["notebooks", notebook, dateKey, "content"]) { [weak self] r in
            guard let self else { return }
            guard r.ok, r.json is String || r.json is NSNull, let etag = r.etag else {
                self.finish(online: false); return
            }
            self.received(r.json as? String, etag: etag)
        }
    }

    private func received(_ remote: String?, etag: String) {
        guard !discarded, canReplaceText() else { finish(online: true); return }
        if let remote {
            if let sent = uploading, arrived(sent, in: remote) { base = sent }
            let merged = SyncCore.merge(base: base, local: text, remote: remote)
            let changed = merged != text || base != remote
            base = remote
            if merged != text {
                text = merged
                onChange?(merged)
            }
            if changed { saveToDisk() }
        }
        uploading = nil
        // It was on the server and now isn't: deleted, so don't put it back.
        let removed = remote == nil && confirmed && !hasUnsentEdits
        if remote != nil { confirmed = true }
        guard text != (remote ?? blank), !removed, !gsdBuildOutdated else { finish(online: true); return }

        let sending = text
        uploading = sending
        FirebaseDB.send("PUT", ["notebooks", notebook, dateKey, "content"], body: sending, ifMatch: etag) {
            [weak self] r in
            guard let self else { return }
            if r.ok {
                self.base = sending
                self.confirmed = true
                self.uploading = nil
                self.saveToDisk()
            } else if r.status == 412 {
                self.uploading = nil
                self.again = true
            }
            self.finish(online: r.ok || r.status == 412)
        }
    }

    /// An upload got no reply. Did it reach the server? Someone may have edited
    /// since, so look for the lines it added (or removed) instead of the whole text.
    private func arrived(_ sent: String, in remote: String) -> Bool {
        let before = SyncCore.lines(base), after = SyncCore.lines(sent), now = SyncCore.lines(remote)
        let added = after.filter { !before.contains($0) }
        if !added.isEmpty { return added.contains { now.contains($0) } }
        return !before.contains { !after.contains($0) && now.contains($0) }
    }

    private func finish(online: Bool) {
        busy = false
        onReply?(online)
        if again, online { sync() }
    }

    /// Notes left with unsent edits (quit or offline), as (notebook, dateKey).
    static func unsent(root: URL) -> [(String, String)] {
        let fm = FileManager.default
        let sync = root.appendingPathComponent(".sync")
        let books = (try? fm.contentsOfDirectory(atPath: sync.path)) ?? []
        return books.flatMap { book -> [(String, String)] in
            let names = (try? fm.contentsOfDirectory(atPath: sync.appendingPathComponent(book).path)) ?? []
            return names.filter { $0.hasSuffix(".base") }.compactMap { name in
                let key = String(name.dropLast(5))
                let b = try? String(contentsOf: sync.appendingPathComponent(book).appendingPathComponent(name), encoding: .utf8)
                let t = try? String(contentsOf: root.appendingPathComponent(book).appendingPathComponent("\(key).md"), encoding: .utf8)
                guard let b, let t, b != t else { return nil }
                return (book, key)
            }
        }
    }
}
