import ApplicationServices
import Foundation

/// An app's windows as text for the agent, with a ref for each element it can act on.
/// Adapted from Mersu's AccessibilityTree.
struct AccessibilityTree: @unchecked Sendable {
    var text: String
    /// By ref, like `e12`, for the actions to come.
    var refs: [String: AXUIElement]

    private static let maxElements = 1500
    private static let maxDepth = 40
    private static let maxValueLength = 200
    /// Containers that say nothing without a label, so their children take their place in the text.
    private static let structural: Set<String> = [
        "AXGroup", "AXUnknown", "AXLayoutArea", "AXLayoutItem", "AXScrollArea", "AXSplitGroup", "AXList",
        "AXOutline", "AXRow", "AXColumn", "AXCell", "AXSplitter", "AXTabGroup",
    ]
    private static let editable: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    private static let operable: Set<String> = [
        "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuBarItem", "AXPopUpButton", "AXSlider",
    ]

    static func snapshot(pid: pid_t, name: String, bundleID: String) -> AccessibilityTree {
        var builder = Builder()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 2)
        builder.lines.append("\(name) (\(bundleID))")
        if let bar = element(app, "AXMenuBar") {
            let titles = children(bar).compactMap { string($0, "AXTitle") }.filter { !$0.isEmpty }
            builder.lines.append("Menu bar: \(titles.joined(separator: ", "))")
        }
        let windows = elements(app, "AXWindows")
        if windows.isEmpty {
            builder.lines.append(
                "No windows on this Space. Windows that are minimized or on other Spaces do not show.")
        }
        for window in windows {
            builder.visit(window, depth: 0, indent: 0)
        }
        if builder.truncated {
            builder.lines.append("The tree was cut off after \(maxElements) elements.")
        }
        // Apps show secrets in plain text all the time (API key dialogs, OAuth
        // consoles, payment forms); never hand them to the agent.
        let scan = SecretScanner.scan(builder.lines.joined(separator: "\n"))
        return AccessibilityTree(text: scan.text, refs: builder.refs)
    }

    private struct Builder {
        var lines: [String] = []
        var refs: [String: AXUIElement] = [:]
        var count = 0
        var truncated = false

        mutating func visit(_ element: AXUIElement, depth: Int, indent: Int) {
            guard count < AccessibilityTree.maxElements else {
                truncated = true
                return
            }
            guard depth < AccessibilityTree.maxDepth else { return }
            count += 1
            let role = AccessibilityTree.string(element, "AXRole") ?? "AXUnknown"
            let subrole = AccessibilityTree.string(element, "AXSubrole")
            let secure = subrole == "AXSecureTextField"
            let label = AccessibilityTree.label(of: element)
            let value = secure ? nil : AccessibilityTree.value(of: element)
            let actionable = AccessibilityTree.isActionable(element, role: role)

            var nextIndent = indent
            if !(AccessibilityTree.structural.contains(role) && label == nil && value == nil
                && !actionable)
            {
                var line =
                    String(repeating: "  ", count: indent) + "- "
                    + AccessibilityTree.describe(role: role, subrole: subrole)
                if let label { line += " \"\(label)\"" }
                if let value, value != label { line += " value=\"\(value)\"" }
                if secure { line += " (secure, the agent cannot read or fill it)" }
                if actionable, !secure {
                    let ref = "e\(refs.count + 1)"
                    refs[ref] = element
                    line += " [\(ref)]"
                }
                if AccessibilityTree.bool(element, "AXFocused") == true { line += " (focused)" }
                if AccessibilityTree.bool(element, "AXEnabled") == false { line += " (disabled)" }
                if role == "AXWindow", let frame = AccessibilityTree.frame(of: element) {
                    line +=
                        " at \(Int(frame.origin.x)),\(Int(frame.origin.y)) \(Int(frame.width))x\(Int(frame.height))"
                }
                lines.append(line)
                nextIndent += 1
            }
            for child in AccessibilityTree.children(element) {
                visit(child, depth: depth + 1, indent: nextIndent)
            }
        }
    }

    // MARK: Attributes

    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
            return nil
        }
        return value
    }

    static func string(_ element: AXUIElement, _ name: String) -> String? {
        attribute(element, name) as? String
    }

    static func bool(_ element: AXUIElement, _ name: String) -> Bool? {
        (attribute(element, name) as? NSNumber)?.boolValue
    }

    static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        // Swift accepts a conditional cast between any two CF types, so asking
        // `as? AXUIElement` always answers a value; the type ID above is what checks it.
        // swiftlint:disable:next force_cast
        return (value as! AXUIElement)
    }

    static func elements(_ element: AXUIElement, _ name: String) -> [AXUIElement] {
        attribute(element, name) as? [AXUIElement] ?? []
    }

    static func children(_ element: AXUIElement) -> [AXUIElement] {
        elements(element, "AXChildren")
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        guard let position = attribute(element, "AXPosition"),
            let size = attribute(element, "AXSize"),
            CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        // swiftlint:disable:next force_cast
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
            AXValueGetValue(size as! AXValue, .cgSize, &extent)
        else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    static func label(of element: AXUIElement) -> String? {
        for name in ["AXTitle", "AXDescription", "AXPlaceholderValue", "AXHelp"] {
            if let text = string(element, name)?.trimmingCharacters(in: .whitespacesAndNewlines),
                !text.isEmpty
            {
                return clip(text)
            }
        }
        if let titled = self.element(element, "AXTitleUIElement"),
            let text = string(titled, "AXValue") ?? string(titled, "AXTitle"), !text.isEmpty
        {
            return clip(text)
        }
        return nil
    }

    static func value(of element: AXUIElement) -> String? {
        guard let value = attribute(element, "AXValue") else { return nil }
        let text: String
        if let string = value as? String {
            text = string
        } else if let number = value as? NSNumber {
            text = number.stringValue
        } else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : clip(trimmed)
    }

    private static func clip(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(
            of: "\"", with: "'")
        return flat.count > maxValueLength ? String(flat.prefix(maxValueLength)) + "…" : flat
    }

    private static func isActionable(_ element: AXUIElement, role: String) -> Bool {
        if editable.contains(role) || operable.contains(role) { return true }
        var actions: CFArray?
        if AXUIElementCopyActionNames(element, &actions) == .success,
            let actions = actions as? [String], !actions.isEmpty
        {
            return true
        }
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, "AXValue" as CFString, &settable) == .success
            && settable.boolValue
    }

    /// `AXTextField` as `text field`, and a subrole like `AXCloseButton` after it.
    private static func describe(role: String, subrole: String?) -> String {
        let name = words(role)
        guard let subrole, subrole != "AXUnknown" else { return name }
        return "\(name) (\(words(subrole)))"
    }

    private static func words(_ identifier: String) -> String {
        var result = ""
        for character in identifier.dropFirst(2) {
            if character.isUppercase, !result.isEmpty { result += " " }
            result += character.lowercased()
        }
        return result.isEmpty ? identifier : result
    }
}
