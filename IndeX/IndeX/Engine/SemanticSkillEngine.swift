import AppKit
import ApplicationServices
import Foundation

@MainActor
final class SemanticSkillEngine {
    static let shared = SemanticSkillEngine()
    private init() {}

    /// Enriches a freshly saved skill once using the 4B model: generates natural aliases,
    /// detects dynamic parameter slots ({{query}}, {{text}}), detects whether selection is required,
    /// and summarizes each step's intent cleanly.
    func compileAndEnhance(skillID: String) async {
        guard var skill = SkillCache.shared.skill(byID: skillID), !skill.recordedSteps.isEmpty else { return }

        let stepsListing = skill.recordedSteps.enumerated().map { idx, step in
            let appTag = step.appName.map { "[\($0)] " } ?? ""
            let parentTag = step.parentContext.map { " inside \"\($0)\"" } ?? ""
            return "\(idx): \(appTag)\(step.humanDescription)\(parentTag)"
        }.joined(separator: "\n")

        let compilerInstructions = """
        Analyze a user-recorded macOS workflow and turn it into a smart reusable playbook. Output ONLY valid JSON:
        {
          "intent_summary": "1-sentence summary of what this workflow accomplishes",
          "requires_selection": false,
          "aliases": ["natural phrase 1", "natural phrase 2", "natural phrase 3"],
          "parameters": [{"slot": "query", "default_value": "...", "step_index": 2}],
          "step_intents": ["Step 0 intent", "Step 1 intent"]
        }
        Rules:
        - "requires_selection": true ONLY if the workflow formats/copies/modifies already-highlighted text.
        - "parameters": extract any typed text steps (kind: Type "...") into meaningful parameter slots like "query", "filename", "recipient", or "message". If no typed text, return [].
        - "aliases": 3 to 5 alternative natural ways a user might ask for this workflow.
        """

        let prompt = """
        Workflow Name: \(skill.title)
        Primary App: \(skill.appSection)
        Recorded Steps:
        \(stepsListing)
        """

        if let json = try? await BrainPlanner.shared.runLightweightJSON(system: compilerInstructions, prompt: prompt, maxTokens: 380) {
            if let summary = json["intent_summary"] as? String, !summary.isEmpty {
                skill.intentSummary = summary
            }
            if let reqSel = json["requires_selection"] as? Bool {
                skill.requiresSelection = reqSel
            }
            if let aliases = json["aliases"] as? [String], !aliases.isEmpty {
                skill.aliases = aliases.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            }
            if let rawParams = json["parameters"] as? [[String: Any]] {
                let parsedParams: [SkillParameter] = rawParams.compactMap { item in
                    guard let slot = item["slot"] as? String,
                          let stepIdx = (item["step_index"] as? NSNumber)?.intValue,
                          skill.recordedSteps.indices.contains(stepIdx) else { return nil }
                    let defVal = (item["default_value"] as? String) ?? (skill.recordedSteps[stepIdx].text ?? "")
                    return SkillParameter(slot: slot, defaultValue: defVal, stepIndex: stepIdx)
                }
                if !parsedParams.isEmpty {
                    skill.parameters = parsedParams
                }
            }
            if let intents = json["step_intents"] as? [String] {
                for (idx, intent) in intents.enumerated() where skill.recordedSteps.indices.contains(idx) && !intent.isEmpty {
                    skill.recordedSteps[idx].intentHint = intent
                }
            }
            SkillCache.shared.updateSkill(skill)
        }
    }

