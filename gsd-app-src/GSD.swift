import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

// MARK: - Popover State (shared between AppDelegate and SwiftUI view)

final class PopoverState: ObservableObject {
    static let shared = PopoverState()
    @Published var sticky: Bool = false
    private init() {}
}

// MARK: - App Entry Point

@main
struct GSD {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

// MARK: - App Delegate

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var popover: NSPopover!
    var eventMonitor: Any?
    var hotKeyManager = HotKeyManager()
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        LaunchAtLogin.migrateIfNeeded()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "checkmark.circle", accessibilityDescription: "GSD")
            button.action = #selector(togglePopover)
            button.target = self
        }

        popover = NSPopover()
        popover.contentSize = NSSize(width: 400, height: 500)
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(
            rootView: NoteView()
        )

        eventMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            guard let self = self, self.popover.isShown else { return }
            if PopoverState.shared.sticky { return }
            self.popover.performClose(nil)
        }

        PopoverState.shared.$sticky
            .sink { [weak self] isSticky in
                self?.popover.behavior = isSticky ? .applicationDefined : .transient
            }
            .store(in: &cancellables)

        // Register Cmd+0 global hotkey
        hotKeyManager.register(
            keyCode: UInt32(kVK_ANSI_0),
            modifiers: UInt32(cmdKey)
        ) { [weak self] in
            self?.togglePopover()
        }

        reportBuildBeacon()
    }

    /// Report which build this Mac is running so sync bugs can be diagnosed:
    ///   curl .../clients.json  →  {"abswag": {...}, "rohitrajuladevi": {...}}
    private func reportBuildBeacon() {
        let buildStamp = gsdBuildStamp
        checkMinBuild()
        guard let url = URL(string: "\(FirebaseDB.baseURL)/clients/\(NSUserName()).json") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: String] = [
            "build": buildStamp,
            "launched": ISO8601DateFormatter().string(from: Date()),
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        URLSession.shared.dataTask(with: req).resume()
    }

    private func checkMinBuild() {
        guard let url = URL(string: "\(FirebaseDB.baseURL)/minBuild.json") else { return }
        URLSession.shared.dataTask(with: url) { data, _, _ in
            guard let data = data,
                  let minBuild = try? JSONDecoder().decode(String.self, from: data),
                  gsdBuildStamp < minBuild else { return }
            DispatchQueue.main.async {
                gsdBuildOutdated = true
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "GSD needs an update"
                alert.informativeText = "This version is out of date, so it's read-only to protect everyone's lists. Ask Ayush for the latest version."
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }.resume()
    }

    @objc func togglePopover() {
        guard let button = statusItem.button else { return }

        if popover.isShown {
            popover.performClose(nil)
        } else {
            // Bring our app to front so the popover can become key
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }
}

// MARK: - Global Hotkey (Carbon)

class HotKeyManager {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var callback: (() -> Void)?

    // Static storage so the C function pointer can reach back into Swift
    private static var instance: HotKeyManager?

    func register(keyCode: UInt32, modifiers: UInt32, handler: @escaping () -> Void) {
        callback = handler
        HotKeyManager.instance = self

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        InstallEventHandler(
            GetApplicationEventTarget(),
            { (_, _, _) -> OSStatus in
                DispatchQueue.main.async {
                    HotKeyManager.instance?.callback?()
                }
                return noErr
            },
            1,
            &eventType,
            nil,
            &handlerRef
        )

        let hotKeyID = EventHotKeyID(signature: 0x444E4F54, id: 1)
        RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }
}

// MARK: - Launch at Login

struct LaunchAtLogin {
    private static let label = "com.gsd.app"

    private static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    /// Migrate old com.dailynote.app LaunchAgent to new label.
    static func migrateIfNeeded() {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let oldPlist = home.appendingPathComponent("Library/LaunchAgents/com.dailynote.app.plist")
        if fm.fileExists(atPath: oldPlist.path) {
            let wasEnabled = true // It existed, so it was enabled
            try? fm.removeItem(at: oldPlist)
            if wasEnabled && !isEnabled {
                toggle() // Re-register under new label
            }
        }
    }

    static func toggle() {
        if isEnabled {
            try? FileManager.default.removeItem(at: plistURL)
        } else {
            // Resolve the running executable's absolute path
            let execPath = URL(fileURLWithPath: CommandLine.arguments[0]).standardized.path

            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": [execPath],
                "RunAtLoad": true,
                "KeepAlive": false,
            ]

            // Ensure LaunchAgents directory exists
            let dir = plistURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            if let data = try? PropertyListSerialization.data(
                fromPropertyList: plist, format: .xml, options: 0)
            {
                try? data.write(to: plistURL)
            }
        }
    }
}

// MARK: - Firebase Realtime Database (sync backend)
//
// Data model:
//   notes/
//     {YYYY-MM-DD}/
//       ayush: "<markdown of Ayush's sections>"
//       rohit: "<markdown of Rohit's sections>"
//
// Each Mac knows whether it is Ayush or Rohit (stored in UserDefaults).
// On save, only the current user's own field is written — no conflicts.

/// Globally readable current notebook so MarkdownNSTextView can switch behavior
/// (e.g. always-auto-checkbox in the Weekly goals notebook). NoteStore keeps it in sync.
var gsdCurrentNotebook: String = "Daily"

/// This app's build. Bump on every release that changes sync/merge behavior.
let gsdBuildStamp = "2026-11-30"

/// True when Firebase's `minBuild` is newer than this build. An outdated build
/// must never write: it may not understand the current data (e.g. a new person)
/// and would corrupt the shared list. It stays read-only until updated.
var gsdBuildOutdated = false

enum FirebaseDB {
    static let baseURL = "https://get-shit-done-ea870-default-rtdb.firebaseio.com"

    /// Firebase path keys can't contain certain characters; sanitize, then
    /// percent-encode anything else (spaces etc) so the URL is always valid.
    private static func escapePath(_ raw: String) -> String {
        let bad: Set<Character> = [".", "#", "$", "[", "]", "/"]
        let cleaned = String(raw.map { bad.contains($0) ? "_" : $0 })
        return cleaned.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleaned
    }

    /// GET notebooks/{notebook}/{date}/content.json → (content, success).
    /// success=true with content=nil means the server confirmed there is no
    /// note for that date (as opposed to a network error, where success=false).
    static func fetch(notebook: String, dateKey: String, completion: @escaping (String?, Bool) -> Void) {
        let nb = escapePath(notebook)
        guard let url = URL(string: "\(baseURL)/notebooks/\(nb)/\(dateKey)/content.json") else {
            completion(nil, false); return
        }
        URLSession.shared.dataTask(with: url) { data, response, _ in
            guard let data = data,
                  let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                completion(nil, false); return
            }
            if String(data: data, encoding: .utf8) == "null" {
                completion(nil, true); return
            }
            if let s = try? JSONDecoder().decode(String.self, from: data) {
                completion(s, true)
            } else {
                completion(nil, false)
            }
        }.resume()
    }

    /// PUT notebooks/{notebook}/{date}/content.json with the full note markdown.
    static func write(notebook: String, dateKey: String, content: String) {
        if gsdBuildOutdated { return }
        let nb = escapePath(notebook)
        guard let url = URL(string: "\(baseURL)/notebooks/\(nb)/\(dateKey)/content.json") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(content)
        URLSession.shared.dataTask(with: req).resume()
    }

    // MARK: Simple shared flags

    /// GET a boolean flag node. completion(isSet, requestSucceeded).
    static func getFlag(_ path: String, completion: @escaping (Bool, Bool) -> Void) {
        guard let url = URL(string: "\(baseURL)/\(path).json") else { completion(false, false); return }
        URLSession.shared.dataTask(with: url) { data, response, _ in
            guard let data = data,
                  let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let s = String(data: data, encoding: .utf8) else {
                completion(false, false); return
            }
            completion(s == "true", true)
        }.resume()
    }

    static func setFlag(_ path: String) {
        guard let url = URL(string: "\(baseURL)/\(path).json") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = "true".data(using: .utf8)
        URLSession.shared.dataTask(with: req).resume()
    }

    // MARK: Notebook list (shared across both Macs)

    private static func keysOfNode(_ data: Data?) -> [String] {
        guard let data = data, data.count > 0 else { return [] }
        if let s = String(data: data, encoding: .utf8), s == "null" { return [] }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return Array(obj.keys).sorted()
        }
        return []
    }

    /// GET the live notebook list AND the deleted-tombstone list.
    static func fetchNotebookList(completion: @escaping ([String], Set<String>) -> Void) {
        guard let liveURL = URL(string: "\(baseURL)/notebookList.json"),
              let deadURL = URL(string: "\(baseURL)/deletedNotebooks.json") else {
            completion([], []); return
        }
        URLSession.shared.dataTask(with: liveURL) { liveData, _, _ in
            let live = keysOfNode(liveData)
            URLSession.shared.dataTask(with: deadURL) { deadData, _, _ in
                completion(live, Set(keysOfNode(deadData)))
            }.resume()
        }.resume()
    }

    /// Register a notebook name so the other Mac will see it on next fetch.
    /// Also clears any old tombstone so a re-created name comes back to life.
    static func registerNotebook(_ name: String) {
        let nb = escapePath(name)
        if let url = URL(string: "\(baseURL)/notebookList/\(nb).json") {
            var req = URLRequest(url: url)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = "true".data(using: .utf8)
            URLSession.shared.dataTask(with: req).resume()
        }
        if let url = URL(string: "\(baseURL)/deletedNotebooks/\(nb).json") {
            var req = URLRequest(url: url)
            req.httpMethod = "DELETE"
            URLSession.shared.dataTask(with: req).resume()
        }
    }

    /// Remove a notebook: drop it from the list, delete its content, and leave
    /// a tombstone so the OTHER Mac deletes its local copy instead of
    /// re-registering it (which is what used to resurrect deleted notebooks).
    static func unregisterNotebook(_ name: String) {
        let nb = escapePath(name)
        for path in ["notebookList/\(nb).json", "notebooks/\(nb).json"] {
            guard let url = URL(string: "\(baseURL)/\(path)") else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "DELETE"
            URLSession.shared.dataTask(with: req).resume()
        }
        if let url = URL(string: "\(baseURL)/deletedNotebooks/\(nb).json") {
            var req = URLRequest(url: url)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = "true".data(using: .utf8)
            URLSession.shared.dataTask(with: req).resume()
        }
    }
}

