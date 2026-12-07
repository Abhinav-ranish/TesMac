import Foundation
import CoreGraphics

/// Turns touch messages from the car into mouse and keyboard events on the virtual display.
final class InputInjector {
    var displayID: CGDirectDisplayID = 0

    private let source = CGEventSource(stateID: .hidSystemState)
    private var leftDown = false
    private var lastDownTime = Date.distantPast
    private var lastDownPoint = CGPoint.zero
    private var clickCount = 1
    private var lastPoint = CGPoint.zero

    static var hasPermission: Bool { CGPreflightPostEventAccess() }
    @discardableResult static func requestPermission() -> Bool { CGRequestPostEventAccess() }

    private func point(_ m: [String: Any]) -> CGPoint? {
        guard displayID != 0,
              let x = (m["x"] as? NSNumber)?.doubleValue,
              let y = (m["y"] as? NSNumber)?.doubleValue,
              x.isFinite, y.isFinite else { return nil }
        let b = CGDisplayBounds(displayID)
        let cx = min(max(x, 0), 0.9999)
        let cy = min(max(y, 0), 0.9999)
        return CGPoint(x: b.minX + cx * b.width, y: b.minY + cy * b.height)
    }

    private func mouse(_ type: CGEventType, _ p: CGPoint, _ button: CGMouseButton, clicks: Int = 1) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button)
        else { return }
        e.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        e.post(tap: .cghidEventTap)
    }

    func handle(_ m: [String: Any]) {
        guard let t = m["t"] as? String else { return }
        switch t {
        case "p": pointer(m)
        case "wheel": wheel(m)
        case "text": text(m["s"] as? String ?? "")
        case "key": key(m["k"] as? String ?? "")
        default: break
        }
    }

    private func pointer(_ m: [String: Any]) {
        let kind = m["k"] as? String ?? ""
        let right = (m["b"] as? NSNumber)?.intValue == 2
        if kind == "cancel" { releaseAll(); return }
        guard let p = point(m) else { return }
        lastPoint = p

        if right {
            if kind == "down" { mouse(.rightMouseDown, p, .right) }
            if kind == "up" { mouse(.rightMouseUp, p, .right) }
            return
        }
        switch kind {
        case "down":
            let now = Date()
            let near = hypot(p.x - lastDownPoint.x, p.y - lastDownPoint.y) < 12
            clickCount = (now.timeIntervalSince(lastDownTime) < 0.45 && near) ? min(clickCount + 1, 3) : 1
            lastDownTime = now
            lastDownPoint = p
            leftDown = true
            mouse(.leftMouseDown, p, .left, clicks: clickCount)
        case "move":
            mouse(leftDown ? .leftMouseDragged : .mouseMoved, p, .left, clicks: clickCount)
        case "up":
            leftDown = false
            mouse(.leftMouseUp, p, .left, clicks: clickCount)
        default:
            break
        }
    }

    private func wheel(_ m: [String: Any]) {
        guard displayID != 0 else { return }
        let x = (m["dx"] as? NSNumber)?.doubleValue ?? 0
        let y = (m["dy"] as? NSNumber)?.doubleValue ?? 0
        // Out-of-range or non-finite values would trap on conversion; ignore them.
        guard x.isFinite, y.isFinite, abs(x) < 100_000, abs(y) < 100_000 else { return }
        let dx = Int32(x.rounded(.towardZero))
        let dy = Int32(y.rounded(.towardZero))
        let p = point(m) ?? lastPoint
        guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel,
                              wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return }
        e.location = p
        e.post(tap: .cghidEventTap)
    }

    /// Releases a held button, e.g. when the car disconnects mid-drag.
    func releaseAll() {
        if leftDown {
            leftDown = false
            mouse(.leftMouseUp, lastPoint, .left, clicks: clickCount)
        }
    }

    private func text(_ s: String) {
        let units = Array(s.utf16)
        var i = 0
        while i < units.count {
            var end = min(i + 16, units.count)
            // Don't split a surrogate pair (emoji etc.) across two key events.
            if end < units.count, (0xD800...0xDBFF).contains(units[end - 1]) { end -= 1 }
            let chunk = Array(units[i..<end])
            i = end
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                chunk.withUnsafeBufferPointer { buf in
                    e.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                }
                e.post(tap: .cghidEventTap)
            }
        }
    }

    private static let keyCodes: [String: CGKeyCode] = [
        "Enter": 36, "Tab": 48, "Backspace": 51, "Escape": 53, "Delete": 117,
        "ArrowLeft": 123, "ArrowRight": 124, "ArrowDown": 125, "ArrowUp": 126,
        "Home": 115, "End": 119, "PageUp": 116, "PageDown": 121, "Space": 49,
    ]

    private func key(_ name: String) {
        guard let code = InputInjector.keyCodes[name] else { return }
        for down in [true, false] {
            CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)?.post(tap: .cghidEventTap)
        }
    }
}
