import Foundation
import Combine
import OSLog

final class FSEventsMonitor: @unchecked Sendable {
    private let logger = Logger(subsystem: "com.disksight.app", category: "FSEventsMonitor")
    private var stream: FSEventStreamRef?
    private let repository: FileRepository
    private let sessionId: Int64?
    private let debounceInterval: TimeInterval
    private var pendingEventFlags: [String: UInt32] = [:]
    private var debounceTimer: Timer?
    private let queue = DispatchQueue(label: "com.disksight.fsevents", qos: .utility)
    private let lock = NSLock()
    private var isRunning = false
    private var monitoredPath: String?
    /// True once the stream is delivering live events: immediately for a
    /// since-now start, after kFSEventStreamEventFlagHistoryDone for a replay.
    private var historyDone = false
    /// Collection time of the newest live batch applied successfully. Subtree
    /// reconciles prune descendants by mtime against this (less a margin), not
    /// against the last full scan, which can be hours or days old (T714).
    private var lastAppliedBatchAt: Double?
    /// Slack under `lastAppliedBatchAt` that covers FSEvents delivery latency
    /// and the debounce, so a change just before a batch was collected but
    /// delivered just after is still inside the next reconcile's window.
    static let reconcileFloorMargin: Double = 120
    /// One batch applies at a time. Events that arrive meanwhile wait in
    /// pendingEventFlags and go out as one coalesced batch when it finishes.
    /// Overlapping batches used to run their subtree walks and inserts in
    /// parallel during big installs (186% CPU, duplicated walks) (T714).
    private var batchInFlight = false
    /// Keeps App Nap off while the stream runs. A napped app drains its FSEvents
    /// queue late, the kernel drops events (UserDropped), and recovery costs a
    /// whole-root sync — observed on 2026-12-19 as flags 0x3 at the home root
    /// followed by a 208 s root sync (T714). Idle system sleep stays allowed.
    private var napActivity: NSObjectProtocol?
    private var batchQueued = false

    /// Individual events for UI event log (collected/throttled by subscriber)
    let eventSubject = PassthroughSubject<FSEventInfo, Never>()
    /// Published when MustScanSubDirs is detected — subscribers should trigger a full rescan
    let rescanSubject = PassthroughSubject<Void, Never>()
    /// Fires once after a debounced batch of events has been fully processed in DB.
    /// Sends the count of paths that were processed.
    let batchProcessedSubject = PassthroughSubject<Int, Never>()
    /// Operational warnings/errors that should be surfaced in the app-wide activity log.
    let issueSubject = PassthroughSubject<AppOperationMessage, Never>()

    init(repository: FileRepository, sessionId: Int64?, debounceInterval: TimeInterval = 1.0) {
        self.repository = repository
        self.sessionId = sessionId
        self.debounceInterval = debounceInterval
    }

    deinit {
        stop()
    }

