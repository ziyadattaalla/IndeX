import AppKit
import ApplicationServices
import Foundation

struct LiveMenuEntry: Sendable {
    let path: [String]
    let leafNormalized: String
    let pathNormalized: String
}

@MainActor
final class LiveMenuIndex {
    static let shared = LiveMenuIndex()
    private init() {}

    private var cachedPID: pid_t = 0
    private var cachedTimestamp: Date = .distantPast
    private var cachedEntries: [LiveMenuEntry] = []

    func matchCommand(for goal: String) -> [String]? {
        let lowerGoal = normalize(goal)
        let skipMarkers = ["reply", "write", "draft", "translate", "summarize", "rephrase", "rewrite", "explain", "email", "message", "say ", " and ", " then "]
        if skipMarkers.contains(where: { lowerGoal.contains($0) }) {
            return nil
        }

        let entries = liveMenuEntriesForFrontApp()
        guard !entries.isEmpty else { return nil }

        let strippedGoal = stripCommandFiller(lowerGoal)
        guard strippedGoal.count >= 3 else { return nil }

        let goalStems = stemmedTokens(from: strippedGoal)
        guard !goalStems.isEmpty else { return nil }
        let goalStemPhrase = goalStems.joined(separator: " ")

        // 1. Exact stemmed leaf match ("add page number" -> "Page Numbers...")
        if let exact = entries.first(where: { stemmedTokens(from: $0.leafNormalized).joined(separator: " ") == goalStemPhrase }) {
            return exact.path
        }

        // 2. High-confidence stemmed token overlap
        let goalSet = Set(goalStems)
        var bestMatch: (entry: LiveMenuEntry, score: Double)?

        for entry in entries {
            let leafStems = Set(stemmedTokens(from: entry.leafNormalized))
            guard !leafStems.isEmpty else { continue }

            let overlap = goalSet.intersection(leafStems).count
            guard overlap > 0 else { continue }

            let recallGoal = Double(overlap) / Double(goalSet.count)
            let recallLeaf = Double(overlap) / Double(leafStems.count)
            let combined = (recallGoal * 0.55) + (recallLeaf * 0.45)

            if recallGoal >= 0.70 && recallLeaf >= 0.65 && (bestMatch == nil || combined > bestMatch!.score) {
                bestMatch = (entry, combined)
            }
        }

        return bestMatch?.entry.path
    }

    /// Returns candidate Menu Bar paths so the planner can pick direct menu commands instead of hunting through Ribbons.
    func candidateMenuPaths(for goal: String, limit: Int = 8) -> [[String]] {
        let strippedGoal = stripCommandFiller(normalize(goal))
        let goalSet = Set(stemmedTokens(from: strippedGoal))
        guard !goalSet.isEmpty else { return [] }

        let entries = liveMenuEntriesForFrontApp()
        var scored: [(path: [String], score: Int)] = []

        for entry in entries {
            let pathStems = Set(stemmedTokens(from: entry.pathNormalized))
            let overlap = goalSet.intersection(pathStems).count
            if overlap > 0 {
                scored.append((entry.path, overlap))
            }
        }

        return scored
            .sorted { $0.score > $1.score }
            .prefix(limit)
            .map(\.path)
    }

    private func liveMenuEntriesForFrontApp() -> [LiveMenuEntry] {
        let ownID = Bundle.main.bundleIdentifier
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier != ownID else {
            return []
        }

        if app.processIdentifier == cachedPID, Date().timeIntervalSince(cachedTimestamp) < 2.5 {
            return cachedEntries
        }

        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let rawBar = menuBarRef,
              CFGetTypeID(rawBar) == AXUIElementGetTypeID() else {
            return []
        }
        let menuBar = rawBar as! AXUIElement

        var collected: [LiveMenuEntry] = []
        guard let topMenus: [AXUIElement] = copyAttr(menuBar, kAXChildrenAttribute) else { return [] }

        for topItem in topMenus.dropFirst().prefix(11) {
            guard let title: String = copyAttr(topItem, kAXTitleAttribute), !title.isEmpty else { continue }
            if title == "Help" { continue }
            collectMenuChildren(from: topItem, prefix: [title], depth: 0, into: &collected)
        }

        cachedPID = app.processIdentifier
        cachedTimestamp = Date()
        cachedEntries = collected
        return collected
    }

    private func collectMenuChildren(from item: AXUIElement, prefix: [String], depth: Int, into output: inout [LiveMenuEntry]) {
        guard depth < 3, output.count < 320 else { return }
        guard let children: [AXUIElement] = copyAttr(item, kAXChildrenAttribute),
              let menuContainer = children.first,
              let subItems: [AXUIElement] = copyAttr(menuContainer, kAXChildrenAttribute) else { return }

        for sub in subItems {
            let enabled: Bool = copyAttr(sub, kAXEnabledAttribute) ?? true
            guard enabled, let rawTitle: String = copyAttr(sub, kAXTitleAttribute) else { continue }
            let cleanTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanTitle.isEmpty, cleanTitle != "-" else { continue }

            let newPath = prefix + [cleanTitle]
            if let subKids: [AXUIElement] = copyAttr(sub, kAXChildrenAttribute), !subKids.isEmpty {
                collectMenuChildren(from: sub, prefix: newPath, depth: depth + 1, into: &output)
            } else {
                let leaf = normalize(cleanTitle)
                let full = normalize(newPath.joined(separator: " "))
                output.append(LiveMenuEntry(path: newPath, leafNormalized: leaf, pathNormalized: full))
            }
        }
    }

    private func normalize(_ str: String) -> String {
        str.replacingOccurrences(of: "...", with: "")
            .replacingOccurrences(of: "…", with: "")
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func stripCommandFiller(_ str: String) -> String {
        var words = str.split(separator: " ").map(String.init)
        let fillers: Set<String> = [
            "please", "can", "you", "could", "would", "open", "toggle", "run", "do",
            "activate", "enable", "add", "insert", "put", "create", "make", "set",
            "change", "apply", "show", "use", "the", "a", "an", "for", "me", "to", "my"
        ]
        while let first = words.first, fillers.contains(first) {
            words.removeFirst()
        }
        return words.joined(separator: " ")
    }

    private func stemmedTokens(from normalized: String) -> [String] {
        normalized.split(separator: " ").map(String.init).compactMap { word in
            guard word.count > 2 else { return nil }
            if word.hasSuffix("ies") && word.count > 4 {
                return String(word.dropLast(3)) + "y"
            }
            if word.hasSuffix("s") && !word.hasSuffix("ss") && word.count > 3 {
                return String(word.dropLast())
            }
            return word
        }
    }

    private func copyAttr<T>(_ el: AXUIElement, _ attr: String) -> T? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref as? T
    }
}
