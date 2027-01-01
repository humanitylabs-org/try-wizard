import AppKit
import Darwin
import Virtualization

// Wizard Host: the menu-bar service that runs WizardOS (a lightweight Linux VM on
// Apple's Virtualization framework) and keeps it running after the Wizard window closes.

func log(_ message: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
    let url = WizardShared.logsDir.appendingPathComponent("host.log")
    if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.data(using: .utf8)!.write(to: url)
    }
}

// MARK: - Byte pump between a loopback TCP socket and a guest vsock connection

final class Pipe2 {
    let tcp: Int32
    let conn: VZVirtioSocketConnection
    private var remaining = 2
    private let lock = NSLock()
    init(tcp: Int32, conn: VZVirtioSocketConnection) { self.tcp = tcp; self.conn = conn }

    // Every live pump, so they can all be cut when WizardOS stops. A vsock connection to a VM that stopped never
    // reports EOF: its pump threads stayed blocked and the window's keep-alive TCP connection stayed open but dead,
    // so the window's requests hung with no answer and no error ("Can't reach Wizard" until the app restarted).
    private static var live: [ObjectIdentifier: Pipe2] = [:]
    private static let liveLock = NSLock()
    private var cut = false

    /// Cut every bridged connection (WizardOS is stopping or starting): the window sees a reset and reconnects.
    static func dropAll() {
        liveLock.lock(); let pipes = Array(live.values); liveLock.unlock()
        for p in pipes { p.drop() }
        if !pipes.isEmpty { log("bridge: closed \(pipes.count) window connection(s) to the stopped WizardOS") }
    }

    private func drop() {
        lock.lock(); let first = !cut; cut = true; lock.unlock()
        guard first else { return }
        shutdown(tcp, SHUT_RDWR)                 // wakes both pump threads; finish() closes the descriptors
        shutdown(conn.fileDescriptor, SHUT_RDWR)
    }

    func run() {
        Self.liveLock.lock(); Self.live[ObjectIdentifier(self)] = self; Self.liveLock.unlock()
        let v = conn.fileDescriptor
        spawn(from: tcp, to: v)
        spawn(from: v, to: tcp)
    }

    private func spawn(from a: Int32, to b: Int32) {
        let t = Thread { [self] in
            var buf = [UInt8](repeating: 0, count: 65536)
            outer: while true {
                let n = buf.withUnsafeMutableBytes { read(a, $0.baseAddress, 65536) }
                if n <= 0 { break }
                var off = 0
                while off < n {
                    let w = buf.withUnsafeBytes { write(b, $0.baseAddress! + off, n - off) }
                    if w <= 0 { break outer }
                    off += w
                }
            }
            shutdown(b, SHUT_WR)
            finish()
        }
        t.stackSize = 256 * 1024
        t.start()
    }

    private func finish() {
        lock.lock(); remaining -= 1; let done = remaining == 0; lock.unlock()
        if done {
            Self.liveLock.lock(); Self.live[ObjectIdentifier(self)] = nil; Self.liveLock.unlock()
            close(tcp); conn.close()
        }
    }
}

final class LoopbackBridge {
    let hostPort: UInt16
    let guestPort: UInt32
    weak var vm: VMController?
    private var fd: Int32 = -1

    init(hostPort: UInt16, guestPort: UInt32, vm: VMController) {
        self.hostPort = hostPort; self.guestPort = guestPort; self.vm = vm
    }

    /// Listening on its Mac port. A port another macOS user's Wizard holds stays unbound (try-wizard#234).
    var isBound: Bool { fd >= 0 }
    private(set) var lastErrno: Int32 = 0

    /// Bind the Mac port (again, after a failure). Returns whether it is bound.
    @discardableResult
    func start() -> Bool {
        if fd >= 0 { return true }
        let (listening, code) = WizardLoopback.listen(port: hostPort)
        guard listening >= 0 else {
            lastErrno = code
            log("bridge \(hostPort): bind/listen failed errno=\(code)"); return false
        }
        fd = listening; lastErrno = 0
        log("bridge 127.0.0.1:\(hostPort) -> guest vsock \(guestPort)")
        let t = Thread { [self] in
            while true {
                let c = accept(listening, nil, nil)
                if c < 0 { continue }
                var one: Int32 = 1
                setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
                DispatchQueue.main.async { self.connect(c) }
            }
        }
        t.start()
        return true
    }

    private func connect(_ c: Int32) {
        guard let dev = vm?.socketDevice else { close(c); return }
        dev.connect(toPort: guestPort) { result in
            switch result {
            case .success(let conn): Pipe2(tcp: c, conn: conn).run()
            case .failure: close(c)
            }
        }
    }
}

// MARK: - Cold PID1 serial readiness

// The kernel may discard input queued before hvc0 is initialized. Observe this
// boot's actual shell prompt before sending anything; never retry PID1 exec.
// All calls are serialized on the VM's main queue. The generation also rejects
// callbacks queued before cancellation/restart. Console bytes are never logged.
final class ColdBootstrapSerial {
    enum Outcome: Equatable { case waiting, delivered, inactive, failed(String) }
    static let command = "mount -t proc proc /proc 2>/dev/null; mount -t sysfs sysfs /sys 2>/dev/null; mount -o remount,rw /; mkdir -p /run/wizard-update; mount -t virtiofs -o ro wizard-update /run/wizard-update && exec /usr/bin/python3 /run/wizard-update/source/next/guest/cold-bootstrap.py init\n"
    let generation = UUID()
    let input = Pipe()
    private let reader: FileHandle
    private var deadline: TimeInterval
    private let timeout: TimeInterval
    private var tail = Data()
    private var active = true
    private(set) var delivered = false

    init(console: URL, now: TimeInterval, timeout: TimeInterval = 60) throws {
        reader = try FileHandle(forReadingFrom: console)
        deadline = now + timeout
        self.timeout = timeout
    }

    func poll(generation: UUID, now: TimeInterval) -> Outcome {
        guard generation == self.generation, active else { return .inactive }
        guard now < deadline else {
            cancelWaiting()
            return .failed("Cold bootstrap shell readiness timed out; no command sent")
        }
        do {
            // Incremental and bounded, including unusually noisy kernel boots.
            tail.append(try reader.read(upToCount: 65536) ?? Data())
            let text = String(decoding: tail, as: UTF8.self).replacingOccurrences(of: "\r", with: "")
            let prompt = "/bin/sh: 0: can't access tty; job control turned off\n# "
            guard text.hasSuffix(prompt) else {
                tail = Data(tail.suffix(1024))
                return .waiting
            }
            // Latch BEFORE writing: even a partial/failed write cannot retry init.
            delivered = true
            cancelWaiting()
            try input.fileHandleForWriting.write(contentsOf: Data(Self.command.utf8))
            return .delivered
        } catch {
            cancelWaiting()
            return .failed("Cold bootstrap serial I/O failed; command will not be retried")
        }
    }