    func start(path: String, sinceEventId: UInt64 = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)) {
        stop()

        monitoredPath = path
        lock.lock()
        historyDone = sinceEventId == FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
        lastAppliedBatchAt = nil
        lock.unlock()
        // Watch only user-owned areas for a root ("/") scan so the kernel never
        // delivers the system-wide event firehose. Non-root scans watch directly.
        let watchRoots = IndexedPathRules.monitorWatchRoots(
            forScanRoot: path,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path
        )
        logger.info("FSEvents watching \(watchRoots.count, privacy: .public) root(s): \(watchRoots.joined(separator: ", "), privacy: .public)")
        let pathCF = watchRoots.map { $0 as CFString } as CFArray

        var context = FSEventStreamContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()

        guard let stream = FSEventStreamCreate(
            nil,
            fsEventsCallback,
            &context,
            pathCF,
            sinceEventId,
            debounceInterval,
            UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
        ) else { return }

        self.stream = stream
        if napActivity == nil {
            napActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Live disk-usage monitoring (FSEvents)"
            )
        }
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        isRunning = true
    }

    func stop() {
        if let napActivity {
            ProcessInfo.processInfo.endActivity(napActivity)
            self.napActivity = nil
        }
        guard let stream = stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
        isRunning = false
    }

    var currentEventId: UInt64 {
        guard let stream = stream else { return UInt64(kFSEventStreamEventIdSinceNow) }
        return FSEventStreamGetLatestEventId(stream)
    }

    var running: Bool { isRunning }

    /// Collection time of the newest applied live batch, or nil before one.
    /// A recovery root sync after dropped events can prune by mtime against
    /// this: every change before it was delivered and applied (T714).
    var appliedBatchFloor: Double? {
        lock.lock(); defer { lock.unlock() }
        return lastAppliedBatchAt
    }

    // MARK: - Event Processing

    fileprivate func handleEvents(paths: [String], flags: [UInt32], ids: [UInt64]) {
        if flags.contains(where: { $0 & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 }) {
            lock.lock()
            historyDone = true
            lock.unlock()
        }

        var filteredPaths: [String] = []
        var filteredFlags: [UInt32] = []
        var filteredIDs: [UInt64] = []

        for index in paths.indices {
            let path = paths[index]
            if repository.isManagedStoragePath(path) {
                continue
            }
            if let monitoredPath, IndexedPathRules.shouldExcludeDuringRootScan(path: path, scanRootPath: monitoredPath) {
                continue
            }
            filteredPaths.append(path)
            filteredFlags.append(flags[index])
            filteredIDs.append(ids[index])
        }

        guard !filteredPaths.isEmpty else { return }

        // MustScanSubDirs: macOS coalesced events under this path, so the
        // subtree has to be reconciled from disk. Only a dropped-events batch or
        // one at the monitored root needs the whole-root quickSync; anything
        // deeper is reconciled as a subtree in processPendingEvents (T714: on a
        // busy Mac a whole-root walk of millions of files every few minutes was
        // DiskSight's steady background CPU burn).
        for index in filteredFlags.indices {
            let flag = filteredFlags[index]
            guard flag & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 else { continue }
            if Self.mustScanRequiresFullRescan(path: filteredPaths[index], flags: flag, monitoredPath: monitoredPath) {
                logger.notice("MustScanSubDirs needs a root sync: \(filteredPaths[index], privacy: .public) flags=0x\(String(flag, radix: 16), privacy: .public)")
                issueSubject.send(
                    AppOperationMessage(
                        level: .warning,
                        title: "Live Monitoring Requested a Rescan",
                        message: "macOS reported that precise file events were unavailable for this batch. DiskSight will run a quick refresh to catch up.",
                        source: "Monitoring"
                    )
                )
                rescanSubject.send()
                return
            }
            // Treat it as a directory event so processPendingEvents reconciles the
            // subtree if it exists, or deletes it recursively if it's gone.
            filteredFlags[index] |= UInt32(kFSEventStreamEventFlagItemIsDir)
        }

        lock.lock()
        for (index, path) in filteredPaths.enumerated() {
            pendingEventFlags[path, default: 0] |= filteredFlags[index]
        }
        lock.unlock()

        // Reset debounce timer
        DispatchQueue.main.async { [weak self] in
            self?.debounceTimer?.invalidate()
            self?.debounceTimer = Timer.scheduledTimer(withTimeInterval: self?.debounceInterval ?? 1.0, repeats: false) { [weak self] _ in
                self?.processPendingEvents()
            }
        }

        // Publish events for UI (subscriber collects these in time windows)
        for (i, path) in filteredPaths.enumerated() {
            let flag = filteredFlags[i]
            let eventType: FSEventType
            if flag & UInt32(kFSEventStreamEventFlagItemRemoved) != 0 {
                eventType = .deleted
            } else if flag & UInt32(kFSEventStreamEventFlagItemCreated) != 0 {
                eventType = .created
            } else if flag & UInt32(kFSEventStreamEventFlagItemModified) != 0 || flag & UInt32(kFSEventStreamEventFlagItemInodeMetaMod) != 0 {
                eventType = .modified
            } else if flag & UInt32(kFSEventStreamEventFlagItemRenamed) != 0 {
                eventType = .renamed
            } else {
                eventType = .modified
            }

            eventSubject.send(FSEventInfo(path: path, type: eventType, eventId: filteredIDs[i]))
        }
    }

    private func processPendingEvents() {
        lock.lock()
        if batchInFlight {
            batchQueued = true
            lock.unlock()
            return
        }
        let eventFlagsByPath = pendingEventFlags
        guard !eventFlagsByPath.isEmpty else {
            lock.unlock()
            return
        }
        pendingEventFlags.removeAll()
        batchInFlight = true
        // A replay batch must not advance the reconcile floor: the changes it
        // carries are older than its collection time.
        let batchIsLive = historyDone
        let appliedFloor = lastAppliedBatchAt
        lock.unlock()
        let batchCollectedAt = Date().timeIntervalSince1970

        Task {
            defer { self.finishBatch() }
            let fm = FileManager.default
            var upsertNodes: [FileNode] = []
            var deletePaths: [String] = []
            var recursiveDeletePaths: [String] = []
            var directorySyncRoots = Set<String>()

            let resourceKeys: Set<URLResourceKey> = [
                .fileSizeKey, .totalFileAllocatedSizeKey, .isDirectoryKey, .isRegularFileKey,
                .contentModificationDateKey, .contentAccessDateKey,
                .creationDateKey, .typeIdentifierKey, .isSymbolicLinkKey
            ]

            // Classify paths into upserts vs deletes. Directory events, renames
            // included, are reconciled per subtree below.
            for (path, flags) in eventFlagsByPath {
                let isDirectoryEvent = flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0

                if fm.fileExists(atPath: path) {
                    let url = URL(fileURLWithPath: path)
                    guard let values = try? url.resourceValues(forKeys: resourceKeys) else { continue }
                    if values.isSymbolicLink == true { continue }

                    let isDirectory = values.isDirectory ?? false
                    if !isDirectory && values.isRegularFile != true { continue }

                    // A directory renamed into place is reconciled like any other
                    // directory event: its descendants are new to the index, so
                    // quickSync walks them in full — exactly what the whole-root
                    // rescan this used to trigger did for them, minus re-walking
                    // the rest of the volume (T714).
                    if isDirectory {
                        directorySyncRoots.insert(path)
                        continue
                    }

                    upsertNodes.append(FileNode(
                        path: path,
                        name: url.lastPathComponent,
                        parentPath: path == "/" ? nil : url.deletingLastPathComponent().path,
                        size: Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0),
                        isDirectory: isDirectory,
                        modifiedAt: values.contentModificationDate?.timeIntervalSince1970,
                        accessedAt: values.contentAccessDate?.timeIntervalSince1970,
                        createdAt: values.creationDate?.timeIntervalSince1970,
                        fileType: values.typeIdentifier,
                        scanSessionId: sessionId
                    ))
                } else {
                    if isDirectoryEvent {
                        // Includes a directory renamed away: its old path and every
                        // descendant go; the new path arrives as its own event.
                        recursiveDeletePaths.append(path)
                    } else {
                        deletePaths.append(path)
                    }
                }
            }

            // Paths that actually changed the index — NOT the raw event keys.
            // Events dropped during classification (symlinks, sockets and other
            // non-regular entries, unreadable paths) changed nothing, so they must
            // not drive an ancestor-size recompute or a downstream refresh.
            //
            // When a whole batch is dropped this way, bail out entirely. Previously
            // every batch recomputed ancestor sizes from eventFlagsByPath.keys and
            // fired batchProcessedSubject unconditionally, so a single filtered
            // event still cost a DB write pass plus — via dataVersion — a full
            // overview aggregate recompute (COUNT + SUM over every indexed file).
            var changedPaths = Set(upsertNodes.map(\.path))
            changedPaths.formUnion(deletePaths)
            changedPaths.formUnion(recursiveDeletePaths)
            changedPaths.formUnion(directorySyncRoots)
            guard !changedPaths.isEmpty else { return }

            let hadDeletes = !recursiveDeletePaths.isEmpty || !deletePaths.isEmpty
            do {
                // Batch DB operations (single DELETE query per 500 instead of N individual calls)
                if !recursiveDeletePaths.isEmpty {
                    try await repository.deleteFilesRecursive(paths: recursiveDeletePaths)
                }
                if !deletePaths.isEmpty {
                    try await repository.deleteFiles(paths: deletePaths)
                }
                if !upsertNodes.isEmpty {
                    try await repository.insertFilesBatch(upsertNodes)
                }

                if let sessionId, !directorySyncRoots.isEmpty {
                    // mtime floor for the subtree reconciliations below. Resolved once
                    // per batch rather than per root — it is the same value for all of
                    // them and costs a DB read each time.
                    //
                    // These walks used to run unpruned (since: 0), so ONE directory
                    // event re-enumerated every descendant of that directory from disk.
                    // On a large tree (a DerivedData or node_modules directory being
                    // written to) that pegged a core for as long as the writes lasted.
                    // The sync root is still diffed in full — quickSync forces that for
                    // its own root — and descendants touched since the last completed
                    // scan are still diffed; only the untouched bulk is now pruned.
                    let since = Self.subtreeReconcileFloor(
                        lastCompletedScanAt: (try? repository.latestCompletedScanSession())?.completedAt,
                        lastAppliedBatchAt: appliedFloor
                    )
                    let scanner = FileScanner(repository: repository)
                    for rootPath in minimalDirectoryRoots(from: directorySyncRoots) {
                        let started = Date()
                        let progress = await scanner.syncSubtree(
                            rootURL: URL(fileURLWithPath: rootPath),
                            sessionId: sessionId,
                            since: since
                        )
                        let elapsed = Date().timeIntervalSince(started)
                        if elapsed >= 1 {
                            logger.notice("Subtree reconcile \(rootPath, privacy: .public): \(progress?.filesScanned ?? 0, privacy: .public) files in \(elapsed, format: .fixed(precision: 1), privacy: .public)s (floor \(Int(Date().timeIntervalSince1970 - since), privacy: .public)s ago)")
                        }
                        if let directoryNode = refreshedDirectoryNode(atPath: rootPath, resourceKeys: resourceKeys) {
                            try await repository.insertFilesBatch([directoryNode])
                        }
                    }
                }
            } catch {
                logger.error("Failed to apply FSEvents batch: \(error.localizedDescription, privacy: .public)")
                issueSubject.send(
                    AppOperationMessage(
                        level: .error,
                        title: "Live Monitoring Update Failed",
                        message: "DiskSight could not apply a filesystem event batch. Use Refresh Metrics to resync. \(error.localizedDescription)",
                        source: "Monitoring"
                    )
                )
                return
            }

            if batchIsLive {
                lock.lock()
                lastAppliedBatchAt = max(lastAppliedBatchAt ?? 0, batchCollectedAt)
                lock.unlock()
            }

            // Recalculate ancestor directory sizes for the paths that actually
            // changed (see changedPaths above), not for every path the kernel
            // happened to report.
            let affectedPaths = changedPaths
            do {
                try await repository.updateAncestorSizes(forPaths: affectedPaths)
                try await repository.refreshRootDirectorySize()
            } catch {
                logger.error("Failed to refresh directory sizes after FSEvents batch: \(error.localizedDescription, privacy: .public)")
                issueSubject.send(
                    AppOperationMessage(
                        level: .warning,
                        title: "Live Monitoring Needs a Refresh",
                        message: "DiskSight applied live filesystem changes but could not fully recompute directory sizes. Use Refresh Metrics to resync. \(error.localizedDescription)",
                        source: "Monitoring"
                    )
                )
            }

            // Reclaim free pages when a batch removed rows. compactIfNeeded() is gated by
            // its own thresholds (≥64 MB free pages or ≥20% free ratio) so this is a no-op
            // when there's nothing meaningful to reclaim.
            if hadDeletes {
                _ = try? await repository.compactIfNeeded()
            }

            // Signal batch complete — AppState subscribes to this for cache invalidation
            batchProcessedSubject.send(eventFlagsByPath.count)
        }
    }

    private func finishBatch() {
        lock.lock()
        batchInFlight = false
        let rerun = batchQueued || !pendingEventFlags.isEmpty
        batchQueued = false
        lock.unlock()
        if rerun {
            DispatchQueue.main.async { [weak self] in self?.processPendingEvents() }
        }
    }

    /// mtime floor for a subtree reconcile: the newer of the last completed scan
    /// and the last applied live batch (less `reconcileFloorMargin`). Changes
    /// older than the last applied batch were delivered and applied by it or an
    /// earlier batch, so re-walking them only burns CPU.
    static func subtreeReconcileFloor(lastCompletedScanAt: Double?, lastAppliedBatchAt: Double?) -> Double {
        let scanFloor = lastCompletedScanAt ?? 0
        guard let applied = lastAppliedBatchAt else { return scanFloor }
        return max(scanFloor, applied - reconcileFloorMargin)
    }

    /// Whether a MustScanSubDirs event needs the whole-root quickSync rather than
    /// a reconcile of just its own subtree: when events were dropped (the path
    /// says nothing about where), or the event is at or above the monitored root.
    static func mustScanRequiresFullRescan(path: String, flags: UInt32, monitoredPath: String?) -> Bool {
        let dropped = UInt32(kFSEventStreamEventFlagUserDropped) | UInt32(kFSEventStreamEventFlagKernelDropped)
        if flags & dropped != 0 { return true }
        guard let root = monitoredPath else { return true }
        let normalizedPath = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        if normalizedPath == root || normalizedPath == "/" { return true }
        let rootPrefix = root.hasSuffix("/") ? root : root + "/"
        return !normalizedPath.hasPrefix(rootPrefix)
    }

    private func minimalDirectoryRoots(from paths: Set<String>) -> [String] {
        let sorted = paths.sorted {
            if $0.count == $1.count {
                return $0 < $1
            }
            return $0.count < $1.count
        }

        var roots: [String] = []
        for path in sorted {
            let covered = roots.contains { root in
                path == root || root == "/" || path.hasPrefix(root + "/")
            }
            if !covered {
                roots.append(path)
            }
        }
        return roots
    }

    private func refreshedDirectoryNode(atPath path: String, resourceKeys: Set<URLResourceKey>) -> FileNode? {
        guard !repository.isManagedStoragePath(path) else { return nil }
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        guard let values = try? url.resourceValues(forKeys: resourceKeys) else { return nil }
        guard values.isDirectory == true, values.isSymbolicLink != true else { return nil }

        let totalSize = (try? repository.childrenWithSizesConcurrent(ofPath: path))?.reduce(Int64(0)) { $0 + $1.size } ?? 0
        return FileNode(
            path: path,
            name: url.lastPathComponent,
            parentPath: path == "/" ? nil : url.deletingLastPathComponent().path,
            size: totalSize,
            isDirectory: true,
            modifiedAt: values.contentModificationDate?.timeIntervalSince1970,
            accessedAt: values.contentAccessDate?.timeIntervalSince1970,
            createdAt: values.creationDate?.timeIntervalSince1970,
            fileType: values.typeIdentifier,
            scanSessionId: sessionId
        )
    }
}

