import AppKit
import SwiftUI

struct MenuBarContentView: View {
    let state: AgentState
    let permissionManager: PermissionManager
    let onRetryHotkey: () -> Void
    let onOpenCommandBar: () -> Void
    let onStartTeaching: (String) -> Void
    let onFinishTeaching: () -> Void

    @State private var newSkillCommand: String = ""
    @State private var expandedSkillID: String?
    @State private var hoveredSkillID: String?
    @State private var logoRevealed: Bool = false
    @State private var shimmerPhase: CGFloat = -1.0
    @State private var contentVisible: Bool = false

    private let accentPurple = Color(red: 0.56, green: 0.39, blue: 0.97)
    private let accentPink = Color(red: 0.96, green: 0.32, blue: 0.58)

    private var isSkillNameEmpty: Bool {
        newSkillCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Top Luxury Brand Header
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center) {
                    IndeXWordmarkReveal(isRevealed: logoRevealed, shimmerPhase: shimmerPhase)
                    Spacer()
                    Button {
                        onOpenCommandBar()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text("Ask IndeX")
                        }
                    }
                    .buttonStyle(LuxuryButtonStyle(variant: .primaryGradient(accentPurple, accentPink)))
                }

                Text("Hold Right ⌥ to speak  •  Double-tap Right ⌥ to type")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(Color.secondary.opacity(0.85))
                    .opacity(contentVisible ? 1.0 : 0.0)
            }

            // Teach IndeX Frosted Card
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(state.isRecordingSkill ? Color.red : accentPink)
                        .frame(width: 6, height: 6)
                        .shadow(color: (state.isRecordingSkill ? Color.red : accentPink).opacity(0.6), radius: 4)
                    Text("Teach IndeX")
                        .font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    Text("Watch Once")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.secondary)
                }

                if state.isRecordingSkill {
                    HStack {
                        Text("Recording \"\(state.recordingGoal)\" • \(state.recordedStepsCount) steps")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.red)
                            .lineLimit(1)
                        Spacer()
                        Button("Save Skill") {
                            onFinishTeaching()
                        }
                        .buttonStyle(LuxuryButtonStyle(variant: .destructive))
                    }
                } else {
                    HStack(spacing: 8) {
                        TextField("Name a workflow (e.g. Export as PDF)", text: $newSkillCommand)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6.5)
                            .background(Color.primary.opacity(0.05))
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
                            )

                        Button("Record") {
                            let goal = newSkillCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !goal.isEmpty else { return }
                            newSkillCommand = ""
                            onStartTeaching(goal)
                        }
                        .buttonStyle(
                            LuxuryButtonStyle(
                                variant: .primaryGradient(accentPurple, accentPink),
                                isDisabled: isSkillNameEmpty
                            )
                        )
                        .disabled(isSkillNameEmpty)
                    }
                }
            }
            .padding(11)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
            )
            .opacity(contentVisible ? 1.0 : 0.0)
            .offset(y: contentVisible ? 0 : 4)

            // Saved Workflows Section
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Text("Saved Workflows")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.secondary)
                    Spacer()
                    if !SkillCache.shared.allSkills.isEmpty {
                        Button("Clear All") {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                                expandedSkillID = nil
                                SkillCache.shared.clearAllTaughtSkills()
                            }
                        }
                        .buttonStyle(LuxuryMiniTextButtonStyle(tint: Color.red.opacity(0.85)))
                    }
                    Button("JSON") {
                        NSWorkspace.shared.activateFileViewerSelecting([SkillCache.shared.storageURL])
                    }
                    .buttonStyle(LuxuryMiniTextButtonStyle(tint: accentPurple))
                }

                if SkillCache.shared.sortedAppSections.isEmpty {
                    Text("Recorded workflows will appear here automatically.")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.secondary.opacity(0.65))
                        .padding(.vertical, 6)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 9) {
                            ForEach(SkillCache.shared.sortedAppSections, id: \.app) { section in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(section.app.uppercased())
                                        .font(.system(size: 9.5, weight: .bold))
                                        .tracking(0.6)
                                        .foregroundStyle(accentPurple.opacity(0.9))

                                    ForEach(section.skills) { skill in
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack(spacing: 8) {
                                                Button {
                                                    withAnimation(.spring(response: 0.36, dampingFraction: 0.84)) {
                                                        expandedSkillID = (expandedSkillID == skill.id) ? nil : skill.id
                                                    }
                                                } label: {
                                                    HStack(spacing: 5) {
                                                        Image(systemName: expandedSkillID == skill.id ? "chevron.down" : "chevron.right")
                                                            .font(.system(size: 9.5, weight: .semibold))
                                                            .foregroundStyle(Color.secondary)
                                                        Text(skill.title)
                                                            .font(.system(size: 12, weight: .medium))
                                                            .lineLimit(1)
                                                            .truncationMode(.tail)
                                                        Text("\(skill.recordedSteps.count)")
                                                            .font(.system(size: 10, weight: .semibold))
                                                            .foregroundStyle(Color.secondary)
                                                            .padding(.horizontal, 5)
                                                            .padding(.vertical, 1)
                                                            .background(Color.primary.opacity(0.06))
                                                            .clipShape(Capsule())
                                                    }
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                    .contentShape(Rectangle())
                                                }
                                                .buttonStyle(.plain)

                                                Button {
                                                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                                                        if expandedSkillID == skill.id {
                                                            expandedSkillID = nil
                                                        }
                                                        SkillCache.shared.deleteSkill(id: skill.id)
                                                    }
                                                } label: {
                                                    Image(systemName: "trash")
                                                        .font(.system(size: 11))
                                                        .foregroundStyle(Color.red.opacity(0.85))
                                                        .frame(width: 24, height: 22)
                                                        .contentShape(Rectangle())
                                                }
                                                .buttonStyle(.plain)
                                            }

                                            if expandedSkillID == skill.id, !skill.recordedSteps.isEmpty {
                                                VStack(alignment: .leading, spacing: 3) {
                                                    ForEach(Array(skill.recordedSteps.enumerated()), id: \.offset) { index, step in
                                                        HStack {
                                                            Text("\(index + 1). \(step.humanDescription)")
                                                                .font(.system(size: 11))
                                                                .foregroundStyle(Color.secondary)
                                                                .lineLimit(1)
                                                            Spacer()
                                                            Button {
                                                                withAnimation(.easeOut(duration: 0.2)) {
                                                                    SkillCache.shared.removeStep(skillID: skill.id, at: index)
                                                                }
                                                            } label: {
                                                                Image(systemName: "xmark.circle.fill")
                                                                    .font(.system(size: 11))
                                                                    .foregroundStyle(Color.secondary.opacity(0.75))
                                                            }
                                                            .buttonStyle(.plain)
                                                        }
                                                    }
                                                }
                                                .padding(.leading, 14)
                                                .padding(.vertical, 3)
                                                .transition(.opacity.combined(with: .move(edge: .top)))
                                            }
                                        }
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 7)
                                        .background(
                                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                .fill(hoveredSkillID == skill.id ? Color.primary.opacity(0.08) : Color.primary.opacity(0.045))
                                        )
                                        .onHover { hovering in
                                            withAnimation(.easeInOut(duration: 0.16)) {
                                                hoveredSkillID = hovering ? skill.id : nil
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 150)
                }
            }
            .opacity(contentVisible ? 1.0 : 0.0)
            .offset(y: contentVisible ? 0 : 4)

            // Minimal Luxury Permissions Card
            VStack(alignment: .leading, spacing: 6) {
                statusRow("Accessibility", granted: state.accessibilityGranted, optional: false)
                statusRow("Microphone", granted: state.microphoneGranted, optional: false)
                statusRow("On-Device Speech", granted: state.speechGranted, optional: false)
                statusRow("Screen Vision OCR", granted: state.screenRecordingGranted, optional: true)
                statusRow("Global Hotkey", granted: state.hotkeyListening, optional: false)
            }
            .padding(10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            )
            .opacity(contentVisible ? 1.0 : 0.0)

            HStack(spacing: 8) {
                if !state.accessibilityGranted || !state.microphoneGranted || !state.speechGranted {
                    Button("Grant Access") {
                        Task { await permissionManager.requestAllPermissions() }
                    }
                    .buttonStyle(LuxuryButtonStyle(variant: .subtleGlass))
                }
                if !state.screenRecordingGranted {
                    Button("Enable OCR") {
                        permissionManager.requestScreenRecording()
                    }
                    .buttonStyle(LuxuryButtonStyle(variant: .subtleGlass))
                }
                if !state.hotkeyListening {
                    Button("Retry Hotkey") {
                        onRetryHotkey()
                    }
                    .buttonStyle(LuxuryButtonStyle(variant: .subtleGlass))
                }
                Spacer()
                Button("Quit IndeX") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(LuxuryMiniTextButtonStyle(tint: Color.secondary))
            }
            .opacity(contentVisible ? 1.0 : 0.0)
        }
        .padding(16)
        .frame(width: 364)
        .onAppear {
            permissionManager.refreshStatuses()
            logoRevealed = false
            contentVisible = false
            shimmerPhase = -1.0

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                withAnimation(.timingCurve(0.26, 0.08, 0.24, 1.0, duration: 1.85)) {
                    logoRevealed = true
                }
                withAnimation(.easeOut(duration: 0.55).delay(0.12)) {
                    contentVisible = true
                }
                withAnimation(.easeInOut(duration: 1.5).delay(0.55)) {
                    shimmerPhase = 1.6
                }
            }
        }
        .onDisappear {
            logoRevealed = false
            contentVisible = false
            shimmerPhase = -1.0
        }
    }

    private func statusRow(_ title: String, granted: Bool, optional: Bool) -> some View {
        HStack {
            Circle()
                .fill(granted ? Color.green : (optional ? Color.secondary.opacity(0.45) : Color.orange))
                .frame(width: 6.5, height: 6.5)
                .shadow(color: granted ? Color.green.opacity(0.55) : Color.clear, radius: 3)
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
            Spacer()
            Text(granted ? "Ready" : (optional ? "Optional" : "Required"))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(granted ? Color.secondary : (optional ? Color.secondary.opacity(0.6) : Color.orange))
        }
    }
}

