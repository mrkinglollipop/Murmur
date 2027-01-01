import AppKit
import ApplicationServices

enum UpdateUI {
    static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
            return nil
        }
        return value as? T
    }

    static func descendants(_ element: AXUIElement, depth: Int = 0) -> [AXUIElement] {
        guard depth < 9 else { return [element] }
        let children: [AXUIElement] = attribute(element, kAXChildrenAttribute) ?? []
        return [element] + children.flatMap { descendants($0, depth: depth + 1) }
    }

    static func press(_ element: AXUIElement, _ label: String, mayTerminate: Bool = false) throws {
        let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
        if mayTerminate && result == .cannotComplete {
            // The host may exit while replying to AX. Do not click again or
            // treat this as success: the caller must see a new installed PID.
            stdoutLine("AXPress \(label): no reply; waiting for verified relaunch")
            return
        }
        guard result == .success else {
            throw DriverError("AXPress \(label) failed: \(result.rawValue)")
        }
        stdoutLine("AXPress \(label)")
    }

    static func label(_ element: AXUIElement) -> String {
        let names = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
        return names.compactMap { attribute(element, $0) as String? }
            .filter { !$0.isEmpty }.joined(separator: " | ")
    }

    static func control(_ tree: [AXUIElement], role: String, title: String) -> AXUIElement? {
        tree.first {
            (attribute($0, kAXRoleAttribute) as String?) == role &&
                (attribute($0, kAXTitleAttribute) as String?) == title &&
                (attribute($0, kAXEnabledAttribute) as Bool?) != false
        }
    }

    static func run(_ arguments: [String]) throws {
        guard arguments.count >= 2, let pid = Int32(arguments[1]), AXIsProcessTrusted() else {
            throw DriverError("update-ui requires a command, a PID and Accessibility permission")
        }
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.bundleURL?.path == "/Applications/Murmur.app" else {
            throw DriverError("PID \(pid) is not the installed Murmur")
        }
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 2)
        let command = arguments[0]
        if command == "check" {
            _ = app.activate()
            for _ in 0..<40 {
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { break }
                Thread.sleep(forTimeInterval: 0.1)
            }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  let bar: AXUIElement = attribute(root, kAXMenuBarAttribute) else {
                throw DriverError("Installed Murmur did not become frontmost with a menu bar")
            }
            let menus: [AXUIElement] = attribute(bar, kAXChildrenAttribute) ?? []
            guard let appMenu = menus.first(where: { (attribute($0, kAXTitleAttribute) as String?) == "Murmur" }) else {
                throw DriverError("Cannot find the Murmur application menu: \(menus.map(label))")
            }
            let title = "Check for Updates…"
            _ = AXUIElementPerformAction(appMenu, kAXPressAction as CFString)
            let tree = descendants(appMenu)
            guard let item = control(tree, role: kAXMenuItemRole, title: title) else {
                throw DriverError("Cannot select \(title). Menu: \(tree.map(label))")
            }
            try press(item, title)
            return
        }

        let windows: [AXUIElement] = attribute(root, kAXWindowsAttribute) ?? []
        let trees = windows.map { descendants($0) }
        let labels = trees.flatMap { $0.map(label).filter { !$0.isEmpty } }
        switch command {
        case "inspect":
            stdoutLine(labels.prefix(80).joined(separator: "\n"))
        case "offer", "accept", "confirm":
            if labels.contains(where: {
                $0.localizedCaseInsensitiveContains("an error occurred") ||
                    $0.localizedCaseInsensitiveContains("update error") ||
                    $0.localizedCaseInsensitiveContains("up to date")
            }) {
                throw DriverError("Updater reported: \(Array(labels.prefix(30)))")
            }
            if command == "confirm" {
                for tree in trees {
                    if let button = control(tree, role: kAXButtonRole, title: "Install and Relaunch") {
                        try press(button, "Install and Relaunch", mayTerminate: true)
                        return
                    }
                }
                throw DriverError("No extra Sparkle confirmation", exitCode: 3)
            }
            guard arguments.count == 3 else { throw DriverError("Missing expected version") }
            for tree in trees {
                guard let install = control(tree, role: kAXButtonRole, title: "Install Update") else { continue }
                let text = tree.map(label)
                guard text.contains(where: { $0.contains("Murmur \(arguments[2]) is now available") }) else {
                    throw DriverError("Found Install Update, but cannot verify the offered version: \(Array(text.prefix(40)))")
                }
                stdoutLine(text.filter { $0.contains("available") }.joined(separator: "\n"))
                if command == "accept" { try press(install, "Install Update") }
                return
            }
            throw DriverError("No Sparkle offer yet", exitCode: 3)
        case "foreground":
            _ = app.activate()
            guard !windows.isEmpty,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                throw DriverError("No foreground relaunched app window yet", exitCode: 3)
            }
            stdoutLine(labels.prefix(20).joined(separator: "\n"))
        default:
            throw DriverError("Unknown update UI command: \(command)")
        }
    }
}
