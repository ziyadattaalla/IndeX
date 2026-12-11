import AppKit
import ApplicationServices
import Foundation
import Observation

struct SkillParameter: Codable, Sendable, Equatable {
    let slot: String
    let defaultValue: String
    let stepIndex: Int
}

struct IndeXSkill: Codable, Sendable, Identifiable {
    let id: String
    let appSection: String
    let title: String
    let appKeywords: [String]
    let triggerKeywords: [String]
    let playbook: String
    var recordedSteps: [RecordedStep]
    var successCount: Int
    var aliases: [String]?
    var parameters: [SkillParameter]?
    var requiresSelection: Bool?
    var intentSummary: String?
}

private struct CategorizedSkillLibrary: Codable {
    var version: Int = 2
    var apps: [String: [IndeXSkill]]
}

@MainActor
@Observable
final class SkillCache {
    static let shared = SkillCache()

    private(set) var skillsByApp: [String: [IndeXSkill]] = [:]
    let storageURL: URL

    var allSkills: [IndeXSkill] {
        skillsByApp.values.flatMap { $0 }
    }

    var sortedAppSections: [(app: String, skills: [IndeXSkill])] {
        skillsByApp
            .map { (app: $0.key, skills: $0.value) }
            .sorted { $0.app.localizedCaseInsensitiveCompare($1.app) == .orderedAscending }
    }

    private static let genericStopWords: Set<String> = [
        "the", "and", "for", "with", "this", "that", "into", "from", "make", "turn",
        "change", "set", "apply", "add", "click", "press", "open", "text", "font",
        "word", "color", "colour", "size", "button", "please", "just", "document"
    ]

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let folder = appSupport.appendingPathComponent("IndeX", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.storageURL = folder.appendingPathComponent("skills.json")
        loadSkills()
    }

    func matchingTaughtSkill(for goal: String, activeWindow: String) -> (skill: IndeXSkill, extractedArg: String?)? {
        let cleanGoal = goal.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let lowerWin = activeWindow.lowercased()
        let goalWords = Set(cleanGoal.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })

        let candidates = allSkills.filter { !$0.recordedSteps.isEmpty }

        // 1. Exact title or AI-compiled alias match
        if let exact = candidates.first(where: { skill in
            let appMatches = skill.appKeywords.isEmpty || skill.appKeywords.contains(where: { lowerWin.contains($0) }) || skill.appSection == "General"
            guard appMatches else { return false }

            let cleanTitle = skill.title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            if !cleanTitle.isEmpty && (cleanGoal == cleanTitle || cleanGoal.contains(cleanTitle)) {
                return true
            }
            if let aliases = skill.aliases {
                return aliases.contains { alias in
                    let cleanAlias = alias.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                    return !cleanAlias.isEmpty && (cleanGoal == cleanAlias || cleanGoal.contains(cleanAlias))
                }
            }
            return false
        }) {
            return (exact, extractDynamicArgument(from: goal, matching: exact))
        }

        // 2. Strict distinctive keyword match (prevents false positives)
        if let strict = candidates.first(where: { skill in
            let appMatches = skill.appKeywords.isEmpty || skill.appKeywords.contains(where: { lowerWin.contains($0) }) || skill.appSection == "General"
            guard appMatches else { return false }

            let distinctive = distinctiveKeywords(for: skill)
            guard !distinctive.isEmpty else { return false }
            return distinctive.allSatisfy { kw in
                goalWords.contains(kw) || cleanGoal.contains(kw)
            }
        }) {
            return (strict, extractDynamicArgument(from: goal, matching: strict))
        }

