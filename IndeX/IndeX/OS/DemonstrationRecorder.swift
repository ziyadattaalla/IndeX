import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

struct RecordedStep: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable {
        case menuPath
        case clickElement
        case shortcut
        case typeText
    }

    let kind: Kind
    let menuPath: [String]?
    let role: String?
    let label: String?
    let appName: String?
    let isCanvasClick: Bool?
    let normX: Double?
    let normY: Double?
    let key: String?
    let cmd: Bool?
    let shift: Bool?
    let opt: Bool?
    let text: String?
    var identifier: String?
    var parentContext: String?
    var intentHint: String?

    init(
        kind: Kind,
        menuPath: [String]? = nil,
        role: String? = nil,
        label: String? = nil,
        appName: String? = nil,
        isCanvasClick: Bool? = nil,
        normX: Double? = nil,
        normY: Double? = nil,
        key: String? = nil,
        cmd: Bool? = nil,
        shift: Bool? = nil,
        opt: Bool? = nil,
        text: String? = nil,
        identifier: String? = nil,
        parentContext: String? = nil,
        intentHint: String? = nil
    ) {
        self.kind = kind
        self.menuPath = menuPath
        self.role = role
        self.label = label
        self.appName = appName
        self.isCanvasClick = isCanvasClick
        self.normX = normX
        self.normY = normY
        self.key = key
        self.cmd = cmd
        self.shift = shift
        self.opt = opt
        self.text = text
        self.identifier = identifier
        self.parentContext = parentContext
        self.intentHint = intentHint
    }

    var humanDescription: String {
        if let intentHint, !intentHint.isEmpty {
            return intentHint
        }
        switch kind {
        case .menuPath:
            return "Menu: \((menuPath ?? []).joined(separator: " → "))"
        case .clickElement:
            if isCanvasClick == true {
                return "Focus document area"
            }
            if let label, !label.isEmpty {
                return "Click \"\(label)\""
            }
            return "Click \(role ?? "control")"
        case .shortcut:
            var mods: [String] = []
            if cmd == true { mods.append("⌘") }
            if shift == true { mods.append("⇧") }
            if opt == true { mods.append("⌥") }
            mods.append((key ?? "").uppercased())
            return "Shortcut: \(mods.joined())"
        case .typeText:
            return "Type \"\(text ?? "")\""
        }
    }
}

private struct RawTapEvent: Sendable {
    enum Kind: Sendable {
        case leftMouseDown
        case keyDown
    }

    let kind: Kind
    let location: CGPoint
    let keyCode: UInt16
    let hasCmd: Bool
    let hasCtrl: Bool
    let hasOpt: Bool
    let hasShift: Bool
    let unicodeText: String?
    let keyChar: String?
}

@MainActor
final class DemonstrationRecorder {
    static let shared = DemonstrationRecorder()

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var steps: [RecordedStep] = []
    private var pendingTypedBuffer: String = ""
    private var targetAppName: String = ""
    private var goalName: String = ""
    private var onStepRecorded: ((Int) -> Void)?

    private init() {}

    var isRecording: Bool { eventTap != nil }

    @discardableResult
    func startRecording(goal: String, appName: String, onStepRecorded: @escaping (Int) -> Void) -> Bool {
        stopTap()
        self.goalName = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let ownName = Bundle.main.infoDictionary?["CFBundleName"] as? String ?? "IndeX"
        self.targetAppName = (appName == ownName) ? "" : appName
        self.steps = []
        self.pendingTypedBuffer = ""
        self.onStepRecorded = onStepRecorded

        let mask = (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.keyDown.rawValue)
        let userInfo = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, cgEvent, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else { return Unmanaged.passUnretained(cgEvent) }
                let recorder = Unmanaged<DemonstrationRecorder>.fromOpaque(refcon).takeUnretainedValue()

                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    Task { @MainActor in recorder.reenableTapIfNeeded() }
                    return Unmanaged.passUnretained(cgEvent)
                }

                let flags = cgEvent.flags
                let hasCmd = flags.contains(.maskCommand)
                let hasCtrl = flags.contains(.maskControl)
                let hasOpt = flags.contains(.maskAlternate)
                let hasShift = flags.contains(.maskShift)

                if type == .leftMouseDown {
                    let snapshot = RawTapEvent(
                        kind: .leftMouseDown,
                        location: cgEvent.location,
                        keyCode: 0,
                        hasCmd: hasCmd,
                        hasCtrl: hasCtrl,
                        hasOpt: hasOpt,
                        hasShift: hasShift,
                        unicodeText: nil,
                        keyChar: nil
                    )
                    Task { @MainActor in recorder.handle(snapshot) }
                } else if type == .keyDown {
                    let keyCode = UInt16(cgEvent.getIntegerValueField(.keyboardEventKeycode))
                    var length = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    cgEvent.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &chars)
                    let unicode = length > 0 ? String(utf16CodeUnits: chars, count: length) : nil
                    let keyChar = DemonstrationRecorder.keyString(for: keyCode, fallbackUnicode: unicode)

