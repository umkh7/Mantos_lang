import Foundation

/// Паузы переподключения: 1, 2, 4, 8, 16, 30 с (потолок) + случайный джиттер до 25 %.
public struct ReconnectPolicy: Sendable {
    public var steps: [TimeInterval]
    public var jitterFraction: Double

    public init(steps: [TimeInterval] = [1, 2, 4, 8, 16, 30], jitterFraction: Double = 0.25) {
        self.steps = steps; self.jitterFraction = jitterFraction
    }

    /// `attempt` начинается с 0. `random` ∈ [0, 1) — подменяется в тестах.
    public func delay(attempt: Int, random: Double = Double.random(in: 0..<1)) -> TimeInterval {
        guard !steps.isEmpty else { return 1 }
        let base = steps[min(max(attempt, 0), steps.count - 1)]
        return base + base * jitterFraction * random
    }
}