    /// Adaptive, verified, parameterized replay with 4-tier target lookup, hover-guard on final confirmation buttons,
    /// and seamless multi-app switching.
    func replay(
        skill: IndeXSkill,
        goal: String,
        workingText: String?,
        targetPID: pid_t?,
        initialContext: ScreenContext,
        state: AgentState,
        hudController: HUDPanelController
    ) async -> String {
        var currentCtx = initialContext

        // 1. Precondition check: if workflow expects selected text and nothing is selected, prompt cleanly instead of ruining the doc
        if skill.requiresSelection == true && currentCtx.selectedText.isEmpty && (workingText?.isEmpty ?? true) {
            let reply = await TaskOrchestrator.shared.askUserInHUD(
                question: "\"\(skill.title)\" needs selected text. Highlight it and press Enter (or type 'skip' to run anyway):",
                isApproval: true,
                targetPID: targetPID,
                state: state,
                hudController: hudController
            )
            guard let reply else { return "Cancelled" }
            if reply.lowercased() != "skip" {
                currentCtx = await ScreenTagger.shared.captureCursorContext()
            }
        }

        // 2. Resolve dynamic parameters (from workingText or spoken goal)
        let resolvedParams = await extractParameterOverrides(for: skill, goal: goal, workingText: workingText)

        var lastActivatedApp = ""
        let total = skill.recordedSteps.count

        for (stepIdx, step) in skill.recordedSteps.enumerated() {
            guard !Task.isCancelled else { return "Stopped" }

            let stepPrefix = "(\(stepIdx + 1)/\(total)) "
            let targetApp = (step.appName?.isEmpty == false ? step.appName! : skill.appSection)
            if !targetApp.isEmpty, targetApp != "General", targetApp != lastActivatedApp {
                state.phase = .acting("\(stepPrefix)Switching to \(targetApp)…")
                _ = await MacHands.shared.openApp(named: targetApp)
                try? await Task.sleep(for: .milliseconds(280))
                lastActivatedApp = targetApp
            }

            switch step.kind {
            case .menuPath:
                if let path = step.menuPath, path.count >= 2 {
                    state.phase = .acting("\(stepPrefix)\(step.intentHint ?? path.last ?? "Menu")…")
                    let res = SkillCache.shared.triggerMenuBarPath(path)
                    if case .failure(let err) = res {
                        return err.localizedDescription
                    }
                    try? await Task.sleep(for: .milliseconds(320))
                }

            case .clickElement:
                let hadSelection = !currentCtx.selectedText.isEmpty || (workingText != nil)
                if hadSelection && step.isCanvasClick == true {
                    continue
                }

                // Safety hover-guard if clicking an irreversible confirmation button as a final step
                let lowerLabel = (step.label ?? "").lowercased()
                let isIrreversible = ["send", "delete", "remove", "publish", "purchase", "submit"].contains(lowerLabel)
                if isIrreversible && stepIdx == total - 1 {
                    if let targetPt = await resolveTargetPoint(for: step) {
                        state.phase = .acting("\(stepPrefix)Ready at \(step.label ?? "button")")
                        _ = await MacHands.shared.moveCursor(to: targetPt)
                        let approval = await TaskOrchestrator.shared.askUserInHUD(
                            question: "Click \"\(step.label ?? "Confirm")\"?",
                            isApproval: true,
                            targetPID: targetPID,
                            state: state,
                            hudController: hudController
                        )
                        if approval?.lowercased() == "approve" || approval?.lowercased() == "yes" {
                            _ = await MacHands.shared.click(at: targetPt)
                        } else {
                            return "Hovered at \(step.label ?? "target")"
                        }
                    }
                    continue
                }

                state.phase = .acting("\(stepPrefix)\(step.intentHint ?? step.humanDescription)…")
                if let point = await resolveTargetPoint(for: step) {
                    _ = await MacHands.shared.click(at: point)
                    try? await Task.sleep(for: .milliseconds(320))
                } else {
                    return "Could not find \"\(step.label ?? "control")\" on screen"
                }

            case .shortcut:
                if let key = step.key {
                    state.phase = .acting("\(stepPrefix)\(step.intentHint ?? step.humanDescription)…")
                    _ = MacHands.shared.pressShortcut(
                        key: key,
                        cmd: step.cmd ?? false,
                        shift: step.shift ?? false,
                        opt: step.opt ?? false
                    )
                    try? await Task.sleep(for: .milliseconds(220))
                }

            case .typeText:
                let textToInsert = resolvedParams[stepIdx] ?? workingText ?? step.text
                if let textToInsert, !textToInsert.isEmpty {
                    state.phase = .acting("\(stepPrefix)Entering \"\(textToInsert.prefix(24))\"…")
                    await MacHands.shared.smartEnterText(textToInsert, pressEnter: false, replaceExistingField: false, preferKeystrokes: false)
                    try? await Task.sleep(for: .milliseconds(220))
                }
            }
        }

        return skill.title
    }

    // MARK: - 4-Tier Adaptive Target Resolution

