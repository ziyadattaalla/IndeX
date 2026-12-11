import SwiftUI

struct FloatingHUDView: View {
    @Bindable var state: AgentState
    var onSubmitPrompt: ((String) -> Void)?
    var onCancelPrompt: (() -> Void)?

    @FocusState private var isPromptFieldFocused: Bool

    private let islandSpring = Animation.spring(
        response: 0.48,
        dampingFraction: 0.84,
        blendDuration: 0.10
    )

    private var purePitchBlack: Color {
        Color(nsColor: NSColor(srgbRed: 0.015, green: 0.015, blue: 0.025, alpha: 1))
    }

    private var topClearance: CGFloat {
        state.hasNotch ? max(30, state.notchHeight) : 10
    }

    private var collapsedWidth: CGFloat {
        state.hasNotch ? state.notchWidth : 185
    }

    private var expandedWidth: CGFloat {
        if state.isTextPromptOpen { return 468 }
        let characterCount = displayText.count
        let dynamicBoost = CGFloat(max(0, characterCount - 20)) * 3.0
        return min(468, max(340, 340 + dynamicBoost))
    }

    private var isMultiline: Bool {
        state.hudQuestion != nil || (!state.isTextPromptOpen && displayText.count > 44)
    }

    private var isActiveMotionPhase: Bool {
        switch state.phase {
        case .listening, .loadingAI, .thinking, .acting, .askingUser:
            return true
        default:
            return false
        }
    }

