import Foundation

/// The Mac's media helper (try-wizard#435): WizardOS asks Wizard Host to encode or probe a video with the Mac's own
/// ffmpeg and VideoToolbox, because Virtualization.framework gives the Linux guest no GPU or media engine.
///
/// The guest asks over the Host's vsock bridge (port 9101), one line per connection, one JSON line back:
///   `media-caps`                       what the helper can do ({"helper":"mac","hardware":true,"codecs":[...]})
///   `media-encode {json}`              start an encode: {job_id, input, output, options}
///   `media-probe {json}`               ffprobe a file: {job_id, input}
///   `media-status <job_id>`            {job_id, status, progress, error, encoder, log}
///   `media-cancel <job_id>`
/// Paths are relative to the owner's shared Files folder and never leave it (symlinks included). The guest never
/// passes ffmpeg arguments: `options` is an allowlist the helper turns into arguments itself. One encode runs at a
/// time, at background priority, so the Mac keeps room for itself. Behind the Mac user default `MediaHelper` (off);
/// with it off the Host answers every media line `unavailable`, as before. Pure logic here; Tests/MediaHelper.
enum WizardMediaHelper {
    static let switchKey = "MediaHelper"
    static let maxPath = 512
    /// The hardware encoders the helper uses, by the codec name the guest asks for.
    static let hardwareEncoders = ["h264": "h264_videotoolbox", "hevc": "hevc_videotoolbox"]
    static let outputExtensions: Set<String> = ["mp4", "mov", "m4v"]
    static let audioModes: Set<String> = ["aac", "copy", "none"]

    struct Refusal: Error, Equatable {
        let code: String
        let message: String
        init(_ code: String, _ message: String) { self.code = code; self.message = message }
    }

    struct Options: Equatable {
        var codec = "h264"
        var bitrateKbps: Int? = nil
        var quality: Int? = nil
        var width: Int? = nil
        var height: Int? = nil
        var fps: Double? = nil
        var audio = "aac"
    }

    struct Request: Equatable {
        var jobID: String
        var input: String
        var output: String?
        var options: Options
    }

    // MARK: ffmpeg on this Mac

    /// Where ffmpeg may be: inside the app (a later bundled build), Homebrew on Apple silicon, Homebrew on Intel.
    static func candidates(_ tool: String, bundled: URL?) -> [String] {
        var list: [String] = []
        if let bundled { list.append(bundled.appendingPathComponent(tool).path) }
        list += ["/opt/homebrew/bin/\(tool)", "/usr/local/bin/\(tool)"]
        return list
    }

    static func locate(_ tool: String, bundled: URL?,
                       executable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        candidates(tool, bundled: bundled).first(where: executable)
    }

    /// Encoder names from `ffmpeg -hide_banner -encoders` (" V....D h264_videotoolbox  VideoToolbox H.264 Encoder").
    static func encoders(listing: String) -> Set<String> {
        var out = Set<String>()
        for line in listing.split(separator: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2, parts[0].count == 6, parts[0].first.map({ "VAS".contains($0) }) == true else { continue }
            out.insert(String(parts[1]))
        }
        return out
    }

    /// The capability answer. `encoderFor` maps codec -> encoder (VideoToolbox on a Mac).
    static func capabilities(ffmpeg: String?, available: Set<String>, encoderFor: [String: String]) -> [String: Any] {
        guard ffmpeg != nil else { return ["helper": "none", "reason": "no_ffmpeg"] }
        let codecs = encoderFor.keys.sorted().filter { available.contains(encoderFor[$0]!) }
        return ["helper": "mac", "hardware": !codecs.isEmpty, "codecs": codecs,
                "encoders": codecs.map { encoderFor[$0]! }, "kinds": ["encode", "probe"],
                "paths": "relative to the Files folder", "max_jobs": 1]
    }

    // MARK: Requests

