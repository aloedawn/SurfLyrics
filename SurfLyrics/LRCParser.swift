import Foundation

enum LRCParser {
    static func parse(_ lrc: String) -> [LyricsLine] {
        var text = lrc
        return text.withUTF8 { bytes in
            SurfCore.collectLines { context, receive in
                sl_parse_lrc(bytes.baseAddress, bytes.count, context, receive)
            }.lyrics?.lines ?? []
        }
    }
}
