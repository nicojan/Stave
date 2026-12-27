import ChorusEngine
import Foundation
import StaveCore
import StaveWeb

/// Owns the opened store and the objects every window shares, for the lifetime of the process. The data folder comes from the Debug
/// launch option or from the bundle id and the Application Support URL (via `StavePaths`), never from a framework default.
@MainActor
final class AppEnvironment {
    let store: OrganizationStore
    let dataDirectory: URL
    let revision: StoreRevision
    let livePages: LivePageRegistry
    let session: WindowSession
    /// The one sidebar width of the app, shared by every window.
    let sidebarWidth: SidebarWidthModel
    /// The ⌃1–9 setting as live state, read by the Workspaces menu and written by Settings.
    let workspaceShortcuts: WorkspaceShortcutsSetting
    /// The compact-mode setting for Settings and the View menu; writing it bumps `revision`, so every window follows.
    let compactMode: CompactModeSetting
    /// The search-engine setting for Settings; writing it bumps `revision`.
    let searchEngine: SearchEngineSetting
    /// "Open links from other apps in", for Settings; writing it bumps `revision`.
    let externalLinks: ExternalLinkSetting
    /// "Remove history items", for Settings; the launch and daily trims read it.
    let historyRetention: HistoryRetentionSetting
    /// "Archive idle tabs after", for Settings; the timer reads the stored value at every check.
    let autoArchive: AutoArchiveSetting
    /// Trims history once a day while Stave runs (launch maintenance does the first).
    private var historyTrim: Task<Void, Never>?
    /// The folder Arc's files are looked for under: the Debug override, or the real home.
    let arcHome: URL
    /// Every page's website data store; never `WKWebsiteDataStore.default()`.
    let webStores: WebDataStores
    /// Clear History's "Also remove cookies and website data", over `webStores`.
    let websiteDataRemover: WebsiteDataRemover
    let contentBlocker: ContentBlockerManager
    /// The live pages of every window, keyed by tab.
    let pageHost: PageHost
    /// Retained here for the app's life: `PageHost` and its pages hold the writer weakly.
    let pageWriter: StorePageWriter
    /// Downloads per profile, kept in the database (decision 33); a private window's are in memory only.
    let downloads: DownloadList
    /// "Remove download list items", for Settings; the list reads the stored value on every trim and every finished download.
    let downloadRetention: DownloadListRetentionSetting
    /// The writer for pop-up pages, which are no store tabs: it drops every write. Retained here for the same reason as `pageWriter`.
    let popupWriter = DiscardingPageWriter()
    /// Every open pop-up window, by opener tab.
    let popups = PopupRegistry()
    /// The one queue of camera and microphone questions, shown by whichever window shows the asking tab.
    let pageQuestions = PageQuestionCenter()
    /// Favicons fetched without cookies, cached in `<data folder>/Favicons/<sha256 of URL>.png` (decision 10).
    let favicons: FaviconLoader
    /// The rolling copies of the database in `<data folder>/Backups/`, started after launch maintenance.
    let backups: DatabaseBackups

