import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Downloads a WizardOS archive, or its ordered parts, into a folder on this Mac before anything is unpacked
/// (try-wizard#177). The installer used to write each received chunk straight into `tar -xJf -`: the end of the
/// archive expands into many GB of disk image, tar then takes a minute or more to accept a few MB, the download sat
/// still for longer than URLSession's 60 s request timeout, and a fresh install failed on a slow disk.
///
/// Here the network only ever writes to a file. Each part is checked against its own hash, a part that fails (lost
/// connection, timeout, HTTP error, wrong hash) is fetched again up to `attempts` times, parts already downloaded and
/// checked are kept for the next try, and the whole archive is checked against the feed's hash at the end.
///
/// Each part is handed on (`onPartReady`) as soon as it is in place and checked, so the installer unpacks it while the
/// next part downloads (try-wizard#328). The unpack reads the finished files; the network still never waits on tar.
final class WizardOSDownload: NSObject, URLSessionDataDelegate {
    struct Item: Equatable {
        let url: URL
        /// The part's own SHA-256; empty when the feed names one archive (then `wholeSHA256` is its hash).
        let sha256: String
        let bytes: Int64?
    }

    let items: [Item]
    let folder: URL
    let wholeSHA256: String
    let name: String
    var attempts = 3
    var retryDelay: TimeInterval = 2
    var requestTimeout: TimeInterval = 60
    /// Tests swap in a stub URLProtocol here.
    var configuration = URLSessionConfiguration.default
    /// Bytes on disk so far (kept parts included) and the expected total (0 when unknown).
    var onProgress: ((Int64, Int64) -> Void)?
    /// A part failed and is fetched again: (part number from 1, next attempt, reason).
    var onRetry: ((Int, Int, String) -> Void)?
    /// The archive's files in order, every hash checked; or the reason it couldn't be downloaded.
    var onDone: ((Result<[URL], Error>) -> Void)?
    /// Part (from 0) is in place and matches its own hash: called once per part, in order, before the next is fetched.
    var onPartReady: ((Int, URL) -> Void)?

    private let queue: OperationQueue = { let q = OperationQueue(); q.maxConcurrentOperationCount = 1; return q }()
    private var session: URLSession?
    private var index = 0
    private var attempt = 1
    private var handle: FileHandle?
    private var hasher = SHA256()
    private var keptBytes: Int64 = 0      // parts finished before the current one
    private var partReceived: Int64 = 0
    private var total: Int64 = 0
    private var failure: String?
    private var finished = false

    init(items: [Item], folder: URL, wholeSHA256: String, name: String = "WizardOS") {
        self.items = items
        self.folder = folder
        self.wholeSHA256 = wholeSHA256.lowercased()
        self.name = name
    }

    /// Where an item lands. Feed URLs end in the archive or part name (…/wizard-os-0.4.0.tar.xz.part03).
    func file(_ i: Int) -> URL {
        let last = items[i].url.lastPathComponent
        let safe = last.isEmpty || last == "/" || last.hasPrefix(".") ? "part\(i)" : last
        return folder.appendingPathComponent(String(format: "%02d-", i) + safe)
    }
    private func partial(_ i: Int) -> URL { file(i).appendingPathExtension("partial") }
    private var label: String { items.count > 1 ? "part \(index + 1) of \(items.count)" : "the archive" }

