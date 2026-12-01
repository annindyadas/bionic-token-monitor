import Foundation

/// Tails the in-process LM-Studio server log that Bionic writes to
/// `~/.lmstudio/apps/bionic/server-logs/YYYY-MM/YYYY-MM-DD.N.log`.
///
/// Every model request — including API-driven calls from VS Code Copilot
/// that never touch the Bionic journal — is logged with a start line
/// (`Running chat completion on conversation with N messages.`) and a
/// completion line (`INFO:omlx.server:Chat completion: ... N tokens in
/// Xs (Y tok/s), prompt: P, ...`). By counting starts vs. completions we
/// can tell when a request is in flight, which is what the journal-based
/// FSM misses for API traffic.
final class ServerLog {
    struct Completion {
        var ts: Date
        var tokens: Int
        var seconds: Double
        var tps: Double
        var prompt: Int
        /// Model name from the paired start line, if one was seen.
        var model: String?
    }

    private let dir: String
    private let tsFormatter: DateFormatter
    private let dayFormatter: DateFormatter

    private var file: String?
    private var offset: UInt64 = 0
    private var fileID: UInt64?
    private var tail = ""
    private var inFlight = 0
    private var primed = false
    /// Model names from start lines, FIFO — popped to pair with completions.
    private var startModels: [String] = []
    private var caughtUp = false

    /// A request has started but not yet completed (API or journal call).
    private(set) var generating = false
    /// Most recent completed request, if any seen since launch.
    private(set) var lastCompletion: Completion?
    /// tok/s of the most recent completed request.
    private(set) var lastTps: Double = 0
    /// Every completion seen since launch (capped), oldest first.
    private(set) var completions: [Completion] = []

    init(bionicRoot: String) {
        self.dir = bionicRoot + "/server-logs"
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        self.tsFormatter = f
        let d = DateFormatter()
        d.locale = Locale(identifier: "en_US_POSIX")
        d.dateFormat = "yyyy-MM-dd"
        self.dayFormatter = d
    }

    /// Read any new log lines since the last poll. Safe to call on a timer.
    func poll() {
        if !caughtUp {
            caughtUp = true
            catchUpToday()
        }
        guard let f = currentFile() else { return }
        let attrs = try? FileManager.default.attributesOfItem(atPath: f)
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        let id = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value

        // New file (rotation) or truncated: re-read from the top.
        // Read the new file from its beginning (don't re-prime) so request
        // events written to it before this poll aren't missed. The
        // skip-to-end snapshot is only done once, at startup, by
        // catchUpToday().
        if f != self.file || id != fileID || size < offset {
            file = f
            fileID = id
            offset = 0
            tail = ""
            inFlight = 0
            startModels = []
        }

        // First time we see this file (startup, before catch-up parked the
        // tail): skip to the end so we only observe requests that start
        // after we begin watching.
        if !primed {
            offset = size
            primed = true
            return
        }

        guard size > offset else { return }
        guard let fh = FileHandle(forReadingAtPath: f) else { return }
        defer { try? fh.close() }
        do {
            try fh.seek(toOffset: offset)
            let chunk = fh.readDataToEndOfFile()
            guard !chunk.isEmpty else { return }
            let text = String(data: chunk, encoding: .utf8) ?? ""
            let combined = tail + text
            // Only consume complete lines; keep a trailing partial line.
            guard let nl = combined.range(of: "\n", options: .backwards) else {
                tail = combined
                return
            }
            let complete = String(combined[..<nl.lowerBound])
            tail = String(combined[nl.upperBound...])
            for line in complete.split(separator: "\n") {
                process(String(line))
            }
            offset = size - UInt64(tail.utf8.count)
        } catch {
            // Leave offset unchanged so the next poll retries.
        }
    }

    private func currentFile() -> String? {
        let fm = FileManager.default
        let today = dayFormatter.string(from: Date())
        let month = String(today.prefix(7))
        let monthDir = dir + "/" + month
        guard let files = try? fm.contentsOfDirectory(atPath: monthDir) else { return nil }
        let candidates = files.filter { $0.hasPrefix(today) && $0.hasSuffix(".log") }
        // Rotation files are numbered .1.log, .2.log, ... — the highest N is newest.
        return candidates.max { a, b in
            let na = a.dropFirst(today.count + 1).dropLast(4)
            let nb = b.dropFirst(today.count + 1).dropLast(4)
            return (Int(na) ?? 0) < (Int(nb) ?? 0)
        }
    }

