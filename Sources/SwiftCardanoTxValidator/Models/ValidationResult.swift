import Foundation

/// The outcome of a validation pass — either clean or carrying a list of errors/warnings.
///
/// `.invalid` carries whatever was found, warnings included, so ask ``isValid``
/// for the verdict rather than which case it is.
public enum ValidationResult: Sendable {
    /// Nothing was found.
    case valid
    /// Something was found: errors, warnings or both.
    case invalid([ValidationError])

    /// Whether no hard error was found. Warnings do not count.
    ///
    /// A check that could not be made is a warning too, so where the answer
    /// matters ask for ``isComplete`` as well.
    public var isValid: Bool { errors.isEmpty }

    /// Whether every check was made. `false` when one had to be left out,
    /// because an input was not resolved or chain state could not be read.
    public var isComplete: Bool { !allIssues.contains(where: \.isUnfinishedCheck) }

    public var errors: [ValidationError] {
        guard case .invalid(let errs) = self else { return [] }
        return errs.filter { !$0.isWarning }
    }

    public var warnings: [ValidationError] {
        guard case .invalid(let errs) = self else { return [] }
        return errs.filter { $0.isWarning }
    }

    public var allIssues: [ValidationError] {
        guard case .invalid(let errs) = self else { return [] }
        return errs
    }
}

// MARK: - Codable

extension ValidationResult: Codable {
    private enum CodingKeys: String, CodingKey {
        case status, issues
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let status = try container.decode(String.self, forKey: .status)
        let issues = try container.decodeIfPresent([ValidationError].self, forKey: .issues) ?? []
        self = status == "valid" && issues.isEmpty ? .valid : .invalid(issues)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        // The status is the verdict: warnings alone leave it "valid".
        try container.encode(isValid ? "valid" : "invalid", forKey: .status)
        try container.encode(allIssues, forKey: .issues)
    }
}

// MARK: - Merging

extension ValidationResult {
    /// Merge two results; any errors from either appear in the combined result.
    func merged(with other: ValidationResult) -> ValidationResult {
        let combined = allIssues + other.allIssues
        return combined.isEmpty ? .valid : .invalid(combined)
    }
}
