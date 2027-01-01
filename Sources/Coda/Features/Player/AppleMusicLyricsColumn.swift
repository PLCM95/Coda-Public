import Combine
import Foundation
import SwiftUI

private struct NowPlayingLyricsPresentedKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var nowPlayingLyricsPresented: Bool {
        get { self[NowPlayingLyricsPresentedKey.self] }
        set { self[NowPlayingLyricsPresentedKey.self] = newValue }
    }
}

#if os(iOS)
import UIKit

struct NowPlayingLyricsInterface {
    let isVisible: Bool
    let bottomOverlayHeight: CGFloat
    let onVisibilityChange: (Bool) -> Void
    let onInteraction: () -> Void
}

private struct NowPlayingLyricsInitialFocusPreparedKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

private struct NowPlayingLyricsInterfaceKey: EnvironmentKey {
    static let defaultValue: NowPlayingLyricsInterface? = nil
}

extension EnvironmentValues {
    var nowPlayingLyricsInitialFocusPrepared: (() -> Void)? {
        get { self[NowPlayingLyricsInitialFocusPreparedKey.self] }
        set { self[NowPlayingLyricsInitialFocusPreparedKey.self] = newValue }
    }

    var nowPlayingLyricsInterface: NowPlayingLyricsInterface? {
        get { self[NowPlayingLyricsInterfaceKey.self] }
        set { self[NowPlayingLyricsInterfaceKey.self] = newValue }
    }
}
#endif

/// Traditional → Simplified conversion for lyric *display* only, shared by
/// the three lyric renderers (this column, `LyricsPanel`, desktop lyrics).
///
/// The stored lyrics are never touched: each renderer asks for a converted
/// copy of the line it is about to draw, so the lyrics cache keeps the
/// original text. The lock-screen line converts through `text(_:enabled:)`
/// with the same toggle; the island carries no lyrics. Results are memoised by source
/// string — rows re-render on every line change and must not re-run the
/// ICU transform each time — with the same lock-plus-cap shape as
/// `AudioPlaybackFormat`'s cache.
enum LyricSimplifiedDisplay {
    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cache: [String: String] = [:]
    private nonisolated(unsafe) static var cacheBytes = 0
    /// A song is a few hundred short lines, so 512 entries / 256 KiB of
    /// key+value text is several songs' worth; both caps only guard a
    /// long session hopping between many traditional-lyric tracks.
    private static let cacheLimit = 512
    private static let cacheByteLimit = 256 * 1024

    /// Japanese text must not be Simplified-converted: its kanji would
    /// be rewritten (愛→爱). ParsedLyrics carries no language metadata,
    /// so kana presence is the signal — hiragana, katakana, halfwidth
    /// katakana and the prolonged sound mark.
    static func containsKana(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x3040...0x30FF).contains(scalar.value)
                || (0x31F0...0x31FF).contains(scalar.value)
                || (0xFF66...0xFF9D).contains(scalar.value)
        }
    }

    static func text(_ original: String, enabled: Bool) -> String {
        guard enabled, !original.isEmpty, !containsKana(original) else { return original }
        cacheLock.lock()
        let cached = cache[original]
        cacheLock.unlock()
        if let cached { return cached }
        let converted = original.applyingTransform(
            StringTransform("Traditional-Simplified"), reverse: false) ?? original
        cacheLock.lock()
        let entryBytes = original.utf8.count + converted.utf8.count
        if cache.count >= cacheLimit || cacheBytes + entryBytes > cacheByteLimit {
            cache.removeAll(keepingCapacity: true)
            cacheBytes = 0
        }
        if entryBytes <= cacheByteLimit {
            if let replaced = cache[original] {
                cacheBytes -= original.utf8.count + replaced.utf8.count
            }
            cache[original] = converted
            cacheBytes += entryBytes
        }
        cacheLock.unlock()
        return converted
    }

    /// Whether converting would change anything on screen for these lyrics.
    /// Drives the 「歌词转简体」 button's visibility the way `hasTranslation`
    /// drives the translation button: no traditional text, no button.
    /// Independent of the setting, so the button stays reachable to switch
    /// conversion back on.
    static func hasTraditionalText(_ lyrics: ParsedLyrics?) -> Bool {
        guard let lyrics else { return false }
        // A Japanese song (kana anywhere) never converts, so no button.
        if lyrics.lines.contains(where: { containsKana($0.text) }) { return false }
        return lyrics.lines.contains { line in
            Self.text(line.text, enabled: true) != line.text
                || (line.translation.map { Self.text($0, enabled: true) != $0 } ?? false)
                || (line.background.map { Self.text($0.text, enabled: true) != $0.text } ?? false)
        }
    }

    /// A display copy of `line` with its sung text, translation and
    /// background vocals converted. Romaji is latin already and rides along
    /// untouched; furigana base text converts with the line so the ruby
    /// renderer cannot resurrect the original glyphs. Returns `line` itself
    /// when conversion is off or changes nothing, keeping row identity (and
    /// the equatable-row fast path) intact.
    static func line(_ line: LyricLine, enabled: Bool) -> LyricLine {
        // Furigana ruby or kana anywhere in the line marks it Japanese:
        // leave the whole line (kanji included) untouched.
        guard enabled, line.furigana == nil, !containsKana(line.text),
              !(line.translation.map(containsKana) ?? false),
              !(line.background.map { containsKana($0.text) } ?? false)
        else { return line }
        let convertedText = Self.text(line.text, enabled: true)
        let convertedTranslation = line.translation.map { Self.text($0, enabled: true) }
        let convertedBackground = line.background.map { Self.convertedBackground($0) }
        guard convertedText != line.text || convertedTranslation != line.translation
                || convertedBackground != line.background else { return line }
        return LyricLine(
            id: line.id, time: line.time, text: convertedText,
            translation: convertedTranslation, romaji: line.romaji,
            furigana: line.furigana?.map {
                RubySegment(Self.text($0.text, enabled: true), ruby: $0.ruby)
            },
            words: Self.words(line.words, originalText: line.text, convertedText: convertedText),
            background: convertedBackground, agent: line.agent)
    }

    private static func convertedBackground(_ background: LyricBackground) -> LyricBackground {
        let convertedText = Self.text(background.text, enabled: true)
        let convertedTranslation = background.translation.map { Self.text($0, enabled: true) }
        guard convertedText != background.text
                || convertedTranslation != background.translation else { return background }
        return LyricBackground(
            text: convertedText,
            words: Self.words(background.words, originalText: background.text,
                              convertedText: convertedText),
            translation: convertedTranslation)
    }

    /// Karaoke timings for the converted text. The transform is
    /// character-for-character in practice, so when the counts line up the
    /// converted line is sliced by each word's character count — the words
    /// then join back to exactly the displayed text, which the wipe's
    /// per-character alphas rely on. Any mismatch falls back to converting
    /// each word on its own.
    private static func words(
        _ words: [LyricWord]?, originalText: String, convertedText: String
    ) -> [LyricWord]? {
        guard let words else { return nil }
        guard convertedText.count == originalText.count,
              words.map(\.text).joined() == originalText else {
            return words.map {
                LyricWord(text: Self.text($0.text, enabled: true),
                          start: $0.start, duration: $0.duration)
            }
        }
        var index = convertedText.startIndex
        return words.map { word in
            let end = convertedText.index(index, offsetBy: word.text.count)
            defer { index = end }
            return LyricWord(text: String(convertedText[index..<end]),
                             start: word.start, duration: word.duration)
        }
    }
}

/// Playback following uses the MeloX line-position cascade. The native scroll
/// view still owns browsing, hit testing and accessibility.
struct AppleMusicLyricsColumn: View {
    let lyrics: ParsedLyrics