        return nil
    }

    private func distinctiveKeywords(for skill: IndeXSkill) -> [String] {
        let fromTitle = skill.title.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count > 2 && !Self.genericStopWords.contains($0) }
        if !fromTitle.isEmpty { return fromTitle }
        return skill.triggerKeywords
            .map { $0.lowercased() }
            .filter { $0.count > 2 && !Self.genericStopWords.contains($0) }
    }

    private func extractDynamicArgument(from goal: String, matching skill: IndeXSkill) -> String? {
        guard skill.recordedSteps.contains(where: { $0.kind == .typeText }) else { return nil }
        for prep in [" for ", " saying ", " with text ", " called ", " named ", " about ", ": "] {
            if let range = goal.lowercased().range(of: prep) {
                let tail = String(goal[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty { return tail }
            }
        }
        return nil
    }

    func relevantSkillHint(for goal: String, activeWindow: String) -> String? {
        let lowerWindow = activeWindow.lowercased()
        let lowerGoal = goal.lowercased()
        let goalWords = Set(lowerGoal.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count > 2 })

        let matched = allSkills.filter { skill in
            let appMatches = skill.appKeywords.isEmpty || skill.appSection == "General" || skill.appKeywords.contains(where: { lowerWindow.contains($0.lowercased()) })
            guard appMatches else { return false }

            if let aliases = skill.aliases, aliases.contains(where: { lowerGoal.contains($0.lowercased()) }) {
                return true
            }
            let distinctive = distinctiveKeywords(for: skill)
            guard !distinctive.isEmpty else { return false }
            return distinctive.allSatisfy { kw in lowerGoal.contains(kw) || goalWords.contains(kw) }
        }.prefix(4)

        guard !matched.isEmpty else { return nil }

        return matched.map { skill in
            let stepDesc = skill.recordedSteps.prefix(6).map(\.humanDescription).joined(separator: " -> ")
            let summaryPart = skill.intentSummary.map { " (\($0))" } ?? ""
            let paramPart = (skill.parameters?.isEmpty == false)
                ? ",\"override_text\":\"value for \(skill.parameters!.map(\.slot).joined(separator: ", "))\""
                : ""
            return "- Skill ID \"\(skill.id)\" (\"\(skill.title)\" in \(skill.appSection))\(summaryPart): [\(stepDesc)]. Use {\"op\":\"run_skill\",\"skill_id\":\"\(skill.id)\"\(paramPart)}"
        }.joined(separator: "\n")
    }

    @discardableResult
    func saveTaughtSkill(goal: String, appContext: String, steps: [RecordedStep]) -> IndeXSkill {
        let cleanAppName = appContext.split(separator: "—").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "General"
        let sectionName = cleanAppName.isEmpty ? "General" : cleanAppName
        let appKey = sectionName.lowercased()

        let words = goal.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count > 2 && !Self.genericStopWords.contains($0) }
        let slug = words.prefix(4).joined(separator: "_")
        let id = "taught_\(appKey.replacingOccurrences(of: " ", with: "_"))_\(slug.isEmpty ? String(UUID().uuidString.prefix(6)) : slug)"

        let skill = IndeXSkill(
            id: id,
            appSection: sectionName,
            title: goal,
            appKeywords: appKey == "general" ? [] : [appKey],
            triggerKeywords: words,
            playbook: "User-taught workflow in \(sectionName): \(goal)",
            recordedSteps: steps,
            successCount: 1,
            aliases: nil,
            parameters: nil,
            requiresSelection: nil,
            intentSummary: nil
        )

        var sectionList = skillsByApp[sectionName] ?? []
        if let idx = sectionList.firstIndex(where: { $0.id == id }) {
            sectionList[idx] = skill
        } else {
            sectionList.insert(skill, at: 0)
        }
        skillsByApp[sectionName] = sectionList
        saveSkills()
        return skill
    }

    func updateSkill(_ updated: IndeXSkill) {
        for key in Array(skillsByApp.keys) {
            if var list = skillsByApp[key], let idx = list.firstIndex(where: { $0.id == updated.id }) {
                list[idx] = updated
                skillsByApp[key] = list
                saveSkills()
                return
            }
        }
    }

    func removeStep(skillID: String, at stepIndex: Int) {
        for key in Array(skillsByApp.keys) {
            guard var list = skillsByApp[key],
                  let sIdx = list.firstIndex(where: { $0.id == skillID }),
                  list[sIdx].recordedSteps.indices.contains(stepIndex) else { continue }
            list[sIdx].recordedSteps.remove(at: stepIndex)
            if list[sIdx].recordedSteps.isEmpty { list.remove(at: sIdx) }
            if list.isEmpty { skillsByApp.removeValue(forKey: key) } else { skillsByApp[key] = list }
            saveSkills()
            return
        }
    }

    func deleteSkill(id: String) {
        for key in Array(skillsByApp.keys) {
            skillsByApp[key]?.removeAll { $0.id == id }
            if skillsByApp[key]?.isEmpty == true { skillsByApp.removeValue(forKey: key) }
        }
        saveSkills()
    }

    func clearAllTaughtSkills() {
        skillsByApp = [:]
        saveSkills()
    }

    func skill(byID id: String) -> IndeXSkill? {
        allSkills.first { $0.id == id }
    }

    func triggerMenuBarPath(_ path: [String]) -> Result<String, Error> {
        guard path.count >= 2 else {
            return .failure(NSError(domain: "IndeXMenu", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid menu path"]))
        }

        let ownID = Bundle.main.bundleIdentifier
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier != ownID else {
            return .failure(NSError(domain: "IndeXMenu", code: 404, userInfo: [NSLocalizedDescriptionKey: "No active target app"]))
        }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let rawMenuBar = menuBarRef,
              CFGetTypeID(rawMenuBar) == AXUIElementGetTypeID() else {
            return .failure(NSError(domain: "IndeXMenu", code: 404, userInfo: [NSLocalizedDescriptionKey: "Menu bar unavailable"]))
        }

        var currentContainer = rawMenuBar as! AXUIElement

        for (index, targetTitle) in path.enumerated() {
            guard let nextItem = findMenuChild(named: targetTitle, in: currentContainer) else {
                return .failure(NSError(domain: "IndeXMenu", code: 404, userInfo: [NSLocalizedDescriptionKey: "Menu '\(targetTitle)' not found"]))
            }

            if index == path.count - 1 {
                let status = AXUIElementPerformAction(nextItem, kAXPressAction as CFString)
                return status == .success
                    ? .success("Ran \(path.joined(separator: " -> "))")
                    : .failure(NSError(domain: "IndeXMenu", code: 500, userInfo: [NSLocalizedDescriptionKey: "Could not press '\(targetTitle)'"]))
            } else {
                var subChildrenRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(nextItem, kAXChildrenAttribute as CFString, &subChildrenRef) == .success,
                   let subChildren = subChildrenRef as? [AXUIElement],
                   let submenu = subChildren.first {
                    currentContainer = submenu
                } else {
                    return .failure(NSError(domain: "IndeXMenu", code: 404, userInfo: [NSLocalizedDescriptionKey: "Submenu '\(targetTitle)' empty"]))
                }
            }
        }
        return .failure(NSError(domain: "IndeXMenu", code: 500, userInfo: [NSLocalizedDescriptionKey: "Menu navigation failed"]))
    }

    private func findMenuChild(named target: String, in container: AXUIElement) -> AXUIElement? {
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(container, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else { return nil }

        let normalizedTarget = target.replacingOccurrences(of: "...", with: "").trimmingCharacters(in: .whitespacesAndNewlines)

        for child in children {
            if let title = menuTitle(of: child) {
                let cleanTitle = title.replacingOccurrences(of: "...", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                if cleanTitle.caseInsensitiveCompare(normalizedTarget) == .orderedSame { return child }
            }
        }
        for child in children {
            if let title = menuTitle(of: child), title.lowercased().hasPrefix(normalizedTarget.lowercased()) { return child }
        }
        return nil
    }

    private func menuTitle(of element: AXUIElement) -> String? {
        var titleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef) == .success else { return nil }
        return titleRef as? String
    }

    private func loadSkills() {
        var grouped: [String: [IndeXSkill]] = [:]
        if let data = try? Data(contentsOf: storageURL),
           let library = try? JSONDecoder().decode(CategorizedSkillLibrary.self, from: data) {
            grouped = library.apps
        }
        self.skillsByApp = grouped
    }

    private func saveSkills() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let payload = CategorizedSkillLibrary(apps: skillsByApp)
        guard let data = try? encoder.encode(payload) else { return }
        try? data.write(to: storageURL, options: .atomic)
    }
}
