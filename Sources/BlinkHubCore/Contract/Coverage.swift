/// Per-location completeness of a list answer (contract §1.5).
public enum Coverage: String, Codable, Sendable, Equatable {
    case complete, partial, failed, none
}
