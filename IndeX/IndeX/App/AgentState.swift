
import Foundation
import Observation

enum AgentPhase: Equatable, Sendable {
    case idle
    case listening
    case typingCommand
    case askingUser(String)
    case recording(String)
    case loadingAI(String)
    case thinking
    case acting(String)
    case ready(command: String)
    case stopped
    case error(String)
}

@MainActor
@Observable
final class AgentState {
    var phase: AgentPhase = .idle
    var isExpanded: Bool = false
    var liveTranscript: String = ""

    var isTextPromptOpen: Bool = false
    var textPromptInput: String = ""

    var isAwaitingUserReply: Bool = false
    var hudQuestion: String? = nil
    var isApprovalPrompt: Bool = false

    var hasNotch: Bool = false
    var notchWidth: CGFloat = 185
    var notchHeight: CGFloat = 0

    var accessibilityGranted: Bool = false
    var microphoneGranted: Bool = false
    var speechGranted: Bool = false
    var screenRecordingGranted: Bool = false
    var hotkeyListening: Bool = false

    var hasAccessibility: Bool {
        get { accessibilityGranted }
        set { accessibilityGranted = newValue }
    }

    var hasMicrophone: Bool {
        get { microphoneGranted }
        set { microphoneGranted = newValue }
    }

    var hasSpeech: Bool {
        get { speechGranted }
        set { speechGranted = newValue }
    }

    var hasSpeechRecognition: Bool {
        get { speechGranted }
        set { speechGranted = newValue }
    }

    var allPermissionsGranted: Bool {
        accessibilityGranted && microphoneGranted && speechGranted
    }

    var isRecordingSkill: Bool = false
    var recordingGoal: String = ""
    var recordedStepsCount: Int = 0
}
