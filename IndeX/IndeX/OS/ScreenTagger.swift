
import AppKit
import ApplicationServices
import CoreGraphics
import ScreenCaptureKit
import Vision

struct TaggedElement: Sendable {
    let id: Int
    let role: String
    let label: String
    let center: CGPoint
    let frame: CGRect
    let size: CGSize
    let spatialTag: String
    let isNearCursor: Bool
    let isFocused: Bool
    let isTextInput: Bool
    let isComboBox: Bool
    let isLargeBody: Bool
}

struct ScreenContext: Sendable {
    let isTrusted: Bool
    let appName: String
    let screenText: String
    let selectedText: String
    let isSelectionEditable: Bool
    let clipboardText: String
    let elements: [TaggedElement]
    let promptSummary: String
    let treeFingerprint: String
}

private struct RawTaggedItem {
    let role: String
    let label: String
    let center: CGPoint
    let frame: CGRect
    let size: CGSize
    let isFocused: Bool
    let isInput: Bool
    let isCombo: Bool
    let isNearCursor: Bool
    let isPrimaryAction: Bool
}

@MainActor
final class ScreenTagger {
    static let shared = ScreenTagger()
    private init() {}

    private var enhancedAppPIDs: Set<pid_t> = []

    private let textInputRoles: Set<String> = [
        kAXTextFieldRole, kAXTextAreaRole, "AXComboBox", "AXSearchField"
    ]

    private let interactiveRoles: Set<String> = [
        kAXButtonRole, kAXTextFieldRole, kAXTextAreaRole,
        kAXPopUpButtonRole, kAXMenuItemRole, kAXCheckBoxRole,
        kAXRadioButtonRole, "AXTab", "AXTabButton", "AXMenuBarItem",
        "AXComboBox", "AXSearchField", "AXMenuButton", "AXLink",
        "AXDisclosureTriangle"
    ]

    private let passThroughContainers: Set<String> = [
        kAXGroupRole, kAXScrollAreaRole, kAXSplitGroupRole, "AXWebArea",
        "AXList", "AXSection", kAXOutlineRole, kAXTableRole, "AXToolbar",
        "AXTabGroup", "AXDialog", "AXSheet", "AXPane", "AXPopover",
        "AXGenericElement", "AXLandmarkMain", "AXLandmarkNavigation",
        "AXLandmarkRegion", "AXArticle", "AXDocument", "AXMain",
        "AXForm", "AXRow", "AXCell", "AXHeading", "AXBanner",
        "AXContentInfo", "AXComplementary", "AXLayoutArea"
    ]

    private let priorityButtonKeywords: [String] = [
        "send", "reply", "reply all", "compose", "new message", "new email",
        "new note", "write", "save", "submit", "apply", "ok", "confirm", "post", "done"
    ]