// MARK: - C Callback

private func fsEventsCallback(
    streamRef: ConstFSEventStreamRef,
    clientCallBackInfo: UnsafeMutableRawPointer?,
    numEvents: Int,
    eventPaths: UnsafeMutableRawPointer,
    eventFlags: UnsafePointer<FSEventStreamEventFlags>,
    eventIds: UnsafePointer<FSEventStreamEventId>
) {
    guard let info = clientCallBackInfo else { return }
    let monitor = Unmanaged<FSEventsMonitor>.fromOpaque(info).takeUnretainedValue()

    let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
    var paths: [String] = []
    var flags: [UInt32] = []
    var ids: [UInt64] = []

    for i in 0..<numEvents {
        if let cfPath = CFArrayGetValueAtIndex(cfPaths, i) {
            let path = Unmanaged<CFString>.fromOpaque(cfPath).takeUnretainedValue() as String
            paths.append(path)
            flags.append(eventFlags[i])
            ids.append(eventIds[i])
        }
    }

    monitor.handleEvents(paths: paths, flags: flags, ids: ids)
}

// MARK: - Event Types

enum FSEventType {
    case created
    case modified
    case deleted
    case renamed
}

struct FSEventInfo {
    let path: String
    let type: FSEventType
    let eventId: UInt64
}
