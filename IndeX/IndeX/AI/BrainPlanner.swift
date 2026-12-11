
import Foundation
import Hub
import MLX
import MLXLLM
import MLXLMCommon
import Tokenizers

enum AgentAction: Sendable {
    case replaySkill(skillID: String, overrideText: String?)
    case triggerMenuPath([String])
    case openApp(String)
    case openURL(String)
    case clickTag(Int)
    case hoverTag(Int)
    case scroll(lines: Int32)
    case focusAndType(fieldID: Int?, text: String, pressEnter: Bool, replaceExisting: Bool)
    case composeAndType(fieldID: Int?, text: String, pressEnter: Bool)
    case rewriteSelection(newText: String)
    case copyAndShowResult(resultText: String, title: String)
    case shortcut(key: String, cmd: Bool, shift: Bool, opt: Bool)
}

struct ActionPlan: Sendable {
    let actions: [AgentAction]
    let summary: String
    let isComplete: Bool
    let producedText: String?
}

struct EmailDraftPayload: Sendable {
    let recipient: String?
    let subject: String?
    let body: String
}

@MainActor
final class BrainPlanner {
    static let shared = BrainPlanner()

    private var container: ModelContainer?
    private let modelID = "mlx-community/Qwen3-4B-Instruct-2507-4bit"

    private let generalCompilerPrompt = """
    You are IndeX, a general macOS Smart Cursor Planner. Map ANY user request into an ordered JSON array of milestones. Output ONLY valid JSON:
    {"milestones":[...]}

    Available tools:
    1. {"op":"write_new","title":"...","shape":"title|heading|paragraph|essay|letter|list|general","topic":"...","bold":false,"italic":false,"underline":false}
       Create NEW text at cursor.
       CRITICAL: If user says "add a title called X and make it bold and italic", output ONLY ONE write_new milestone with shape:"title", topic:"X", bold:true, italic:true! Never add an extra paragraph or extra ui_action for bold/italic!
    2. {"op":"transform_text","title":"...","instruction":"..."}
       Translate, rewrite, fix, summarize, or expand EXISTING highlighted text.
    3. {"op":"compose_email","title":"...","is_reply":false,"recipient":"email or empty","goal":"..."}
       Compose OR reply to an email/message. Strictly ONE compose_email per email!
    4. {"op":"file_ops","title":"...","steps":[{"action":"create_folder|create_file|rename|move|trash|open_folder","name":"...","directory":"..."}]}
       ALL file/folder actions in ONE atomic list.
    5. {"op":"system_control","title":"...","action":"wifi_on|wifi_off|dark_mode_on|dark_mode_off|dark_mode_toggle|low_power_always|low_power_battery|low_power_off|mute|unmute|volume|lock_screen|open_pane","value":"..."}
    6. {"op":"web_search","title":"...","site":"youtube|google|github|amazon","query":"..."}
    7. {"op":"run_skill","title":"...","skill_id":"...","override_text":""}
       ONLY if a matching Taught Skill is listed.
    8. {"op":"ui_action","title":"...","goal":"..."}
       Menu commands, app UI controls (font box, buttons, tabs), opening apps/URLs, scrolling, shortcuts.
    9. {"op":"ask_user","title":"Clarifying","question":"..."}
       Use whenever essential info is missing (e.g. "add a title" when no topic was spoken and no document text is visible -> ask "What should the title be about?").
    """

    private let stepRouterPrompt = """
    You are IndeX, a macOS Smart Cursor executing one UI step. Output ONLY valid JSON, zero prose.

    Available actions in "pipeline":
    1. {"type":"menu_path","path":["Insert","Page Numbers..."]}
    2. {"type":"type_literal","field_id":3,"text":"Arial","press_enter":true}
    3. {"type":"click","id":1}
    4. {"type":"hover","id":2}
    5. {"type":"shortcut","key":"b","cmd":true,"shift":false,"opt":false}
    6. {"type":"scroll","direction":"down"}
    7. {"type":"open","app":"Mail","url":""}

    Rules:
    - If NO visible control or menu matches, output {"summary":"Not found on screen","done":true,"pipeline":[]} — NEVER guess!
    - For a ComboBox/TextField (like Font), NEVER emit "click"—use "type_literal" directly!
    - Set "done":false ONLY when opening a Tab, MenuButton, or dialog needing another step ("OK").
    - NEVER repeat an action listed in Completed.

    JSON format:
    {"summary":"Short status","done":true,"pipeline":[...]}
    """

