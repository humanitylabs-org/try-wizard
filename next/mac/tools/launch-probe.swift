// launch-probe: what the launch smoke test (launch-smoke.sh) asks macOS about a running app, as one JSON line.
// Compiled by launch-smoke.sh (xcrun swiftc) so each probe is quick. No permissions needed: process list, window list
// (owner, layer, bounds, on-screen; never titles or pixels) and the window server's own "not responding" flag.
//
//   launch-probe status <bundle-id>     {"apps":[{pid,path,finished,active}], "windows":[...], "unresponsive":{pid: bool}}
//   launch-probe activate <bundle-id>   bring the app forward (gives the window server events the app must answer)
//   launch-probe onscreen               every on-screen window's owner (e.g. a Gatekeeper dialog from CoreServicesUIAgent)
//   launch-probe ping <pid> [timeout]   an Apple event the app must answer on its main thread (needs Automation consent)
//   launch-probe ax <pid> [timeout]     an Accessibility request the app must answer on its main thread (needs AX trust)
//
// "Not responding" is CGSEventIsAppUnresponsive, the flag behind the Dock's and Force Quit's "(Not Responding)": the
// app's main thread has left window-server events unanswered for several seconds. It is private API, looked up at run
// time; when the symbol is missing the field is null and the script falls back to its Apple-event probe.
import AppKit
import CoreGraphics
import Foundation

// A ProcessSerialNumber is two UInt32s (high, low); passed as a pointer to the first, which C accepts.
typealias PSNForPID = @convention(c) (Int32, UnsafeMutablePointer<UInt32>) -> Int32
typealias MainConnection = @convention(c) () -> Int32
typealias IsUnresponsive = @convention(c) (Int32, UnsafeMutablePointer<UInt32>) -> Bool

let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
_ = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)

func symbol<T>(_ names: [String], _ type: T.Type) -> T? {
    for name in names { if let p = dlsym(defaultHandle, name) { return unsafeBitCast(p, to: type) } }
    return nil
}

func unresponsive(_ pid: pid_t) -> Bool? {
    guard let psnFor = symbol(["GetProcessForPID"], PSNForPID.self),
          let conn = symbol(["CGSMainConnectionID", "SLSMainConnectionID", "_CGSDefaultConnection"], MainConnection.self),
          let check = symbol(["CGSEventIsAppUnresponsive", "SLSEventIsAppUnresponsive"], IsUnresponsive.self)
    else { return nil }
    let psn = UnsafeMutablePointer<UInt32>.allocate(capacity: 2)
    defer { psn.deallocate() }
    psn.initialize(repeating: 0, count: 2)
    guard psnFor(pid, psn) == 0 else { return nil }
    return check(conn(), psn)
}

func windows(_ pids: Set<pid_t>?) -> [[String: Any]] {
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
    return info.compactMap { w in
        let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? -1
        if let pids, !pids.contains(pid) { return nil }
        let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
        return ["pid": pid, "owner": w[kCGWindowOwnerName as String] as? String ?? "",
                "layer": (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1,
                "alpha": (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0,
                "width": (b["Width"] as? NSNumber)?.intValue ?? 0, "height": (b["Height"] as? NSNumber)?.intValue ?? 0]
    }
}

func emit(_ object: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    print(String(data: data, encoding: .utf8)!)
}

let args = CommandLine.arguments
switch (args.count > 1 ? args[1] : "", args.count > 2 ? args[2] : "") {
case ("status", let id) where !id.isEmpty:
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { !$0.isTerminated }
    let pids = Set(apps.map(\.processIdentifier))
    var flags: [String: Any] = [:]
    for pid in pids { flags[String(pid)] = unresponsive(pid).map { $0 as Any } ?? NSNull() }
    let list: [[String: Any]] = apps.map { ["pid": $0.processIdentifier, "path": $0.bundleURL?.path ?? "",
                                            "finished": $0.isFinishedLaunching, "active": $0.isActive] }
    emit(["apps": list,
          "windows": windows(pids), "unresponsive": flags])
case ("activate", let id) where !id.isEmpty:
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: id)
    emit(["activated": apps.map { $0.activate(options: [.activateAllWindows]) }])
case ("onscreen", _):
    emit(["windows": windows(nil)])
case ("ping", let pidText) where Int32(pidText) != nil:
    // An Apple event the app does not handle, addressed by pid (so a quit app is never relaunched). A live main thread
    // answers at once with errAEEventNotHandled (-1708); a hung one lets it time out (-1712). Never prompts for consent
    // (-1744 then), so a missing Automation grant can't stall the test.
    let pid = Int32(pidText)!
    let timeout = args.count > 3 ? (Double(args[3]) ?? 5) : 5
    let event = NSAppleEventDescriptor.appleEvent(
        withEventClass: 0x77697A64 /* wizd */, eventID: 0x70696E67 /* ping */,
        targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
        returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    let start = Date()
    var code = 0
    do {
        let reply = try event.sendEvent(options: [.waitForReply, NSAppleEventDescriptor.SendOptions(rawValue: 0x00020000)],
                                        timeout: timeout)
        code = Int(reply.paramDescriptor(forKeyword: 0x6572726E /* errn */)?.int32Value ?? 0)
    } catch let error as NSError {
        code = error.code
    }
    let result: String
    switch code {
    case 0, -1708, -1700, -1701: result = "answered"
    case -1712: result = "timeout"
    case -1743: result = "denied"
    case -1744: result = "consent"
    case -600, -609: result = "gone"
    default: result = "error"
    }
    emit(["result": result, "code": code, "ms": Int(Date().timeIntervalSince(start) * 1000)])
case ("ax", let pidText) where Int32(pidText) != nil:
    // Accessibility asks the app itself (its main thread answers AX requests), so a hung app times out
    // (kAXErrorCannotComplete) while a live one answers at once. Needs the Accessibility grant, which GitHub's macOS
    // runners give the runner's processes; without it the result is "untrusted" and the script relies on the rest.
    let pid = Int32(pidText)!
    let timeout = Float(args.count > 3 ? (Double(args[3]) ?? 5) : 5)
    guard AXIsProcessTrusted() else { emit(["result": "untrusted", "code": -25211, "ms": 0]); break }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, timeout)
    let start = Date()
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
    let ms = Int(Date().timeIntervalSince(start) * 1000)
    let count = (value as? [AnyObject])?.count ?? 0
    let result: String
    switch err {
    case .success, .attributeUnsupported, .noValue: result = "answered"
    case .cannotComplete: result = ms >= Int(timeout * 1000) - 250 ? "timeout" : "error"
    case .apiDisabled, .notImplemented: result = "untrusted"
    default: result = "error"
    }
    emit(["result": result, "code": Int(err.rawValue), "ms": ms, "windows": count])
default:
    FileHandle.standardError.write("usage: launch-probe status|activate <bundle-id> | onscreen | ping|ax <pid> [timeout]\n".data(using: .utf8)!)
    exit(2)
}
