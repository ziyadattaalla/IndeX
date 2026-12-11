import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

struct SelectionSnapshot: Sendable {
    let text: String
    let isEditable: Bool
    let canCopy: Bool
    let canPaste: Bool
}

@MainActor
final class UniversalSelection {
    static let shared = UniversalSelection()
    private init() {}

    struct PasteboardBackup {
        let items: [[(NSPasteboard.PasteboardType, Data)]]
        let fallbackString: String?
    }

    func canPasteInFocusedApp() -> Bool {
        inspectEditMenuCapabilities().canPaste
    }

    func capture(focusedElement: AXUIElement?) async -> SelectionSnapshot {
        let menuCaps = inspectEditMenuCapabilities()
        let elementEditable = isElementEditable(focusedElement)
        let isEditable = elementEditable || menuCaps.canPaste

        if let axText = extractAXSelectedText(from: focusedElement), !axText.isEmpty {
            return SelectionSnapshot(
                text: axText,
                isEditable: isEditable,
                canCopy: true,
                canPaste: menuCaps.canPaste
            )
        }

        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased() ?? ""
        let isCodeOrTerminal = frontBundle.contains("vscode") || frontBundle.contains("terminal") || frontBundle.contains("iterm")
        if isCodeOrTerminal && hasZeroLengthSelectionRange(focusedElement) {
            return SelectionSnapshot(
                text: "",
                isEditable: isEditable,
                canCopy: false,
                canPaste: menuCaps.canPaste
            )
        }

        if menuCaps.explicitCopyDisabled {
            return SelectionSnapshot(
                text: "",
                isEditable: isEditable,
                canCopy: false,
                canPaste: menuCaps.canPaste
            )
        }

        let backup = snapshotPasteboard()
        let pasteboard = NSPasteboard.general
        let initialChangeCount = pasteboard.changeCount

        sendCommandShortcut(keyCode: CGKeyCode(kVK_ANSI_C))

        var copiedText = ""
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(10))
            if pasteboard.changeCount != initialChangeCount {
                copiedText = (pasteboard.string(forType: .string) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }

        if pasteboard.changeCount != initialChangeCount {
            restorePasteboard(backup)
        }

        return SelectionSnapshot(
            text: String(copiedText.prefix(2500)),
            isEditable: isEditable,
            canCopy: !copiedText.isEmpty,
            canPaste: menuCaps.canPaste
        )
    }

    func snapshotPasteboard() -> PasteboardBackup {
        let pb = NSPasteboard.general
        let fallback = pb.string(forType: .string)
        var captured: [[(NSPasteboard.PasteboardType, Data)]] = []

        for item in pb.pasteboardItems ?? [] {
            var entries: [(NSPasteboard.PasteboardType, Data)] = []
            for type in item.types {
                if let data = item.data(forType: type), data.count <= 4_000_000 {
                    entries.append((type, data))
                }
            }
            if !entries.isEmpty {
                captured.append(entries)
            }
        }
        return PasteboardBackup(items: captured, fallbackString: fallback)
    }

    func restorePasteboard(_ backup: PasteboardBackup) {
        let pb = NSPasteboard.general
        pb.clearContents()

        if !backup.items.isEmpty {
            let newItems: [NSPasteboardItem] = backup.items.map { entries in
                let newItem = NSPasteboardItem()
                for (type, data) in entries {
                    newItem.setData(data, forType: type)
                }
                return newItem
            }
            if pb.writeObjects(newItems) {
                return
            }
        }

        if let fallback = backup.fallbackString {
            pb.setString(fallback, forType: .string)
        }
    }

    private func extractAXSelectedText(from focused: AXUIElement?) -> String? {
        if let focused, !isSecureField(focused),
           let text: String = copyAttr(focused, kAXSelectedTextAttribute) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return String(trimmed.prefix(2500)) }
        }
        let systemWide = AXUIElementCreateSystemWide()
        if let sysFocused: AXUIElement = copyAttr(systemWide, kAXFocusedUIElementAttribute),
           !isSecureField(sysFocused),
           let text: String = copyAttr(sysFocused, kAXSelectedTextAttribute) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return String(trimmed.prefix(2500)) }
        }
        return nil
    }

    private func hasZeroLengthSelectionRange(_ element: AXUIElement?) -> Bool {
        guard let element else { return false }
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rawRange = rangeRef,
              CFGetTypeID(rawRange) == AXValueGetTypeID() else {
            return false
        }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(rawRange as! AXValue, .cfRange, &range) else {
            return false
        }
        return range.length == 0
    }

    private func isSecureField(_ element: AXUIElement) -> Bool {
        let subrole: String = copyAttr(element, kAXSubroleAttribute) ?? ""
        return subrole == "AXSecureTextField"
    }

    private func isElementEditable(_ element: AXUIElement?) -> Bool {
        guard let element, !isSecureField(element) else { return false }
        let role: String = copyAttr(element, kAXRoleAttribute) ?? ""
        let subrole: String = copyAttr(element, kAXSubroleAttribute) ?? ""
        if [kAXTextFieldRole, kAXTextAreaRole, "AXComboBox", "AXSearchField"].contains(role) || subrole == "AXContentEditable" {
            return true
        }
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success && settable.boolValue
    }

    private func inspectEditMenuCapabilities() -> (explicitCopyDisabled: Bool, canPaste: Bool) {
        let ownID = Bundle.main.bundleIdentifier
        guard let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier != ownID else {
            return (true, false)
        }

        let appEl = AXUIElementCreateApplication(front.processIdentifier)
        guard let menuBar: AXUIElement = copyAttr(appEl, kAXMenuBarAttribute),
              let topItems: [AXUIElement] = copyAttr(menuBar, kAXChildrenAttribute) else {
            return (false, false)
        }

        var foundCopy = false
        var copyEnabled = true
        var canPaste = false

        for menuBarItem in topItems.dropFirst().prefix(6) {
            guard let subMenus: [AXUIElement] = copyAttr(menuBarItem, kAXChildrenAttribute),
                  let menu = subMenus.first,
                  let items: [AXUIElement] = copyAttr(menu, kAXChildrenAttribute) else { continue }

            for item in items {
                let cmdChar: String = (copyAttr(item, kAXMenuItemCmdCharAttribute) ?? "").uppercased()
                let modifiers: Int? = copyAttr(item, kAXMenuItemCmdModifiersAttribute)
                let title: String = (copyAttr(item, kAXTitleAttribute) ?? "").lowercased()
                let enabled: Bool = copyAttr(item, kAXEnabledAttribute) ?? true
                let isPlainCmd = (modifiers == nil || modifiers == 0)

                if (cmdChar == "C" && isPlainCmd) || title == "copy" {
                    foundCopy = true
                    copyEnabled = enabled
                } else if (cmdChar == "V" && isPlainCmd) || title == "paste" {
                    canPaste = enabled
                }
            }
            if foundCopy || canPaste { break }
        }

        let bundleID = front.bundleIdentifier?.lowercased() ?? ""
        let isLazyMenuApp = bundleID.contains("microsoft.word") || bundleID.contains("chrome") || bundleID.contains("safari") || bundleID.contains("electron")
        let explicitCopyDisabled = (!isLazyMenuApp && foundCopy && !copyEnabled)

        return (explicitCopyDisabled, canPaste)
    }

    private func sendCommandShortcut(keyCode: CGKeyCode) {
        let source = CGEventSource(stateID: .hidSystemState)
        guard
            let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
            let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private func copyAttr<T>(_ el: AXUIElement, _ attr: String) -> T? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref as? T
    }
}