// MARK: - Note Storage

class NoteStore: ObservableObject {
    @Published var text: String = ""
    @Published var currentDate: Date = Date()
    @Published var datesWithNotes: Set<DateComponents> = []
    @Published var notebooks: [String] = []
    @Published var currentNotebook: String = "Daily"

    private let baseDir: URL
    private var saveTask: DispatchWorkItem?
    private var fileWatcher: DispatchSourceFileSystemObject?
    private var lastSavedText: String = ""
    private var isReloadingFromDisk = false
    private var lastEditTime = Date.distantPast

    // MARK: - Firebase sync state
    private var firebasePollTimer: Timer?

    static let fileFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static let calendar = Calendar.current

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        baseDir = home.appendingPathComponent(".gsd")
        let fm = FileManager.default

        // Migrate from ~/.dailynote/ to ~/.gsd/
        let legacyDailyNote = home.appendingPathComponent(".dailynote")
        if fm.fileExists(atPath: legacyDailyNote.path) && !fm.fileExists(atPath: baseDir.path) {
            try? fm.moveItem(at: legacyDailyNote, to: baseDir)
        }

        try? fm.createDirectory(at: baseDir, withIntermediateDirectories: true)

        // Migrate from legacy ~/.daily/
        let legacyDir = home.appendingPathComponent(".daily")
        let dailyDir = baseDir.appendingPathComponent("Daily")
        if fm.fileExists(atPath: legacyDir.path) && !fm.fileExists(atPath: dailyDir.path) {
            try? fm.moveItem(at: legacyDir, to: dailyDir)
        }

        try? fm.createDirectory(at: dailyDir, withIntermediateDirectories: true)

        currentNotebook = loadLastNotebook()
        notebooks = scanNotebooks()
        if !notebooks.contains(currentNotebook) {
            currentNotebook = "Daily"
        }
        gsdCurrentNotebook = currentNotebook

        // Open on the logical "today" (day boundary is 4 AM, not midnight)
        currentDate = Self.logicalToday()

        // Carry unchecked tasks forward into today's file if 4 AM has passed
        performCarryForwardIfNeeded()

        // Load today's note, applying carry-forward template if empty
        let loaded = loadFile(for: currentDate)
        if loaded.isEmpty {
            text = generateCarryForward(for: currentDate)
            // Deliberately NOT saved/pushed here — the first Firebase fetch
            // decides whether remote content replaces this or we seed remote.
        } else {
            text = loaded
        }
        lastSavedText = text

