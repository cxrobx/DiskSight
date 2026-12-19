# DiskSight

## Project Overview
Native macOS disk usage visualization and analysis app. Scans directories, visualizes with Treemap/Sunburst/Icicle, detects duplicates, stale files, and caches. Real-time FSEvents monitoring.

## Tech Stack
| Component | Technology |
|-----------|------------|
| Language | Swift |
| UI | SwiftUI (MVVM) |
| Platform | macOS 14.0+ (Sonoma) |
| Database | SQLite via GRDB.swift 7.8.0 |
| Hashing | xxHash-Swift 1.1.1 |
| Bundle ID | com.disksight.app |

## Golden Commands
```bash
# Build app (Xcode project)
xcodebuild -scheme DiskSight -destination 'platform=macOS' build

# Test app
xcodebuild -scheme DiskSight -destination 'platform=macOS' test

# Build + test the MCP server / shared core (SwiftPM package)
swift build          # DiskSightCore + DiskSightMCP
swift test           # DiskSightCore read-path tests
./scripts/build-mcp.sh [--bundle]   # release binary (optionally bundle into the .app)
```

> **Two build systems coexist.** The app is built from `DiskSight.xcodeproj`
> (untouched by SPM). `Package.swift` vends `DiskSightCore` (shared read code,
> same physical files via explicit `sources:`) and `DiskSightMCP` (the MCP stdio
> server — the only target that links the MCP SDK). The app never links the SDK.
> GRDB is pinned to 7.x in both. See [`docs/mcp.md`](docs/mcp.md).

## Critical Invariants (DO NOT BREAK)
1. **AppState is @MainActor** — all `@Published` properties, views access via `@EnvironmentObject`
2. **FileRepository is an actor** — all DB access goes through it, never call GRDB directly
3. **View data cached on AppState** — `loadXxx()` no-ops if data exists, `invalidateCache()` clears all
4. **Trash-based deletion only** — never use `removeItem`, users expect recoverability
5. **Database is a singleton** — `Database.shared` owns the pool, migrations run on init

Full list in `.claude/rules/architecture.md`

## Documentation Index
| File | Purpose | Loaded |
|------|---------|--------|
| `.claude/rules/architecture.md` | System patterns, invariants | Always |
| `.claude/rules/gotchas.md` | Known issues (26 items) | Always |
| `docs/README.md` | Documentation index | On demand |
| `docs/setup.md` | Build & environment setup | On demand |
| `docs/mcp.md` | MCP server: read tools + app-mediated scans | On demand |
| `CHANGELOG.md` | Version history | On demand |

## Key Types
| Type | Role | File |
|------|------|------|
| `AppState` | Central state + cached view data | `App/AppState.swift` |
| `FileRepository` | Actor for all DB operations | `Services/Storage/FileRepository.swift` |
| `FileScanner` | Async directory walker | `Services/Scanner/FileScanner.swift` |
| `FSEventsMonitor` | C API bridge with debounce | `Services/Monitor/FSEventsMonitor.swift` |
| `DuplicateFinder` | 3-stage hash pipeline | `Services/Analysis/DuplicateFinder.swift` |
| `FolderTreeNode` | ObservableObject for tree state | `Views/Visualization/FolderTreeNode.swift` |
| `FolderTreeSidebar` | Folder tree with lazy loading | `Views/Visualization/FolderTreeSidebar.swift` |
| `FileClassifier` | Deterministic rule engine (~50 rules) | `Services/AI/FileClassifier.swift` |
| `SmartCleanupService` | Orchestrator: classify + merge signals | `Services/AI/SmartCleanupService.swift` |
| `OllamaClient` | HTTP client to Ollama LLM API | `Services/AI/OllamaClient.swift` |
| `CleanupRecommendation` | Recommendation model + GRDB record | `Models/CleanupRecommendation.swift` |
| `FileCategory` | Category/confidence/signal enums | `Models/FileCategory.swift` |
| `DiskSightReader` | Public read-only facade (read tools) | `Services/MCP/DiskSightReader.swift` |
| `ScanCommandServer` | App-side Unix-socket command listener | `Services/MCP/ScanCommandServer.swift` |
| `ScanJobRegistry` | Bridges socket commands → AppState scans | `Services/MCP/ScanJobRegistry.swift` |
| `DiskSightMCP` | MCP stdio server executable | `Sources/DiskSightMCP/` (SwiftPM) |

## Service Connections
```
DiskSightApp
 └─ AppState
     ├─ FileRepository ← Database (SQLite/GRDB)
     ├─ FileScanner → FileRepository
     ├─ FSEventsMonitor → FileRepository
     ├─ DuplicateFinder → FileRepository + FileHasher
     ├─ StaleFinder → FileRepository
     ├─ CacheDetector → FileRepository
     ├─ SmartCleanupService → FileClassifier + FileRepository
     │   └─ OllamaClient (optional, localhost:11434)
     └─ CSVExporter (static, called from exportCSV())
```

