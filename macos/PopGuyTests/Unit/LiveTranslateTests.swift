// LiveTranslateTests.swift
// PopGuyTests
//
// Live Translate without the network or real sound: messages, PCM chunks,
// subtitle lines, what is missing before it can start, and the session's
// reconnecting.

import AppKit
import Foundation
import Testing
@testable import PopGuy

// MARK: - Messages

@Suite("LiveTranslateProtocol")
struct LiveTranslateProtocolTests {

    private func object(_ json: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    @Test("the key goes in a header, not in the URL")
    func keyInHeader() {
        let request = LiveTranslateProtocol.request(apiKey: "secret-key")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "secret-key")
        #expect(request.url?.absoluteString.contains("secret-key") == false)
        #expect(request.url?.scheme == "wss")
    }

    @Test("setup asks for the language and both transcriptions")
    func setup() throws {
        let setup = try #require(try object(LiveTranslateProtocol.setupMessage(targetLanguageCode: "vi"))["setup"] as? [String: Any])
        #expect(setup["model"] as? String == "models/gemini-4-live-translate")
        #expect(setup["inputAudioTranscription"] is [String: Any])
        #expect(setup["outputAudioTranscription"] is [String: Any])
        let config = try #require(setup["generationConfig"] as? [String: Any])
        #expect(config["responseModalities"] as? [String] == ["AUDIO"])
        let translation = try #require(config["translationConfig"] as? [String: Any])
        #expect(translation["targetLanguageCode"] as? String == "vi")
        #expect(translation["echoTargetLanguage"] as? Bool == false)
    }

    @Test("audio is sent as base64 PCM with its rate")
    func audio() throws {
        let input = try #require(try object(LiveTranslateProtocol.audioMessage(Data([1, 2, 255])))["realtimeInput"] as? [String: Any])
        let audio = try #require(input["audio"] as? [String: Any])
        #expect(audio["mimeType"] as? String == "audio/pcm;rate=16000")
        #expect(Data(base64Encoded: audio["data"] as? String ?? "") == Data([1, 2, 255]))
    }

