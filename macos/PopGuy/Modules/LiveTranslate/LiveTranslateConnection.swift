// LiveTranslateConnection.swift
// PopGuy
//
// One WebSocket connection to Gemini Live Translate. It lives for at most an
// hour (the server's limit); LiveTranslateSession replaces it when it ends.

import Foundation

enum LiveConnectionEvent: Equatable {
    /// Setup was accepted: sound can be sent.
    case ready
    case source(String)
    case translation(String)
    case turnComplete
    /// The server will close the connection within a minute.
    case goingAway
    /// The last event of a connection that wasn't closed from this side.
    case closed(LiveTranslateProtocol.Failure)
}

@MainActor
protocol LiveTranslateConnecting: AnyObject {
    var onEvent: ((LiveConnectionEvent) -> Void)? { get set }
    func open()
    func send(_ pcm: Data)
    /// Closes without a `.closed` event.
    func close()
}

@MainActor
final class LiveTranslateConnection: LiveTranslateConnecting {
    var onEvent: ((LiveConnectionEvent) -> Void)?

    private static let setupTimeout: Duration = .seconds(15)

    private let task: URLSessionWebSocketTask
    private let urlSession: URLSession
    private let setup: String
    private var receiveLoop: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var isReady = false

    init(apiKey: String, targetLanguageCode: String) {
        let configuration = URLSessionConfiguration.ephemeral
        // Counts the time without a server message too, and the server is silent while nobody talks.
        configuration.timeoutIntervalForRequest = 2 * 60 * 60
        urlSession = URLSession(configuration: configuration)
        task = urlSession.webSocketTask(with: LiveTranslateProtocol.request(apiKey: apiKey))
        // Frames also carry the spoken translation, which can be large.
        task.maximumMessageSize = 16 * 1024 * 1024
        setup = LiveTranslateProtocol.setupMessage(targetLanguageCode: targetLanguageCode)
    }

    func open() {
        task.resume()
        // A failed send also fails `receive()`, which reports it.
        task.send(.string(setup)) { _ in }
        receiveLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let task = self?.task else { return }
                do {
                    let message = try await task.receive()
                    guard !Task.isCancelled else { return }
                    self?.handle(message)
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.handleClose(error)
                    return
                }
            }
        }
        timeout = Task { [weak self] in
            try? await Task.sleep(for: Self.setupTimeout)
            guard !Task.isCancelled, let self, !self.isReady else { return }
            self.end(with: .transient("no answer from Google"))
        }
    }

    func send(_ pcm: Data) {
        task.send(.string(LiveTranslateProtocol.audioMessage(pcm))) { _ in }
    }

    func close() {
        onEvent = nil
        receiveLoop?.cancel()
        timeout?.cancel()
        task.cancel(with: .normalClosure, reason: nil)
        // The session keeps itself alive until invalidated.
        urlSession.finishTasksAndInvalidate()
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        let frame: Data
        switch message {
        case .data(let data): frame = data
        case .string(let string): frame = Data(string.utf8)
        @unknown default: return
        }
        for event in LiveTranslateProtocol.events(from: frame) {
            switch event {
            case .setupComplete:
                isReady = true
                timeout?.cancel()
                onEvent?(.ready)
            case .source(let text): onEvent?(.source(text))
            case .translation(let text): onEvent?(.translation(text))
            case .turnComplete: onEvent?(.turnComplete)
            case .goAway: onEvent?(.goingAway)
            }
        }
    }

    private func handleClose(_ error: any Error) {
        let reason = task.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? ""
        end(with: LiveTranslateProtocol.failure(
            closeCode: task.closeCode.rawValue,
            reason: reason.isEmpty && task.closeCode == .invalid ? error.localizedDescription : reason,
            httpStatus: (task.response as? HTTPURLResponse)?.statusCode,
            wasReady: isReady
        ))
    }

    private func end(with failure: LiveTranslateProtocol.Failure) {
        let handler = onEvent
        close()
        handler?(.closed(failure))
    }
}
