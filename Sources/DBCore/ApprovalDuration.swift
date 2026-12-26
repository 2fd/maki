/// How long an approval of the user lets the same requester go on without asking (APR-9). From the least to the most.
///
/// None outlives the program that asked, nor this app. To never be asked there is `AgentPermission.allow`.
public enum ApprovalDuration: String, Codable, CaseIterable, Sendable, Comparable {
    /// Only for the request on screen.
    case once
    case minutes15, minutes30, hour1, hours2
    /// Of the program that asked, or of the terminal where the user typed the command.
    case untilQuit

    public static func < (one: ApprovalDuration, other: ApprovalDuration) -> Bool { one.order < other.order }
    private var order: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    /// Counted from the approval, and not from the last use. `nil` for the ones that do not depend on time.
    public var limit: Duration? {
        switch self {
        case .once, .untilQuit: nil
        case .minutes15: .seconds(15 * 60)
        case .minutes30: .seconds(30 * 60)
        case .hour1: .seconds(60 * 60)
        case .hours2: .seconds(2 * 60 * 60)
        }
    }

    public var displayName: String {
        switch self {
        case .once: "Once"
        case .minutes15: "For 15 Minutes"
        case .minutes30: "For 30 Minutes"
        case .hour1: "For 1 Hour"
        case .hours2: "For 2 Hours"
        case .untilQuit: "Until Quit"
        }
    }

    /// As they go in a menu, with a line between the groups.
    public static let groups: [[ApprovalDuration]] = [[.once], [.minutes15, .minutes30, .hour1, .hours2], [.untilQuit]]
}

extension ConnectionConfig {
    /// The one that the approval window has chosen when it opens.
    public var suggestedDuration: ApprovalDuration {
        get { approvalDuration ?? .once }
        // A connection that never changed it is stored as before (SVC-4).
        set { approvalDuration = newValue == .once ? nil : newValue }
    }

    /// Where each query has a price, the user sees it before each one (BQ-2).
    public var canApproveForLonger: Bool { serviceKind != .bigquery }
}