    /// Only tap-to-seek needs the player. Observing it would re-run this body
    /// (and diff every row) on unrelated updates such as volume or buffering.
    private var player: PlayerService { .shared }
    @ObservedObject private var cursor = PlayerService.shared.lyricsCursor
    /// Plain reference, not observed: the column only reads `suppressed`
    /// at follow time and writes `lyricsPresented`. Observing the gate
    /// re-ran this whole body on every held/suppressed flip; rows still
    /// observe it for their blur, as in beta3.
    private var blurGate: LyricBlurGate { .shared }
    /// Built on appear / lyrics change, never in `init`: the parent
    /// recreates this struct often and an eager build would run each
    /// time even though `@State` keeps only the first value.
    @State private var rowCache: LyricRowCache?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.nowPlayingLyricsPresented) private var isPresented
    #if os(iOS)
    @Environment(\.nowPlayingLyricsInterface) private var lyricsInterface
    @Environment(\.nowPlayingLyricsInitialFocusPrepared) private var onInitialFocusPrepared
    #endif
    @Environment(\.nowPlayingFlushPanelEdges) private var flushPanelEdges
    @State private var activeIndex: Int?
    @State private var displayedActiveIndices: Set<Int> = []
    @State private var isUserScrolling = false
    @State private var scrollGeometry = LyricScrollGeometry()
    #if os(macOS)
    @State private var movement: DesktopLyricScrollTransition?
    #else
    @State private var movement: LyricScrollMovement?
    #endif
    @State private var seekFeedback: LyricSeekFeedback?
    /// Interlude whose dots are live. Armed by `runInterludeGate` only
    /// inside the gap, so no timeline runs while a line is sung.
    @State private var armedInterlude: LyricInterludeWindow?

    /// Current-row centre at 0.57 of the visible area above the playback
    /// controls (user-set position, retained across the upstream revert).
    private let anchorFraction: CGFloat = 0.57

    private var bottomOverlayHeight: CGFloat {
        #if os(iOS)
        lyricsInterface?.bottomOverlayHeight ?? 0
        #else
        0
        #endif
    }

    private func anchorY(height: CGFloat) -> CGFloat {
        max(0, height - bottomOverlayHeight) * anchorFraction
    }

    /// The Mac jumps the scroll view and slides the rows from their old places.
    /// The lazy stack unmounts whatever leaves the scroll view, so departing
    /// lines vanished at once. Extend it above the visible column instead; the
    /// surrounding clip and content shape keep the extra area inert.
    private var overscan: CGFloat {
        #if os(macOS)
        320
        #else
        0
        #endif
    }

    /// `scrollTo` aligns one unit point of the row with the same point of the
    /// (extended) scroll view; solve for the one that lands on `anchor`.
    private func scrollAnchor(for index: Int, height: CGFloat) -> UnitPoint {
        let row = scrollGeometry.measured[index]?.height ?? 60
        let free = height + overscan - row
        guard free > 1 else { return UnitPoint(x: 0.5, y: anchorFraction) }
        let a = (overscan + anchorY(height: height) - row / 2) / free
        return UnitPoint(x: 0.5, y: min(max(a, 0), 1))
    }

    private func scroll(_ proxy: ScrollViewProxy, to index: Int, height: CGFloat, transaction: Transaction) {
        // An unmounted target row has no measured height yet, so the anchor
        // above used the 60pt estimate and can land off-centre (wrapped
        // rows especially). One repeat next tick, after the row mounts and
        // measures, re-issues the identical destination with the real
        // height. Fixed single repeat, no error feedback: it cannot loop.
        let measured = scrollGeometry.mounted.contains(index)
        withTransaction(transaction) {
            proxy.scrollTo(lyrics.lines[index].id, anchor: scrollAnchor(for: index, height: height))
        }
        guard !measured else { return }
        // The row only got its height by scrolling there; settle on it.
        DispatchQueue.main.async {
            guard scrollGeometry.followedIndex == index, lyrics.lines.indices.contains(index) else { return }
            withTransaction(transaction) {
                proxy.scrollTo(lyrics.lines[index].id, anchor: scrollAnchor(for: index, height: height))
            }
        }
    }

    /// True when the column already sits on the active line — the hidden
    /// follow below keeps it there behind the artwork, Apple-style, so a
    /// page switch needs no positioning work at all. The measured-frame
    /// check (not just the followed index) keeps a browsed-away column,
    /// whose followed index tracks the song without scrolling, from
    /// skipping the entry re-centre.
    private func isCentredOnActiveLine(height: CGFloat) -> Bool {
        guard !isUserScrolling, let index = cursor.activeIndex,
              scrollGeometry.followedIndex == index, activeIndex == index,
              let frame = scrollGeometry.frames[index],
              let offset = scrollGeometry.offset else { return false }
        return abs(frame.minY + frame.height / 2 + offset
            - anchorY(height: height)) <= 2
    }

    /// Entry positioning, upstream-shaped: the same unanimated `follow`
    /// issued twice, one runloop apart, then prepared is reported.
    ///
    /// Why twice: the first pass scrolls to a row that may be unmounted,
    /// so its anchor uses the estimated row height and the lazy stack's
    /// estimated offsets; by the second pass the row has mounted and
    /// measured, and the identical destination lands on the real anchor.
    /// Reporting prepared only after the second pass keeps the entrance
    /// gate closed until the column is actually centred, instead of
    /// revealing a stale/dim position or waiting out the fallback.
    ///
    /// Why this cannot oscillate: the pass count is fixed at two, the
    /// destination is the same idempotent anchor formula both times, and
    /// nothing measures the resulting offset to decide another pass.
    /// There is no settle loop, no correction, and no wave suppression.
    /// A generation counter cancels the second pass if the page is left
    /// or the user starts browsing in between; the target is read live
    /// from the cursor, so a line change mid-entry is followed, not
    /// fought.
    private func positionOnEntry(proxy: ScrollViewProxy, height: CGFloat) {
        scrollGeometry.entryGeneration &+= 1
        let generation = scrollGeometry.entryGeneration
        DispatchQueue.main.async {
            guard isPresented, !isUserScrolling,
                  scrollGeometry.entryGeneration == generation else { return }
            displayedActiveIndices = cursor.activeIndices
            activeIndex = cursor.activeIndex
            follow(cursor.activeIndex, proxy: proxy, height: height, animated: false)
            DispatchQueue.main.async {
                guard isPresented, !isUserScrolling,
                      scrollGeometry.entryGeneration == generation else { return }
                displayedActiveIndices = cursor.activeIndices
                follow(cursor.activeIndex, proxy: proxy, height: height, animated: false)
                #if os(iOS)
                onInitialFocusPrepared?()
                #endif
            }
        }
    }

    private func primaryFontSize(width: CGFloat) -> CGFloat {
        // Whole points: a live resize must not retypeset every row each frame.
        min(48, max(36, 36 + (width - 600) * 0.035)).rounded()
    }

    var body: some View {
        GeometryReader { viewport in
            content(viewport: viewport)
        }
    }

    private func content(viewport: GeometryProxy) -> some View {
            let fontSize = primaryFontSize(width: viewport.size.width)
            // Precomputed rows (line + interlude window above it + focus
            // time), rebuilt only when the lyrics change; the body just
            // slices the cache instead of re-enumerating every line and
            // re-deriving the interlude window per render.
            let rows: [LyricColumnRowData]
            if let rowCache, rowCache.matches(lyrics) {
                rows = rowCache.rows
            } else {
                rows = LyricRowCache(lyrics: lyrics).rows
            }
            let interlude: LyricInterludeWindow? = cursor.activeIndex.flatMap { active in
                rows.indices.contains(active + 1) ? rows[active + 1].interludeAbove : nil
            } ?? (cursor.activeIndex == nil ? rows.first?.interludeAbove : nil)
            // Duet overlap: another active voice still singing into the
            // gap suppresses the dots until it finishes.
            let interludeSuppressedUntil = interlude.map { window in
                cursor.activeIndices
                    .filter { $0 != window.previousIndex && lyrics.lines.indices.contains($0) }
                    .map { LyricInterlude.lineEnd(lyrics.lines[$0]) }
                    .max() ?? 0
            } ?? 0
            return ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 25 * fontSize / 36) {
                        Color.clear.frame(height: anchorY(height: viewport.size.height) + overscan)
                        ForEach(rows, id: \.line.id) { row in
                            let index = row.index
                            let line = row.line
                            AppleMusicLyricRow(
                                line: line,
                                isActive: (isPresented ? cursor.activeIndices : displayedActiveIndices).contains(index),
                                distance: index - (activeIndex ?? 0),
                                isBrowsing: isUserScrolling,
                                isSeekTarget: seekFeedback?.index == index,
                                fontSize: fontSize,
                                viewportHeight: viewport.size.height
                            ) {
                                Haptics.fire(.lyricSeek)
                                seekFeedback = LyricSeekFeedback(
                                    index: index, revision: cursor.seekRevision &+ 1
                                )
                                player.seek(to: line.time - player.lyricsTimeOffset)
                                isUserScrolling = false
                                follow(index, proxy: proxy, height: viewport.size.height, animated: true, isManualSeek: true)
                            }
                            // Rows only re-render when their own visual inputs
                            // change; a line change touches a handful of rows.
                            .equatable()
                            // Interlude dots overlay the gap above the
                            // upcoming row: no layout, so the 0.57 anchor,
                            // measured frames and hidden follow are
                            // untouched. Outside the row's own opacity/
                            // blur, which live inside its button label.
                            .overlay(alignment: line.isTrailingAligned ? .topTrailing : .topLeading) {
                                if let interlude, armedInterlude == interlude,
                                   interlude.upcomingIndex == index {
                                    LyricInterludeDots(
                                        window: interlude, fontSize: fontSize,
                                        suppressedUntil: interludeSuppressedUntil
                                    )
                                    .offset(y: -(25 * fontSize / 36 / 2
                                        + LyricInterludeDots.diameter(fontSize: fontSize) / 2))
                                }
                            }
                            #if os(macOS)
                            .modifier(DesktopLyricScrollPosition(phase: movement?.position(for: index) ?? .idle))
                            #else
                            .modifier(LyricScrollPosition(index: index, movement: movement, geometry: scrollGeometry))
                            #endif
                            // Measure outside the follow offset: a frame read
                            // inside it includes the animated displacement, and
                            // the next line change would start from that error.
                            // Writing frames directly avoids merging a
                            // preference dictionary across every visible row.
                            .onGeometryChange(for: CGRect.self) { row in
                                row.frame(in: .named("appleMusicLyricContent"))
                            } action: { frame in
                                scrollGeometry.measured[index] = frame
                            }
                            // A retained row can reappear with an unchanged
                            // frame, which reports no new geometry.
                            .onAppear { scrollGeometry.mounted.insert(index) }
                            .onDisappear { scrollGeometry.mounted.remove(index) }
                            .id(line.id)
                            .accessibilityIdentifier("syncedLyricLine-\(index)")
                        }
                        Color.clear.frame(height: viewport.size.height - anchorY(height: viewport.size.height))
                    }
                    .padding(.horizontal, flushPanelEdges ? 24 : 28)
                    .coordinateSpace(name: "appleMusicLyricContent")
                    .background {
                        GeometryReader { content in
                            Color.clear.preference(
                                key: LyricsScrollOffset.self,
                                value: content.frame(in: .named("appleMusicLyricViewport")).minY
                            )
                        }
                    }
                    #if os(iOS)
                    .background {
                        // A background receives only unclaimed taps, which
                        // toggle the controls. Lyric buttons only seek.
                        // The column extends behind the controls; keep
                        // the tap area out of that band so control taps
                        // never toggle fullscreen.
                        Color.clear
                            .padding(.bottom, lyricsInterface?.bottomOverlayHeight ?? 0)
                            .contentShape(Rectangle())
                            .onTapGesture { lyricsInterface?.onInteraction() }
                            .accessibilityHidden(true)
                    }
                    .background {
                        if let lyricsInterface, isPresented {
                            LyricsInterfaceScrollObserver(interface: lyricsInterface)
                        }
                    }
                    #endif
                }
                #if os(macOS)
                .scrollClipDisabled()
                .padding(.top, -overscan)
                #endif
                .coordinateSpace(name: "appleMusicLyricViewport")
                // Scroll masks only affect drawing. Keep offscreen lyric-row
                // buttons from receiving taps outside the visible column.
                .contentShape(Rectangle())
                .clipped()
                .accessibilityIdentifier("syncedLyricsScroll")
                .mask {
                    lyricsViewportMask(height: viewport.size.height)
                }
                .padding(.horizontal, flushPanelEdges ? -24 : 0)
                .task(id: InterludeGateKey(
                    window: interlude, seekRevision: cursor.seekRevision,
                    isPresented: isPresented)) {
                    await runInterludeGate(interlude)
                }
                .task(id: movement?.id) {
                    #if os(macOS)
                    await runDesktopMovement(proxy: proxy, height: viewport.size.height)
                    #else
                    // A revised lazy height can end the native scroll short of
                    // the destination; never leave rows displaced afterwards.
                    guard let current = movement else { return }
                    do { try await Task.sleep(for: .seconds(current.duration + 0.4)) } catch { return }
                    if movement?.id == current.id { movement = nil }
                    #endif
                }
                .onPreferenceChange(LyricsScrollOffset.self) { offset in
                    scrollGeometry.offset = offset
                    #if os(iOS)
                    if let movement {
                        scrollGeometry.movingOffset = offset
                        if let offset, movement.hasArrived(at: offset) {
                            self.movement = nil
                        }
                    }
                    #endif
                }
                .task(id: seekFeedback?.id) {
                    guard let feedback = seekFeedback else { return }
                    // Keep confirmation through the scroll spring, including
                    // tapping the current line. A new tap cancels this task.
                    do {
                        try await Task.sleep(for: .milliseconds(reduceMotion ? 150 : 380))
                        for _ in 0..<40 {
                            try Task.checkCancellation()
                            guard seekFeedback?.id == feedback.id else { return }
                            if !isDesktopAnimating,
                               let frame = scrollGeometry.frames[feedback.index], let offset = scrollGeometry.offset,
                               cursor.activeIndex == feedback.index,
                               abs(frame.minY + frame.height / 2 + offset
                                   - anchorY(height: viewport.size.height)) <= 2 {
                                break
                            }
                            try await Task.sleep(for: .milliseconds(50))
                        }
                    } catch { return }
                    guard seekFeedback?.id == feedback.id else { return }
                    seekFeedback = nil
                }
                .onChange(of: isUserScrolling) { browsing in
                    if browsing {
                        seekFeedback = nil
                        movement = nil
                        scrollGeometry.entryGeneration &+= 1
                    }
                }
                .onDisappear {
                    seekFeedback = nil
                    movement = nil
                }
                .onChange(of: isPresented) { visible in
                    seekFeedback = nil
                    movement = nil
                    blurGate.lyricsPresented = visible
                    if visible {
                        if isCentredOnActiveLine(height: viewport.size.height) {
                            // Hidden follow kept the column on the active
                            // line behind the artwork: the switch is pure
                            // reveal, zero positioning, prepared at once.
                            displayedActiveIndices = cursor.activeIndices
                            #if os(iOS)
                            onInitialFocusPrepared?()
                            #endif
                        } else {
                            // Stale position (backgrounded, browsed away,
                            // geometry moved): re-centre and report
                            // prepared after, as before. Deferred one
                            // tick inside positionOnEntry, so frame 1 of
                            // the artwork shrink stays free of layout work.
                            positionOnEntry(proxy: proxy, height: viewport.size.height)
                        }
                    } else {
                        scrollGeometry.entryGeneration &+= 1
                    }
                }
                .onChange(of: cursor.activeIndices) { indices in
                    displayedActiveIndices = indices
                }
                .onChange(of: reduceMotion) { reduced in
                    if reduced { movement = nil }
                }
                .onAppear {
                    if !(rowCache?.matches(lyrics) ?? false) {
                        rowCache = LyricRowCache(lyrics: lyrics)
                    }
                    blurGate.lyricsPresented = isPresented
                    activeIndex = cursor.activeIndex
                    displayedActiveIndices = cursor.activeIndices
                    scrollGeometry.followedIndex = cursor.activeIndex
                    scrollGeometry.handledRevision = cursor.seekRevision
                    if isPresented {
                        positionOnEntry(proxy: proxy, height: viewport.size.height)
                    } else {
                        // Pre-centre behind the artwork; prepared is only
                        // reported for a visible entry.
                        DispatchQueue.main.async {
                            follow(cursor.activeIndex, proxy: proxy, height: viewport.size.height, animated: false)
                        }
                    }
                }
                .onChange(of: cursor.activeIndex) { index in
                    guard isPresented else {
                        // Hidden follow, Apple-style: keep the column on
                        // the active line behind the artwork with one
                        // unanimated scroll per line advance, so switching
                        // to lyrics is reveal-only. No wave, no blur (the
                        // gate reads lyricsPresented), no karaoke wipe.
                        // Backgrounded windows freeze; entry re-centres.
                        guard MainWindowVisibility.shared.isVisible else { return }
                        scrollGeometry.handledRevision = cursor.seekRevision
                        displayedActiveIndices = cursor.activeIndices
                        if index != scrollGeometry.followedIndex || activeIndex != index {
                            follow(index, proxy: proxy, height: viewport.size.height, animated: false)
                        }
                        return
                    }
                    // A seek publishes its new line together with a revision:
                    // restore the position instead of animating across the song.
                    let seeked = scrollGeometry.handledRevision.map { $0 != cursor.seekRevision } ?? false
                    scrollGeometry.handledRevision = cursor.seekRevision
                    // The tap already requested its scroll. Do not restart
                    // that animation when the playback cursor catches up.
                    if let feedback = seekFeedback {
                        if index == feedback.index { return }
                        seekFeedback = nil
                    }
                    if seeked {
                        follow(index, proxy: proxy, height: viewport.size.height, animated: false)
                    } else if isUserScrolling {
                        activeIndex = index
                        scrollGeometry.followedIndex = index
                    } else if index != scrollGeometry.followedIndex {
                        follow(index, proxy: proxy, height: viewport.size.height, animated: !blurGate.suppressed)
                    }
                }
                .onChange(of: cursor.seekRevision) { _ in
                    scrollGeometry.handledRevision = cursor.seekRevision
                    guard isPresented || MainWindowVisibility.shared.isVisible else { return }
                    if let feedback = seekFeedback,
                       feedback.revision == cursor.seekRevision || feedback.index == cursor.activeIndex { return }
                    // Resyncs after playback starts keep the same line. Do not
                    // cut its running scroll or pull a browsing reader back.
                    if cursor.activeIndex == scrollGeometry.followedIndex,
                       isUserScrolling || movement != nil { return }
                    seekFeedback = nil
                    follow(cursor.activeIndex, proxy: proxy, height: viewport.size.height, animated: false)
                }
                .onChange(of: lyrics) { newLyrics in
                    rowCache = LyricRowCache(lyrics: newLyrics)
                    seekFeedback = nil
                    if isPresented {
                        positionOnEntry(proxy: proxy, height: viewport.size.height)
                    } else if MainWindowVisibility.shared.isVisible {
                        follow(cursor.activeIndex, proxy: proxy, height: viewport.size.height, animated: false)
                    }
                }
                #if os(macOS)
                .task(id: viewport.size) {
                    // Live resize can deliver a new size each frame. Only the
                    // final layout needs to restore the current lyric's anchor.
                    do {
                        try await Task.sleep(nanoseconds: 120_000_000)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, !isUserScrolling else { return }
                    follow(activeIndex, proxy: proxy, height: viewport.size.height, animated: false)
                }
                #else
                .onChange(of: viewport.size) { _ in
                    DispatchQueue.main.async {
                        if !isUserScrolling {
                            follow(activeIndex, proxy: proxy, height: viewport.size.height, animated: false)
                        }
                    }
                }
                #endif
                .lyricsScrollTracking(isUserScrolling: $isUserScrolling) {
                    if isPresented {
                        follow(cursor.activeIndex, proxy: proxy, height: viewport.size.height, animated: true, isBrowsingReturn: true)
                    } else if MainWindowVisibility.shared.isVisible {
                        follow(cursor.activeIndex, proxy: proxy, height: viewport.size.height, animated: false)
                    }
                }
            }
    }

    private func lyricsViewportMask(height: CGFloat) -> some View {
        #if os(iOS)
        let overlay = lyricsInterface.map { $0.isVisible ? $0.bottomOverlayHeight : 0 } ?? 0
        #else
        let overlay: CGFloat = 0
        #endif
        let bottom = min(1, max(0.12, (height - overlay) / max(height, 1)))
        return LinearGradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black, location: min(0.10, bottom * 0.2)),
            .init(color: .black, location: max(0.10, bottom - 0.10)),
            .init(color: .clear, location: bottom),
            .init(color: .clear, location: 1)
        ], startPoint: .top, endPoint: .bottom)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.34), value: bottom)
    }

    private func follow(
        _ index: Int?, proxy: ScrollViewProxy, height: CGFloat, animated: Bool,
        isManualSeek: Bool = false, isBrowsingReturn: Bool = false
    ) {
        scrollGeometry.followedIndex = index
        guard let index, lyrics.lines.indices.contains(index) else {
            activeIndex = nil
            movement = nil
            if !lyrics.lines.isEmpty {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = !animated
                withTransaction(transaction) {
                    proxy.scrollTo(lyrics.lines[0].id, anchor: scrollAnchor(for: 0, height: height))
                }
            }
            return
        }
        let previous = activeIndex
        let allowsMotion = animated && !reduceMotion
        let next = index + 1
        let remaining = !isManualSeek && lyrics.lines.indices.contains(next)
            ? cursor.timeUntilFocus(at: lyrics.lines[next].time) : nil
        let hasTime = remaining.map { $0 >= 0.12 } ?? true
        #if os(macOS)
        let nextMovement = allowsMotion && hasTime
            ? makeDesktopMovement(to: index, from: previous, height: height, remaining: remaining,
                                  forced: isManualSeek || isBrowsingReturn)
            : nil
        activeIndex = index
        movement = nextMovement
        if nextMovement != nil { return }
        var transaction = Transaction(animation: nil)
        if allowsMotion {
            transaction.animation = .easeInOut(duration: min(0.35, max(0.10, remaining ?? 0.35)))
        } else {
            transaction.disablesAnimations = true
        }
        #else
        let nextMovement = allowsMotion && hasTime
            ? makeMovement(to: index, from: previous, height: height, remaining: remaining,
                           forced: isManualSeek || isBrowsingReturn)
            : nil
        var transaction = Transaction(animation: nil)
        if let nextMovement {
            transaction.animation = nextMovement.animation
        } else if allowsMotion {
            // Even without mounted geometry, let the native scroll view
            // move continuously during playback and lyric taps.
            transaction.animation = .easeInOut(duration: min(0.35, max(0.10, remaining ?? 0.35)))
        } else {
            transaction.disablesAnimations = true
        }
        activeIndex = index
        if nextMovement != nil { scrollGeometry.movingOffset = scrollGeometry.offset }
        movement = nextMovement
        #endif
        scroll(proxy, to: index, height: height, transaction: transaction)
    }

    private var isDesktopAnimating: Bool {
        #if os(macOS)
        return movement != nil
        #else
        return false
        #endif
    }

    #if os(macOS)
    private func makeDesktopMovement(
        to index: Int, from previous: Int?, height: CGFloat, remaining: TimeInterval?, forced: Bool
    ) -> DesktopLyricScrollTransition? {
        guard height > 0, let offset = scrollGeometry.offset, let target = scrollGeometry.frames[index] else {
            return nil
        }
        let distance = target.minY + offset - (anchorY(height: height) - target.height / 2)
        guard abs(distance) >= 1, abs(distance) < height * 0.75 else { return nil }
        return DesktopLyricScrollTransition(
            targetIndex: index, originIndex: previous, originOffset: offset, frames: scrollGeometry.frames,
            viewportHeight: height, timedWordGap: timedWordGap(from: previous, to: index, forced: forced),
            maximumDuration: remaining.map { $0 * 0.8 }, carrying: movement
        )
    }

    private func runDesktopMovement(proxy: ScrollViewProxy, height: CGFloat) async {
        guard var current = movement, current.startedAt == nil else { return }
        let index = current.targetIndex
        guard lyrics.lines.indices.contains(index) else { return }
        // Install the preparation phase before issuing the one-way scroll
        // request. The visual effect keeps each row at its current screen Y.
        await Task.yield()
        guard !Task.isCancelled, movement?.id == current.id else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        scroll(proxy, to: index, height: height, transaction: transaction)
        do {
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(8))
                guard movement?.id == current.id else { return }
                if let offset = scrollGeometry.offset, let frame = scrollGeometry.frames[index],
                   abs(frame.minY + offset - (anchorY(height: height) - frame.height / 2)) <= 1 {
                    break
                }
            }
            guard let offset = scrollGeometry.offset else {
                withTransaction(transaction) { movement = nil }
                return
            }
            // If the lazy stack revised its estimated heights, settle at
            // the measured positions instead of dropping the prepared offset.
            current.start(at: .now, frames: scrollGeometry.frames, scrollOffset: offset, viewportHeight: height)
            withTransaction(transaction) { movement = current }
            try await Task.sleep(for: .seconds(current.duration + 0.05))
        } catch { return }
        guard !Task.isCancelled, movement?.id == current.id else { return }
        withTransaction(transaction) { movement = nil }
    }
    #else
    private func makeMovement(
        to index: Int, from previous: Int?, height: CGFloat, remaining: TimeInterval?, forced: Bool
    ) -> LyricScrollMovement? {
        guard height > 0, let offset = scrollGeometry.offset, let target = scrollGeometry.frames[index] else {
            return nil
        }
        let destination = anchorY(height: height) - target.height / 2 - target.minY
        let distance = offset - destination
        // Distant targets use the native animation without per-row lag.
        guard abs(distance) >= 1, abs(distance) < height * 0.75 else { return nil }

        let frames = scrollGeometry.frames
        let visible = frames.keys.filter { row in
            guard let frame = frames[row] else { return false }
            let carried = movement?.offset(for: row, scrollOffset: offset) ?? 0
            let currentY = frame.minY + offset + carried
            let targetY = frame.minY + destination
            return (currentY < height && currentY + frame.height > 0)
                || (targetY < height && targetY + frame.height > 0)
        }
        guard let first = visible.min(), let last = visible.max() else { return nil }
        let rows = frames.keys.filter { (first...last).contains($0) }.sorted()
        let orderedRows = distance < 0 ? Array(rows.reversed()) : rows
        let spring = timedWordGap(from: previous, to: index, forced: forced).map(LyricScrollSpring.timedWord)
            ?? .lineChange
        return LyricScrollMovement(
            origin: offset,
            destination: destination,
            rows: orderedRows,
            delayStep: distance < 0 ? 0.025 : 0.05,
            spring: spring,
            maximumDuration: remaining.map { $0 * 0.8 }
        ) { row in
            movement?.offset(for: row, scrollOffset: offset) ?? 0
        }
    }
    #endif

    private func timedWordGap(from previous: Int?, to index: Int, forced: Bool) -> TimeInterval? {
        guard !forced, let previous, let timeline = lyrics.timeline,
              timeline.indices.contains(previous), timeline.indices.contains(index),
              timeline[previous].timingKind == .precise, timeline[index].timingKind == .precise,
              lyrics.lines[previous].words?.isEmpty == false, lyrics.lines[index].words?.isEmpty == false,
              let duration = timeline[previous].duration, duration.isFinite, duration >= 0 else {
            return nil
        }
        let gap = timeline[index].time - (timeline[previous].time + duration)
        return gap.isFinite ? gap : nil
    }

    /// Arms the interlude dots only while playback is inside the gap.
    /// Polls at most twice a second toward the next boundary instead of
    /// running a timeline through the preceding line; the dots' own
    /// timeline then exists solely for the wait. Pause freezes
    /// `playbackTime`, so the dots freeze lit and never collapse early;
    /// a seek restarts this task via the gate key and re-derives state
    /// from the clock, so no stale armed window can survive it.
    private func runInterludeGate(_ window: LyricInterludeWindow?) async {
        guard let window, isPresented else {
            if armedInterlude != nil { armedInterlude = nil }
            return
        }
        while !Task.isCancelled {
            let time = cursor.playbackTime
            if time >= window.start, time < window.end {
                if armedInterlude != window { armedInterlude = window }
            } else if armedInterlude == window {
                armedInterlude = nil
            }
            // Past the end the next line normally replaces this candidate
            // and cancels the task; keep polling meanwhile so a jump back
            // into the same window re-arms without a key change.
            let boundary = time < window.start ? window.start : window.end
            let remaining = time >= window.end
                ? 0.5 : (cursor.timeUntilFocus(at: boundary) ?? 0.5)
            do {
                try await Task.sleep(for: .seconds(min(max(remaining, 0.05), 0.5)))
            } catch { return }
        }
    }
}