    static func validJobID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" || $0 == "_" || $0 == "."
        } && id != "." && id != ".."
    }

    static func request(_ text: String, needsOutput: Bool) throws -> Request {
        guard let data = text.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Refusal("bad_request", "The request is not a JSON object.")
        }
        guard let id = o["job_id"] as? String, validJobID(id) else {
            throw Refusal("bad_request", "job_id must be 1-64 letters, digits, '-', '_' or '.'.")
        }
        guard let input = o["input"] as? String else { throw Refusal("bad_request", "input is missing.") }
        let output = o["output"] as? String
        if needsOutput && output == nil { throw Refusal("bad_request", "output is missing.") }
        if o["options"] != nil && !(o["options"] is [String: Any]) { throw Refusal("bad_option", "options must be an object.") }
        let opts = try options(o["options"] as? [String: Any] ?? [:])
        return Request(jobID: id, input: input, output: output, options: opts)
    }

    static func options(_ o: [String: Any]) throws -> Options {
        let known: Set<String> = ["codec", "bitrate_kbps", "quality", "width", "height", "fps", "audio"]
        if let extra = o.keys.sorted().first(where: { !known.contains($0) }) {
            throw Refusal("bad_option", "Unknown option '\(extra)'. Allowed: \(known.sorted().joined(separator: ", ")).")
        }
        func int(_ key: String, _ range: ClosedRange<Int>) throws -> Int? {
            guard let v = o[key] else { return nil }
            guard let n = v as? NSNumber, n.doubleValue == n.doubleValue.rounded(), range.contains(n.intValue) else {
                throw Refusal("bad_option", "\(key) must be a whole number from \(range.lowerBound) to \(range.upperBound).")
            }
            return n.intValue
        }
        var out = Options()
        if let c = o["codec"] {
            guard let c = c as? String, hardwareEncoders[c] != nil else { throw Refusal("bad_option", "codec must be h264 or hevc.") }
            out.codec = c
        }
        out.bitrateKbps = try int("bitrate_kbps", 100...200_000)
        out.quality = try int("quality", 1...100)
        if out.bitrateKbps != nil && out.quality != nil { throw Refusal("bad_option", "Give bitrate_kbps or quality, not both.") }
        out.width = try int("width", 16...8192)
        out.height = try int("height", 16...8192)
        if let f = o["fps"] {
            guard let n = f as? NSNumber, n.doubleValue >= 1, n.doubleValue <= 240 else { throw Refusal("bad_option", "fps must be 1-240.") }
            out.fps = n.doubleValue
        }
        if let a = o["audio"] {
            guard let a = a as? String, audioModes.contains(a) else { throw Refusal("bad_option", "audio must be aac, copy or none.") }
            out.audio = a
        }
        return out
    }

    // MARK: Paths inside the Files folder

    /// A path the guest names, inside `root`, or a refusal. `existing`: the file must already be there (input);
    /// otherwise its folder is checked (output) and must be inside `root` after following every symlink.
    static func resolve(_ path: String, root: URL, existing: Bool,
                        fm: FileManager = .default) throws -> URL {
        let outside = Refusal("outside_files", "'\(path)' is outside the Files folder. Use a path inside it, relative to the Files folder.")
        guard !path.isEmpty, path.count <= maxPath, !path.contains("\0") else {
            throw Refusal("bad_request", "Paths must be 1-\(maxPath) characters.")
        }
        guard !path.hasPrefix("/"), !path.hasPrefix("~") else { throw outside }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { throw outside }
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let joined = parts.reduce(base) { $0.appendingPathComponent($1) }
        func inside(_ u: URL) -> Bool {
            let p = u.standardizedFileURL.path
            return p == base.path || p.hasPrefix(base.path.hasSuffix("/") ? base.path : base.path + "/")
        }
        if existing {
            guard fm.fileExists(atPath: joined.path) else {
                throw Refusal("not_found", "'\(path)' is not in the Files folder.")
            }
            let real = joined.resolvingSymlinksInPath()
            guard inside(real), real.path != base.path else { throw outside }
            return real
        }
        // Output: the deepest folder that exists must resolve inside; a symlink at the file itself is refused.
        var folder = joined.deletingLastPathComponent()
        while !fm.fileExists(atPath: folder.path) && folder.path.count > base.path.count {
            folder = folder.deletingLastPathComponent()
        }
        guard inside(folder.resolvingSymlinksInPath()), inside(joined) else { throw outside }
        if let attrs = try? fm.attributesOfItem(atPath: joined.path), attrs[.type] as? FileAttributeType == .typeSymbolicLink {
            throw outside
        }
        let ext = joined.pathExtension.lowercased()
        guard outputExtensions.contains(ext) else {
            throw Refusal("bad_request", "The output must end in .mp4, .mov or .m4v.")
        }
        return joined
    }

    // MARK: ffmpeg arguments and progress

    static func encodeArguments(input: String, output: String, options o: Options, encoder: String) -> [String] {
        var a = ["-hide_banner", "-nostdin", "-y", "-i", input]
        if o.width != nil || o.height != nil {
            a += ["-vf", "scale=\(o.width ?? -2):\(o.height ?? -2)"]
        }
        if let fps = o.fps { a += ["-r", String(format: "%g", fps)] }
        a += ["-c:v", encoder]
        // Never let VideoToolbox fall back to a software encoder: the point is the Mac's media engine.
        if encoder.hasSuffix("_videotoolbox") { a += ["-allow_sw", "0"] }
        if let k = o.bitrateKbps { a += ["-b:v", "\(k)k"] }
        else if let q = o.quality { a += ["-q:v", "\(q)"] }
        if o.codec == "hevc" { a += ["-tag:v", "hvc1"] }
        switch o.audio {
        case "none": a += ["-an"]
        case "copy": a += ["-c:a", "copy"]
        default: a += ["-c:a", "aac", "-b:a", "192k"]
        }
        if ["mp4", "m4v", "mov"].contains((output as NSString).pathExtension.lowercased()) { a += ["-movflags", "+faststart"] }
        a += ["-progress", "pipe:1", "-nostats", output]
        return a
    }

    static func probeArguments(input: String) -> [String] {
        ["-v", "error", "-print_format", "json", "-show_format", "-show_streams", input]
    }

    /// "Duration: 00:02:00.04," in ffmpeg's log -> seconds.
    static func duration(log: String) -> Double? {
        guard let r = log.range(of: "Duration: ") else { return nil }
        let rest = log[r.upperBound...].prefix(while: { $0 != "," && $0 != "\n" })
        let hms = rest.split(separator: ":").compactMap { Double($0) }
        guard hms.count == 3 else { return nil }
        return hms[0] * 3600 + hms[1] * 60 + hms[2]
    }

    /// One `-progress` line -> seconds done (`out_time_us`, or `out_time_ms`, which ffmpeg also gives in microseconds).
    static func progressSeconds(_ line: Substring) -> Double? {
        for key in ["out_time_us=", "out_time_ms="] where line.hasPrefix(key) {
            if let v = Double(line.dropFirst(key.count)), v >= 0 { return v / 1_000_000 }
        }
        return nil
    }

    static func fraction(done: Double, of total: Double?) -> Double {
        guard let total, total > 0 else { return 0 }
        return min(0.99, max(0, (done / total * 1000).rounded() / 1000))
    }
}

