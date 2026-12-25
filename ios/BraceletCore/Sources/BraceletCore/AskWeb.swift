import Foundation

/// The "Web" checkbox of Ask.
public enum AskWeb {
    /// Longer than the ~200 s a question with web search can take.
    public static let timeout: TimeInterval = 220

    /// Body of POST /bracelet/api/ask. Without the checkbox, the "web" key is not sent.
    public static func body(question: String, web: Bool) throws -> Data {
        var object: [String: Any] = ["question": question]
        if web { object["web"] = true }
        return try JSONSerialization.data(withJSONObject: object)
    }

    private static let mark = "[web] "

    /// The text without its mark if the source comes from the web, nil otherwise.
    public static func sourceText(_ text: String) -> String? {
        text.hasPrefix(mark) ? String(text.dropFirst(mark.count)) : nil
    }
}
