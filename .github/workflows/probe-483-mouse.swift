import CoreGraphics
import Foundation
let a = CommandLine.arguments, n = a.dropFirst(2).compactMap(Double.init)
func post(_ t: CGEventType, _ p: CGPoint, _ c: Int64 = 1) {
    let e = CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)!
    e.setIntegerValueField(.mouseEventClickState, value: c); e.post(tap: .cghidEventTap); usleep(60_000)
}
let p = CGPoint(x: n[0], y: n[1])
post(.mouseMoved, CGPoint(x: p.x - 2, y: p.y)); post(.mouseMoved, p); usleep(200_000)
switch a[1] {
case "move": break
case "click": post(.leftMouseDown, p); post(.leftMouseUp, p)
case "double": for c in 1...2 { post(.leftMouseDown, p, Int64(c)); post(.leftMouseUp, p, Int64(c)) }
case "drag":
    post(.leftMouseDown, p)
    for i in 1...10 { post(.leftMouseDragged, CGPoint(x: p.x + n[2] * Double(i) / 10, y: p.y + n[3] * Double(i) / 10)) }
    post(.leftMouseUp, CGPoint(x: p.x + n[2], y: p.y + n[3]))
default: exit(2)
}