    /// Count readiness from the VM's actual start. macOS can hold `VZVirtualMachine.start` behind a permission
    /// prompt for the shared folder; that wait is the owner's, not the guest's.
    func arm(now: TimeInterval) { deadline = now + timeout }

    func cancelWaiting() {
        active = false
        tail.removeAll()
        try? reader.close()
        // Keep the input writer open while PID1 is alive: EOF can panic Linux.
    }

    func closeAfterStop() {
        cancelWaiting()
        try? input.fileHandleForWriting.close()
        try? input.fileHandleForReading.close()
    }
}

// MARK: - Bring from this Mac (Mac setup's "Bring what your old AI knows")

/// The Host's one packing job. The work folder is in Wizard's own data folder; the zips go to the owner's shared
/// files folder (Inbox), which the VM mounts, so the Importer app finds them. No shared folder: nothing is offered.
enum WizardBringFromMacHost {
    static let job = WizardBringJob(
        home: FileManager.default.homeDirectoryForCurrentUser,
        work: WizardShared.supportDir.appendingPathComponent("bring-from-mac", isDirectory: true),
        inbox: { WizardShared.activeSharedFolder?.appendingPathComponent("Inbox", isDirectory: true) },
        // The ChatGPT and Claude apps, by bundle id (Launch Services), only from /Applications or ~/Applications.
        appAt: { bundle in
            NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundle)
                .compactMap { WizardBringFromMac.inApplications($0, home: FileManager.default.homeDirectoryForCurrentUser) }.first
        })
}

// MARK: - Media helper (try-wizard#435)

/// WizardOS asks the Mac to encode with VideoToolbox (Shared/MediaHelper.swift). Off unless the owner sets
/// `defaults write org.humanitylabs.wizard.mvp MediaHelper -bool YES`; off, media lines get `unavailable` as before.
enum WizardMediaHelperHost {
    static var on: Bool { UserDefaults(suiteName: WizardShared.appBundleID)?.bool(forKey: WizardMediaHelper.switchKey) == true }
    static let jobs = WizardMediaJobs(
        root: { WizardShared.activeSharedFolder },
        ffmpeg: { WizardMediaHelper.locate("ffmpeg", bundled: Bundle.main.resourceURL?.appendingPathComponent("media", isDirectory: true)) },
        logs: WizardShared.supportDir.appendingPathComponent("media-helper", isDirectory: true))
}

// MARK: - WizardOS virtual machine

final class VMController: NSObject, VZVirtualMachineDelegate, VZVirtioSocketListenerDelegate {
    enum State: String { case notInstalled, stopped, starting, running, stopping, error }

    private(set) var state: State = .stopped { didSet { writeStatus(); onChange?() } }
    var onChange: (() -> Void)?
    private var vm: VZVirtualMachine?
    private(set) var socketDevice: VZVirtioSocketDevice?
    private let openURLListener = VZVirtioSocketListener()
    private var bootStartedAt: Date?
    private var readyAt: Date?
    private var lastError: String?
    private var heldConnections: [VZVirtioSocketConnection] = []
    /// Asked before every boot: nil = go, else why this WizardOS must not boot (try-wizard#234: another macOS user's
    /// Wizard holds this Mac's Wizard ports, so this one would be unreachable and its window would show theirs).
    var startBlocker: (() -> String?)?
    /// host-status.json `loopback`: WizardLoopback.bound or .taken (try-wizard#234).
    var loopback: String? { didSet { writeStatus() } }

    override init() {
        super.init()
        openURLListener.delegate = self
        state = WizardShared.osInstalled ? .stopped : .notInstalled
    }

    var bootSeconds: Double? {
        guard let a = bootStartedAt, let b = readyAt else { return nil }
        return b.timeIntervalSince(a)
    }

    func start() {
        guard vm == nil || vm?.state == .stopped else { return }
        cleanupColdSerial()
        Pipe2.dropAll()     // a forced stop doesn't call guestDidStop: never carry a connection into the new boot
        guard WizardShared.osInstalled else { state = .notInstalled; return }
        if let blocked = startBlocker?() { fail(blocked); return }
        if let free = Self.freeBytes(), free < Self.minFreeToStart {
            fail(String(format: "Not enough free space on this Mac to run WizardOS safely (%.1f GB free, needs %.0f GB).",
                        Double(free) / 1e9, Double(Self.minFreeToStart) / 1e9))
            return
        }
        do {
            let config = try makeConfiguration()
            let machine = VZVirtualMachine(configuration: config)
            machine.delegate = self
            vm = machine
            socketDevice = machine.socketDevices.first as? VZVirtioSocketDevice
            socketDevice?.setSocketListener(openURLListener, forPort: WizardShared.hostOpenURLPort)
            bootStartedAt = Date(); readyAt = nil; lastError = nil
            state = .starting
            log("starting WizardOS (cpus=\(config.cpuCount) mem=\(config.memorySize >> 20)MiB)"
                + (WizardShared.vmResourcesOn ? " preset=\(vmSizing?.preset.rawValue ?? "shared")" : ""))
            machine.start { [weak self] result in
                guard let self, self.vm === machine, self.state == .starting else { return }
                if case .failure(let error) = result {
                    self.fail("VM failed to start: \(error.localizedDescription)")
                } else {
                    if self.coldSerial != nil { self.waitForColdShell(machine) }
                    else { self.waitUntilReady() }
                    self.watchDiskSpace()
                }
            }
        } catch {
            fail("VM configuration failed: \(error.localizedDescription)")
        }
    }