        scanExistingNotes()
        startWatchingCurrentFile()
    }

    /// The logical "today" — the calendar day, but the boundary is 4 AM.
    /// Before 4 AM, the previous day is still considered current.
    static func logicalToday() -> Date {
        let now = Date()
        let hour = calendar.component(.hour, from: now)
        if hour < 4 {
            return calendar.date(byAdding: .day, value: -1, to: now) ?? now
        }
        return now
    }

    // MARK: - Notebook management

    var storageDir: URL {
        baseDir.appendingPathComponent(currentNotebook)
    }

    func scanNotebooks() -> [String] {
        let fm = FileManager.default
        guard
            let contents = try? fm.contentsOfDirectory(
                at: baseDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        else { return ["Daily"] }

        return contents.compactMap { url in
            var isDir: ObjCBool = false
            fm.fileExists(atPath: url.path, isDirectory: &isDir)
            return isDir.boolValue ? url.lastPathComponent : nil
        }.sorted()
    }

    func switchNotebook(to name: String) {
        save()
        currentNotebook = name
        gsdCurrentNotebook = name
        saveLastNotebook(name)

        let loaded = loadFile(for: currentDate)
        if loaded.isEmpty {
            text = generateCarryForward(for: currentDate)
            // Deliberately NOT saved/pushed here — the first Firebase fetch
            // decides whether remote content replaces this or we seed remote.
        } else {
            text = loaded
        }
        lastSavedText = text

        scanExistingNotes()
        startWatchingCurrentFile()
    }

    func createNotebook(name: String) {
        let dir = baseDir.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Marker keeps the directory non-empty for any FS / iCloud tidy-up.
        let marker = dir.appendingPathComponent(".gsd-keep")
        try? Data("gsd".utf8).write(to: marker)
        // Register in Firebase so the other Mac will see this notebook.
        FirebaseDB.registerNotebook(name)
        notebooks = scanNotebooks()
        switchNotebook(to: name)
    }

    /// Notebooks we just deleted — the Firebase poll could otherwise re-create
    /// them from a stale fetch before our DELETE propagates.
    private var recentlyDeleted: Set<String> = []

    func deleteNotebook(name: String) {
        guard name != "Daily" else { return }
        recentlyDeleted.insert(name)
        let dir = baseDir.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: dir)
        FirebaseDB.unregisterNotebook(name)
        notebooks = scanNotebooks()
        if currentNotebook == name {
            switchNotebook(to: "Daily")
        }
        // Retry a few times to defeat any race with a still-in-flight create/register
        // request (URLSession tasks aren't guaranteed to complete in order).
        for delay in [1.0, 3.0, 6.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                FirebaseDB.unregisterNotebook(name)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            self?.recentlyDeleted.remove(name)
        }
    }

    /// Pull the remote notebook list from Firebase and reconcile with local
    /// directories: any remote notebook we don't have locally gets a stub dir
    /// so it shows up in the picker.
    func syncNotebookListFromFirebase() {
        FirebaseDB.fetchNotebookList { [weak self] remoteList, tombstones in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let fm = FileManager.default
                var changed = false

                // Tombstoned notebooks: delete our local copy too, so this Mac
                // never re-registers a notebook the other Mac deleted.
                for name in tombstones where name != "Daily" {
                    let dir = self.baseDir.appendingPathComponent(name)
                    if fm.fileExists(atPath: dir.path) {
                        try? fm.removeItem(at: dir)
                        changed = true
                        if self.currentNotebook == name {
                            self.switchNotebook(to: "Daily")
                        }
                    }
                }

                for name in remoteList where name != "Daily" {
                    if self.recentlyDeleted.contains(name) { continue }
                    if tombstones.contains(name) { continue }
                    let dir = self.baseDir.appendingPathComponent(name)
                    if !fm.fileExists(atPath: dir.path) {
                        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                        try? Data("gsd".utf8).write(to: dir.appendingPathComponent(".gsd-keep"))
                        changed = true
                    }
                }
                let local = self.scanNotebooks()
                let remoteSet = Set(remoteList)
                for name in local where
                    name != "Daily" && !remoteSet.contains(name)
                    && !self.recentlyDeleted.contains(name) && !tombstones.contains(name)
                {
                    FirebaseDB.registerNotebook(name)
                }
                if changed {
                    self.notebooks = self.scanNotebooks()
                }
            }
        }
    }

    private func loadLastNotebook() -> String {
        let prefFile = baseDir.appendingPathComponent(".last-notebook")
        return
            (try? String(contentsOf: prefFile, encoding: .utf8).trimmingCharacters(
                in: .whitespacesAndNewlines)) ?? "Daily"
    }

    private func saveLastNotebook(_ name: String) {
        let prefFile = baseDir.appendingPathComponent(".last-notebook")
        try? name.write(to: prefFile, atomically: true, encoding: .utf8)
    }

    // MARK: - Date / file helpers

    var dateString: String {
        Self.fileFormatter.string(from: currentDate)
    }

    var isToday: Bool {
        Self.calendar.isDateInToday(currentDate)
    }

    var currentFilePath: URL {
        filePath(for: currentDate)
    }

    var wordCount: Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }

    var characterCount: Int {
        text.count
    }

    /// Weekly goals keeps ONE file per week instead of one per day.
    var isWeeklyNotebook: Bool { currentNotebook == "Weekly goals" }

    /// The Sunday that starts the week containing `date`.
    func weekStart(for date: Date) -> Date {
        let comps = Self.calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
        return Self.calendar.date(from: comps) ?? date
    }

    /// The date used for file names / Firebase keys — normalized to the
    /// week's start for the Weekly goals notebook.
    private func keyDate(for date: Date) -> Date {
        isWeeklyNotebook ? weekStart(for: date) : date
    }

    private func filePath(for date: Date) -> URL {
        let name = Self.fileFormatter.string(from: keyDate(for: date))
        return storageDir.appendingPathComponent("\(name).md")
    }

    func loadFile(for date: Date) -> String {
        let path = filePath(for: date)
        return (try? String(contentsOf: path, encoding: .utf8)) ?? ""
    }

    func save() {
        let path = filePath(for: currentDate)
        let dc = Self.calendar.dateComponents([.year, .month, .day], from: currentDate)

        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            text = generateCarryForward(for: currentDate)
        }
        // Don't write empty files — iCloud cleans them up and the notebook
        // ends up looking like it disappeared. Just leave any existing file alone.
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return
        }
        lastSavedText = text

        try? text.write(to: path, atomically: true, encoding: .utf8)
        datesWithNotes.insert(dc)

        // Push the whole doc to Firebase — but NEVER before the first fetch
        // for this view has landed, and never when connectivity has gone stale
        // (sleep/wake, network drop): stale pushes erase the other person's
        // edits. The poll refreshes lastFetchOK every ~2s while healthy.
        guard !gsdBuildOutdated, didInitialFetch, Date().timeIntervalSince(lastFetchOK) < 10 else { return }
        let dateKey = Self.fileFormatter.string(from: keyDate(for: currentDate))
        FirebaseDB.write(notebook: currentNotebook, dateKey: dateKey, content: text)
    }

    func scheduleSave() {
        lastEditTime = Date()
        saveTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            self?.save()
            self?.saveTask = nil
        }
        saveTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: task)
    }

    // MARK: - Firebase live sync (replaces file watching)

    /// True once we've heard back from Firebase for the currently-viewed note.
    /// Nothing (carry-forward, seeding) is allowed to PUSH until this is set —
    /// pushing before the first fetch is what used to overwrite the other
    /// person's edits whenever the app opened with stale local files.
    private var didInitialFetch = false
    /// Time of the last successful Firebase round-trip for the current view.
    /// save() refuses to push when this is stale (e.g. right after waking from
    /// sleep), so hours-old text can't overwrite the other person's edits.
    private var lastFetchOK = Date.distantPast

    /// Start polling Firebase for changes to the current date.
    func startWatchingCurrentFile() {
        stopWatchingCurrentFile()
        didInitialFetch = false
        lastFetchOK = .distantPast
        // Immediate fetch + notebook list sync
        fetchFromFirebaseAndUpdate()
        syncNotebookListFromFirebase()
        // Then every 2s while we're viewing this date
        firebasePollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.fetchFromFirebaseAndUpdate()
            self?.performCarryForwardIfNeeded()
            self?.syncNotebookListFromFirebase()
        }
    }

    func stopWatchingCurrentFile() {
        firebasePollTimer?.invalidate()
        firebasePollTimer = nil
    }

    /// Pull latest from Firebase. Remote is the source of truth: if the server
    /// has content, it replaces what we loaded from disk. Only when the server
    /// confirms it has NOTHING for this date do we seed it with our local text.
    /// Always runs (even mid-typing) so connectivity freshness stays current;
    /// the callback refuses to touch `text` while the user is editing.
    private func fetchFromFirebaseAndUpdate() {
        let dateKey = Self.fileFormatter.string(from: keyDate(for: currentDate))
        let notebook = currentNotebook
        FirebaseDB.fetch(notebook: notebook, dateKey: dateKey) { [weak self] remote, ok in
            DispatchQueue.main.async {
                guard let self = self, ok else { return }
                // Skip if the user switched notebooks/dates during the round-trip
                guard self.currentNotebook == notebook,
                      Self.fileFormatter.string(from: self.keyDate(for: self.currentDate)) == dateKey
                else { return }
                self.lastFetchOK = Date()

                guard let remote = remote else {
                    // Server confirmed: nothing stored for this date.
                    // Daily-today is NEVER seeded here — carry-forward is the
                    // only thing allowed to create today, otherwise the seeded
                    // template makes the day look "already started" and the
                    // carry-forward from yesterday gets skipped.
                    let todayKey = Self.fileFormatter.string(from: Self.logicalToday())
                    let isDailyToday = notebook == "Daily" && dateKey == todayKey
                    if !self.didInitialFetch, !isDailyToday, !gsdBuildOutdated,
                       !self.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        FirebaseDB.write(notebook: notebook, dateKey: dateKey, content: self.text)
                        self.lastSavedText = self.text
                    }
                    self.didInitialFetch = true
                    return
                }

                self.didInitialFetch = true
                if self.saveTask != nil { return }
                if Date().timeIntervalSince(self.lastEditTime) < 2.0 { return }
                if remote == self.text { return }
                if remote == self.lastSavedText { return }

                self.isReloadingFromDisk = true
                self.text = remote
                self.lastSavedText = remote
                try? remote.write(to: self.currentFilePath, atomically: true, encoding: .utf8)
                self.isReloadingFromDisk = false
            }
        }
    }

    // MARK: - Navigation

    func navigateTo(date: Date) {
        save()
        currentDate = date

        let loaded = loadFile(for: date)
        if loaded.isEmpty {
            text = generateCarryForward(for: date)
            // Deliberately NOT saved/pushed here — the first Firebase fetch
            // decides whether remote content replaces this or we seed remote.
        } else {
            text = loaded
        }
        lastSavedText = text
        startWatchingCurrentFile()
    }

    func goToPreviousDay() {
        let step = isWeeklyNotebook ? -7 : -1
        if let prev = Self.calendar.date(byAdding: .day, value: step, to: currentDate) {
            navigateTo(date: prev)
        }
    }

    func goToNextDay() {
        let step = isWeeklyNotebook ? 7 : 1
        if let next = Self.calendar.date(byAdding: .day, value: step, to: currentDate) {
            navigateTo(date: next)
        }
    }

    func goToToday() {
        performCarryForwardIfNeeded()
        navigateTo(date: Self.logicalToday())
    }

    func refreshIfNeeded() {
        if isToday { return }
    }

    func scanExistingNotes() {
        let dir = storageDir
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            var found = Set<DateComponents>()
            let fm = FileManager.default
            if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for file in files {
                    let name = file.deletingPathExtension().lastPathComponent
                    if let date = Self.fileFormatter.date(from: name) {
                        let dc = Self.calendar.dateComponents([.year, .month, .day], from: date)
                        found.insert(dc)
                    }
                }
            }
            DispatchQueue.main.async {
                self.datesWithNotes = found
            }
        }
    }

    func hasNote(for dateComponents: DateComponents) -> Bool {
        datesWithNotes.contains(dateComponents)
    }

    // MARK: - Carry-forward template

    /// Finds the most recent previous note (up to 30 days back).
    private func mostRecentPreviousNote(before date: Date) -> String? {
        for offset in 1...30 {
            guard let prevDate = Self.calendar.date(byAdding: .day, value: -offset, to: date) else {
                continue
            }
            let content = loadFile(for: prevDate)
            if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return content
            }
        }
        return nil
    }

    /// Extracts tasks from the "## Today" section if it exists, otherwise from the whole note.
    private func extractTasks(from text: String) -> (checked: [String], unchecked: [String]) {
        let lines = text.components(separatedBy: "\n")

        // Find "## Today" section bounds
        var sectionStart: Int? = nil
        var sectionEnd: Int? = nil

        for (i, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "## Today" {
                sectionStart = i + 1
            } else if sectionStart != nil && sectionEnd == nil && trimmed.hasPrefix("## ") {
                sectionEnd = i
            }
        }

        let searchLines: ArraySlice<String>
        if let start = sectionStart {
            searchLines = lines[start..<(sectionEnd ?? lines.count)]
        } else {
            searchLines = lines[0..<lines.count]
        }

        var checked: [String] = []
        var unchecked: [String] = []

        for line in searchLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ") {
                checked.append(String(trimmed.dropFirst(6)))
            } else if trimmed.hasPrefix("- [ ] ") {
                let task = String(trimmed.dropFirst(6))
                if !task.trimmingCharacters(in: .whitespaces).isEmpty {
                    unchecked.append(task)
                }
            }
        }

        return (checked, unchecked)
    }

    /// Blank Ayush/Rohit template used for any new day's file.
    /// The Python sync daemon handles 4 AM carry-forward of unchecked tasks.
    func generateCarryForward(for date: Date) -> String {
        switch currentNotebook {
        case "Daily":
            return """
            ## Ayush

            ### No Sleep

            ### Best Effort

            ## Rohit

            ### No Sleep

            ### Best Effort

            ## Eleanora

            ### No Sleep

            ### Best Effort

            """
        case "Weekly goals":
            return """
            Ayush:

            Rohit:

            Eleanora:

            """
        default:
            return ""
        }
    }

    /// At/after 4 AM each day, carry every unchecked task from the most recent
    /// previous day into today's file. Runs once per logical day (tracked in
    /// UserDefaults). Safe to call repeatedly.
    func performCarryForwardIfNeeded() {
        // Only the Daily notebook carries tasks between files. Weekly goals is
        // one file per week now — it persists all week and a new week simply
        // starts a fresh file (with the Ayush:/Rohit: template) automatically.
        guard currentNotebook == "Daily", !gsdBuildOutdated else { return }
        // Never run before the first fetch has synced today's remote state —
        // otherwise we'd merge from stale local files and push over the other
        // person's newer edits.
        guard didInitialFetch else { return }
        let today = Self.logicalToday()
        let todayKey = Self.fileFormatter.string(from: today)
        let trackerKey = "lastCarryForward_\(currentNotebook)"
        if UserDefaults.standard.string(forKey: trackerKey) == todayKey { return }

        // Carry-forward must run once per day GLOBALLY, not once per Mac.
        // Without this, the second person to open GSD each day would merge
        // THEIR stale yesterday-file into the already-groomed shared list —
        // resurrecting deleted tasks and erasing the first person's edits.
        // Never launch a second chain while one is running — the poll fires
        // every 2s and an overlapping late chain could push a version without
        // the user's just-typed edits.
        guard !carryForwardInFlight else { return }
        FirebaseDB.getFlag("carryDone/\(todayKey)") { [weak self] alreadyDone, ok in
            DispatchQueue.main.async {
                guard let self = self, ok, self.currentNotebook == "Daily" else { return }
                if alreadyDone {
                    UserDefaults.standard.set(todayKey, forKey: trackerKey)
                    return
                }
                guard UserDefaults.standard.string(forKey: trackerKey) != todayKey else { return }
                guard !self.carryForwardInFlight else { return }
                self.carryForwardInFlight = true
                self.runDailyCarryForward(today: today, todayKey: todayKey, trackerKey: trackerKey)
            }
        }
    }

    private var carryForwardInFlight = false

    /// Builds today from REMOTE data only. Local files on a Mac that hasn't
    /// been opened in days are stale — carrying forward from them resurrects
    /// tasks the other person already finished and erases their edits.
    private func runDailyCarryForward(today: Date, todayKey: String, trackerKey: String) {
        // 1. What does the server have for today?
        FirebaseDB.fetch(notebook: "Daily", dateKey: todayKey) { [weak self] remoteToday, ok in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard ok, self.currentNotebook == "Daily" else {
                    self.carryForwardInFlight = false
                    return
                }

                // Day already has real tasks (not just a template) → someone
                // already started it. Adopt it, mark done, never rewrite.
                if let remoteToday = remoteToday, _gsdHasTasks(remoteToday) {
                    self.carryForwardInFlight = false
                    FirebaseDB.setFlag("carryDone/\(todayKey)")
                    UserDefaults.standard.set(todayKey, forKey: trackerKey)
                    try? remoteToday.write(to: self.filePath(for: today), atomically: true, encoding: .utf8)
                    if Self.calendar.isDate(self.currentDate, inSameDayAs: today),
                       self.saveTask == nil,
                       Date().timeIntervalSince(self.lastEditTime) >= 2.0 {
                        self.text = remoteToday
                        self.lastSavedText = remoteToday
                    }
                    return
                }

                // 2. Fetch the most recent previous day FROM THE SERVER.
                self.fetchMostRecentRemoteDay(before: today, back: 1) { prevText, walkOK in
                    defer { self.carryForwardInFlight = false }
                    guard walkOK, self.currentNotebook == "Daily" else { return }

                    var todayText = remoteToday ?? self.generateCarryForward(for: today)
                    if todayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        todayText = self.generateCarryForward(for: today)
                    }
                    if let prevText = prevText {
                        let prevSecs = _gsdParseSections(prevText)
                        var carry: [String: [String]] = [:]
                        for (k, lines) in prevSecs {
                            carry[k] = lines.filter {
                                if _gsdTaskText($0) != nil, !_gsdIsChecked($0) { return true }
                                return false
                            }
                        }
                        todayText = mergeNotes(todayText, _gsdSerialize(carry))
                    }

                    try? todayText.write(to: self.filePath(for: today), atomically: true, encoding: .utf8)
                    UserDefaults.standard.set(todayKey, forKey: trackerKey)
                    FirebaseDB.write(notebook: "Daily", dateKey: todayKey, content: todayText)
                    FirebaseDB.setFlag("carryDone/\(todayKey)")

                    if Self.calendar.isDate(self.currentDate, inSameDayAs: today),
                       self.saveTask == nil,
                       Date().timeIntervalSince(self.lastEditTime) >= 2.0 {
                        self.text = todayText
                        self.lastSavedText = todayText
                    }
                }
            }
        }
    }

    /// Walk back day by day (up to 10) fetching each date from Firebase,
    /// returning the first one that contains actual tasks. completion's second
    /// argument is false when a network error interrupted the walk — in that
    /// case the caller must NOT conclude "no history" and should retry later.
    private func fetchMostRecentRemoteDay(
        before today: Date, back: Int,
        completion: @escaping (String?, Bool) -> Void
    ) {
        guard back <= 10,
              let d = Self.calendar.date(byAdding: .day, value: -back, to: today) else {
            completion(nil, true)
            return
        }
        let key = Self.fileFormatter.string(from: d)
        FirebaseDB.fetch(notebook: "Daily", dateKey: key) { [weak self] remote, ok in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard ok else { completion(nil, false); return }
                if let remote = remote, _gsdHasTasks(remote) {
                    completion(remote, true)
                } else {
                    self.fetchMostRecentRemoteDay(before: today, back: back + 1, completion: completion)
                }
            }
        }
    }

    // MARK: - Checkbox toggling

    func toggleCheckbox(atLine lineIndex: Int) {
        var lines = text.components(separatedBy: "\n")
        guard lineIndex < lines.count else { return }

        let line = lines[lineIndex]
        if line.contains("- [ ]") {
            lines[lineIndex] = line.replacingOccurrences(of: "- [ ]", with: "- [x]")
        } else if line.contains("- [x]") || line.contains("- [X]") {
            lines[lineIndex] = line
                .replacingOccurrences(of: "- [x]", with: "- [ ]")
                .replacingOccurrences(of: "- [X]", with: "- [ ]")
        }
        text = lines.joined(separator: "\n")
        scheduleSave()
    }

    // MARK: - Add task

    func addTask(_ taskText: String) {
        let newTask = "- [ ] \(taskText)"
        var lines = text.components(separatedBy: "\n")

        // Try to insert into "## Today" section
        if let todayIndex = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces) == "## Today"
        }) {
            var insertAt = todayIndex + 1
            for i in (todayIndex + 1)..<lines.count {
                let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("## ") { break }
                insertAt = i + 1
            }
            // Back up past trailing blank lines
            while insertAt > todayIndex + 1
                && lines[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty
            {
                insertAt -= 1
            }
            lines.insert(newTask, at: insertAt)
        } else {
            // No "## Today" — append to end
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.append(newTask)
            } else {
                lines = ["## Today", newTask]
            }
        }

        text = lines.joined(separator: "\n")
        scheduleSave()
    }

    // MARK: - Toolbar actions

    func openInDefaultEditor() {
        save()
        let path = currentFilePath
        if !FileManager.default.fileExists(atPath: path.path) {
            try? "".write(to: path, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(path)
    }

    func revealInFinder() {
        save()
        let path = currentFilePath
        if FileManager.default.fileExists(atPath: path.path) {
            NSWorkspace.shared.activateFileViewerSelecting([path])
        } else {
            NSWorkspace.shared.open(storageDir)
        }
    }

    func copyContents() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Search

    func search(query: String) -> [SearchResult] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: storageDir, includingPropertiesForKeys: nil)
        else { return [] }

        let lowered = query.lowercased()
        var results: [SearchResult] = []

        for file in files.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
            let name = file.deletingPathExtension().lastPathComponent
            guard let date = Self.fileFormatter.date(from: name) else { continue }
            guard let content = try? String(contentsOf: file, encoding: .utf8) else { continue }

            let matching = content.components(separatedBy: "\n")
                .filter { $0.lowercased().contains(lowered) }
                .map { $0.trimmingCharacters(in: .whitespaces) }

            if !matching.isEmpty {
                results.append(
                    SearchResult(
                        date: date,
                        dateString: name,
                        matchingLines: Array(matching.prefix(3))
                    ))
            }
        }

        return results
    }
}

