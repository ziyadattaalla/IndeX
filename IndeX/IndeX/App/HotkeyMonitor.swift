
import AppKit
import Carbon.HIToolbox

@MainActor
final class HotkeyMonitor {
    static let shared = HotkeyMonitor()

    var onPushToTalkStart: (() -> Void)?
    var onPushToTalkEnd: (() -> Void)?
    var onDoubleTapCommandBar: (() -> Void)?
    var onEscapeAbort: (() -> Void)?
    var onStatusChange: ((_ hotkeyListening: Bool, _ accessibilityGranted: Bool) -> Void)?

    private static let rightOptionKeyCode: UInt16 = UInt16(kVK_RightOption) // 61
    private static let escapeKeyCode: UInt16 = UInt16(kVK_Escape) // 53

    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var trustPollTimer: Timer?
    private var lastKnownTrustState: Bool = AXIsProcessTrusted()

    private var isRightOptionPressed: Bool = false
    private var pressStartDate: Date = .distantPast
    private var lastQuickTapDate: Date = .distantPast

    private init() {}

    func start() {
        lastKnownTrustState = AXIsProcessTrusted()
        installMonitors()
        startTrustPollingIfNeeded()
        notifyStatus()
    }

    func stop() {
        trustPollTimer?.invalidate()
        trustPollTimer = nil
        removeMonitors()
        isRightOptionPressed = false
        notifyStatus()
    }

    private func notifyStatus() {
        let listening = (globalFlagsMonitor != nil || localFlagsMonitor != nil)
        onStatusChange?(listening, AXIsProcessTrusted())
    }

    private func installMonitors() {
        removeMonitors()

        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.processFlagsChanged(event)
            }
        }

        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.processFlagsChanged(event)
            return event
        }

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == Self.escapeKeyCode else { return }
            Task { @MainActor [weak self] in
                self?.onEscapeAbort?()
            }
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == Self.escapeKeyCode {
                self?.onEscapeAbort?()
                return nil
            }
            return event
        }
    }

    private func removeMonitors() {
        if let globalFlagsMonitor {
            NSEvent.removeMonitor(globalFlagsMonitor)
            self.globalFlagsMonitor = nil
        }
        if let localFlagsMonitor {
            NSEvent.removeMonitor(localFlagsMonitor)
            self.localFlagsMonitor = nil
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }

    private func startTrustPollingIfNeeded() {
        guard !lastKnownTrustState else {
            trustPollTimer?.invalidate()
            trustPollTimer = nil
            return
        }
        guard trustPollTimer == nil else { return }

        trustPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let isTrustedNow = AXIsProcessTrusted()
                if isTrustedNow && !self.lastKnownTrustState {
                    self.lastKnownTrustState = true
                    self.installMonitors()
                    self.trustPollTimer?.invalidate()
                    self.trustPollTimer = nil
                    self.notifyStatus()
                }
            }
        }
    }

    private func processFlagsChanged(_ event: NSEvent) {
        guard event.keyCode == Self.rightOptionKeyCode else { return }
        let optionFlagActive = event.modifierFlags.contains(.option)

        if optionFlagActive {
            guard !isRightOptionPressed else { return }
            isRightOptionPressed = true
            pressStartDate = Date()
            onPushToTalkStart?()
        } else {
            guard isRightOptionPressed else { return }
            isRightOptionPressed = false
            let holdDuration = Date().timeIntervalSince(pressStartDate)

            if holdDuration < 0.28 {
                let sinceLastTap = Date().timeIntervalSince(lastQuickTapDate)
                if sinceLastTap < 0.55 {
                    lastQuickTapDate = .distantPast
                    onDoubleTapCommandBar?()
                    return
                }
                lastQuickTapDate = Date()
            } else {
                lastQuickTapDate = .distantPast
            }

            onPushToTalkEnd?()
        }
    }
}