    private var islandShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: state.hasNotch ? 0 : 16,
            bottomLeadingRadius: isMultiline ? 24 : 21,
            bottomTrailingRadius: isMultiline ? 24 : 21,
            topTrailingRadius: state.hasNotch ? 0 : 16,
            style: .continuous
        )
    }

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                Spacer()
                    .frame(height: topClearance)

                if state.isTextPromptOpen {
                    VStack(alignment: .leading, spacing: 9) {
                        if let question = state.hudQuestion {
                            HStack(alignment: .top, spacing: 10) {
                                SiriWaveformView(phase: state.phase)
                                    .frame(width: 24, height: 22)
                                    .fixedSize()
                                    .padding(.top, 1)

                                Text(question)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(Color(red: 0.72, green: 0.62, blue: 1.0))
                                    .lineLimit(3)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }

                        HStack(spacing: 10) {
                            if state.hudQuestion == nil {
                                SiriWaveformView(phase: state.phase)
                                    .frame(width: 24, height: 22)
                                    .fixedSize()
                            }

                            TextField(
                                state.isApprovalPrompt
                                    ? "Press Enter to approve, or type changes…"
                                    : (state.hudQuestion != nil ? "Reply by typing or hold Right ⌥…" : "Ask IndeX anything… (Enter to run, Esc to cancel)"),
                                text: $state.textPromptInput
                            )
                            .textFieldStyle(.plain)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color.white)
                            .focused($isPromptFieldFocused)
                            .onSubmit {
                                let cmd = state.textPromptInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                if state.isApprovalPrompt && cmd.isEmpty {
                                    onSubmitPrompt?("approve")
                                } else if cmd.isEmpty {
                                    onCancelPrompt?()
                                } else {
                                    onSubmitPrompt?(cmd)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            if state.isApprovalPrompt {
                                Button("Approve") {
                                    onSubmitPrompt?("approve")
                                }
                                .buttonStyle(HUDLuxuryButtonStyle(isPrimary: true))

                                Button("Cancel") {
                                    onCancelPrompt?()
                                }
                                .buttonStyle(HUDLuxuryButtonStyle(isPrimary: false))
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .transition(.opacity)
                } else {
                    HStack(alignment: isMultiline ? .top : .center, spacing: 12) {
                        SiriWaveformView(phase: state.phase)
                            .frame(width: 24, height: 22)
                            .fixedSize()
                            .padding(.top, isMultiline ? 2 : 0)

                        Text(displayText)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(textColor)
                            .lineLimit(4)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentTransition(.opacity)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, isMultiline ? 11 : 0)
                    .frame(minHeight: 40)
                }
            }
            .frame(width: state.isExpanded ? expandedWidth : collapsedWidth)
            .background(purePitchBlack)
            .clipShape(islandShape)
            .overlay(bottomLuminousRim)
            .shadow(color: Color.black.opacity(0.50), radius: 18, x: 0, y: 9)
            .shadow(
                color: isActiveMotionPhase ? Color(red: 0.56, green: 0.36, blue: 0.98).opacity(0.20) : Color.clear,
                radius: 16,
                x: 0,
                y: 6
            )
            .scaleEffect(
                x: state.isExpanded ? 1.0 : 0.72,
                y: state.isExpanded ? 1.0 : 0.65,
                anchor: .top
            )
            .blur(radius: state.isExpanded ? 0 : 4)
            .opacity(state.isExpanded ? 1.0 : 0.0)
            .animation(islandSpring, value: state.isExpanded)
            .animation(islandSpring, value: expandedWidth)
            .animation(islandSpring, value: isMultiline)
            .animation(.easeInOut(duration: 0.25), value: displayText)
            .onChange(of: state.isTextPromptOpen) { _, open in
                if open {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        isPromptFieldFocused = true
                    }
                } else {
                    isPromptFieldFocused = false
                }
            }
        }
        .frame(width: 500, height: 240, alignment: .top)
    }

    private var bottomLuminousRim: some View {
        islandShape
            .strokeBorder(
                LinearGradient(
                    colors: isActiveMotionPhase
                        ? [
                            Color(red: 0.74, green: 0.54, blue: 1.00).opacity(0.32),
                            Color(red: 0.52, green: 0.36, blue: 0.96).opacity(0.24),
                            Color(red: 1.00, green: 0.30, blue: 0.56).opacity(0.28)
                        ]
                        : [Color.white.opacity(0.10), Color.white.opacity(0.08)],
                    startPoint: .leading,
                    endPoint: .trailing
                ),
                lineWidth: 1
            )
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .clear, location: 0.45),
                        .init(color: .white, location: 0.82),
                        .init(color: .white, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
    }

    private var displayText: String {
        switch state.phase {
        case .listening:
            return state.liveTranscript.isEmpty ? "Listening…" : state.liveTranscript
        case .typingCommand:
            return "Ask IndeX…"
        case .askingUser(let q):
            return q
        case .recording(let status):
            return status
        case .loadingAI(let status):
            return status
        case .thinking:
            return "Thinking…"
        case .acting(let status):
            return status
        case .ready(let command):
            return command
        case .stopped:
            return "Stopped"
        case .error(let message):
            return message
        case .idle:
            return ""
        }
    }

    private var textColor: Color {
        switch state.phase {
        case .listening:
            return state.liveTranscript.isEmpty ? Color.white.opacity(0.50) : Color.white.opacity(0.96)
        case .typingCommand, .askingUser:
            return Color(red: 0.74, green: 0.62, blue: 1.0)
        case .recording:
            return Color(red: 1.0, green: 0.44, blue: 0.44)
        case .loadingAI, .thinking, .acting:
            return Color.white.opacity(0.92)
        case .ready:
            return Color.white
        case .stopped:
            return Color.red.opacity(0.95)
        case .error:
            return Color.orange
        case .idle:
            return Color.white.opacity(0.5)
        }
    }
}

private struct HUDLuxuryButtonStyle: ButtonStyle {
    let isPrimary: Bool

    func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration, isPrimary: isPrimary)
    }

    private struct BodyView: View {
        let configuration: Configuration
        let isPrimary: Bool
        @State private var isHovered: Bool = false

        var body: some View {
            configuration.label
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.white.opacity(isPrimary ? 1.0 : 0.86))
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background {
                    if isPrimary {
                        Capsule(style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.56, green: 0.39, blue: 0.97),
                                        Color(red: 0.96, green: 0.32, blue: 0.58)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                    } else {
                        Capsule(style: .continuous)
                            .fill(Color.white.opacity(isHovered ? 0.16 : 0.10))
                    }
                }
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(isHovered ? 0.28 : 0.14), lineWidth: 0.75)
                )
                .shadow(
                    color: isPrimary ? Color(red: 0.56, green: 0.39, blue: 0.97).opacity(isHovered ? 0.40 : 0.22) : Color.clear,
                    radius: 8,
                    x: 0,
                    y: 3
                )
                .scaleEffect(configuration.isPressed ? 0.94 : (isHovered ? 1.03 : 1.0))
                .animation(.spring(response: 0.24, dampingFraction: 0.72), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.15), value: isHovered)
                .onHover { hovering in
                    isHovered = hovering
                }
        }
    }
}