struct SearchResult: Identifiable {
    let id = UUID()
    let date: Date
    let dateString: String
    let matchingLines: [String]
}

// MARK: - Main View

struct NoteView: View {
    @StateObject private var store = NoteStore()
    @ObservedObject private var popoverState = PopoverState.shared
    @State private var showingCalendar = false
    @State private var editingRaw = false
    @State private var showingNewNotebook = false
    @State private var newNotebookName = ""
    @State private var showingDeleteConfirm = false
    @State private var searchMode = false
    @State private var searchQuery = ""
    @State private var launchAtLogin = LaunchAtLogin.isEnabled

    var body: some View {
        VStack(spacing: 0) {
            // Top bar: notebook picker + search + overflow menu
            HStack(spacing: 8) {
                Menu {
                    ForEach(store.notebooks, id: \.self) { name in
                        Button(action: { store.switchNotebook(to: name) }) {
                            HStack {
                                Text(name)
                                if name == store.currentNotebook {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Button("New Notebook...") {
                        newNotebookName = ""
                        showingNewNotebook = true
                    }
                    if store.currentNotebook != "Daily" {
                        Button("Delete \"\(store.currentNotebook)\"...", role: .destructive) {
                            // Small delay so the Menu closes before the sheet opens
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                                showingDeleteConfirm = true
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                            .font(.system(size: 11))
                        Text(store.currentNotebook)
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundColor(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                Spacer()

                Button(action: { popoverState.sticky.toggle() }) {
                    Image(systemName: popoverState.sticky ? "pin.fill" : "pin")
                        .font(.system(size: 13))
                        .foregroundColor(popoverState.sticky ? .accentColor : .secondary)
                        .rotationEffect(.degrees(popoverState.sticky ? -30 : 0))
                }
                .buttonStyle(.plain)
                .help(popoverState.sticky ? "Unpin (close on outside click)" : "Pin (stay open)")

                Button(action: { searchMode.toggle(); if !searchMode { searchQuery = "" } }) {
                    Image(systemName: searchMode ? "xmark" : "magnifyingglass")
                        .font(.system(size: 13))
                        .foregroundColor(searchMode ? .accentColor : .secondary)
                }
                .buttonStyle(.plain)
                .help(searchMode ? "Close search" : "Search")

                // Overflow menu
                Menu {
                    Button(action: { store.openInDefaultEditor() }) {
                        Label("Open in Editor", systemImage: "arrow.up.forward.square")
                    }
                    Button(action: { store.revealInFinder() }) {
                        Label("Reveal in Finder", systemImage: "folder")
                    }
                    Button(action: { store.copyContents() }) {
                        Label("Copy Contents", systemImage: "doc.on.doc")
                    }

                    Toggle(isOn: $editingRaw) {
                        Label("Edit Markdown", systemImage: "pencil.line")
                    }

                    Divider()

                    Toggle("Launch at Login", isOn: Binding(
                        get: { launchAtLogin },
                        set: { newValue in
                            LaunchAtLogin.toggle()
                            launchAtLogin = newValue
                        }
                    ))

                    Divider()

                    Button("Quit GSD") {
                        NSApp.terminate(nil)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13))
                        .foregroundColor(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)

            if searchMode {
                SearchView(store: store, query: $searchQuery, searchMode: $searchMode)
            } else {
                // Date header
                HStack(spacing: 8) {
                    Button(action: { store.goToPreviousDay() }) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 14, weight: .medium))
                    }
                    .buttonStyle(.plain)

                    Button(action: { showingCalendar.toggle() }) {
                        Text(formattedDate())
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.primary)
                            .contentTransition(.numericText())
                            .animation(.easeInOut(duration: 0.2), value: store.dateString)
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showingCalendar) {
                        CalendarPickerView(store: store, isPresented: $showingCalendar)
                    }

                    Button(action: { store.goToNextDay() }) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 14, weight: .medium))
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    if !store.isToday {
                        Button(action: { store.goToToday() }) {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(.accentColor)
                        }
                        .buttonStyle(.plain)
                        .help("Back to today")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)

                Divider()

                // Content area
                if editingRaw {
                    TextEditor(text: $store.text)
                        .font(.system(.body, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .onChange(of: store.text) { _ in
                            store.scheduleSave()
                        }
                } else {
                    RichEditorView(store: store)
                }

                // Footer
                HStack {
                    Text("\(store.wordCount) words")
                        .font(.system(size: 10))
                        .foregroundColor(Color(nsColor: .tertiaryLabelColor))
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 3)
            }
        }
        .frame(width: 400, height: 500)
        .background(.ultraThinMaterial)
        .onAppear {
            store.refreshIfNeeded()
            store.scanExistingNotes()
        }
        .sheet(isPresented: $showingNewNotebook) {
            NewNotebookSheet(
                name: $newNotebookName,
                isPresented: $showingNewNotebook,
                onCreate: { name in
                    store.createNotebook(name: name)
                }
            )
        }
        .confirmationDialog(
            "Delete \"\(store.currentNotebook)\"? This can't be undone.",
            isPresented: $showingDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete Notebook", role: .destructive) {
                store.deleteNotebook(name: store.currentNotebook)
            }
            Button("Cancel", role: .cancel) { }
        }
    }

    private func formattedDate() -> String {
        let cal = Calendar.current
        let date = store.currentDate

        // Weekly goals shows the week, not the day.
        if store.isWeeklyNotebook {
            let start = store.weekStart(for: date)
            let f = DateFormatter()
            if cal.component(.year, from: start) == cal.component(.year, from: Date()) {
                f.dateFormat = "MMMM d"
            } else {
                f.dateFormat = "MMMM d, yyyy"
            }
            return "Week of \(f.string(from: start))"
        }

        if cal.isDateInToday(date) { return "Today" }
        if cal.isDateInYesterday(date) { return "Yesterday" }

        let daysAgo = cal.dateComponents([.day], from: date, to: Date()).day ?? 999
        if daysAgo > 0 && daysAgo < 7 {
            let f = DateFormatter()
            f.dateFormat = "EEEE"
            return f.string(from: date)
        }

        let f = DateFormatter()
        if cal.component(.year, from: date) == cal.component(.year, from: Date()) {
            f.dateFormat = "MMM d"
        } else {
            f.dateFormat = "MMM d, yyyy"
        }
        return f.string(from: date)
    }
}

// MARK: - Search View

struct SearchView: View {
    @ObservedObject var store: NoteStore
    @Binding var query: String
    @Binding var searchMode: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Search field
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                TextField("Search notes...", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            Divider()

            // Results
            let results = store.search(query: query)

            if query.isEmpty {
                Spacer()
                Text("Type to search across all notes")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
            } else if results.isEmpty {
                Spacer()
                Text("No results")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(results) { result in
                            Button(action: {
                                store.navigateTo(date: result.date)
                                searchMode = false
                                query = ""
                            }) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(formatResultDate(result.date))
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(.primary)

                                    ForEach(result.matchingLines, id: \.self) { line in
                                        Text(line)
                                            .font(.system(size: 11))
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Divider()
                                .padding(.leading, 16)
                        }
                    }
                }
            }
        }
    }

    private func formatResultDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE, MMMM d, yyyy"
        return formatter.string(from: date)
    }
}

// MARK: - New Notebook Sheet

struct NewNotebookSheet: View {
    @Binding var name: String
    @Binding var isPresented: Bool
    var onCreate: (String) -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text("New Notebook")
                .font(.headline)

            TextField("Notebook name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit { create() }

            HStack {
                Button("Cancel") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Create") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 280)
    }

    private func create() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onCreate(trimmed)
        isPresented = false
    }
}


// MARK: - Markdown Note Editor

/// Applies live markdown formatting to an NSTextStorage.
class MarkdownStyler: NSObject, NSTextStorageDelegate {

    static let baseFont = NSFont.systemFont(ofSize: 14, weight: .regular)
    static let h1Font = NSFont.systemFont(ofSize: 24, weight: .bold)
    static let h2Font = NSFont.systemFont(ofSize: 18, weight: .bold)
    static let h3Font = NSFont.systemFont(ofSize: 15, weight: .semibold)
    static let markerColor = NSColor.tertiaryLabelColor
    static let checkedColor = NSColor.secondaryLabelColor

    static let boldPattern = try! NSRegularExpression(pattern: "\\*\\*(.+?)\\*\\*")
    static let italicPattern = try! NSRegularExpression(
        pattern: "(?<!\\*)\\*(?!\\*)(.+?)(?<!\\*)\\*(?!\\*)")

    func textStorage(
        _ textStorage: NSTextStorage,
        didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters) else { return }
        applyMarkdown(to: textStorage)
    }

    func applyMarkdown(to storage: NSTextStorage) {
        let full = NSRange(location: 0, length: storage.length)
        guard full.length > 0 else { return }
        let string = storage.string as NSString

        let baseParagraph = NSMutableParagraphStyle()
        baseParagraph.lineSpacing = 5
        baseParagraph.paragraphSpacing = 2

        storage.addAttributes([
            .font: Self.baseFont,
            .foregroundColor: NSColor.labelColor,
            .strikethroughStyle: 0,
            .paragraphStyle: baseParagraph,
        ], range: full)

        // Process each line
        string.enumerateSubstrings(
            in: full, options: [.byLines, .substringNotRequired]
        ) { _, lineRange, _, _ in
            self.styleLine(in: storage, range: lineRange)
        }

        // Inline formatting across full text
        applyInlineFormatting(to: storage)
    }

    private func styleLine(in storage: NSTextStorage, range: NSRange) {
        let string = storage.string as NSString
        let line = string.substring(with: range)
        let trimmed = line.trimmingCharacters(in: .whitespaces)

        // Headers
        if trimmed.hasPrefix("### ") {
            applyHeader(storage, range: range, line: line, prefix: "### ", font: Self.h3Font, spacingBefore: 6, hideMarker: false)
        } else if trimmed.hasPrefix("## ") {
            applyHeader(storage, range: range, line: line, prefix: "## ", font: Self.h2Font, spacingBefore: 10, hideMarker: true)
        } else if trimmed.hasPrefix("# ") {
            applyHeader(storage, range: range, line: line, prefix: "# ", font: Self.h1Font, spacingBefore: 12, hideMarker: false)
        }
        // Divider
        else if trimmed == "---" || trimmed == "***" || trimmed == "___" {
            storage.addAttribute(.foregroundColor, value: Self.markerColor, range: range)
        }
        // Checked checkbox
        else if trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ") {
            let prefix = trimmed.hasPrefix("- [x] ") ? "- [x] " : "- [X] "
            if let pr = markerRange(in: line, prefix: prefix, baseLocation: range.location) {
                storage.addAttribute(.foregroundColor, value: NSColor.systemGreen.withAlphaComponent(0.7), range: pr)
                storage.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: 15, weight: .medium), range: pr)
                storage.addAttribute(.cursor, value: NSCursor.pointingHand, range: pr)
            }
            let prefixLen = prefix.count
            let leadingSpaces = line.count - line.drop(while: { $0 == " " }).count
            let textStart = range.location + leadingSpaces + prefixLen
            let textLen = range.location + range.length - textStart
            if textLen > 0 {
                let textRange = NSRange(location: textStart, length: textLen)
                storage.addAttribute(.foregroundColor, value: Self.checkedColor, range: textRange)
                storage.addAttribute(
                    .strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: textRange)
                storage.addAttribute(.strikethroughColor, value: Self.checkedColor, range: textRange)
            }
        }
        // Unchecked checkbox
        else if trimmed.hasPrefix("- [ ] ") {
            if let pr = markerRange(in: line, prefix: "- [ ] ", baseLocation: range.location) {
                storage.addAttribute(.foregroundColor, value: NSColor.systemOrange, range: pr)
                storage.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: 15, weight: .medium), range: pr)
                storage.addAttribute(.cursor, value: NSCursor.pointingHand, range: pr)
            }
        }
        // Bullet — use secondaryLabelColor so the dash stays legible on
        // translucent popover backgrounds (tertiaryLabelColor was so faint it
        // looked white/invisible on .ultraThinMaterial).
        else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
            if let pr = markerRange(
                in: line, prefix: String(trimmed.prefix(2)), baseLocation: range.location)
            {
                storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: pr)
            }
        }
    }

    private func applyHeader(
        _ storage: NSTextStorage, range: NSRange, line: String,
        prefix: String, font: NSFont, spacingBefore: CGFloat,
        hideMarker: Bool = false
    ) {
        storage.addAttribute(.font, value: font, range: range)
        if let pr = markerRange(in: line, prefix: prefix, baseLocation: range.location) {
            if hideMarker {
                // Hide the marker visually but keep the characters in the file.
                storage.addAttribute(.foregroundColor, value: NSColor.clear, range: pr)
                storage.addAttribute(.font, value: NSFont.systemFont(ofSize: 0.1), range: pr)
            } else {
                storage.addAttribute(.foregroundColor, value: Self.markerColor, range: pr)
                storage.addAttribute(.font, value: NSFont.systemFont(ofSize: 13, weight: .regular), range: pr)
            }
        }
        let para = NSMutableParagraphStyle()
        para.paragraphSpacingBefore = spacingBefore
        para.lineSpacing = 4
        para.paragraphSpacing = 2
        storage.addAttribute(.paragraphStyle, value: para, range: range)
    }

    private func markerRange(in line: String, prefix: String, baseLocation: Int) -> NSRange? {
        let ns = line as NSString
        let r = ns.range(of: prefix)
        guard r.location != NSNotFound else { return nil }
        return NSRange(location: baseLocation + r.location, length: r.length)
    }

    private func applyInlineFormatting(to storage: NSTextStorage) {
        let full = NSRange(location: 0, length: storage.length)
        let string = storage.string

        // Bold: **text**
        for match in Self.boldPattern.matches(in: string, range: full).reversed() {
            let matchRange = match.range
            let content = match.range(at: 1)
            guard content.location != NSNotFound else { continue }

            if let existing = storage.attribute(.font, at: content.location, effectiveRange: nil)
                as? NSFont
            {
                let bold = NSFontManager.shared.convert(existing, toHaveTrait: .boldFontMask)
                storage.addAttribute(.font, value: bold, range: content)
            }
            let openMarker = NSRange(location: matchRange.location, length: 2)
            let closeMarker = NSRange(
                location: matchRange.location + matchRange.length - 2, length: 2)
            storage.addAttribute(.foregroundColor, value: Self.markerColor, range: openMarker)
            storage.addAttribute(.foregroundColor, value: Self.markerColor, range: closeMarker)
        }

        // Italic: *text* (not adjacent to other *)
        for match in Self.italicPattern.matches(in: string, range: full).reversed() {
            let matchRange = match.range
            let content = match.range(at: 1)
            guard content.location != NSNotFound else { continue }

            if let existing = storage.attribute(.font, at: content.location, effectiveRange: nil)
                as? NSFont
            {
                let italic = NSFontManager.shared.convert(existing, toHaveTrait: .italicFontMask)
                storage.addAttribute(.font, value: italic, range: content)
            }
            let openMarker = NSRange(location: matchRange.location, length: 1)
            let closeMarker = NSRange(
                location: matchRange.location + matchRange.length - 1, length: 1)
            storage.addAttribute(.foregroundColor, value: Self.markerColor, range: openMarker)
            storage.addAttribute(.foregroundColor, value: Self.markerColor, range: closeMarker)
        }
    }
}