/// One precomputed lyric row: the line, the interlude window whose dots
/// sit above it (if the gap before it is long enough), and its focus
/// time. Built once per lyrics change, not per body render.
private struct LyricColumnRowData {
    let index: Int
    let line: LyricLine
    let interludeAbove: LyricInterludeWindow?
    let focusTime: TimeInterval
}

private struct LyricRowCache {
    let rows: [LyricColumnRowData]
    private let fingerprint: [Double]

    init(lyrics: ParsedLyrics) {
        rows = lyrics.lines.enumerated().map { index, line in
            LyricColumnRowData(
                index: index, line: line,
                interludeAbove: LyricInterlude.window(
                    lines: lyrics.lines, activeIndex: index == 0 ? nil : index - 1),
                focusTime: line.time)
        }
        fingerprint = Self.fingerprint(of: lyrics)
    }

    func matches(_ lyrics: ParsedLyrics) -> Bool {
        fingerprint == Self.fingerprint(of: lyrics)
    }

    /// Cheap identity for the cache: line count, edge ids/times and the
    /// summed line times. A same-shape lyrics swap that also preserved
    /// all of these would still be caught by the column's
    /// `onChange(of: lyrics)` rebuild one tick later.
    private static func fingerprint(of lyrics: ParsedLyrics) -> [Double] {
        [
            Double(lyrics.lines.count),
            Double(lyrics.lines.first?.id ?? -1),
            lyrics.lines.first?.time ?? -1,
            Double(lyrics.lines.last?.id ?? -1),
            lyrics.lines.last?.time ?? -1,
            lyrics.lines.reduce(0) { $0 + $1.time },
            lyrics.hasTranslation ? 1 : 0,
            lyrics.hasRomaji ? 1 : 0,
        ]
    }
}