    func captureCursorContext(skipSelectionProbe: Bool = false) async -> ScreenContext {
        guard AXIsProcessTrusted() else {
            return ScreenContext(
                isTrusted: false,
                appName: "Unknown",
                screenText: "",
                selectedText: "",
                isSelectionEditable: false,
                clipboardText: "",
                elements: [],
                promptSummary: "",
                treeFingerprint: ""
            )
        }

        let app = targetApplication()
        let baseName = app?.localizedName ?? "Unknown"
        let appElement = app.map { AXUIElementCreateApplication($0.processIdentifier) }

        if let pid = app?.processIdentifier, let appElement, !enhancedAppPIDs.contains(pid) {
            AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            enhancedAppPIDs.insert(pid)
        }

        let windows = appElement.map { targetWindows(for: $0) } ?? []
        let primaryWindow = windows.first
        let windowTitle: String? = primaryWindow.flatMap { copyAttribute($0, kAXTitleAttribute) }
        let contextName = (windowTitle?.isEmpty == false && windowTitle != baseName)
            ? "\(baseName) — \(windowTitle!)"
            : baseName

        let focusedElement: AXUIElement? = appElement.flatMap { copyAttribute($0, kAXFocusedUIElementAttribute) }
        let clipboardText = extractClipboardText()

        let selection: SelectionSnapshot
        if skipSelectionProbe {
            selection = SelectionSnapshot(text: "", isEditable: false, canCopy: false, canPaste: false)
        } else {
            selection = await UniversalSelection.shared.capture(focusedElement: focusedElement)
        }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let mouseAppKit = NSEvent.mouseLocation
        let cursorAX = CGPoint(x: mouseAppKit.x, y: primaryHeight - mouseAppKit.y)
        let windowRect = primaryWindow.flatMap { frameRect(of: $0) } ?? (screenBounds().first ?? CGRect(x: 0, y: 0, width: 1440, height: 900))

        var rawItems: [RawTaggedItem] = []
        var seenCenters: Set<String> = []
        var readableChunks: [String] = []
        var seenText: Set<String> = []

        for win in windows.prefix(3) {
            let validBounds = clippedBounds(for: win)
            if let mainWebArea = findLargestWebArea(under: win) {
                traverse(
                    mainWebArea,
                    depth: 0,
                    focused: focusedElement,
                    cursorAX: cursorAX,
                    bounds: validBounds,
                    seen: &seenCenters,
                    results: &rawItems,
                    readableText: &readableChunks,
                    seenText: &seenText
                )
            }
            traverse(
                win,
                depth: 0,
                focused: focusedElement,
                cursorAX: cursorAX,
                bounds: validBounds,
                seen: &seenCenters,
                results: &rawItems,
                readableText: &readableChunks,
                seenText: &seenText
            )
        }

        if rawItems.count < 4, CGPreflightScreenCaptureAccess() {
            let ocrItems = await visionOCRScan(cursorAX: cursorAX)
            for item in ocrItems {
                let key = "\(Int(item.center.x / 8))_\(Int(item.center.y / 8))_\(item.label)"
                if seenCenters.insert(key).inserted {
                    rawItems.append(item)
                }
            }
        }

        let focusedItems = rawItems.filter { $0.isFocused }
        let nearCursorItems = rawItems.filter { !$0.isFocused && $0.isNearCursor }
        let priorityButtons = rawItems.filter { !$0.isFocused && !$0.isNearCursor && $0.isPrimaryAction }
        let otherInputs = rawItems.filter { !$0.isFocused && !$0.isNearCursor && !$0.isPrimaryAction && $0.isInput }
        let remaining = rawItems.filter { !$0.isFocused && !$0.isNearCursor && !$0.isPrimaryAction && !$0.isInput }

        let ordered = (focusedItems + nearCursorItems + priorityButtons + otherInputs + remaining).prefix(55)

        let tagged = ordered.enumerated().map { idx, item in
            let spatial = spatialDescription(center: item.center, size: item.size, in: windowRect, isInput: item.isInput)
            return TaggedElement(
                id: idx + 1,
                role: item.role,
                label: item.label,
                center: item.center,
                frame: item.frame,
                size: item.size,
                spatialTag: spatial,
                isNearCursor: item.isNearCursor,
                isFocused: item.isFocused,
                isTextInput: item.isInput,
                isComboBox: item.isCombo,
                isLargeBody: item.isInput && item.size.height > 75
            )
        }

        let summary = tagged.map { item -> String in
            var badges: [String] = []
            if item.isFocused { badges.append("FOCUSED") }
            if item.isNearCursor { badges.append("NEAR_CURSOR") }
            let badgeSuffix = badges.isEmpty ? "" : " [\(badges.joined(separator: ","))]"
            return "[\(item.id)] \(item.role) (\(item.spatialTag))\(badgeSuffix): \(item.label)"
        }.joined(separator: "\n")

        let combinedScreenText = String(readableChunks.joined(separator: "\n").prefix(1800))
        let fingerprint = "\(contextName)|\(tagged.map { "\($0.role):\($0.label)" }.prefix(25).joined(separator: ","))"

        return ScreenContext(
            isTrusted: true,
            appName: contextName,
            screenText: combinedScreenText,
            selectedText: selection.text,
            isSelectionEditable: selection.isEditable,
            clipboardText: clipboardText,
            elements: tagged,
            promptSummary: summary,
            treeFingerprint: fingerprint
        )
    }