/// Custom NSTextView with checkbox clicks, Cmd+B/I, and Enter continuation.
class MarkdownNSTextView: NSTextView {
    var onCheckboxToggle: ((NSRange) -> Void)?

    // Is the cursor's line inside a "### " subsection?
    private func isInsideSubsection(lineLocation: Int) -> Bool {
        // Weekly goals: entire notebook is a flat checklist.
        if gsdCurrentNotebook == "Weekly goals" { return true }
        let allLines = self.string.components(separatedBy: "\n")
        var charSoFar = 0
        var currentLineIdx = 0
        for (i, l) in allLines.enumerated() {
            if charSoFar + l.count >= lineLocation { currentLineIdx = i; break }
            charSoFar += l.count + 1
        }
        if currentLineIdx == 0 { return false }
        for i in stride(from: currentLineIdx - 1, through: 0, by: -1) {
            let t = allLines[i].trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("##") { return true }
        }
        return false
    }

    // Auto-expand "- " to "- [ ] " when typed inside a subsection.
    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        guard let s = string as? String, s == " " else { return }
        let ns = self.string as NSString
        let cursor = selectedRange().location
        guard cursor > 0, cursor <= ns.length else { return }
        let lineRange = ns.lineRange(for: NSRange(location: max(0, cursor - 1), length: 0))
        let line = ns.substring(with: lineRange).trimmingCharacters(in: .newlines)
        guard line.trimmingCharacters(in: .whitespaces) == "-",
              isInsideSubsection(lineLocation: lineRange.location) else { return }
        let dashRange = (line as NSString).range(of: "- ")
        guard dashRange.location != NSNotFound else { return }
        let abs = NSRange(location: lineRange.location + dashRange.location, length: dashRange.length)
        if shouldChangeText(in: abs, replacementString: "- [ ] ") {
            replaceCharacters(in: abs, with: "- [ ] ")
            didChangeText()
            setSelectedRange(NSRange(location: abs.location + 6, length: 0))
        }
    }

    // MARK: Checkbox click detection

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let index = characterIndexForInsertion(at: point)
        let string = self.string as NSString

        if index < string.length {
            let lineRange = string.lineRange(
                for: NSRange(location: min(index, string.length - 1), length: 0))
            let line = string.substring(with: lineRange)
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)

            if trimmed.hasPrefix("- [ ]") || trimmed.hasPrefix("- [x]")
                || trimmed.hasPrefix("- [X]")
            {
                let offsetInLine = index - lineRange.location
                if offsetInLine < 6 {
                    onCheckboxToggle?(lineRange)
                    return
                }
            }
        }

        super.mouseDown(with: event)
    }

    // MARK: Keyboard shortcuts (Cmd+C/V/X/Z/A/B/I)

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command),
            let rawChars = event.charactersIgnoringModifiers
        else {
            return super.performKeyEquivalent(with: event)
        }

        // `charactersIgnoringModifiers` keeps Shift applied, so Cmd+Shift+Z
        // arrives as "Z" — lowercase so redo matches the "z" branch below.
        let chars = rawChars.lowercased()

        // Standard editing shortcuts — must be handled explicitly because
        // SwiftUI's hosting layer can swallow them before NSTextView sees them.
        switch chars {
        case "c":
            copy(nil)
            return true
        case "x":
            cut(nil)
            return true
        case "v":
            pasteAsPlainText(nil)
            return true
        case "a":
            selectAll(nil)
            return true
        case "z":
            if event.modifierFlags.contains(.shift) {
                undoManager?.redo()
            } else {
                undoManager?.undo()
            }
            return true
        default:
            break
        }

        // Markdown formatting shortcuts
        let prefix: String
        let suffix: String

        switch chars {
        case "b": prefix = "**"; suffix = "**"
        case "i": prefix = "*"; suffix = "*"
        default: return super.performKeyEquivalent(with: event)
        }

        let range = selectedRange()
        let ns = self.string as NSString

        if range.length == 0 {
            let insert = prefix + suffix
            insertText(insert, replacementRange: range)
            setSelectedRange(NSRange(location: range.location + prefix.count, length: 0))
        } else {
            let selected = ns.substring(with: range)
            let pLen = prefix.count
            let sLen = suffix.count

            // Toggle off if already wrapped
            if range.location >= pLen
                && (range.location + range.length + sLen) <= ns.length
            {
                let before = ns.substring(
                    with: NSRange(location: range.location - pLen, length: pLen))
                let after = ns.substring(
                    with: NSRange(location: range.location + range.length, length: sLen))
                if before == prefix && after == suffix {
                    let fullRange = NSRange(
                        location: range.location - pLen, length: range.length + pLen + sLen)
                    if shouldChangeText(in: fullRange, replacementString: selected) {
                        replaceCharacters(in: fullRange, with: selected)
                        didChangeText()
                    }
                    setSelectedRange(
                        NSRange(location: range.location - pLen, length: selected.count))
                    return true
                }
            }

            // Wrap selection
            let replacement = prefix + selected + suffix
            if shouldChangeText(in: range, replacementString: replacement) {
                replaceCharacters(in: range, with: replacement)
                didChangeText()
            }
            setSelectedRange(NSRange(location: range.location + pLen, length: selected.count))
        }

        return true
    }

    // MARK: Enter – continue checkboxes / bullets

    override func insertNewline(_ sender: Any?) {
        let ns = self.string as NSString
        let cursor = selectedRange().location
        guard cursor <= ns.length else {
            super.insertNewline(sender)
            return
        }

        let lineRange = ns.lineRange(for: NSRange(location: min(cursor, max(ns.length - 1, 0)), length: 0))
        let line = ns.substring(with: lineRange).trimmingCharacters(in: .newlines)
        let trimmed = line.trimmingCharacters(in: .whitespaces)

        // Checkbox continuation — handle both "- [ ] foo" (text) and "- [ ]" (empty,
        // since trimming removes the trailing space and we'd otherwise fall through
        // to the bullet branch and inject a stray "- ").
        let isCheckboxLine =
            trimmed.hasPrefix("- [ ]") || trimmed.hasPrefix("- [x]") || trimmed.hasPrefix("- [X]")
        if isCheckboxLine {
            let taskText = trimmed.count > 5
                ? String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces) : ""
            if taskText.isEmpty {
                let prefixRange = (line as NSString).range(of: trimmed)
                if prefixRange.location != NSNotFound {
                    let abs = NSRange(
                        location: lineRange.location + prefixRange.location,
                        length: prefixRange.length)
                    if shouldChangeText(in: abs, replacementString: "") {
                        replaceCharacters(in: abs, with: "")
                        didChangeText()
                    }
                }
                return
            }
            super.insertNewline(sender)
            insertText("- [ ] ", replacementRange: selectedRange())
            return
        }

        // Bullet continuation
        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
            let content = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            if content.isEmpty {
                let prefixRange = (line as NSString).range(of: trimmed)
                if prefixRange.location != NSNotFound {
                    let abs = NSRange(
                        location: lineRange.location + prefixRange.location,
                        length: prefixRange.length)
                    if shouldChangeText(in: abs, replacementString: "") {
                        replaceCharacters(in: abs, with: "")
                        didChangeText()
                    }
                }
                return
            }
            let bulletPrefix = String(trimmed.prefix(2))
            super.insertNewline(sender)
            insertText(bulletPrefix, replacementRange: selectedRange())
            return
        }

        // Auto-insert a checkbox when pressing Return inside a "### " subsection.
        if isInsideSubsection(lineLocation: lineRange.location) {
            super.insertNewline(sender)
            insertText("- [ ] ", replacementRange: selectedRange())
            return
        }

        super.insertNewline(sender)
    }
}

