
import AppKit
import ApplicationServices
import SwiftUI

@main
struct IndeXApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("IndeX", systemImage: "hand.point.up.fill") {
            MenuBarContentView(
                state: appDelegate.coordinator.state,
                permissionManager: appDelegate.coordinator.permissionManager,
                onRetryHotkey: { HotkeyMonitor.shared.start() },
                onOpenCommandBar: { appDelegate.coordinator.openTextCommandBar() },
                onStartTeaching: { goal in appDelegate.coordinator.startTeachingSkill(goal: goal) },
                onFinishTeaching: { appDelegate.coordinator.finishTeachingSkill() }
            )
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let coordinator = AppCoordinator()

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let ownID = Bundle.main.bundleIdentifier {
            let currentPID = ProcessInfo.processInfo.processIdentifier
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: ownID) where app.processIdentifier != currentPID {
                app.forceTerminate()
            }
        }

        NSApp.setActivationPolicy(.accessory)
        HotkeyMonitor.shared.start()
        coordinator.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        HotkeyMonitor.shared.stop()
        BrainPlanner.shared.unload()
        VisionEyes.shared.unload()
    }
}

@MainActor
final class AppCoordinator {
    let state = AgentState()
    let permissionManager: PermissionManager
    let speechTranscriber: SpeechTranscriber
    let hudController: HUDPanelController

    private var activeTask: Task<Void, Never>?
    private var promptTargetPID: pid_t?

    init() {
        self.permissionManager = PermissionManager(state: state)
        self.speechTranscriber = SpeechTranscriber(state: state)
        self.hudController = HUDPanelController(state: state)
        bindHotkeyAndHUD()
    }

    func start() {
        Task {
            await permissionManager.requestAllPermissions()
            HotkeyMonitor.shared.start()
        }
    }

    func openTextCommandBar() {
        activeTask?.cancel()
        TaskOrchestrator.shared.cancelPendingReply()
        _ = speechTranscriber.stopListeningAsyncCleanup()
        let ownID = Bundle.main.bundleIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier != ownID {
            promptTargetPID = front.processIdentifier
        }
        NSApp.hide(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.hudController.showTextPrompt()
        }
    }

    func startTeachingSkill(goal: String) {
        activeTask?.cancel()
        TaskOrchestrator.shared.cancelPendingReply()
        NSApp.hide(nil)

        let started = DemonstrationRecorder.shared.startRecording(goal: goal, appName: "") { [weak self] count in
            guard let self else { return }
            self.state.recordedStepsCount = count
            self.state.phase = .recording("Recording \"\(goal)\" (\(count) steps) — Tap Right ⌥ to save")
        }

        guard started else {
            state.phase = .error("Grant Accessibility permission to record skills")
            hudController.show()
            hudController.hide(after: 2.2)
            return
        }

        state.isRecordingSkill = true
        state.recordingGoal = goal
        state.recordedStepsCount = 0
        state.phase = .recording("Recording \"\(goal)\" (0 steps) — Tap Right ⌥ to save")
        hudController.show()
    }

