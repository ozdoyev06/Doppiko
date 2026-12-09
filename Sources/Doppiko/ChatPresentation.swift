import SwiftUI

enum ChatPresentation {
    static func text(_ source: String) -> AttributedString {
        let source = simpleHTML(source)
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var result = AttributedString()
        var fenced = false
        for (index, raw) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = String(raw)
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("\u{60}\u{60}\u{60}") {
                fenced.toggle()
                continue
            }
            if index > 0 && !result.characters.isEmpty { result += AttributedString("\n") }
            if fenced {
                var code = AttributedString(line)
                code.inlinePresentationIntent = .code
                result += code
                continue
            }
            let heading = line.prefix { $0 == "#" }.count
            let styledHeading = (1...6).contains(heading) && line.dropFirst(heading).first == " "
            let input: String
            if styledHeading { input = String(line.dropFirst(heading + 1)) }
            else if line.hasPrefix("- ") || line.hasPrefix("* ") { input = "• " + line.dropFirst(2) }
            else if line.hasPrefix("> ") { input = "│ " + line.dropFirst(2) }
            else { input = line }
            var formatted = (try? AttributedString(markdown: input, options: options)) ?? AttributedString(input)
            if styledHeading { formatted.inlinePresentationIntent = .stronglyEmphasized }
            for run in Array(formatted.runs) {
                if let link = run.link, !isWebURL(link) { formatted[run.range].link = nil }
            }
            result += formatted
        }
        return result
    }

    static func isWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return (scheme == "https" || scheme == "http") && url.host?.isEmpty == false
    }

    // Translate display-only tags to Markdown. No HTML importer, JavaScript,
    // embedded document, or resource load runs on either platform.
    private static func simpleHTML(_ source: String) -> String {
        guard source.contains("<") || source.contains("&") else { return source }
        var output: [String] = []
        var fenced = false
        let codeFence = "\u{60}\u{60}\u{60}"
        for line in source.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix(codeFence) {
                fenced.toggle()
                output.append(line)
                continue
            }
            if fenced { output.append(line); continue }
            let pieces = line.components(separatedBy: "\u{60}")
            output.append(pieces.enumerated().map { index, piece in
                index.isMultiple(of: 2) ? htmlToMarkdown(piece) : piece
            }.joined(separator: "\u{60}"))
        }
        return output.joined(separator: "\n")
    }

    private static func htmlToMarkdown(_ source: String) -> String {
        var text = source
        let replacements: [(String, String)] = [
            (#"(?i)<a\s+href=[\"'](https?://[^\"'\s<>]+)[\"']\s*>([^<]+)</a>"#, "[$2]($1)"),
            (#"(?i)<\s*/?\s*(?:b|strong)\s*>"#, "**"),
            (#"(?i)<\s*/?\s*(?:i|em)\s*>"#, "*"),
            (#"(?i)<\s*/?\s*code\s*>"#, "\u{60}"),
            (#"(?i)<\s*(?:br\s*/?|/p|/div|/h[1-6])\s*>"#, "\n"),
            (#"(?i)<\s*li\s*>"#, "\n- "),
            (#"(?i)<\s*h[1-6]\s*>"#, "\n## "),
            (#"(?i)<\s*/?\s*(?:ul|ol|li|p|div)\s*>"#, ""),
            ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&nbsp;", " "), ("&amp;", "&")
        ]
        for (pattern, replacement) in replacements {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return text
    }
}

struct VioletComposerArtwork: View {
    var active: Bool
    private let palette: [Color] = [
        Color(red: 0.10, green: 0.12, blue: 0.34),
        Color(red: 0.29, green: 0.31, blue: 0.65),
        Color(red: 0.40, green: 0.43, blue: 0.80),
        Color(red: 0.64, green: 0.70, blue: 1)
    ]

    var body: some View {
        Canvas { context, size in
            let tile: CGFloat = 7
            for row in 0..<Int(ceil(size.height / tile)) {
                for column in 0..<Int(ceil(size.width / tile)) {
                    let wave = sin(Double(column) * 0.18 + Double(row) * 0.27)
                    let noise = Double((column * 17 + row * 31 + column * row * 13) % 41) / 41
                    let index = min(3, max(0, Int(1.15 + wave + noise * 2)))
                    let rect = CGRect(x: CGFloat(column) * tile, y: CGFloat(row) * tile, width: tile, height: tile)
                    context.fill(Path(rect), with: .color(palette[index]))
                }
            }
        }
        .opacity(active ? 1 : 0.76)
        .clipShape(RoundedRectangle(cornerRadius: 15))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
