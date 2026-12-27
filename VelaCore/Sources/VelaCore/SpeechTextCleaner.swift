import Foundation

public enum SpeechTextCleaner {
    /// Cleans markdown, code blocks, links, UUIDs, and excess whitespace for spoken output.
    public static func cleanForSpeech(
        _ raw: String,
        maxChars: Int = 900,
        language: VoiceLanguage = .englishUS
    ) -> String {
        var text = RoutineTaskExtractor.displayText(from: raw)

        // Replace fenced code blocks with a brief spoken cue.
        let omittedCue = CoreL10n.string("(code block omitted)", language: language)
        text = replacingRegex(
            in: text,
            pattern: #"```[\s\S]*?```"#,
            with: " \(omittedCue) "
        )

        // Convert markdown links [label](url) -> label
        text = replacingRegex(
            in: text,
            pattern: #"\[([^\]]+)\]\([^\)]+\)"#,
            with: "$1"
        )

        // Strip inline code backticks and markdown formatting characters
        text = text.replacingOccurrences(of: "`", with: "")
        text = text.replacingOccurrences(of: "**", with: "")
        text = text.replacingOccurrences(of: "__", with: "")
        text = replacingRegex(in: text, pattern: #"(?m)^\s*#{1,6}\s+"#, with: "")
        text = replacingRegex(in: text, pattern: #"(?m)^\s*[-*•]\s+"#, with: "")

        // Collapse UUIDs so TTS doesn't spell out 36 hex chars
        text = replacingRegex(
            in: text,
            pattern: #"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"#,
            with: ""
        )

        // Collapse whitespace
        text = replacingRegex(in: text, pattern: #"\s+"#, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if text.count <= maxChars {
            return text
        }
        let cutoff = text.index(text.startIndex, offsetBy: max(0, maxChars - 1))
        return String(text[..<cutoff]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private static func replacingRegex(in text: String, pattern: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}
