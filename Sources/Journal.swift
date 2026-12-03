import Foundation
import sqlite3

enum JournalError: Error, CustomStringConvertible {
    case dbOpen(String)
    case badLayout(String)
    var description: String {
        switch self {
        case .dbOpen(let m): return "cannot open journal: \(m)"
        case .badLayout(let m): return "journal layout changed: \(m)"
        }
    }
}

/// Minimal read-only SQLite wrapper. WAL-safe: prefers a read-only URI open; falls back to a
/// read-write handle with `PRAGMA query_only = ON` (still write-free) when the former fails.
final class SQLiteRO {
    private var h: OpaquePointer?

    init(dbPath: String) throws {
        var hh: OpaquePointer?
        let code = sqlite3_open_v2("file:" + dbPath + "?mode=ro", &hh,
                                   Int32(SQLITE_OPEN_READONLY | SQLITE_OPEN_URI), nil)
        if code == SQLITE_OK, let hh {
            self.h = hh
            return
        }
        let msg = hh.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
        if let hh { sqlite3_close(hh) }
        let c2 = sqlite3_open_v2(dbPath, &hh, SQLITE_OPEN_READWRITE, nil)
        guard c2 == SQLITE_OK, let hh else { throw JournalError.dbOpen(msg) }
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(hh, "PRAGMA query_only = ON", -1, &stmt, nil)
        if let stmt { sqlite3_finalize(stmt) }
        self.h = hh
    }

    deinit {
        if let h { sqlite3_close(h) }
    }

    func rows(_ sql: String) throws -> [[String?]] {
        guard let h else { throw JournalError.dbOpen("not open") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(h, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw JournalError.dbOpen(String(cString: sqlite3_errmsg(h)))
        }
        defer { sqlite3_finalize(stmt) }
        var out: [[String?]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var row: [String?] = []
            row.reserveCapacity(Int(sqlite3_column_count(stmt)))
            for i in 0..<Int(sqlite3_column_count(stmt)) {
                let p = sqlite3_column_text(stmt, Int32(i))
                row.append(p.map { String(cString: $0) })
            }
            out.append(row)
        }
        return out
    }
}

struct SessionInfo {
    var id: String
    var head: String?
    var updated: Int64
    var parent: String?
    var transient: Bool
    var model: String?
}

struct EntryRecord {
    var id: String
    var prev: String?
    var redirectTo: String?
    var type: String
    var ts: Int64?
    var role: String?
    var hasToolCall: Bool
    var parts: [[String: Any]]
    /// Bionic's token count for a reply a model actually produced. Absent on
    /// other entries, including the copies made when history is rewritten.
    var generatedTokens: Int? = nil
}

/// Walks the chain backwards from `head` applying the redirect splice rule
/// (BUILD-PROMPT 3.1, verified 2026-11-25): a redirect node R splices a replaced
/// entry — the effective entry is R.redirect_to_id, and the walk continues from
/// the target's predecessor (the old `from` entry is dead and never emitted).
/// Returns effective entry ids in REVERSE-chronological order, stopping at
/// `frontier` (exclusive) or the start of the chain.
func walkChain(head: String, frontier: String?, entries: [String: EntryRecord]) -> [String] {
    var out: [String] = []
    var seen = Set<String>()
    var cur = head
    while !cur.isEmpty, !seen.contains(cur) {
        if cur == frontier { break }
        seen.insert(cur)
        guard let e = entries[cur] else { break }
        if e.type == "redirect", let to = e.redirectTo, !to.isEmpty {
            var target = to
            var hops = 0
            while let t = entries[target], t.type == "redirect",
                  let nt = t.redirectTo, !nt.isEmpty, hops < 8 {
                target = nt
                hops += 1
            }
            if target != frontier, !seen.contains(target) {
                out.append(target)
                seen.insert(target)
            }
            cur = entries[target]?.prev ?? ""
        } else {
            out.append(cur)
            cur = e.prev ?? ""
        }
    }
    return out
}

/// The most recent `message` entry in a chain (for the live-status FSM), redirect-aware.
func lastMessageEntry(from head: String?, entries: [String: EntryRecord]) -> EntryRecord? {
    var cur = head ?? ""
    var hops = 0
    while !cur.isEmpty, hops < 200 {
        hops += 1
        guard let e = entries[cur] else { return nil }
        if e.type == "redirect", let to = e.redirectTo, !to.isEmpty {
            cur = to
            continue
        }
        if e.type == "message" { return e }
        cur = e.prev ?? ""
    }
    return nil
}

final class JournalReader {
    private let db: SQLiteRO

