/// What Claude is reviewing now, rebuilt from `ReviewActivityEvent`s in the order they happened.
public struct ReviewActivity: Equatable, Sendable {
    /// Oldest start first.
    public private(set) var active: [ActiveReview] = []

    /// Oldest first; leaves when its review starts or the tick is done with it.
    public private(set) var queued: [PRKey] = []

    public init() {}

    public mutating func apply(_ event: ReviewActivityEvent) {
        switch event {
        case .queued(let key):
            if !queued.contains(key) { queued.append(key) }
        case .started(let review):
            queued.removeAll { $0 == review.key }
            active.removeAll { $0.key == review.key }
            active.append(review)
        case .ended(let key):
            active.removeAll { $0.key == key }
        case .processed(let key):
            queued.removeAll { $0 == key }
        }
    }
}
