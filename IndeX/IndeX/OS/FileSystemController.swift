
import AppKit
import Foundation

struct FileBatchStep: Codable, Sendable, Equatable {
    enum Action: String, Codable, Sendable {
        case createFolder = "create_folder"
        case createFile = "create_file"
        case rename = "rename"
        case move = "move"
        case trash = "trash"
        case openFolder = "open_folder"
    }

    let action: Action
    let name: String
    let directory: String
}

@MainActor
final class FileSystemController {
    static let shared = FileSystemController()
    private init() {}

    /// Executes an ordered file/folder batch atomically so folders are reused rather than duplicated (no MNO 2).
    func executeBatch(_ steps: [FileBatchStep]) async -> (success: Bool, message: String, createdFiles: [String], lastFolder: String?) {
        let initialActiveDir = await activeFinderDirectory()
        var currentFolderContext: URL? = nil
        var createdFiles: [String] = []
        var lastRevealedURL: URL? = nil
        var lastMessage = "Done"

        for step in steps {
            switch step.action {
            case .createFolder:
                let baseDir = resolveTargetDirectory(step.directory, relativeTo: initialActiveDir) ?? initialActiveDir
                var cleanName = sanitizeFilename(step.name)
                if cleanName.isEmpty { cleanName = "New Folder" }
                let folderURL = baseDir.appendingPathComponent(cleanName, isDirectory: true)

                if FileManager.default.fileExists(atPath: folderURL.path) {
                    currentFolderContext = folderURL
                    lastRevealedURL = folderURL
                    lastMessage = "Using folder \(folderURL.lastPathComponent)"
                } else {
                    do {
                        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
                        currentFolderContext = folderURL
                        lastRevealedURL = folderURL
                        lastMessage = "Created folder \(folderURL.lastPathComponent)"
                    } catch {
                        return (false, "Could not create folder \(cleanName)", createdFiles, currentFolderContext?.path)
                    }
                }

            case .createFile:
                let explicitDir = resolveTargetDirectory(step.directory, relativeTo: initialActiveDir)
                let baseDir = explicitDir ?? currentFolderContext ?? initialActiveDir
                var cleanName = sanitizeFilename(step.name)
                if cleanName.isEmpty || cleanName.lowercased() == "untitled" { cleanName = "Untitled.txt" }
                if (cleanName as NSString).pathExtension.isEmpty {
                    cleanName += ".txt"
                }
                let targetURL = uniqueFileURL(in: baseDir, preferredName: cleanName)
                if FileManager.default.createFile(atPath: targetURL.path, contents: Data()) {
                    createdFiles.append(targetURL.path)
                    lastRevealedURL = targetURL
                    lastMessage = "Created \(targetURL.lastPathComponent)"
                } else {
                    return (false, "Could not create \(cleanName)", createdFiles, currentFolderContext?.path)
                }

            case .rename:
                let targetToRename: URL?
                if let lastCreated = createdFiles.last {
                    targetToRename = URL(fileURLWithPath: lastCreated)
                } else {
                    targetToRename = (await selectedFinderItems()).first
                }
                guard let source = targetToRename else {
                    return (false, "Select a file or folder in Finder first", createdFiles, currentFolderContext?.path)
                }
                var cleanName = sanitizeFilename(step.name)
                guard !cleanName.isEmpty else { continue }
                let isDir = (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if !isDir && (cleanName as NSString).pathExtension.isEmpty && !source.pathExtension.isEmpty {
                    cleanName += ".\(source.pathExtension)"
                }
                let dest = source.deletingLastPathComponent().appendingPathComponent(cleanName)
                do {
                    try FileManager.default.moveItem(at: source, to: dest)
                    lastRevealedURL = dest
                    lastMessage = "Renamed to \(dest.lastPathComponent)"
                } catch {
                    return (false, "Rename failed: \(error.localizedDescription)", createdFiles, currentFolderContext?.path)
                }

            case .move:
                let sources: [URL]
                if !createdFiles.isEmpty {
                    sources = createdFiles.map { URL(fileURLWithPath: $0) }
                } else {
                    sources = await selectedFinderItems()
                }
                guard !sources.isEmpty else {
                    return (false, "Select item(s) in Finder first", createdFiles, currentFolderContext?.path)
                }

                let destQuery = step.directory.isEmpty ? step.name : step.directory
                if destQuery.lowercased() == "trash" || destQuery.lowercased() == "bin" {
                    let res = await trashItems(sources)
                    return (res.0, res.1, createdFiles, currentFolderContext?.path)
                }

                guard let destFolder = resolveTargetDirectory(destQuery, relativeTo: initialActiveDir) ?? currentFolderContext else {
                    return (false, "Could not find folder \"\(destQuery)\"", createdFiles, currentFolderContext?.path)
                }

                for src in sources where src.deletingLastPathComponent() != destFolder {
                    let dst = uniqueFileURL(in: destFolder, preferredName: src.lastPathComponent)
                    do {
                        try FileManager.default.moveItem(at: src, to: dst)
                        lastRevealedURL = dst
                    } catch {
                        return (false, "Move failed: \(error.localizedDescription)", createdFiles, currentFolderContext?.path)
                    }
                }
                lastMessage = "Moved to \(destFolder.lastPathComponent)"

            case .trash:
                let sources = await selectedFinderItems()
                guard !sources.isEmpty else {
                    return (false, "Select item(s) in Finder first", createdFiles, currentFolderContext?.path)
                }
                let res = await trashItems(sources)
                return (res.0, res.1, createdFiles, currentFolderContext?.path)

            case .openFolder:
                let query = step.directory.isEmpty ? step.name : step.directory
                if let folder = resolveTargetDirectory(query, relativeTo: initialActiveDir) {
                    NSWorkspace.shared.open(folder)
                    lastRevealedURL = nil
                    lastMessage = "Opened \(folder.lastPathComponent)"
                } else {
                    return (false, "Folder \"\(query)\" not found", createdFiles, currentFolderContext?.path)
                }
            }
        }

        if let lastRevealedURL {
            NSWorkspace.shared.activateFileViewerSelecting([lastRevealedURL])
        }
        return (true, lastMessage, createdFiles, currentFolderContext?.path)
    }

    private func resolveTargetDirectory(_ rawName: String, relativeTo activeDir: URL) -> URL? {
        let lower = rawName.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lower.isEmpty else { return nil }

        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        switch lower {
        case "desktop": return home.appendingPathComponent("Desktop", isDirectory: true)
        case "downloads", "download": return home.appendingPathComponent("Downloads", isDirectory: true)
        case "documents", "document": return home.appendingPathComponent("Documents", isDirectory: true)
        case "applications", "apps": return URL(fileURLWithPath: "/Applications", isDirectory: true)
        case "home": return home
        default: break
        }

        let clean = sanitizeFilename(rawName)
        let localCandidate = activeDir.appendingPathComponent(clean, isDirectory: true)
        if fm.fileExists(atPath: localCandidate.path) { return localCandidate }

        for searchRoot in [activeDir, home.appendingPathComponent("Documents"), home.appendingPathComponent("Desktop"), home.appendingPathComponent("Downloads")] {
            if let contents = try? fm.contentsOfDirectory(at: searchRoot, includingPropertiesForKeys: [.isDirectoryKey]) {
                if let match = contents.first(where: {
                    ((try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) &&
                    $0.lastPathComponent.lowercased() == lower
                }) {
                    return match
                }
            }
        }
        return nil
    }

    private func trashItems(_ items: [URL]) async -> (Bool, String) {
        var count = 0
        for item in items {
            do {
                try FileManager.default.trashItem(at: item, resultingItemURL: nil)
                count += 1
            } catch {
                return (false, "Could not move to Trash")
            }
        }
        return (true, "Moved \(count) item(s) to Trash")
    }

    private func activeFinderDirectory() async -> URL {
        let script = """
        tell application "Finder"
            try
                return POSIX path of (insertion location as alias)
            on error
                return POSIX path of (path to desktop folder as alias)
            end try
        end tell
        """
        let output = await runOsascript(script).trimmingCharacters(in: .whitespacesAndNewlines)
        if !output.isEmpty, FileManager.default.fileExists(atPath: output) {
            return URL(fileURLWithPath: output, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
    }

    private func selectedFinderItems() async -> [URL] {
        let script = """
        tell application "Finder"
            try
                set sel to selection
                set out to ""
                repeat with f in sel
                    set out to out & (POSIX path of (f as alias)) & linefeed
                end repeat
                return out
            on error
                return ""
            end try
        end tell
        """
        let output = await runOsascript(script)
        return output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { URL(fileURLWithPath: $0) }
    }

    private func uniqueFileURL(in directory: URL, preferredName: String) -> URL {
        let fm = FileManager.default
        var candidate = directory.appendingPathComponent(preferredName)
        if !fm.fileExists(atPath: candidate.path) { return candidate }

        let ns = preferredName as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        for idx in 2...50 {
            let nextName = ext.isEmpty ? "\(stem) \(idx)" : "\(stem) \(idx).\(ext)"
            candidate = directory.appendingPathComponent(nextName)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return directory.appendingPathComponent("\(UUID().uuidString.prefix(6))_\(preferredName)")
    }

    private func sanitizeFilename(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
    }

    private func runOsascript(_ script: String) async -> String {
        await Task.detached(priority: .userInitiated) {
            let pipe = Pipe()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
                process.waitUntilExit()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                return String(data: data, encoding: .utf8) ?? ""
            } catch {
                return ""
            }
        }.value
    }
}