    static func error(_ s: String) -> NSError { NSError(domain: "Wizard", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }

    static func sha256(of url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func start() {
        let config = configuration
        config.timeoutIntervalForRequest = requestTimeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        queue.addOperation { [self] in
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                // Anything in the folder that isn't one of this download's files is left over from another try.
                let mine = Set(items.indices.map { file($0).lastPathComponent })
                for f in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
                where !mine.contains(f.lastPathComponent) { try? FileManager.default.removeItem(at: f) }
            } catch { return done(.failure(Self.error("Couldn't save the \(name) download on this Mac: \(error.localizedDescription)"))) }
            total = items.contains { $0.bytes == nil } ? 0 : items.reduce(0) { $0 + ($1.bytes ?? 0) }
            next()
        }
    }

    /// Runs on the delegate queue: skip parts already downloaded and checked, fetch the first one that isn't.
    private func next() {
        while index < items.count {
            let want = items[index].sha256.isEmpty ? (items.count == 1 ? wholeSHA256 : "") : items[index].sha256.lowercased()
            let f = file(index)
            if FileManager.default.fileExists(atPath: f.path) {
                if !want.isEmpty, (try? Self.sha256(of: f)) == want {
                    keptBytes += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    onProgress?(keptBytes, total); onPartReady?(index, f); index += 1; attempt = 1; continue
                }
                try? FileManager.default.removeItem(at: f)
            }
            fetch(); return
        }
        checkWhole()
    }

    private func fetch() {
        guard !finished else { return }
        let p = partial(index)
        try? FileManager.default.removeItem(at: p)
        guard FileManager.default.createFile(atPath: p.path, contents: nil),
              let h = try? FileHandle(forWritingTo: p) else {
            return done(.failure(Self.error("Couldn't save the \(name) download on this Mac.")))
        }
        handle = h; hasher = SHA256(); partReceived = 0; failure = nil
        session?.dataTask(with: items[index].url).resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { failure = "the server answered HTTP \(code)"; completionHandler(.cancel); return }
        if total == 0, items.count == 1, response.expectedContentLength > 0 { total = response.expectedContentLength }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do { try handle?.write(contentsOf: data) } catch {
            failure = "couldn't save it on this Mac (\(error.localizedDescription))"; dataTask.cancel(); return
        }
        hasher.update(data: data)
        partReceived += Int64(data.count)
        onProgress?(keptBytes + partReceived, total)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !finished else { return }   // cancelled
        try? handle?.close(); handle = nil
        var problem = failure ?? error?.localizedDescription
        let want = items[index].sha256.isEmpty ? (items.count == 1 ? wholeSHA256 : "") : items[index].sha256.lowercased()
        if problem == nil, !want.isEmpty, hasher.finalize().map({ String(format: "%02x", $0) }).joined() != want {
            problem = "it arrived damaged"
        }
        if let problem {
            try? FileManager.default.removeItem(at: partial(index))
            // Saving on this Mac failed: fetching again won't help.
            guard attempt < attempts, failure?.hasPrefix("couldn't save") != true else {
                return done(.failure(Self.error("Couldn't download \(name) (\(label)): \(problem). Check your connection and try again.")))
            }
            attempt += 1
            onRetry?(index + 1, attempt, problem)
            DispatchQueue.global().asyncAfter(deadline: .now() + retryDelay) { [self] in queue.addOperation { fetch() } }
            return
        }
        do {
            try? FileManager.default.removeItem(at: file(index))
            try FileManager.default.moveItem(at: partial(index), to: file(index))
        } catch { return done(.failure(Self.error("Couldn't save the \(name) download on this Mac: \(error.localizedDescription)"))) }
        keptBytes += partReceived; partReceived = 0
        onPartReady?(index, file(index))
        index += 1; attempt = 1
        next()
    }

    /// Every part matched its own hash; the archive as a whole must match the feed too.
    private func checkWhole() {
        let files = items.indices.map(file)
        if items.count > 1 || items.first?.sha256.isEmpty == false {
            var whole = SHA256()
            do {
                for f in files {
                    let h = try FileHandle(forReadingFrom: f); defer { try? h.close() }
                    while let chunk = try h.read(upToCount: 8 << 20), !chunk.isEmpty { whole.update(data: chunk) }
                }
            } catch { return done(.failure(Self.error("Couldn't read the \(name) download: \(error.localizedDescription)"))) }
            guard whole.finalize().map({ String(format: "%02x", $0) }).joined() == wholeSHA256 else {
                try? FileManager.default.removeItem(at: folder)
                return done(.failure(Self.error("The \(name) download was corrupted. Try again.")))
            }
        }
        done(.success(files))
    }

    /// Stop without calling onDone (the unpack failed, so the rest isn't needed). Parts already checked stay.
    func cancel() {
        queue.addOperation { [self] in
            guard !finished else { return }
            finished = true
            session?.invalidateAndCancel(); session = nil
            try? handle?.close(); handle = nil
            if index < items.count { try? FileManager.default.removeItem(at: partial(index)) }
        }
    }

    private func done(_ result: Result<[URL], Error>) {
        guard !finished else { return }
        finished = true
        session?.finishTasksAndInvalidate(); session = nil
        onDone?(result)
    }
}

// MARK: - Unpacking on every core (try-wizard#339)

/// try-wizard#339: the WizardOS disk (xz, about 3.3 GB) unpacked on one core. macOS's tar decodes xz single-threaded,
/// so on an Apple Silicon Mac the unpack (226 s on a 3-core GitHub Mac) took longer than the download (29 s). The disk
/// is written as many independent xz blocks (`xz -T0`, 24 MiB each), so it decodes on every core with liblzma's
/// multi-threaded decoder: the same file, the same bytes out, a few times faster. tar then gets plain tar (`-xSf`, holes
/// kept sparse).
///
/// macOS ships liblzma (/usr/lib/liblzma.5.dylib, 5.4.3 on macOS 15, with `lzma_stream_decoder_mt`) but no header, so
/// it is loaded with dlopen and driven through its stable C ABI (lzma_stream and lzma_mt layouts are fixed for liblzma
/// 5.x on 64-bit). zstd was not an option: macOS's tar reads it only by running a `zstd` program, which a Mac without
/// Homebrew lacks. If the library or its threaded decoder can't be loaded, `init` returns nil and the installer falls
/// back to `tar -xJSf` exactly as before.
public final class WizardXZ {
    public struct Failure: Error, CustomStringConvertible {
        public let code: Int32
        public var description: String {
            switch code {
            case 5, 6: return "xz: out of memory (\(code))"
            case 7: return "xz: not an xz file"
            case 9: return "xz: the data is damaged"
            case 10: return "xz: the file ends too early"
            default: return "xz: error \(code)"
            }
        }
    }

