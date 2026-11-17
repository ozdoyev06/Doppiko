import Foundation

/// Responses computer accepts exactly one image across the entire input, not
/// one image per message. Preserve text, gestures and opaque protocol items;
/// route the newest full-screen observation through the existing call receipt.
enum ComputerInputImagePolicy {
    static func normalized(_ input: [[String: Any]], preferredImageURL: String? = nil) throws -> [[String: Any]] {
        var selected: (item: Int, part: Int?, image: [String: Any])?
        var preferred: (item: Int, part: Int?, image: [String: Any])?
        var receipts: [Int] = []
        for (index, item) in input.enumerated() {
            if item["type"] as? String == "computer_call_output",
               let output = item["output"] as? [String: Any], output["type"] as? String == "computer_screenshot" {
                receipts.append(index)
                selected = (index, nil, output)
                if let preferredImageURL, output["image_url"] as? String == preferredImageURL { preferred = selected }
            }
            if let content = item["content"] as? [[String: Any]] {
                // In a message the full screenshot precedes optional crops.
                if let first = content.firstIndex(where: { $0["type"] as? String == "input_image" }) {
                    selected = (index, first, content[first])
                }
                if let preferredImageURL,
                   let match = content.firstIndex(where: { $0["type"] as? String == "input_image" && $0["image_url"] as? String == preferredImageURL }) {
                    preferred = (index, match, content[match])
                }
            }
        }
        guard let chosen = preferred ?? selected else { return input }
        // The agent keeps one closed computer exchange. Never silently drop a
        // protocol receipt if a caller passes an unsupported larger history.
        guard receipts.count <= 1, let url = chosen.image["image_url"] as? String else { throw OpenAIError.inputLimit }
        return input.enumerated().compactMap { index, original in
            var item = original
            if receipts.first == index {
                item["output"] = ["type": "computer_screenshot", "image_url": url,
                                  "detail": chosen.image["detail"] as? String ?? "original"]
            }
            if let content = original["content"] as? [[String: Any]] {
                let retained = content.enumerated().compactMap { partIndex, part -> [String: Any]? in
                    guard part["type"] as? String == "input_image" else { return part }
                    return receipts.isEmpty && index == chosen.item && partIndex == chosen.part ? part : nil
                }
                if retained.isEmpty { return nil }
                item["content"] = retained
            }
            return item
        }
    }
}
