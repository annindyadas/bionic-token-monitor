import Foundation

// MARK: - Persisted state

struct EntryMeta: Codable {
    var model: String
    var tokens: Int
    var reasoningTokens: Int
    var exact: Bool
    var ts: Int64
    var gapSec: Double   // < 0 => unknown
    var tools: [String]
}

/// state.json — per-entry cache + scan frontiers. Aggregates are always DERIVED from
/// `entries`, never mutated incrementally, so re-walks / forks / shared chains cannot
/// double-count (BUILD-PROMPT 3.1).
struct JournalState: Codable {
    var frontiers: [String: String] = [:]   // "<project>/<sessionId>" -> processed head id
    var lastTs: [String: Int64] = [:]       // "<project>/<sessionId>" -> last ts seen in walk
    var entries: [String: EntryMeta] = [:]  // entryId -> assistant entry meta
}

// MARK: - Live status

enum LivePhase: String {
    case generating, toolRunning, idle
    var label: String {
        switch self {
        case .generating: return "Generating"
        case .toolRunning: return "Tool running"
        case .idle: return "Idle"
        }
    }
}

// MARK: - Derived stats

struct ModelStats {
    var calls = 0
    var tokens = 0
    var reasoningTokens = 0
    var genSec = 0.0
    var estTokens = 0
    var firstTs = Int64.max
    var lastTs = Int64.min
    var lastCallTps = 0.0
    var tools: [String: Int] = [:]
}

struct RecentCall: Identifiable {
    var uid = 0
    let ts: Int64
    let model: String
    let tokens: Int
    let gap: Double
    let tps: Double
    var id: Int { uid }
}

struct Stats {
    var byModel: [String: ModelStats] = [:]
    var totalCalls = 0
    var totalTokens = 0
    var totalGenSec = 0.0
    var estTokens = 0
    var tokensToday = 0
    var genSecToday = 0.0
    var peakTpsToday = 0.0
    var modelTokensToday: [String: Int] = [:]
    var daily: [(day: Date, tokens: Int)] = []   // last 14 local days, oldest first
    var recent: [RecentCall] = []
    var latestCall: RecentCall?
    var valueUSD = 0.0
    var firstUsed = Int64.min
    var lastUsed = Int64.max
    var hasData: Bool { totalCalls > 0 }
}

struct ScanResult {
    var stats: Stats
    var phase: LivePhase
    var error: String?
    var changed: Bool
    var hasProject: Bool
}

// MARK: - Scanner (core, no UI)

/// One pass: incremental journal scan + tokenization + aggregation + FSM.
/// Used by the app (Engine) and by the `--dump` CLI.
final class Scanner {
    var config: Config
    var state: JournalState
    private(set) var fatalErrorMsg: String?
    private var tokenCache: [String: (bpe: BPE, exact: Bool)] = [:]
    private var available: [(folder: String, bpe: BPE)] = []

    init(config: Config) {
        self.config = config
        self.state = Scanner.loadState()
        self.loadTokenizers()
    }

    // MARK: state persistence

    static func loadState() -> JournalState {
        let url = URL(fileURLWithPath: Paths.stateFile)
        if let d = try? Data(contentsOf: url),
           let s = try? JSONDecoder().decode(JournalState.self, from: d) {
            return s
        }
        return JournalState()
    }

    func save() {
        try? FileManager.default.createDirectory(
            atPath: Paths.appSupport, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(state) {
            try? d.write(to: URL(fileURLWithPath: Paths.stateFile), options: .atomic)
        }
    }

    func clearState() {
        try? FileManager.default.removeItem(atPath: Paths.stateFile)
        state = JournalState()
    }

    // MARK: tokenizers

    private func loadTokenizers() {
        let root = config.resolvedModelsRoot
        guard let pubs = try? FileManager.default.contentsOfDirectory(atPath: root) else { return }
        for pub in pubs.sorted() {
            let pubPath = root + "/" + pub
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: pubPath) else {
                continue
            }
            for name in names.sorted() {
                let tj = pubPath + "/" + name + "/tokenizer.json"
                guard FileManager.default.fileExists(atPath: tj), let bpe = BPE(tj) else { continue }
                available.append((name, bpe))
            }
        }
        available.sort { $0.folder < $1.folder }
    }

