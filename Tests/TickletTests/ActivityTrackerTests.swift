import XCTest
import Testing
@testable import Ticklet

@MainActor
final class ActivityTrackerTests: XCTestCase {
    func testDebouncePreventsNoise() {
        var now = Date()
        let tracker = ActivityTracker(now: { now })

        var finalized: [ActivityEntry] = []
        tracker.onEntryFinalized = { entry in
            finalized.append(entry)
        }

        // Start with App A
        tracker.observe(app: "A", windowTitle: "win1", at: now)

        // Change to B briefly (1s), then back to A — should not create a new finalized entry
        tracker.observe(app: "B", windowTitle: "win2", at: now.addingTimeInterval(1))
        now = now.addingTimeInterval(2)
        tracker.observe(app: "A", windowTitle: "win1", at: now)

        // advance time to ensure debounce would have fired if it were stable
        now = now.addingTimeInterval(10)
        tracker.observe(app: "A", windowTitle: "win1", at: now)

        XCTAssertTrue(finalized.isEmpty, "Transient change should not have finalized an entry")
    }

    func testStableChangeFinalizesPrevious() {
        var now = Date()
        let tracker = ActivityTracker(now: { now })

        var finalized: [ActivityEntry] = []
        tracker.onEntryFinalized = { entry in
            finalized.append(entry)
        }

        // Start with App A
        tracker.observe(app: "A", windowTitle: "win1", at: now)

        // New app B appears and remains for > debounceWindow
        let seen = now.addingTimeInterval(1)
        tracker.observe(app: "B", windowTitle: "win2", at: seen)

        // move forward to after debounce window
        now = seen.addingTimeInterval(tracker.debounceWindow + 1)
        tracker.observe(app: "B", windowTitle: "win2", at: now)

        XCTAssertEqual(finalized.count, 1)
        let prev = finalized[0]
        XCTAssertEqual(prev.appName, "A")
        XCTAssertNotNil(prev.endTime)
    }

    func testIdleDetectionFinalizesAndCreatesIdleEntry() {
        var now = Date()
        let tracker = ActivityTracker(now: { now })

        var finalized: [ActivityEntry] = []
        tracker.onEntryFinalized = { entry in
            finalized.append(entry)
        }

        // Start with App A at t0
        tracker.observe(app: "A", windowTitle: "win1", at: now)

        // Advance time to cross idle threshold
        now = now.addingTimeInterval(tracker.idleThreshold + 10)
        tracker.tick() // perform idle check

        XCTAssertEqual(finalized.count, 1)
        XCTAssertEqual(finalized[0].appName, "A")
        // Now there should be a currentEntry which is [IDLE]
    }
}

private final class SlowTitleLookup: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var calls = 0
    private var firstCallOnMainThread = false

    var callCount: Int { lock.withLock { calls } }
    var ranOnMainThread: Bool { lock.withLock { firstCallOnMainThread } }

    func lookup(_ pid: pid_t) -> String {
        let call = lock.withLock {
            calls += 1
            if calls == 1 { firstCallOnMainThread = Thread.isMainThread }
            return calls
        }
        if call == 1 { semaphore.wait() }
        return "Window \(pid)"
    }

    func release() {
        semaphore.signal()
    }
}

@Suite @MainActor
struct ActivityTrackerConcurrencyTests {
    private enum WaitError: Error {
        case timedOut
    }

    private func waitForCalls(_ count: Int, lookup: SlowTitleLookup, tick: () -> Void = {}) async throws {
        for _ in 0..<200 {
            if lookup.callCount >= count { return }
            tick()
            try await Task.sleep(for: .milliseconds(10))
        }
        throw WaitError.timedOut
    }

