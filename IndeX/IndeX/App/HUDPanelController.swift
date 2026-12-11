import AppKit
import SwiftUI

@MainActor
final class HUDPanelController {
    private let panel: NonActivatingPanel
    private let state: AgentState
    private var dismissWorkItem: DispatchWorkItem?
    private var hideCompletionWorkItem: DispatchWorkItem?

    var onTextCommandSubmit: ((String) -> Void)?
    var onTextCommandCancel: (() -> Void)?

    private static let panelWidth: CGFloat = 500
    private static let panelHeight: CGFloat = 240

    init(state: AgentState) {
        self.state = state

        let fixedRect = NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.panelHeight)
        let panel = NonActivatingPanel(
            contentRect: fixedRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true

        self.panel = panel

        let rootView = FloatingHUDView(
            state: state,
            onSubmitPrompt: { [weak self] text in self?.onTextCommandSubmit?(text) },
            onCancelPrompt: { [weak self] in self?.onTextCommandCancel?() }
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = fixedRect
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView
    }

    func show() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        hideCompletionWorkItem?.cancel()
        hideCompletionWorkItem = nil

        state.isTextPromptOpen = false
        state.isAwaitingUserReply = false
        state.hudQuestion = nil
        state.isApprovalPrompt = false
        panel.allowKeyFocus = false
        panel.ignoresMouseEvents = true

        syncScreenMetricsAndOrigin()

        if !panel.isVisible {
            state.isExpanded = false
            panel.orderFrontRegardless()
        }

        DispatchQueue.main.async { [weak self] in
            self?.state.isExpanded = true
        }
    }

    func showTextPrompt() {
        openInteractiveMode(question: nil, isApproval: false)
    }

    func showInteractiveQuestion(_ question: String, isApproval: Bool) {
        openInteractiveMode(question: question, isApproval: isApproval)
    }

    private func openInteractiveMode(question: String?, isApproval: Bool) {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        hideCompletionWorkItem?.cancel()
        hideCompletionWorkItem = nil

        syncScreenMetricsAndOrigin()
        state.textPromptInput = ""
        state.hudQuestion = question
        state.isApprovalPrompt = isApproval
        state.isAwaitingUserReply = (question != nil)
        state.isTextPromptOpen = true
        state.phase = question.map { .askingUser($0) } ?? .typingCommand

        panel.allowKeyFocus = true
        panel.ignoresMouseEvents = false

        if !panel.isVisible {
            state.isExpanded = false
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)

        DispatchQueue.main.async { [weak self] in
            self?.state.isExpanded = true
        }
    }

    func endTextPromptMode() {
        state.isTextPromptOpen = false
        state.isAwaitingUserReply = false
        state.hudQuestion = nil
        state.isApprovalPrompt = false
        panel.allowKeyFocus = false
        panel.ignoresMouseEvents = true
        panel.resignKey()
    }

    func hide(after delay: TimeInterval = 0) {
        dismissWorkItem?.cancel()
        hideCompletionWorkItem?.cancel()

        let collapseWork = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.endTextPromptMode()
            self.state.isExpanded = false

            let orderOutWork = DispatchWorkItem { [weak self] in
                guard let self, !self.state.isExpanded else { return }
                self.panel.orderOut(nil)
                self.state.phase = .idle
                self.state.liveTranscript = ""
            }
            self.hideCompletionWorkItem = orderOutWork
            // Match 0.48s spring collapse so window never orders out mid-animation
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.50, execute: orderOutWork)
        }

        dismissWorkItem = collapseWork
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: collapseWork)
        } else {
            collapseWork.perform()
        }
    }

    private func syncScreenMetricsAndOrigin() {
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return }

        if let leftArea = screen.auxiliaryTopLeftArea,
           let rightArea = screen.auxiliaryTopRightArea,
           leftArea.width > 0,
           rightArea.width > 0 {
            state.hasNotch = true
            let detectedWidth = rightArea.minX - leftArea.maxX
            state.notchWidth = detectedWidth > 0 ? detectedWidth : 185
            let detectedHeight = screen.frame.maxY - screen.visibleFrame.maxY
            state.notchHeight = detectedHeight > 0 ? detectedHeight : 32
        } else {
            state.hasNotch = false
            state.notchWidth = 185
            state.notchHeight = 0
        }

        let targetOrigin = NSPoint(
            x: round(screen.frame.midX - (Self.panelWidth / 2)),
            y: round(screen.frame.maxY - Self.panelHeight)
        )

        if panel.frame.origin != targetOrigin {
            panel.setFrameOrigin(targetOrigin)
        }
    }
}

private final class NonActivatingPanel: NSPanel {
    var allowKeyFocus: Bool = false
    override var canBecomeKey: Bool { allowKeyFocus }
    override var canBecomeMain: Bool { false }
}