    // WizardOS's disk is a sparse file: when the Mac's volume fills up, its writes fail and the guest file system is
    // damaged. Refuse to start below 2 GB free; shut down cleanly below 1 GB while running.
    static let minFreeToStart: Int64 = 2_000_000_000
    static let minFreeRunning: Int64 = 1_000_000_000
    static func freeBytes() -> Int64? {
        let v = try? WizardShared.osDir.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return v?.volumeAvailableCapacity.map(Int64.init)
    }
    private var diskTimer: Timer?
    private func watchDiskSpace() {
        diskTimer?.invalidate()
        diskTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] t in
            guard let self, self.state == .running || self.state == .starting else { t.invalidate(); return }
            if let free = Self.freeBytes(), free < Self.minFreeRunning {
                log(String(format: "only %.2f GB free on this Mac; stopping WizardOS to protect its disk", Double(free) / 1e9))
                self.stop { [weak self] in self?.lastError = "Stopped: this Mac is almost out of disk space."; self?.state = .error }
            }
        }
    }

    private func fail(_ message: String) {
        cleanupColdSerial()
        log(message); lastError = message; vm = nil; socketDevice = nil; state = .error
    }

    private func waitUntilReady() {
        let started = bootStartedAt
        func poll() {
            guard state == .starting, started == bootStartedAt else { return }
            WizardShared.probeReady { ok in
                DispatchQueue.main.async {
                    if ok {
                        self.readyAt = Date()
                        log(String(format: "WizardOS ready in %.2fs", self.bootSeconds ?? -1))
                        self.state = .running
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: poll)
                    }
                }
            }
        }
        poll()
    }

    var canTerminateWithoutStopping: Bool { vm == nil || vm?.state == .stopped }
    func stop(completion: (() -> Void)? = nil) { stop(forceOnTimeout: true, completion: completion) }
    /// The clean-stop budget of the stop that ends a guest update's maintenance boot (request `maintenance: true`,
    /// WizardGuestActivation.finish). try-wizard#191: the guest's own clean poweroff can take longer than 90 s (systemd
    /// gives each unit up to 90 s, the Hermes engine has a 1 min stop grace); still never a forced stop.
    static let maintenanceStopBudget: TimeInterval = 240
    func stop(forceOnTimeout: Bool, budget: TimeInterval = 90, onTimeout: (() -> Void)? = nil, completion: (() -> Void)? = nil) {
        Pipe2.dropAll()
        guard let machine = vm else { completion?(); return }
        guard state == .running || state == .starting || state == .error else {
            // A concurrent shutdown is not evidence that the disk is stopped.
            onTimeout?(); return
        }
        // A cold maintenance boot whose bootstrap command was never sent has run only the kernel and the bare
        // PID1 shell. Nothing listens on the control port there, so a clean poweroff can never arrive and the
        // update path (no forced stop) used to sit in "stopping" forever. Nothing in the guest has written to
        // the disk, and a failed activation restores the stopped-disk rollback clone anyway: stop it directly.
        let idleColdBoot = coldSerial.map { !$0.delivered } ?? false
        cancelColdSerialWait()
        state = .stopping
        log("stopping WizardOS")
        var finished = false
        var timedOut = false
        let done = { [weak self] in
            guard !finished, self?.vm === machine else { return }
            finished = true
            self?.stopCompletion = nil
            self?.cleanupColdSerial()
            self?.vm = nil; self?.socketDevice = nil
            self?.state = .stopped
            // A late guest stop must not overwrite a terminal update failure.
            if !timedOut { completion?() }
        }
        stopCompletion = done
        if idleColdBoot {
            log("maintenance boot never received its command; stopping it directly")
            machine.stop { error in
                DispatchQueue.main.async {
                    guard error == nil else {
                        log("maintenance boot stop failed: \(error!.localizedDescription)")
                        try? WizardUpdate.write(["nonce": WizardUpdate.json(WizardUpdate.request)["nonce"] ?? "", "state": "failed", "error": "VM stop failed; disk retained"], WizardUpdate.response)
                        onTimeout?(); return
                    }
                    done()
                }
            }
            return
        }
        // Ask WizardOS to power off cleanly; force-stop if it hasn't within the budget (90 s; Docker stops every app first).
        socketDevice?.connect(toPort: WizardShared.guestControlPort) { result in
            if case .success(let conn) = result {
                _ = "poweroff\n".withCString { write(conn.fileDescriptor, $0, 9) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { conn.close() }
            } else if machine.canRequestStop {
                try? machine.requestStop()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + budget) {
            guard !finished else { return }
            if !forceOnTimeout {
                timedOut = true
                log("update clean shutdown timed out; keeping prior Host, no forced VM stop")
                try? WizardUpdate.write(["nonce": WizardUpdate.json(WizardUpdate.request)["nonce"] ?? "", "state": "failed", "error": "Clean shutdown timed out"], WizardUpdate.response)
                onTimeout?()
                return
            }
            log("clean shutdown timed out; forcing stop")
            machine.stop { error in
                DispatchQueue.main.async {
                    guard error == nil else {
                        try? WizardUpdate.write(["nonce": WizardUpdate.json(WizardUpdate.request)["nonce"] ?? "", "state": "failed", "error": "VM stop failed; disk retained"], WizardUpdate.response)
                        onTimeout?(); return
                    }
                    done()
                }
            }
        }
    }
    private var stopCompletion: (() -> Void)?

    /// Pause / resume the running VM (VZ): the vCPUs stop, so nothing reaches disk.img while paused. Used around the
    /// update's disk copy (OSUpdates.liveBackup); `state` stays `.running`.
    func pause(_ done: @escaping (Bool) -> Void) {
        guard state == .running, let machine = vm, machine.canPause else { done(false); return }
        machine.pause { result in
            DispatchQueue.main.async {
                if case .failure(let e) = result { log("pause failed: \(e.localizedDescription)"); done(false) } else { done(true) }
            }
        }
    }
    func resume(_ done: @escaping (Bool) -> Void) {
        guard let machine = vm, machine.canResume else { done(false); return }
        machine.resume { result in
            DispatchQueue.main.async {
                if case .failure(let e) = result { log("resume failed: \(e.localizedDescription)"); done(false) } else { done(true) }
            }
        }
    }

    /// One fixed command on the guest control channel (vsock 9100, wizard-ctl); the reply is everything the guest
    /// writes before it closes the connection. nil when WizardOS isn't running or didn't answer in time.
    func control(_ command: String, timeout: TimeInterval = 60, _ done: @escaping (Data?) -> Void) {
        guard state == .running, let device = socketDevice else { done(nil); return }
        device.connect(toPort: WizardShared.guestControlPort) { result in
            guard case .success(let conn) = result else { DispatchQueue.main.async { done(nil) }; return }
            DispatchQueue.global(qos: .utility).async {
                let fd = conn.fileDescriptor
                let line = Array((command + "\n").utf8)
                let sent = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } == line.count
                var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                var out = Data()
                var buf = [UInt8](repeating: 0, count: 65536)
                while sent, out.count < 4 << 20 {
                    let n = read(fd, &buf, buf.count)
                    if n <= 0 { break }
                    out.append(buf, count: n)
                }
                conn.close()
                DispatchQueue.main.async { done(sent && !out.isEmpty ? out : nil) }
            }
        }
    }

    func runGuestPatch(until deadline: Date = Date().addingTimeInterval(90), _ complete: @escaping ([String: Any]?) -> Void) {
        guard state == .running, let machine = vm, let device = machine.socketDevices.first as? VZVirtioSocketDevice else { complete(nil); return }
        device.connect(toPort: WizardShared.guestDevShellPort) { [weak self] result in
            guard let self else { complete(nil); return }
            switch result {
            case .failure:
                if WizardShared.coldBootstrapToken != nil && Date() < deadline {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.runGuestPatch(until: deadline, complete) }
                } else { complete(nil) }
            case .success(let connection):
                self.heldConnections.append(connection)
                var finished = false
                let done: ([String: Any]?) -> Void = { receipt in
                    guard !finished else { return }; finished = true
                    connection.close(); self.heldConnections.removeAll { $0 === connection }
                    complete(receipt)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 900) { done(nil) }
                DispatchQueue.global(qos: .utility).async {
                    let handle = FileHandle(fileDescriptor: connection.fileDescriptor, closeOnDealloc: false)
                    do {
                        try handle.write(contentsOf: Data((WizardGuestPatchCommand.script + "\n").utf8))
                        let data = try handle.readToEnd() ?? Data()
                        let text = String(data: data, encoding: .utf8) ?? ""
                        let line = text.split(separator: "\n").first(where: { $0.hasPrefix("WIZARD_PATCH_OK ") })
                        let bytes = line.flatMap { String($0.dropFirst("WIZARD_PATCH_OK ".count)).data(using: .utf8) }
                        let receipt = bytes.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                        DispatchQueue.main.async { done(receipt) }
                    } catch { DispatchQueue.main.async { done(nil) } }
                }
            }
        }
    }

    func restart() { stop { [weak self] in self?.start() } }

    // VZVirtualMachineDelegate
    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        DispatchQueue.main.async {
            guard self.vm === virtualMachine else { return }
            self.cleanupColdSerial()
            Pipe2.dropAll()
            log("WizardOS powered off")
            if let c = self.stopCompletion { self.stopCompletion = nil; c() }
            else { self.vm = nil; self.socketDevice = nil; self.state = .stopped }
        }
    }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        DispatchQueue.main.async {
            guard self.vm === virtualMachine else { return }
            Pipe2.dropAll()
            self.fail("WizardOS stopped: \(error.localizedDescription)")
        }
    }

    // Guest -> Mac: open https links in the default browser.
    func listener(_ listener: VZVirtioSocketListener, shouldAcceptNewConnection connection: VZVirtioSocketConnection,
                  from socketDevice: VZVirtioSocketDevice) -> Bool {
        heldConnections.append(connection)
        let fd = connection.fileDescriptor
        DispatchQueue.global().async {
            var buf = [UInt8](repeating: 0, count: 2100)
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, 2100) }
            var reply = "unavailable\n"
            let line = n > 0 ? String(bytes: buf[0..<n], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            if let line, line.hasPrefix("open-url "), let url = URL(string: String(line.dropFirst(9))),
               url.scheme == "https", url.host != nil {
                _ = DispatchQueue.main.sync { NSWorkspace.shared.open(url) }
                reply = "opened\n"
                log("opened link from WizardOS: \(url.host ?? "")")
            } else if let line, line.hasPrefix("bring-") {
                // Mac setup's "Bring what your old AI knows" (BringFromMac.swift): counts and allowlisted zips only.
                reply = WizardBringFromMacHost.job.reply(line) + "\n"
                if !line.hasPrefix("bring-status") { log("bring from Mac: \(line.prefix(40))") }
            } else if let line, line.hasPrefix("media-"), WizardMediaHelperHost.on {
                // try-wizard#435: encode/probe with this Mac's ffmpeg + VideoToolbox, paths inside the Files folder only.
                reply = WizardMediaHelperHost.jobs.reply(line) + "\n"
                if !line.hasPrefix("media-status") { log("media helper: \(line.split(separator: " ").first ?? "")") }
            }
            let bytes = Array(reply.utf8)
            var sent = 0
            while sent < bytes.count {
                let w = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                if w <= 0 { break }
                sent += w
            }
            DispatchQueue.main.async {
                connection.close()
                self.heldConnections.removeAll { $0 === connection }
            }
        }
        return true
    }

    private var coldSerial: ColdBootstrapSerial?
    private var coldSerialTimer: Timer?

    private func cancelColdSerialWait() {
        coldSerialTimer?.invalidate(); coldSerialTimer = nil
        coldSerial?.cancelWaiting()
    }

    private func cleanupColdSerial() {
        cancelColdSerialWait()
        coldSerial?.closeAfterStop(); coldSerial = nil
    }

    private func waitForColdShell(_ machine: VZVirtualMachine) {
        guard let serial = coldSerial, state == .starting else { return }
        serial.arm(now: ProcessInfo.processInfo.systemUptime)
        let generation = serial.generation
        coldSerialTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self, weak machine] timer in
            guard let self, let machine, self.vm === machine,
                  self.coldSerial?.generation == generation, self.state == .starting else {
                timer.invalidate(); return
            }
            switch serial.poll(generation: generation, now: ProcessInfo.processInfo.systemUptime) {
            case .waiting: break
            case .delivered:
                timer.invalidate(); self.coldSerialTimer = nil
                log("Cold bootstrap command delivered after PID1 shell readiness")
                self.state = .running
            case .failed(let message):
                timer.invalidate(); self.coldSerialTimer = nil
                // Keep the live VM and writer owned. Never fall back to normal
                // boot or drop its disk ownership; activation must stop/rollback.
                log(message); self.lastError = message; self.state = .error
            case .inactive:
                timer.invalidate(); self.coldSerialTimer = nil
            }
        }
    }
    private func makeConfiguration() throws -> VZVirtualMachineConfiguration {
        let dir = WizardShared.osDir
        let manifest = (try? JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("manifest.json")))) as? [String: Any] ?? [:]
        let boot = VZLinuxBootLoader(kernelURL: dir.appendingPathComponent("boot/vmlinux"))
        boot.initialRamdiskURL = dir.appendingPathComponent("boot/initrd")
        boot.commandLine = (manifest["cmdline"] as? String) ?? "console=hvc0 root=/dev/vda rw quiet"
        // Public DNS next to the Mac's NAT DNS on every disk, also one the bundled guest update never reached (the 0.4.0
        // download predates 50-wizard-dns.conf): systemd-resolved takes nameserver= from the kernel command line as its
        // global servers, the same as that drop-in's DNS=, and Docker hands them to the engine container. Without
        // them a Mac whose NAT DNS truncates answers (Tailscale) can't reach Nous, so Start free fails (try-wizard#192).
        if !boot.commandLine.contains("nameserver=") { boot.commandLine += " nameserver=1.1.1.1 nameserver=9.9.9.9" }
        if let token = WizardShared.coldBootstrapToken {
            // Fixed command line: bypass systemd completely until PID1 seals Docker.
            boot.commandLine = "console=hvc0 root=/dev/vda rw init=/bin/sh wizard.dev=1 wizard.cold=\(token)"
        }
        // Developer/QA only: with ~/Library/Application Support/Wizard/dev-shell present, the guest opens a root shell on
        // vsock 9200, bridged to 127.0.0.1:48000 (used by mac/qa-guest.sh for `wam doctor` and friends).
        if WizardShared.devShell || WizardShared.guestUpdatePayload != nil { boot.commandLine += " wizard.dev=1" }

        let c = VZVirtualMachineConfiguration()
        c.bootLoader = boot
        // WizardOS 0.2 runs Docker, Runtipi and the default apps: by default (Shared Mac) give it min(4, max(2, cores/2))
        // vCPUs and the manifest's memory (6 GiB) on Macs with 16 GB or more, 4 GiB otherwise. Pages the guest never
        // touches cost the Mac nothing. With switch VMResources on, the owner's Settings › Wizard choice
        // (vm-resources.json: Shared Mac, Dedicated Mac or Custom) is used instead, read again at every start, so a
        // change lands with the next restart (try-wizard#434). A size Virtualization would refuse boots Shared Mac.
        let hardware = Self.vmHardware(manifest)
        let sizing = WizardVMResources.resolve(switchOn: WizardShared.vmResourcesOn,
                                               choice: WizardVMResources.parse(try? Data(contentsOf: WizardShared.vmResourcesFile)),
                                               hardware)
        if let why = sizing.refused { log("vm resources: saved size refused (\(why)); starting with Shared Mac") }
        vmSizing = sizing
        c.cpuCount = sizing.size.cpus
        c.memorySize = sizing.size.memory

        // .cached, not .automatic: with .automatic, Apple's virtio block device corrupts Linux ext4 guests (checksum
        // errors, read-only remount), most often under host memory pressure. UTM (#5919), Lima (#2026) and Lume (#1099)
        // made the same change.
        let disk = try VZDiskImageStorageDeviceAttachment(url: dir.appendingPathComponent("disk.img"), readOnly: false,
                                                          cachingMode: .cached, synchronizationMode: .full)
        c.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: disk)]

        let net = VZVirtioNetworkDeviceConfiguration()
        net.attachment = VZNATNetworkDeviceAttachment()
        net.macAddress = stableMAC()
        c.networkDevices = [net]

        c.socketDevices = [VZVirtioSocketDeviceConfiguration()]
        c.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        c.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]

        // The Wizard's files folder (~/Wizard by default) is the guest's Runtipi media root (virtio-fs tag wizard-files).
        // Only activeSharedFolder is created or mounted: an old build's automatic ~/Documents/Wizard MVP share is
        // skipped without touching the disk, so startup never asks for Documents access (try-wizard#109).
        if let folder = WizardShared.activeSharedFolder {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let fs = VZVirtioFileSystemDeviceConfiguration(tag: WizardShared.filesShareTag)
            fs.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: folder, readOnly: false))
            c.directorySharingDevices = [fs]
            log("sharing \(folder.path) as \(WizardShared.filesShareTag)")
        } else if WizardShared.legacyAutoShareIgnored {
            log("saved files folder is an older build's automatic Documents default; not connected, the guest uses its own disk")
        }
        if let payload = WizardShared.guestUpdatePayload {
            let share = VZVirtioFileSystemDeviceConfiguration(tag: "wizard-update")
            share.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: payload, readOnly: true))
            c.directorySharingDevices.append(share)
        }

        let consoleURL = WizardShared.logsDir.appendingPathComponent("console.log")
        // A failed truncation must not admit a prompt from a previous boot.
        try Data().write(to: consoleURL)
        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        if WizardShared.coldBootstrapToken != nil {
            coldSerial = try ColdBootstrapSerial(console: consoleURL, now: ProcessInfo.processInfo.systemUptime)
        }
        serial.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: coldSerial?.input.fileHandleForReading,
                                                             fileHandleForWriting: try FileHandle(forWritingTo: consoleURL))
        c.serialPorts = [serial]
        try c.validate()
        return c
    }

    /// This Mac and what Virtualization.framework accepts on it (try-wizard#434). Also written to host-status.json
    /// `vmLimits`, so the window's Settings › Wizard shows the framework's real range.
    static func vmHardware(_ manifest: [String: Any]) -> WizardVMResources.Hardware {
        WizardVMResources.Hardware(cores: ProcessInfo.processInfo.processorCount,
                                   physical: ProcessInfo.processInfo.physicalMemory,
                                   manifestMiB: manifest["memoryMiB"] as? Int,
                                   minCPUs: VZVirtualMachineConfiguration.minimumAllowedCPUCount,
                                   maxCPUs: VZVirtualMachineConfiguration.maximumAllowedCPUCount,
                                   minMemory: VZVirtualMachineConfiguration.minimumAllowedMemorySize,
                                   maxMemory: VZVirtualMachineConfiguration.maximumAllowedMemorySize)
    }
    /// What the last start used (host-status.json `vm`, switch VMResources only).
    private var vmSizing: (size: WizardVMResources.Size, preset: WizardVMResources.Preset, refused: String?)?

    private func stableMAC() -> VZMACAddress {
        let url = WizardShared.osDir.appendingPathComponent("mac-address")
        if let s = try? String(contentsOf: url, encoding: .utf8), let m = VZMACAddress(string: s.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return m
        }
        let m = VZMACAddress.randomLocallyAdministered()
        try? m.string.write(to: url, atomically: true, encoding: .utf8)
        return m
    }

    private func writeStatus() {
        var s: [String: Any] = ["state": state.rawValue, "pid": getpid(), "updatedAt": Date().timeIntervalSince1970, "hostProtocol": WizardRelease.peer, "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "", "dataHome": WizardShared.supportDir.path]
        if let b = bootStartedAt { s["bootStartedAt"] = b.timeIntervalSince1970 }
        if let r = readyAt { s["readyAt"] = r.timeIntervalSince1970 }
        if let secs = bootSeconds { s["bootSeconds"] = secs }
        if let e = lastError { s["error"] = e }
        if let l = loopback { s["loopback"] = l }
        if WizardShared.vmResourcesOn {
            let hw = Self.vmHardware([:])
            s["vmLimits"] = ["minCPUs": hw.minCPUs, "maxCPUs": hw.maxCPUs,
                             "minMemoryMiB": hw.minMemory >> 20, "maxMemoryMiB": hw.maxMemory >> 20]
            if let v = vmSizing {
                var vm: [String: Any] = ["cpus": v.size.cpus, "memoryMiB": v.size.memoryMiB, "preset": v.preset.rawValue]
                if let why = v.refused { vm["refused"] = why }
                s["vm"] = vm
            }
        }
        if let d = try? JSONSerialization.data(withJSONObject: s, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: WizardShared.statusFile, options: .atomic)
        }
    }
}

