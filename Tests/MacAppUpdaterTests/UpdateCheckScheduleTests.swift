import Foundation
import Testing
@testable import MacAppUpdater

@MainActor
struct UpdateCheckScheduleTests {
    @Test func successfulCheckRestartsFullDay() {
        let now = Date()
        #expect(UpdateCheckSchedule.delay(since: nil, now: now) == .zero)
        #expect(UpdateCheckSchedule.delay(since: now.addingTimeInterval(-90_000), now: now) == .zero)
        #expect(UpdateCheckSchedule.delay(since: now.addingTimeInterval(-86_340), now: now) == .seconds(60))
        #expect(UpdateCheckSchedule.delay(since: now, now: now) == .seconds(86_400))
    }

    @Test func resetCancelsDueCheckAndDisablingCancelsReplacement() async throws {
        var schedule = UpdateCheckSchedule()
        var calls = 0
        schedule.reset(enabled: true, lastCheck: nil) { calls += 1 }
        let original = try #require(schedule.timer)
        schedule.reset(enabled: true, lastCheck: Date()) { calls += 1 }
        let replacement = try #require(schedule.timer)
        #expect(original.isCancelled)
        #expect(!replacement.isCancelled)
        schedule.reset(enabled: false, lastCheck: nil) { calls += 1 }
        #expect(replacement.isCancelled)
        #expect(schedule.timer == nil)
        await original.value
        await replacement.value
        #expect(calls == 0)
    }
}
