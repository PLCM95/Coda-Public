// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX, commit a41ea0e1e1fa69fb543d827b853fe3aff5420951.
// Source: MeloX/Core/Lyrics/QRCLyricNormalizer.swift
// Changes: prefixed types for Coda and Swift 5 compatibility.
import Foundation

/// Converts QQ's `text(start,duration)` word layout into the NetEase-style
/// `(start,duration,metadata)text` layout consumed by `LyricParser`.
enum QRCLyricNormalizer {
    static func normalize(_ source: String) -> String {
        source.split(whereSeparator: \.isNewline).compactMap { rawLine in
            normalizeLine(String(rawLine))
        }.joined(separator: "\n")
    }

    private static func normalizeLine(_ line: String) -> String? {
        let range = NSRange(line.startIndex..., in: line)
        guard let lineMatch = lineExpression.firstMatch(in: line, range: range),
              let startRange = Range(lineMatch.range(at: 1), in: line),
              let durationRange = Range(lineMatch.range(at: 2), in: line),
              let contentRange = Range(lineMatch.range(at: 3), in: line) else {
            return nil
        }
        let content = String(line[contentRange])
        // Scan for `(start,duration)` timing groups directly: the text
        // before each group is that word's text, parentheses included.
        // A `[^()]*` text pattern dropped parenthesised backing vocals
        // such as `(和声)(1000,500)` entirely.
        let timingMatches = timingExpression.matches(
            in: content,
            range: NSRange(content.startIndex..., in: content)
        )
        guard !timingMatches.isEmpty else { return line }

        var words = ""
        var textStart = content.startIndex
        for match in timingMatches {
            guard let timingRange = Range(match.range, in: content),
                  let startRange = Range(match.range(at: 1), in: content),
                  let durationRange = Range(match.range(at: 2), in: content) else {
                continue
            }
            let text = String(content[textStart..<timingRange.lowerBound])
            if !text.isEmpty {
                words += "(\(content[startRange]),\(content[durationRange]),0)\(text)"
            }
            textStart = timingRange.upperBound
        }
        guard !words.isEmpty else { return nil }
        return "[\(line[startRange]),\(line[durationRange])]\(words)"
    }

    private static let lineExpression = try! NSRegularExpression(
        pattern: #"^\[(\d+),(\d+)\](.*)$"#
    )
    private static let timingExpression = try! NSRegularExpression(
        pattern: #"\((\d+),(\d+)\)"#
    )
}
