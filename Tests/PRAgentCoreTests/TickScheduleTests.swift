import Testing
@testable import PRAgentCore

struct TickScheduleTests {
    @Test func test_delay_isIntervalMinusRunTime() {
        #expect(TickSchedule.delay(tickMinutes: 5, elapsed: .seconds(60)) == .seconds(240))
    }

    @Test func test_delay_afterRunLongerThanInterval_isZero() {
        #expect(TickSchedule.delay(tickMinutes: 5, elapsed: .seconds(400)) == .zero)
    }

    @Test func test_delay_clampsIntervalToOneMinute() {
        #expect(TickSchedule.delay(tickMinutes: 0, elapsed: .seconds(10)) == .seconds(50))
    }
}