private struct InterludeGateKey: Equatable {
    let window: LyricInterludeWindow?
    let seekRevision: UInt
    let isPresented: Bool
}

private final class LyricScrollGeometry: ObservableObject {
    var measured: [Int: CGRect] = [:]
    var mounted: Set<Int> = []
    var frames: [Int: CGRect] { measured.filter { mounted.contains($0.key) } }
    /// The line the column last moved to, and the seek revision it has applied.
    /// Read back within one update, where `@State` may still hold the old value.
    var followedIndex: Int?
    var handledRevision: UInt?
    /// Cancels a pending entry-positioning pass when the page is left or
    /// browsing starts. Plain stored value: bumping it must not re-render.
    var entryGeneration = 0
    var offset: CGFloat?
    #if os(iOS)
    @Published var movingOffset: CGFloat?
    #endif
}

#if os(iOS)
private struct LyricScrollMovement {
    let id = UUID()
    let duration: TimeInterval
    private struct Row {
        let initialOffset: CGFloat
        let lag: CGFloat
    }

    func hasArrived(at offset: CGFloat) -> Bool {
        (origin > destination ? offset - destination : destination - offset) <= 0.5
    }

    func containsRow(_ index: Int) -> Bool {
        rows[index] != nil
    }

    private let origin: CGFloat
    private let destination: CGFloat
    private let rows: [Int: Row]
    let animation: Animation

