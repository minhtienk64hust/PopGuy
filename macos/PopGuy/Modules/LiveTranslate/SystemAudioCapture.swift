// SystemAudioCapture.swift
// PopGuy
//
// Captures the sound playing on this Mac (every app but PopGuy) with
// ScreenCaptureKit, as 100 ms PCM chunks. The microphone is not captured, and
// no picture is kept: a stream needs a display, so it gets a 2 × 2 pixel one
// whose frames are never read.

import AVFAudio
import CoreMedia
import Foundation
import ScreenCaptureKit

/// A capture that must not be tried again.
nonisolated enum LiveAudioError: Error, Equatable {
    /// The user ended it from the macOS screen-sharing menu.
    case stoppedByUser
    /// Screen Recording is off for PopGuy.
    case notAllowed
}

/// Where the live translation gets its sound; a fake in tests.
@MainActor
protocol LiveAudioSource: AnyObject {
    /// Starts capturing. The stream finishes when `stop()` is called and throws when the capture breaks.
    func start() async throws -> AsyncThrowingStream<Data, any Error>
    func stop()
}

@MainActor
final class SystemAudioCapture: LiveAudioSource {
    enum CaptureError: LocalizedError {
        case noDisplay
        case unexpectedFormat

        var errorDescription: String? {
            switch self {
            case .noDisplay: return "No display to capture sound from."
            case .unexpectedFormat: return "macOS delivered the sound in an unexpected format."
            }
        }
    }

    private var stream: SCStream?
    private var receiver: Receiver?

    func start() async throws -> AsyncThrowingStream<Data, any Error> {
        stop()
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw Self.translated(error)
        }
        guard let display = content.displays.first else { throw CaptureError.noDisplay }

        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = PCMChunker.sampleRate
        configuration.channelCount = 1
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.showsCursor = false

        // Ten seconds at most: a stalled reader loses the oldest sound, not memory.
        let (chunks, continuation) = AsyncThrowingStream<Data, any Error>.makeStream(bufferingPolicy: .bufferingNewest(100))
        let receiver = Receiver(continuation: continuation)
        let stream = SCStream(
            filter: SCContentFilter(display: display, excludingWindows: []),
            configuration: configuration,
            delegate: receiver
        )
        try stream.addStreamOutput(receiver, type: .screen, sampleHandlerQueue: receiver.queue)
        try stream.addStreamOutput(receiver, type: .audio, sampleHandlerQueue: receiver.queue)
        self.stream = stream
        self.receiver = receiver
        do {
            try await stream.startCapture()
        } catch {
            if self.stream === stream { stop() }
            throw Self.translated(error)
        }
        // Stopped while starting: `stop()` ran too early to stop a stream that wasn't running.
        if self.stream !== stream { try? await stream.stopCapture() }
        return chunks
    }

    func stop() {
        receiver?.finish()
        receiver = nil
        guard let stream else { return }
        self.stream = nil
        Task { try? await stream.stopCapture() }
    }

    nonisolated private static func translated(_ error: any Error) -> any Error {
        switch (error as? SCStreamError)?.code {
        case .userStopped: return LiveAudioError.stoppedByUser
        case .userDeclined: return LiveAudioError.notAllowed
        default: return error
        }
    }

    /// Gets the samples on its own queue. `chunker` is only touched there.
    nonisolated private final class Receiver: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
        let queue = DispatchQueue(label: "popguy.live-translate.audio", qos: .userInitiated)
        private let continuation: AsyncThrowingStream<Data, any Error>.Continuation
        private var chunker = PCMChunker()

        init(continuation: AsyncThrowingStream<Data, any Error>.Continuation) {
            self.continuation = continuation
        }

        func finish() { continuation.finish() }

        func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .audio, sampleBuffer.isValid, sampleBuffer.numSamples > 0 else { return }
            guard let format = sampleBuffer.formatDescription?.audioStreamBasicDescription,
                  format.mFormatID == kAudioFormatLinearPCM,
                  format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mBitsPerChannel == 32,
                  format.mChannelsPerFrame == 1,
                  Int(format.mSampleRate) == PCMChunker.sampleRate
            else {
                continuation.finish(throwing: CaptureError.unexpectedFormat)
                return
            }
            try? sampleBuffer.withAudioBufferList { list, _ in
                guard let buffer = list.first else { return }
                for chunk in chunker.append(UnsafeBufferPointer(buffer)) { continuation.yield(chunk) }
            }
        }

        func stream(_ stream: SCStream, didStopWithError error: any Error) {
            continuation.finish(throwing: SystemAudioCapture.translated(error))
        }
    }
}
