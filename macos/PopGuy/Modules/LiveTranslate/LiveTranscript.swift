// LiveTranscript.swift
// PopGuy
//
// The running text of a live translation, broken into subtitle lines. Kept in
// memory only.

import Foundation

nonisolated struct LiveTranscript: Equatable {
    struct Line: Identifiable, Equatable {
        let id: Int
        var text: String
    }

    /// A sentence end only starts a new line once the line has this many characters, so "Yes. Okay." stays together.
    static let minimumLineLength = 40

    private(set) var lines: [Line] = []
    private var nextID = 0
    /// The next text starts a new line.
    private var breakPending = true

    var isEmpty: Bool { lines.isEmpty }
    var text: String { lines.map(\.text).joined(separator: "\n") }

    /// Adds a piece of text as the server sent it (pieces carry their own spaces).
    mutating func append(_ piece: String) {
        for character in piece {
            if character.isWhitespace {
                guard !breakPending, let last = lines.last?.text else { continue }
                if let end = last.last, Self.sentenceEnds.contains(end), last.count >= Self.minimumLineLength {
                    breakPending = true
                } else if last.last != " " {
                    lines[lines.count - 1].text.append(" ")
                }
                continue
            }
            if breakPending {
                lines.append(Line(id: nextID, text: ""))
                nextID += 1
                breakPending = false
            }
            lines[lines.count - 1].text.append(character)
            // Chinese and Japanese put no space after a sentence.
            if Self.fullWidthSentenceEnds.contains(character) { breakPending = true }
        }
    }

    /// Ends the current line (the speaker finished a turn, or the connection was replaced).
    mutating func breakLine() {
        breakPending = true
        if let last = lines.last?.text, last.hasSuffix(" ") {
            lines[lines.count - 1].text = String(last.dropLast())
        }
    }

    private static let sentenceEnds: Set<Character> = [".", "!", "?", "\u{2026}"]
    private static let fullWidthSentenceEnds: Set<Character> = ["\u{3002}", "\u{FF01}", "\u{FF1F}"]
}
