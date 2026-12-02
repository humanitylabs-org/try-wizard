import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Whose Wizard answers on this Mac's Wizard ports (try-wizard#234).
///
/// The Host bridges the fixed loopback ports 127.0.0.1:48023 (Wizard) and 127.0.0.1:48030 (setup) into its own
/// WizardOS. Loopback ports are shared by every user on a Mac: with two macOS users logged in (fast user switching)
/// and WizardOS running for user A, user B's Host could not bind them, only logged `bind/listen failed errno=48`, and
/// booted its VM anyway. Everything that asks "is my Wizard up?" just asked those ports, so B's window showed A's
/// Wizard, and B's update asked A's guest for its maintenance lease.
///
/// So a Host serves only while it holds both ports. A Host that can't bind them doesn't boot, and writes
/// `"loopback": "taken"` with `takenText` into its host-status.json; the window and every readiness probe ask
/// `access(status:alive:)` before they believe an answer on those ports.
enum WizardLoopback {
    /// What the second user sees (window, Host menu, host-status.json `error`).
    static let takenText = "WizardOS is already running for another user on this Mac. Quit Wizard in that user's "
        + "account (or log that user out), then click Try Again. Only one person's Wizard can run on a Mac at a time."
    /// host-status.json `loopback` values.
    static let bound = "bound"
    static let taken = "taken"

    enum Access: Equatable {
        /// This user's own Host holds the ports (or an older Host that doesn't say, as before): an answer is ours.
        case ours
        /// This user's own Host could not get the ports: whatever answers there is someone else's Wizard.
        case taken(String)
        /// No live Host of this user yet (just launched, or quit): don't believe the ports yet.
        case notYet
    }

    /// Decide from this user's host-status.json. `alive` says whether a pid is a live process this user may signal
    /// (`kill(pid, 0) == 0`; another user's process answers EPERM, so it never counts).
    static func access(status: [String: Any], alive: (Int32) -> Bool) -> Access {
        let pid = (status["pid"] as? Int32) ?? (status["pid"] as? Int).map(Int32.init) ?? (status["pid"] as? NSNumber)?.int32Value
        guard let pid, pid > 0, alive(pid) else { return .notYet }
        switch status["loopback"] as? String {
        case taken?: return .taken((status["error"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? takenText)
        default: return .ours   // "bound", or a Host from before try-wizard#234 that doesn't say
        }
    }

    static func isTaken(_ error: String) -> Bool { error == takenText }

    /// What the Host says when it can't listen on `port`: another user's Wizard for EADDRINUSE, else the error.
    static func failure(port: UInt16, errno code: Int32) -> String {
        code == EADDRINUSE ? takenText : "Wizard couldn't open its local port \(port) (error \(code))."
    }

    /// Listen on 127.0.0.1:`port` the way the Host's bridge always has (SO_REUSEADDR, backlog 64).
    /// Returns the listening socket, or the errno of the failed bind/listen (the socket is closed then).
    static func listen(port: UInt16) -> (fd: Int32, errno: Int32) {
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { return (-1, errno) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        #if canImport(Darwin)
        let listening = ok == 0 && Darwin.listen(fd, 64) == 0
        #else
        let listening = ok == 0 && Glibc.listen(fd, 64) == 0
        #endif
        guard listening else {
            let code = errno
            close(fd)
            return (-1, code)
        }
        return (fd, 0)
    }
}
