
import Foundation
import Observation

enum MilestoneKind: String, Codable, Sendable {
    case writeNew
    case transformText
    case composeOrReply
    case fileBatch
    case systemOp
    case webSearch
    case runSkill
    case uiAction
    case askUser
}

enum MilestoneStatus: Codable, Sendable, Equatable {
    case pending
    case running
    case completed(String)
    case failed(String)
}

struct TaskMilestone: Codable, Sendable, Identifiable {
    let id: UUID
    let index: Int
    let kind: MilestoneKind
    let title: String
    let instruction: String
    let writeShape: String?
    let bold: Bool
    let italic: Bool
    let underline: Bool
    let isReply: Bool
    let emailRecipient: String?
    let fileSteps: [FileBatchStep]?
    let systemActionName: String?
    let systemActionValue: String?
    let skillID: String?
    let overrideText: String?
    let searchSite: String?
    var status: MilestoneStatus

    init(
        id: UUID = UUID(),
        index: Int,
        kind: MilestoneKind,
        title: String,
        instruction: String,
        writeShape: String? = nil,
        bold: Bool = false,
        italic: Bool = false,
        underline: Bool = false,
        isReply: Bool = false,
        emailRecipient: String? = nil,
        fileSteps: [FileBatchStep]? = nil,
        systemActionName: String? = nil,
        systemActionValue: String? = nil,
        skillID: String? = nil,
        overrideText: String? = nil,
        searchSite: String? = nil,
        status: MilestoneStatus = .pending
    ) {
        self.id = id
        self.index = index
        self.kind = kind
        self.title = title
        self.instruction = instruction
        self.writeShape = writeShape
        self.bold = bold
        self.italic = italic
        self.underline = underline
        self.isReply = isReply
        self.emailRecipient = emailRecipient
        self.fileSteps = fileSteps
        self.systemActionName = systemActionName
        self.systemActionValue = systemActionValue
        self.skillID = skillID
        self.overrideText = overrideText
        self.searchSite = searchSite
        self.status = status
    }
}

struct BlackboardArtifacts: Codable, Sendable {
    var workingText: String?
    var producedFreshText: Bool = false
    var createdFilePaths: [String] = []
    var lastCreatedFolderPath: String?
    var stepLogs: [String] = []
}

struct TaskSession: Codable, Sendable, Identifiable {
    let id: UUID
    let goal: String
    let targetAppName: String
    let targetAppPID: Int32?
    var milestones: [TaskMilestone]
    var artifacts: BlackboardArtifacts
    let createdAt: Date
}

@MainActor
@Observable
final class TaskBlackboard {
    static let shared = TaskBlackboard()

    private(set) var currentSession: TaskSession?
    let storageURL: URL

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let folder = appSupport.appendingPathComponent("IndeX", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.storageURL = folder.appendingPathComponent("last_session.json")
    }

    func startSession(
        goal: String,
        targetAppName: String,
        targetAppPID: Int32?,
        milestones: [TaskMilestone],
        initialSelectedText: String?
    ) {
        var artifacts = BlackboardArtifacts()
        if let initialSelectedText, !initialSelectedText.isEmpty {
            artifacts.workingText = initialSelectedText
        }
        currentSession = TaskSession(
            id: UUID(),
            goal: goal,
            targetAppName: targetAppName,
            targetAppPID: targetAppPID,
            milestones: milestones,
            artifacts: artifacts,
            createdAt: Date()
        )
        persist()
    }

    func updateMilestoneStatus(at index: Int, status: MilestoneStatus) {
        guard var session = currentSession, session.milestones.indices.contains(index) else { return }
        session.milestones[index].status = status
        currentSession = session
        persist()
    }

    func updateWorkingText(_ text: String, fresh: Bool) {
        guard var session = currentSession else { return }
        session.artifacts.workingText = text
        session.artifacts.producedFreshText = fresh
        currentSession = session
        persist()
    }

    func recordFiles(_ files: [String], lastFolder: String?) {
        guard var session = currentSession else { return }
        session.artifacts.createdFilePaths.append(contentsOf: files)
        if let lastFolder { session.artifacts.lastCreatedFolderPath = lastFolder }
        currentSession = session
        persist()
    }

    func appendLog(_ entry: String) {
        guard var session = currentSession else { return }
        session.artifacts.stepLogs.append(entry)
        currentSession = session
        persist()
    }

    private func persist() {
        guard let currentSession else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(currentSession) else { return }
        try? data.write(to: storageURL, options: .atomic)
    }
}
