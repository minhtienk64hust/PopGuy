// PCMChunker.swift
// PopGuy
//
// Turns captured float samples into the 100 ms, 16-bit PCM chunks the Live
// Translate API takes.

import Foundation

nonisolated struct PCMChunker {
    static let sampleRate = 16_000
    /// 100 ms of 16-bit mono.
    static let chunkBytes = sampleRate / 10 * 2
    /// A chunk with no sound in it.
    static let silence = Data(count: chunkBytes)

    private var pending = Data()

    /// Adds samples and returns the chunks they completed; the rest waits for the next call.
    mutating func append(_ samples: UnsafeBufferPointer<Float>) -> [Data] {
        pending.reserveCapacity(pending.count + samples.count * 2)
        for sample in samples {
            let value = Self.int16(sample).littleEndian
            withUnsafeBytes(of: value) { pending.append(contentsOf: $0) }
        }
        var chunks: [Data] = []
        while pending.count >= Self.chunkBytes {
            chunks.append(Data(pending.prefix(Self.chunkBytes)))
            pending = Data(pending.dropFirst(Self.chunkBytes))
        }
        return chunks
    }

    /// Full scale is ±1; louder samples clip instead of wrapping around.
    static func int16(_ sample: Float) -> Int16 {
        guard sample.isFinite else { return 0 }
        return Int16((max(-1, min(1, sample)) * Float(Int16.max)).rounded())
    }
}