    init(
        origin: CGFloat, destination: CGFloat, rows: [Int], delayStep: TimeInterval, spring: LyricScrollSpring,
        maximumDuration: TimeInterval?, initialOffset: (Int) -> CGFloat
    ) {
        self.origin = origin
        self.destination = destination
        self.rows = Dictionary(uniqueKeysWithValues: rows.enumerated().map { order, index in
            let delay = Double(max(order - 1, 0)) * delayStep
            return (index, Row(initialOffset: initialOffset(index), lag: min(delay / spring.duration, 0.8)))
        })
        let fullDuration = spring.duration + Double(max(rows.count - 2, 0)) * delayStep
        let duration = min(fullDuration, maximumDuration ?? fullDuration)
        self.duration = duration
        animation = spring.animation(duration: duration)
    }

    func offset(for index: Int, scrollOffset: CGFloat?) -> CGFloat {
        guard let row = rows[index], let scrollOffset else { return 0 }
        let distance = origin - destination
        let progress = min(max((origin - scrollOffset) / distance, 0), 1)
        guard progress > 0 else { return row.initialOffset }
        guard progress < 1 else { return 0 }
        // Remap native progress so trailing rows start slower and catch up.
        // The correction is zero at the destination, even when the platform
        // applies its own scroll curve or finishes early.
        let rowProgress = progress * progress / (progress + row.lag * (1 - progress))
        return distance * (progress - rowProgress) + row.initialOffset * (1 - rowProgress)
    }
}