// MARK: - Bespoke Apple-Luxury Button Styles

private struct LuxuryButtonStyle: ButtonStyle {
    enum Variant {
        case primaryGradient(Color, Color)
        case destructive
        case subtleGlass
    }

    let variant: Variant
    var isDisabled: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        LuxuryButtonBody(configuration: configuration, variant: variant, isDisabled: isDisabled)
    }

    private struct LuxuryButtonBody: View {
        let configuration: Configuration
        let variant: Variant
        let isDisabled: Bool
        @State private var isHovered: Bool = false

        private var labelColor: Color {
            switch variant {
            case .primaryGradient, .destructive:
                return isDisabled ? Color.secondary : Color.white
            case .subtleGlass:
                return Color.primary.opacity(0.88)
            }
        }

        private var shadowColor: Color {
            guard !isDisabled else { return Color.clear }
            switch variant {
            case .primaryGradient(let start, _):
                return start.opacity(isHovered ? 0.36 : 0.22)
            case .destructive:
                return Color.red.opacity(isHovered ? 0.34 : 0.20)
            case .subtleGlass:
                return Color.black.opacity(isHovered ? 0.12 : 0.06)
            }
        }

        @ViewBuilder
        private var backgroundFill: some View {
            switch variant {
            case .primaryGradient(let start, let end):
                if isDisabled {
                    Capsule(style: .continuous)
                        .fill(Color.secondary.opacity(0.14))
                } else {
                    Capsule(style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [start, end],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                }
            case .destructive:
                Capsule(style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(red: 0.96, green: 0.28, blue: 0.32), Color(red: 0.85, green: 0.18, blue: 0.25)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            case .subtleGlass:
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(isHovered ? 0.10 : 0.055))
            }
        }

        var body: some View {
            configuration.label
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(labelColor)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(backgroundFill)
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(isHovered ? 0.32 : 0.20), Color.white.opacity(0.04)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.75
                        )
                )
                .clipShape(Capsule(style: .continuous))
                .shadow(color: shadowColor, radius: isHovered ? 10 : 6, x: 0, y: isHovered ? 4 : 2)
                .scaleEffect(configuration.isPressed ? 0.94 : (isHovered && !isDisabled ? 1.025 : 1.0))
                .opacity(isDisabled ? 0.55 : (configuration.isPressed ? 0.90 : 1.0))
                .animation(.spring(response: 0.25, dampingFraction: 0.72), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.16), value: isHovered)
                .onHover { hovering in
                    isHovered = hovering
                }
        }
    }
}