    /// 60ms zero-LLM-RAM Apple Vision OCR lookup for buttons hidden from Accessibility (e.g. Gmail Compose).
    func findTextLocationViaOCR(matching keywords: [String]) async -> CGPoint? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        let items = await visionOCRScan(cursorAX: .zero)
        let lowers = keywords.map { $0.lowercased() }
        if let exact = items.first(where: { item in lowers.contains(item.label.lowercased()) }) {
            return exact.center
        }
        return items.first(where: { item in
            let l = item.label.lowercased()
            return lowers.contains(where: { l.contains($0) })
        })?.center
    }

    private func traverse(
        _ node: AXUIElement,
        depth: Int,
        focused: AXUIElement?,
        cursorAX: CGPoint,
        bounds: [CGRect],
        seen: inout Set<String>,
        results: inout [RawTaggedItem],
        readableText: inout [String],
        seenText: inout Set<String>
    ) {
        guard depth <= 40, results.count < 1200 else { return }
        if (copyAttribute(node, kAXHiddenAttribute) as Bool?) == true { return }

        let rawRole: String = copyAttribute(node, kAXRoleAttribute) ?? ""
        let subrole: String = copyAttribute(node, kAXSubroleAttribute) ?? ""
        if subrole == "AXSecureTextField" { return }

        let attrFocused = (copyAttribute(node, kAXFocusedAttribute) as Bool?) == true
        let isFocused = attrFocused || (focused.map { CFEqual($0, node) } ?? false)
        let isCombo = (rawRole == "AXComboBox")
        let isInput = textInputRoles.contains(rawRole) || subrole == "AXContentEditable" || isEditable(node)
        let supportsPress = hasPressAction(node)
        let isRealControl = interactiveRoles.contains(rawRole) || isFocused || isInput || (supportsPress && !passThroughContainers.contains(rawRole))

        if readableText.count < 70, visibleGeometry(of: node, within: bounds) != nil {
            let textCandidateRoles: Set<String> = [kAXStaticTextRole, kAXTextAreaRole, "AXHeading", "AXCell"]
            if textCandidateRoles.contains(rawRole) {
                if let value: String = copyAttribute(node, kAXValueAttribute) ?? copyAttribute(node, kAXTitleAttribute) {
                    let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if cleaned.count >= 4, seenText.insert(cleaned).inserted {
                        readableText.append(String(cleaned.prefix(500)))
                    }
                }
            }
        }

        if
            isRealControl,
            let (center, rect) = visibleGeometry(of: node, within: bounds),
            let label = bestLabel(
                for: node,
                searchChildren: rawRole == kAXButtonRole || rawRole == "AXMenuButton" || rawRole == "AXLink" || supportsPress,
                includeHelp: !isInput,
                fallback: (isFocused || isInput) ? "Text Input" : nil
            )
        {
            let key = "\(Int(center.x / 6))_\(Int(center.y / 6))_\(label)"
            if seen.insert(key).inserted {
                let cleanRole = rawRole.hasPrefix("AX") ? String(rawRole.dropFirst(2)) : rawRole
                let nearCursor = hypot(center.x - cursorAX.x, center.y - cursorAX.y) <= 180
                let lower = label.lowercased()
                let isPrimary = !isInput && lower.count <= 36 && priorityButtonKeywords.contains(where: {
                    lower.contains($0)
                })

                results.append(RawTaggedItem(
                    role: cleanRole,
                    label: label,
                    center: center,
                    frame: rect,
                    size: rect.size,
                    isFocused: isFocused,
                    isInput: isInput,
                    isCombo: isCombo,
                    isNearCursor: nearCursor,
                    isPrimaryAction: isPrimary
                ))
            }
        }

        guard let children: [AXUIElement] = copyAttribute(node, kAXChildrenAttribute) else { return }
        let nextDepth = (!isRealControl && passThroughContainers.contains(rawRole)) ? depth : depth + 1

        // Prevent giant inbox tables/lists from crowding out Compose, toolbars, and Reply controls
        let childSlice: ArraySlice<AXUIElement>
        if rawRole == kAXTableRole || rawRole == kAXOutlineRole {
            childSlice = children.prefix(15)
        } else {
            childSlice = children[...]
        }

        for child in childSlice {
            traverse(
                child,
                depth: nextDepth,
                focused: focused,
                cursorAX: cursorAX,
                bounds: bounds,
                seen: &seen,
                results: &results,
                readableText: &readableText,
                seenText: &seenText
            )
            if results.count >= 1200 { return }
        }
    }

    private func visionOCRScan(cursorAX: CGPoint) async -> [RawTaggedItem] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
            return []
        }
        let targetScreen = NSScreen.main ?? NSScreen.screens.first
        let activeDisplayID = (targetScreen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
        guard let display = content.displays.first(where: { $0.displayID == activeDisplayID }) ?? content.displays.first,
              let screen = targetScreen else {
            return []
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = Int(screen.frame.width)
        config.height = Int(screen.frame.height)
        config.showsCursor = false

        guard let cgImage = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else {
            return []
        }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let axOriginX = screen.frame.minX
        let axOriginY = primaryHeight - screen.frame.maxY
        let screenW = screen.frame.width
        let screenH = screen.frame.height

        return await Task.detached(priority: .userInitiated) { [priorityKeywords = self.priorityButtonKeywords] in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
            try? handler.perform([request])

            var found: [RawTaggedItem] = []
            for obs in (request.results ?? []).prefix(120) {
                guard let text = obs.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines),
                      text.count >= 2, text.count <= 45 else { continue }
                let box = obs.boundingBox
                let cx = axOriginX + box.midX * screenW
                let cy = axOriginY + (1.0 - box.midY) * screenH
                let size = CGSize(width: box.width * screenW, height: box.height * screenH)
                let rect = CGRect(x: cx - size.width * 0.5, y: cy - size.height * 0.5, width: size.width, height: size.height)
                let center = CGPoint(x: cx, y: cy)
                let lower = text.lowercased()
                found.append(RawTaggedItem(
                    role: "OCR",
                    label: text,
                    center: center,
                    frame: rect,
                    size: size,
                    isFocused: false,
                    isInput: false,
                    isCombo: false,
                    isNearCursor: hypot(center.x - cursorAX.x, center.y - cursorAX.y) <= 180,
                    isPrimaryAction: priorityKeywords.contains(where: { lower.contains($0) })
                ))
            }
            return found
        }.value
    }

    private func spatialDescription(center: CGPoint, size: CGSize, in window: CGRect, isInput: Bool) -> String {
        let rx = window.width > 10 ? (center.x - window.minX) / window.width : 0.5
        let ry = window.height > 10 ? (center.y - window.minY) / window.height : 0.5
        let v = ry < 0.28 ? "top" : (ry > 0.72 ? "bottom" : "mid")
        let h = rx < 0.33 ? "left" : (rx > 0.67 ? "right" : "center")
        if isInput && size.height > 75 { return "\(v)-\(h),large-box" }
        return "\(v)-\(h)"
    }

    private func hasPressAction(_ element: AXUIElement) -> Bool {
        var actionsRef: CFArray?
        guard AXUIElementCopyActionNames(element, &actionsRef) == .success,
              let actions = actionsRef as? [String] else { return false }
        return actions.contains(kAXPressAction as String)
    }

    private func isEditable(_ element: AXUIElement) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success && settable.boolValue
    }

    private func extractClipboardText() -> String {
        guard let text = NSPasteboard.general.string(forType: .string) else { return "" }
        return String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1800))
    }

    private func targetApplication() -> NSRunningApplication? {
        let ownID = Bundle.main.bundleIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier != ownID {
            return front
        }
        return NSWorkspace.shared.runningApplications.first {
            $0.activationPolicy == .regular && $0.bundleIdentifier != ownID && !$0.isHidden
        }
    }

    private func targetWindows(for app: AXUIElement) -> [AXUIElement] {
        var list: [AXUIElement] = []
        if let focused: AXUIElement = copyAttribute(app, kAXFocusedWindowAttribute) {
            list.append(focused)
        }
        if let allWindows: [AXUIElement] = copyAttribute(app, kAXWindowsAttribute) {
            for win in allWindows where !list.contains(where: { CFEqual($0, win) }) {
                if (copyAttribute(win, kAXMinimizedAttribute) as Bool?) != true {
                    list.append(win)
                }
            }
        }
        if list.isEmpty, let menuBar: AXUIElement = copyAttribute(app, kAXMenuBarAttribute) {
            list.append(menuBar)
        }
        return list
    }

    private func findLargestWebArea(under root: AXUIElement) -> AXUIElement? {
        var candidates: [(node: AXUIElement, area: CGFloat)] = []
        var stack: [(AXUIElement, Int)] = [(root, 0)]

        while let (node, depth) = stack.popLast() {
            guard depth <= 18 else { continue }
            let role: String = copyAttribute(node, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" {
                let rect = frameRect(of: node) ?? .zero
                candidates.append((node, rect.width * rect.height))
                continue
            }
            if let children: [AXUIElement] = copyAttribute(node, kAXChildrenAttribute) {
                for child in children { stack.append((child, depth + 1)) }
            }
        }
        return candidates.max(by: { $0.area < $1.area })?.node
    }

    private func visibleGeometry(of element: AXUIElement, within bounds: [CGRect]) -> (CGPoint, CGRect)? {
        guard let rect = frameRect(of: element), rect.width > 4, rect.height > 4 else { return nil }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return bounds.contains(where: { $0.contains(center) }) ? (center, rect) : nil
    }

    private func frameRect(of element: AXUIElement) -> CGRect? {
        guard
            let posVal: AXValue = copyAttribute(element, kAXPositionAttribute),
            let sizeVal: AXValue = copyAttribute(element, kAXSizeAttribute)
        else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal, .cgPoint, &point), AXValueGetValue(sizeVal, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    private func bestLabel(for element: AXUIElement, searchChildren: Bool, includeHelp: Bool, fallback: String?) -> String? {
        var attrs: [String] = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute]
        if includeHelp {
            attrs.append(kAXHelpAttribute)
        }
        for key in attrs {
            if let text: String = copyAttribute(element, key) {
                let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { return String(cleaned.prefix(70)) }
            }
        }
        if let val: String = copyAttribute(element, kAXValueAttribute) {
            let cleaned = val.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                return cleaned.count <= 36 ? cleaned : "\(String(cleaned.prefix(24)))…"
            }
        }
        if searchChildren, let children: [AXUIElement] = copyAttribute(element, kAXChildrenAttribute) {
            for child in children.prefix(6) {
                if let nested = bestLabel(for: child, searchChildren: true, includeHelp: includeHelp, fallback: nil) {
                    return nested
                }
            }
        }
        return fallback
    }

    private func screenBounds() -> [CGRect] {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSScreen.screens.map { s in
            CGRect(x: s.frame.minX, y: primaryHeight - s.frame.maxY, width: s.frame.width, height: s.frame.height)
        }
    }

    private func clippedBounds(for root: AXUIElement) -> [CGRect] {
        let screens = screenBounds()
        if let winRect = frameRect(of: root), winRect.width > 50, winRect.height > 50 {
            return screens.map { $0.intersection(winRect) }.filter { !$0.isNull && !$0.isEmpty }
        }
        return screens
    }

    private func copyAttribute<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? T
    }
}