/// The helper's jobs. The Host owns one; Tests/MediaHelper drive it with a stand-in folder and tool.
final class WizardMediaJobs {
    private let lock = NSLock()
    private var jobs: [String: [String: Any]] = [:]
    private var order: [String] = []
    private var running: [String: Process] = [:]
    private var cachedCaps: (ffmpeg: String, available: Set<String>)?
    let root: () -> URL?
    let ffmpeg: () -> String?
    let encoderFor: [String: String]
    let logs: URL
    let keep = 20

    init(root: @escaping () -> URL?, ffmpeg: @escaping () -> String?, logs: URL,
         encoderFor: [String: String] = WizardMediaHelper.hardwareEncoders) {
        self.root = root; self.ffmpeg = ffmpeg; self.logs = logs; self.encoderFor = encoderFor
    }

    func reply(_ line: String) -> String {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        let arg = parts.count > 1 ? parts[1] : ""
        switch parts.first ?? "" {
        case "media-caps": return json(caps())
        case "media-encode": return json(start(arg))
        case "media-probe": return json(probe(arg))
        case "media-status": return json(status(arg))
        case "media-cancel": return json(cancel(arg))
        default: return json(["ok": false, "error": "unknown"])
        }
    }

    func caps() -> [String: Any] {
        guard let tool = ffmpeg() else {
            return WizardMediaHelper.capabilities(ffmpeg: nil, available: [], encoderFor: encoderFor)
        }
        lock.lock(); let cached = cachedCaps; lock.unlock()
        var available = cached?.ffmpeg == tool ? cached!.available : nil
        if available == nil {
            let listing = (try? Self.run(tool, ["-hide_banner", "-encoders"], timeout: 20).out) ?? ""
            available = WizardMediaHelper.encoders(listing: listing)
            lock.lock(); cachedCaps = (tool, available!); lock.unlock()
        }
        var o = WizardMediaHelper.capabilities(ffmpeg: tool, available: available!, encoderFor: encoderFor)
        o["shared"] = root() != nil
        return o
    }

