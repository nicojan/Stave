# Stave

A calm, organized web browser for macOS, built on WebKit: profiles, workspaces, pinned tabs that stay, and container tabs. A sibling of [Chorus](https://github.com/nicojan/Chorus), sharing its web engine.

## Status

In development, no release yet. The design is in `docs/superpowers/specs/2026-10-28-stave-design.md`, and the plans are in `docs/superpowers/plans/`.

- **Done:** the organization model and its storage. That covers profiles, workspaces, Essentials, pinned tabs and folders, regular tabs, the archive, containers and window restore, all stored in SQLite.
- **Done:** an importer for Arc's sidebar (spaces, pinned tabs and folders, Favorites, profiles), with its import screens.
- **Done:** the window and sidebar, command bar, compact mode, drag and drop (including drag to reorder workspaces), keyboard moves, first run (search engine choice) and the Arc import UI.
- **Built on `feat/browser-basics`, no PR yet:** web pages on Chorus's shared engine (`ChorusEngine`) with a page per tab, restore, pop-ups, a data store per profile, container and private window, content blocking, downloads, camera and microphone questions and JavaScript dialogs (plan 3); then the browser basics (plan 5, Part A): default-browser registration and links from other apps, history with a History view, favicons, find in page, zoom per site, print, Web Inspector, HTTP sign-in prompts, the standard shortcuts, a Settings window with profiles, containers and websites, a per-site panel, a kept downloads list, per-site user agent, Open in Safari or Chrome, an optional archive of idle tabs and rolling database backups. Web apps such as Google Docs get their keyboard shortcuts before Stave does. Also: swipe back and forward, Picture in Picture, tab mute, `https` first, no sound before a click (a setting), and a question before closing a page with unsaved work.
- **Not yet:** location, web notifications and passkeys, and a release (Sparkle updates, signing, notarization, Homebrew). The release is plan 5, Part B (`docs/superpowers/plans/2026-11-10-stave-release.md`).

## Backups

Stave keeps copies of its database in the `Backups` folder inside its data folder, `~/Library/Application Support/Stave` (`Stave-debug` for Debug builds). It makes one at launch unless a copy was made in the last hour, one every hour while it runs, and one before it updates the database to a newer format. It keeps the 10 newest hourly copies and the newest copy of each of the last 3 days, plus the newest copy made before an update. A copy holds your profiles, workspaces, tabs, pinned tabs, folders, archive and settings. It has no history or downloads list, so clearing history is never undone by restoring an old copy. The date and time in a copy's file name are in UTC, not your local time.

Stave has no restore command. To restore a copy by hand:

1. Quit Stave.
2. In the data folder, move `stave.sqlite`, `stave.sqlite-wal` and `stave.sqlite-shm` aside together, for example into a new folder. Move all three: a leftover `-wal` file beside a different `stave.sqlite` can corrupt it.
3. Copy the backup you want from `Backups` into the data folder and rename it `stave.sqlite`.
4. Open Stave.

If the copy is from an older Stave, Stave backs it up again and then updates it when it opens.

## Building

Requires macOS 15 or later, Xcode 26 or later, and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
swift test --package-path Packages/StaveCore   # model, storage and import tests
scripts/test-fast.sh                           # the same tests, suites side by side (about 20 s)
xcodegen generate
xcodebuild build -project Stave.xcodeproj -scheme Stave -destination 'platform=macOS'
```

Debug builds keep their data in `~/Library/Application Support/Stave-debug`, apart from release builds.