## Recent Learnings
- 2026-02-09: Data caching pattern — lift view data into AppState @Published properties, views read computed props, loadXxx() no-ops if cached, invalidateCache() nils everything
- 2026-02-09: SourceKit cross-file diagnostics are noise during editing — trust xcodebuild
- 2026-02-09: Always re-read files before editing — linter may modify between reads
- 2026-02-09: CSV export — CSVExporter static enum pattern, NSSavePanel for file save, allFiles(forSession:) for bulk fetch
- 2026-02-09: View computed properties from AppState are read-only — assign to appState.xxx directly, not the local computed bridge
- 2026-02-09: .foregroundColor vs .foregroundStyle — use the latter for ShapeStyle values like .tertiary
- 2026-02-09: SwiftUI .task only fires once — views that depend on scan completion need .onChange(of: scanState) to reload after scan finishes
- 2026-02-09: Dark mode — use `@Environment(\.colorScheme)` for adaptive Canvas drawing; use `.ultraThinMaterial` + semantic colors (`.primary`/`.secondary`) instead of hardcoded black/white for tooltips
- 2026-02-09: macOS icons do NOT auto-mask like iOS — must bake rounded rect shape into the icon image itself; `xcodebuild clean` required after icon asset changes to flush cache
- 2026-02-09: Folder tree sidebar — `@MainActor ObservableObject` nodes with lazy child loading; bidirectional sync between tree selection and chart drill-down via HSplitView
- 2026-02-09: FSEvents lifecycle — `nonisolated` sync save via `MainActor.assumeIsolated` for termination handlers; `scenePhase` + `willTerminateNotification` belt-and-suspenders; stale event ID detection (>7 days → auto rescan); `MustScanSubDirs` → full rescan; incremental ancestor dir size updates
- 2026-02-09: Never call `invalidateCache()` from `handleBecameActive()` — `scenePhase` fires `.active` on initial launch after `.task` already ran; FSEvents sink handles real changes
- 2026-02-09: `URL("/").deletingLastPathComponent().path` produces `"//.."` not nil — special-case root path in FSEventsMonitor; make `rootNode()` resilient with fallback query
- 2026-02-09: Viz navigation state (`vizCurrentPath`, `vizBreadcrumbs`) is UI state, not cached data — `invalidateCache()` must preserve it; only `vizChildNodes` gets cleared; `loadVisualizationRoot()` respects existing path; use `.onChange(of: childNodes.isEmpty)` to auto-reload after FSEvents invalidation without resetting navigation
- 2026-02-09: Don't show loading spinners for sub-100ms operations (SQLite queries) — keep old content visible until new data arrives; setting `isLoading = true` during fast navigation creates a visible blank frame between old chart and new chart
- 2026-02-09: `.onChange(of: array.count)` misses navigations where old and new arrays have equal count — use composite identity string like `"\(count)|\(firstElement)"` to detect content changes
- 2026-02-09: FSEvents bulk ops — per-event `invalidateCache()` on main thread causes beachball; fix: `batchProcessedSubject` fires once after DB batch, two separate subscribers (event log vs cache invalidation); `deleteFiles(paths:)` batches DELETEs in chunks of 500; `nonisolated` concurrent read methods on FileRepository bypass actor for read-only queries; `dataVersion` counter drives folder tree sidebar refresh
- 2026-02-09: Smart Cleanup — paginated DB loading (5000/page) essential for full-file-set processing; AsyncStream actor methods need `let stream = await actor.method()` then `for await`; set initial progress BEFORE async work so UI never shows stale state; filter Ollama embedding models from picker; run cross-analysis signal merging AFTER primary classification, not before
- 2026-02-09: Actor contention — FileRepository actor serializes all calls; FSEvents write batches block viz reads for 30s+. Fix: `nonisolated` concurrent read methods (`rootNodeConcurrent`, etc.) bypass actor via `DatabasePool.read` directly. HSplitView must always render both children — wrap conditional sidebar in `Group {}` with placeholder
- 2026-12-19: CPU spin (T714), three causes, each proven by a `sample` stack: (1) `nonisolated` repo reads are synchronous, so called from `@MainActor` code they run ON the main thread: the Overview live refresh re-ran COUNT/SUM over 4M rows on main for every FSEvents batch. Work keyed off `dataVersion` runs off-main, is paced by its own cost (not a fixed debounce) and skips while no window is visible (`NSApp.occlusionState`). (2) Any directory rename, or any MustScanSubDirs, escalated to a whole-root quickSync; now only dropped-events or root-level events do, everything else reconciles its own subtree, with the mtime floor at the last applied live batch (`subtreeReconcileFloor`), not the last full scan. (3) quickSync's unchanged-dir branch loaded every directory in the index (700k rows, ~3 s) even for a one-file subtree; `allSubdirectoryPathsByParent(under:)` scopes it. FSEvents batches apply one at a time (later events coalesce), and the 7-day "journal too old" launch check counts live event-ID saves, not just `completed_at`, which no longer advances every few minutes. Slow subtree reconciles (>=1 s) log at notice level: `log stream --predicate 'process == "DiskSight" AND category == "FSEventsMonitor"'`
- 2026-12-19: Dropped FSEvents (flags 0x3 = MustScanSubDirs|UserDropped at the home root) trigger a recovery root sync about once every 30-60 min on the mini. Holding off App Nap (`beginActivity(.userInitiatedAllowingIdleSystemSleep)` in `FSEventsMonitor`) did NOT stop them, so bursts overflow the queue regardless; what keeps them cheap is flooring the recovery at the last applied batch (208 s -> 42 s). The MCP helper uses its own `BlockingStdioTransport`: the SDK's `StdioTransport` busy-polls stdin every 10 ms (~1% CPU per idle helper). swift-sdk is pinned at 0.12.1 (0.10.2 doesn't compile on Swift 6.4; 1.0.0 needs macOS 15)
