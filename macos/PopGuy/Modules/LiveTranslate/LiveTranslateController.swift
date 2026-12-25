// LiveTranslateController.swift
// PopGuy
//
// Owns the Live Translate subtitle panel: checks what it needs before it can
// listen (agreement, Gemini key, Screen Recording), then runs the session.

import AppKit
import Combine
import SwiftUI

/// What stands between the user and the subtitles; the panel explains it with a button.
nonisolated enum LiveTranslateRequirement: Equatable {
    /// First use: say that the sound goes to Google.
    case notice
    case geminiKey
    case screenRecording

    /// The first thing missing, or `nil` when it can start.
    static func missing(noticeAccepted: Bool, hasKey: Bool, canRecord: Bool) -> LiveTranslateRequirement? {
        if !noticeAccepted { return .notice }
        if !hasKey { return .geminiKey }
        if !canRecord { return .screenRecording }
        return nil
    }
}

@MainActor
final class LiveTranslateController: ObservableObject {
    @Published private(set) var requirement: LiveTranslateRequirement?
    @Published private(set) var language: TargetLanguage

    let session: LiveTranslateSession
    let settings: SettingsStore

    private let keychain: KeychainManager
    private let permission: ScreenRecordingPermission
    private let onOpenProviderSettings: () -> Void
    private var panel: FloatingPanel?

    var isOpen: Bool { panel?.isVisible ?? false }

    init(
        settings: SettingsStore,
        keychain: KeychainManager,
        permission: ScreenRecordingPermission,
        session: LiveTranslateSession? = nil,
        onOpenProviderSettings: @escaping () -> Void
    ) {
        self.settings = settings
        self.keychain = keychain
        self.permission = permission
        self.session = session ?? LiveTranslateSession(audio: SystemAudioCapture())
        self.onOpenProviderSettings = onOpenProviderSettings
        language = TargetLanguage(bcp47: settings.defaultTargetLanguage)
    }

    func toggle() {
        if isOpen { close() } else { open() }
    }

    func open() {
        // The text of an earlier meeting must not show up in this one.
        session.clearText()
        let panel = self.panel ?? makePanel()
        self.panel = panel
        // Never takes the keyboard: the meeting app keeps it.
        panel.orderFrontRegardless()
        start()
    }

    func close() {
        session.stop()
        panel?.orderOut(nil)
    }

    // MARK: Panel actions

    /// Starts listening, or shows what is missing first.
    func start() {
        permission.refresh()
        // Read the key only once it is needed: reading can bring up a Keychain prompt.
        let key = settings.liveTranslateNoticeAccepted ? keychain.key(for: .gemini) ?? "" : ""
        requirement = .missing(
            noticeAccepted: settings.liveTranslateNoticeAccepted,
            hasKey: !key.isEmpty,
            canRecord: permission.isGranted
        )
        guard requirement == nil else { return }
        session.start(apiKey: key, languageCode: language.bcp47)
    }

    func resolveRequirement() {
        switch requirement {
        case .notice:
            settings.liveTranslateNoticeAccepted = true
            start()
        case .geminiKey:
            onOpenProviderSettings()
        case .screenRecording:
            // The first request shows the macOS prompt and lists PopGuy in the pane; later ones do nothing.
            if permission.request() {
                start()
            } else {
                permission.openSystemSettings()
            }
        case nil:
            break
        }
    }

    func choose(_ language: TargetLanguage) {
        self.language = language
        session.changeLanguage(to: language.bcp47)
    }

    func copyText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(session.translation.text, forType: .string)
    }

    // MARK: Panel

    private func makePanel() -> FloatingPanel {
        let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let frame = Self.initialFrame(in: screen)
        let panel = FloatingPanel(contentRect: frame, styleMask: [], backing: .buffered, defer: false)
        panel.styleMask.insert(.resizable)
        panel.hasShadow = true
        panel.contentMinSize = NSSize(width: 360, height: 120)
        let hosting = NSHostingView(rootView: LiveTranslateView(
            controller: self, session: session, settings: settings, onClose: { [weak self] in self?.close() }
        ))
        // The panel sets the size, the text fills it.
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        hosting.frame = NSRect(origin: .zero, size: frame.size)
        panel.contentView = hosting
        panel.setFrame(frame, display: false)
        return panel
    }

    /// Bottom center of the screen, where subtitles usually are.
    nonisolated static func initialFrame(in screen: NSRect) -> NSRect {
        let size = NSSize(width: min(720, screen.width - 40), height: min(190, screen.height - 40))
        return NSRect(x: screen.midX - size.width / 2, y: screen.minY + 40, width: size.width, height: size.height)
    }
}
