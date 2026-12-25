// LiveTranslateSession.swift
// PopGuy
//
// Live subtitles: sends the Mac's sound to Gemini Live Translate and collects
// the translation. Survives the server's connection limits by opening the next
// connection before the old one ends, and reconnects when the network drops.

import Combine
import Foundation

@MainActor
final class LiveTranslateSession: ObservableObject {
    enum Phase: Equatable {
        case stopped
        case connecting
        case listening
        case reconnecting
        case failed(String)
    }

    @Published private(set) var phase: Phase = .stopped
    @Published private(set) var translation = LiveTranscript()
    @Published private(set) var source = LiveTranscript()

    var isRunning: Bool {
        switch phase {
        case .connecting, .listening, .reconnecting: return true
        case .stopped, .failed: return false
        }
    }

    typealias MakeConnection = (_ apiKey: String, _ targetLanguageCode: String) -> any LiveTranslateConnecting

    private let audio: any LiveAudioSource
    private let makeConnection: MakeConnection
    /// Waits between failed attempts; after the last one the session gives up.
    private let retryDelays: [Duration]
    /// How long a replaced connection may still deliver the end of a sentence.
    private let drainTime: Duration
    /// A connection the server closes after this long without sound gets silence before that.
    private let keepAliveInterval: Duration

    private var apiKey = ""
    private var languageCode = ""
    private var connection: (any LiveTranslateConnecting)?
    /// Opened to take over from `connection`, not ready yet.
    private var replacement: (any LiveTranslateConnecting)?
    /// Replaced or stopped connections still finishing their last sentence.
    private var draining: [ObjectIdentifier: any LiveTranslateConnecting] = [:]
    private var isReady = false
    /// Sound captured while no connection is ready, sent once one is (10 s at most).
    private var backlog: [Data] = []
    private static let backlogLimit = 100
    private var failedAttempts = 0
    private var failedCaptures = 0
    private var captureTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var keepAliveTask: Task<Void, Never>?
    private var lastSent = ContinuousClock.now
    private var readySince = ContinuousClock.now
    /// A connection that lasted this long was fine: its end doesn't count toward giving up.
    private static let stableTime: Duration = .seconds(60)

