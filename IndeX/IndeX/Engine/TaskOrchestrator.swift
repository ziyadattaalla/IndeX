
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class TaskOrchestrator {
    static let shared = TaskOrchestrator()
    private init() {}

    private var replyContinuation: CheckedContinuation<String?, Never>?

    func submitUserReply(_ reply: String?) {
        guard let cont = replyContinuation else { return }
        replyContinuation = nil
        cont.resume(returning: reply)
    }

    func cancelPendingReply() {
        submitUserReply(nil)
    }

    func askUserInHUD(
        question: String,
        isApproval: Bool,
        targetPID: pid_t?,
        state: AgentState,
        hudController: HUDPanelController
    ) async -> String? {
        hudController.showInteractiveQuestion(question, isApproval: isApproval)

        let answer: String? = await withCheckedContinuation { continuation in
            self.replyContinuation = continuation
        }

        hudController.endTextPromptMode()
        if let targetPID, let app = NSRunningApplication(processIdentifier: targetPID) {
            app.activate()
            try? await Task.sleep(for: .milliseconds(220))
        }
        hudController.show()
        return answer
    }

    func execute(
        goal: String,
        targetPID: pid_t?,
        initialContext: ScreenContext,
        state: AgentState,
        hudController: HUDPanelController
    ) async {
        defer {
            cancelPendingReply()
            BrainPlanner.shared.releaseTemporaryBuffers()
        }

        guard initialContext.isTrusted else {
            state.phase = .error("Enable IndeX in Privacy & Security -> Accessibility")
            hudController.hide(after: 2.5)
            return
        }

        do {
            state.phase = .thinking
            hudController.show()

            let skillHint = SkillCache.shared.relevantSkillHint(for: goal, activeWindow: initialContext.appName)
            var milestones = try await BrainPlanner.shared.compileMilestones(
                goal: goal,
                context: initialContext,
                skillHint: skillHint
            ) { status in
                state.phase = .loadingAI(status)
            }

            let lowerGoal = goal.lowercased()
            let explicitClipboard = lowerGoal.contains("clipboard") || lowerGoal.contains("what i copied") || lowerGoal.contains("copied text")
            let initialWorkingText: String? = !initialContext.selectedText.isEmpty
                ? initialContext.selectedText
                : (explicitClipboard && !initialContext.clipboardText.isEmpty ? initialContext.clipboardText : nil)

            TaskBlackboard.shared.startSession(
                goal: goal,
                targetAppName: initialContext.appName,
                targetAppPID: targetPID,
                milestones: milestones,
                initialSelectedText: initialWorkingText
            )

            var lastStatusMessage = "Done"
            var stayOpenLonger = false
            var idx = 0

            while idx < milestones.count {
                guard !Task.isCancelled else { return }

                let milestone = milestones[idx]
                let total = milestones.count
                TaskBlackboard.shared.updateMilestoneStatus(at: idx, status: .running)
                let prefix = total > 1 ? "(\(idx + 1)/\(total)) " : ""
                let currentCtx = (idx == 0) ? initialContext : await ScreenTagger.shared.captureCursorContext(skipSelectionProbe: true)

                switch milestone.kind {
                case .askUser:
                    guard let answer = await askUserInHUD(
                        question: milestone.instruction,
                        isApproval: false,
                        targetPID: targetPID,
                        state: state,
                        hudController: hudController
                    ), !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        state.phase = .stopped
                        hudController.hide(after: 1.0)
                        return
                    }

                    state.phase = .thinking
                    let combinedGoal = "\(goal) — User clarified: \(answer)"
                    let refreshedCtx = await ScreenTagger.shared.captureCursorContext(skipSelectionProbe: true)
                    milestones = try await BrainPlanner.shared.compileMilestones(
                        goal: combinedGoal,
                        context: refreshedCtx,
                        skillHint: skillHint
                    ) { status in
                        state.phase = .loadingAI(status)
                    }
                    idx = 0
                    continue

                case .writeNew:
                    let shape = milestone.writeShape ?? "paragraph"
                    state.phase = .acting("\(prefix)Writing \(shape)…")
                    let prose = try await BrainPlanner.shared.writeAndRefineNewProse(
                        topic: milestone.instruction,
                        shape: shape,
                        screenContext: currentCtx.screenText
                    ) { status in
                        state.phase = .loadingAI(status)
                    }
                    TaskBlackboard.shared.updateWorkingText(prose, fresh: true)

                    let hasFollowingCompose = milestones.dropFirst(idx + 1).contains { $0.kind == .composeOrReply }
                    if !hasFollowingCompose {
                        guard currentCtx.isSelectionEditable || currentCtx.elements.contains(where: { $0.isFocused && $0.isTextInput }) else {
                            state.phase = .error("Click inside a document or text box first")
                            hudController.hide(after: 2.2)
                            return
                        }

                        if let focused = currentCtx.elements.first(where: { $0.isFocused && $0.isTextInput }) {
                            _ = await MacHands.shared.moveCursor(to: focused.center)
                        }

                        if (shape == "title" || shape == "heading") && currentCtx.selectedText.count > 20 {
                            MacHands.shared.pressShortcut(key: "left", cmd: false, shift: false, opt: false)
                            try? await Task.sleep(for: .milliseconds(60))
                        }

                        state.phase = .acting("\(prefix)Inserting \(shape)…")
                        await pasteWithPreToggleFormatting(
                            prose,
                            bold: milestone.bold || shape == "title" || shape == "heading",
                            italic: milestone.italic,
                            underline: milestone.underline
                        )
                        if shape == "title" || shape == "heading" {
                            MacHands.shared.pressShortcut(key: "return", cmd: false, shift: false, opt: false)
                        }
                        lastStatusMessage = "Inserted \(shape)"
                    }
                    TaskBlackboard.shared.updateMilestoneStatus(at: idx, status: .completed(lastStatusMessage))

                case .transformText:
                    var source = TaskBlackboard.shared.currentSession?.artifacts.workingText ?? currentCtx.selectedText
                    if source.isEmpty {
                        if let answer = await askUserInHUD(
                            question: "No text is highlighted. Highlight text and type 'go', or type/paste text here:",
                            isApproval: false,
                            targetPID: targetPID,
                            state: state,
                            hudController: hudController
                        ), !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            if answer.lowercased() == "go" {
                                let recheck = await ScreenTagger.shared.captureCursorContext()
                                source = recheck.selectedText
                            } else {
                                source = answer
                            }
                        }
                    }
                    guard !source.isEmpty else {
                        state.phase = .error("No text provided")
                        hudController.hide(after: 1.8)
                        return
                    }

                    state.phase = .thinking
                    let plan = try await BrainPlanner.shared.runTextTransform(
                        instruction: milestone.instruction,
                        sourceText: source,
                        isEditable: currentCtx.isSelectionEditable
                    ) { status in
                        state.phase = .loadingAI(status)
                    }
                    if let output = plan.producedText {
                        TaskBlackboard.shared.updateWorkingText(output, fresh: true)
                    }

                    let hasFollowingCompose = milestones.dropFirst(idx + 1).contains { $0.kind == .composeOrReply }
                    if !hasFollowingCompose {
                        for action in plan.actions {
                            if case .rewriteSelection(let newText) = action {
                                state.phase = .acting("\(prefix)Updating text…")
                                if let focused = currentCtx.elements.first(where: { $0.isFocused }) {
                                    _ = await MacHands.shared.moveCursor(to: focused.center)
                                }
                                await MacHands.shared.replaceSelection(with: newText)
                                lastStatusMessage = "Updated text"
                            } else if case .copyAndShowResult(let resultText, let title) = action {
                                let pb = NSPasteboard.general
                                pb.clearContents()
                                pb.setString(resultText, forType: .string)
                                lastStatusMessage = title
                                stayOpenLonger = true
                            }
                        }
                    }
                    TaskBlackboard.shared.updateMilestoneStatus(at: idx, status: .completed(lastStatusMessage))

                case .composeOrReply:
                    let artifacts = TaskBlackboard.shared.currentSession?.artifacts
                    let prefilled = (artifacts?.producedFreshText == true) ? artifacts?.workingText : nil
                    lastStatusMessage = await handleComposeOrReply(
                        goal: milestone.instruction,
                        explicitRecipient: milestone.emailRecipient,
                        isReply: milestone.isReply,
                        initialContext: currentCtx,
                        prefilledBody: prefilled,
                        prefix: prefix,
                        state: state
                    )
                    TaskBlackboard.shared.updateMilestoneStatus(at: idx, status: .completed(lastStatusMessage))

                case .fileBatch:
                    let steps = milestone.fileSteps ?? []
                    guard !steps.isEmpty else {
                        TaskBlackboard.shared.updateMilestoneStatus(at: idx, status: .failed("No file actions"))
                        break
                    }

                    if steps.contains(where: { $0.action == .trash }) {
                        let summary = steps.map { "\($0.action.rawValue): \($0.name)" }.joined(separator: ", ")
                        let reply = await askUserInHUD(
                            question: "Confirm moving to Trash (\(summary))?",
                            isApproval: true,
                            targetPID: targetPID,
                            state: state,
                            hudController: hudController
                        )
                        if reply?.lowercased() != "approve" && reply?.lowercased() != "yes" {
                            state.phase = .stopped
                            hudController.hide(after: 1.0)
                            return
                        }
                    }

                    state.phase = .acting("\(prefix)Managing files…")
                    let outcome = await FileSystemController.shared.executeBatch(steps)
                    lastStatusMessage = outcome.message
                    TaskBlackboard.shared.recordFiles(outcome.createdFiles, lastFolder: outcome.lastFolder)
                    if !outcome.success {
                        TaskBlackboard.shared.updateMilestoneStatus(at: idx, status: .failed(outcome.message))
                        state.phase = .error(outcome.message)
                        hudController.hide(after: 2.2)
                        return
                    }
                    TaskBlackboard.shared.updateMilestoneStatus(at: idx, status: .completed(outcome.message))

                case .systemOp:
                    state.phase = .acting("\(prefix)Applying system setting…")
                    if let action = BrainPlanner.shared.resolveSystemAction(
                        actionName: milestone.systemActionName ?? "",
                        value: milestone.systemActionValue ?? ""
                    ) {
                        let outcome = await SystemController.shared.execute(action)
                        lastStatusMessage = outcome.message
                        TaskBlackboard.shared.updateMilestoneStatus(at: idx, status: .completed(outcome.message))
                    } else {
                        lastStatusMessage = "Unsupported system setting"
                        TaskBlackboard.shared.updateMilestoneStatus(at: idx, status: .failed(lastStatusMessage))
                    }

                case .webSearch:
                    let site = (milestone.searchSite ?? "google").lowercased()
                    let encoded = milestone.instruction.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? milestone.instruction
                    let urlString: String
                    switch site {
                    case "youtube": urlString = "https://www.youtube.com/results?search_query=\(encoded)"
                    case "github": urlString = "https://github.com/search?q=\(encoded)"
                    case "amazon": urlString = "https://www.amazon.com/s?k=\(encoded)"
                    default: urlString = "https://www.google.com/search?q=\(encoded)"
                    }
                    state.phase = .acting("\(prefix)Searching \(site.capitalized)…")
                    _ = MacHands.shared.openURL(urlString)
                    try? await Task.sleep(for: .milliseconds(900))
                    lastStatusMessage = "Opened \(site.capitalized) search"
                    TaskBlackboard.shared.updateMilestoneStatus(at: idx, status: .completed(lastStatusMessage))

                case .runSkill:
                    if let skillID = milestone.skillID, let skill = SkillCache.shared.skill(byID: skillID) {
                        let artifacts = TaskBlackboard.shared.currentSession?.artifacts
                        let overrideInput = milestone.overrideText ?? ((artifacts?.producedFreshText == true) ? artifacts?.workingText : nil)
                        lastStatusMessage = await SemanticSkillEngine.shared.replay(
                            skill: skill,
                            goal: milestone.instruction,
                            workingText: overrideInput,
                            targetPID: targetPID,
                            initialContext: currentCtx,
                            state: state,
                            hudController: hudController
                        )
                        TaskBlackboard.shared.updateMilestoneStatus(at: idx, status: .completed(lastStatusMessage))
                    }

                case .uiAction:
                    var working = TaskBlackboard.shared.currentSession?.artifacts.workingText
                    lastStatusMessage = await runVerifiedUILoop(
                        goal: milestone.instruction,
                        initialContext: currentCtx,
                        workingText: &working,
                        prefix: prefix,
                        state: state,
                        targetPID: targetPID,
                        hudController: hudController
                    )
                    if let working {
                        TaskBlackboard.shared.updateWorkingText(working, fresh: true)
                    }
                    TaskBlackboard.shared.updateMilestoneStatus(at: idx, status: .completed(lastStatusMessage))
                }

                idx += 1
            }

            guard !Task.isCancelled else { return }
            state.phase = .ready(command: lastStatusMessage)
            hudController.hide(after: stayOpenLonger ? 3.8 : 1.5)
        } catch {
            guard !Task.isCancelled else { return }
            state.phase = .error(error.localizedDescription)
            hudController.hide(after: 2.2)
        }
    }

    private func pasteWithPreToggleFormatting(_ text: String, bold: Bool, italic: Bool, underline: Bool) async {
        if bold {
            MacHands.shared.pressShortcut(key: "b", cmd: true, shift: false, opt: false)
            try? await Task.sleep(for: .milliseconds(50))
        }
        if italic {
            MacHands.shared.pressShortcut(key: "i", cmd: true, shift: false, opt: false)
            try? await Task.sleep(for: .milliseconds(50))
        }
        if underline {
            MacHands.shared.pressShortcut(key: "u", cmd: true, shift: false, opt: false)
            try? await Task.sleep(for: .milliseconds(50))
        }

        await MacHands.shared.pasteText(text, pressEnter: false, replaceExistingField: false)

        if underline {
            try? await Task.sleep(for: .milliseconds(50))
            MacHands.shared.pressShortcut(key: "u", cmd: true, shift: false, opt: false)
        }
        if italic {
            try? await Task.sleep(for: .milliseconds(50))
            MacHands.shared.pressShortcut(key: "i", cmd: true, shift: false, opt: false)
        }
        if bold {
            try? await Task.sleep(for: .milliseconds(50))
            MacHands.shared.pressShortcut(key: "b", cmd: true, shift: false, opt: false)
        }
    }

    private func handleComposeOrReply(
        goal: String,
        explicitRecipient: String?,
        isReply: Bool,
        initialContext: ScreenContext,
        prefilledBody: String?,
        prefix: String,
        state: AgentState
    ) async -> String {
        var ctx = initialContext

        let hasOpenEditor = ctx.elements.contains {
            let lower = $0.label.lowercased()
            return $0.isTextInput && !lower.contains("search") &&
                (lower.contains("subject") || lower.contains("message body") || (lower == "to" || lower.contains("to recipients")))
        }

        if !hasOpenEditor {
            let buttonKeywords = isReply
                ? ["reply all", "reply", "respond"]
                : ["compose", "new message", "new email", "create a new message"]

            var triggeredOpen = false

            if let triggerBtn = ctx.elements.first(where: { el in
                let l = el.label.lowercased()
                return !el.isTextInput && !l.contains("tab") && !l.contains("window") &&
                    buttonKeywords.contains(where: { l == $0 || l.hasPrefix("\($0) ") || l.contains($0) })
            }) {
                state.phase = .acting("\(prefix)Opening \(triggerBtn.label)…")
                _ = await MacHands.shared.click(at: triggerBtn.center)
                triggeredOpen = true
            } else if let ocrPoint = await ScreenTagger.shared.findTextLocationViaOCR(matching: isReply ? ["Reply"] : ["Compose", "New Message"]) {
                state.phase = .acting("\(prefix)Clicking \(isReply ? "Reply" : "Compose")…")
                _ = await MacHands.shared.click(at: ocrPoint)
                triggeredOpen = true
            } else {
                let menuQuery = isReply ? "reply" : "new message"
                if let menuPath = LiveMenuIndex.shared.matchCommand(for: menuQuery) {
                    state.phase = .acting("\(prefix)Opening \(menuPath.last ?? menuQuery)…")
                    if case .success = SkillCache.shared.triggerMenuBarPath(menuPath) {
                        triggeredOpen = true
                    }
                }
            }

            if triggeredOpen {
                for _ in 0..<8 {
                    try? await Task.sleep(for: .milliseconds(300))
                    let refreshed = await ScreenTagger.shared.captureCursorContext(skipSelectionProbe: true)
                    let editorReady = refreshed.elements.contains {
                        let l = $0.label.lowercased()
                        return $0.isTextInput && !l.contains("search") &&
                            ($0.isLargeBody || l.contains("subject") || l.contains("message body") || l.contains("to"))
                    }
                    if editorReady {
                        ctx = refreshed
                        break
                    }
                }
            }
        }

        let toField = ctx.elements.first(where: {
            $0.isTextInput && ($0.label.lowercased() == "to" || $0.label.lowercased().contains("to recipients") || $0.label.lowercased().contains("recipient"))
        })
        let subjectField = ctx.elements.first(where: {
            $0.isTextInput && $0.label.lowercased().contains("subject")
        })
        let bodyField = ctx.elements.first(where: {
            $0.isTextInput && ($0.label.lowercased().contains("message body") || $0.label.lowercased() == "body" || $0.isLargeBody)
        }) ?? ctx.elements.last(where: {
            $0.isTextInput && !$0.label.lowercased().contains("search") && $0.id != toField?.id && $0.id != subjectField?.id
        })
        let sendButton = ctx.elements.first(where: {
            !$0.isTextInput && ($0.label.lowercased() == "send" || $0.label.lowercased().hasPrefix("send "))
        })

        guard let bodyField else {
            return "Could not find compose editor"
        }

        state.phase = .thinking
        guard let draft = try? await BrainPlanner.shared.draftEmailFields(
            goal: goal,
            explicitRecipient: explicitRecipient,
            isReply: isReply,
            needsRecipient: toField != nil,
            needsSubject: subjectField != nil && !isReply,
            screenText: ctx.screenText,
            selectedText: ctx.selectedText,
            prefilledBody: prefilledBody,
            onProgress: { status in state.phase = .loadingAI(status) }
        ) else {
            return "Could not draft email"
        }

        if let toField, let recipient = draft.recipient, !recipient.isEmpty {
            state.phase = .acting("\(prefix)Setting recipient…")
            if !toField.isFocused {
                _ = await MacHands.shared.click(at: toField.center)
                try? await Task.sleep(for: .milliseconds(160))
            } else {
                _ = await MacHands.shared.moveCursor(to: toField.center)
            }
            await MacHands.shared.pasteText(recipient, pressEnter: true, replaceExistingField: false)
            try? await Task.sleep(for: .milliseconds(250))
        }

        if let subjectField, let subject = draft.subject, !subject.isEmpty {
            state.phase = .acting("\(prefix)Setting subject…")
            if !subjectField.isFocused {
                _ = await MacHands.shared.click(at: subjectField.center)
                try? await Task.sleep(for: .milliseconds(160))
            } else {
                _ = await MacHands.shared.moveCursor(to: subjectField.center)
            }
            await MacHands.shared.pasteText(subject, pressEnter: false, replaceExistingField: true)
            try? await Task.sleep(for: .milliseconds(200))
        }

        state.phase = .acting("\(prefix)Writing email…")
        if !bodyField.isFocused {
            _ = await MacHands.shared.click(at: bodyField.center)
            try? await Task.sleep(for: .milliseconds(180))
        } else {
            _ = await MacHands.shared.moveCursor(to: bodyField.center)
        }
        await MacHands.shared.pasteText(draft.body, pressEnter: false, replaceExistingField: false)

        if let sendButton {
            state.phase = .acting("\(prefix)Ready at Send")
            _ = await MacHands.shared.moveCursor(to: sendButton.center)
        }

        return "Draft ready"
    }

    private func runVerifiedUILoop(
        goal: String,
        initialContext: ScreenContext,
        workingText: inout String?,
        prefix: String,
        state: AgentState,
        targetPID: pid_t?,
        hudController: HUDPanelController
    ) async -> String {
        var completedTrace: [String] = []
        var clickedElementKeys: Set<String> = []
        var typedFieldIDs: Set<Int> = []
        var previousControlKeys: Set<String> = Set(initialContext.elements.map { "\($0.role):\($0.label)" })
        var newlyAppearedDescriptions: [String] = []
        var lastFingerprint = ""
        var finalSummary = "Done"

        for stepIndex in 1...4 {
            guard !Task.isCancelled else { return "Stopped" }
            let context = (stepIndex == 1) ? initialContext : await ScreenTagger.shared.captureCursorContext(skipSelectionProbe: true)

            if stepIndex > 1 {
                if context.treeFingerprint == lastFingerprint {
                    return finalSummary
                }

                let currentKeys = Set(context.elements.map { "\($0.role):\($0.label)" })
                let added = context.elements
                    .filter { !previousControlKeys.contains("\($0.role):\($0.label)") }
                    .prefix(15)
                    .map { "[\($0.id)] \($0.role): \($0.label)" }
                newlyAppearedDescriptions = Array(added)
                previousControlKeys = currentKeys
            }
            lastFingerprint = context.treeFingerprint

            state.phase = .thinking
            do {
                let plan = try await BrainPlanner.shared.planUIStep(
                    goal: goal,
                    context: context,
                    workingText: workingText,
                    newlyAppearedControls: newlyAppearedDescriptions,
                    history: completedTrace,
                    stuckWarning: nil
                ) { status in
                    state.phase = .loadingAI(status)
                }

                if plan.actions.isEmpty && stepIndex == 1 {
                    let lower = goal.lowercased()
                    if lower.hasPrefix("click ") || lower.hasPrefix("press ") || lower.hasPrefix("tap ") {
                        let targetDesc = String(goal.split(separator: " ", maxSplits: 1).dropFirst().joined(separator: " "))
                        if !targetDesc.isEmpty, let ocrPt = await ScreenTagger.shared.findTextLocationViaOCR(matching: [targetDesc]) {
                            state.phase = .acting("\(prefix)Clicking \(targetDesc)…")
                            _ = await MacHands.shared.click(at: ocrPt)
                            return "Clicked \(targetDesc)"
                        }
                    }
                    return plan.summary
                }

                finalSummary = plan.summary
                var tookMutatingAction = false
                var openedIntermediateUI = false
                var executedTerminalStep = false

                for action in plan.actions {
                    guard !Task.isCancelled else { return "Stopped" }

                    switch action {
                    case .replaySkill(let skillID, let overrideText):
                        if let skill = SkillCache.shared.skill(byID: skillID) {
                            return await SemanticSkillEngine.shared.replay(
                                skill: skill,
                                goal: goal,
                                workingText: overrideText ?? workingText,
                                targetPID: targetPID,
                                initialContext: context,
                                state: state,
                                hudController: hudController
                            )
                        }

                    case .triggerMenuPath(let path):
                        state.phase = .acting("\(prefix)\(plan.summary)")
                        switch SkillCache.shared.triggerMenuBarPath(path) {
                        case .success:
                            try? await Task.sleep(for: .milliseconds(380))
                            let afterMenu = await ScreenTagger.shared.captureCursorContext(skipSelectionProbe: true)
                            if afterMenu.treeFingerprint != context.treeFingerprint {
                                completedTrace.append("menu opened dialog: \(path.joined(separator: "->"))")
                                tookMutatingAction = true
                                openedIntermediateUI = true
                            } else {
                                return plan.summary
                            }
                        case .failure(let err):
                            return err.localizedDescription
                        }

                    case .openApp(let name):
                        state.phase = .acting("\(prefix)Opening \(name)…")
                        if await MacHands.shared.openApp(named: name) {
                            try? await Task.sleep(for: .milliseconds(750))
                            completedTrace.append("opened \(name)")
                            tookMutatingAction = true
                            openedIntermediateUI = true
                        }

                    case .openURL(let url):
                        state.phase = .acting("\(prefix)Opening URL…")
                        if MacHands.shared.openURL(url) {
                            try? await Task.sleep(for: .milliseconds(900))
                            completedTrace.append("opened \(url)")
                            tookMutatingAction = true
                            openedIntermediateUI = true
                        }

                    case .clickTag(let id):
                        if let target = context.elements.first(where: { $0.id == id }) {
                            let lower = target.label.lowercased()
                            if ["save", "delete", "close", "send", "remove"].contains(lower) || lower.hasPrefix("send ") {
                                _ = await MacHands.shared.moveCursor(to: target.center)
                                return "Ready at \(target.label)"
                            }
                            let key = "\(target.role)_\(Int(target.center.x / 10))_\(Int(target.center.y / 10))_\(lower)"
                            if clickedElementKeys.contains(key) { continue }
                            clickedElementKeys.insert(key)

                            state.phase = .acting("\(prefix)Clicking \(target.label)…")
                            let clickPt = target.isComboBox
                                ? CGPoint(x: target.frame.minX + target.frame.width * 0.35, y: target.frame.midY)
                                : target.center
                            if await MacHands.shared.click(at: clickPt) {
                                try? await Task.sleep(for: .milliseconds(420))
                                completedTrace.append("clicked [\(target.id)] \(target.label)")
                                tookMutatingAction = true

                                if target.isComboBox || target.isTextInput || target.role == "Tab" || target.role == "TabButton" || target.role == "MenuButton" || target.role == "PopUpButton" {
                                    openedIntermediateUI = true
                                } else if lower == "ok" || lower == "apply" || lower == "done" || lower == "insert" {
                                    executedTerminalStep = true
                                }
                            }
                        }

                    case .hoverTag(let id):
                        if let target = context.elements.first(where: { $0.id == id }) {
                            state.phase = .acting("\(prefix)Ready at \(target.label)")
                            _ = await MacHands.shared.moveCursor(to: target.center)
                            return "Ready at \(target.label)"
                        }

                    case .scroll(let lines):
                        state.phase = .acting("\(prefix)Scrolling…")
                        await MacHands.shared.scroll(lines: lines)
                        return plan.summary

                    case .focusAndType(let fieldID, let text, let pressEnter, let replaceExisting):
                        if let fieldID, typedFieldIDs.contains(fieldID) { continue }
                        let targetEl = fieldID.flatMap { id in context.elements.first(where: { $0.id == id }) }
                        guard !text.isEmpty, await focusTextTarget(fieldID: fieldID, in: context) else { continue }
                        if let fieldID { typedFieldIDs.insert(fieldID) }
                        state.phase = .acting("\(prefix)Entering \(text)…")
                        await MacHands.shared.smartEnterText(
                            text,
                            pressEnter: pressEnter,
                            replaceExistingField: replaceExisting,
                            preferKeystrokes: targetEl?.isComboBox == true
                        )
                        completedTrace.append("typed \"\(text)\" into field \(fieldID ?? -1)")
                        tookMutatingAction = true
                        if pressEnter { executedTerminalStep = true }

                    case .composeAndType(let fieldID, let text, let pressEnter):
                        if let fieldID, typedFieldIDs.contains(fieldID) { continue }
                        guard !text.isEmpty, await focusTextTarget(fieldID: fieldID, in: context) else { continue }
                        if let fieldID { typedFieldIDs.insert(fieldID) }
                        state.phase = .acting("\(prefix)Writing…")
                        await MacHands.shared.pasteText(text, pressEnter: pressEnter, replaceExistingField: false)
                        return plan.summary

                    case .rewriteSelection(let newText):
                        state.phase = .acting("\(prefix)Updating selection…")
                        await MacHands.shared.replaceSelection(with: newText)
                        return plan.summary

                    case .copyAndShowResult(let resultText, let title):
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(resultText, forType: .string)
                        return title

                    case .shortcut(let key, let cmd, let shift, let opt):
                        state.phase = .acting("\(prefix)Shortcut…")
                        _ = MacHands.shared.pressShortcut(key: key, cmd: cmd, shift: shift, opt: opt)
                        try? await Task.sleep(for: .milliseconds(200))
                        return plan.summary
                    }
                }

                if !tookMutatingAction || executedTerminalStep || (plan.isComplete && !openedIntermediateUI) {
                    return finalSummary
                }

                try? await Task.sleep(for: .milliseconds(350))
            } catch {
                return error.localizedDescription
            }
        }
        return finalSummary
    }

    private func focusTextTarget(fieldID: Int?, in context: ScreenContext) async -> Bool {
        if let fieldID, let target = context.elements.first(where: { $0.id == fieldID }) {
            if target.isFocused {
                _ = await MacHands.shared.moveCursor(to: target.center)
                return true
            }
            let clickPoint = target.isComboBox
                ? CGPoint(x: target.frame.minX + target.frame.width * 0.35, y: target.frame.midY)
                : target.center
            _ = await MacHands.shared.click(at: clickPoint)
            try? await Task.sleep(for: .milliseconds(180))
            return true
        }
        if context.elements.contains(where: { $0.isFocused && $0.isTextInput }) {
            return true
        }
        let liveContext = await ScreenTagger.shared.captureCursorContext(skipSelectionProbe: true)
        if liveContext.elements.contains(where: { $0.isFocused && $0.isTextInput }) {
            return true
        }
        let candidates = liveContext.elements.filter {
            $0.isTextInput && !$0.label.localizedCaseInsensitiveContains("search")
        }
        if let best = candidates.last {
            _ = await MacHands.shared.click(at: best.center)
            try? await Task.sleep(for: .milliseconds(200))
            return true
        }
        return false
    }
}