/// MeloX's line-change and timed-word spring parameters, used by the native
/// scroll animation on both platforms.
private struct LyricScrollSpring {
    static let lineChange = Self(frequency: 10, dampingRatio: 0.9)

    private let attenuation: Double
    private let frequency: Double
    let duration: TimeInterval

    private init(frequency: Double, dampingRatio: Double) {
        self.frequency = frequency
        attenuation = frequency * dampingRatio
        let oscillation = frequency * sqrt(1 - dampingRatio * dampingRatio)
        let envelope = hypot(1, attenuation / oscillation)
        duration = log(envelope / 0.005) / attenuation
    }

    static func timedWord(gap: TimeInterval) -> Self {
        guard gap.isFinite else { return .lineChange }
        let progress = min(max((gap - 0.20) / 0.55, 0), 1)
        let period = 0.48 + progress * 0.27
        return Self(frequency: 2 * .pi / period, dampingRatio: 0.90 - progress * 0.12)
    }

    func animation(duration: TimeInterval) -> Animation {
        let speed = self.duration / duration
        let scaledFrequency = frequency * speed
        return .interpolatingSpring(
            mass: 1, stiffness: scaledFrequency * scaledFrequency, damping: 2 * attenuation * speed
        )
    }
}

private struct LyricScrollPosition: ViewModifier {
    let index: Int
    let movement: LyricScrollMovement?
    let geometry: LyricScrollGeometry

    func body(content: Content) -> some View {
        if let movement, movement.containsRow(index) {
            content.modifier(ActiveLyricScrollPosition(index: index, movement: movement, geometry: geometry))
        } else {
            content
        }
    }
}

private struct ActiveLyricScrollPosition: ViewModifier {
    let index: Int
    let movement: LyricScrollMovement
    @ObservedObject var geometry: LyricScrollGeometry

    func body(content: Content) -> some View {
        let offset = movement.offset(for: index, scrollOffset: geometry.movingOffset)
        content
            .offset(y: offset)
            .animation(nil, value: offset)
    }
}
#endif

private struct LyricSeekFeedback {
    let id = UUID()
    let index: Int
    let revision: UInt
}

#if os(iOS)
/// Bridges normalized scroll-offset tracking to iOS 16. Observing the
/// existing scroll view avoids an extra recognizer competing with lyric taps.
private struct LyricsInterfaceScrollObserver: UIViewRepresentable {
    let interface: NowPlayingLyricsInterface

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        view.interface = interface
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        if view.interface?.isVisible != interface.isVisible {
            view.tracker.begin(isInterfaceVisible: interface.isVisible)
        }
        view.interface = interface
        view.connect()
    }

    static func dismantleUIView(_ view: Probe, coordinator: ()) {
        view.disconnect()
    }

    final class Probe: UIView {
        var interface: NowPlayingLyricsInterface?
        private var lastViewportSize = CGSize.zero
        var tracker = LyricsScrollInterfaceVisibilityTracker()
        private weak var scrollView: UIScrollView?
        private var observation: NSKeyValueObservation?
        private var lastOffset: CGFloat = 0

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { disconnect() } else { connect() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            connect()
        }

        func connect() {
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    guard scrollView !== scroll else { return }
                    disconnect()
                    scrollView = scroll
                    lastOffset = normalizedOffset(scroll)
                    lastViewportSize = scroll.bounds.size
                    scroll.panGestureRecognizer.addTarget(self, action: #selector(didPan(_:)))
                    observation = scroll.observe(\.contentOffset, options: [.new]) { [weak self] scroll, _ in
                        self?.didScroll(scroll)
                    }
                    return
                }
                ancestor = view.superview
            }
        }

        func disconnect() {
            scrollView?.panGestureRecognizer.removeTarget(self, action: #selector(didPan(_:)))
            observation = nil
            scrollView = nil
            tracker.end()
        }

        private func normalizedOffset(_ scroll: UIScrollView) -> CGFloat {
            let insets = scroll.adjustedContentInset
            let maximum = max(scroll.contentSize.height + insets.top + insets.bottom - scroll.bounds.height, 0)
            return min(max(scroll.contentOffset.y + insets.top, 0), maximum)
        }

        @objc private func didPan(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began, let scrollView {
                lastOffset = normalizedOffset(scrollView)
                // Touches starting in the controls band (e.g. tapping a
                // utility button with a slight slide) must not drive
                // the hide-controls tracking; only lyric-area drags do.
                let overlay = interface?.bottomOverlayHeight ?? 0
                if overlay > 0,
                   gesture.location(in: scrollView).y > scrollView.bounds.height - overlay {
                    tracker.end()
                    return
                }
                tracker.begin(isInterfaceVisible: interface?.isVisible ?? true)
            } else if gesture.state == .cancelled || gesture.state == .failed {
                tracker.end()
            }
        }

        private func didScroll(_ scroll: UIScrollView) {
            let offset = normalizedOffset(scroll)
            guard lastViewportSize == scroll.bounds.size else {
                lastViewportSize = scroll.bounds.size
                lastOffset = offset
                return
            }
            let delta = offset - lastOffset
            lastOffset = offset
            // Retain manual browsing through inertia. Automatic
            // following and edge rubber-banding cannot hide or reveal controls.
            guard scroll.isDragging || scroll.isDecelerating else {
                tracker.end()
                return
            }
            if let visible = tracker.update(offsetDelta: delta, hideThreshold: 200) {
                interface?.onVisibilityChange(visible)
            }
        }
    }
}
#endif