                    let snapshot = RawTapEvent(
                        kind: .keyDown,
                        location: .zero,
                        keyCode: keyCode,
                        hasCmd: hasCmd,
                        hasCtrl: hasCtrl,
                        hasOpt: hasOpt,
                        hasShift: hasShift,
                        unicodeText: unicode,
                        keyChar: keyChar
                    )
                    Task { @MainActor in recorder.handle(snapshot) }
                }

                return Unmanaged.passUnretained(cgEvent)
            },
            userInfo: userInfo
        ) else {
            return false
        }

        self.eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    func finishAndSave() -> IndeXSkill? {
        flushTypedBuffer()
        stopTap()
        guard !steps.isEmpty, !goalName.isEmpty else { return nil }

        let finalApp = targetAppName.isEmpty ? "General" : targetAppName
        let savedSkill = SkillCache.shared.saveTaughtSkill(goal: goalName, appContext: finalApp, steps: steps)
        steps = []
        return savedSkill
    }

    func cancel() {
        stopTap()
        steps = []
        pendingTypedBuffer = ""
    }

    private func reenableTapIfNeeded() {
        if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
    }

    private func stopTap() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            self.runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            self.eventTap = nil
        }
    }

    private func handle(_ event: RawTapEvent) {
        if event.keyCode == 61 || event.keyCode == 58 { return }

        if event.kind == .leftMouseDown {
            flushTypedBuffer()
            recordMouseClick(at: event.location)
        } else {
            recordKeyEvent(event)
        }
    }

    private func recordMouseClick(at axPoint: CGPoint) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let systemWide = AXUIElementCreateSystemWide()

        var hitElementRef: AXUIElement?
        var hitPID: pid_t = 0

        if AXUIElementCopyElementAtPosition(systemWide, Float(axPoint.x), Float(axPoint.y), &hitElementRef) == .success,
           let hitElement = hitElementRef {
            AXUIElementGetPid(hitElement, &hitPID)
            if hitPID == ownPID { return }

            let clickAppName = NSRunningApplication(processIdentifier: hitPID)?.localizedName
            if targetAppName.isEmpty, let clickAppName {
                targetAppName = clickAppName
            }

            if let menuPath = extractMenuBarPath(from: hitElement), menuPath.count >= 2 {
                if let last = steps.last, last.kind == .clickElement, last.role == "MenuBarItem" {
                    steps.removeLast()
                }
                steps.append(RecordedStep(
                    kind: .menuPath,
                    menuPath: menuPath,
                    role: "MenuItem",
                    label: menuPath.last,
                    appName: clickAppName,
                    isCanvasClick: false
                ))
                onStepRecorded?(steps.count)
                return
            }

            let role = cleanRole(of: hitElement)
            let label = extractLabel(from: hitElement)
            let identifier = extractIdentifier(from: hitElement)
            let parentContext = extractParentContext(of: hitElement)
            let canvasRoles: Set<String> = ["TextArea", "WebArea", "ScrollArea", "LayoutArea", "Page", "StaticText"]
            let isCanvas = canvasRoles.contains(role ?? "") || ((label == nil || label?.isEmpty == true) && role == nil)

            let appElement = AXUIElementCreateApplication(hitPID)
            let (normX, normY) = normalizedWindowCoords(for: axPoint, appElement: appElement)

            steps.append(RecordedStep(
                kind: .clickElement,
                role: role,
                label: label,
                appName: clickAppName,
                isCanvasClick: isCanvas,
                normX: normX,
                normY: normY,
                identifier: identifier,
                parentContext: parentContext
            ))
            onStepRecorded?(steps.count)
            return
        }

        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.processIdentifier != ownPID else { return }

        let clickAppName = frontApp.localizedName
        if targetAppName.isEmpty, let clickAppName {
            targetAppName = clickAppName
        }

        let appElement = AXUIElementCreateApplication(frontApp.processIdentifier)
        let (normX, normY) = normalizedWindowCoords(for: axPoint, appElement: appElement)
        steps.append(RecordedStep(
            kind: .clickElement,
            appName: clickAppName,
            isCanvasClick: true,
            normX: normX,
            normY: normY
        ))
        onStepRecorded?(steps.count)
    }

    private func recordKeyEvent(_ event: RawTapEvent) {
        if event.hasCmd || event.hasCtrl || event.hasOpt {
            flushTypedBuffer()
            guard let keyChar = event.keyChar, !keyChar.isEmpty else { return }
            let activeApp = NSWorkspace.shared.frontmostApplication?.localizedName
            steps.append(RecordedStep(
                kind: .shortcut,
                appName: activeApp,
                isCanvasClick: false,
                key: keyChar,
                cmd: event.hasCmd,
                shift: event.hasShift,
                opt: event.hasOpt
            ))
            onStepRecorded?(steps.count)
            return
        }

        if event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete) {
            if !pendingTypedBuffer.isEmpty {
                pendingTypedBuffer.removeLast()
            } else {
                let activeApp = NSWorkspace.shared.frontmostApplication?.localizedName
                steps.append(RecordedStep(
                    kind: .shortcut,
                    appName: activeApp,
                    isCanvasClick: false,
                    key: "delete",
                    cmd: false,
                    shift: false,
                    opt: false
                ))
                onStepRecorded?(steps.count)
            }
            return
        }

        if event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_Tab) || event.keyCode == UInt16(kVK_Escape) {
            flushTypedBuffer()
            let keyName = event.keyCode == UInt16(kVK_Return) ? "return" : (event.keyCode == UInt16(kVK_Tab) ? "tab" : "escape")
            let activeApp = NSWorkspace.shared.frontmostApplication?.localizedName
            steps.append(RecordedStep(
                kind: .shortcut,
                appName: activeApp,
                isCanvasClick: false,
                key: keyName,
                cmd: false,
                shift: event.hasShift,
                opt: false
            ))
            onStepRecorded?(steps.count)
            return
        }

        if let text = event.unicodeText, !text.isEmpty {
            pendingTypedBuffer.append(text)
        }
    }

    private func flushTypedBuffer() {
        guard !pendingTypedBuffer.isEmpty else { return }
        let activeApp = NSWorkspace.shared.frontmostApplication?.localizedName
        steps.append(RecordedStep(
            kind: .typeText,
            appName: activeApp,
            isCanvasClick: false,
            text: pendingTypedBuffer
        ))
        pendingTypedBuffer = ""
        onStepRecorded?(steps.count)
    }

    private func extractMenuBarPath(from element: AXUIElement) -> [String]? {
        guard cleanRole(of: element) == "MenuItem" else { return nil }
        var titles: [String] = []
        var current: AXUIElement? = element
        var reachedMenuBar = false

        for _ in 0..<10 {
            guard let el = current else { break }
            let role = cleanRole(of: el)
            if role == "MenuBar" {
                reachedMenuBar = true
                break
            }
            if (role == "MenuItem" || role == "MenuBarItem"), let title = extractLabel(from: el), !title.isEmpty {
                titles.append(title)
            }
            var parentRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentRef) == .success,
               let rawParent = parentRef,
               CFGetTypeID(rawParent) == AXUIElementGetTypeID() {
                current = (rawParent as! AXUIElement)
            } else {
                break
            }
        }

        guard reachedMenuBar, titles.count >= 2 else { return nil }
        return titles.reversed()
    }

    private func cleanRole(of element: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &ref) == .success,
              let raw = ref as? String else { return nil }
        return raw.hasPrefix("AX") ? String(raw.dropFirst(2)) : raw
    }

    private func extractLabel(from element: AXUIElement) -> String? {
        for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXHelpAttribute] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, key as CFString, &ref) == .success,
               let str = ref as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return String(trimmed.prefix(80)) }
            }
        }
        return nil
    }

    private func extractIdentifier(from element: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &ref) == .success,
              let str = ref as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(80))
    }

    private func extractParentContext(of element: AXUIElement) -> String? {
        var current: AXUIElement? = element
        for _ in 0..<3 {
            guard let el = current else { break }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentRef) == .success,
                  let rawParent = parentRef, CFGetTypeID(rawParent) == AXUIElementGetTypeID() else { break }
            let parent = rawParent as! AXUIElement
            if let parentLabel = extractLabel(from: parent), !parentLabel.isEmpty {
                return parentLabel
            }
            current = parent
        }
        return nil
    }

    private func normalizedWindowCoords(for axPoint: CGPoint, appElement: AXUIElement) -> (Double?, Double?) {
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let rawWin = winRef,
              CFGetTypeID(rawWin) == AXUIElementGetTypeID() else { return (nil, nil) }
        let win = rawWin as! AXUIElement

        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef) == .success,
            AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
            let rawPos = posRef, CFGetTypeID(rawPos) == AXValueGetTypeID(),
            let rawSize = sizeRef, CFGetTypeID(rawSize) == AXValueGetTypeID()
        else { return (nil, nil) }

        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(rawPos as! AXValue, .cgPoint, &pt),
              AXValueGetValue(rawSize as! AXValue, .cgSize, &sz),
              sz.width > 10, sz.height > 10 else { return (nil, nil) }

        let nx = Double((axPoint.x - pt.x) / sz.width)
        let ny = Double((axPoint.y - pt.y) / sz.height)
        return (nx, ny)
    }

    private nonisolated static func keyString(for keyCode: UInt16, fallbackUnicode: String?) -> String? {
        let map: [UInt16: String] = [
            0: "a", 11: "b", 8: "c", 2: "d", 14: "e", 3: "f", 5: "g", 4: "h",
            34: "i", 38: "j", 40: "k", 37: "l", 46: "m", 45: "n", 31: "o",
            35: "p", 12: "q", 15: "r", 1: "s", 17: "t", 32: "u", 9: "v",
            13: "w", 7: "x", 16: "y", 6: "z",
            18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7",
            28: "8", 25: "9", 29: "0",
            36: "return", 48: "tab", 49: "space", 51: "delete", 53: "escape"
        ]
        if let mapped = map[keyCode] { return mapped }
        if let uni = fallbackUnicode?.lowercased(), !uni.isEmpty { return uni }
        return nil
    }
}