// MARK: - Menu bar

final class HostDelegate: NSObject, NSApplicationDelegate {
    let vm = VMController()
    var bridges: [LoopbackBridge] = []
    var item: NSStatusItem!
    let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    var quitting = false
    var preparingUpdate = false
    var guestPatchBusy = false
    var resetting = false
    private let diskOwnership = WizardDiskOwnership()
    lazy var osUpdates = OSUpdates(vm: vm)
    private lazy var encryption = EncryptionReport(vm: vm)
    /// Any update on this Mac: a Wizard.app update, a guest patch or a WizardOS update (OSUpdates).
    var anyUpdateBusy: Bool { preparingUpdate || guestPatchBusy || osUpdates.busy }

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        try? FileManager.default.createDirectory(at: WizardShared.logsDir, withIntermediateDirectories: true)
        let mine = ProcessInfo.processInfo.processIdentifier
        if NSRunningApplication.runningApplications(withBundleIdentifier: WizardShared.hostBundleID)
            .contains(where: { $0.processIdentifier != mine }) {
            log("another Wizard Host is running; exiting"); exit(0)
        }
        do { try diskOwnership.acquire() }
        catch { log(error.localizedDescription); exit(1) }
        if WizardShared.legacyBootstrapNeeded && WizardShared.coldBootstrapToken == nil {
            log("Legacy disk requires explicit cold upgrade in Wizard.app"); exit(1)
        }
        log("Wizard Host launched (pid \(mine))")
        if CommandLine.arguments.contains("--always-on") { stopCleanlyOnSIGTERM() }

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = WizardBrand.menuBarImage()
        let menu = NSMenu()
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Open Wizard", action: #selector(openWizard), keyEquivalent: "o").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Restart \(WizardOSName.text)", action: #selector(restartOS), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Stop \(WizardOSName.text)", action: #selector(stopOS), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Start \(WizardOSName.text)", action: #selector(startOS), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Update \(WizardOSName.text) Now…", action: #selector(updateOSNow), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Show Logs", action: #selector(showLogs), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Wizard (stops \(WizardOSName.text))", action: #selector(quitAll), keyEquivalent: "q").target = self
        // try-wizard#249: last, below Quit, no shortcut. On for everyone (the ResetAction switch is gone).
        _ = WizardReset.addMenuItem(to: menu, target: self, action: #selector(resetWizardOS))
        item.menu = menu

        // One Wizard icon: Wizard.app owns it while it runs; this one only shows when the app isn't running.
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if app?.bundleIdentifier == WizardShared.appBundleID { self?.syncIconVisibility() }
            }
        }
        syncIconVisibility()

        vm.onChange = { [weak self] in self?.encryption.stateChanged(); self?.refresh() }
        osUpdates.otherWork = { [weak self] in self.map { $0.preparingUpdate || $0.guestPatchBusy || $0.quitting } ?? true }
        osUpdates.onChange = { [weak self] in self?.refresh() }
        bridges = [LoopbackBridge(hostPort: WizardShared.uxPort, guestPort: WizardShared.guestUXPort, vm: vm),
                   LoopbackBridge(hostPort: WizardShared.setupPort, guestPort: WizardShared.guestSetupPort, vm: vm)]
        if WizardShared.devShell {
            bridges.append(LoopbackBridge(hostPort: WizardShared.devShellPort, guestPort: WizardShared.guestDevShellPort, vm: vm))
        }
        claimLoopback()
        bridges.dropFirst(2).forEach { $0.start() }
        vm.startBlocker = { [weak self] in self?.claimLoopback() }

        DistributedNotificationCenter.default().addObserver(self, selector: #selector(command(_:)),
            name: Notification.Name("org.humanitylabs.wizard.mvp.host.command"), object: nil, suspensionBehavior: .deliverImmediately)
        refresh()
        osUpdates.prepareBoot()   // an update cut short while putting the disk copy back finishes that first
        vm.start()
        osUpdates.start()
        encryption.start()
        // A successful stop keeps the durable guest gate closed until the next local boot.
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, self.vm.state == .running, self.loopbackHeld, !self.preparingUpdate, !self.guestPatchBusy,
                  WizardShared.guestUpdatePayload == nil,
                  let token = WizardUpdate.json(WizardUpdate.maintenanceJournal)["token"] as? String else { return }
            WizardUpdate.releaseMaintenance(token)
        }
    }

    /// try-wizard#453 (Run 24/7): started by launchd's agent, which stops jobs with SIGTERM (at logout, when the Mac
    /// shuts down, when Run 24/7 is turned off). Quit the AppKit way instead, so WizardOS powers off cleanly first;
    /// the agent's ExitTimeOut (120 s) is longer than that 90 s stop. A Host the app launched keeps today's behaviour.
    private var sigterm: DispatchSourceSignal?
    private func stopCleanlyOnSIGTERM() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            log("launchd asked Wizard Host to stop (SIGTERM): stopping \(WizardOSName.text) cleanly first")
            self?.quitAll()
        }
        source.resume()
        sigterm = source
        log("Run 24/7: started by launchd; restarted by it if this Host crashes")
    }

    /// This Host holds the Mac's Wizard and setup ports, so what answers on them is its own WizardOS.
    var loopbackHeld: Bool { bridges.prefix(2).allSatisfy(\.isBound) }

    /// Bind the Wizard and setup ports (again: another macOS user's Wizard may have quit since). nil = held; else the
    /// owner's words for why not, and host-status.json says `loopback: taken` so no probe trusts those ports
    /// (try-wizard#234). Loopback ports are shared by every user on a Mac.
    @discardableResult
    func claimLoopback() -> String? {
        let needed = Array(bridges.prefix(2))
        for bridge in needed where !bridge.isBound { bridge.start() }
        if let missing = needed.first(where: { !$0.isBound }) {
            vm.loopback = WizardLoopback.taken
            log("Wizard port \(missing.hostPort) is held by another program (another macOS user's Wizard?): not starting \(WizardOSName.text)")
            return WizardLoopback.failure(port: missing.hostPort, errno: missing.lastErrno)
        }
        vm.loopback = WizardLoopback.bound
        return nil
    }

    @objc func command(_ n: Notification) {
        if n.object as? String == "prepare-update" { prepareUpdate(); return }
        if n.object as? String == "apply-guest-update" { applyGuestUpdate(); return }
        if n.object as? String == "reset" { resetForApp(); return }
        if resetting { return }
        if n.object as? String == "os-update-now" { if !anyUpdateBusy { osUpdates.updateNowFromMenu() }; return }
        if anyUpdateBusy { return }
        switch n.object as? String {
        case "start": vm.start()
        case "stop": vm.stop()
        case "restart": vm.restart()
        case "quit": quitAll()
        default: break
        }
    }

    private func applyGuestUpdate() {
        guard !guestPatchBusy, !preparingUpdate, !osUpdates.busy, WizardShared.guestUpdatePayload != nil else { return }
        let request = WizardUpdate.json(WizardUpdate.dir.appendingPathComponent("guest-command.json"))
        let enclosingApp = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path
        guard let nonce = request["nonce"] as? String, UUID(uuidString: nonce) != nil,
              let pid = request["pid"] as? Int32, kill(pid, 0) == 0,
              request["appPath"] as? String == enclosingApp, request["peer"] as? Int == WizardRelease.peer,
              let expires = request["expires"] as? Double, expires > Date().timeIntervalSince1970 else { return }
        let response = WizardUpdate.dir.appendingPathComponent("guest-response.json")
        if WizardUpdate.json(response)["nonce"] as? String == nonce { return }
        // The lease would go to whatever answers on the Wizard port: never another macOS user's guest (try-wizard#234).
        guard loopbackHeld else { try? WizardUpdate.write(["nonce": nonce, "state": "failed", "error": WizardLoopback.takenText], response); return }
        guestPatchBusy = true
        let apply: (String?) -> Void = { reason in
            if let reason { self.guestPatchBusy = false; try? WizardUpdate.write(["nonce": nonce, "state": "failed", "error": reason], response); return }
            self.vm.runGuestPatch { receipt in
                // Keep admission closed until the maintenance guest is stopped and
                // the normal boot (or restored rollback disk) explicitly releases.
                self.guestPatchBusy = false
                if let receipt { try? WizardUpdate.write(["nonce": nonce, "state": "applied", "receipt": receipt], response) }
                else { try? WizardUpdate.write(["nonce": nonce, "state": "failed", "error": "Guest migration failed; private updater.log retained"], response) }
            }
        }
        if WizardShared.coldBootstrapToken != nil { apply(nil) }
        else {
            // A guest that has only just booted can't show its runtimes to the lease yet (try-wizard#191), and its Hermes
            // engine's own start looks like a terminal session or, until the engine answers, a working agent
            // (try-wizard#219): ask again for a bounded while instead of rolling the update back on that first
            // refusal. Real refusals stay final.
            WizardLeaseRetry.acquire(
                lease: { answer in WizardUpdate.maintenance(nonce, onMissing: { [weak self] in self?.admitStandardGuest(answer) }, answer) },
                release: { next in WizardUpdate.maintenance(nonce, release: true) { _ in next() } },
                after: { delay, next in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: next) },
                engineStarting: { WizardLeaseRetry.engineStarting(WizardShared.localUXHealthURL, $0) },
                log: { log($0) },
                done: apply)
        }
    }

    /// A standard-install guest has no maintenance lease route (try-wizard#154): ask it what is running, the way a
    /// Host-run WizardOS update does (OSUpdates), and stop only when nothing is. WizardStandardAdmission decides.
    private func admitStandardGuest(_ done: @escaping (String?) -> Void) {
        vm.control("work", timeout: 20) { [weak self] work in
            guard let self else { done(WizardStandardAdmission.unknownText); return }
            self.vm.control("update-status", timeout: 40) { status in
                var req = URLRequest(url: WizardShared.localUXHealthURL); req.timeoutInterval = 5
                req.cachePolicy = .reloadIgnoringLocalCacheData
                URLSession.shared.dataTask(with: req) { data, response, _ in
                    let health = (response as? HTTPURLResponse)?.statusCode == 200 ? data : nil
                    DispatchQueue.main.async {
                        let reason = WizardStandardAdmission.reason(work: work, status: status, health: health)
                        log(reason.map { "update admission (standard guest): \($0)" } ?? "update admission (standard guest): quiet")
                        done(reason)
                    }
                }.resume()
            }
        }
    }

    private func prepareUpdate() {
        guard !preparingUpdate else { return }
        let request = WizardUpdate.json(WizardUpdate.request)
        if osUpdates.busy {
            // WizardOS is updating (the VM may be stopped for its disk copy): the app update waits.
            if let nonce = request["nonce"] as? String {
                try? WizardUpdate.write(["nonce": nonce, "state": "busy", "error": "\(WizardOSName.text) is updating; try again when it finishes"], WizardUpdate.response)
            }
            return
        }
        let enclosingApp = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path
        guard let nonce = request["nonce"] as? String, UUID(uuidString: nonce) != nil,
              let pid = request["pid"] as? Int32, kill(pid, 0) == 0,
              request["appPath"] as? String == enclosingApp,
              request["peer"] as? Int == WizardRelease.peer,
              let expires = request["expires"] as? Double, expires > Date().timeIntervalSince1970 else { return }
        preparingUpdate = true
        let stopWhenIdle: (String?) -> Void = { [weak self] reason in
            guard let self else { return }
            if let reason { self.preparingUpdate = false; try? WizardUpdate.write(["nonce": nonce, "state": "busy", "error": reason], WizardUpdate.response); return }
            let budget = request["maintenance"] as? Bool == true ? VMController.maintenanceStopBudget : 90
            log("update stop: asking WizardOS to power off cleanly (budget \(Int(budget)) s)")
            self.vm.stop(forceOnTimeout: false, budget: budget, onTimeout: {
                try? WizardUpdate.write(["nonce": nonce, "state": "failed", "error": "Clean shutdown not confirmed; rollback disk retained"], WizardUpdate.response)
                if WizardShared.coldBootstrapToken == nil { WizardUpdate.releaseMaintenance(nonce) }
                self.preparingUpdate = false
            }) {
                try? WizardUpdate.write(["nonce": nonce, "state": "stopped", "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "", "dataHome": WizardShared.supportDir.path], WizardUpdate.response)
                self.quitting = true
                NSApp.terminate(nil)
            }
        }
        // A failed WizardOS has no agent work to protect: stop what is left (if anything) and update.
        // Not holding the Wizard port = this WizardOS never booted, and the lease would reach another macOS user's
        // guest (try-wizard#234): nothing of ours runs, so update without asking.
        if self.vm.state == .stopped || self.vm.state == .notInstalled || self.vm.state == .error || WizardShared.coldBootstrapToken != nil || !loopbackHeld { stopWhenIdle(nil) }
        else { WizardUpdate.maintenance(nonce, onMissing: { [weak self] in self?.admitStandardGuest(stopWhenIdle) }, stopWhenIdle) }
    }

    func refresh() {
        let text: String
        switch vm.state {
        case .notInstalled: text = "\(WizardOSName.text) is not installed"
        case .stopped: text = "\(WizardOSName.text) is stopped"
        case .starting: text = "\(WizardOSName.text) is starting…"
        case .running: text = vm.bootSeconds.map { String(format: "Wizard is running (woke in %.1fs)", $0) } ?? "Wizard is running"
        case .stopping: text = "\(WizardOSName.text) is shutting down…"
        case .error: text = vm.loopback == WizardLoopback.taken
            ? "\(WizardOSName.text) is running for another user on this Mac"
            : "\(WizardOSName.text) hit a problem — see logs"
        }
        let line = osUpdates.statusText ?? text
        statusLine.title = line
        item?.button?.toolTip = line
        item?.button?.appearsDisabled = vm.state != .running
    }

    func syncIconVisibility() {
        let appRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: WizardShared.appBundleID).isEmpty
        item?.isVisible = !appRunning
        iconVisible = !appRunning
        writeIconState()
    }
    var iconVisible = true
    private func writeIconState() {
        let f = WizardShared.supportDir.appendingPathComponent("host-icon.json")
        let s: [String: Any] = ["iconVisible": iconVisible, "updatedAt": Date().timeIntervalSince1970,
            "brandAsset": "wizard-mark-white.png", "menuTemplate": item?.button?.image?.isTemplate ?? false,
            "menuSize": NSStringFromSize(item?.button?.image?.size ?? .zero)]
        if let d = try? JSONSerialization.data(withJSONObject: s) { try? d.write(to: f, options: .atomic) }
    }

    /// Opens the WizardOS this Host lives in (`<app>.app/Contents/Library/LoginItems/Wizard Host.app`), never whichever
    /// copy Launch Services picks for the bundle id: on a Mac with an old Wizard MVP.app left over (same bundle id),
    /// that lookup opened the October MVP (Jan, 21 Dec 2026). Launch Services only when this Host sits in no app.
    @objc func openWizard() {
        if let url = Self.containingApp(Bundle.main.bundleURL) ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: WizardShared.appBundleID) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }
    /// The app bundle 4 levels up from the Host (Contents/Library/LoginItems/Wizard Host.app); nil otherwise.
    /// Same rule as WizardInstallLocation.containingApp(ofHost:) (the Host doesn't build InstallLocation.swift).
    static func containingApp(_ host: URL) -> URL? {
        let parts = host.standardizedFileURL.pathComponents
        guard parts.count >= 5, parts[parts.count - 2] == "LoginItems", parts[parts.count - 3] == "Library",
              parts[parts.count - 4] == "Contents" else { return nil }
        let app = host.standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        guard app.pathExtension == "app", FileManager.default.fileExists(atPath: app.path) else { return nil }
        return app
    }
    @objc func startOS() { if !anyUpdateBusy { vm.start() } }
    @objc func stopOS() { if !anyUpdateBusy { vm.stop() } }
    @objc func restartOS() { if !anyUpdateBusy { vm.restart() } }
    @objc func updateOSNow() { osUpdates.updateNowFromMenu() }
    @objc func showLogs() { NSWorkspace.shared.open(WizardShared.logsDir) }
    @objc func quitAll() { NSApp.terminate(nil) }

    // MARK: Reset WizardOS… (try-wizard#249)

    private func answerReset(_ state: String, _ error: String? = nil) {
        var o: [String: Any] = ["state": state, "pid": getpid(), "at": Date().timeIntervalSince1970]
        if let error { o["error"] = error }
        try? WizardUpdate.write(o, WizardReset.responseFile)
    }

    /// The app's Reset WizardOS…: stop WizardOS cleanly and quit, unless a WizardOS update is running.
    private func resetForApp() {
        guard !resetting else { return }
        if let why = WizardResetPlan.refusal(.init(hostUpdate: anyUpdateBusy), name: WizardOSName.text) { answerReset("refused", why); return }
        answerReset("stopping")
        stopForReset { [weak self] trouble in
            if let trouble { self?.answerReset("refused", trouble); return }
            log("reset: WizardOS stopped; Wizard Host quits")
            NSApp.terminate(nil)
        }
    }

    /// Same clean stop as Quit (forced only after the 90 s budget), then marks the Host as quitting.
    private func stopForReset(_ done: @escaping (String?) -> Void) {
        resetting = true
        log("reset: stopping WizardOS")
        if vm.canTerminateWithoutStopping { quitting = true; done(nil); return }
        vm.stop(forceOnTimeout: true, budget: 90, onTimeout: { [weak self] in
            self?.resetting = false
            done("\(WizardOSName.text) is already shutting down. Try again in a minute.")
        }) { [weak self] in
            self?.quitting = true
            done(nil)
        }
    }

    /// The Host's own Reset WizardOS… (its menu shows only while the WizardOS app isn't open, e.g. after the app was
    /// deleted): the same two steps, then this Host erases and quits.
    @MainActor @objc func resetWizardOS() {
        guard !resetting, WizardReset.current == nil else { return }
        let appRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: WizardShared.appBundleID).isEmpty
        let refusal = { WizardResetPlan.refusal(.init(hostUpdate: self.anyUpdateBusy, appRunning: appRunning), name: WizardOSName.text) }
        if let why = refusal() { WizardReset.tell("\(WizardOSName.text) can't be reset right now", why, window: nil); return }
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let appThere = app.pathExtension == "app" && !app.path.contains("/.Trash/") && FileManager.default.fileExists(atPath: app.path)
        let local = WizardShared.osInstalled
        WizardReset.confirm(window: nil, localWizard: local, offerBackUp: local && appThere,
                            backUpNote: "Back Up First opens \(WizardOSName.text): choose Back Up This Wizard… in its \(WizardOSName.text) menu.") { [weak self] choice in
            guard let self else { return }
            switch choice {
            case .cancel: return
            case .backUp: NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
            case .erase(let trash):
                if let why = refusal() { WizardReset.tell("\(WizardOSName.text) can't be reset right now", why, window: nil); return }
                self.stopForReset { trouble in
                    if let trouble { WizardReset.tell("\(WizardOSName.text) wasn't reset", trouble + "\n\nNothing was erased.", window: nil); return }
                    let plan = WizardReset.currentPlan()
                    guard WizardReset.launchEraser(plan, waitFor: [getpid()]) else {
                        self.resetting = false; self.quitting = false
                        WizardReset.tell("\(WizardOSName.text) wasn't reset", "The eraser couldn't start. Nothing was erased.", window: nil)
                        return
                    }
                    if trash { WizardReset.trashApp(app) }
                    log("reset: erasing; Wizard Host quits")
                    NSApp.terminate(nil)
                }
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch WizardHostTermination.decide(quitting: quitting,
                    canTerminateWithoutStopping: vm.canTerminateWithoutStopping,
                    // A WizardOS update doesn't hold the Mac's quit: its journal resumes it, or puts the
                    // disk copy back, on the next launch (OSUpdates.resume / prepareBoot).
                    updateBusy: preparingUpdate || guestPatchBusy) {
        case .terminate: return .terminateNow
        case .cancel: return .terminateCancel
        case .stopThenRetry:
            quitting = true
            vm.stop { NSApp.terminate(nil) }
            // Return to the main queue before waiting for VZ callbacks. Do not
            // nest AppKit's terminateLater loop inside a notification callback.
            return .terminateCancel
        }
    }
}

let app = NSApplication.shared
let hostDelegate = HostDelegate()
app.delegate = hostDelegate
app.setActivationPolicy(.accessory)
app.run()