/// Each blurred row is its own offscreen pass. While the player zooms in or
/// out, or the system scales the window for the app switcher, every one of
/// them is re-rendered each frame in the compositor; the transition stutters
/// even with an idle main thread. Rows render sharp until the motion settles.
@MainActor
final class LyricBlurGate: ObservableObject {
    static let shared = LyricBlurGate()
    @Published private(set) var suppressed = false
    /// True while an interactive dismissal drag (or its settle) is held:
    /// lyric blur, the fluid background and the motion cover all rest, so
    /// the compositor only transforms layers. The lyric clock keeps running.
    @Published private(set) var held = false
    /// Whether the lyrics column is on screen. Plain stored value, not
    /// published: flipping it must not invalidate every row at switch
    /// time. Rows read it when they re-render for other reasons (line
    /// advance, suppression lifting), which is exactly when hidden blur
    /// would otherwise cost offscreen passes behind the artwork.
    var lyricsPresented = true

    private var transitioning = false
    private var inactive = false
    private var settle: Task<Void, Never>?
    private var holds: Set<String> = []
    private var releaseTasks: [String: Task<Void, Never>] = [:]
    private var watchdog: Task<Void, Never>?
    private var subscriptions: Set<AnyCancellable> = []

    private init() {
        PlayerService.shared.$showNowPlaying
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.beginTransition() }
            .store(in: &subscriptions)
        // Blur yields as soon as the app resigns (the switcher scales the window
        // then), even though the karaoke wipe keeps running until background.
        MainWindowVisibility.shared.$isActive
            .removeDuplicates()
            .sink { [weak self] active in
                self?.inactive = !active
                self?.refresh()
            }
            .store(in: &subscriptions)
    }

    func beginArtworkTransition(duration: TimeInterval = 0.40) {
        beginTransition(duration: duration)
        // Also hold the full unload for the travel: `transitioning` alone
        // only suppresses lyric blur, leaving the fluid background rendering
        // and the motion cover decoding while the artwork scales — the
        // compositor then transforms layers over two live GPU streams.
        hold("artwork-transition")
        release("artwork-transition", after: duration)
    }

    private func beginTransition(duration: TimeInterval = 0.70) {
        transitioning = true
        refresh()
        settle?.cancel()
        settle = Task { [weak self] in
            // Allow the zoom or artwork-to-lyrics presentation to land.
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.transitioning = false
            self.refresh()
        }
    }

    /// Hold load-shedding for one source (coordinator probe, transform
    /// polling, legacy pan). Sources are independent: the gate lifts only
    /// when every source has released.
    func hold(_ source: String) {
        releaseTasks[source]?.cancel()
        releaseTasks[source] = nil
        if holds.insert(source).inserted {
            RunLog.info(.performance, "[下滑降载] hold \(source) 活跃源 \(holds.sorted().joined(separator: ","))")
        }
        armWatchdog()
        refresh()
    }

    /// Release one source after a delay, so the settle animation lands
    /// before blur/background work resumes (cancel ~0.5s, commit ~0.15s).
    func release(_ source: String, after delay: TimeInterval = 0.5) {
        guard holds.contains(source) else { return }
        releaseTasks[source]?.cancel()
        releaseTasks[source] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.releaseTasks[source] = nil
            self.holds.remove(source)
            RunLog.info(.performance, "[下滑降载] release \(source) 活跃源 \(self.holds.sorted().joined(separator: ","))")
            self.refresh()
        }
    }

    /// A stuck probe must never freeze the page for good. Polling refreshes
    /// its hold every frame while the surface is displaced, so a genuine
    /// long drag keeps re-arming this; only a dead source times out.
    private func armWatchdog() {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled, let self, !self.holds.isEmpty else { return }
            RunLog.warning(.performance, "[下滑降载] 超时兜底释放 \(self.holds.sorted().joined(separator: ","))")
            self.holds.removeAll()
            self.refresh()
        }
    }

    private func refresh() {
        let nextHeld = !holds.isEmpty
        if nextHeld != held { held = nextHeld }
        let next = transitioning || inactive || nextHeld
        if next != suppressed { suppressed = next }
    }
}

