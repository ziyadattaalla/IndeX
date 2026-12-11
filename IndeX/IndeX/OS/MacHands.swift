import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics

@MainActor
final class MacHands {
    static let shared = MacHands()
    private init() {}

    func openApp(named appName: String) async -> Bool {
        let query = appName.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !query.isEmpty else { return false }

        if let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.localizedName?.caseInsensitiveCompare(query) == .orderedSame
        }) {
            return running.activate()
        }

        if let url = await resolveAppURL(named: query) {
            return NSWorkspace.shared.open(url)
        }
        return false
    }

    @discardableResult
    func openURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let formatted = trimmed.contains("://") || trimmed.hasPrefix("mailto:") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: formatted) else { return false }
        return NSWorkspace.shared.open(url)
    }

    /// 120Hz quintic-eased glide with subtle human finger micro-arc, landing pixel-exact on target.
    @discardableResult
    func moveCursor(to point: CGPoint) async -> Bool {
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0.0
        let start = CGEvent(source: nil)?.location ?? point
        let dx = point.x - start.x
        let dy = point.y - start.y
        let distance = hypot(dx, dy)
        guard distance > 2 else { return true }

        let duration = min(max(Double(distance) / 1200.0, 0.42), 0.66)
        let frames = max(48, Int((duration * 120.0).rounded()))
        let stepMs = Int(((duration / Double(frames)) * 1000.0).rounded())

        let perpX = -dy / distance
        let perpY = dx / distance
        let arcHeight = min(distance * 0.022, 12.0)

        for i in 1...frames {
            guard !Task.isCancelled else { return false }

            let t = CGFloat(i) / CGFloat(frames)
            // Quintic ease-in-out for buttery acceleration and feather-soft landing
            let eased: CGFloat = t < 0.5
                ? 16 * t * t * t * t * t
                : 1 - pow(-2 * t + 2, 5) / 2
            let arcOffset = sin(t * .pi) * arcHeight

            let pos = CGPoint(
                x: start.x + dx * eased + perpX * arcOffset,
                y: start.y + dy * eased + perpY * arcOffset
            )

            CGWarpMouseCursorPosition(pos)
            if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: pos, mouseButton: .left) {
                move.post(tap: .cghidEventTap)
            }
            try? await Task.sleep(for: .milliseconds(max(6, stepMs)))
        }
        try? await Task.sleep(for: .milliseconds(75))
        return !Task.isCancelled
    }

    @discardableResult
    func click(at point: CGPoint, doubleClick: Bool = false) async -> Bool {
        let moved = await moveCursor(to: point)
        guard moved else { return false }

        let clickSource = CGEventSource(stateID: .privateState)
        clickSource?.localEventsSuppressionInterval = 0.0
        let clicks = doubleClick ? 2 : 1

        for clickState in 1...clicks {
            guard
                let down = CGEvent(mouseEventSource: clickSource, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
                let up = CGEvent(mouseEventSource: clickSource, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
            else { continue }

            down.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
            down.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .milliseconds(35))
            up.post(tap: .cghidEventTap)
        }
        return true
    }

    func scroll(lines: Int32) async {
        let source = CGEventSource(stateID: .privateState)
        for _ in 0..<4 {
            guard !Task.isCancelled else { return }
            if let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1, wheel1: lines / 4, wheel2: 0, wheel3: 0) {
                event.post(tap: .cghidEventTap)
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    func smartEnterText(_ text: String, pressEnter: Bool = false, replaceExistingField: Bool = false, preferKeystrokes: Bool = false) async {
        guard !text.isEmpty else { return }
        if !preferKeystrokes && UniversalSelection.shared.canPasteInFocusedApp() {
            await pasteText(text, pressEnter: pressEnter, replaceExistingField: replaceExistingField)
        } else {
            await enterKeystrokesCleanly(text, pressEnter: pressEnter, replaceExistingField: replaceExistingField)
        }
    }

    private func enterKeystrokesCleanly(_ text: String, pressEnter: Bool, replaceExistingField: Bool) async {
        if text.count <= 60, let keystrokes = mapASCIIKeystrokes(for: text) {
            if replaceExistingField && !hasActiveTextSelection() {
                pressShortcut(key: "a", cmd: true, shift: false, opt: false)
                try? await Task.sleep(for: .milliseconds(60))
            }

            let source = CGEventSource(stateID: .privateState)
            source?.localEventsSuppressionInterval = 0.0

            for stroke in keystrokes {
                guard !Task.isCancelled else { return }
                guard
                    let down = CGEvent(keyboardEventSource: source, virtualKey: stroke.code, keyDown: true),
                    let up = CGEvent(keyboardEventSource: source, virtualKey: stroke.code, keyDown: false)
                else { continue }

                let strokeFlags: CGEventFlags = stroke.shift ? .maskShift : []
                down.flags = strokeFlags
                up.flags = strokeFlags

                down.post(tap: .cghidEventTap)
                try? await Task.sleep(for: .milliseconds(12))
                up.post(tap: .cghidEventTap)
                try? await Task.sleep(for: .milliseconds(16))
            }

            if pressEnter {
                try? await Task.sleep(for: .milliseconds(100))
                pressShortcut(keyCode: CGKeyCode(kVK_Return), flags: [])
            }
            return
        }

        await pasteText(text, pressEnter: pressEnter, replaceExistingField: replaceExistingField)
    }

    func pasteText(_ text: String, pressEnter: Bool = false, replaceExistingField: Bool = false) async {
        guard !text.isEmpty else { return }
        let backup = UniversalSelection.shared.snapshotPasteboard()

        if replaceExistingField && !hasActiveTextSelection() {
            pressShortcut(key: "a", cmd: true, shift: false, opt: false)
            try? await Task.sleep(for: .milliseconds(60))
        }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        pressShortcut(key: "v", cmd: true, shift: false, opt: false)

        try? await Task.sleep(for: .milliseconds(280))
        UniversalSelection.shared.restorePasteboard(backup)

        if pressEnter {
            try? await Task.sleep(for: .milliseconds(90))
            pressShortcut(keyCode: CGKeyCode(kVK_Return), flags: [])
        }
    }

    func replaceSelection(with newText: String) async {
        await pasteText(newText, pressEnter: false, replaceExistingField: false)
    }

    func hasActiveTextSelection() -> Bool {
        let ownID = Bundle.main.bundleIdentifier
        guard let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier != ownID else { return false }
        let appEl = AXUIElementCreateApplication(front.processIdentifier)
        var focusRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusRef) == .success,
              let rawFocus = focusRef, CFGetTypeID(rawFocus) == AXUIElementGetTypeID() else { return false }
        let el = rawFocus as! AXUIElement
        var selRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXSelectedTextAttribute as CFString, &selRef) == .success,
           let s = selRef as? String, !s.isEmpty {
            return true
        }
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let rawRange = rangeRef, CFGetTypeID(rawRange) == AXValueGetTypeID() {
            var range = CFRange(location: 0, length: 0)
            if AXValueGetValue(rawRange as! AXValue, .cfRange, &range), range.length > 0 {
                return true
            }
        }
        return false
    }

    @discardableResult
    func pressShortcut(key: String, cmd: Bool, shift: Bool, opt: Bool, ctrl: Bool = false) -> Bool {
        guard let code = Self.keyCodes[key.lowercased().trimmingCharacters(in: .whitespaces)] else {
            return false
        }
        var flags: CGEventFlags = []
        if cmd { flags.insert(.maskCommand) }
        if shift { flags.insert(.maskShift) }
        if opt { flags.insert(.maskAlternate) }
        if ctrl { flags.insert(.maskControl) }
        pressShortcut(keyCode: code, flags: flags)
        return true
    }

    func pressShortcut(keyCode: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0.0
        guard
            let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
            let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        else { return }

        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private func mapASCIIKeystrokes(for text: String) -> [(code: CGKeyCode, shift: Bool)]? {
        var result: [(CGKeyCode, Bool)] = []
        let shiftedSymbols: [Character: CGKeyCode] = [
            "!": CGKeyCode(kVK_ANSI_1), "@": CGKeyCode(kVK_ANSI_2), "#": CGKeyCode(kVK_ANSI_3),
            "$": CGKeyCode(kVK_ANSI_4), "%": CGKeyCode(kVK_ANSI_5), "^": CGKeyCode(kVK_ANSI_6),
            "&": CGKeyCode(kVK_ANSI_7), "*": CGKeyCode(kVK_ANSI_8), "(": CGKeyCode(kVK_ANSI_9),
            ")": CGKeyCode(kVK_ANSI_0), "_": CGKeyCode(kVK_ANSI_Minus), "+": CGKeyCode(kVK_ANSI_Equal),
            ":": CGKeyCode(kVK_ANSI_Semicolon), "\"": CGKeyCode(kVK_ANSI_Quote),
            "<": CGKeyCode(kVK_ANSI_Comma), ">": CGKeyCode(kVK_ANSI_Period), "?": CGKeyCode(kVK_ANSI_Slash)
        ]

        for ch in text {
            if ch == " " {
                result.append((CGKeyCode(kVK_Space), false))
            } else if ch == "'" {
                result.append((CGKeyCode(kVK_ANSI_Quote), false))
            } else if let shiftedCode = shiftedSymbols[ch] {
                result.append((shiftedCode, true))
            } else {
                let lower = String(ch).lowercased()
                if let code = Self.keyCodes[lower] {
                    let isUpper = ch.isLetter && String(ch) != lower
                    result.append((code, isUpper))
                } else {
                    return nil
                }
            }
        }
        return result
    }

    private func resolveAppURL(named name: String) async -> URL? {
        let target = "\(name).app".lowercased()
        let fm = FileManager.default
        let roots = [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/System/Applications"),
            URL(fileURLWithPath: "/System/Applications/Utilities"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        ]

        for root in roots {
            guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { continue }
            if let match = items.first(where: { $0.lastPathComponent.lowercased() == target }) {
                return match
            }
        }

        return await Task.detached(priority: .userInitiated) {
            let pipe = Pipe()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
            process.arguments = ["kMDItemKind == 'Application' && kMDItemFSName == '\(name).app'c"]
            process.standardOutput = pipe
            try? process.run()
            process.waitUntilExit()
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return output.split(separator: "\n").first.map { URL(fileURLWithPath: String($0)) }
        }.value
    }

    private static let keyCodes: [String: CGKeyCode] = [
        "a": CGKeyCode(kVK_ANSI_A), "b": CGKeyCode(kVK_ANSI_B), "c": CGKeyCode(kVK_ANSI_C),
        "d": CGKeyCode(kVK_ANSI_D), "e": CGKeyCode(kVK_ANSI_E), "f": CGKeyCode(kVK_ANSI_F),
        "g": CGKeyCode(kVK_ANSI_G), "h": CGKeyCode(kVK_ANSI_H), "i": CGKeyCode(kVK_ANSI_I),
        "j": CGKeyCode(kVK_ANSI_J), "k": CGKeyCode(kVK_ANSI_K), "l": CGKeyCode(kVK_ANSI_L),
        "m": CGKeyCode(kVK_ANSI_M), "n": CGKeyCode(kVK_ANSI_N), "o": CGKeyCode(kVK_ANSI_O),
        "p": CGKeyCode(kVK_ANSI_P), "q": CGKeyCode(kVK_ANSI_Q), "r": CGKeyCode(kVK_ANSI_R),
        "s": CGKeyCode(kVK_ANSI_S), "t": CGKeyCode(kVK_ANSI_T), "u": CGKeyCode(kVK_ANSI_U),
        "v": CGKeyCode(kVK_ANSI_V), "w": CGKeyCode(kVK_ANSI_W), "x": CGKeyCode(kVK_ANSI_X),
        "y": CGKeyCode(kVK_ANSI_Y), "z": CGKeyCode(kVK_ANSI_Z),
        "0": CGKeyCode(kVK_ANSI_0), "1": CGKeyCode(kVK_ANSI_1), "2": CGKeyCode(kVK_ANSI_2),
        "3": CGKeyCode(kVK_ANSI_3), "4": CGKeyCode(kVK_ANSI_4), "5": CGKeyCode(kVK_ANSI_5),
        "6": CGKeyCode(kVK_ANSI_6), "7": CGKeyCode(kVK_ANSI_7), "8": CGKeyCode(kVK_ANSI_8),
        "9": CGKeyCode(kVK_ANSI_9),
        "return": CGKeyCode(kVK_Return), "enter": CGKeyCode(kVK_Return), "tab": CGKeyCode(kVK_Tab),
        "space": CGKeyCode(kVK_Space), "delete": CGKeyCode(kVK_Delete), "backspace": CGKeyCode(kVK_Delete),
        "escape": CGKeyCode(kVK_Escape), "esc": CGKeyCode(kVK_Escape),
        "up": CGKeyCode(kVK_UpArrow), "down": CGKeyCode(kVK_DownArrow),
        "left": CGKeyCode(kVK_LeftArrow), "right": CGKeyCode(kVK_RightArrow),
        "/": CGKeyCode(kVK_ANSI_Slash), "-": CGKeyCode(kVK_ANSI_Minus), "=": CGKeyCode(kVK_ANSI_Equal),
        "[": CGKeyCode(kVK_ANSI_LeftBracket), "]": CGKeyCode(kVK_ANSI_RightBracket),
        ",": CGKeyCode(kVK_ANSI_Comma), ".": CGKeyCode(kVK_ANSI_Period), ";": CGKeyCode(kVK_ANSI_Semicolon)
    ]
}