    /// Builds the environment on the main actor from a database that `StaveDatabase.openInBackground` already opened (the refusal of newer
    /// data and the pre-migration copy happen there, off the main thread). Makes sure a profile exists, runs the launch maintenance and,
    /// when asked, seeds the sample, then starts the rolling backups. Both stay here: they are small, a few indexed statements.
    init(database: StaveDatabase, dataDirectory: URL, arcHome: URL, seedSample: Bool) throws {
        if arcHome.lastPathComponent == LaunchArguments.isolatedArcHomeName, arcHome.deletingLastPathComponent().standardizedFileURL == dataDirectory.standardizedFileURL {
            try FileManager.default.createDirectory(at: arcHome, withIntermediateDirectories: true)
        }
        let store = OrganizationStore(database: database)
        _ = try store.ensureDefaultProfile()
        try store.launchMaintenance()
        #if DEBUG
        if seedSample, try SampleOrganization.seed(into: store) { try SampleOrganization.seedHostileStoredURL(into: store) }
        #endif
        self.store = store
        self.dataDirectory = dataDirectory
        self.arcHome = arcHome
        self.revision = StoreRevision()
        self.livePages = LivePageRegistry()
        let session = WindowSession(store: store)
        session.onSaveError = { NSLog("Stave: could not save window state: \($0)") }
        self.session = session
        let sidebarWidth = SidebarWidthModel(store: store)
        sidebarWidth.onSaveError = { NSLog("Stave: could not save the sidebar width: \($0)") }
        self.sidebarWidth = sidebarWidth
        let shortcuts = WorkspaceShortcutsSetting(store: store)
        shortcuts.onSaveError = { NSLog("Stave: could not save the workspace shortcut setting: \($0)") }
        self.workspaceShortcuts = shortcuts
        let compact = CompactModeSetting(store: store, revision: revision)
        compact.onSaveError = { NSLog("Stave: could not save the compact mode setting: \($0)") }
        self.compactMode = compact
        let engine = SearchEngineSetting(store: store, revision: revision)
        engine.onSaveError = { NSLog("Stave: could not save the search engine: \($0)") }
        self.searchEngine = engine
        let externalLinks = ExternalLinkSetting(store: store, revision: revision)
        externalLinks.onSaveError = { NSLog("Stave: could not save where links from other apps open: \($0)") }
        self.externalLinks = externalLinks
        let retention = HistoryRetentionSetting(store: store, revision: revision)
        retention.onSaveError = { NSLog("Stave: could not save how long history is kept: \($0)") }
        self.historyRetention = retention
        let autoArchive = AutoArchiveSetting(store: store, revision: revision)
        autoArchive.onSaveError = { NSLog("Stave: could not save how long idle tabs are kept: \($0)") }
        self.autoArchive = autoArchive
        let writer = StorePageWriter(store: store, revision: revision)
        self.pageWriter = writer
        let downloadRetention = DownloadListRetentionSetting(store: store, revision: revision)
        downloadRetention.onSaveError = { NSLog("Stave: could not save how long the downloads list is kept: \($0)") }
        self.downloadRetention = downloadRetention
        let downloads = DownloadList(store: store, retention: { (try? store.setting(SettingKeys.downloadListRetention)) ?? SettingKeys.downloadListRetention.defaultValue })
        downloads.restoreAtLaunch()
        self.downloads = downloads
        let webStores = WebDataStores()
        self.webStores = webStores
        self.websiteDataRemover = WebsiteDataRemover(stores: webStores)
        let blocker = ContentBlockerManager()
        self.contentBlocker = blocker
        let host = PageHost(
            stores: webStores, contentBlocker: blocker, siteSettings: writer,
            applicationName: UserAgent.applicationName(safariVersion: Self.systemSafariVersion())
        )
        self.pageHost = host
        // An opener with pop-ups open never hibernates: the pop-up's `window.opener` (an OAuth sign-in, say) needs its page (ruling R14).
        let popups = self.popups
        host.hasOpenPopups = { [weak popups] id in popups?.hasPopups(openedBy: id) ?? false }
        host.blocksAutoplay = { (try? store.setting(SettingKeys.blocksAutoplay)) ?? SettingKeys.blocksAutoplay.defaultValue }
        // A snapshot stands in only for a tab another window shows; one with no owner and no live page is dropped.
        let livePages = self.livePages
        host.hasOwner = { [weak livePages] id in livePages?.owner(of: id) != nil }
        // Lists that compile after pages were made are attached to them, taking effect from each page's next load.
        blocker.onReady = { [weak host] in host?.reattachRuleLists() }
        blocker.start()
        let favicons = FaviconLoader(cacheFolder: FaviconLoader.cacheFolder(dataDirectory: dataDirectory))
        self.favicons = favicons
        host.onFavicon = { [weak favicons] href in Task { await favicons?.refreshIfOld(href) } }
        let backups = DatabaseBackups(
            database: database,
            folder: dataDirectory.appendingPathComponent(BackupPolicy.folderName, isDirectory: true),
            now: Date.init
        )
        backups.onFailure = { NSLog("Stave: could not back up the data: \($0)") }
        self.backups = backups
        backups.start()
        startDailyHistoryTrim()
    }

    /// Every `HistoryRetention.trimInterval` until the process ends, history rows older than the setting go (decision 9), and so do ended
    /// download-list rows older than a day when the list is set to "After one day" (decision 33). Rows only, never a file.
    private func startDailyHistoryTrim() {
        let store = store
        historyTrim = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(HistoryRetention.trimInterval))
                guard !Task.isCancelled else { return }
                let trimmed = await Task.detached(priority: .utility) { Result { try store.trimHistoryBySetting() } }.value
                if case .failure(let error) = trimmed { NSLog("Stave: could not trim history: \(error)") }
                self?.downloads.trimDaily()
            }
        }
    }

    /// The system Safari's version, so the user agent never claims a newer Safari than this Mac's WebKit; nil when it can't be read.
    private static func systemSafariVersion() -> String? {
        Bundle(url: URL(fileURLWithPath: "/Applications/Safari.app", isDirectory: true))?
            .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    #if DEBUG
    /// `-StaveDownloadsDirectory <path>` (Debug builds only; Release has no such variable), for by-hand checks that must not touch the real
    /// `~/Downloads`. Set once, by `live(options:)`, before any window opens.
    private static var downloadsOverride: URL?
    #endif

    /// `~/Downloads`, from FileManager; in a Debug build, the launch option's folder when one was given.
    static var downloadsDirectory: URL {
        #if DEBUG
        if let downloadsOverride { return downloadsOverride }
        #endif
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    }

    /// Launches with the Debug options when given, else the real bundle id and Application Support folder. Opens the database off the main
    /// actor (decision 2): a large file's pre-migration copy and migration never block it. Throws `StoreError.newerSchema` without touching
    /// the file when the data was written by a newer Stave, and `StoreError.backupFailed`, also without touching it, when the copy before a
    /// migration couldn't be made.
    static func live(options: DebugLaunchOptions) async throws -> AppEnvironment {
        let directory: URL
        if let override = options.dataDirectory {
            directory = override
        } else {
            let support = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
            )
            directory = StavePaths.dataDirectory(bundleIdentifier: Bundle.main.bundleIdentifier!, applicationSupport: support)
        }
        #if DEBUG
        if let folder = options.downloadsDirectory {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            downloadsOverride = folder
        }
        #endif
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await StaveDatabase.openInBackground(at: StavePaths.databaseFile(in: directory), backupBeforeMigrating: true)
        return try AppEnvironment(
            database: database,
            dataDirectory: directory,
            arcHome: options.arcHome ?? FileManager.default.homeDirectoryForCurrentUser,
            seedSample: options.seedSample
        )
    }
}
