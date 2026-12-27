import Foundation
import Vision

guard CommandLine.arguments.count == 3 else {
    fputs("Usage: check-screen <screenshot> <expected text>\n", stderr)
    exit(2)
}

let imageURL = URL(fileURLWithPath: CommandLine.arguments[1])
let expected = CommandLine.arguments[2]
let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
request.recognitionLanguages = ["ru-RU", "en-US"]
request.usesLanguageCorrection = false

do {
    try VNImageRequestHandler(url: imageURL).perform([request])
    let recognized = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
    let normalized = recognized.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "ru_RU"))
        .filter { !$0.isWhitespace && !$0.isPunctuation }
    let needle = expected.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "ru_RU"))
        .filter { !$0.isWhitespace && !$0.isPunctuation }
    guard normalized.contains(needle) else {
        fputs("Expected screen text ‘\(expected)’. OCR saw ‘\(recognized)’\n", stderr)
        exit(1)
    }
    print("Visible screen confirmed: \(expected)")
} catch {
    fputs("Screenshot recognition failed: \(error)\n", stderr)
    exit(1)
}