    func finishTeachingSkill() {
        guard state.isRecordingSkill else { return }
        let saved = DemonstrationRecorder.shared.finishAndSave()
        state.isRecordingSkill = false
        state.recordingGoal = ""
        state.recordedStepsCount = 0

        if let saved {
            state.phase = .thinking
            hudController.show()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.state.phase = .acting("Learning \"\(saved.title)\"…")
                await SemanticSkillEngine.shared.compileAndEnhance(skillID: saved.id)
                self.state.phase = .ready(command: "Learned under \(saved.appSection): \"\(saved.title)\"")
                self.hudController.hide(after: 2.0)
            }
        } else {
            state.phase = .error("No steps recorded")
            hudController.hide(after: 1.6)
        }
    }

    private func bindHotkeyAndHUD() {
        HotkeyMonitor.shared.onStatusChange = { [weak self] hotkeyListening, accessibilityGranted in
            guard let self else { return }
            self.state.hotkeyListening = hotkeyListening
            self.state.accessibilityGranted = accessibilityGranted
        }

        HotkeyMonitor.shared.onEscapeAbort = { [weak self] in
            guard let self else { return }
            if self.state.isAwaitingUserReply {
                TaskOrchestrator.shared.cancelPendingReply()
                self.cancelTextPrompt()
                return
            }
            if self.state.isTextPromptOpen {
                self.cancelTextPrompt()
                return
            }
            guard let task = self.activeTask else { return }
            task.cancel()
            self.activeTask = nil
            self.state.phase = .stopped
            self.hudController.show()
            self.hudController.hide(after: 1.1)
        }

        HotkeyMonitor.shared.onDoubleTapCommandBar = { [weak self] in
            guard let self, !self.state.isRecordingSkill, !self.state.isAwaitingUserReply else { return }
            self.openTextCommandBar()
        }

        hudController.onTextCommandSubmit = { [weak self] typedCommand in
            guard let self else { return }
            if self.state.isAwaitingUserReply {
                TaskOrchestrator.shared.submitUserReply(typedCommand)
            } else {
                self.submitTextPrompt(typedCommand)
            }
        }

        hudController.onTextCommandCancel = { [weak self] in
            guard let self else { return }
            if self.state.isAwaitingUserReply {
                TaskOrchestrator.shared.cancelPendingReply()
            } else {
                self.cancelTextPrompt()
            }
        }

        HotkeyMonitor.shared.onPushToTalkStart = { [weak self] in
            guard let self else { return }
            if self.state.isRecordingSkill {
                self.finishTeachingSkill()
                return
            }

            if self.state.isAwaitingUserReply {
                self.hudController.show()
                self.state.isAwaitingUserReply = true
                if self.speechTranscriber.startListening() {
                    self.state.phase = .listening
                }
                return
            }

            if self.state.isTextPromptOpen {
                self.cancelTextPrompt()
            }

            self.activeTask?.cancel()
            let ownID = Bundle.main.bundleIdentifier
            if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier != ownID {
                self.promptTargetPID = front.processIdentifier
            }
            if self.speechTranscriber.startListening() {
                self.state.phase = .listening
            }
            self.hudController.show()
        }

        HotkeyMonitor.shared.onPushToTalkEnd = { [weak self] in
            guard let self else { return }
            guard !self.state.isRecordingSkill else { return }

            if self.state.isAwaitingUserReply {
                self.state.isAwaitingUserReply = false
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let reply = await self.speechTranscriber.stopListening()
                    TaskOrchestrator.shared.submitUserReply(reply.isEmpty ? nil : reply)
                }
                return
            }

            guard !self.state.isTextPromptOpen else { return }

            let savedPID = self.promptTargetPID
            self.activeTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let command = await self.speechTranscriber.stopListening()
                guard !command.isEmpty else {
                    if case .error = self.state.phase {
                        self.hudController.hide(after: 2.0)
                    } else {
                        self.state.phase = .idle
                        self.hudController.hide(after: 0)
                    }
                    self.activeTask = nil
                    return
                }

                try? await Task.sleep(for: .milliseconds(70))
                let initialContext = await ScreenTagger.shared.captureCursorContext()
                await TaskOrchestrator.shared.execute(
                    goal: command,
                    targetPID: savedPID,
                    initialContext: initialContext,
                    state: self.state,
                    hudController: self.hudController
                )
                self.activeTask = nil
            }
        }
    }

    private func submitTextPrompt(_ command: String) {
        hudController.endTextPromptMode()
        let savedPID = promptTargetPID

        activeTask?.cancel()
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if let savedPID, let app = NSRunningApplication(processIdentifier: savedPID) {
                app.activate()
                try? await Task.sleep(for: .milliseconds(220))
            }
            let initialContext = await ScreenTagger.shared.captureCursorContext()
            await TaskOrchestrator.shared.execute(
                goal: command,
                targetPID: savedPID,
                initialContext: initialContext,
                state: self.state,
                hudController: self.hudController
            )
            self.activeTask = nil
        }
    }

    private func cancelTextPrompt() {
        hudController.hide(after: 0)
        if let savedPID = promptTargetPID, let app = NSRunningApplication(processIdentifier: savedPID) {
            app.activate()
        }
    }
}