    /// Where liblzma lives: macOS's own copy first, then the usual Linux name (tests on Linux).
    public static let libraryPaths = ["/usr/lib/liblzma.5.dylib", "liblzma.so.5"]

    private typealias DecoderMT = @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer) -> Int32
    private typealias Code = @convention(c) (UnsafeMutableRawPointer, Int32) -> Int32
    private typealias End = @convention(c) (UnsafeMutableRawPointer) -> Void
    private typealias Version = @convention(c) () -> UnsafePointer<CChar>

    // lzma.h constants and the lzma_stream field offsets (64-bit).
    private static let ok: Int32 = 0, streamEnd: Int32 = 1, run: Int32 = 0, finishAction: Int32 = 3
    private static let concatenated: UInt32 = 0x08
    private static let nextIn = 0, availIn = 8, nextOut = 24, availOut = 32

    private let strm: UnsafeMutableRawPointer
    private let code: Code
    private let end: End
    private let out: UnsafeMutableRawPointer
    private let outSize: Int
    /// Threads the decoder may use, and liblzma's version (for the log).
    public let threads: Int
    public let version: String
    /// The whole xz stream has been decoded.
    public private(set) var finished = false

    /// A multi-threaded xz decoder, or nil when this system's liblzma has none (the caller keeps `tar -xJ`).
    /// `memoryLimit`: above it liblzma decodes the next block on one thread instead of failing.
    public init?(threads: Int = ProcessInfo.processInfo.activeProcessorCount,
                 memoryLimit: UInt64 = WizardXZ.defaultMemoryLimit(),
                 outputSize: Int = 4 << 20, libraries: [String] = WizardXZ.libraryPaths) {
        guard threads > 0, outputSize > 0 else { return nil }
        var handle: UnsafeMutableRawPointer?
        for path in libraries {
            if let h = dlopen(path, RTLD_NOW | RTLD_LOCAL), dlsym(h, "lzma_stream_decoder_mt") != nil { handle = h; break }
        }
        guard let h = handle, let decoderSym = dlsym(h, "lzma_stream_decoder_mt"), let codeSym = dlsym(h, "lzma_code"),
              let endSym = dlsym(h, "lzma_end"), let versionSym = dlsym(h, "lzma_version_string") else { return nil }
        let decoder = unsafeBitCast(decoderSym, to: DecoderMT.self)
        code = unsafeBitCast(codeSym, to: Code.self)
        end = unsafeBitCast(endSym, to: End.self)
        version = String(cString: unsafeBitCast(versionSym, to: Version.self)())
        // LZMA_STREAM_INIT is all zeros (136 bytes in liblzma 5.x; room to spare).
        strm = calloc(1, 256)!
        // lzma_mt (128 bytes): flags @0, threads @4, memlimit_threading @64, memlimit_stop @72; the rest stays zero.
        let mt = calloc(1, 256)!
        defer { free(mt) }
        mt.storeBytes(of: Self.concatenated, toByteOffset: 0, as: UInt32.self)
        mt.storeBytes(of: UInt32(min(threads, 64)), toByteOffset: 4, as: UInt32.self)
        mt.storeBytes(of: memoryLimit, toByteOffset: 64, as: UInt64.self)
        mt.storeBytes(of: UInt64.max, toByteOffset: 72, as: UInt64.self)
        guard decoder(strm, mt) == Self.ok else { free(strm); return nil }
        self.threads = min(threads, 64)
        outSize = outputSize
        out = malloc(outputSize)!
    }

