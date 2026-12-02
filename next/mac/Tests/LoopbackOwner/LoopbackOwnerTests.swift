import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import WizardLoopbackOwner

/// try-wizard#234: with two macOS users logged in, the second user's Host couldn't bind 127.0.0.1:48023/48030
/// (loopback ports are shared by every user on a Mac), only logged it, and that user's window, health checks and
/// update lease reached the first user's WizardOS.
final class LoopbackOwnerTests: XCTestCase {
    let me = Int32(4242)
    func alive(_ pid: Int32) -> Bool { pid == 4242 }

    func testOwnHostHoldingThePortsIsOurs() {
        XCTAssertEqual(WizardLoopback.access(status: ["pid": me, "state": "running", "loopback": "bound"], alive: alive), .ours)
    }

    func testHostFromBeforeTheFixStillWorks() {
        // A Host that never writes `loopback` (an older build during an update handover) is trusted as before.
        XCTAssertEqual(WizardLoopback.access(status: ["pid": me, "state": "running"], alive: alive), .ours)
    }

    func testPortsHeldByAnotherUserAreNeverOurs() {
        let status: [String: Any] = ["pid": me, "state": "error", "loopback": "taken", "error": WizardLoopback.takenText]
        XCTAssertEqual(WizardLoopback.access(status: status, alive: alive), .taken(WizardLoopback.takenText))
        XCTAssertTrue(WizardLoopback.isTaken(WizardLoopback.takenText))
        XCTAssertTrue(WizardLoopback.takenText.contains("another user on this Mac"))
    }

    func testNoLiveHostMeansNotYet() {
        // Stale status from a Host that quit (or another user's pid, which kill(pid, 0) can't signal): don't trust the ports.
        XCTAssertEqual(WizardLoopback.access(status: ["pid": Int32(99), "state": "running", "loopback": "bound"], alive: alive), .notYet)
        XCTAssertEqual(WizardLoopback.access(status: [:], alive: alive), .notYet)
    }

    func testPidReadBackFromJSON() throws {
        let data = try JSONSerialization.data(withJSONObject: ["pid": me, "loopback": "taken", "state": "error"])
        let status = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(WizardLoopback.access(status: status, alive: alive), .taken(WizardLoopback.takenText))
    }

    func testFailureWords() {
        XCTAssertEqual(WizardLoopback.failure(port: 48023, errno: EADDRINUSE), WizardLoopback.takenText)
        XCTAssertFalse(WizardLoopback.isTaken(WizardLoopback.failure(port: 48023, errno: EACCES)))
    }

    /// The real sockets: a port someone else listens on can't be bound again, and binds once it is free.
    func testSecondListenerIsRefusedThenGetsThePortOnceFree() throws {
        var first: (fd: Int32, errno: Int32) = (-1, 0)
        var port: UInt16 = 0
        for _ in 0..<50 {
            port = UInt16.random(in: 41000...48999)
            first = WizardLoopback.listen(port: port)
            if first.fd >= 0 { break }
        }
        XCTAssertGreaterThanOrEqual(first.fd, 0, "no free test port")
        let second = WizardLoopback.listen(port: port)
        XCTAssertEqual(second.fd, -1)
        XCTAssertEqual(second.errno, EADDRINUSE)
        XCTAssertEqual(WizardLoopback.failure(port: port, errno: second.errno), WizardLoopback.takenText)
        close(first.fd)
        let again = WizardLoopback.listen(port: port)
        XCTAssertGreaterThanOrEqual(again.fd, 0, "Try Again binds once the other Wizard has quit")
        close(again.fd)
    }
}