    private func refusal(_ id: String?, _ r: WizardMediaHelper.Refusal) -> [String: Any] {
        var o: [String: Any] = ["ok": false, "status": "refused", "error": r.code, "message": r.message]
        if let id { o["job_id"] = id }
        return o
    }

    func start(_ text: String) -> [String: Any] {
        let req: WizardMediaHelper.Request
        do { req = try WizardMediaHelper.request(text, needsOutput: true) }
        catch let r as WizardMediaHelper.Refusal { return refusal(nil, r) } catch { return refusal(nil, .init("bad_request", "Bad request.")) }
        guard let root = root() else { return refusal(req.jobID, .init("no_files_folder", "This Mac shares no Files folder with WizardOS.")) }
        guard let tool = ffmpeg() else { return refusal(req.jobID, .init("no_ffmpeg", "ffmpeg is not installed on this Mac.")) }
        let caps = caps()
        guard let encoder = encoderFor[req.options.codec], (caps["encoders"] as? [String] ?? []).contains(encoder) else {
            return refusal(req.jobID, .init("no_hardware", "This Mac's ffmpeg has no \(encoderFor[req.options.codec] ?? req.options.codec) encoder."))
        }
        let input: URL, output: URL
        do {
            input = try WizardMediaHelper.resolve(req.input, root: root, existing: true)
            output = try WizardMediaHelper.resolve(req.output!, root: root, existing: false)
        } catch let r as WizardMediaHelper.Refusal { return refusal(req.jobID, r) } catch { return refusal(req.jobID, .init("bad_request", "Bad path.")) }
        guard input.standardizedFileURL.path != output.standardizedFileURL.path else {
            return refusal(req.jobID, .init("bad_request", "The output can't be the input."))
        }
        lock.lock()
        if !running.isEmpty { lock.unlock(); return refusal(req.jobID, .init("busy", "Another encode is running; one at a time.")) }
        if jobs[req.jobID] != nil { lock.unlock(); return refusal(req.jobID, .init("bad_request", "That job_id was used already.")) }
        let p = Process()
        running[req.jobID] = p
        remember(req.jobID, ["job_id": req.jobID, "kind": "encode", "status": "running", "progress": 0.0, "encoder": encoder,
                             "output": req.output!, "started": Date().timeIntervalSince1970])
        lock.unlock()
        try? FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let args = WizardMediaHelper.encodeArguments(input: input.path, output: output.path, options: req.options, encoder: encoder)
        launch(p, tool: tool, args: args, id: req.jobID, log: logs.appendingPathComponent("\(req.jobID).log"))
        lock.lock(); defer { lock.unlock() }
        return jobs[req.jobID] ?? ["job_id": req.jobID, "status": "running"]
    }

