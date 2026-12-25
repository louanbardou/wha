import Foundation

/// Inline Markdown for untrusted text (model answer, summary): the formatting stays,
/// but no link can be tapped, whatever syntax produced it.
public func inlineMarkdown(_ text: String) -> AttributedString {
    var result = (try? AttributedString(markdown: text)) ?? AttributedString(text)
    let whole = result.startIndex..<result.endIndex
    result[whole].link = nil
    result[whole].imageURL = nil
    return result
}

/// Like `inlineMarkdown`, keeping line breaks.
public func inlineMarkdownLines(_ text: String) -> AttributedString {
    text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().reduce(into: AttributedString()) { result, line in
        if line.offset > 0 { result.append(AttributedString("\n")) }
        result.append(inlineMarkdown(String(line.element)))
    }
}

/// One block of an answer: the text is shown block by block (`Text` alone would flatten paragraphs).
public enum TextBlock: Equatable {
    case heading(String)
    case paragraph(String)
    /// `marker`: "•" or the number ("2.").
    case item(marker: String, text: String)
}

/// Splits into headings, paragraphs and lists. Each block's text still has to go through `inlineMarkdown`.
public func textBlocks(_ text: String) -> [TextBlock] {
    var blocks: [TextBlock] = []
    var open = false  // the last block can still take the next line
    for raw in text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty {
            open = false
        } else if let mark = line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
            blocks.append(.heading(String(line[mark.upperBound...])))
            open = false
        } else if line.hasPrefix("**"), line.hasSuffix("**") || line.hasSuffix("**:") || line.hasSuffix("** :"),
                  line.count <= 80, line.components(separatedBy: "**").count == 3 {
            blocks.append(.heading(line.replacingOccurrences(of: "**", with: "")))
            open = false
        } else if let mark = line.range(of: #"^([-*•]|\d{1,2}[.)])\s+"#, options: .regularExpression) {
            let symbol = line[mark].trimmingCharacters(in: .whitespaces)
            blocks.append(.item(marker: symbol.first?.isNumber == true ? symbol : "•", text: String(line[mark.upperBound...])))
            open = true
        } else if open, case .item(let marker, let before)? = blocks.last, raw.first?.isWhitespace == true {
            blocks[blocks.count - 1] = .item(marker: marker, text: before + " " + line)
        } else if open, case .paragraph(let before)? = blocks.last {
            blocks[blocks.count - 1] = .paragraph(before + "\n" + line)
        } else {
            blocks.append(.paragraph(line))
            open = true
        }
    }
    return blocks
}
