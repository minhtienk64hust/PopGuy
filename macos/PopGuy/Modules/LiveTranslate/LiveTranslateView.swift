// LiveTranslateView.swift
// PopGuy
//
// The subtitle panel: a row of controls over the running translation. Always
// dark, like subtitles, so it reads the same over any window.

import SwiftUI

struct LiveTranslateView: View {
    @ObservedObject var controller: LiveTranslateController
    @ObservedObject var session: LiveTranslateSession
    @ObservedObject var settings: SettingsStore
    let onClose: () -> Void

    private static let bottomID = "bottom"

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            controls
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.black.opacity(0.82))
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14))
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .environment(\.colorScheme, .dark)
    }

    // MARK: Controls

    private var controls: some View {
        HStack(spacing: 16) {
            HStack(spacing: 7) {
                Circle().fill(statusColor).frame(width: 7, height: 7)
                Text(statusText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)

            Spacer(minLength: 0)

            Menu {
                ForEach(TargetLanguage.allCases) { language in
                    Button(language.rawValue) { controller.choose(language) }
                }
            } label: {
                Text(controller.language.rawValue).font(.system(size: 12))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("Translate to")

            iconButton(
                settings.liveTranslateShowsOriginal ? "text.bubble.fill" : "text.bubble",
                settings.liveTranslateShowsOriginal ? "Hide original words" : "Show original words"
            ) { settings.liveTranslateShowsOriginal.toggle() }

            iconButton("doc.on.doc", "Copy translation") { controller.copyText() }
                .disabled(session.translation.isEmpty)

            if session.isRunning {
                iconButton("pause.fill", "Pause") { session.stop() }
            } else if controller.requirement == nil {
                iconButton("play.fill", "Resume") { controller.start() }
            }

            iconButton("xmark", "Stop and close", action: onClose)
        }
    }

    private func iconButton(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 16, height: 16)
        }
        .buttonStyle(RowIconButtonStyle())
        .accessibilityLabel(title)
        .hoverTooltip(title)
    }

    private var statusText: String {
        if controller.requirement != nil { return "Live Translate" }
        switch session.phase {
        case .stopped: return "Paused"
        case .connecting: return "Connecting\u{2026}"
        case .listening: return "Listening"
        case .reconnecting: return "Reconnecting\u{2026}"
        case .failed: return "Stopped"
        }
    }

    private var statusColor: Color {
        if controller.requirement != nil { return .gray }
        switch session.phase {
        case .stopped: return .gray
        case .connecting, .reconnecting: return .orange
        case .listening: return .green
        case .failed: return .red
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if let requirement = controller.requirement {
            requirementView(requirement)
        } else {
            subtitles
        }
    }

    private var subtitles: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(session.translation.lines) { line in
                        Text(line.text)
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(.white)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if case .failed(let message) = session.phase {
                        Text(message)
                            .font(.system(size: 13))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if session.translation.isEmpty {
                        Text("Subtitles appear here when someone speaks on this Mac.")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                    }
                    Color.clear.frame(height: 1).id(Self.bottomID)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
            .onChange(of: session.translation) { _ in proxy.scrollTo(Self.bottomID, anchor: .bottom) }
            .onChange(of: session.phase) { _ in proxy.scrollTo(Self.bottomID, anchor: .bottom) }
            .safeAreaInset(edge: .bottom, spacing: 0) { originalWords }
        }
    }

    /// The last words spoken, one line, cut at the front so the newest stay visible.
    @ViewBuilder
    private var originalWords: some View {
        if settings.liveTranslateShowsOriginal, let line = session.source.lines.last {
            Text(line.text)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(Color.black)
        }
    }

    private func requirementView(_ requirement: LiveTranslateRequirement) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView {
                Text(Self.explanation(of: requirement))
                    .font(.system(size: 13))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                Button(Self.buttonTitle(for: requirement)) { controller.resolveRequirement() }
                    .buttonStyle(PanelButtonStyle(height: 26, prominent: true))
                if requirement != .notice {
                    Button("Try again") { controller.start() }
                        .buttonStyle(PanelButtonStyle(height: 26))
                }
            }
            .font(.system(size: 12, weight: .medium))
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
    }

    static func explanation(of requirement: LiveTranslateRequirement) -> String {
        switch requirement {
        case .notice:
            return "Live Translate sends all the sound playing on this Mac to Google Gemini and shows the translation here. Your microphone is not included. With a free key, Google may use the sound to improve its products, so don't use it for confidential calls, and tell the other people first."
        case .geminiKey:
            return "Live Translate needs a Gemini API key. A free one from Google AI Studio works."
        case .screenRecording:
            return "macOS only lets PopGuy hear other apps when Screen & System Audio Recording is on for it. Turn PopGuy on in System Settings, then quit and reopen PopGuy."
        }
    }

    static func buttonTitle(for requirement: LiveTranslateRequirement) -> String {
        switch requirement {
        case .notice: return "Agree and start"
        case .geminiKey: return "Open Settings"
        case .screenRecording: return "Allow\u{2026}"
        }
    }
}
