import AppKit
import SwiftUI
import XCTest
@testable import SurfLyrics

final class ModelTests: XCTestCase {
    func testLRCParserRejectsOverflowingAndUnrepresentableTimestamps() {
        let invalid = [
            "[9223372036854775807:00.00]Overflow",
            "[999999999999999999999999999:00.00]Invalid minutes",
            "[00:999999999999999999999999999]Invalid seconds",
            "[153722867280913:00]Overflow in milliseconds",
            "[153722867280912:55.808]Overflow in fraction",
        ]
        for line in invalid {
            XCTAssertTrue(LRCParser.parse(line).isEmpty, line)
        }
        XCTAssertEqual(
            LRCParser.parse("[153722867280912:55.807]Boundary\n[00:01.00]Valid"),
            [LyricsLine(timeMs: 1000, text: "Valid"), LyricsLine(timeMs: Int.max, text: "Boundary")]
        )
    }

    func testLRCParserSupportsCommonTimestampFormatsAndSortsLines() {
        let lines = LRCParser.parse(
            """
            [01:02]Third
            [00:02.5]Second
            [00:01.025]First
            [00:61.00]Invalid
            """
        )

        XCTAssertEqual(
            lines,
            [
                LyricsLine(timeMs: 1_025, text: "First"),
                LyricsLine(timeMs: 2_500, text: "Second"),
                LyricsLine(timeMs: 62_000, text: "Third"),
            ]
        )
    }

    func testLRCParserPureSwiftScannerHandlesColonFractionsMetadataAndWhitespace() {
        let lines = LRCParser.parse(
            """
            [ar:Artist Name]
            [ti:Track Title]
              [00:01:25]  Colon fraction
            [00:02.1239]Truncated fraction
            [00:03.5]Single digit fraction
            [00:04]
            """
        )

        XCTAssertEqual(
            lines,
            [
                LyricsLine(timeMs: 1_250, text: "Colon fraction"),
                LyricsLine(timeMs: 2_123, text: "Truncated fraction"),
                LyricsLine(timeMs: 3_500, text: "Single digit fraction"),
                LyricsLine(timeMs: 4_000, text: ""),
            ]
        )
    }

    func testLyricsLookupFindsCurrentAndNextLineWithBoundaries() {
        let lyrics = Lyrics(lines: [
            LyricsLine(timeMs: 1_000, text: "One"),
            LyricsLine(timeMs: 2_000, text: "Two"),
            LyricsLine(timeMs: 3_000, text: "Three"),
        ])

        XCTAssertEqual(
            lyrics.lookup(at: 500),
            LyricsLookup(currentText: nil, nextLineTimeMs: 1_000)
        )
        XCTAssertEqual(
            lyrics.lookup(at: 2_000),
            LyricsLookup(currentText: "Two", nextLineTimeMs: 3_000)
        )
        XCTAssertEqual(
            lyrics.lookup(at: 4_000),
            LyricsLookup(currentText: "Three", nextLineTimeMs: nil)
        )
    }

    func testLRCBlankTimestampsClearLyricsDuringInstrumentalGaps() {
        let lyrics = Lyrics(lines: LRCParser.parse("[00:01.00]Voice\n[00:02.00]\n[00:03]  \n[00:04.00]Next"))
        XCTAssertEqual(lyrics.lines.count, 4)
        XCTAssertEqual(lyrics.lookup(at: 2_500), LyricsLookup(currentText: "", nextLineTimeMs: 3_000))
        XCTAssertEqual(lyrics.lookup(at: 4_000).currentText, "Next")
    }

    @MainActor
    func testInstrumentalMarkersUseTheSameEmptyTitleAsTheIdleIcon() {
        let defaults = makeDefaults()
        let formatter = StatusTextFormatter(preferences: AppPreferences(defaults: defaults))
        let track = MusicTrack(source: .spotify, name: "Song", artist: "Artist", album: "Album",
            durationMs: 180_000, progressMs: 0, isPlaying: true)
        for marker in ["", " \n", "♪", "♫ ♬", "🎵", "🎶", "♪\u{FE0F}"] {
            XCTAssertEqual(formatter.text(for: track, lyricsLine: marker, isLoadingLyrics: false), "")
        }
        for lyric in ["♪ Sing with me", "Music ♫", "[Instrumental love]"] {
            XCTAssertEqual(formatter.text(for: track, lyricsLine: lyric, isLoadingLyrics: false), lyric)
        }
    }

    @MainActor
    func testRadioButtonGroupSwitchesRepeatedlyAfterTrackOnlySelection() {
        var selection: DisplayMode = .trackAndArtist
        var observedSelections: [DisplayMode] = []
        let binding = Binding<DisplayMode>(
            get: { selection },
            set: { newValue in
                selection = newValue
                observedSelections.append(newValue)
            }
        )

        let group = RadioButtonGroup(
            options: DisplayMode.allCases.map { ($0.title, $0) },
            selection: binding
        )
        let host = NSHostingView(rootView: group)
        host.frame = NSRect(x: 0, y: 0, width: 240, height: 100)
        host.layoutSubtreeIfNeeded()

        let buttons = findRadioButtons(in: host)
        XCTAssertEqual(buttons.map(\.title), ["트랙 & 아티스트", "트랙만", "아티스트만"])
        XCTAssertEqual(buttons.map(\.state), [.on, .off, .off])

        buttons[1].performClick(nil)
        XCTAssertEqual(selection, .trackOnly)
        XCTAssertEqual(buttons.map(\.state), [.off, .on, .off])

        buttons[2].performClick(nil)
        XCTAssertEqual(selection, .artistOnly)
        XCTAssertEqual(buttons.map(\.state), [.off, .off, .on])

        buttons[0].performClick(nil)
        XCTAssertEqual(selection, .trackAndArtist)
        XCTAssertEqual(buttons.map(\.state), [.on, .off, .off])

        XCTAssertEqual(observedSelections, [.trackOnly, .artistOnly, .trackAndArtist])
    }

    @MainActor
    private func findRadioButtons(in view: NSView) -> [NSButton] {
        var result: [NSButton] = []
        if let button = view as? NSButton {
            result.append(button)
        }
        for subview in view.subviews {
            result.append(contentsOf: findRadioButtons(in: subview))
        }
        return result
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "ModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }
}