    init(
        audio: any LiveAudioSource,
        makeConnection: @escaping MakeConnection = { LiveTranslateConnection(apiKey: $0, targetLanguageCode: $1) },
        retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15)],
        drainTime: Duration = .seconds(5),
        keepAliveInterval: Duration = .seconds(20)
    ) {
        self.audio = audio
        self.makeConnection = makeConnection
        self.retryDelays = retryDelays
        self.drainTime = drainTime
        self.keepAliveInterval = keepAliveInterval
    }

    // MARK: Control

    /// Starts listening; the text of an earlier run stays above the new one.
    func start(apiKey: String, languageCode: String) {
        guard !isRunning else { return }
        self.apiKey = apiKey
        self.languageCode = languageCode
        failedAttempts = 0
        failedCaptures = 0
        backlog = []
        translation.breakLine()
        source.breakLine()
        phase = .connecting
        startCapture()
        openConnection()
        keepAliveTask = Task { [weak self, keepAliveInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(for: keepAliveInterval / 2)
                guard !Task.isCancelled else { return }
                self?.sendSilenceIfIdle()
            }
        }
        DiagnosticsLog.shared.log("live-translate", "start language=\(languageCode)")
    }

    /// Stops listening. Words already sent may still arrive for a few seconds.
    func stop() {
        guard isRunning else { return }
        end(.stopped)
        DiagnosticsLog.shared.log("live-translate", "stop")
    }

    /// Changes the translation language, reconnecting when running (the language is fixed per connection).
    func changeLanguage(to code: String) {
        guard code != languageCode else { return }
        languageCode = code
        guard isRunning else { return }
        replacement?.close()
        replacement = nil
        if let connection {
            self.connection = nil
            isReady = false
            // Late text would be in the old language.
            connection.close()
        }
        translation.breakLine()
        phase = .connecting
        openConnection()
    }

    func clearText() {
        translation = LiveTranscript()
        source = LiveTranscript()
    }

    private func end(_ phase: Phase) {
        self.phase = phase
        captureTask?.cancel()
        captureTask = nil
        retryTask?.cancel()
        retryTask = nil
        keepAliveTask?.cancel()
        keepAliveTask = nil
        audio.stop()
        replacement?.close()
        replacement = nil
        if let connection { drain(connection) }
        connection = nil
        isReady = false
        backlog = []
    }

    // MARK: Sound

    private func startCapture() {
        captureTask = Task { [weak self] in
            guard let audio = self?.audio else { return }
            do {
                let chunks = try await audio.start()
                for try await chunk in chunks {
                    guard !Task.isCancelled else { return }
                    self?.forward(chunk)
                }
                guard !Task.isCancelled else { return }
                self?.captureEnded("the capture ended")
            } catch {
                guard !Task.isCancelled else { return }
                switch error as? LiveAudioError {
                case .stoppedByUser: self?.stop()
                case .notAllowed: self?.end(.failed("macOS doesn't let PopGuy hear this Mac. Turn PopGuy on in System Settings \u{2192} Privacy & Security \u{2192} Screen & System Audio Recording, then quit and reopen PopGuy."))
                case nil: self?.captureEnded(error.localizedDescription)
                }
            }
        }
    }

    /// The capture also breaks when the Mac sleeps or displays change, so try again before giving up.
    private func captureEnded(_ reason: String) {
        DiagnosticsLog.shared.log("live-translate", "capture ended: \(reason)")
        guard isRunning else { return }
        guard failedCaptures < retryDelays.count else {
            end(.failed("PopGuy can't hear this Mac: \(reason)"))
            return
        }
        let delay = retryDelays[failedCaptures]
        failedCaptures += 1
        captureTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.startCapture()
        }
    }

    private func forward(_ chunk: Data) {
        failedCaptures = 0
        guard let connection, isReady else {
            backlog.append(chunk)
            if backlog.count > Self.backlogLimit { backlog.removeFirst(backlog.count - Self.backlogLimit) }
            return
        }
        connection.send(chunk)
        lastSent = .now
    }

    private func sendSilenceIfIdle() {
        guard let connection, isReady, ContinuousClock.now - lastSent >= keepAliveInterval / 2 else { return }
        connection.send(PCMChunker.silence)
        lastSent = .now
    }

    // MARK: Connections

    private func openConnection() {
        retryTask?.cancel()
        retryTask = nil
        let next = makeConnection(apiKey, languageCode)
        replacement = next
        next.onEvent = { [weak self, weak next] event in
            guard let self, let next else { return }
            self.handle(event, from: next)
        }
        next.open()
    }

    private func handle(_ event: LiveConnectionEvent, from sender: any LiveTranslateConnecting) {
        switch event {
        case .ready:
            guard sender === replacement else { return }
            if let connection { drain(connection) }
            connection = sender
            replacement = nil
            isReady = true
            phase = .listening
            lastSent = .now
            readySince = .now
            backlog.forEach(sender.send)
            backlog = []
        case .source(let text):
            source.append(text)
        case .translation(let text):
            // Only real output proves the connection works: one that is accepted and dropped at once must run out of retries.
            failedAttempts = 0
            translation.append(text)
        case .turnComplete:
            translation.breakLine()
            source.breakLine()
        case .goingAway:
            guard sender === connection, replacement == nil else { return }
            DiagnosticsLog.shared.log("live-translate", "server closes soon, opening the next connection")
            openConnection()
        case .closed(let failure):
            handleClosed(failure, sender)
        }
    }

    private func handleClosed(_ failure: LiveTranslateProtocol.Failure, _ sender: any LiveTranslateConnecting) {
        if draining.removeValue(forKey: ObjectIdentifier(sender)) != nil { return }
        let wasReplacement = sender === replacement
        guard wasReplacement || sender === connection else { return }
        if wasReplacement {
            replacement = nil
        } else {
            connection = nil
            isReady = false
            if ContinuousClock.now - readySince >= Self.stableTime { failedAttempts = 0 }
        }
        guard isRunning else { return }
        switch failure {
        case .permanent(let message):
            DiagnosticsLog.shared.log("live-translate", "refused: \(message)")
            end(.failed(message))
        case .transient(let reason):
            DiagnosticsLog.shared.log("live-translate", "disconnected: \(reason)")
            if connection == nil { phase = .reconnecting }
            // The next connection is already on its way.
            guard replacement == nil else { return }
            guard failedAttempts < retryDelays.count else {
                end(.failed("The connection to Google keeps dropping. Check the internet connection and start again."))
                return
            }
            let delay = retryDelays[failedAttempts]
            failedAttempts += 1
            retryTask?.cancel()
            retryTask = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                self?.openConnection()
            }
        }
    }

    private func drain(_ old: any LiveTranslateConnecting) {
        let id = ObjectIdentifier(old)
        draining[id] = old
        Task { [weak self, drainTime] in
            // The model only translates the last words once it hears silence after them.
            let end = ContinuousClock.now + drainTime
            while ContinuousClock.now < end, self?.draining[id] != nil {
                old.send(PCMChunker.silence)
                try? await Task.sleep(for: .milliseconds(100))
            }
            old.close()
            self?.draining[id] = nil
        }
    }
}