/// Sorts contiguous blocks of checkbox lines: unchecked first, checked last.
/// Preserves relative order within each group (stable partition).
/// Converts markdown checkbox syntax to visual circles for display.
///   `- [ ] task` → `○ task`    `- [x] task` → `● task`
private func displayText(from storage: String) -> String {
    storage.components(separatedBy: "\n").map { line in
        if line.hasPrefix("- [x] ") || line.hasPrefix("- [X] ") {
            return "● " + String(line.dropFirst(6))
        } else if line.hasPrefix("- [ ] ") {
            return "○ " + String(line.dropFirst(6))
        }
        return line
    }.joined(separator: "\n")
}

/// Converts visual circles back to markdown checkbox syntax for storage.
private func storageText(from display: String) -> String {
    display.components(separatedBy: "\n").map { line in
        if line.hasPrefix("● ") {
            return "- [x] " + String(line.dropFirst(2))
        } else if line.hasPrefix("○ ") {
            return "- [ ] " + String(line.dropFirst(2))
        }
        return line
    }.joined(separator: "\n")
}

// MARK: - Note merging (handles concurrent iCloud edits without losing data)

private let _gsdSectionOrder = [
    "Ayush/No Sleep", "Ayush/Best Effort",
    "Rohit/No Sleep", "Rohit/Best Effort",
    "Eleanora/No Sleep", "Eleanora/Best Effort",
]

