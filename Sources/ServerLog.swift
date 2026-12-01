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

    private struct PendingRequest {
        var startedAt: Date
        var model: String?
    }

    /// Bionic logs can omit a completion when a request is interrupted. Keep a
    /// recent unmatched start visible across monitor restarts, but let stale
    /// requests expire so a failed call cannot pin the status indefinitely.
    private let pendingRequestTimeout: TimeInterval = 30 * 60

    private let dir: String
    private let tsFormatter: DateFormatter
    private let dayFormatter: DateFormatter

    private var file: String?
    private var offset: UInt64 = 0
    private var fileID: UInt64?
    private var tail = ""
    private var pendingRequests: [PendingRequest] = []
    private var primed = false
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
        expireStaleRequests()
        guard let f = currentFile() else { return }
        let attrs = try? FileManager.default.attributesOfItem(atPath: f)
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        let id = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value

        // A new file means log rotation. Read it from the start, preserving
        // pending requests that began in the previous file. A truncation also
        // resets the byte cursor; pending requests still expire by age.
        // Read the new file from its beginning (don't re-prime) so request
        // events written to it before this poll aren't missed. The
        // skip-to-end snapshot is only done once, at startup, by
        // catchUpToday().
        if f != self.file || id != fileID || size < offset {
            file = f
            fileID = id
            offset = 0
            tail = ""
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
        // Preserve recent unmatched starts so a request already running at
        // monitor launch remains visible. Old or abandoned starts expire.
        expireStaleRequests()
    }

    private func process(_ line: String) {
        let ts = lineTimestamp(line)
        // Match the event in its log header, not merely anywhere in the line.
        // Bionic can include model output in its logs; that output may quote
        // these marker strings (for example, when generating source code).
        if isStartLine(line) {
            pendingRequests.append(PendingRequest(startedAt: ts ?? Date(), model: startModel(line)))
            generating = true
        } else if isCompletionLine(line), var c = parseCompletion(line, ts: ts) {
            // Only a real, parseable completion may close an in-flight call.
            let request = pendingRequests.isEmpty ? nil : pendingRequests.removeFirst()
            generating = !pendingRequests.isEmpty
            c.model = request?.model
            lastCompletion = c
            lastTps = c.tps
            completions.append(c)
            if completions.count > 1000 {
                completions.removeFirst(completions.count - 1000)
            }
        }
    }

    private func expireStaleRequests(now: Date = Date()) {
        pendingRequests.removeAll { now.timeIntervalSince($0.startedAt) > pendingRequestTimeout }
        generating = !pendingRequests.isEmpty
    }

    private func isStartLine(_ line: String) -> Bool {
        guard let model = startModel(line),
              let close = line.firstIndex(of: "]") else { return false }
        let afterTimestamp = line.index(after: close)
        guard line[afterTimestamp...].hasPrefix("[INFO][") else { return false }
        guard let levelClose = line[afterTimestamp...].firstIndex(of: "]") else { return false }
        let afterLevel = line.index(after: levelClose)
        guard line[afterLevel] == "[",
              let modelClose = line[afterLevel...].firstIndex(of: "]") else { return false }
        // Ensure the parsed header model belongs to this exact prefix.
        let headerModel = String(line[line.index(after: afterLevel)..<modelClose])
        guard headerModel == model else { return false }
        let message = line[line.index(after: modelClose)...]
        return message.hasPrefix(" Running chat completion on conversation with ")
    }

    private func isCompletionLine(_ line: String) -> Bool {
        guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return false }
        let rest = line[line.index(after: close)...]
        return rest.hasPrefix("[DEBUG] INFO:omlx.server:Chat completion:")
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