    /// One-time: read all of today's log files from the top so API-only
    /// completions that happened before this launch still count toward
    /// today's stats. Leaves the tail state at the end of the newest file
    /// so subsequent polls only pick up new lines.
    private func catchUpToday() {
        let fm = FileManager.default
        let today = dayFormatter.string(from: Date())
        let month = String(today.prefix(7))
        let monthDir = dir + "/" + month
        guard let files = try? fm.contentsOfDirectory(atPath: monthDir) else { return }
        let candidates = files
            .filter { $0.hasPrefix(today) && $0.hasSuffix(".log") }
            .sorted { a, b in
                let na = a.dropFirst(today.count + 1).dropLast(4)
                let nb = b.dropFirst(today.count + 1).dropLast(4)
                return (Int(na) ?? 0) < (Int(nb) ?? 0)
            }
        for name in candidates {
            let path = monthDir + "/" + name
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let text = String(data: data, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                process(String(line))
            }
        }
        // Park the tail at the end of the newest file so poll() doesn't
        // re-read the history we just replayed.
        if let f = currentFile() {
            let attrs = try? fm.attributesOfItem(atPath: f)
            file = f
            fileID = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value
            offset = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
            tail = ""
            primed = true
        }
        // Historical start lines must not set the live in-flight state: a
        // start with no matching completion in the logs (errored request,
        // or one in flight at launch) would otherwise pin the menu bar on
        // "Generating…" forever. Completions replayed above still count
        // toward today's stats. Tradeoff: a request already running at
        // launch won't show as generating until the next request starts.
        inFlight = 0
        generating = false
        startModels = []
    }

    private func process(_ line: String) {
        let ts = lineTimestamp(line)
        if line.contains("Running chat completion on conversation with") {
            inFlight += 1
            generating = true
            if let m = startModel(line) { startModels.append(m) }
        } else if line.contains("INFO:omlx.server:Chat completion:") {
            inFlight = max(0, inFlight - 1)
            generating = inFlight > 0
            if var c = parseCompletion(line, ts: ts) {
                c.model = startModels.isEmpty ? nil : startModels.removeFirst()
                lastCompletion = c
                lastTps = c.tps
                completions.append(c)
                if completions.count > 1000 {
                    completions.removeFirst(completions.count - 1000)
                }
            }
        }
    }

    /// Model name from a start line: `[ts][LEVEL][model] Running chat ...`
    private func startModel(_ line: String) -> String? {
        guard line.hasPrefix("["),
              let i1 = line.firstIndex(of: "]"),
              let i2 = line[line.index(after: i1)...].firstIndex(of: "]") else { return nil }
        let after = line.index(after: i2)
        guard line[after] == "[", let i3 = line[after...].firstIndex(of: "]") else { return nil }
        let m = String(line[line.index(after: after)..<i3])
        return m.isEmpty ? nil : m
    }

    private func lineTimestamp(_ line: String) -> Date? {
        // Lines look like: [2026-11-29 17:07:56][INFO][model] ...
        guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return nil }
        let s = line[line.index(after: line.startIndex)..<close]
        return tsFormatter.date(from: String(s))
    }

    private func parseCompletion(_ line: String, ts: Date?) -> Completion? {
        // Format: "... 465 tokens in 12.99s (42.2 tok/s), prompt: 59658, ..."
        // tokens = number BEFORE " tokens in "; seconds = number AFTER it;
        // tps = number BEFORE " tok/s)"; prompt = number after "prompt: ".
        guard let range = line.range(of: "INFO:omlx.server:Chat completion:") else { return nil }
        let rest = line[range.upperBound...]
        func numAfter(_ pattern: String) -> Double? {
            guard let r = rest.range(of: pattern) else { return nil }
            let after = rest[r.upperBound...]
            let digits = after.prefix { $0.isNumber || $0 == "." }
            return Double(digits)
        }
        func numBefore(_ pattern: String) -> Double? {
            guard let r = rest.range(of: pattern) else { return nil }
            let before = rest[..<r.lowerBound]
            let digits = before.reversed().prefix { $0.isNumber || $0 == "." }
            return Double(String(digits.reversed()))
        }
        guard let tokens = numBefore(" tokens in "),
              let seconds = numAfter(" tokens in "),
              let prompt = numAfter("prompt: ") else { return nil }
        let tps = numBefore(" tok/s)") ?? (seconds > 0 ? tokens / seconds : 0)
        return Completion(ts: ts ?? Date(),
                          tokens: Int(tokens),
                          seconds: seconds,
                          tps: tps,
                          prompt: Int(prompt))
    }
}
