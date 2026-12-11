import AppKit
import CoreImage
import Hub
import MLX
import MLXLMCommon
import MLXVLM
import ScreenCaptureKit
import Tokenizers

@MainActor
final class VisionEyes {
    static let shared = VisionEyes()

    private var container: ModelContainer?
    private let modelID = "mlx-community/Holo2-4B-4bit"

    private init() {}

    func captureMainDisplay() async -> CGImage? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
            return nil
        }
        let targetScreen = NSScreen.main ?? NSScreen.screens.first
        let activeDisplayID = (targetScreen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
        guard let display = content.displays.first(where: { $0.displayID == activeDisplayID }) ?? content.displays.first else {
            return nil
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = 768
        config.height = 480
        config.scalesToFit = true
        config.showsCursor = false
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    func locate(target description: String, onProgress: ((String) -> Void)? = nil) async throws -> CGPoint? {
        guard let cgImage = await captureMainDisplay() else { return nil }
        let model = try await loadModelContainer(onProgress: onProgress)
        let session = ChatSession(model, generateParameters: GenerateParameters(maxTokens: 64, temperature: 0.0))
        let prompt = """
        Localize the UI element "\(description)" on this macOS screen. \
        Output ONLY valid JSON {"x": int, "y": int} normalized to [0, 1000].
        """
        let response = try await session.respond(to: prompt, image: .ciImage(CIImage(cgImage: cgImage)))
        Memory.clearCache()
        guard let normalized = parseNormalizedPoint(from: response) else { return nil }
        return screenPoint(fromNormalized: normalized)
    }

    func unload() {
        container = nil
        Memory.clearCache()
    }

    private func loadModelContainer(onProgress: ((String) -> Void)?) async throws -> ModelContainer {
        if let container { return container }
        onProgress?("Loading Vision model…")
        let loaded = try await VLMModelFactory.shared.loadContainer(
            from: HFDownloader(),
            using: HFTokenizerLoader(),
            configuration: ModelConfiguration(id: modelID)
        ) { progress in
            let pct = Int((progress.fractionCompleted * 100).rounded())
            Task { @MainActor in onProgress?("Downloading Vision (\(pct)%)…") }
        }
        self.container = loaded
        return loaded
    }

    private func parseNormalizedPoint(from response: String) -> CGPoint? {
        let cleaned = response.replacingOccurrences(of: #"<think>[\s\S]*?</think>"#, with: "", options: .regularExpression)
        guard
            let jsonRange = cleaned.range(of: #"\{[^{}]*"x"[^{}]*"y"[^{}]*\}"#, options: .regularExpression),
            let data = String(cleaned[jsonRange]).data(using: .utf8),
            let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let rawX = (payload["x"] as? NSNumber)?.doubleValue,
            let rawY = (payload["y"] as? NSNumber)?.doubleValue
        else { return nil }
        return CGPoint(x: min(max(rawX, 0), 1000), y: min(max(rawY, 0), 1000))
    }

    private func screenPoint(fromNormalized point: CGPoint) -> CGPoint? {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return nil }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let originY = primaryHeight - screen.frame.maxY
        return CGPoint(
            x: (screen.frame.minX + (point.x / 1000.0) * screen.frame.width).rounded(),
            y: (originY + (point.y / 1000.0) * screen.frame.height).rounded()
        )
    }
}

private struct HFDownloader: Downloader {
    func download(id: String, revision: String?, matching patterns: [String], useLatest: Bool, progressHandler: @Sendable @escaping (Progress) -> Void) async throws -> URL {
        try await HubApi.shared.snapshot(from: Hub.Repo(id: id), revision: revision ?? "main", matching: patterns, progressHandler: progressHandler)
    }
}

private struct HFTokenizerLoader: TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        TokenizerBridge(base: try await AutoTokenizer.from(modelFolder: directory))
    }
}

private struct TokenizerBridge: MLXLMCommon.Tokenizer, @unchecked Sendable {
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
