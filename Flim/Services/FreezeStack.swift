import Foundation
import MachO

/// Reads what the main thread is doing, from another thread. Made on the main thread.
struct MainThreadSampler: Sendable {
    /// Two levels of JSON a frame, and JSONSerialization stops at 512.
    static let maxFrames = 200

    private let thread: thread_t

    init() {
        dispatchPrecondition(condition: .onQueue(.main))
        thread = pthread_mach_thread_np(pthread_self())
    }

    /// The addresses the main thread is in, innermost first. It is stopped for well under a
    /// millisecond while they are read (`flim_sample_thread`).
    func sample() -> [UInt] {
        // Allocated before the thread is stopped, never while it is.
        var addresses = [UInt](repeating: 0, count: Self.maxFrames)
        let count = addresses.withUnsafeMutableBufferPointer { buffer in
            Int(flim_sample_thread(thread, buffer.baseAddress, Int32(buffer.count)))
        }
        return Array(addresses.prefix(count))
    }
}

/// What the main thread was stuck on during a freeze: its call stack, once when the freeze is
/// noticed and again while it lasts.
///
/// Why (2026-12-30): a freeze report said what the app did just before, and nothing about the
/// freeze itself. An 11.8 second one on the Feed could not be explained from it. The same place in
/// every sample is something waiting; different places are too much work.
///
/// `json` has the shape of MetricKit's call stack tree, so both are read the same way
/// (docs/CRASH_TRIAGE.md), plus the symbol where the phone knows it. Apple's private functions
/// have none and show the nearest public name before them, so trust a name with a small `symbolOffset`.
struct FreezeStack: Sendable, Equatable {
    let json: String
    /// The binaries from the innermost call out to the app's own code: "libsystem_kernel.dylib <
    /// AVFCapture < Flim".
    let summary: String

    struct Sample: Sendable {
        /// Seconds into the freeze.
        let after: TimeInterval
        let addresses: [UInt]
    }

    private struct Frame {
        let binary: String
        let uuid: String
        let offset: UInt
        let symbol: String?
        let symbolOffset: UInt
    }

    private init(json: String, summary: String) {
        self.json = json
        self.summary = summary
    }

    /// Looks the addresses up. Nil when there is nothing to show.
    init?(_ samples: [Sample]) {
        let looked = samples.filter { !$0.addresses.isEmpty }
            .map { (after: $0.after, frames: $0.addresses.map(Self.lookUp)) }
        guard let first = looked.first else { return nil }
        let tree: [String: Any] = [
            "callStackPerThread": true,
            "callStacks": looked.map { sample -> [String: Any] in
                ["threadAttributed": true,
                 "sampledAfter": (sample.after * 10).rounded() / 10,
                 "callStackRootFrames": Self.nested(sample.frames)]
            }
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: tree),
              let text = String(data: data, encoding: .utf8) else { return nil }
        self.init(json: text, summary: Self.summarize(first.frames.map(\.binary)))
    }

    private static func nested(_ frames: [Frame]) -> [[String: Any]] {
        var inner: [[String: Any]] = []
        for frame in frames.reversed() {
            var object: [String: Any] = [
                "binaryName": frame.binary, "binaryUUID": frame.uuid,
                "offsetIntoBinaryTextSegment": frame.offset, "sampleCount": 1
            ]
            if let symbol = frame.symbol {
                object["symbol"] = symbol
                object["symbolOffset"] = frame.symbolOffset
            }
            if !inner.isEmpty { object["subFrames"] = inner }
            inner = [object]
        }
        return inner
    }

    /// Stops at the first binary that ships inside the app; without one, at the sixth.
    static func summarize(_ binaries: [String], own: Set<String> = ownBinaries) -> String {
        var names: [String] = []
        for binary in binaries where names.last != binary {
            names.append(binary)
            if own.contains(binary) || names.count == 6 { break }
        }
        return names.joined(separator: " < ")
    }

    /// The app's executable, and in a debug build the library Xcode puts its code in.
    private static let ownBinaries: Set<String> = {
        let app = Bundle.main.executableURL?.lastPathComponent ?? "Flim"
        return [app, app + ".debug.dylib"]
    }()

    private static func lookUp(_ address: UInt) -> Frame {
        var info = Dl_info()
        guard let pointer = UnsafeRawPointer(bitPattern: address), dladdr(pointer, &info) != 0,
              let base = info.dli_fbase else {
            return Frame(binary: "unknown", uuid: "", offset: address, symbol: nil, symbolOffset: 0)
        }
        let path = info.dli_fname.map { String(cString: $0) } ?? "unknown"
        return Frame(
            binary: (path as NSString).lastPathComponent, uuid: uuid(ofImageAt: base),
            offset: address - UInt(bitPattern: base),
            symbol: info.dli_sname.map { String(cString: $0) },
            symbolOffset: info.dli_saddr.map { address - UInt(bitPattern: $0) } ?? 0)
    }

    /// The build id dSYMs are matched by, from the image's own load commands.
    private static func uuid(ofImageAt base: UnsafeRawPointer) -> String {
        let header = base.load(as: mach_header_64.self)
        guard header.magic == MH_MAGIC_64 else { return "" }
        var command = base + MemoryLayout<mach_header_64>.size
        for _ in 0..<header.ncmds {
            let load = command.load(as: load_command.self)
            if load.cmd == UInt32(LC_UUID) {
                return UUID(uuid: command.load(as: uuid_command.self).uuid).uuidString
            }
            command += Int(load.cmdsize)
        }
        return ""
    }

    // MARK: - In the freeze marker

    var markerFields: [String: Any] { ["stack": json, "stackSummary": summary] }

    /// What an unfinished freeze left on disk. Nil from a version before this was recorded.
    static func fromMarker(at url: URL) -> FreezeStack? {
        guard let data = try? Data(contentsOf: url),
              let note = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let json = note["stack"] as? String else { return nil }
        return FreezeStack(json: json, summary: note["stackSummary"] as? String ?? "")
    }
}