    init(dbPath: String) throws {
        db = try SQLiteRO(dbPath: dbPath)
    }

    func sessions() throws -> [SessionInfo] {
        let cols = try db.rows("PRAGMA table_info(sessions)")
        // table_info row: (cid, name, type, notnull, dflt_value, pk) — name is column 1
        let names = Set(cols.compactMap { row -> String? in row[1] })
        let need: Set<String> = ["session_id", "committed_head_entry_id", "updated_timestamp",
                                 "parent_session_id", "session_json"]
        guard names.isSuperset(of: need) else {
            throw JournalError.badLayout("sessions table missing columns (got \(names.sorted()))")
        }
        let rows = try db.rows("""
            SELECT session_id, committed_head_entry_id, updated_timestamp,
                   parent_session_id, is_transient, session_json
            FROM sessions
            """)
        var out: [SessionInfo] = []
        out.reserveCapacity(rows.count)
        for r in rows {
            guard let id = r[0] else { continue }
            var model: String?
            if let sj = r[5],
               let data = sj.data(using: .utf8),
               let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let ms = j["modelSpecifier"] {
                if let d = ms as? [String: Any] {
                    model = d["indexedModelIdentifier"] as? String
                        ?? d["identifier"] as? String
                        ?? d["id"] as? String
                } else if let s = ms as? String {
                    model = s
                }
            }
            out.append(SessionInfo(
                id: id,
                head: r[1],
                updated: Int64(r[2] ?? "0") ?? 0,
                parent: r[3],
                transient: (r[4] ?? "0") == "1",
                model: model))
        }
        return out
    }

    func loadEntries() throws -> [String: EntryRecord] {
        let cols = try db.rows("PRAGMA table_info(chat_entries)")
        let names = Set(cols.compactMap { row -> String? in row[1] })
        let need: Set<String> = ["id", "previous_id", "redirect_to_id", "entry_json"]
        guard names.isSuperset(of: need) else {
            throw JournalError.badLayout("chat_entries table missing columns (got \(names.sorted()))")
        }
        let rows = try db.rows(
            "SELECT id, previous_id, redirect_to_id, entry_json FROM chat_entries")
        var out: [String: EntryRecord] = [:]
        out.reserveCapacity(rows.count)
        for r in rows {
            guard let id = r[0], let ej = r[3],
                  let data = ej.data(using: .utf8),
                  let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            let type = j["type"] as? String ?? ""
            var ts: Int64?
            if let n = j["createdTimestamp"] as? NSNumber { ts = n.int64Value }
            var role: String?
            var parts: [[String: Any]] = []
            var hasToolCall = false
            if type == "message", let m = j["message"] as? [String: Any] {
                role = m["role"] as? String
                parts = (m["parts"] as? [[String: Any]]) ?? []
                for p in parts where (p["type"] as? String) == "toolCallRequest" {
                    hasToolCall = true
                    break
                }
            }
            var generatedTokens: Int?
            if role == "assistant", let context = j["context"] as? [String: Any] {
                generatedTokens = (context["self"] as? NSNumber)?.intValue
            }
            out[id] = EntryRecord(id: id, prev: r[1], redirectTo: r[2], type: type,
                                  ts: ts, role: role, hasToolCall: hasToolCall, parts: parts,
                                  generatedTokens: generatedTokens)
        }
        return out
    }
}