private struct SiriWaveformView: View {
    let phase: AgentPhase

    private var isAnimated: Bool {
        switch phase {
        case .listening, .recording, .loadingAI, .thinking, .acting, .askingUser:
            return true
        default:
            return false
        }
    }

    private var barGradient: LinearGradient {
        switch phase {
        case .listening:
            return LinearGradient(
                colors: [Color.white, Color(red: 0.55, green: 0.85, blue: 1.0)],
                startPoint: .top,
                endPoint: .bottom
            )
        case .recording:
            return LinearGradient(
                colors: [Color(red: 1.0, green: 0.3, blue: 0.3), Color(red: 1.0, green: 0.55, blue: 0.4)],
                startPoint: .top,
                endPoint: .bottom
            )
        case .loadingAI, .thinking, .acting, .typingCommand, .askingUser:
            return LinearGradient(
                colors: [
                    Color(red: 0.74, green: 0.54, blue: 1.00),
                    Color(red: 1.00, green: 0.34, blue: 0.60)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        case .ready:
            return LinearGradient(
                colors: [Color(red: 0.42, green: 0.96, blue: 0.72), Color(red: 0.32, green: 0.84, blue: 0.96)],
                startPoint: .top,
                endPoint: .bottom
            )
        case .stopped:
            return LinearGradient(
                colors: [Color.red, Color.orange],
                startPoint: .top,
                endPoint: .bottom
            )
        case .error:
            return LinearGradient(
                colors: [Color.orange, Color.yellow],
                startPoint: .top,
                endPoint: .bottom
            )
        case .idle:
            return LinearGradient(
                colors: [Color.white.opacity(0.45), Color.white.opacity(0.25)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    var body: some View {
        if case .recording = phase {
            TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
                let pulse = (sin(context.date.timeIntervalSinceReferenceDate * 4.5) + 1.0) * 0.5
                Circle()
                    .fill(Color(red: 1.0, green: 0.28, blue: 0.28))
                    .frame(width: 9.5 + CGFloat(pulse) * 3.5, height: 9.5 + CGFloat(pulse) * 3.5)
                    .shadow(color: Color.red.opacity(0.5), radius: 5)
            }
        } else if case .ready = phase {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(barGradient)
                .transition(.scale.combined(with: .opacity))
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 120.0, paused: !isAnimated)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                HStack(alignment: .center, spacing: 2.6) {
                    ForEach(0..<5, id: \.self) { index in
                        Capsule(style: .continuous)
                            .fill(barGradient)
                            .frame(width: 2.2, height: barHeight(index: index, time: t))
                    }
                }
                .frame(width: 24, height: 22, alignment: .center)
                .clipped()
            }
        }
    }

    private func barHeight(index: Int, time: TimeInterval) -> CGFloat {
        switch phase {
        case .listening, .loadingAI, .thinking, .acting, .askingUser:
            let phaseShift = Double(index) * 1.15
            let speed = index == 2 ? 6.8 : (index == 1 || index == 3 ? 5.9 : 5.1)
            let wave = (sin(time * speed + phaseShift) + 1.0) * 0.5
            let centerBoost: CGFloat = index == 2 ? 17.0 : ((index == 1 || index == 3) ? 13.5 : 9.5)
            let minH: CGFloat = index == 2 ? 5.0 : 3.5
            return minH + CGFloat(wave) * (centerBoost - minH)
        case .typingCommand:
            return index == 2 ? 12.0 : ((index == 1 || index == 3) ? 8.5 : 5.5)
        case .ready:
            return 10.0
        case .stopped:
            return 7.5
        case .error:
            return 7.5
        case .idle:
            return 4.0
        case .recording:
            return 10.0
        }
    }
}
