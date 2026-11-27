import Foundation

/// Snapshot of `GET {apiBase}/api/v0/models` (the in-process LM-Studio-compatible server).
struct LiveModel {
    struct Item {
        var id: String
        var type: String?
        var state: String?
        var loadedContextLength: Int?
        var maxContextLength: Int?
        var quantization: String?
        var arch: String?
    }

    var online = false
    var items: [Item] = []

    /// Loaded LLM/VLM models (embeddings and other types excluded).
    var loaded: [Item] {
        items.filter {
            ($0.state ?? "") == "loaded" &&
            (($0.type ?? "llm") == "llm" || ($0.type ?? "llm") == "vlm")
        }
    }

    init(data: Data?) {
        guard let data,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let arr = root["data"] as? [[String: Any]] else { return }
        var items: [Item] = []
        for d in arr {
            guard let id = d["id"] as? String else { continue }
            items.append(Item(
                id: id,
                type: d["type"] as? String,
                state: d["state"] as? String,
                loadedContextLength: (d["loaded_context_length"] as? NSNumber)?.intValue,
                maxContextLength: (d["max_context_length"] as? NSNumber)?.intValue,
                quantization: d["quantization"] as? String,
                arch: d["arch"] as? String))
        }
        self.items = items
        self.online = true
    }
}

final class LiveAPI {
    let base: String
    init(base: String) { self.base = base }

    func poll() async -> LiveModel {
        await Task.detached(priority: .utility) {
            LiveModel(data: LiveAPI.fetchSync(self.base + "/api/v0/models"))
        }.value
    }

    /// Synchronous fetch (used by --doctor).
    static func fetchSync(_ urlStr: String) -> Data? {
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2
        let sem = DispatchSemaphore(value: 0)
        var result: Data?
        let task = URLSession.shared.dataTask(with: req) { d, _, _ in
            result = d
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 3)
        return result
    }
}