private struct LuxuryMiniTextButtonStyle: ButtonStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        MiniBody(configuration: configuration, tint: tint)
    }

    private struct MiniBody: View {
        let configuration: Configuration
        let tint: Color
        @State private var isHovered: Bool = false

        var body: some View {
            configuration.label
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(tint.opacity(isHovered ? 1.0 : 0.85))
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(
                    Capsule(style: .continuous)
                        .fill(isHovered ? tint.opacity(0.12) : Color.clear)
                )
                .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
                .animation(.spring(response: 0.24, dampingFraction: 0.75), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.14), value: isHovered)
                .onHover { hovering in
                    isHovered = hovering
                }
        }
    }
}

private struct IndeXWordmarkReveal: View {
    let isRevealed: Bool
    let shimmerPhase: CGFloat

    private var wordmarkGradient: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: Color(red: 0.76, green: 0.56, blue: 1.00), location: 0.00),
                .init(color: Color(red: 0.54, green: 0.37, blue: 0.97), location: 0.44),
                .init(color: Color(red: 0.90, green: 0.34, blue: 0.77), location: 0.76),
                .init(color: Color(red: 1.00, green: 0.31, blue: 0.57), location: 1.00)
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    var body: some View {
        ZStack(alignment: .leading) {
            Text("IndeX")
                .font(.system(size: 29, weight: .black, design: .default))
                .tracking(-0.8)
                .foregroundStyle(wordmarkGradient)
                .overlay {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .white.opacity(0.38), location: 0.5),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 44)
                    .offset(x: shimmerPhase * 95)
                    .mask {
                        Text("IndeX")
                            .font(.system(size: 29, weight: .black, design: .default))
                            .tracking(-0.8)
                    }
                    .allowsHitTesting(false)
                }
                .shadow(color: Color(red: 0.60, green: 0.38, blue: 1.00).opacity(isRevealed ? 0.30 : 0.0), radius: 12, x: -3, y: 1)
                .shadow(color: Color(red: 1.00, green: 0.32, blue: 0.58).opacity(isRevealed ? 0.22 : 0.0), radius: 12, x: 5, y: 1)
        }
        .scaleEffect(isRevealed ? 1.0 : 0.97, anchor: .leading)
        .opacity(isRevealed ? 1.0 : 0.0)
        .mask(alignment: .leading) {
            HStack(spacing: 0) {
                Color.white
                    .frame(width: 145)
                LinearGradient(
                    colors: [.white, .white.opacity(0.45), .clear],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: 92)
            }
            .offset(x: isRevealed ? 0 : -237)
        }
        .frame(height: 34, alignment: .leading)
    }
}
