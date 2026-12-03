import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Launch safety (try-wizard#241): the window must keep answering macOS from the first second, also on a Mac whose
/// keyboard or audio services are slow. Two rules live here so they can be tested anywhere:
///   * `WizardBoundedProcess`: run a small system tool with a time limit, off the caller's thread's run loop, and read
///     its output while it runs (a tool that prints more than a pipe holds can't deadlock us).
///   * `WizardHangWatch`: notice when the main thread stops answering and say which step it was in.

enum WizardBoundedProcess {
    struct Result: Equatable {
        var output: String
        var status: Int32?
        var timedOut: Bool
    }

    /// Runs `tool args` and waits at most `timeout` seconds. On time-out the tool is stopped (SIGTERM, then SIGKILL)
    /// and `timedOut` is true. Never spins the calling thread's run loop (unlike `Process.waitUntilExit`).
    static func run(_ tool: String, _ args: [String], timeout: TimeInterval) -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try p.run() } catch { return Result(output: "", status: nil, timedOut: false) }
        // Read while it runs, on its own thread; the write end closes when the tool (and anything it left) exits.
        let reader = out.fileHandleForReading
        let lock = NSLock()
        var data = Data()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            let d = reader.readDataToEndOfFile()
            lock.lock(); data = d; lock.unlock()
            readDone.signal()
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            if exited.wait(timeout: .now() + 0.5) == .timedOut { kill(p.processIdentifier, SIGKILL); _ = exited.wait(timeout: .now() + 0.5) }
            _ = readDone.wait(timeout: .now() + 0.2)
            lock.lock(); let partial = data; lock.unlock()
            return Result(output: String(decoding: partial, as: UTF8.self), status: nil, timedOut: true)
        }
        _ = readDone.wait(timeout: .now() + 1)
        lock.lock(); let all = data; lock.unlock()
        return Result(output: String(decoding: all, as: UTF8.self), status: p.terminationStatus, timedOut: false)
    }
}

/// Watches one queue (the main queue in the app) from a background thread. Every `interval` it asks the queue to
/// stamp the time; when the last stamp is older than `threshold`, it reports once per stall with the step the queue
/// was last known to be in (`step(_:)`), and again only after the queue has answered.
final class WizardHangWatch {
    private let threshold: TimeInterval
    private let interval: TimeInterval
    private let ping: (@escaping () -> Void) -> Void
    private let onHang: (_ seconds: TimeInterval, _ step: String) -> Void
    private let lock = NSLock()
    private var lastAnswer = Date()
    private var currentStep = "starting"
    private var reported = false
    private var stopped = false

    init(threshold: TimeInterval = 5, interval: TimeInterval = 1,
         ping: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
         onHang: @escaping (_ seconds: TimeInterval, _ step: String) -> Void) {
        self.threshold = threshold; self.interval = interval; self.ping = ping; self.onHang = onHang
    }

    /// Names what the watched queue is about to do (a launch step, a timer). Cheap; safe from any thread.
    func step(_ name: String) { lock.lock(); currentStep = name; lock.unlock() }
    var lastStep: String { lock.lock(); defer { lock.unlock() }; return currentStep }

    func start() {
        lock.lock(); lastAnswer = Date(); stopped = false; lock.unlock()
        let t = Thread { [weak self] in self?.loop() }
        t.name = "wizard.hang-watch"
        t.qualityOfService = .utility
        t.start()
    }
    func stop() { lock.lock(); stopped = true; lock.unlock() }

    private func loop() {
        while true {
            lock.lock(); let done = stopped; lock.unlock()
            if done { return }
            ping { [weak self] in
                guard let self else { return }
                self.lock.lock(); self.lastAnswer = Date(); self.reported = false; self.lock.unlock()
            }
            Thread.sleep(forTimeInterval: interval)
            lock.lock()
            let stalled = Date().timeIntervalSince(lastAnswer)
            let report = stalled >= threshold && !reported
            if report { reported = true }
            let name = currentStep
            lock.unlock()
            if report { onHang(stalled, name) }
        }
    }
}