    private init() {
        Memory.cacheLimit = 512 * 1024 * 1024
    }

    /// Reuses the already-loaded 4B container for lightweight JSON tasks (e.g. Semantic Skill compilation).
    func runLightweightJSON(system: String, prompt: String, maxTokens: Int = 360) async throws -> [String: Any]? {
        let model = try await loadModelContainer(onProgress: nil)
        let session = ChatSession(
            model,
            instructions: system,
            generateParameters: GenerateParameters(maxTokens: maxTokens, temperature: 0.0)
        )
        let raw = stripThinkingBlocks(try await session.respond(to: prompt))
        return parseJSON(raw)
    }

    func compileMilestones(
        goal: String,
        context: ScreenContext,
        skillHint: String?,
        onProgress: ((String) -> Void)? = nil
    ) async throws -> [TaskMilestone] {
        let normalizedGoal = normalizeSpokenText(in: goal)
        let lower = normalizedGoal.lowercased()

        if !lower.contains(" and ") && !lower.contains(" then ") {
            if let taught = SkillCache.shared.matchingTaughtSkill(for: normalizedGoal, activeWindow: context.appName) {
                return [TaskMilestone(index: 0, kind: .runSkill, title: taught.skill.title, instruction: normalizedGoal, skillID: taught.skill.id, overrideText: taught.extractedArg)]
            }
        }

        let model = try await loadModelContainer(onProgress: onProgress)
        let session = ChatSession(
            model,
            instructions: generalCompilerPrompt,
            generateParameters: GenerateParameters(maxTokens: 460, temperature: 0.0)
        )

        let screenSnippet = context.screenText.isEmpty ? "None" : String(context.screenText.prefix(500))
        let prompt = """
        User Request: \(normalizedGoal)
        Active App: \(context.appName)
        Has Highlighted Text: \(!context.selectedText.isEmpty)
        Selection Editable: \(context.isSelectionEditable)
        Visible Screen Text Preview:
        \(screenSnippet)
        Taught Skills:
        \(skillHint ?? "None")
        """

        var raw = stripThinkingBlocks(try await session.respond(to: prompt))
        var json = parseJSON(raw)

        if json == nil {
            let repair = ChatSession(
                model,
                instructions: "Convert to strict valid JSON matching {\"milestones\":[...]}. Output ONLY JSON.",
                generateParameters: GenerateParameters(maxTokens: 400, temperature: 0.0)
            )
            raw = stripThinkingBlocks(try await repair.respond(to: raw))
            json = parseJSON(raw)
        }

        if let items = json?["milestones"] as? [[String: Any]], !items.isEmpty {
            var compiled: [TaskMilestone] = []
            var alreadyAddedEmail = false

            for (idx, item) in items.enumerated() {
                let op = (item["op"] as? String ?? "").lowercased()
                let title = (item["title"] as? String) ?? "Working…"

                switch op {
                case "write_new":
                    let shape = (item["shape"] as? String) ?? "paragraph"
                    let topic = (item["topic"] as? String) ?? normalizedGoal
                    compiled.append(TaskMilestone(
                        index: idx,
                        kind: .writeNew,
                        title: title,
                        instruction: topic,
                        writeShape: shape,
                        bold: (item["bold"] as? Bool) ?? false,
                        italic: (item["italic"] as? Bool) ?? false,
                        underline: (item["underline"] as? Bool) ?? false
                    ))

                case "transform_text":
                    compiled.append(TaskMilestone(index: idx, kind: .transformText, title: title, instruction: (item["instruction"] as? String) ?? normalizedGoal))

                case "compose_email":
                    guard !alreadyAddedEmail else { continue }
                    alreadyAddedEmail = true
                    let recip = (item["recipient"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    compiled.append(TaskMilestone(
                        index: idx,
                        kind: .composeOrReply,
                        title: title,
                        instruction: (item["goal"] as? String) ?? normalizedGoal,
                        isReply: (item["is_reply"] as? Bool) ?? lower.contains("reply"),
                        emailRecipient: recip?.isEmpty == true ? nil : recip
                    ))

                case "file_ops":
                    if let rawSteps = item["steps"] as? [[String: Any]] {
                        let parsedSteps: [FileBatchStep] = rawSteps.compactMap { s in
                            guard let actStr = s["action"] as? String,
                                  let act = FileBatchStep.Action(rawValue: actStr.lowercased()) else { return nil }
                            return FileBatchStep(
                                action: act,
                                name: (s["name"] as? String) ?? "",
                                directory: (s["directory"] as? String) ?? ""
                            )
                        }
                        if !parsedSteps.isEmpty {
                            compiled.append(TaskMilestone(index: idx, kind: .fileBatch, title: title, instruction: normalizedGoal, fileSteps: parsedSteps))
                        }
                    }

                case "system_control":
                    let actionName = (item["action"] as? String) ?? ""
                    let actionVal = (item["value"] as? String) ?? ""
                    compiled.append(TaskMilestone(index: idx, kind: .systemOp, title: title, instruction: normalizedGoal, systemActionName: actionName, systemActionValue: actionVal))

                case "web_search":
                    let query = (item["query"] as? String) ?? normalizedGoal
                    let site = (item["site"] as? String) ?? "google"
                    compiled.append(TaskMilestone(index: idx, kind: .webSearch, title: title, instruction: query, searchSite: site))

                case "run_skill":
                    if let id = item["skill_id"] as? String, !id.isEmpty {
                        let override = (item["override_text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        compiled.append(TaskMilestone(index: idx, kind: .runSkill, title: title, instruction: normalizedGoal, skillID: id, overrideText: override?.isEmpty == true ? nil : override))
                    }

                case "ask_user":
                    let q = (item["question"] as? String) ?? "Could you give me a bit more detail?"
                    compiled.append(TaskMilestone(index: idx, kind: .askUser, title: title, instruction: q))

                case "ui_action":
                    compiled.append(TaskMilestone(index: idx, kind: .uiAction, title: title, instruction: (item["goal"] as? String) ?? normalizedGoal))

                default:
                    break
                }
            }
            if !compiled.isEmpty { return compiled }
        }

        return [TaskMilestone(index: 0, kind: .uiAction, title: "Acting", instruction: normalizedGoal)]
    }

    func writeAndRefineNewProse(
        topic: String,
        shape: String,
        screenContext: String,
        onProgress: ((String) -> Void)? = nil
    ) async throws -> String {
        let model = try await loadModelContainer(onProgress: onProgress)
        let lowerShape = shape.lowercased()

        if lowerShape == "title" || lowerShape == "heading" {
            let titleSystem = """
            Output ONE short title (1 to 8 words maximum).
            If the user explicitly specified the exact title name (like "The Sun"), output that exact title cleanly capitalized.
            Output ONLY the title text itself—never write a paragraph, never add quotes or markdown #.
            """
            let session = ChatSession(
                model,
                instructions: titleSystem,
                generateParameters: GenerateParameters(maxTokens: 32, temperature: 0.2, repetitionPenalty: 1.04)
            )
            let contextPart = screenContext.isEmpty ? "" : "\n\nDocument Context:\n\(String(screenContext.prefix(500)))"
            let raw = stripThinkingBlocks(try await session.respond(to: "Title requested: \(topic)\(contextPart)"))
            let firstLine = raw.components(separatedBy: .newlines).first ?? raw
            return firstLine.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"#")))
        }

        let isLongForm = ["essay", "article", "report", "letter", "cover letter", "story", "proposal"].contains(lowerShape)
        let wantsList = (lowerShape == "list")

        let lengthGuidance: String
        if wantsList {
            lengthGuidance = "Write a clean structured list of 4 to 6 concise points."
        } else if isLongForm {
            lengthGuidance = "Write a well-structured multi-paragraph piece (3 to 4 rich, cohesive paragraphs with clear flow)."
        } else {
            lengthGuidance = "Write one clear, engaging paragraph (4 to 6 complete sentences)."
        }

        let draftSystem = """
        You are an accomplished writer. \(lengthGuidance)
        Never use em-dashes (—), markdown (#), or intro phrases like "Here is your text". Output ONLY the finished prose.
        """
        let draftSession = ChatSession(
            model,
            instructions: draftSystem,
            generateParameters: GenerateParameters(maxTokens: isLongForm ? 720 : 420, temperature: 0.58, repetitionPenalty: 1.04)
        )
        let firstDraft = stripThinkingBlocks(try await draftSession.respond(to: "Topic: \(topic)"))

        let refineSystem = """
        You are a senior editor. Improve the draft below so it reads smoothly, vividly, and professionally.
        \(lengthGuidance) Fix awkward wording or repetition. Never use em-dashes (—), markdown (#), quotes, or commentary. Output ONLY the polished final text.
        """
        let refineSession = ChatSession(
            model,
            instructions: refineSystem,
            generateParameters: GenerateParameters(maxTokens: isLongForm ? 750 : 450, temperature: 0.42, repetitionPenalty: 1.04)
        )
        let refined = stripThinkingBlocks(try await refineSession.respond(to: "Topic: \(topic)\n\nDraft:\n\(firstDraft)"))
        return polishWritingOutput(refined.isEmpty ? firstDraft : refined, allowBullets: wantsList)
    }

    func resolveSystemAction(actionName: String, value: String) -> SystemAction? {
        switch actionName.lowercased() {
        case "wifi_on": return .wifi(enable: true)
        case "wifi_off": return .wifi(enable: false)
        case "dark_mode_on": return .darkMode(enable: true)
        case "dark_mode_off": return .darkMode(enable: false)
        case "dark_mode_toggle": return .darkMode(enable: nil)
        case "low_power_always": return .lowPowerMode(mode: .always)
        case "low_power_battery": return .lowPowerMode(mode: .batteryOnly)
        case "low_power_off": return .lowPowerMode(mode: .off)
        case "mute": return .mute(true)
        case "unmute": return .mute(false)
        case "lock_screen": return .lockScreen
        case "volume": return .volume(percent: Int(value) ?? 50)
        case "open_pane": return .openPane(value.isEmpty ? "general" : value)
        default: return nil
        }
    }

    func runTextTransform(
        instruction: String,
        sourceText: String,
        isEditable: Bool,
        onProgress: ((String) -> Void)? = nil
    ) async throws -> ActionPlan {
        let model = try await loadModelContainer(onProgress: onProgress)
        let generated = try await generateSpecializedWriting(
            model: model,
            taskInstruction: instruction,
            sourceText: sourceText,
            screenContext: ""
        )

        if isEditable {
            return ActionPlan(actions: [.rewriteSelection(newText: generated)], summary: "Updated text", isComplete: true, producedText: generated)
        } else {
            return ActionPlan(actions: [.copyAndShowResult(resultText: generated, title: "Copied: \(generated)")], summary: "Copied result", isComplete: true, producedText: generated)
        }
    }

    func draftEmailFields(
        goal: String,
        explicitRecipient: String?,
        isReply: Bool,
        needsRecipient: Bool,
        needsSubject: Bool,
        screenText: String,
        selectedText: String,
        prefilledBody: String?,
        onProgress: ((String) -> Void)? = nil
    ) async throws -> EmailDraftPayload {
        let model = try await loadModelContainer(onProgress: onProgress)
        let currentUserName = NSFullUserName().isEmpty ? NSUserName() : NSFullUserName()

        let metaPrompt = """
        Extract email fields from the user's request and screen context. Output ONLY valid JSON:
        {"recipient":"email or empty","other_party":"name of the person or company on the other side, or empty","subject":"short 3-5 word subject or empty","body_instruction":"what the message should say"}
        Do NOT invent an email address or a fake person's name!
        """

        var recipient: String? = explicitRecipient
        var otherParty: String = ""
        var subject: String?
        var bodyInstruction = goal

        let metaSession = ChatSession(
            model,
            instructions: metaPrompt,
            generateParameters: GenerateParameters(maxTokens: 200, temperature: 0.0)
        )
        let rawMeta = stripThinkingBlocks(try await metaSession.respond(to: "Author (Current Mac User): \(currentUserName)\nRequest: \(goal)\nScreen Context:\n\(String(screenText.prefix(700)))"))
        if let json = parseJSON(rawMeta) {
            if recipient == nil {
                let r = (json["recipient"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !r.isEmpty, r.contains("@") { recipient = r }
            }
            otherParty = (json["other_party"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if otherParty.localizedCaseInsensitiveContains(currentUserName) { otherParty = "" }
            let s = (json["subject"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { subject = s }
            let b = (json["body_instruction"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !b.isEmpty { bodyInstruction = b }
        }

        let body: String
        if let prefilledBody, !prefilledBody.isEmpty {
            body = prefilledBody
        } else {
            let greetingRule = otherParty.isEmpty
                ? "Start with 'Hi,' or 'Hello,' — NEVER invent a person's name like Daniel, John, or Sarah!"
                : "Address your message TO \(otherParty) (e.g. 'Hi \(otherParty),'). NEVER write on behalf of \(otherParty)!"

            let identityGuidance: String
            if isReply {
                identityGuidance = """
                You are \(currentUserName) replying TO an incoming email from \(otherParty.isEmpty ? "the sender" : otherParty).
                \(greetingRule)
                You are the customer/recipient replying back. Do NOT pretend to be \(otherParty.isEmpty ? "the company" : otherParty).
                End with "Best regards,\n\(currentUserName)".
                Reply goal: \(bodyInstruction)
                """
            } else {
                identityGuidance = """
                You are \(currentUserName) writing a new email.
                \(greetingRule)
                End with "Best regards,\n\(currentUserName)".
                Email goal: \(bodyInstruction)
                """
            }

            body = try await generateSpecializedWriting(
                model: model,
                taskInstruction: identityGuidance,
                sourceText: selectedText,
                screenContext: isReply ? String(screenText.prefix(700)) : ""
            )
        }

        return EmailDraftPayload(
            recipient: needsRecipient ? recipient : nil,
            subject: needsSubject ? (subject ?? "Quick update") : nil,
            body: body
        )
    }

    func planUIStep(
        goal: String,
        context: ScreenContext,
        workingText: String?,
        newlyAppearedControls: [String],
        history: [String],
        stuckWarning: String?,
        onProgress: ((String) -> Void)? = nil
    ) async throws -> ActionPlan {
        let normalizedGoal = normalizeSpokenText(in: goal)
        let lower = normalizedGoal.lowercased()

        if history.isEmpty {
            if lower == "scroll down" || lower == "page down" {
                return ActionPlan(actions: [.scroll(lines: -16)], summary: "Scrolling down", isComplete: true, producedText: nil)
            }
            if lower == "scroll up" || lower == "page up" {
                return ActionPlan(actions: [.scroll(lines: 16)], summary: "Scrolling up", isComplete: true, producedText: nil)
            }
        }

        if history.isEmpty, let menuPath = LiveMenuIndex.shared.matchCommand(for: normalizedGoal) {
            return ActionPlan(actions: [.triggerMenuPath(menuPath)], summary: menuPath.last ?? "Running menu", isComplete: false, producedText: nil)
        }

        if history.isEmpty, (lower.hasPrefix("click ") || lower.hasPrefix("press ") || lower.hasPrefix("tap ")) {
            let targetQuery = normalizedGoal.split(separator: " ", maxSplits: 1).dropFirst().joined(separator: " ").lowercased()
            if let match = context.elements.first(where: { $0.label.lowercased() == targetQuery || $0.label.lowercased().contains(targetQuery) }) {
                let unsafe = ["send", "delete", "close"].contains(match.label.lowercased())
                return ActionPlan(actions: [unsafe ? .hoverTag(match.id) : .clickTag(match.id)], summary: unsafe ? "Ready at \(match.label)" : "Clicking \(match.label)", isComplete: true, producedText: nil)
            }
        }

        let model = try await loadModelContainer(onProgress: onProgress)
        let session = ChatSession(
            model,
            instructions: stepRouterPrompt,
            generateParameters: GenerateParameters(maxTokens: 320, temperature: 0.0)
        )

        let candidateMenus = history.isEmpty ? LiveMenuIndex.shared.candidateMenuPaths(for: normalizedGoal) : []
        let menuBlock = candidateMenus.isEmpty
            ? "None"
            : candidateMenus.map { "[\($0.map { "\"\($0)\"" }.joined(separator: ","))]" }.joined(separator: "\n")

        let newBlock = newlyAppearedControls.isEmpty ? "None" : newlyAppearedControls.joined(separator: "\n")
        let screenBlock = context.screenText.isEmpty ? "None" : String(context.screenText.prefix(700))
        let uiBlock = context.promptSummary.isEmpty ? "No controls detected" : context.promptSummary
        let historyBlock = history.isEmpty ? "None" : history.joined(separator: " -> ")
        let warningBlock = stuckWarning.map { "\nNOTE: \($0)" } ?? ""

        let prompt = """
        Goal: \(normalizedGoal)\(warningBlock)
        Completed So Far: \(historyBlock)
        Window: \(context.appName)
        Candidate Menu Paths:
        \(menuBlock)

        Newly Appeared Controls After Last Step:
        \(newBlock)

        Screen Text:
        \(screenBlock)

        All Visible Controls:
        \(uiBlock)
        """

        var raw = stripThinkingBlocks(try await session.respond(to: prompt))
        var json = parseJSON(raw)

        if json == nil {
            let repairSession = ChatSession(
                model,
                instructions: "Return ONLY valid JSON: {\"summary\":\"...\",\"done\":true,\"pipeline\":[...]}.",
                generateParameters: GenerateParameters(maxTokens: 280, temperature: 0.0)
            )
            raw = stripThinkingBlocks(try await repairSession.respond(to: raw))
            json = parseJSON(raw)
        }

        let summary = (json?["summary"] as? String) ?? "Not found on screen"
        let isComplete = (json?["done"] as? Bool) ?? true
        let pipeline = (json?["pipeline"] as? [[String: Any]]) ?? []

        var actions: [AgentAction] = []
        for step in pipeline.prefix(2) {
            let type = (step["type"] as? String ?? "").lowercased()
            switch type {
            case "menu_path":
                if let path = step["path"] as? [String], path.count >= 2 { actions.append(.triggerMenuPath(path)) }
            case "click":
                if let id = (step["id"] as? NSNumber)?.intValue { actions.append(.clickTag(id)) }
            case "hover":
                if let id = (step["id"] as? NSNumber)?.intValue { actions.append(.hoverTag(id)) }
            case "scroll":
                let dir = (step["direction"] as? String ?? "down").lowercased()
                actions.append(.scroll(lines: dir == "up" ? 16 : -16))
            case "type_literal":
                if let text = step["text"] as? String, !text.isEmpty {
                    let fieldID = (step["field_id"] as? NSNumber)?.intValue
                    let pressEnter = (step["press_enter"] as? Bool) ?? true
                    let isSingleLine = fieldID.flatMap { id in context.elements.first(where: { $0.id == id }) }?.isLargeBody == false
                    actions.append(.focusAndType(fieldID: fieldID, text: text, pressEnter: pressEnter, replaceExisting: isSingleLine))
                }
            case "shortcut":
                if let key = step["key"] as? String, !key.isEmpty {
                    actions.append(.shortcut(key: key, cmd: (step["cmd"] as? Bool) ?? false, shift: (step["shift"] as? Bool) ?? false, opt: (step["opt"] as? Bool) ?? false))
                }
            case "open":
                let app = (step["app"] as? String) ?? ""
                let url = (step["url"] as? String) ?? ""
                if !url.isEmpty { actions.append(.openURL(url)) }
                else if !app.isEmpty { actions.append(.openApp(app)) }
            default:
                break
            }
        }

        return ActionPlan(actions: actions, summary: summary, isComplete: isComplete, producedText: nil)
    }

    private func generateSpecializedWriting(
        model: ModelContainer,
        taskInstruction: String,
        sourceText: String,
        screenContext: String
    ) async throws -> String {
        let lower = taskInstruction.lowercased()
        let wantsBullets = lower.contains("bullet") || lower.contains("list")

        let specificSystemPrompt: String
        let temperature: Float

        if lower.contains("translat") || lower.contains("arabic") || lower.contains("french") || lower.contains("spanish") || lower.contains("german") {
            specificSystemPrompt = """
            You are an expert native translator. Translate the provided text accurately, smoothly, and idiomatically.
            Output ONLY the translated text. Never add quotes, notes, or em-dashes.
            """
            temperature = 0.25
        } else if lower.contains("paragraph") || lower.contains("continue") || lower.contains("complete") || lower.contains("finish") || lower.contains("expand") {
            specificSystemPrompt = """
            You are an accomplished native English writer. Expand the user's note or sentence into a polished, flowing, natural paragraph of 4 to 6 complete sentences.
            NEVER use em-dashes (—), hyphens as bullets (-), or intro phrases. Output ONLY the finished paragraph.
            """
            temperature = 0.55
        } else if lower.contains("summar") || lower.contains("tldr") || lower.contains("key points") {
            specificSystemPrompt = """
            Summarize the provided content clearly and smoothly in 2 to 4 complete sentences.
            NEVER use em-dashes (—) or intro phrases. Output ONLY the summary.
            """
            temperature = 0.3
        } else if lower.contains("reply") || lower.contains("email") || lower.contains("message") || lower.contains("respond") {
            specificSystemPrompt = """
            Write ONE concise, natural, polite email body following the exact author and recipient identity specified in the task.
            NEVER invent a person's name if none was provided (use "Hi,"). NEVER use em-dashes (—), hyphens (-), bullet points, or Subject lines. Output ONLY the email body text.
            """
            temperature = 0.4
        } else {
            specificSystemPrompt = """
            You are an expert editor. Rewrite the provided text cleanly following the user's instruction.
            Write in natural, polished prose. NEVER use em-dashes (—), unwanted bullet hyphens (-), or intro commentary. Output ONLY the final text.
            """
            temperature = 0.4
        }

        let writerSession = ChatSession(
            model,
            instructions: specificSystemPrompt,
            generateParameters: GenerateParameters(maxTokens: 480, temperature: temperature, repetitionPenalty: 1.05)
        )

        var userPayload = "Task: \(taskInstruction)"
        if !sourceText.isEmpty { userPayload += "\n\nInput Text:\n\(sourceText)" }
        if !screenContext.isEmpty { userPayload += "\n\nOriginal Received Email:\n\(screenContext)" }

        let raw = try await writerSession.respond(to: userPayload)
        let cleaned = stripThinkingBlocks(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"")))
        return polishWritingOutput(cleaned, allowBullets: wantsBullets)
    }

    private func polishWritingOutput(_ text: String, allowBullets: Bool) -> String {
        var polished = text
            .replacingOccurrences(of: " — ", with: ", ")
            .replacingOccurrences(of: "—", with: ", ")
            .replacingOccurrences(of: " -- ", with: ", ")

        let lines = polished.components(separatedBy: .newlines)
        var seen: Set<String> = []
        var uniqueLines: [String] = []
        for var line in lines {
            if !allowBullets {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("- ") { line = String(t.dropFirst(2)) }
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                if uniqueLines.last?.isEmpty == false { uniqueLines.append("") }
                continue
            }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                uniqueLines.append(line)
            }
        }
        polished = uniqueLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return polished
    }

    func releaseTemporaryBuffers() {
        Memory.clearCache()
    }

    func unload() {
        container = nil
        Memory.clearCache()
    }

    private func stripThinkingBlocks(_ text: String) -> String {
        text.replacingOccurrences(of: #"<think>[\s\S]*?</think>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func normalizeSpokenText(in text: String) -> String {
        var result = text
            .replacingOccurrences(of: #"\baerial\b"#, with: "Arial", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\bcolour\b"#, with: "color", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s+at\s+"#, with: "@", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s+dot\s+"#, with: ".", options: [.regularExpression, .caseInsensitive])

        let pattern = #"\b(?:email\s+to|mail\s+to|send\s+to|reply\s+to|to|email|mail|message|send)\s+([A-Za-z0-9._-]+(?:\s+[A-Za-z0-9._-]+){1,2})@([A-Za-z0-9.-]+\.[A-Za-z]{2,})"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) {
            let nsRange = NSRange(result.startIndex..<result.endIndex, in: result)
            for match in regex.matches(in: result, range: nsRange).reversed() {
                guard
                    let fullRange = Range(match.range, in: result),
                    let localRange = Range(match.range(at: 1), in: result),
                    let domainRange = Range(match.range(at: 2), in: result)
                else { continue }

                var tokens = result[localRange]
                    .lowercased()
                    .split(separator: " ")
                    .map(String.init)
                while let first = tokens.first, ["to", "for", "at"].contains(first) {
                    tokens.removeFirst()
                }
                guard !tokens.isEmpty else { continue }

                let cleanLocal = tokens.joined()
                let cleanDomain = result[domainRange].lowercased()
                let prefixEnd = result.index(before: localRange.lowerBound)
                let prefixText = String(result[fullRange.lowerBound...prefixEnd])
                result.replaceSubrange(fullRange, with: "\(prefixText)\(cleanLocal)@\(cleanDomain)")
            }
        }
        return result
    }

    private func loadModelContainer(onProgress: ((String) -> Void)?) async throws -> ModelContainer {
        if let container { return container }
        onProgress?("Loading Smart Cursor…")
        let loaded = try await LLMModelFactory.shared.loadContainer(
            from: HFDownloader(),
            using: HFTokenizerLoader(),
            configuration: ModelConfiguration(id: modelID)
        ) { progress in
            let pct = Int((progress.fractionCompleted * 100).rounded())
            Task { @MainActor in onProgress?("Downloading Brain (\(pct)%)…") }
        }
        self.container = loaded
        return loaded
    }

    private func parseJSON(_ response: String) -> [String: Any]? {
        guard
            let start = response.firstIndex(of: "{"),
            let end = response.lastIndex(of: "}"),
            start <= end,
            let data = String(response[start...end]).data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json
    }
}

fileprivate struct HFDownloader: Downloader {
    func download(id: String, revision: String?, matching patterns: [String], useLatest: Bool, progressHandler: @Sendable @escaping (Progress) -> Void) async throws -> URL {
        try await HubApi.shared.snapshot(from: Hub.Repo(id: id), revision: revision ?? "main", matching: patterns, progressHandler: progressHandler)
    }
}

fileprivate struct HFTokenizerLoader: TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        TokenizerBridge(base: try await AutoTokenizer.from(modelFolder: directory))
    }
}

fileprivate struct TokenizerBridge: MLXLMCommon.Tokenizer, @unchecked Sendable {
    let base: any Tokenizers.Tokenizer
    var bosToken: String? { base.bosToken }
    var bosTokenId: Int? { base.bosTokenId }
    var eosToken: String? { base.eosToken }
    var eosTokenId: Int? { base.eosTokenId }
    var unknownToken: String? { base.unknownToken }
    var unknownTokenId: Int? { base.unknownTokenId }
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { base.encode(text: text, addSpecialTokens: addSpecialTokens) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { base.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens) }
    func convertTokenToId(_ token: String) -> Int? { base.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { base.convertIdToToken(id) }
    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?, additionalContext: [String: any Sendable]?) throws -> [Int] {
        try base.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
    }
}
