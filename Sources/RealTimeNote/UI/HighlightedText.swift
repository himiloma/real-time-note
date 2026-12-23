import SwiftUI

/// Renders text containing `**x**` / `==x==` / `!!x!!` highlight markers as an AttributedString.
/// - `.yellow` scheme: every highlight is yellow; `.red`: every highlight is red; `.twoTier`: per-piece level.
/// Unclosed markers are shown as plain text (handled by `HighlightMarkup.parse`).
enum HighlightedText {
    static func attributed(_ markedText: String, scheme: HighlightColorScheme, fontSize: CGFloat = 15) -> AttributedString {
        let boldLevel: HighlightLevel = scheme == .red ? .red : .yellow
        var out = AttributedString()
        for piece in HighlightMarkup.parse(markedText, boldLevel: boldLevel) {
            var run = AttributedString(piece.text)
            if let pieceLevel = piece.level {
                let level: HighlightLevel
                switch scheme {
                case .yellow: level = .yellow
                case .red: level = .red
                case .twoTier: level = pieceLevel
                }
                switch level {
                case .yellow:
                    run.backgroundColor = Color.yellow.opacity(0.32)
                case .red:
                    run.foregroundColor = Color.red
                    run.backgroundColor = Color.red.opacity(0.14)
                    run.font = .system(size: fontSize, weight: .semibold)
                }
            }
            out.append(run)
        }
        return out
    }

    static func color(for level: HighlightLevel?) -> Color {
        switch level {
        case .yellow: return .yellow
        case .red: return .red
        case nil: return .secondary.opacity(0.35)
        }
    }
}
