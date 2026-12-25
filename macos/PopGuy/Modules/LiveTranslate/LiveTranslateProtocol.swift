// LiveTranslateProtocol.swift
// PopGuy
//
// Messages of the Gemini Live Translate WebSocket: what PopGuy sends (setup,
// audio) and the parts of the server's answers the subtitles need. Pure
// functions, no networking.

import Foundation

nonisolated enum LiveTranslateProtocol {
    static let model = "gemini-4-live-translate"
    static let endpoint = URL(string:
        "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    )!

    /// The handshake request. The key goes in a header, never in the URL, so it can't end up in a logged URL.
    static func request(apiKey: String) -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        return request
    }

    /// First message of a connection. The model only answers with audio, so the
    /// subtitles come from the transcription of that audio.
    static func setupMessage(targetLanguageCode: String) -> String {
        encode(["setup": [
            "model": "models/\(model)",
            "inputAudioTranscription": [String: Any](),
            "outputAudioTranscription": [String: Any](),
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "translationConfig": [
                    "targetLanguageCode": targetLanguageCode,
                    // Speech already in the target language needs no subtitles.
                    "echoTargetLanguage": false,
                ],
            ],
        ]])
    }

    /// A chunk of 16-bit little-endian mono PCM at `PCMChunker.sampleRate`.
    static func audioMessage(_ pcm: Data) -> String {
        encode(["realtimeInput": ["audio": [
            "data": pcm.base64EncodedString(),
            "mimeType": "audio/pcm;rate=\(PCMChunker.sampleRate)",
        ]]])
    }

    private static func encode(_ object: [String: Any]) -> String {
        // Only literals and strings go in, so encoding can't fail.
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Server messages

    enum ServerEvent: Equatable {
        case setupComplete
        /// More of what was said, in the original language.
        case source(String)
        /// More of the translation.
        case translation(String)
        case turnComplete
        /// The server closes this connection soon.
        case goAway
    }

    /// The events in one frame, in order; empty for a frame with only spoken audio or unknown content.
    static func events(from frame: Data) -> [ServerEvent] {
        guard let message = try? JSONDecoder().decode(ServerMessage.self, from: frame) else { return [] }
        var events: [ServerEvent] = []
        if message.setupComplete != nil { events.append(.setupComplete) }
        if let content = message.serverContent {
            if let text = content.inputTranscription?.text, !text.isEmpty { events.append(.source(text)) }
            if let text = content.outputTranscription?.text, !text.isEmpty { events.append(.translation(text)) }
            if content.turnComplete == true { events.append(.turnComplete) }
        }
        if message.goAway != nil { events.append(.goAway) }
        return events
    }

    private struct ServerMessage: Decodable {
        struct Empty: Decodable {}
        struct Transcription: Decodable { let text: String? }
        struct Content: Decodable {
            let inputTranscription: Transcription?
            let outputTranscription: Transcription?
            let turnComplete: Bool?
        }
        let setupComplete: Empty?
        let serverContent: Content?
        let goAway: Empty?
    }

    // MARK: Failures

    enum Failure: Equatable {
        /// Trying again can't help (wrong key, no access to the model, quota used up): shown to the user.
        case permanent(String)
        /// The connection dropped or timed out: reconnect.
        case transient(String)
    }

    /// Reads a closed connection. `closeCode` 0 means it ended without a close frame.
    static func failure(closeCode: Int, reason: String, httpStatus: Int?, wasReady: Bool) -> Failure {
        let lowered = reason.lowercased()
        if lowered.contains("quota") || lowered.contains("resource_exhausted") || httpStatus == 429 {
            return .permanent("Google says this key has used up its Live Translate quota. Try again later.")
        }
        if lowered.contains("api key") || httpStatus == 401 || httpStatus == 403 {
            return .permanent("Google rejected the Gemini API key. Check it in Settings \u{2192} Providers.")
        }
        // Before setup is accepted, a policy or argument error is about the
        // request itself; later, 1008 is only the server's inactivity limit.
        if !wasReady, closeCode == 1007 || closeCode == 1008 {
            return .permanent(reason.isEmpty ? "Google refused the live translation." : reason)
        }
        return .transient(reason.isEmpty ? "connection lost (\(closeCode))" : reason)
    }
}
