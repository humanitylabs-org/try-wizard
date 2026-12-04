import XCTest
@testable import WizardLaunchSafety

final class LaunchSafetyTests: XCTestCase {
    func testReturnsOutputAndStatus() {
        let r = WizardBoundedProcess.run("/bin/sh", ["-c", "echo hello; exit 3"], timeout: 5)
        XCTAssertEqual(r.output, "hello\n")
        XCTAssertEqual(r.status, 3)
        XCTAssertFalse(r.timedOut)
    }

    func testStopsAToolThatNeverAnswers() {
        let start = Date()
        let r = WizardBoundedProcess.run("/bin/sh", ["-c", "echo partial; exec sleep 60"], timeout: 1)
        let took = Date().timeIntervalSince(start)
        XCTAssertTrue(r.timedOut)
        XCTAssertNil(r.status)
        XCTAssertLessThan(took, 4, "a stuck tool must not hold the caller past its limit")
    }

    func testStopsAToolThatIgnoresTerm() {
        let start = Date()
        let r = WizardBoundedProcess.run("/bin/sh", ["-c", "trap '' TERM; while :; do sleep 1; done"], timeout: 1)
        XCTAssertTrue(r.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testReadsMoreThanAPipeHolds() {
        // 1 MB of output: reading only after exit would deadlock the tool on a full pipe.
        let r = WizardBoundedProcess.run("/bin/sh", ["-c", "head -c 1048576 /dev/zero | tr '\\0' x"], timeout: 10)
        XCTAssertFalse(r.timedOut)
        XCTAssertEqual(r.status, 0)
        XCTAssertEqual(r.output.utf8.count, 1_048_576)
    }

    func testMissingToolFailsQuietly() {
        let r = WizardBoundedProcess.run("/nonexistent/tool", [], timeout: 1)
        XCTAssertEqual(r, WizardBoundedProcess.Result(output: "", status: nil, timedOut: false))
    }

    func testHangWatchNamesTheStepOnce() {
        let queue = DispatchQueue(label: "watched")
        let reports = Reports()
        let watch = WizardHangWatch(threshold: 0.6, interval: 0.1, ping: { queue.async(execute: $0) },
                                    onHang: { seconds, step in reports.add(seconds, step) })
        watch.step("launch: Wizard key")
        watch.start()
        queue.async { Thread.sleep(forTimeInterval: 2) }   // the watched queue stops answering
        Thread.sleep(forTimeInterval: 2.6)
        watch.stop()
        let got = reports.all
        XCTAssertEqual(got.count, 1, "one report per stall: \(got)")
        XCTAssertEqual(got.first?.1, "launch: Wizard key")
        XCTAssertGreaterThanOrEqual(got.first?.0 ?? 0, 0.6)
    }

    func testHangWatchQuietWhileTheQueueAnswers() {
        let queue = DispatchQueue(label: "answering")
        let reports = Reports()
        // 5 x 0.05 s of work answers well inside 1 s; 0.5 s left too little room for a loaded CI runner
        // (main CI failed twice at 0.52 s and 0.57 s with the watch still on "starting").
        let watch = WizardHangWatch(threshold: 1.0, interval: 0.1, ping: { queue.async(execute: $0) },
                                    onHang: { seconds, step in reports.add(seconds, step) })
        watch.start()
        for _ in 0..<5 { queue.async { Thread.sleep(forTimeInterval: 0.05) } }   // busy, but answering within the limit
        Thread.sleep(forTimeInterval: 1.5)
        watch.stop()
        XCTAssertTrue(reports.all.isEmpty, "\(reports.all)")
    }

    func testHangWatchReportsAgainAfterRecovering() {
        let queue = DispatchQueue(label: "twice")
        let reports = Reports()
        let watch = WizardHangWatch(threshold: 0.5, interval: 0.1, ping: { queue.async(execute: $0) },
                                    onHang: { seconds, step in reports.add(seconds, step) })
        watch.start()
        watch.step("first")
        queue.async { Thread.sleep(forTimeInterval: 1.2) }
        Thread.sleep(forTimeInterval: 2.0)
        watch.step("second")
        queue.async { Thread.sleep(forTimeInterval: 1.2) }
        Thread.sleep(forTimeInterval: 2.0)
        watch.stop()
        XCTAssertEqual(reports.all.map { $0.1 }, ["first", "second"])
    }
}

private final class Reports {
    private let lock = NSLock()
    private var items: [(TimeInterval, String)] = []
    func add(_ s: TimeInterval, _ step: String) { lock.lock(); items.append((s, step)); lock.unlock() }
    var all: [(TimeInterval, String)] { lock.lock(); defer { lock.unlock() }; return items }
}