private struct AppleMusicLyricRow: View, Equatable {
    let line: LyricLine
    let isActive: Bool
    let distance: Int
    let isBrowsing: Bool
    let isSeekTarget: Bool
    let fontSize: CGFloat
    let viewportHeight: CGFloat
    let seek: () -> Void

    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @ObservedObject private var blurGate = LyricBlurGate.shared

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.line == rhs.line && lhs.isActive == rhs.isActive
            && lhs.visualDistance == rhs.visualDistance && lhs.isBrowsing == rhs.isBrowsing
            && lhs.isSeekTarget == rhs.isSeekTarget && lhs.fontSize == rhs.fontSize
            && lhs.viewportHeight == rhs.viewportHeight
    }

    // Both blur and opacity have reached their limits by six rows away.
    private nonisolated var visualDistance: Int { min(max(distance, -6), 6) }

    private var opacity: Double {
        if isActive || isSeekTarget { return 1 }
        if isBrowsing || contrast == .increased { return 0.72 }
        return distance < 0 ? 0.30 : max(0.30, 0.58 - Double(abs(distance)) * 0.055)
    }

    private var blur: CGFloat {
        guard !isActive, !isSeekTarget, !isBrowsing, contrast != .increased,
              blurGate.lyricsPresented, !blurGate.suppressed else { return 0 }
        return min(3.5, CGFloat(abs(distance)) * 0.65)
    }

    private var glows: Bool {
        isActive && !(settings.verbatimLyrics && line.words?.isEmpty == false)
    }

    private var annotationFont: Font {
        let showsRomanization = settings.lyricsAnnotation == .romaji && line.romaji != nil
        #if os(iOS)
        let size = UIFont.preferredFont(forTextStyle: showsRomanization ? .callout : .title3).pointSize
        #else
        // Match iOS Callout and Title 3 at the default text size.
        let size: CGFloat = showsRomanization ? 16 : 20
        #endif
        return .system(size: size, weight: .bold)
    }

    private var annotationColor: Color {
        .white.opacity(isActive ? 0.76 : 0.25)
    }

    @ViewBuilder
    private var romanization: some View {
        if settings.lyricsAnnotation == .romaji, let romaji = line.romaji {
            Text(romaji)
                .font(annotationFont)
                .foregroundStyle(annotationColor)
                .padding(.bottom, 5)
        }
    }

    private var isTrailing: Bool { line.isTrailingAligned }
    private var horizontalAlignment: HorizontalAlignment { isTrailing ? .trailing : .leading }
    private var frameAlignment: Alignment { isTrailing ? .trailing : .leading }
    private var textAlignment: TextAlignment { isTrailing ? .trailing : .leading }
    private var nsTextAlignment: NSTextAlignment { isTrailing ? .right : .left }
    private var scaleAnchor: UnitPoint { isTrailing ? .trailing : .leading }

    /// TTML background vocals: the same karaoke renderer at a smaller size,
    /// dimmer than the lead so the two parts read apart. Takes the row's
    /// display line so the background converts with the lead.
    @ViewBuilder
    private func backgroundVocal(_ displayLine: LyricLine) -> some View {
        if let background = displayLine.background {
            VStack(alignment: horizontalAlignment, spacing: 0) {
                LyricMainText(
                    line: background.line(id: line.id, time: line.time, agent: line.agent), isActive: isActive,
                    size: fontSize * 0.62, weight: .semibold,
                    verbatim: settings.verbatimLyrics, alignment: nsTextAlignment, inactiveOpacity: 1
                )
                .opacity(0.78)
                if settings.showLyricsTranslation, let translation = background.translation {
                    Text(translation)
                        .font(annotationFont)
                        .padding(.top, 4)
                        .foregroundStyle(annotationColor)
                }
            }
            .padding(.top, 8)
        }
    }

    var body: some View {
        // Display copy only: `line` (and the stored lyrics behind it) keep
        // the original text for the lock screen and the cache. Observing
        // `settings` is what re-runs this body when the toggle flips, the
        // same path the translation/verbatim switches already rely on.
        let displayLine = LyricSimplifiedDisplay.line(
            line, enabled: settings.lyricsToSimplified)
        return Button(action: seek) {
            VStack(alignment: horizontalAlignment, spacing: 0) {
                romanization
                // Keep the typesetting constant and animate a transform instead
                // of changing the font size: wrapping stays stable on line changes.
                LyricMainText(
                    line: displayLine, isActive: isActive, size: fontSize, weight: .bold,
                    verbatim: settings.verbatimLyrics, alignment: nsTextAlignment, inactiveOpacity: 1
                )
                if settings.showLyricsTranslation, let translation = displayLine.translation {
                    Text(translation)
                        .font(annotationFont)
                        .padding(.top, 7)
                        .padding(.bottom, 4)
                        .foregroundStyle(annotationColor)
                }
                backgroundVocal(displayLine)
            }
            .foregroundStyle(.white)
            .multilineTextAlignment(textAlignment)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: frameAlignment)
            .opacity(opacity)
            .scaleEffect(isActive || isBrowsing || isSeekTarget ? 1 : 0.98, anchor: scaleAnchor)
            // A transparent shadow still costs an offscreen pass per visible row.
            // Karaoke glyphs carry their own glow; blurring the whole row again
            // on every wipe frame drops frames.
            .shadow(color: .white.opacity(glows ? 0.10 : 0), radius: glows ? 16 : 0)
            .animation(reduceMotion ? nil : .interpolatingSpring(mass: 1, stiffness: 100, damping: 18),
                       value: opacity)
            .blur(radius: blur)
            // Drop blur instantly when a transition starts; ease it back afterwards.
            .animation(reduceMotion || blurGate.suppressed ? nil : .timingCurve(0.33, 0, 0.2, 0.1, duration: 0.12), value: blur)
            .contentShape(Rectangle())
        }
        .buttonStyle(LyricPressButtonStyle(isSeekTarget: isSeekTarget))
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
        .accessibilityHint("跳转到这句歌词")
        .animation(reduceMotion ? nil : .easeOut(duration: 0.35), value: isBrowsing)
    }
}

/// Apple Music's three waiting dots for a prelude/interlude. Mounted
/// only while armed (inside the gap); each frame reads the lyric clock
/// directly, so pause and seek need no extra state. Dots light in
/// sequence across the wait and fade out just before the next line.
private struct LyricInterludeDots: View {
    let window: LyricInterludeWindow
    let fontSize: CGFloat
    /// Another duet voice sings until here; dots stay hidden meanwhile.
    let suppressedUntil: TimeInterval
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Only mounted during the gap, so observing the player here costs
    /// nothing while lines are sung; it lets pause stop the timeline.
    @ObservedObject private var player = PlayerService.shared

    static func diameter(fontSize: CGFloat) -> CGFloat {
        max(9, fontSize * 0.28)
    }

    var body: some View {
        #if os(iOS)
        // Native CALayer dots (see LyricInterludeDotsNativeView): the
        // per-frame work leaves SwiftUI entirely; this wrapper only
        // forwards parameters when they change.
        LyricInterludeDotsNativeView(
            window: window, fontSize: fontSize,
            suppressedUntil: suppressedUntil,
            playing: player.isPlaying, reduceMotion: reduceMotion)
            .frame(
                width: Self.diameter(fontSize: fontSize) * 3 + fontSize * 0.22 * 2,
                height: Self.diameter(fontSize: fontSize))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        #else
        Group {
            if reduceMotion {
                if player.isPlaying {
                    TimelineView(.periodic(from: .now, by: 0.25)) { _ in dots }
                } else {
                    dots
                }
            } else {
                TimelineView(.animation(
                    minimumInterval: 1.0 / 30.0, paused: !player.isPlaying)) { _ in dots }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        #endif
    }

    #if os(macOS)
    private var dots: some View {
        let time = PlayerService.shared.lyricsCursor.playbackTime
        let diameter = Self.diameter(fontSize: fontSize)
        let fadeIn = min(max((time - window.start) / 0.3, 0), 1)
        let fadeOut = min(max((window.end - 0.05 - time) / 0.35, 0), 1)
        let visible = time >= suppressedUntil ? min(fadeIn, fadeOut) : 0
        // Timing aligned to beta3's motion profile (constants verified
        // in its binary): each dot lights over 0.8s starting about 1s
        // into its third of the gap, staggered 0.06s per dot, from a
        // quiet 0.1 opacity. Fixed size, no glow: the breathing feel
        // comes from timing and space, not from the dots swelling.
        let total = max(window.end - 0.4 - window.start, 0.1)
        let segment = total / 3
        let leadIn = min(1.0, segment * 0.5)
        let rise = min(0.8, segment * 0.45)
        return HStack(spacing: fontSize * 0.22) {
            ForEach(0..<3, id: \.self) { index in
                let start = window.start + leadIn
                    + segment * Double(index) + 0.06 * Double(index)
                let raw = min(max((time - start) / rise, 0), 1)
                let lit = raw * raw * (3 - 2 * raw)
                Circle()
                    .fill(.white)
                    .frame(width: diameter, height: diameter)
                    .opacity(0.1 + 0.9 * lit)
            }
        }
        .opacity(visible)
    }
    #endif
}

/// Button's native pressed state yields to scroll gestures and supports
/// keyboard/VoiceOver activation without a competing drag recognizer.
private struct LyricPressButtonStyle: ButtonStyle {
    let isSeekTarget: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.nowPlayingFlushPanelEdges) private var flushPanelEdges

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.white.opacity(configuration.isPressed || isSeekTarget ? 0.12 : 0))
                    // Flush columns have no horizontal gutter: expanding the
                    // background there cuts its rounded corners off at the viewport.
                    .padding(.horizontal, flushPanelEdges ? 0 : -8)
                    .padding(.vertical, -8)
                    .allowsHitTesting(false)
            }
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: configuration.isPressed ? 0.10 : 0.38),
                       value: configuration.isPressed)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: isSeekTarget)
    }
}