    private func launch(_ p: Process, tool: String, args: [String], id: String, log: URL) {
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.qualityOfService = .utility
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        FileManager.default.createFile(atPath: log.path, contents: Data("ffmpeg \(args.joined(separator: " "))\n".utf8))
        let logHandle = try? FileHandle(forWritingTo: log)
        _ = try? logHandle?.seekToEnd()
        var errText = ""
        var total: Double?
        let errLock = NSLock()
        err.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            guard !d.isEmpty else { h.readabilityHandler = nil; return }
            logHandle?.write(d)
            errLock.lock()
            errText += String(decoding: d, as: UTF8.self)
            if errText.count > 64_000 { errText = String(errText.suffix(32_000)) }
            if total == nil { total = WizardMediaHelper.duration(log: errText) }
            errLock.unlock()
        }
        var pending = ""
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else { h.readabilityHandler = nil; return }
            pending += String(decoding: d, as: UTF8.self)
            while let nl = pending.firstIndex(of: "\n") {
                let line = pending[..<nl]
                if let s = WizardMediaHelper.progressSeconds(line) {
                    errLock.lock(); let t = total; errLock.unlock()
                    self?.update(id) { $0["progress"] = WizardMediaHelper.fraction(done: s, of: t); $0["seconds_done"] = s }
                }
                pending = String(pending[pending.index(after: nl)...])
            }
        }
        p.terminationHandler = { [weak self] proc in
            Thread.sleep(forTimeInterval: 0.2)      // let the pipes drain into the log
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            try? logHandle?.close()
            errLock.lock(); let tail = String(errText.suffix(1500)); errLock.unlock()
            self?.finish(id, code: proc.terminationStatus, tail: tail)
        }
        do { try p.run() } catch {
            lock.lock(); running[id] = nil; lock.unlock()
            update(id) { $0["status"] = "failed"; $0["error"] = "ffmpeg_failed"; $0["message"] = "ffmpeg could not start." }
        }
    }

    private func finish(_ id: String, code: Int32, tail: String) {
        lock.lock(); running[id] = nil; lock.unlock()
        update(id) { j in
            let started = j["started"] as? Double ?? Date().timeIntervalSince1970
            j["seconds"] = ((Date().timeIntervalSince1970 - started) * 10).rounded() / 10
            j["log"] = tail
            if j["status"] as? String == "cancelled" { return }
            if code == 0 { j["status"] = "done"; j["progress"] = 1.0 }
            else { j["status"] = "failed"; j["error"] = "ffmpeg_failed"; j["message"] = "ffmpeg stopped with code \(code); see log." }
        }
    }

    func probe(_ text: String) -> [String: Any] {
        let req: WizardMediaHelper.Request
        do { req = try WizardMediaHelper.request(text, needsOutput: false) }
        catch let r as WizardMediaHelper.Refusal { return refusal(nil, r) } catch { return refusal(nil, .init("bad_request", "Bad request.")) }
        guard let root = root() else { return refusal(req.jobID, .init("no_files_folder", "This Mac shares no Files folder with WizardOS.")) }
        guard let tool = ffmpeg() else { return refusal(req.jobID, .init("no_ffmpeg", "ffmpeg is not installed on this Mac.")) }
        let probe = URL(fileURLWithPath: tool).deletingLastPathComponent().appendingPathComponent("ffprobe").path
        guard FileManager.default.isExecutableFile(atPath: probe) else {
            return refusal(req.jobID, .init("no_ffprobe", "ffprobe is not installed next to ffmpeg on this Mac."))
        }
        let input: URL
        do { input = try WizardMediaHelper.resolve(req.input, root: root, existing: true) }
        catch let r as WizardMediaHelper.Refusal { return refusal(req.jobID, r) } catch { return refusal(req.jobID, .init("bad_request", "Bad path.")) }
        guard let r = try? Self.run(probe, WizardMediaHelper.probeArguments(input: input.path), timeout: 30), r.code == 0,
              let parsed = try? JSONSerialization.jsonObject(with: Data(r.out.utf8)) else {
            return ["job_id": req.jobID, "kind": "probe", "status": "failed", "progress": 1.0, "error": "probe_failed"]
        }
        return ["job_id": req.jobID, "kind": "probe", "status": "done", "progress": 1.0, "probe": parsed]
    }

    func status(_ id: String) -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        guard let j = jobs[id.trimmingCharacters(in: .whitespaces)] else {
            return ["ok": false, "job_id": id, "status": "unknown", "error": "unknown_job"]
        }
        return j
    }

    func cancel(_ id: String) -> [String: Any] {
        let id = id.trimmingCharacters(in: .whitespaces)
        lock.lock()
        let p = running[id]
        lock.unlock()
        guard let p else { return status(id) }
        update(id) { $0["status"] = "cancelled"; $0["error"] = "cancelled" }
        p.terminate()
        return status(id)
    }

    private func update(_ id: String, _ change: (inout [String: Any]) -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard var j = jobs[id] else { return }
        change(&j)
        jobs[id] = j
    }

    /// Caller holds the lock. Keeps the newest `keep` jobs.
    private func remember(_ id: String, _ j: [String: Any]) {
        jobs[id] = j
        order.append(id)
        while order.count > keep, let old = order.first, running[old] == nil {
            order.removeFirst(); jobs[old] = nil
        }
    }

    /// Runs a short tool (encoders listing, ffprobe) with a time limit.
    static func run(_ tool: String, _ args: [String], timeout: TimeInterval) throws -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        var data = Data()
        let done = DispatchSemaphore(value: 0)
        try p.run()
        DispatchQueue.global().async { data = out.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); _ = done.wait(timeout: .now() + 2) }
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private func json(_ o: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]),
              let s = String(data: d, encoding: .utf8) else { return "{\"ok\":false}" }
        return s
    }
}
