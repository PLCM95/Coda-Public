// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX, commit a41ea0e1e1fa69fb543d827b853fe3aff5420951.
// Source: MeloX/Core/Lyrics/LyricPlaybackTimeline.swift
// Adapted for integration with Coda. See ThirdPartyNotices/MeloX.md.
import Foundation

struct LyricPlaybackPosition: Equatable {
    let highlightedLyricID: TimedLyricLine.ID?
    let activeLyricIDs: Set<TimedLyricLine.ID>
    let nextTransitionTime: TimeInterval?
}

enum LyricPlaybackTimeline {
    static func position(
        at playbackTime: TimeInterval,
        in lyrics: [TimedLyricLine]
    ) -> LyricPlaybackPosition {
        guard !lyrics.isEmpty else {
            return LyricPlaybackPosition(
                highlightedLyricID: nil,
                activeLyricIDs: [],
                nextTransitionTime: nil
            )
        }

        var lowerBound = lyrics.startIndex
        var upperBound = lyrics.endIndex
        while lowerBound < upperBound {
            let middleIndex = lowerBound + (upperBound - lowerBound) / 2
            if lyrics[middleIndex].time <= playbackTime {
                lowerBound = middleIndex + 1
            } else {
                upperBound = middleIndex
            }
        }

        let latestStartedLyricID = lowerBound > lyrics.startIndex
            ? lyrics[lyrics.index(before: lowerBound)].id
            : nil
        var activeLyrics = lyrics[..<lowerBound].filter { line in
            guard line.time <= playbackTime else { return false }
            switch line.timingKind {
            case .precise:
                guard let duration = line.duration,
                      duration > 0 else {
                    return line.id == latestStartedLyricID
                }
                return playbackTime < line.time + duration
            case .lineSynchronized:
                return line.id == latestStartedLyricID
            }
        }
        if activeLyrics.isEmpty,
           let latestStartedLyricID,
           let highlightedLine = lyrics[..<lowerBound].last(where: {
               $0.id == latestStartedLyricID
           }) {
            activeLyrics = [highlightedLine]
        }
        let highlightedLyricID = activeLyrics.last(where: {
            $0.agent?.alignment != .flipped
        })?.id ?? activeLyrics.last.map {
            inheritedFocusLyricID(
                for: $0,
                in: lyrics[..<lowerBound]
            )
        } ?? latestStartedLyricID
        let activeLyricIDs = Set(activeLyrics.map(\.id))
        let nextStartTime = lowerBound < lyrics.endIndex
            ? lyrics[lowerBound].time
            : nil
        let nextEndTime = activeLyrics.compactMap { line -> TimeInterval? in
            guard line.timingKind == .precise,
                  let duration = line.duration,
                  duration > 0 else {
                return nil
            }
            let end = line.time + duration
            return end > playbackTime ? end : nil
        }.min()
        let nextTransitionTime = [nextStartTime, nextEndTime]
            .compactMap { $0 }
            .min()
        return LyricPlaybackPosition(
            highlightedLyricID: highlightedLyricID,
            activeLyricIDs: activeLyricIDs,
            nextTransitionTime: nextTransitionTime
        )
    }

    /// Apple Music keeps overlapping lines in a selected-lines collection.
    /// A secondary agent that starts while another line is selected joins
    /// that selection instead of becoming a new scroll focus when the first
    /// line finishes. A secondary line that starts alone still owns focus.
    private static func inheritedFocusLyricID(
        for target: TimedLyricLine,
        in startedLyrics: ArraySlice<TimedLyricLine>
    ) -> TimedLyricLine.ID {
        typealias FocusEntry = (
            endTime: TimeInterval,
            ownerID: TimedLyricLine.ID,
            isPrimary: Bool
        )
        var overlappingEntries: [FocusEntry] = []

        for line in startedLyrics {
            overlappingEntries.removeAll {
                $0.endTime <= line.time
            }

            let isPrimary = line.agent?.alignment != .flipped
            let ownerID: TimedLyricLine.ID
            if isPrimary {
                ownerID = line.id
            } else if let primaryEntry = overlappingEntries.last(where: {
                $0.isPrimary
            }) {
                ownerID = primaryEntry.ownerID
            } else {
                ownerID = overlappingEntries.last?.ownerID ?? line.id
            }

            if line.id == target.id {
                return ownerID
            }

            guard line.timingKind == .precise,
                  let duration = line.duration,
                  duration > 0 else {
                continue
            }
            overlappingEntries.append(
                (
                    endTime: line.time + duration,
                    ownerID: ownerID,
                    isPrimary: isPrimary
                )
            )
        }

        return target.id
    }
}

/// A prelude/interlude long enough for Apple Music's three waiting dots:
/// from the previous line's sung end (or 0 for the prelude) to the next
/// line's start. Pure value so the column can arm/disarm it by equality
/// without touching `LyricsCursor`'s published state.
struct LyricInterludeWindow: Equatable {
    /// Row the dots sit above; also the line whose start ends the wait.
    let upcomingIndex: Int
    /// The line before the gap; nil for the prelude.
    let previousIndex: Int?
    let start: TimeInterval
    let end: TimeInterval
}

enum LyricInterlude {
    static let minimumGap: TimeInterval = 6

    static func window(lines: [LyricLine], activeIndex: Int?) -> LyricInterludeWindow? {
        guard let first = lines.first else { return nil }
        guard let activeIndex else {
            guard first.time >= minimumGap else { return nil }
            return LyricInterludeWindow(
                upcomingIndex: 0, previousIndex: nil, start: 0, end: first.time)
        }
        let upcomingIndex = activeIndex + 1
        guard lines.indices.contains(activeIndex),
              lines.indices.contains(upcomingIndex) else { return nil }
        let start = lineEnd(lines[activeIndex])
        let end = lines[upcomingIndex].time
        guard end - start >= minimumGap else { return nil }
        return LyricInterludeWindow(
            upcomingIndex: upcomingIndex, previousIndex: activeIndex,
            start: start, end: end)
    }

    /// Sung end of a line: last word's end, extended by background vocals
    /// that outlast the lead. Line-timed (LRC) lines have no words, so
    /// estimate from text length instead of trusting the next line's start
    /// (which would make every gap zero by construction).
    static func lineEnd(_ line: LyricLine) -> TimeInterval {
        var end = line.words?.last?.end
            ?? line.time + estimatedDuration(of: line.text)
        if let backgroundEnd = line.background?.words?.last?.end {
            end = max(end, backgroundEnd)
        }
        return max(end, line.time)
    }

    private static func estimatedDuration(of text: String) -> TimeInterval {
        let characters = text.filter { !$0.isWhitespace }.count
        return min(max(Double(characters) * 0.32, 1.2), 6)
    }
}