    @Test
    func slowLookupDoesNotBlockOrOverlapAndDiscardsOldApp() async throws {
        let lookup = SlowTitleLookup()
        let time = Date()
        var app = ActivityTracker.FocusedApplication(name: "A", processIdentifier: 1)
        let tracker = ActivityTracker(
            now: { time },
            focusedApplication: { app },
            windowTitle: { lookup.lookup($0) }
        )
        defer {
            lookup.release()
            tracker.stop()
        }
        var finalized: [ActivityEntry] = []
        tracker.onEntryFinalized = { finalized.append($0) }

        tracker.tick()
        try await waitForCalls(1, lookup: lookup)
        #expect(!lookup.ranOnMainThread)
        tracker.tick()
        #expect(lookup.callCount == 1)

        app = ActivityTracker.FocusedApplication(name: "B", processIdentifier: 2)
        lookup.release()
        try await waitForCalls(3, lookup: lookup) { tracker.tick() }
        tracker.observe(app: "C", windowTitle: "Window C", at: time.addingTimeInterval(1))
        tracker.observe(app: "C", windowTitle: "Window C", at: time.addingTimeInterval(5))
        #expect(finalized.map(\.appName) == ["B"])
    }

    @Test
    func stoppedLookupCannotOverwriteNewObservation() async throws {
        let lookup = SlowTitleLookup()
        let time = Date()
        var app = ActivityTracker.FocusedApplication(name: "A", processIdentifier: 1)
        let tracker = ActivityTracker(
            now: { time },
            focusedApplication: { app },
            windowTitle: { lookup.lookup($0) }
        )
        defer {
            lookup.release()
            tracker.stop()
        }
        var finalized: [ActivityEntry] = []
        tracker.onEntryFinalized = { finalized.append($0) }

        tracker.tick()
        try await waitForCalls(1, lookup: lookup)
        tracker.stop()
        app = ActivityTracker.FocusedApplication(name: "B", processIdentifier: 1)
        try await waitForCalls(3, lookup: lookup) { tracker.tick() }
        lookup.release()
        try await Task.sleep(for: .milliseconds(50))

        tracker.observe(app: "C", windowTitle: "Window C", at: time.addingTimeInterval(1))
        tracker.observe(app: "C", windowTitle: "Window C", at: time.addingTimeInterval(5))
        #expect(finalized.map(\.appName) == ["B"])
    }

    @Test
    func trackingResumesAfterIdle() async throws {
        let lookup = SlowTitleLookup()
        lookup.release()
        let start = Date()
        var time = start
        let tracker = ActivityTracker(
            now: { time },
            focusedApplication: { ActivityTracker.FocusedApplication(name: "A", processIdentifier: 1) },
            windowTitle: { lookup.lookup($0) }
        )
        defer { tracker.stop() }
        var finalized: [ActivityEntry] = []
        tracker.onEntryFinalized = { finalized.append($0) }
        tracker.observe(app: "A", windowTitle: "Window 1", at: start)

        time = start.addingTimeInterval(tracker.idleThreshold + 1)
        tracker.tick()
        time = time.addingTimeInterval(5)
        tracker.recordUserActivity(at: time)
        try await waitForCalls(2, lookup: lookup) { tracker.tick() }

        #expect(finalized.map(\.appName) == ["A", "[IDLE]"])
    }

    @Test
    func lookupStartedBeforeIdleDoesNotEndIdle() async throws {
        let lookup = SlowTitleLookup()
        let start = Date()
        var time = start
        let tracker = ActivityTracker(
            now: { time },
            focusedApplication: { ActivityTracker.FocusedApplication(name: "A", processIdentifier: 1) },
            windowTitle: { lookup.lookup($0) }
        )
        defer {
            lookup.release()
            tracker.stop()
        }
        var finalized: [ActivityEntry] = []
        tracker.onEntryFinalized = { finalized.append($0) }
        tracker.observe(app: "A", windowTitle: "Window 1", at: start)
        tracker.tick()
        try await waitForCalls(1, lookup: lookup)

        time = start.addingTimeInterval(tracker.idleThreshold + 1)
        tracker.tick()
        time = time.addingTimeInterval(5)
        tracker.recordUserActivity(at: time)
        lookup.release()
        try await waitForCalls(3, lookup: lookup) { tracker.tick() }

        #expect(finalized.map(\.appName) == ["A", "[IDLE]"])
        #expect(finalized.last?.endTime == time)
    }
}
