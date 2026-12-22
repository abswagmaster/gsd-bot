import Foundation

// Pure text logic for syncing one shared note between several Macs.
// No UI and no networking, so it can be tested on its own.

enum SyncCore {

    // MARK: Lines

    struct Line: Equatable {
        let text: String
        /// Person + section the line sits in. "### No Sleep" and blank lines
        /// repeat for every person, so lines are only matched within a section.
        let context: String
        let person: String
    }

    static func lines(_ text: String) -> [Line] {
        var person = "", section = ""
        return text.components(separatedBy: "\n").map { raw in
            let t = raw.trimmingCharacters(in: .whitespaces)
            if let name = personHeader(t) {
                person = name
                section = ""
            } else if t.hasPrefix("### ") {
                section = String(t.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            }
            return Line(text: raw, context: person + "/" + section, person: person)
        }
    }

    private static let weeklyNames: Set<String> = ["Ayush:", "Rohit:", "Eleanora:"]

    /// "## Name" (Daily) or "Name:" (Weekly goals).
    private static func personHeader(_ t: String) -> String? {
        if t.hasPrefix("## ") { return String(t.dropFirst(3)).trimmingCharacters(in: .whitespaces) }
        if weeklyNames.contains(t) { return String(t.dropLast()) }
        return nil
    }

    // MARK: Tasks

    static func task(_ line: String) -> (checked: Bool, text: String)? {
        let t = line.trimmingCharacters(in: .whitespaces)
        for (mark, checked) in [("- [ ]", false), ("- [x]", true), ("- [X]", true)] where t.hasPrefix(mark) {
            return (checked, String(t.dropFirst(5)).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    private static func isPlaceholder(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.isEmpty || t == "-" || task(line)?.text.isEmpty == true
    }

    static func hasTasks(_ text: String) -> Bool {
        text.components(separatedBy: "\n").contains { !(task($0)?.text ?? "").isEmpty }
    }

    // MARK: Three-way merge

    /// Combine two edits of the same note. `base` is the last version this Mac
    /// and the server agreed on, which is what makes it possible to tell "they
    /// added a line" from "I deleted a line", and a reworded task from a new one.
    static func merge(base: String, local: String, remote: String) -> String {
        if local == remote || remote == base { return local }
        if local == base { return remote }

        let b = lines(base), l = lines(local), r = lines(remote)
        let toL = matches(b, l), toR = matches(b, r)
        var out: [Line] = []
        var bi = 0, li = 0, ri = 0

        func flush(_ bEnd: Int, _ lEnd: Int, _ rEnd: Int) {
            let bc = Array(b[bi..<bEnd]), lc = Array(l[li..<lEnd]), rc = Array(r[ri..<rEnd])
            if lc == bc { out += rc }
            else if rc == bc || lc == rc { out += lc }
            else { out += resolve(bc, lc, rc) }
        }

        for i in b.indices {
            guard let lm = toL[i], let rm = toR[i] else { continue }
            flush(i, lm, rm)
            out.append(b[i])
            bi = i + 1; li = lm + 1; ri = rm + 1
        }
        flush(b.count, l.count, r.count)
        return dropDuplicates(out, base: b, local: l, remote: r).map(\.text).joined(separator: "\n")
    }

    /// Both sides changed the same stretch of lines.
    private static func resolve(_ b: [Line], _ l: [Line], _ r: [Line]) -> [Line] {
        // Pair lines up one-to-one only if nothing was inserted, removed or moved.
        func inPlace(_ side: [Line]) -> Bool {
            side.count == b.count && side.indices.allSatisfy { side[$0] == b[$0] || !b.contains(side[$0]) }
        }
        if !b.isEmpty, inPlace(l), inPlace(r) {
            return b.indices.flatMap { i -> [Line] in
                if l[i] == b[i] { return [r[i]] }
                if r[i] == b[i] || l[i] == r[i] { return [l[i]] }
                return sameLine(b[i], l[i], r[i])
            }
        }
        // Lines still equal to a base line here were removed by the other side.
        let theirs = r.filter { !b.contains($0) }
        let mine = l.filter { !b.contains($0) }
        return theirs.filter { t in !mine.contains(t) && !mine.contains { isExtension(of: t, $0) } }
            + mine.filter { m in !theirs.contains { $0 != m && isExtension(of: m, $0) } }
    }

    private static func sameLine(_ b: Line, _ l: Line, _ r: Line) -> [Line] {
        if isPlaceholder(b.text) {
            // Two people filled in the same blank line: keep both.
            if isPlaceholder(l.text) { return [r] }
            if isPlaceholder(r.text) || isExtension(of: r, l) { return [l] }
            if isExtension(of: l, r) { return [r] }
            return [r, l]
        }
        if let bt = task(b.text), let lt = task(l.text), let rt = task(r.text) {
            if lt.text != bt.text, rt.text != bt.text, lt.text != rt.text {
                if isExtension(of: r, l) { return [l] }
                if isExtension(of: l, r) { return [r] }
                return [r, l]
            }
            // One ticked it while the other reworded it: keep both changes.
            let checked = lt.checked != bt.checked ? lt.checked : rt.checked
            let text = lt.text != bt.text ? lt.text : rt.text
            return [Line(text: "- [\(checked ? "x" : " ")] \(text)", context: l.context, person: l.person)]
        }
        return b.text.trimmingCharacters(in: .whitespaces).hasPrefix("#") ? [l] : [r, l]
    }

    /// `longer` is `short` with more typed on the end.
    private static func isExtension(of short: Line, _ longer: Line) -> Bool {
        guard short.context == longer.context,
              let s = task(short.text)?.text, let g = task(longer.text)?.text else { return false }
        return g.count > s.count && g.hasPrefix(s)
    }

    /// Ticking a task also moves it, so two people ticking things at once can
    /// leave a task in both its old and new spot. Never keep more copies than
    /// either side really had.
    private static func dropDuplicates(_ out: [Line], base: [Line], local: [Line], remote: [Line]) -> [Line] {
        func key(_ line: Line) -> String? {
            guard let t = task(line.text), !t.text.isEmpty else { return nil }
            return line.person + "\u{1}" + t.text.lowercased()
        }
        func states(_ ls: [Line]) -> [String: [Bool]] {
            ls.reduce(into: [:]) { acc, line in
                if let k = key(line) { acc[k, default: []].append(task(line.text)!.checked) }
            }
        }
        let sb = states(base), sl = states(local), sr = states(remote), so = states(out)
        var kept: [String: Int] = [:]
        return out.compactMap { line in
            guard let k = key(line) else { return line }
            let allowed = max(sl[k]?.count ?? 0, sr[k]?.count ?? 0, 1)
            guard so[k]!.count > allowed else { return line }
            kept[k, default: 0] += 1
            guard kept[k]! <= allowed else { return nil }
            guard allowed == 1 else { return line }
            // Collapsing to one copy: whoever changed the tick wins.
            let was = sb[k]?.first ?? false
            let now = [sl[k]?.first, sr[k]?.first].compactMap { $0 }.first { $0 != was } ?? was
            return Line(text: "- [\(now ? "x" : " ")] \(task(line.text)!.text)",
                        context: line.context, person: line.person)
        }
    }

    /// Longest common subsequence: index in `a` -> index in `b`.
    static func matches(_ a: [Line], _ b: [Line]) -> [Int: Int] {
        let n = a.count, m = b.count
        var len = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                len[i][j] = a[i] == b[j] ? len[i + 1][j + 1] + 1 : max(len[i + 1][j], len[i][j + 1])
            }
        }
        var out: [Int: Int] = [:]
        var i = 0, j = 0
        while i < n, j < m {
            if a[i] == b[j] { out[i] = j; i += 1; j += 1 }
            else if len[i + 1][j] >= len[i][j + 1] { i += 1 }
            else { j += 1 }
        }
        return out
    }

    // MARK: Cursor

    /// Where the cursor belongs after the text is replaced, so it stays on the
    /// line being typed even when lines are added above it. UTF-16 offsets.
    static func moveCursor(_ location: Int, from old: String, to new: String) -> Int {
        let o = lines(old), n = lines(new)
        func start(_ ls: [Line], _ idx: Int) -> Int {
            ls[..<idx].reduce(0) { $0 + $1.text.utf16.count + 1 }
        }
        var idx = 0, offset = location
        while idx < o.count - 1, offset > o[idx].text.utf16.count {
            offset -= o[idx].text.utf16.count + 1
            idx += 1
        }
        let map = matches(o, n)
        if let target = map[idx] { return start(n, target) + offset }
        // The line itself changed: sit just after the nearest surviving line above.
        for above in stride(from: idx - 1, through: 0, by: -1) {
            guard let t = map[above] else { continue }
            let target = min(t + idx - above, n.count - 1)
            return start(n, target) + min(offset, n[target].text.utf16.count)
        }
        return min(location, new.utf16.count)
    }

    // MARK: Carry-over

    /// Unfinished tasks from `days` (newest first). A task counts as handled if
    /// a newer day already has it, ticked or not.
    static func unfinished(days: [String]) -> [(person: String, section: String, text: String)] {
        var seen: Set<String> = []
        var out: [(person: String, section: String, text: String)] = []
        for day in days {
            var today: Set<String> = []
            for line in lines(day) {
                guard let t = task(line.text), !t.text.isEmpty, !line.person.isEmpty else { continue }
                let k = line.person + "\u{1}" + t.text.lowercased()
                guard !seen.contains(k), !today.contains(k) else { continue }
                today.insert(k)
                if !t.checked {
                    let section = line.context.components(separatedBy: "/").last ?? ""
                    out.append((line.person, section.isEmpty ? "No Sleep" : section, t.text))
                }
            }
            seen.formUnion(today)
        }
        return out
    }

    /// Add carried tasks to a day without touching anything already on it, so
    /// tasks and notes planned ahead stay exactly as written.
    static func addCarried(_ tasks: [(person: String, section: String, text: String)], to day: String) -> String {
        var ls = lines(day)
        for t in tasks {
            let exists = ls.contains {
                $0.person == t.person && task($0.text)?.text.lowercased() == t.text.lowercased()
            }
            if exists { continue }
            if !ls.contains(where: { $0.person == t.person }) {
                while let last = ls.last, last.text.trimmingCharacters(in: .whitespaces).isEmpty { ls.removeLast() }
                let block = ["", "## \(t.person)", "", "### No Sleep", "", "### Best Effort", ""]
                ls = lines((ls.map(\.text) + block).joined(separator: "\n"))
            }
            let ctx = t.person + "/" + t.section
            let isHeader: (Line) -> Bool = { $0.context == ctx && $0.text.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
            var texts = ls.map(\.text)
            if let last = ls.lastIndex(where: { $0.context == ctx && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }) {
                if !isHeader(ls[last]), isPlaceholder(ls[last].text) {
                    texts[last] = "- [ ] \(t.text)"
                } else {
                    texts.insert("- [ ] \(t.text)", at: last + 1)
                }
            } else if let last = ls.lastIndex(where: { $0.person == t.person }) {
                texts.insert(contentsOf: ["### \(t.section)", "- [ ] \(t.text)", ""], at: last + 1)
            }
            ls = lines(texts.joined(separator: "\n"))
        }
        return ls.map(\.text).joined(separator: "\n")
    }
}