// MARK: - Weekly goals notebook (## Ayush / ## Rohit, no sub-sections)

private let _gsdWeeklySectionOrder = ["Ayush", "Rohit", "Eleanora"]

private func _gsdParseWeeklySections(_ text: String) -> [String: [String]] {
    var result: [String: [String]] = [:]
    var key = ""
    for line in text.components(separatedBy: "\n") {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t == "## Ayush" { key = "Ayush"; result[key] = []; continue }
        if t == "## Rohit" { key = "Rohit"; result[key] = []; continue }
        if t == "## Eleanora" { key = "Eleanora"; result[key] = []; continue }
        if t.hasPrefix("## ") { key = ""; continue }
        if !key.isEmpty { result[key, default: []].append(line) }
    }
    return result
}

private func _gsdSerializeWeekly(_ sections: [String: [String]]) -> String {
    var output = ""
    for key in _gsdWeeklySectionOrder {
        output += "## \(key)\n\n"
        for line in sections[key] ?? [] { output += line + "\n" }
        output += "\n"
    }
    return output
}

func mergeWeeklyNotes(_ mine: String, _ theirs: String) -> String {
    let mineSecs = _gsdParseWeeklySections(mine)
    let theirSecs = _gsdParseWeeklySections(theirs)
    var output = ""
    for key in _gsdWeeklySectionOrder {
        output += "## \(key)\n\n"
        var order: [String] = []
        var checked: [String: Bool] = [:]
        for line in (mineSecs[key] ?? []) + (theirSecs[key] ?? []) {
            guard let tt = _gsdTaskText(line), !tt.isEmpty else { continue }
            let normalized = tt.lowercased()
            if checked[normalized] == nil {
                order.append(tt)
                checked[normalized] = _gsdIsChecked(line)
            } else if _gsdIsChecked(line) {
                checked[normalized] = true
            }
        }
        for tt in order {
            let isOn = checked[tt.lowercased()] ?? false
            output += "- [\(isOn ? "x" : " ")] \(tt)\n"
        }
        output += "\n"
    }
    return output
}

/// Parse a Daily note into "Person/Section" -> list of task lines.
/// ANY "## Name" header starts a new person — names are never hardcoded here.
/// (An older build only knew fixed names; it read "## Eleanora" as "still
/// Rohit", so her tasks overwrote his and her section vanished.)
private func _gsdParseSections(_ text: String) -> [String: [String]] {
    _gsdParseSectionsOrdered(text).sections
}

