import XCTest
import CoreServices
@testable import DiskSight

/// T714: the live Overview refresh must be paced by its own cost so a steady
/// FSEvents stream on a busy Mac can't keep it running around the clock.
final class OverviewRefreshPacingTests: XCTestCase {
    func testCheapRefreshUsesFloor() {
        XCTAssertEqual(AppState.overviewRefreshDelay(lastDuration: .zero), .milliseconds(2500))
        XCTAssertEqual(AppState.overviewRefreshDelay(lastDuration: .milliseconds(50)), .milliseconds(2500))
    }

    func testGapScalesWithCost() {
        // A 0.5 s refresh waits 10 s: the refresh stays under ~5% of a core.
        XCTAssertEqual(AppState.overviewRefreshDelay(lastDuration: .milliseconds(500)), .seconds(10))
    }

    func testSlowRefreshIsCappedAtCeiling() {
        // The sampled spin: ~2.2 s refreshes back to back. Now at most once a minute.
        XCTAssertEqual(AppState.overviewRefreshDelay(lastDuration: .milliseconds(2200)), .seconds(44))
        XCTAssertEqual(AppState.overviewRefreshDelay(lastDuration: .seconds(10)), .seconds(60))
    }

    func testDutyCycleBoundedForAnyCostBelowCeiling() {
        for ms in stride(from: 1, through: 3000, by: 37) {
            let cost = Duration.milliseconds(ms)
            let gap = AppState.overviewRefreshDelay(lastDuration: cost)
            let duty = Double(cost.components.attoseconds) / 1e18 + Double(cost.components.seconds)
            let gapS = Double(gap.components.seconds) + Double(gap.components.attoseconds) / 1e18
            XCTAssertLessThanOrEqual(duty / (duty + gapS), 0.05 + 1e-9, "cost \(ms) ms")
        }
    }
}

/// T714: a MustScanSubDirs event deep in the tree must reconcile that subtree,
/// not re-walk the whole scanned volume.
final class MustScanSubDirsScopeTests: XCTestCase {
    private let mustScan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)

    func testSubPathIsScopedToItsSubtree() {
        XCTAssertFalse(FSEventsMonitor.mustScanRequiresFullRescan(
            path: "/Users/cx/Library/Developer/Xcode/DerivedData/Foo", flags: mustScan, monitoredPath: "/"))
        XCTAssertFalse(FSEventsMonitor.mustScanRequiresFullRescan(
            path: "/Users/cx/Projects/app/node_modules/", flags: mustScan, monitoredPath: "/Users/cx"))
    }

    func testRootLevelEventNeedsFullRescan() {
        XCTAssertTrue(FSEventsMonitor.mustScanRequiresFullRescan(path: "/", flags: mustScan, monitoredPath: "/"))
        XCTAssertTrue(FSEventsMonitor.mustScanRequiresFullRescan(path: "/Users/cx/", flags: mustScan, monitoredPath: "/Users/cx"))
        XCTAssertTrue(FSEventsMonitor.mustScanRequiresFullRescan(path: "/Users", flags: mustScan, monitoredPath: "/Users/cx"))
    }

    func testPrefixLookalikeOutsideRootNeedsFullRescan() {
        XCTAssertTrue(FSEventsMonitor.mustScanRequiresFullRescan(path: "/Users/cxb/x", flags: mustScan, monitoredPath: "/Users/cx"))
    }

    func testDroppedEventsNeedFullRescan() {
        let user = mustScan | UInt32(kFSEventStreamEventFlagUserDropped)
        let kernel = mustScan | UInt32(kFSEventStreamEventFlagKernelDropped)
        XCTAssertTrue(FSEventsMonitor.mustScanRequiresFullRescan(path: "/Users/cx/deep/dir", flags: user, monitoredPath: "/"))
        XCTAssertTrue(FSEventsMonitor.mustScanRequiresFullRescan(path: "/Users/cx/deep/dir", flags: kernel, monitoredPath: "/"))
    }

    func testUnknownRootNeedsFullRescan() {
        XCTAssertTrue(FSEventsMonitor.mustScanRequiresFullRescan(path: "/a/b", flags: mustScan, monitoredPath: nil))
    }
}

/// T714: subtree reconciles must prune against the last applied live batch, not
/// a full scan that may be days old (which re-walks every churned directory).
final class SubtreeReconcileFloorTests: XCTestCase {
    func testFallsBackToLastScanBeforeAnyLiveBatch() {
        XCTAssertEqual(FSEventsMonitor.subtreeReconcileFloor(lastCompletedScanAt: 1_000, lastAppliedBatchAt: nil), 1_000)
        XCTAssertEqual(FSEventsMonitor.subtreeReconcileFloor(lastCompletedScanAt: nil, lastAppliedBatchAt: nil), 0)
    }

    func testUsesLastAppliedBatchLessMargin() {
        let applied = 1_000_000.0
        XCTAssertEqual(
            FSEventsMonitor.subtreeReconcileFloor(lastCompletedScanAt: 500_000, lastAppliedBatchAt: applied),
            applied - FSEventsMonitor.reconcileFloorMargin
        )
    }

    func testNeverEarlierThanLastScan() {
        XCTAssertEqual(FSEventsMonitor.subtreeReconcileFloor(lastCompletedScanAt: 2_000, lastAppliedBatchAt: 2_050), 2_000)
    }
}

/// T714: the launch-time "journal too old" check must count live monitoring's
/// own event-ID saves, not only the last full scan, or a long-running app
/// forces an unpruned full-volume walk on its next launch.
final class MonitoringPositionStalenessTests: XCTestCase {
    private let day = 24.0 * 60 * 60
    private let now = 10_000_000.0

    func testRecentEventSaveKeepsOldScanFresh() {
        XCTAssertFalse(AppState.monitoringPositionIsStale(completedAt: now - 30 * day, eventIdSavedAt: now - 60, now: now))
    }

    func testBothOldIsStale() {
        XCTAssertTrue(AppState.monitoringPositionIsStale(completedAt: now - 30 * day, eventIdSavedAt: now - 8 * day, now: now))
    }

    func testNeverSavedFallsBackToScan() {
        XCTAssertFalse(AppState.monitoringPositionIsStale(completedAt: now - 2 * day, eventIdSavedAt: 0, now: now))
        XCTAssertTrue(AppState.monitoringPositionIsStale(completedAt: now - 8 * day, eventIdSavedAt: 0, now: now))
    }
}
