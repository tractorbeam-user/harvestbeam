import Foundation
import Testing
@testable import HarvestKit

/// "You were away" › Remove Time: the time really comes off, including for a
/// timer left on overnight and on accounts that track start and end times.
@MainActor
struct IdleTimeTests {
    private func makeTracker(overnight: Bool = false, startAndEnd: Bool = false) async -> TimeTracker {
        let suite = "IdleTimeTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let tracker = TimeTracker(
            service: DemoHarvestService(overnightTimer: overnight, startAndEndTimes: startAndEnd), accountName: "Test",
            favorites: FavoritesStore(defaults: defaults, syncWithICloud: false),
            meetingMemory: MeetingMemory(defaults: defaults), isDemo: true
        )
        await tracker.refresh(force: true)
        return tracker
    }

    @Test func removesTimeAndKeepsTheTimerGoing() async throws {
        let tracker = await makeTracker()
        let before = try #require(tracker.running)
        #expect(await tracker.removeIdleTime(15 * 60, keepRunning: true, entryID: before.id))
        let after = try #require(tracker.running)
        #expect(after.id == before.id)
        #expect(abs((before.elapsed() - after.elapsed()) - 15 * 60) < 120)
    }

    @Test func overnightTimeComesOffYesterdayAndTodayStartsFresh() async throws {
        let tracker = await makeTracker(overnight: true)
        let before = try #require(tracker.running)
        let yesterday = LocalDate().adding(days: -1)
        #expect(before.spentDate == yesterday)
        // Away from 6pm yesterday until now.
        let away = before.elapsed() - 3600
        #expect(await tracker.removeIdleTime(away, keepRunning: true, entryID: before.id))
        let old = try #require(tracker.entries(on: yesterday).first { $0.id == before.id })
        #expect(!old.isRunning)
        #expect(abs(old.hours - 1) < 0.05)
        let fresh = try #require(tracker.running)
        #expect(fresh.id != before.id)
        #expect(fresh.spentDate == LocalDate())
        #expect(fresh.key == before.key)
    }

    @Test func overnightAndStopKeepsNothingRunning() async throws {
        let tracker = await makeTracker(overnight: true)
        let before = try #require(tracker.running)
        #expect(await tracker.removeIdleTime(before.elapsed() - 3600, keepRunning: false, entryID: before.id))
        #expect(tracker.running == nil)
    }

    @Test func startAndEndAccountsSendTimesSoTheTimeComesOff() async throws {
        let tracker = await makeTracker(overnight: true, startAndEnd: true)
        let before = try #require(tracker.running)
        let yesterday = LocalDate().adding(days: -1)
        #expect(await tracker.removeIdleTime(before.elapsed() - 3600, keepRunning: true, entryID: before.id))
        let old = try #require(tracker.entries(on: yesterday).first { $0.id == before.id })
        #expect(abs(old.hours - 1) < 0.05)
        #expect(old.endedTime == "6:00pm")
    }

    @Test func aDifferentTimerRunningNowIsLeftAlone() async throws {
        let tracker = await makeTracker()
        let before = try #require(tracker.running)
        #expect(await tracker.removeIdleTime(15 * 60, keepRunning: true, entryID: before.id + 999) == false)
        #expect(abs((tracker.running?.elapsed() ?? 0) - before.elapsed()) < 60)
    }

    @Test func timesStopAtMidnight() {
        #expect(ClockTime.timesWithinDay(startingAt: "10:00pm", hours: 5) == ClockTimes(started: "10:00pm", ended: "11:59pm"))
        #expect(ClockTime.timesWithinDay(startingAt: "5:00pm", hours: 1) == ClockTimes(started: "5:00pm", ended: "6:00pm"))
    }
}

struct SortByCodeTests {
    private func task(_ id: Int, _ name: String, code: String? = nil, task: String = "Design") -> TrackableTask {
        TrackableTask(project: NamedRef(id: id, name: name), projectCode: code, client: nil, task: NamedRef(id: id * 10, name: task))
    }

    @Test func sortsByCodeWithNumbersInOrderThenNoCodeLast() {
        let tasks = [
            task(1, "Website", code: nil),
            task(2, "[TB-DP-10] Context"),
            task(3, "Admin", code: "TB-DP-01"),
            task(4, "[TB-DP-2] Harvestbeam"),
            task(5, "[DAF-01] Dallas Art Fair"),
        ]
        #expect(TrackableTask.byCode(tasks).map(\.project.id) == [5, 3, 4, 2, 1])
    }

    @Test func sameCodeGoesByTask() {
        let tasks = [task(1, "[TB-01] Ops", task: "Meetings"), task(1, "[TB-01] Ops", task: "Admin")]
        #expect(TrackableTask.byCode(tasks).map(\.task.name) == ["Admin", "Meetings"])
    }
}
