import Foundation
import OSLog

/// Reference counter for directories the enumerator could not descend into.
/// The enumerator's errorHandler is invoked synchronously on the producer
/// task's thread, so a simple reference counter is safe here.
private final class SkipTracker {
    private(set) var count = 0
    func record() { count += 1 }
}

struct FileScanner {
    private let logger = Logger(subsystem: "com.disksight.app", category: "FileScanner")
    private let repository: FileRepository
    private let batchSize = 1000

    init(repository: FileRepository) {
        self.repository = repository
    }

    /// True if an error from FileManager enumeration represents a permission
    /// denial (the meaningful "needs Full Disk Access" signal), as opposed to a
    /// transient I/O error or dangling directory entry.
    static func isPermissionDenied(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoPermissionError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && (nsError.code == Int(EACCES) || nsError.code == Int(EPERM)) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            if underlying.domain == NSPOSIXErrorDomain && (underlying.code == Int(EACCES) || underlying.code == Int(EPERM)) {
                return true
            }
        }
        return false
    }

    /// Reconcile a changed directory subtree against disk state. This is used by
    /// FSEvents batches when a directory was replaced or rebuilt in place, which
    /// can leave stale descendants behind if we only upsert the directory row.
    ///
    /// `since` prunes descendants by mtime exactly as `quickSync` does. Pass the
    /// last completed scan's timestamp: `rootURL` itself is always diffed in full
    /// (quickSync forces `isChanged` for its own root), and anything modified
    /// since that scan is diffed too, so a rebuilt-in-place tree still reconciles
    /// — its new directories carry fresh mtimes, and directories that vanished are
    /// caught by the parent's diff, which deletes recursively.
    ///
    /// `since: 0` (the default) forces a full unpruned walk of the whole subtree.
    /// That was the old unconditional behaviour and it is very expensive: a single
    /// directory event re-enumerated every descendant from disk. Only use it when
    /// a complete rebuild is genuinely required.
    @discardableResult
    func syncSubtree(rootURL: URL, sessionId: Int64, since: Double = 0) async -> ScanProgress? {
        guard !repository.isManagedStoragePath(rootURL.path) else { return nil }
        let stream = quickSync(rootURL: rootURL, since: since, sessionId: sessionId)
        var last: ScanProgress?
        for await progress in stream { last = progress }
        return last
    }

    private func shouldExcludeExternalVolume(
        url: URL,
        isDirectory: Bool,
        rootURL: URL,
        values: URLResourceValues
    ) -> Bool {
        guard rootURL.path == "/" else { return false }
        guard isDirectory else { return false }
        guard url.path.hasPrefix("/Volumes/") else { return false }
        return values.volumeIsInternal == false
    }

    func quickSync(rootURL: URL, since: Double, sessionId: Int64) -> AsyncStream<ScanProgress> {
        AsyncStream { continuation in
            let producerTask = Task {
                do {
                    var progress = ScanProgress()
                    var upsertBatch: [FileNode] = []
                    var deleteBatch: [String] = []
                    var affectedPaths = Set<String>()
                    var dirCount = 0

                    // DB-known child directories, keyed by parent. Loaded once on the
                    // first unchanged directory and drained as the walk consumes it.
                    // Stays nil for callers that never take that branch — notably any
                    // caller passing since: 0, which makes every directory "changed".
                    var subdirsByParent: [String: [String]]?

                    let resourceKeys: Set<URLResourceKey> = [
                        .fileSizeKey,
                        .totalFileAllocatedSizeKey,
                        .isDirectoryKey,
                        .isRegularFileKey,
                        .volumeIsInternalKey,
                        .contentModificationDateKey,
                        .contentAccessDateKey,
                        .creationDateKey,
                        .typeIdentifierKey,
                        .isSymbolicLinkKey
                    ]

                    // Stack entries: (url, isNewToDb)
                    // isNewToDb=true forces "changed" processing regardless of mtime
                    var stack: [(url: URL, isNewToDb: Bool)] = [(rootURL, false)]

                    while let entry = stack.popLast() {
                        if Task.isCancelled { break }

                        // Yield to cooperative thread pool every 200 directories
                        // to prevent starving other tasks (especially UI)
                        dirCount += 1
                        if dirCount % 200 == 0 {
                            await Task.yield()
                        }

                        let dirURL = entry.url
                        let dirPath = dirURL.path
                        let isNewToDb = entry.isNewToDb

                        if repository.isManagedStoragePath(dirPath) {
                            continue
                        }
                        if IndexedPathRules.shouldExcludeDuringRootScan(path: dirPath, scanRootPath: rootURL.path) {
                            continue
                        }

                        // Get directory mtime
                        let dirValues = try? dirURL.resourceValues(forKeys: [.contentModificationDateKey, .isSymbolicLinkKey])

                        // Skip symbolic links
                        if dirValues?.isSymbolicLink == true { continue }

                        let dirMtime = dirValues?.contentModificationDate?.timeIntervalSince1970 ?? 0
                        let isChanged = isNewToDb || dirMtime > since || dirPath == rootURL.path

                        if isChanged {
                            // CHANGED DIRECTORY: diff filesystem vs DB
                            guard let contents = try? FileManager.default.contentsOfDirectory(
                                at: dirURL,
                                includingPropertiesForKeys: Array(resourceKeys),
                                options: []
                            ) else {
                                // Couldn't read this directory (permission denied / FDA).
                                progress.skippedDirectories += 1
                                continue
                            }

                            let dbChildren = try repository.existingChildrenModifiedTimes(parentPath: dirPath)
                            var fsChildPaths = Set<String>()

                            for fileURL in contents {
                                let path = fileURL.path
                                fsChildPaths.insert(path)

                                guard let values = try? fileURL.resourceValues(forKeys: resourceKeys) else { continue }

                                // Skip symbolic links
                                if values.isSymbolicLink == true {
                                    fsChildPaths.remove(path)
                                    continue
                                }

                                let isDir = values.isDirectory ?? false
                                let modifiedAt = values.contentModificationDate?.timeIntervalSince1970

                                if shouldExcludeExternalVolume(url: fileURL, isDirectory: isDir, rootURL: rootURL, values: values) {
                                    fsChildPaths.remove(path)
                                    continue
                                }
                                if IndexedPathRules.shouldExcludeDuringRootScan(path: path, scanRootPath: rootURL.path) {
                                    fsChildPaths.remove(path)
                                    continue
                                }
                                if repository.isManagedStoragePath(path) {
                                    fsChildPaths.remove(path)
                                    continue
                                }

                                // Skip sockets/devices/other non-regular entries.
                                if !isDir && values.isRegularFile != true {
                                    fsChildPaths.remove(path)
                                    continue
                                }

                                if isDir {
                                    // Push child directory onto stack
                                    let existsInDb = dbChildren[path] != nil
                                    stack.append((fileURL, !existsInDb))

                                    // Upsert if new to DB
                                    if !existsInDb {
                                        let node = FileNode(
                                            path: path,
                                            name: fileURL.lastPathComponent,
                                            parentPath: dirPath,
                                            size: 0,
                                            isDirectory: true,
                                            modifiedAt: modifiedAt,
                                            accessedAt: values.contentAccessDate?.timeIntervalSince1970,
                                            createdAt: values.creationDate?.timeIntervalSince1970,
                                            fileType: values.typeIdentifier,
                                            scanSessionId: sessionId
                                        )
                                        upsertBatch.append(node)
                                        affectedPaths.insert(path)
                                    }
                                } else {
                                    // File: upsert if new or modified
                                    if let existingModified = dbChildren[path],
                                       existingModified == modifiedAt {
                                        continue // unchanged
                                    }

                                    let size = Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
                                    let node = FileNode(
                                        path: path,
                                        name: fileURL.lastPathComponent,
                                        parentPath: dirPath,
                                        size: size,
                                        isDirectory: false,
                                        modifiedAt: modifiedAt,
                                        accessedAt: values.contentAccessDate?.timeIntervalSince1970,
                                        createdAt: values.creationDate?.timeIntervalSince1970,
                                        fileType: values.typeIdentifier,
                                        scanSessionId: sessionId
                                    )
                                    upsertBatch.append(node)
                                    affectedPaths.insert(path)
                                    progress.totalSize += size
                                }

                                progress.filesScanned += 1
                            }

                            // Find deleted paths (in DB but not on filesystem)
                            for dbPath in dbChildren.keys {
                                if !fsChildPaths.contains(dbPath) {
                                    deleteBatch.append(dbPath)
                                    affectedPaths.insert(dbPath)
                                }
                            }

                            progress.currentPath = dirURL.lastPathComponent
                        } else {
                            // UNCHANGED DIRECTORY: recurse via DB-known subdirectories.
                            //
                            // No per-child existence check here. Removing a subdirectory
                            // bumps THIS directory's mtime, so any deletion after `since`
                            // would have set isChanged above and been reconciled by the
                            // changed branch's dbChildren/fsChildPaths diff. A deletion
                            // before `since` was already recorded by that earlier scan —
                            // `since` is the last COMPLETED scan, so an interrupted one
                            // never advances it. The old stat-per-child could therefore
                            // never observe anything new, and cost ~578k syscalls a sync.
                            //
                            // A path that somehow no longer exists still degrades safely:
                            // it is walked next iteration with mtime 0, takes this same
                            // branch, finds no children, and simply lingers in the index
                            // until the next full rescan rather than breaking the walk.
                            if subdirsByParent == nil {
                                subdirsByParent = try repository.allSubdirectoryPathsByParent(under: rootURL.path)
                            }
                            // removeValue frees each bucket as the walk consumes it, so the
                            // map shrinks instead of holding every path for the whole sync.
                            // Safe because symlinks are skipped above and every directory
                            // has exactly one parent, so no path is visited twice.
                            let knownSubdirs = subdirsByParent?.removeValue(forKey: dirPath) ?? []
                            for subdirPath in knownSubdirs {
                                stack.append((URL(fileURLWithPath: subdirPath), false))
                            }
                        }

                        // Flush upsert batch
                        if upsertBatch.count >= batchSize {
                            try await repository.insertFilesBatch(upsertBatch)
                            upsertBatch.removeAll(keepingCapacity: true)
                            continuation.yield(progress)
                        }

                        // Flush delete batch
                        if deleteBatch.count >= 500 {
                            try await repository.deleteFilesRecursive(paths: deleteBatch)
                            deleteBatch.removeAll(keepingCapacity: true)
                        }
                    }

                    // Flush remaining
                    if !upsertBatch.isEmpty {
                        try await repository.insertFilesBatch(upsertBatch)
                    }
                    if !deleteBatch.isEmpty {
                        try await repository.deleteFilesRecursive(paths: deleteBatch)
                    }

                    // Recalculate ancestor sizes for all affected paths
                    if !affectedPaths.isEmpty {
                        try await repository.updateAncestorSizes(forPaths: affectedPaths)
                        try await repository.refreshRootDirectorySize()
                    }

                    progress.completed = true
                    continuation.yield(progress)
                    continuation.finish()
                } catch {
                    logger.error("Quick sync failed: \(error.localizedDescription, privacy: .public)")
                    continuation.yield(ScanProgress(errorMessage: error.localizedDescription))
                    continuation.finish()
                }
            }
            // Cancel the producer if the consumer side terminates
            // (e.g. incrementalSyncTask?.cancel() in AppState)
            continuation.onTermination = { @Sendable _ in producerTask.cancel() }
        }
    }

    func incrementalScan(rootURL: URL, sessionId: Int64) -> AsyncStream<ScanProgress> {
        AsyncStream { continuation in
            let producerTask = Task {
                do {
                    var progress = ScanProgress()
                    var upsertBatch: [FileNode] = []
                    var deleteBatch: [String] = []
                    var affectedPaths = Set<String>()
                    var dirCount = 0

                    let resourceKeys: Set<URLResourceKey> = [
                        .fileSizeKey,
                        .totalFileAllocatedSizeKey,
                        .isDirectoryKey,
                        .isRegularFileKey,
                        .volumeIsInternalKey,
                        .contentModificationDateKey,
                        .contentAccessDateKey,
                        .creationDateKey,
                        .typeIdentifierKey,
                        .isSymbolicLinkKey
                    ]

                    // Iterative DFS — every directory is treated as "changed"
                    var stack: [URL] = [rootURL]

                    while let dirURL = stack.popLast() {
                        if Task.isCancelled { break }

                        // Yield to cooperative thread pool every 200 directories
                        dirCount += 1
                        if dirCount % 200 == 0 {
                            await Task.yield()
                        }

                        let dirPath = dirURL.path

                        if repository.isManagedStoragePath(dirPath) {
                            continue
                        }
                        if IndexedPathRules.shouldExcludeDuringRootScan(path: dirPath, scanRootPath: rootURL.path) {
                            continue
                        }

                        // Skip symbolic links
                        let dirValues = try? dirURL.resourceValues(forKeys: [.isSymbolicLinkKey])
                        if dirValues?.isSymbolicLink == true { continue }

                        guard let contents = try? FileManager.default.contentsOfDirectory(
                            at: dirURL,
                            includingPropertiesForKeys: Array(resourceKeys),
                            options: []
                        ) else {
                            // Couldn't read this directory (permission denied / FDA).
                            progress.skippedDirectories += 1
                            continue
                        }

                        let dbChildren = try repository.existingChildrenModifiedTimes(parentPath: dirPath)
                        var fsChildPaths = Set<String>()

                        for fileURL in contents {
                            let path = fileURL.path
                            fsChildPaths.insert(path)

                            guard let values = try? fileURL.resourceValues(forKeys: resourceKeys) else { continue }

                            // Skip symbolic links
                            if values.isSymbolicLink == true {
                                fsChildPaths.remove(path)
                                continue
                            }

                            let isDir = values.isDirectory ?? false
                            let modifiedAt = values.contentModificationDate?.timeIntervalSince1970

                            if shouldExcludeExternalVolume(url: fileURL, isDirectory: isDir, rootURL: rootURL, values: values) {
                                fsChildPaths.remove(path)
                                continue
                            }
                            if IndexedPathRules.shouldExcludeDuringRootScan(path: path, scanRootPath: rootURL.path) {
                                fsChildPaths.remove(path)
                                continue
                            }
                            if repository.isManagedStoragePath(path) {
                                fsChildPaths.remove(path)
                                continue
                            }

                            // Skip sockets/devices/other non-regular entries.
                            if !isDir && values.isRegularFile != true {
                                fsChildPaths.remove(path)
                                continue
                            }

                            if isDir {
                                stack.append(fileURL)

                                // Upsert directory if new
                                if dbChildren[path] == nil {
                                    let node = FileNode(
                                        path: path,
                                        name: fileURL.lastPathComponent,
                                        parentPath: dirPath,
                                        size: 0,
                                        isDirectory: true,
                                        modifiedAt: modifiedAt,
                                        accessedAt: values.contentAccessDate?.timeIntervalSince1970,
                                        createdAt: values.creationDate?.timeIntervalSince1970,
                                        fileType: values.typeIdentifier,
                                        scanSessionId: sessionId
                                    )
                                    upsertBatch.append(node)
                                    affectedPaths.insert(path)
                                }
                            } else {
                                // Skip unchanged files
                                if let existingModified = dbChildren[path],
                                   existingModified == modifiedAt {
                                    progress.filesScanned += 1
                                    if progress.filesScanned % 5000 == 0 {
                                        progress.currentPath = fileURL.lastPathComponent
                                        continuation.yield(progress)
                                    }
                                    continue
                                }

                                let size = Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
                                let node = FileNode(
                                    path: path,
                                    name: fileURL.lastPathComponent,
                                    parentPath: dirPath,
                                    size: size,
                                    isDirectory: false,
                                    modifiedAt: modifiedAt,
                                    accessedAt: values.contentAccessDate?.timeIntervalSince1970,
                                    createdAt: values.creationDate?.timeIntervalSince1970,
                                    fileType: values.typeIdentifier,
                                    scanSessionId: sessionId
                                )
                                upsertBatch.append(node)
                                affectedPaths.insert(path)
                                progress.totalSize += size
                            }

                            progress.filesScanned += 1
                        }

                        // Deleted paths: in DB but not on filesystem
                        for dbPath in dbChildren.keys {
                            if !fsChildPaths.contains(dbPath) {
                                deleteBatch.append(dbPath)
                                affectedPaths.insert(dbPath)
                            }
                        }

                        progress.currentPath = dirURL.lastPathComponent

                        // Flush upsert batch
                        if upsertBatch.count >= batchSize {
                            try await repository.insertFilesBatch(upsertBatch)
                            upsertBatch.removeAll(keepingCapacity: true)
                            continuation.yield(progress)
                        }

                        // Flush delete batch
                        if deleteBatch.count >= 500 {
                            try await repository.deleteFilesRecursive(paths: deleteBatch)
                            deleteBatch.removeAll(keepingCapacity: true)
                        }
                    }

                    // Flush remaining
                    if !upsertBatch.isEmpty {
                        try await repository.insertFilesBatch(upsertBatch)
                    }
                    if !deleteBatch.isEmpty {
                        try await repository.deleteFilesRecursive(paths: deleteBatch)
                    }

                    // Recalculate ancestor sizes
                    if !affectedPaths.isEmpty {
                        try await repository.updateAncestorSizes(forPaths: affectedPaths)
                        try await repository.refreshRootDirectorySize()
                    }

                    progress.completed = true
                    continuation.yield(progress)
                    continuation.finish()
                } catch {
                    logger.error("Incremental scan failed: \(error.localizedDescription, privacy: .public)")
                    continuation.yield(ScanProgress(errorMessage: error.localizedDescription))
                    continuation.finish()
                }
            }
            continuation.onTermination = { @Sendable _ in producerTask.cancel() }
        }
    }

    func scan(rootURL: URL, sessionId: Int64) -> AsyncStream<ScanProgress> {
        AsyncStream { continuation in
            let producerTask = Task {
                do {
                    guard !repository.isManagedStoragePath(rootURL.path) else {
                        continuation.yield(ScanProgress(errorMessage: "DiskSight can't scan its own storage folder."))
                        continuation.finish()
                        return
                    }

                    var progress = ScanProgress()
                    var batch: [FileNode] = []
                    let skipTracker = SkipTracker()

                    let resourceKeys: Set<URLResourceKey> = [
                        .fileSizeKey,
                        .totalFileAllocatedSizeKey,
                        .isDirectoryKey,
                        .isRegularFileKey,
                        .volumeIsInternalKey,
                        .contentModificationDateKey,
                        .contentAccessDateKey,
                        .creationDateKey,
                        .typeIdentifierKey,
                        .isSymbolicLinkKey
                    ]

                    // errorHandler fires when the enumerator can't access an item.
                    // Count ONLY permission-denied failures (the Full-Disk-Access
                    // signal) so the "scan incomplete" count is meaningful and not
                    // inflated by transient I/O errors or dangling entries.
                    guard let enumerator = FileManager.default.enumerator(
                        at: rootURL,
                        includingPropertiesForKeys: Array(resourceKeys),
                        options: [],
                        errorHandler: { _, error in
                            if Self.isPermissionDenied(error) {
                                skipTracker.record()
                            }
                            return true
                        }
                    ) else {
                        continuation.finish()
                        return
                    }

                    // Insert root directory node
                    let rootNode = FileNode(
                        path: rootURL.path,
                        name: rootURL.lastPathComponent,
                        parentPath: nil,
                        size: 0,
                        isDirectory: true,
                        scanSessionId: sessionId
                    )
                    try await repository.insertFilesBatch([rootNode])

                    for case let fileURL as URL in enumerator {
                        if Task.isCancelled { break }

                        guard let values = try? fileURL.resourceValues(forKeys: resourceKeys) else {
                            continue // Skip files we can't read
                        }

                        // Keep symlink policy consistent with incremental modes.
                        if values.isSymbolicLink == true {
                            if values.isDirectory == true {
                                enumerator.skipDescendants()
                            }
                            continue
                        }
                        let isDir = values.isDirectory ?? false
                        if shouldExcludeExternalVolume(url: fileURL, isDirectory: isDir, rootURL: rootURL, values: values) {
                            if isDir {
                                enumerator.skipDescendants()
                            }
                            continue
                        }
                        if IndexedPathRules.shouldExcludeDuringRootScan(path: fileURL.path, scanRootPath: rootURL.path) {
                            if isDir {
                                enumerator.skipDescendants()
                            }
                            continue
                        }
                        if repository.isManagedStoragePath(fileURL.path) {
                            if isDir {
                                enumerator.skipDescendants()
                            }
                            continue
                        }
                        if !isDir && values.isRegularFile != true {
                            continue
                        }
                        let size = Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)

                        let node = FileNode(
                            path: fileURL.path,
                            name: fileURL.lastPathComponent,
                            parentPath: fileURL.deletingLastPathComponent().path,
                            size: isDir ? 0 : size,
                            isDirectory: isDir,
                            modifiedAt: values.contentModificationDate?.timeIntervalSince1970,
                            accessedAt: values.contentAccessDate?.timeIntervalSince1970,
                            createdAt: values.creationDate?.timeIntervalSince1970,
                            fileType: values.typeIdentifier,
                            scanSessionId: sessionId
                        )

                        batch.append(node)
                        progress.filesScanned += 1
                        if !isDir {
                            progress.totalSize += size
                        }
                        progress.currentPath = fileURL.lastPathComponent

                        if batch.count >= batchSize {
                            try await repository.insertFilesBatch(batch)
                            batch.removeAll(keepingCapacity: true)
                            // Surface the running skipped-dir count so mid-scan
                            // scan_status polls don't always report 0.
                            progress.skippedDirectories = skipTracker.count
                            continuation.yield(progress)
                        }
                    }

                    // Flush remaining
                    if !batch.isEmpty {
                        try await repository.insertFilesBatch(batch)
                    }

                    // Calculate directory sizes
                    try await repository.calculateDirectorySizes()

                    progress.skippedDirectories = skipTracker.count
                    progress.completed = true
                    continuation.yield(progress)
                    continuation.finish()
                } catch {
                    logger.error("Full scan failed: \(error.localizedDescription, privacy: .public)")
                    continuation.yield(ScanProgress(errorMessage: error.localizedDescription))
                    continuation.finish()
                }
            }
            continuation.onTermination = { @Sendable _ in producerTask.cancel() }
        }
    }
}