    deinit { end(strm); free(strm); free(out) }

    /// An eighth of this Mac's memory, between 256 MiB and 2 GiB (each thread holds about one 24 MiB block in and out).
    public static func defaultMemoryLimit() -> UInt64 {
        min(max(ProcessInfo.processInfo.physicalMemory / 8, 256 << 20), 2 << 30)
    }

    /// Decode the next piece of the archive; `sink` gets the plain bytes in order (valid only during the call).
    public func decode(_ data: Data, _ sink: (UnsafeRawBufferPointer) throws -> Void) throws {
        try data.withUnsafeBytes { try decode($0, sink) }
    }

    public func decode(_ input: UnsafeRawBufferPointer, _ sink: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard input.count > 0, let base = input.baseAddress else { return }
        if finished { throw Failure(code: 9) }   // bytes after the end of the stream
        strm.storeBytes(of: base, toByteOffset: Self.nextIn, as: UnsafeRawPointer.self)
        strm.storeBytes(of: input.count, toByteOffset: Self.availIn, as: Int.self)
        defer {   // never keep a pointer into the caller's buffer
            strm.storeBytes(of: nil, toByteOffset: Self.nextIn, as: UnsafeRawPointer?.self)
            strm.storeBytes(of: 0, toByteOffset: Self.availIn, as: Int.self)
        }
        try step(Self.run, sink)
    }

    /// No more input: hand on what liblzma still holds. Throws when the stream ended early or is damaged.
    public func finish(_ sink: (UnsafeRawBufferPointer) throws -> Void) throws {
        if finished { return }
        try step(Self.finishAction, sink)
        if !finished { throw Failure(code: 10) }
    }

    private func step(_ action: Int32, _ sink: (UnsafeRawBufferPointer) throws -> Void) throws {
        while true {
            strm.storeBytes(of: out, toByteOffset: Self.nextOut, as: UnsafeMutableRawPointer.self)
            strm.storeBytes(of: outSize, toByteOffset: Self.availOut, as: Int.self)
            let ret = code(strm, action)
            let left = strm.load(fromByteOffset: Self.availOut, as: Int.self)
            if left < outSize { try sink(UnsafeRawBufferPointer(start: out, count: outSize - left)) }
            if ret == Self.streamEnd { finished = true; return }
            guard ret == Self.ok else { throw Failure(code: ret) }
            let inputLeft = strm.load(fromByteOffset: Self.availIn, as: Int.self)
            // RUN: back for more input once this piece is taken and the output buffer wasn't filled.
            // FINISH: liblzma keeps going (OK) until the stream ends or reports an error.
            if action == Self.run && inputLeft == 0 && left > 0 { return }
        }
    }
}
