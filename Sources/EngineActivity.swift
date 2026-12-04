import Foundation
import IOKit

/// Whether a local model engine is working the GPU right now.
///
/// Bionic writes a reply to the journal only once it is finished, and some
/// runtimes log nothing while generating, so for a long request this is the one
/// sign that anything is still happening. Reading it needs no privileges.
final class EngineActivity {
    /// One process's connection to the GPU, with the GPU time it has used.
    struct Client {
        var id: UInt64
        var pid: pid_t
        var nanoseconds: UInt64
    }

    /// Share of the time the engine must hold the GPU to count as working. A
    /// generating model holds it nearly all the time, an idle one not at all.
    static let busyShare = 0.2

    /// Engine processes run from under this directory.
    private let home: String
    private let read: () -> [Client]
    private let executable: (pid_t) -> String?
    private var previous: [UInt64: UInt64] = [:]
    private var previousAt: TimeInterval?
    private var wasBusy = false
    private var isEngine: [pid_t: Bool] = [:]

    init(bionicRoot: String,
         read: @escaping () -> [Client] = EngineActivity.gpuClients,
         executable: @escaping (pid_t) -> String? = EngineActivity.executablePath) {
        // Bionic keeps its engines beside its own folder, in LM Studio's home.
        var root = URL(fileURLWithPath: bionicRoot).resolvingSymlinksInPath().path
        if root.hasSuffix("/apps/bionic") { root.removeLast("/apps/bionic".count) }
        self.home = root + "/"
        self.read = read
        self.executable = executable
    }

    /// Takes a reading. True if the engine used the GPU enough between this one
    /// and the last, or between the two before: one quiet interval, such as the
    /// gap between two requests, doesn't count as having stopped.
    func sample(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let clients = read()
        var used: UInt64 = 0
        for c in clients {
            // A connection not seen before has no starting point yet.
            guard let before = previous[c.id], c.nanoseconds > before, engine(c.pid) else { continue }
            used += c.nanoseconds - before
        }
        let seconds = previousAt.map { now - $0 } ?? 0
        let busy = seconds > 0 && Double(used) / 1e9 / seconds >= EngineActivity.busyShare
        previous = Dictionary(clients.map { ($0.id, $0.nanoseconds) }, uniquingKeysWith: max)
        previousAt = now
        let live = Set(clients.map { $0.pid })
        isEngine = isEngine.filter { live.contains($0.key) }
        defer { wasBusy = busy }
        return busy || wasBusy
    }

    private func engine(_ pid: pid_t) -> Bool {
        if let known = isEngine[pid] { return known }
        let answer = executable(pid)?.hasPrefix(home) ?? false
        isEngine[pid] = answer
        return answer
    }

    // MARK: system readings

    static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    /// Every GPU connection in the I/O registry. Empty if it can't be read.
    static func gpuClients() -> [Client] {
        var accelerators: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &accelerators) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(accelerators) }
        var out: [Client] = []
        while case let accelerator = IOIteratorNext(accelerators), accelerator != 0 {
            defer { IOObjectRelease(accelerator) }
            var children: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &children) == KERN_SUCCESS
            else { continue }
            defer { IOObjectRelease(children) }
            while case let child = IOIteratorNext(children), child != 0 {
                defer { IOObjectRelease(child) }
                // "pid 123, name"
                guard let creator = property(child, "IOUserClientCreator") as? String,
                      creator.hasPrefix("pid "),
                      let pid = pid_t(creator.dropFirst(4).prefix { $0.isNumber }),
                      let usage = property(child, "AppUsage") as? [[String: Any]]
                else { continue }
                var id: UInt64 = 0
                guard IORegistryEntryGetRegistryEntryID(child, &id) == KERN_SUCCESS else { continue }
                let time = usage.reduce(UInt64(0)) {
                    $0 + (($1["accumulatedGPUTime"] as? NSNumber)?.uint64Value ?? 0)
                }
                out.append(Client(id: id, pid: pid, nanoseconds: time))
            }
        }
        return out
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
    }
}
