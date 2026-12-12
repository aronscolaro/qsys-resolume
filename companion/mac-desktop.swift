// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import ApplicationServices
import Foundation

struct DesktopFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

func rectangle(_ value: CGRect) -> [String: Double] {
    ["x": value.origin.x, "y": value.origin.y, "width": value.width, "height": value.height]
}

func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success ? value : nil
}

func frame(_ window: AXUIElement) -> CGRect? {
    guard let rawPosition = attribute(window, kAXPositionAttribute),
          let rawSize = attribute(window, kAXSizeAttribute),
          CFGetTypeID(rawPosition) == AXValueGetTypeID(), CFGetTypeID(rawSize) == AXValueGetTypeID()
    else { return nil }
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(rawPosition as! AXValue, .cgPoint, &origin),
          AXValueGetValue(rawSize as! AXValue, .cgSize, &size) else { return nil }
    return CGRect(origin: origin, size: size)
}

func displays() -> [[String: Any]] {
    var identifiers = [CGDirectDisplayID](repeating: 0, count: 32)
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(32, &identifiers, &count) == .success else { return [] }
    return identifiers.prefix(Int(count)).map { id in
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }
        return ["id": String(id), "name": screen?.localizedName ?? "Display",
                "primary": id == CGMainDisplayID(), "frame": rectangle(CGDisplayBounds(id))]
    }
}

func arenaWindows(_ app: NSRunningApplication?) -> [[String: Any]] {
    guard let app else { return [] }
    if AXIsProcessTrusted(),
       let windows = attribute(AXUIElementCreateApplication(app.processIdentifier), kAXWindowsAttribute) as? [AXUIElement] {
        return windows.compactMap { window in
            guard let bounds = frame(window),
                  (attribute(window, kAXMinimizedAttribute) as? Bool) != true else { return nil }
            return ["title": attribute(window, kAXTitleAttribute) as? String ?? "", "frame": rectangle(bounds)]
        }
    }
    let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
    return rows.compactMap { row in
        guard (row[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier,
              (row[kCGWindowLayer as String] as? Int) == 0,
              let raw = row[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: raw) else { return nil }
        return ["title": row[kCGWindowName as String] as? String ?? "", "frame": rectangle(bounds)]
    }
}

let keyCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
    "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
    "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29, "o": 31, "u": 32,
    "i": 34, "p": 35, "enter": 36, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
    "tab": 48, "space": 49, "escape": 53, "left": 123, "right": 124, "down": 125, "up": 126
]
let modifierFlags: [String: CGEventFlags] = [
    "primary": .maskCommand, "ctrl": .maskControl, "alt": .maskAlternate, "shift": .maskShift
]

func emit(_ result: [String: Any]) throws {
    let bytes = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    FileHandle.standardOutput.write(bytes)
}

func run() throws {
    let args = CommandLine.arguments
    guard args.count >= 3 else { throw DesktopFailure(message: "Run mac-desktop OPERATION BUNDLE_ID.") }
    let command = args[1], bundle = args[2]
    let instances = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
    let app = instances.count == 1 ? instances.first : nil
    let active = NSWorkspace.shared.frontmostApplication
    if command == "inspect" {
        let pointer = CGEvent(source: nil)?.location ?? .zero
        try emit(["displays": displays(), "windows": arenaWindows(app), "running": app != nil,
                  "multiple_instances": instances.count > 1, "accessibility": AXIsProcessTrusted(),
                  "pointer": ["x": pointer.x, "y": pointer.y], "focused": app != nil && active == app])
        return
    }
    guard let app else {
        let reason = instances.isEmpty ? "Resolume has not opened yet." : "Multiple instances of Resolume are running."
        throw DesktopFailure(message: reason)
    }
    guard AXIsProcessTrusted() else {
        throw DesktopFailure(message: "Grant Accessibility permission to the macOS desktop helper.")
    }
    if command == "activate" {
        if active != app {
            if #available(macOS 14.0, *) {
                _ = app.activate(from: NSRunningApplication.current)
            } else {
                _ = app.activate(options: .activateIgnoringOtherApps)
            }
        }
        let deadline = Date().addingTimeInterval(1.8)
        while NSWorkspace.shared.frontmostApplication != app && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        guard NSWorkspace.shared.frontmostApplication == app else {
            throw DesktopFailure(message: "Resolume stayed in the background.")
        }
    } else {
        guard active == app else { throw DesktopFailure(message: "Resolume lost focus.") }
        switch command {
        case "key":
            guard args.count == 4 else { throw DesktopFailure(message: "Shortcut missing.") }
            let tokens = args[3].lowercased().split(separator: "+").map(String.init)
            guard let key = tokens.last.flatMap({ keyCodes[$0] }) else {
                throw DesktopFailure(message: "Unsupported key.")
            }
            var flags: CGEventFlags = []
            for token in tokens.dropLast() {
                guard let flag = modifierFlags[token] else { throw DesktopFailure(message: "Invalid modifier key.") }
                flags.insert(flag)
            }
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false)
            else { throw DesktopFailure(message: "Could not create the keyboard shortcut.") }
            down.flags = flags
            up.flags = flags
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        case "click":
            guard args.count == 5, let x = Double(args[3]), let y = Double(args[4]),
                  x.isFinite, y.isFinite else { throw DesktopFailure(message: "Invalid click position.") }
            let point = CGPoint(x: x, y: y)
            guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
                  let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
            else { throw DesktopFailure(message: "Could not create the click event.") }
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        default:
            throw DesktopFailure(message: "Invalid operation.")
        }
    }
    try emit(["ok": true])
}

do {
    try run()
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