    @Test("server frames become events; spoken audio and unknown frames are ignored", arguments: [
        (#"{"setupComplete":{}}"#, [LiveTranslateProtocol.ServerEvent.setupComplete]),
        (#"{"serverContent":{"inputTranscription":{"text":"Hello"},"outputTranscription":{"text":"Xin"}}}"#, [.source("Hello"), .translation("Xin")]),
        (#"{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AAAA"}}]}}}"#, []),
        (#"{"serverContent":{"turnComplete":true}}"#, [.turnComplete]),
        (#"{"goAway":{"timeLeft":"50s"}}"#, [.goAway]),
        (#"{"sessionResumptionUpdate":{"newHandle":"x","resumable":true}}"#, []),
        ("not json", []),
    ])
    func serverEvents(frame: String, expected: [LiveTranslateProtocol.ServerEvent]) {
        #expect(LiveTranslateProtocol.events(from: Data(frame.utf8)) == expected)
    }

    private func isPermanent(_ code: Int, _ reason: String, status: Int? = 101, ready: Bool) -> Bool {
        if case .permanent = LiveTranslateProtocol.failure(closeCode: code, reason: reason, httpStatus: status, wasReady: ready) {
            return true
        }
        return false
    }

    @Test("a wrong key, a refused model and a used-up quota are final; dropped connections are not")
    func failures() {
        #expect(isPermanent(1007, "API key not valid. Please pass a valid API key.", ready: false))
        #expect(isPermanent(1008, "models/x is not found for API version v1beta", ready: false))
        #expect(isPermanent(1011, "You exceeded your current quota", ready: true))
        #expect(isPermanent(0, "", status: 403, ready: false))
        #expect(isPermanent(0, "", status: 429, ready: false))
        #expect(!isPermanent(1008, "The operation was aborted.", ready: true))
        #expect(!isPermanent(1011, "Internal error", ready: false))
        #expect(!isPermanent(0, "The Internet connection appears to be offline.", status: nil, ready: false))
    }
}

// MARK: - PCM

@Suite("PCMChunker")
struct PCMChunkerTests {

    @Test("samples scale to 16 bits and clip instead of wrapping")
    func conversion() {
        #expect(PCMChunker.int16(0) == 0)
        #expect(PCMChunker.int16(1) == 32767)
        #expect(PCMChunker.int16(-1) == -32767)
        #expect(PCMChunker.int16(3) == 32767)
        #expect(PCMChunker.int16(-3) == -32767)
        #expect(PCMChunker.int16(.nan) == 0)
    }

    @Test("any buffer size gives 3,200-byte chunks with every sample in order")
    func chunking() {
        var chunker = PCMChunker()
        let samples = (0..<5_000).map { Float($0) / 32767 }
        var chunks: [Data] = []
        for start in stride(from: 0, to: samples.count, by: 960) {
            Array(samples[start..<min(start + 960, samples.count)]).withUnsafeBufferPointer { chunks += chunker.append($0) }
        }
        #expect(chunks.map(\.count) == [3_200, 3_200, 3_200])
        let values = chunks.flatMap { chunk in
            stride(from: 0, to: chunk.count, by: 2).map { Int(chunk[$0]) | Int(chunk[$0 + 1]) << 8 }
        }
        #expect(values == Array(0..<4_800))
    }
}

// MARK: - Lines

@Suite("LiveTranscript")
struct LiveTranscriptTests {

    private func lines(_ pieces: [String]) -> [String] {
        var transcript = LiveTranscript()
        pieces.forEach { transcript.append($0) }
        return transcript.lines.map(\.text)
    }

    @Test("a long sentence ends its line, however the text is cut into pieces")
    func sentences() {
        let text = "Chào mọi người, chúng ta bắt đầu cuộc họp nhé. Tiếp theo là ngân sách."
        let expected = ["Chào mọi người, chúng ta bắt đầu cuộc họp nhé.", "Tiếp theo là ngân sách."]
        #expect(lines([text]) == expected)
        #expect(lines(text.map(String.init)) == expected)
    }

    @Test("short sentences share a line and decimals are not sentence ends")
    func noBreak() {
        #expect(lines(["Vâng. ", "Được rồi."]) == ["Vâng. Được rồi."])
        #expect(lines(["Doanh thu quý này của chúng ta tăng khoảng 3", ".", "5 phần trăm."])
                == ["Doanh thu quý này của chúng ta tăng khoảng 3.5 phần trăm."])
    }

    @Test("Chinese sentences break without a space")
    func fullWidth() {
        #expect(lines(["你好。我们开始吧。"]) == ["你好。", "我们开始吧。"])
    }

    @Test("a finished turn starts a new line and blank pieces add nothing")
    func turns() {
        var transcript = LiveTranscript()
        transcript.append(" ")
        #expect(transcript.isEmpty)
        transcript.append("Xin chào ")
        transcript.breakLine()
        transcript.breakLine()
        transcript.append(" Cảm ơn")
        #expect(transcript.text == "Xin chào\nCảm ơn")
    }
}

// MARK: - Requirements

@Suite("LiveTranslateRequirement")
struct LiveTranslateRequirementTests {

    @Test("agreement comes first, then the key, then Screen Recording")
    func order() {
        #expect(LiveTranslateRequirement.missing(noticeAccepted: false, hasKey: false, canRecord: false) == .notice)
        #expect(LiveTranslateRequirement.missing(noticeAccepted: true, hasKey: false, canRecord: false) == .geminiKey)
        #expect(LiveTranslateRequirement.missing(noticeAccepted: true, hasKey: true, canRecord: false) == .screenRecording)
        #expect(LiveTranslateRequirement.missing(noticeAccepted: true, hasKey: true, canRecord: true) == nil)
    }

    @Test("the panel starts inside the screen, also on a small one")
    func frame() {
        for screen in [NSRect(x: 0, y: 25, width: 1470, height: 890), NSRect(x: -800, y: 0, width: 600, height: 400)] {
            #expect(screen.contains(LiveTranslateController.initialFrame(in: screen)))
        }
    }
}

// MARK: - Session

@MainActor
private final class FakeAudio: LiveAudioSource {
    var starts = 0
    var stops = 0
    var startError: (any Error)?
    private var continuation: AsyncThrowingStream<Data, any Error>.Continuation?

    func start() async throws -> AsyncThrowingStream<Data, any Error> {
        starts += 1
        if let startError { throw startError }
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        self.continuation = continuation
        return stream
    }

    func stop() {
        stops += 1
        continuation?.finish()
    }

    func play(_ byte: UInt8) { continuation?.yield(Data([byte])) }
    func fail(_ error: any Error) { continuation?.finish(throwing: error) }
}

@MainActor
private final class FakeConnection: LiveTranslateConnecting {
    let language: String
    var onEvent: ((LiveConnectionEvent) -> Void)?
    var sent: [Data] = []
    var isClosed = false

    init(language: String) { self.language = language }

    func open() {}
    func send(_ pcm: Data) { sent.append(pcm) }
    func close() {
        isClosed = true
        onEvent = nil
    }
}

@Suite("LiveTranslateSession")
@MainActor
struct LiveTranslateSessionTests {

    @MainActor
    private final class Rig {
        let audio = FakeAudio()
        var connections: [FakeConnection] = []
        lazy var session = LiveTranslateSession(
            audio: audio,
            makeConnection: { [unowned self] _, language in
                let connection = FakeConnection(language: language)
                connections.append(connection)
                return connection
            },
            retryDelays: [.milliseconds(1), .milliseconds(1)],
            drainTime: .milliseconds(200)
        )

        func startListening() async {
            session.start(apiKey: "k", languageCode: "vi")
            connections[0].onEvent?(.ready)
            await wait { self.audio.starts == 1 }
        }

        /// Polls instead of sleeping a fixed time, so a busy machine only makes it slower.
        func wait(_ condition: () -> Bool) async {
            for _ in 0..<2_000 where !condition() { try? await Task.sleep(for: .milliseconds(2)) }
            #expect(condition())
        }
    }

    @Test("sound captured before the connection is ready is sent once it is")
    func backlog() async {
        let rig = Rig()
        rig.session.start(apiKey: "k", languageCode: "vi")
        #expect(rig.session.phase == .connecting)
        await rig.wait { rig.audio.starts == 1 }
        await Task.yield()
        rig.audio.play(1)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(rig.connections[0].sent.isEmpty)
        rig.connections[0].onEvent?(.ready)
        rig.audio.play(2)
        await rig.wait { rig.connections[0].sent.count == 2 }
        #expect(rig.connections[0].sent == [Data([1]), Data([2])])
        #expect(rig.session.phase == .listening)
    }

    @Test("translation and original words are collected separately")
    func text() async {
        let rig = Rig()
        await rig.startListening()
        rig.connections[0].onEvent?(.source("Hello"))
        rig.connections[0].onEvent?(.translation("Xin "))
        rig.connections[0].onEvent?(.translation("chào"))
        #expect(rig.session.translation.text == "Xin chào")
        #expect(rig.session.source.text == "Hello")
    }

    @Test("before the server closes, the next connection takes over and the old one still finishes its sentence")
    func handover() async {
        let rig = Rig()
        await rig.startListening()
        let old = rig.connections[0]
        old.onEvent?(.goingAway)
        #expect(rig.connections.count == 2)
        rig.audio.play(1)
        await rig.wait { old.sent.count == 1 }
        rig.connections[1].onEvent?(.ready)
        rig.audio.play(2)
        await rig.wait { rig.connections[1].sent == [Data([2])] }
        #expect(rig.session.phase == .listening)
        old.onEvent?(.translation("đuôi câu"))
        #expect(rig.session.translation.text == "đuôi câu")
        old.onEvent?(.closed(.transient("done")))
        #expect(rig.connections.count == 2)
        #expect(rig.session.phase == .listening)
    }

    @Test("a dropped connection is replaced; the session gives up after the last retry")
    func reconnect() async {
        let rig = Rig()
        await rig.startListening()
        rig.connections[0].onEvent?(.closed(.transient("offline")))
        #expect(rig.session.phase == .reconnecting)
        await rig.wait { rig.connections.count == 2 }
        rig.connections[1].onEvent?(.closed(.transient("offline")))
        await rig.wait { rig.connections.count == 3 }
        rig.connections[2].onEvent?(.closed(.transient("offline")))
        guard case .failed = rig.session.phase else {
            Issue.record("expected a failure, got \(rig.session.phase)")
            return
        }
        #expect(rig.audio.stops == 1)
    }

    @Test("text from the server resets the retry count")
    func retryReset() async {
        let rig = Rig()
        await rig.startListening()
        for round in 1...4 {
            rig.connections[round - 1].onEvent?(.closed(.transient("offline")))
            await rig.wait { rig.connections.count == round + 1 }
            rig.connections[round].onEvent?(.ready)
            rig.connections[round].onEvent?(.translation("a"))
        }
        #expect(rig.session.phase == .listening)
    }

    @Test("a refused key stops at once with the reason")
    func permanentFailure() async {
        let rig = Rig()
        rig.session.start(apiKey: "k", languageCode: "vi")
        rig.connections[0].onEvent?(.closed(.permanent("bad key")))
        #expect(rig.session.phase == .failed("bad key"))
        try? await Task.sleep(for: .milliseconds(20))
        #expect(rig.connections.count == 1)
    }

    @Test("stopping ends the capture, lets the last words arrive, then closes the connection")
    func stop() async {
        let rig = Rig()
        await rig.startListening()
        rig.session.stop()
        #expect(rig.session.phase == .stopped)
        #expect(rig.audio.stops == 1)
        rig.connections[0].onEvent?(.translation("xong"))
        #expect(rig.session.translation.text == "xong")
        await rig.wait { rig.connections[0].isClosed }
        #expect(rig.connections[0].sent.contains(PCMChunker.silence))
        #expect(rig.connections.count == 1)
    }

    @Test("another language reconnects at once and drops late text in the old one")
    func language() async {
        let rig = Rig()
        await rig.startListening()
        rig.session.changeLanguage(to: "ja")
        #expect(rig.connections[0].isClosed)
        #expect(rig.connections.map(\.language) == ["vi", "ja"])
        #expect(rig.session.phase == .connecting)
        rig.connections[1].onEvent?(.ready)
        #expect(rig.session.phase == .listening)
    }

    @Test("a broken capture restarts; one ended by the user or not allowed does not")
    func capture() async {
        let rig = Rig()
        await rig.startListening()
        try? await Task.sleep(for: .milliseconds(20))
        rig.audio.fail(URLError(.unknown))
        await rig.wait { rig.audio.starts == 2 }
        #expect(rig.session.phase == .listening)
        try? await Task.sleep(for: .milliseconds(20))
        rig.audio.fail(LiveAudioError.stoppedByUser)
        await rig.wait { rig.session.phase == .stopped }

        let denied = Rig()
        denied.audio.startError = LiveAudioError.notAllowed
        denied.session.start(apiKey: "k", languageCode: "vi")
        await denied.wait { !denied.session.isRunning }
        #expect(denied.audio.starts == 1)
        #expect(denied.session.phase != .stopped)
    }
}
