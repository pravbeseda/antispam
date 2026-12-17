public enum SpamAction: String, Codable, Sendable {
    case moveToJunk, highlight, flagPromo, none
    /// Only for mail found in Junk: `suggestInbox` waits for moving to be turned on, `movingToInbox` was moved but not yet
    /// confirmed to stay in the Inbox, `keepInJunk` was put back by the user.
    case suggestInbox, movingToInbox, moveToInbox, keepInJunk
}

public struct SpamPolicy: Sendable {
    public static let defaultThreshold = 0.9

    public let threshold: Double

    public init(threshold: Double = defaultThreshold) {
        self.threshold = threshold
    }

    public func action(for classification: Classification) -> SpamAction {
        switch classification.category {
        case .spam, .phishing: classification.confidence >= threshold ? .moveToJunk : .highlight
        case .promo: classification.confidence >= threshold ? .flagPromo : .none
        case .legit: .none
        }
    }

    /// Whether mail found in Junk belongs in the Inbox.
    public func isGood(_ classification: Classification) -> Bool {
        classification.category == .legit && classification.confidence >= threshold
    }
}
