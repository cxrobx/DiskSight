import XCTest
import GRDB
@testable import DiskSightCore

/// T714: a subtree reconcile loads only the DB-known directories under its own
/// root, not every directory in the index.
final class SubdirectoryScopeTests: XCTestCase {
    func testScopedLoadReturnsOnlyDescendants() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SubdirectoryScopeTests-\(UUID().uuidString)")
            .appendingPathExtension("sqlite")
        defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + s) } }

        let repo = FileRepository(database: try Database(databaseURL: url))
        let session = try await repo.createScanSession(rootPath: "/r")
        let sid = try XCTUnwrap(session.id)
        func dir(_ path: String, _ parent: String?) -> FileNode {
            FileNode(path: path, name: (path as NSString).lastPathComponent, parentPath: parent,
                     size: 0, isDirectory: true, scanSessionId: sid)
        }
        try await repo.insertFilesBatch([
            dir("/r", nil),
            dir("/r/a", "/r"),
            dir("/r/a/x", "/r/a"),
            dir("/r/a/x/deep", "/r/a/x"),
            dir("/r/ab", "/r"),          // prefix lookalike: must NOT be under /r/a
            dir("/r/ab/y", "/r/ab"),
            dir("/r/b", "/r"),
            FileNode(path: "/r/a/file.txt", name: "file.txt", parentPath: "/r/a", size: 1, isDirectory: false, scanSessionId: sid),
        ])

        let scoped = try repo.allSubdirectoryPathsByParent(under: "/r/a")
        XCTAssertEqual(scoped, ["/r/a": ["/r/a/x"], "/r/a/x": ["/r/a/x/deep"]])
        XCTAssertEqual(try repo.allSubdirectoryPathsByParent(under: "/r/a/"), scoped)

        let all = try repo.allSubdirectoryPathsByParent()
        XCTAssertEqual(Set(all["/r"] ?? []), ["/r/a", "/r/ab", "/r/b"])
        XCTAssertEqual(try repo.allSubdirectoryPathsByParent(under: "/").count, all.count)
    }
}