private func _gsdParseSectionsOrdered(_ text: String) -> (sections: [String: [String]], order: [String]) {
    var result: [String: [String]] = [:]
    var order: [String] = []
    var person = ""
    var key = ""
    func open(_ k: String) {
        // Never wipe a section we've already seen (duplicate headers append).
        if result[k] == nil { result[k] = []; order.append(k) }
        key = k
    }
    for line in text.components(separatedBy: "\n") {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("#### ") {
            key = ""
            if t == "#### Weekly goal", !person.isEmpty { open(person + "/Weekly goal") }
            continue
        }
        if t.hasPrefix("### ") {
            key = ""
            guard !person.isEmpty else { continue }
            let sub = String(t.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            if sub == "No Sleep" || sub == "Best Effort" { open(person + "/" + sub) }
            continue
        }
        if t.hasPrefix("## ") {
            person = String(t.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            key = ""
            continue
        }
        if !key.isEmpty { result[key, default: []].append(line) }
    }
    return (result, order)
}

/// Section keys to write, in display order: the standard people first, then
/// anyone else found in the given notes (so an unknown person is preserved,
/// never dropped or merged into someone else).
private func _gsdKeyOrder(_ orders: [[String]]) -> [String] {
    var out = _gsdSectionOrder
    for order in orders {
        for k in order where !out.contains(k) {
            let person = k.components(separatedBy: "/")[0]
            // Keep a person's sections together.
            if let lastIdx = out.lastIndex(where: { $0.hasPrefix(person + "/") }) {
                out.insert(k, at: lastIdx + 1)
            } else {
                out.append(k)
            }
        }
    }
    return out
}

/// Serialize section -> raw lines back into an Ayush/Rohit note.
private func _gsdSerialize(_ sections: [String: [String]]) -> String {
    var output = ""
    var lastPerson = ""
    let keys = _gsdKeyOrder([Array(sections.keys).sorted()])
    for key in keys {
        let parts = key.components(separatedBy: "/")
        let person = parts[0], sub = parts[1]
        if person != lastPerson { output += "## \(person)\n\n"; lastPerson = person }
        let headerMark = sub == "Weekly goal" ? "#### " : "### "
        output += "\(headerMark)\(sub)\n"
        for line in sections[key] ?? [] { output += line + "\n" }
        output += "\n"
    }
    return output
}

/// True when the note contains at least one real checkbox task — a bare
/// template ("## Ayush / ### No Sleep / ...") does NOT count as content.
func _gsdHasTasks(_ text: String) -> Bool {
    text.components(separatedBy: "\n").contains { _gsdTaskText($0) != nil }
}

private func _gsdTaskText(_ line: String) -> String? {
    let t = line.trimmingCharacters(in: .whitespaces)
    if t.hasPrefix("- [ ] ") || t.hasPrefix("- [x] ") || t.hasPrefix("- [X] ") {
        return String(t.dropFirst(6)).trimmingCharacters(in: .whitespaces)
    }
    return nil
}

private func _gsdIsChecked(_ line: String) -> Bool {
    let t = line.trimmingCharacters(in: .whitespaces)
    return t.hasPrefix("- [x] ") || t.hasPrefix("- [X] ")
}

/// Merge two versions of an Ayush/Rohit note. Union of all tasks per section —
/// nothing is lost. A task checked in either version stays checked.
func mergeNotes(_ mine: String, _ theirs: String) -> String {
    let (mineSecs, mineOrder) = _gsdParseSectionsOrdered(mine)
    let (theirSecs, theirOrder) = _gsdParseSectionsOrdered(theirs)
    var output = ""
    var lastPerson = ""
    for key in _gsdKeyOrder([mineOrder, theirOrder]) {
        let parts = key.components(separatedBy: "/")
        let person = parts[0], sub = parts[1]
        if person != lastPerson { output += "## \(person)\n\n"; lastPerson = person }
        let headerMark = sub == "Weekly goal" ? "#### " : "### "
        output += "\(headerMark)\(sub)\n"

        // Weekly goal: free-text section, preserve all lines (mine first, then
        // theirs lines not already in mine). No checkbox-only filtering.
        if sub == "Weekly goal" {
            let mineLines = mineSecs[key] ?? []
            let theirsLines = theirSecs[key] ?? []
            var seen = Set<String>()
            for line in mineLines + theirsLines {
                let key = line.trimmingCharacters(in: .whitespaces)
                if key.isEmpty {
                    output += "\n"
                    continue
                }
                if !seen.contains(key) {
                    seen.insert(key)
                    output += line + "\n"
                }
            }
            output += "\n"
            continue
        }

        var order: [String] = []          // task texts, preserve mine-first order
        var checked: [String: Bool] = [:] // lowercased text -> checked
        for line in (mineSecs[key] ?? []) + (theirSecs[key] ?? []) {
            guard let tt = _gsdTaskText(line), !tt.isEmpty else { continue }
            let normalized = tt.lowercased()
            if checked[normalized] == nil {
                order.append(tt)
                checked[normalized] = _gsdIsChecked(line)
            } else if _gsdIsChecked(line) {
                checked[normalized] = true
            }
        }
        for tt in order {
            let isOn = checked[tt.lowercased()] ?? false
            output += "- [\(isOn ? "x" : " ")] \(tt)\n"
        }
        output += "\n"
    }
    return output
}

/// Set of "checked|text" signatures — used to decide whether two notes have
/// the same task content (ignoring order).
func gsdTaskSignatures(_ text: String) -> Set<String> {
    var sigs: Set<String> = []
    for line in text.components(separatedBy: "\n") {
        if let tt = _gsdTaskText(line), !tt.isEmpty {
            sigs.insert("\(_gsdIsChecked(line) ? "x" : " ")|\(tt.lowercased())")
        }
    }
    return sigs
}

private func sortCheckboxBlocks(in text: String) -> String {
    var lines = text.components(separatedBy: "\n")
    var i = 0

    while i < lines.count {
        let t = lines[i].trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("- [ ]") || t.hasPrefix("- [x]") || t.hasPrefix("- [X]") {
            let blockStart = i
            while i < lines.count {
                let lt = lines[i].trimmingCharacters(in: .whitespaces)
                guard lt.hasPrefix("- [ ]") || lt.hasPrefix("- [x]") || lt.hasPrefix("- [X]")
                else { break }
                i += 1
            }

            let block = Array(lines[blockStart..<i])
            let unchecked = block.filter {
                $0.trimmingCharacters(in: .whitespaces).hasPrefix("- [ ]")
            }
            let checked = block.filter {
                let s = $0.trimmingCharacters(in: .whitespaces)
                return s.hasPrefix("- [x]") || s.hasPrefix("- [X]")
            }
            let sorted = unchecked + checked

            for j in blockStart..<i {
                lines[j] = sorted[j - blockStart]
            }
        } else {
            i += 1
        }
    }

    return lines.joined(separator: "\n")
}

/// SwiftUI wrapper for the full markdown editor.
struct MarkdownEditorView: NSViewRepresentable {
    @Binding var text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textContainer = NSTextContainer(
            size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true

        let layoutManager = NSLayoutManager()
        layoutManager.addTextContainer(textContainer)

        let textStorage = NSTextStorage()
        textStorage.addLayoutManager(layoutManager)

        let textView = MarkdownNSTextView(frame: .zero, textContainer: textContainer)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude)
        textView.minSize = NSSize(width: 0, height: 0)

        textView.allowsUndo = true
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 16, height: 14)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.font = MarkdownStyler.baseFont
        textView.textColor = .labelColor
        textView.insertionPointColor = .controlAccentColor
        textView.selectedTextAttributes = [
            .backgroundColor: NSColor.selectedTextBackgroundColor
        ]

        // Wire up styler & delegate
        let styler = context.coordinator.styler
        textStorage.delegate = styler
        textView.delegate = context.coordinator

        // Checkbox toggle
        textView.onCheckboxToggle = { lineRange in
            context.coordinator.toggleCheckbox(in: textView, lineRange: lineRange)
        }

        // Initial content
        context.coordinator.isSyncing = true
        textView.string = text
        styler.applyMarkdown(to: textView.textStorage!)
        context.coordinator.isSyncing = false

        scrollView.documentView = textView
        context.coordinator.textView = textView

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? MarkdownNSTextView else { return }
        if textView.string != text {
            context.coordinator.isSyncing = true
            let sel = textView.selectedRange()
            textView.string = text
            context.coordinator.styler.applyMarkdown(to: textView.textStorage!)
            let maxLoc = (textView.string as NSString).length
            textView.setSelectedRange(
                NSRange(
                    location: min(sel.location, maxLoc),
                    length: min(sel.length, maxLoc - min(sel.location, maxLoc))))
            context.coordinator.isSyncing = false
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownEditorView
        let styler = MarkdownStyler()
        weak var textView: MarkdownNSTextView?
        var isSyncing = false

        init(_ parent: MarkdownEditorView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard !isSyncing, let tv = notification.object as? NSTextView else { return }
            parent.text = tv.string
        }

        func toggleCheckbox(in textView: MarkdownNSTextView, lineRange: NSRange) {
            let string = textView.string as NSString
            let line = string.substring(with: lineRange)

            var newLine: String
            if line.contains("- [ ]") {
                newLine = line.replacingOccurrences(of: "- [ ]", with: "- [x]")
            } else {
                newLine = line.replacingOccurrences(of: "- [x]", with: "- [ ]")
                    .replacingOccurrences(of: "- [X]", with: "- [ ]")
            }

            // Build toggled text, then sort checkbox blocks
            var text = textView.string
            if let range = Range(lineRange, in: text) {
                text.replaceSubrange(range, with: newLine)
            }
            text = sortCheckboxBlocks(in: text)

            // Apply as single change
            let fullRange = NSRange(location: 0, length: (textView.string as NSString).length)
            isSyncing = true
            if textView.shouldChangeText(in: fullRange, replacementString: text) {
                textView.replaceCharacters(in: fullRange, with: text)
                textView.didChangeText()
            }
            parent.text = textView.string
            isSyncing = false
        }
    }
}

// MARK: - Rich Editor

struct RichEditorView: View {
    @ObservedObject var store: NoteStore

    var body: some View {
        MarkdownEditorView(
            text: Binding(
                get: { store.text },
                set: { newValue in
                    store.text = newValue
                    store.scheduleSave()
                }
            ))
    }
}

// MARK: - Calendar Picker

struct CalendarPickerView: View {
    @ObservedObject var store: NoteStore
    @Binding var isPresented: Bool

    @State private var displayedMonth: Date = Date()

    private let calendar = Calendar.current
    private let daysOfWeek = ["Su", "Mo", "Tu", "We", "Th", "Fr", "Sa"]

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Button(action: { changeMonth(by: -1) }) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)

                Spacer()

                Text(monthYearString())
                    .font(.subheadline.weight(.semibold))

                Spacer()

                Button(action: { changeMonth(by: 1) }) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 0) {
                ForEach(daysOfWeek, id: \.self) { day in
                    Text(day)
                        .font(.caption2.weight(.medium))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }

            let days = daysInMonth()
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: 7), spacing: 4
            ) {
                ForEach(days, id: \.self) { day in
                    if let day = day {
                        let dc = calendar.dateComponents([.year, .month, .day], from: day)
                        let isSelected = calendar.isDate(day, inSameDayAs: store.currentDate)
                        let isToday = calendar.isDateInToday(day)
                        let hasNote = store.hasNote(for: dc)

                        Button(action: {
                            store.navigateTo(date: day)
                            isPresented = false
                        }) {
                            VStack(spacing: 2) {
                                Text("\(calendar.component(.day, from: day))")
                                    .font(.system(size: 12, weight: isToday ? .bold : .regular))
                                    .foregroundColor(
                                        dayColor(isSelected: isSelected, isToday: isToday))

                                Circle()
                                    .fill(hasNote ? Color.accentColor : Color.clear)
                                    .frame(width: 4, height: 4)
                            }
                            .frame(width: 28, height: 32)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(
                                        isSelected ? Color.accentColor.opacity(0.2) : Color.clear)
                            )
                        }
                        .buttonStyle(.plain)
                    } else {
                        Color.clear
                            .frame(width: 28, height: 32)
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 240)
        .onAppear {
            displayedMonth = store.currentDate
        }
    }

    private func monthYearString() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMMM yyyy"
        return formatter.string(from: displayedMonth)
    }

    private func changeMonth(by value: Int) {
        if let newMonth = calendar.date(byAdding: .month, value: value, to: displayedMonth) {
            displayedMonth = newMonth
        }
    }

    private func dayColor(isSelected: Bool, isToday: Bool) -> Color {
        if isSelected { return .accentColor }
        if isToday { return .primary }
        return .primary
    }

    private func daysInMonth() -> [Date?] {
        let comps = calendar.dateComponents([.year, .month], from: displayedMonth)
        guard let firstOfMonth = calendar.date(from: comps),
            let range = calendar.range(of: .day, in: .month, for: firstOfMonth)
        else {
            return []
        }

        let weekdayOfFirst = calendar.component(.weekday, from: firstOfMonth) - 1

        var days: [Date?] = Array(repeating: nil, count: weekdayOfFirst)

        for day in range {
            var dc = comps
            dc.day = day
            if let date = calendar.date(from: dc) {
                days.append(date)
            }
        }

        return days
    }
}
