import Foundation

/// Runs start every `tickMinutes`, start to start: the wait after a run is the interval minus how long it took.
public enum TickSchedule {
    public static func delay(tickMinutes: Int, elapsed: Duration) -> Duration {
        max(.zero, .seconds(max(1, tickMinutes) * 60) - elapsed)
    }
}