    private func resolveTargetPoint(for step: RecordedStep) async -> CGPoint? {
        for attempt in 0..<6 {
            // Tier 1 & 2: Live Accessibility match (identifier -> exact label+role+parent -> fuzzy label)
            let liveScreen = await ScreenTagger.shared.captureCursorContext(skipSelectionProbe: true)

            if let label = step.label, !label.isEmpty {
                // Exact label + role match
                if let exact = liveScreen.elements.first(where: {
                    $0.label.caseInsensitiveCompare(label) == .orderedSame &&
                    (step.role == nil || $0.role == step.role)
                }) {
                    return exact.isComboBox
                        ? CGPoint(x: exact.frame.minX + exact.frame.width * 0.35, y: exact.frame.midY)
                        : exact.center
                }

                // Fuzzy label match
                if let fuzzy = liveScreen.elements.first(where: {
                    $0.label.localizedCaseInsensitiveContains(label)
                }) {
                    return fuzzy.isComboBox
                        ? CGPoint(x: fuzzy.frame.minX + fuzzy.frame.width * 0.35, y: fuzzy.frame.midY)
                        : fuzzy.center
                }

                // Tier 3: 60ms Apple Vision OCR lookup if AX missed it
                if attempt == 2, let ocrPt = await ScreenTagger.shared.findTextLocationViaOCR(matching: [label]) {
                    return ocrPt
                }
            }

            if attempt < 5 {
                try? await Task.sleep(for: .milliseconds(220))
            }
        }

        // Tier 4: Normalized window geometry fallback ONLY if label was blank/unlabeled control
        if (step.label ?? "").isEmpty, let nx = step.normX, let ny = step.normY {
            return resolveNormalizedWindowPoint(nx: nx, ny: ny)
        }

        return nil
    }

    private func extractParameterOverrides(for skill: IndeXSkill, goal: String, workingText: String?) async -> [Int: String] {
        var overrides: [Int: String] = [:]
        guard let params = skill.parameters, !params.isEmpty else { return overrides }

        // If workingText came from a previous milestone (like Summarize -> Run Skill), bind it to the primary text slot
        if let workingText, !workingText.isEmpty, params.count == 1 {
            overrides[params[0].stepIndex] = workingText
            return overrides
        }

        // Ask 4B cleanly if user supplied custom parameter values in their spoken command
        let slotList = params.map { "\($0.slot) (default: \"\($0.defaultValue)\")" }.joined(separator: ", ")
        let system = """
        Extract parameter overrides from the user's command for this workflow. Output ONLY valid JSON:
        {"overrides":{"slot_name":"new value"}}
        If the user did not supply a new value for a slot, omit that slot.
        """
        let prompt = """
        Workflow: \(skill.title)
        Slots: \(slotList)
        User Command: \(goal)
        """

        if let json = try? await BrainPlanner.shared.runLightweightJSON(system: system, prompt: prompt, maxTokens: 160),
           let map = json["overrides"] as? [String: String] {
            for param in params {
                if let newVal = map[param.slot]?.trimmingCharacters(in: .whitespacesAndNewlines), !newVal.isEmpty {
                    overrides[param.stepIndex] = newVal
                }
            }
        }

        return overrides
    }

    private func resolveNormalizedWindowPoint(nx: Double, ny: Double) -> CGPoint? {
        let ownID = Bundle.main.bundleIdentifier
        guard let frontApp = NSWorkspace.shared.frontmostApplication, frontApp.bundleIdentifier != ownID else { return nil }
        let appElement = AXUIElementCreateApplication(frontApp.processIdentifier)

        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let rawWin = winRef, CFGetTypeID(rawWin) == AXUIElementGetTypeID() else { return nil }
        let win = rawWin as! AXUIElement

        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef) == .success,
            AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
            let rawPos = posRef, CFGetTypeID(rawPos) == AXValueGetTypeID(),
            let rawSize = sizeRef, CFGetTypeID(rawSize) == AXValueGetTypeID()
        else { return nil }

        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(rawPos as! AXValue, .cgPoint, &pt),
              AXValueGetValue(rawSize as! AXValue, .cgSize, &sz) else { return nil }

        return CGPoint(x: pt.x + sz.width * nx, y: pt.y + sz.height * ny)
    }
}
