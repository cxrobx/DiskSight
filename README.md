# DiskSight

See what is filling the drive before you delete anything.

DiskSight is a native macOS app (SwiftUI + GRDB) that maps a drive as a treemap drawn to scale,
finds duplicates, stale files and cache bloat, and tracks what keeps growing between scans.
Everything it removes goes to the Trash. There is no permanent delete anywhere in the app.

![DiskSight treemap view — app replica, demo data](docs/media/disksight-treemap.png)

<sub>App replica with demo data. More at [cxventures.io/products/disksight](https://cxventures.io/products/disksight).</sub>

## What it does

- **Treemap, Sunburst and Icicle views** with drill-down, so the folder eating the drive is the biggest rectangle on screen
- **Duplicate detection** on content, not names (size grouping → partial hash → full hash)
- **Stale files**: nothing has opened or modified them in a threshold you set
- **Cache detection** with safety-coded cleanup recommendations
- **Growth hotspots**: scan history shows which folders are gaining on you
- **Smart Cleanup**: a rule engine you configure, with optional local Ollama classification
- **Live monitoring** via FSEvents, plus a menu-bar agent that keeps the index fresh (on `main`, not yet in a release)
- **A read-only MCP server** so Claude or another agent can tell you what is worth clearing. It has no delete tool: only you, in the app, can clear anything. See [docs/mcp.md](docs/mcp.md). (On `main`, not yet in a release.)

## Get it

- **Download** the DMG from [Releases](https://github.com/cxrobx/DiskSight/releases/latest).
- **Build from source** (macOS 14+, Xcode 15+):

  ```bash
  git clone https://github.com/cxrobx/DiskSight.git && cd DiskSight
  xcodebuild -scheme DiskSight -destination 'platform=macOS' build
  ```

Grant **Full Disk Access** (System Settings → Privacy & Security) for complete coverage.
Without it DiskSight still runs, and it tells you what it could not read instead of quietly reporting a smaller number.

## Docs

| | |
|---|---|
| [docs/setup.md](docs/setup.md) | Build, dependencies, Full Disk Access, database |
| [docs/mcp.md](docs/mcp.md) | The MCP server: read tools and app-mediated scans |
| [docs/release-setup.md](docs/release-setup.md) | Signing, notarization and release |
| [CHANGELOG.md](CHANGELOG.md) | Version history |
| [docs/README.md](docs/README.md) | Architecture overview |

## License

DiskSight is source available under the [Business Source License 1.1](LICENSE),
© 2026 CX Ventures LLC. You can build it, run it and change it for your own use or
inside your own organisation. Selling it, hosting it for others or bundling it into a
commercial product needs a commercial licence. Each version becomes Apache-2.0 on
2030-09-30 or four years after its release, whichever comes first. Versions published
before 2026-09-30 were released under the GNU GPL v3.
