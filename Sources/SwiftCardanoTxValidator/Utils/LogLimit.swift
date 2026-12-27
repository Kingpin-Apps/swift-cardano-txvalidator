/// Keeps what is reported of script traces to a fixed size, whatever the
/// scripts trace. A few hundred bytes of transaction can trace megabytes.
struct LogLimit {
    static let messages = 100
    static let bytesPerMessage = 1_000
    /// For all the redeemers of a transaction together.
    static let totalBytes = 50_000
    /// For the logs repeated in one error message.
    static let bytesInError = 2_000

    private var left = totalBytes

    /// The first of `logs`, each cut to size, and a note of how many were left out.
    mutating func take(_ logs: [String]) -> [String] {
        var kept: [String] = []
        for log in logs.prefix(Self.messages) {
            guard left > 0 else { break }
            let text = Self.cut(log, to: min(Self.bytesPerMessage, left))
            left -= min(left, text.utf8.count)
            kept.append(text)
        }
        if kept.count < logs.count {
            kept.append("(\(logs.count - kept.count) more log messages left out)")
        }
        return kept
    }

    /// `text`, or its first `limit` bytes with a note of how many were left out.
    static func cut(_ text: String, to limit: Int) -> String {
        let count = text.utf8.count
        guard count > limit else { return text }
        return String(decoding: text.utf8.prefix(limit), as: UTF8.self) + "… (\(count - limit) more bytes left out)"
    }

    /// `logs` in one line for an error message.
    static func joined(_ logs: [String]) -> String {
        var text = ""
        for (i, log) in logs.enumerated() {
            guard text.utf8.count < bytesInError else {
                return text + "; (\(logs.count - i) more log messages left out)"
            }
            text += (i == 0 ? "" : "; ") + cut(log, to: bytesInError - text.utf8.count)
        }
        return text
    }
}
