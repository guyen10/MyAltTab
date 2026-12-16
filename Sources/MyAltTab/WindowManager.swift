import AppKit
import ApplicationServices

// Private but stable API (used by most window switchers) that maps an AX window to its CGWindowID.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

struct WindowInfo {
    let windowID: CGWindowID
    let element: AXUIElement
    let app: NSRunningApplication
    let title: String
    let isMinimized: Bool

    var appName: String { app.localizedName ?? "" }
    var icon: NSImage { app.icon ?? NSWorkspace.shared.icon(for: .application) }
}

enum WindowManager {
    /// Standard windows of regular apps on the current Space, front-to-back (most recently used first).
    /// Minimized windows and windows of hidden apps are appended at the end when `includeMinimized` is true.
    static func windows(includeMinimized: Bool) -> [WindowInfo] {
        var zOrder: [CGWindowID: Int] = [:]
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for (index, info) in list.enumerated() where (info[kCGWindowLayer as String] as? Int) == 0 {
                if let number = info[kCGWindowNumber as String] as? Int {
                    zOrder[CGWindowID(number)] = index
                }
            }
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != ownPID }

        // Each AX call is a blocking round-trip to the target app, so query all apps at once:
        // the total wait is then the slowest app's, not the sum of all of them.
        var perApp = [[(window: WindowInfo, rank: Int)]](repeating: [], count: apps.count)
        let lock = NSLock()
        let group = DispatchGroup()
        for (index, app) in apps.enumerated() {
            enumerationQueue.async(group: group) {
                let result = windows(of: app, includeMinimized: includeMinimized, zOrder: zOrder)
                lock.lock()
                perApp[index] = result
                lock.unlock()
            }
        }
        group.wait()

        return perApp.joined().enumerated()
            .sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }
            .map { $0.element.window }
    }

    /// A custom concurrent queue gets a thread per blocked task, unlike the width-limited global queues.
    private static let enumerationQueue = DispatchQueue(label: "MyAltTab.WindowEnumeration",
                                                        qos: .userInteractive, attributes: .concurrent)

    private static func windows(of app: NSRunningApplication, includeMinimized: Bool,
                                zOrder: [CGWindowID: Int]) -> [(window: WindowInfo, rank: Int)] {
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.25) // don't hang on unresponsive apps
        guard let axWindows: [AXUIElement] = attribute(axApp, kAXWindowsAttribute) else { return [] }
        let isHidden = app.isHidden
        var result: [(window: WindowInfo, rank: Int)] = []

        for element in axWindows {
            AXUIElementSetMessagingTimeout(element, 0.25) // elements don't inherit the app's timeout
            // One round-trip for all three attributes instead of three.
            let names = [kAXSubroleAttribute, kAXMinimizedAttribute, kAXTitleAttribute] as CFArray
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, names, [], &values) == .success,
                  let values = values as? [Any], values.count == 3,
                  (values[0] as? String) == kAXStandardWindowSubrole else { continue }
            let minimized = (values[1] as? Bool) ?? false

            var windowID: CGWindowID = 0
            _ = _AXUIElementGetWindow(element, &windowID)

            let rank: Int
            if minimized || isHidden {
                guard includeMinimized else { continue }
                rank = Int.max
            } else if let z = zOrder[windowID] {
                rank = z
            } else {
                continue // on another Space
            }

            let title = (values[2] as? String) ?? ""
            result.append((WindowInfo(windowID: windowID, element: element, app: app,
                                      title: title.isEmpty ? (app.localizedName ?? "") : title,
                                      isMinimized: minimized), rank))
        }
        return result
    }

    static func focus(_ window: WindowInfo) {
        if window.app.isHidden { window.app.unhide() }
        if window.isMinimized {
            AXUIElementSetAttributeValue(window.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        AXUIElementSetAttributeValue(window.element, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(window.element, kAXRaiseAction as CFString)

        // Making the app frontmost through AX works even when macOS' cooperative activation would refuse.
        let axApp = AXUIElementCreateApplication(window.app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.25)
        AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        window.app.activate(options: [])
        AXUIElementPerformAction(window.element, kAXRaiseAction as CFString)
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }
}