    static func norm(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "." }
    }

    /// Model id -> its own tokenizer, or nil (caller falls back). Matching is done on the
    /// model-name part WITHOUT the publisher prefix (BUILD-PROMPT 3.3, verified).
    private func bpe(for model: String) -> (bpe: BPE, exact: Bool)? {
        if let c = tokenCache[model] { return c }
        let namePart = model.split(separator: "/").last.map { String($0) } ?? model
        let n = Scanner.norm(namePart)
        var result: (bpe: BPE, exact: Bool)?
        if !n.isEmpty {
            for a in available where Scanner.norm(a.folder).contains(n) {
                result = (a.bpe, true)
                break
            }
        }
        tokenCache[model] = result
        return result
    }

    private func fallbackBPE() -> (bpe: BPE, exact: Bool)? {
        let sorted = available.sorted {
            let lq = $0.folder.lowercased().contains("qwen") ? 0 : 1
            let rq = $1.folder.lowercased().contains("qwen") ? 0 : 1
            return lq == rq ? $0.folder < $1.folder : lq < rq
        }
        return sorted.first.map { ($0.bpe, false) }
    }

    private func countText(_ s: String, model: String?) -> (n: Int, exact: Bool) {
        guard !s.isEmpty else { return (0, true) }
        if let m = model, let (b, ex) = bpe(for: m) { return (b.count(s), ex) }
        if let (b, ex) = fallbackBPE() { return (b.count(s), ex) }
        return (Int((Double(s.count) / 3.5).rounded()), false)   // last-resort heuristic
    }

    /// Per assistant entry: sum over parts (BUILD-PROMPT 3.3 step 5).
    private func tokenize(_ e: EntryRecord, model: String?) -> (tokens: Int, reasoning: Int, exact: Bool) {
        var total = 0
        var reasoning = 0
        var exact = true
        for p in e.parts {
            let t = p["type"] as? String
            if t == "text" || t == "reasoning" {
                let txt = (p["text"] as? String) ?? ""
                let (n, ex) = countText(txt, model: model)
                total += n
                if t == "reasoning" { reasoning += n }
                exact = exact && ex
            } else if t == "toolCallRequest" {
                // name + compact JSON (sorted keys) — matches the python reference baseline
                let name = (p["name"] as? String) ?? ""
                let (n, ex) = countText(name + compactJSON(p["parameters"]), model: model)
                total += n
                exact = exact && ex
            }
        }
        return (total, reasoning, exact)
    }

    private func compactJSON(_ obj: Any?) -> String {
        guard let obj, JSONSerialization.isValidJSONObject(obj),
              let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: d, encoding: .utf8) else {
            return "{}"
        }
        return s
    }

    // MARK: scan

    func scan() -> ScanResult {
        fatalErrorMsg = nil
        let fm = FileManager.default
        let bionic = config.resolvedBionicRoot
        var changed = false
        var hasProject = false
        // NOTE: must not be NaN — any score > NaN is false, which would skip the first session.
        var bestScore = -Double.infinity
        var fsmSession: SessionInfo?
        var fsmEntries: [String: EntryRecord] = [:]

        guard let items = try? fm.contentsOfDirectory(atPath: bionic + "/projects") else {
            return ScanResult(stats: deriveStats(), phase: .idle, error: nil,
                              changed: false, hasProject: false)
        }

        for name in items.sorted() {
            let db = bionic + "/projects/" + name + "/.internal/ng-sessions.sqlite"
            guard fm.fileExists(atPath: db), let reader = try? JournalReader(dbPath: db) else {
                continue
            }
            hasProject = true
            do {
                let sessions = try reader.sessions()
                let entries = try reader.loadEntries()

                var primary = sessions.filter { ($0.parent ?? "").isEmpty }
                primary.sort { $0.updated > $1.updated }
                var subs = sessions.filter { !($0.parent ?? "").isEmpty }
                subs.sort { $0.updated > $1.updated }
                let ordered = primary + (config.includeSubSessions ? subs : [])

                for s in ordered {
                    // FSM candidate (globally latest session, preferring primaries)
                    let score = Double(s.updated) + ((s.parent ?? "").isEmpty ? 1e15 : 0)
                    if score > bestScore {
                        bestScore = score
                        fsmSession = s
                        fsmEntries = entries
                    }

                    let key = name + "/" + s.id
                    guard let head = s.head, !head.isEmpty, state.frontiers[key] != head else {
                        continue
                    }
                    let chain = walkChain(head: head, frontier: state.frontiers[key], entries: entries)
                    var lastTs = state.lastTs[key]
                    for id in chain.reversed() {   // chronological
                        guard let e = entries[id] else { continue }
                        let prevTs = lastTs
                        if let ts = e.ts { lastTs = ts }
                        guard e.type == "message", e.role == "assistant",
                              state.entries[id] == nil, let ts = e.ts else { continue }
                        let (tokens, reasoning, exact) = tokenize(e, model: s.model)
                        var gapSec = -1.0
                        if let pt = prevTs { gapSec = Double(ts - pt) / 1000.0 }
                        var tools: [String] = []
                        for p in e.parts where (p["type"] as? String) == "toolCallRequest" {
                            if let n = p["name"] as? String { tools.append(n) }
                        }
                        state.entries[id] = EntryMeta(
                            model: s.model ?? "unknown",
                            tokens: tokens,
                            reasoningTokens: reasoning,
                            exact: exact,
                            ts: ts,
                            gapSec: gapSec,
                            tools: tools)
                        changed = true
                    }
                    state.frontiers[key] = head
                    if let lt = lastTs { state.lastTs[key] = lt }
                }

                // Prune sessions that no longer exist.
                let ids = Set(sessions.map { $0.id })
                for k in Array(state.frontiers.keys) where k.hasPrefix(name + "/") {
                    let sid = String(k.dropFirst(name.count + 1))
                    if !ids.contains(sid) {
                        state.frontiers[k] = nil
                        state.lastTs[k] = nil
                        changed = true
                    }
                }
            } catch let err as JournalError {
                fatalErrorMsg = "\(name): \(err.description)"
            } catch {
                fatalErrorMsg = "\(name): \(error)"
            }
        }

        // Live-status FSM (BUILD-PROMPT 3.2)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var phase = LivePhase.idle
        if let s = fsmSession, let e = lastMessageEntry(from: s.head, entries: fsmEntries) {
            switch e.role {
            case "assistant":
                phase = e.hasToolCall ? .toolRunning : .idle
            case "user", "tool":
                phase = .generating
            default:
                phase = .idle
            }
            if let ts = e.ts, now - ts > 10 * 60 * 1000 { phase = .idle }
        }

        return ScanResult(stats: deriveStats(), phase: phase, error: fatalErrorMsg,
                          changed: changed, hasProject: hasProject)
    }

    // MARK: aggregation

    /// Generation seconds usable for speed math, or nil when unreliable.
    /// Journal entries written in a batch (session replay / flush / sub-agent
    /// sync) carry millisecond spacing while holding full generations — a
    /// 15K-token message 1 ms after its predecessor is not a 15M t/s run.
    /// Floor: 1 s, or tokens/ceiling s where the ceiling is the user-set
    /// `maxPlausibleTps` (default 1000).
    private func speedGap(_ m: EntryMeta) -> Double? {
        guard m.gapSec > 0, m.gapSec <= config.maxGapSecondsForSpeed else { return nil }
        let ceiling = config.maxPlausibleTps > 0 ? config.maxPlausibleTps : 1000.0
        let floor = max(1.0, Double(m.tokens) / ceiling)
        return m.gapSec >= floor ? m.gapSec : nil
    }

    func deriveStats() -> Stats {
        var byModel: [String: ModelStats] = [:]
        var totalCalls = 0
        var totalTokens = 0
        var estTokens = 0
        var totalGenSec = 0.0
        var firstUsed = Int64.max
        var lastUsed = Int64.min
        var recent: [RecentCall] = []
        var dayBuckets: [Int64: Int] = [:]

        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: Date())
        var tokensToday = 0
        var genSecToday = 0.0
        var peakTpsToday = 0.0
        var modelTokensToday: [String: Int] = [:]

        for (_, m) in state.entries {
            totalCalls += 1
            totalTokens += m.tokens
            estTokens += m.exact ? 0 : m.tokens
            if m.ts < firstUsed { firstUsed = m.ts }
            if m.ts > lastUsed { lastUsed = m.ts }
            if let g = speedGap(m) { totalGenSec += g }

            var ms = byModel[m.model] ?? ModelStats()
            ms.calls += 1
            ms.tokens += m.tokens
            ms.reasoningTokens += m.reasoningTokens
            if !m.exact { ms.estTokens += m.tokens }
            if let g = speedGap(m) { ms.genSec += g }
            if m.ts < ms.firstTs { ms.firstTs = m.ts }
            if m.ts > ms.lastTs {
                ms.lastTs = m.ts
                ms.lastCallTps = speedGap(m).map { Double(m.tokens) / $0 } ?? 0
            }
            for t in m.tools { ms.tools[t, default: 0] += 1 }
            byModel[m.model] = ms

            let d = Date(timeIntervalSince1970: Double(m.ts) / 1000)
            if let dayStart = cal.dateInterval(of: .day, for: d)?.start,
               dayStart >= todayStart.addingTimeInterval(-14 * 86400) {
                let key = Int64(dayStart.timeIntervalSince1970)
                dayBuckets[key] = (dayBuckets[key] ?? 0) + m.tokens
                if dayStart == todayStart {
                    tokensToday += m.tokens
                    modelTokensToday[m.model, default: 0] += m.tokens
                    if let g = speedGap(m) {
                        genSecToday += g
                        let tps = Double(m.tokens) / g
                        if tps > peakTpsToday { peakTpsToday = tps }
                    }
                }
            }

            recent.append(RecentCall(
                ts: m.ts, model: m.model, tokens: m.tokens,
                gap: m.gapSec, tps: speedGap(m).map { Double(m.tokens) / $0 } ?? 0))
        }

        recent.sort { $0.ts > $1.ts }
        for (i, _) in recent.prefix(50).enumerated() { recent[i].uid = i }
        recent = Array(recent.prefix(50))

        var daily: [(day: Date, tokens: Int)] = []
        for i in (0..<14).reversed() {
            let day = todayStart.addingTimeInterval(Double(-i * 86400))
            daily.append((day, dayBuckets[Int64(day.timeIntervalSince1970)] ?? 0))
        }

        var valueUSD = 0.0
        for (model, ms) in byModel {
            valueUSD += Double(ms.tokens) / 1_000_000 * config.outputPerM(model)
        }

        var s = Stats()
        s.byModel = byModel
        s.totalCalls = totalCalls
        s.totalTokens = totalTokens
        s.totalGenSec = totalGenSec
        s.estTokens = estTokens
        s.tokensToday = tokensToday
        s.genSecToday = genSecToday
        s.peakTpsToday = peakTpsToday
        s.modelTokensToday = modelTokensToday
        s.daily = daily
        s.recent = recent
        s.latestCall = recent.first
        s.valueUSD = valueUSD
        s.firstUsed = firstUsed
        s.lastUsed = lastUsed
        return s
    }
}
