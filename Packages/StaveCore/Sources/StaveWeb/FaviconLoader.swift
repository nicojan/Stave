import AppKit
import CryptoKit
import Foundation
import ImageIO
import Observation
import StaveCore
import UniformTypeIdentifiers

/// Counts the icons replaced by a newer picture at the same address, so rows showing the old one read it again.
@MainActor @Observable
public final class IconUpdates {
    public fileprivate(set) var count = 0
}

/// Fetches the favicon a page reported, without cookies, and keeps a scaled copy (plan 5 decision 10, Review Focus 5).
///
/// The fetch goes through an ephemeral session that has no cookie store, credential store or URL cache; only `http` and `https` are
/// fetched and a redirect to any other scheme is refused. The body is capped at `maxBytes` and the whole fetch at `timeout`. The image is
/// decoded and scaled off the main actor to 32 x 32 pt @2x; an image wider or taller than `FaviconLoader.maxPixelSide` is refused before
/// it is scaled. The PNG is kept in memory and, when `cacheFolder` is set, in `<cacheFolder>/<sha256 of URL>.png`; with no folder (a
/// private window) nothing is written. A favicon is outside data: anything strange makes the load return nil, and the row keeps its
/// fallback.
@MainActor
public final class FaviconLoader: SiteIconRemoving {
    /// The widest or tallest image accepted, in pixels.
    public nonisolated static let maxPixelSide = 1024
    /// The stored image's side in pixels: 32 pt at 2x.
    public nonisolated static let pixelSide = 64
    /// The shown image's side in points.
    public nonisolated static let pointSide: CGFloat = 32
    /// A reported address longer than this is not fetched.
    nonisolated static let maxURLLength = 8192

    /// The folder under the data folder that holds the cache.
    public nonisolated static let folderName = "Favicons"

    /// `<data folder>/Favicons`: one flat cache for every profile (decision 10).
    public nonisolated static func cacheFolder(dataDirectory: URL) -> URL {
        dataDirectory.appendingPathComponent(folderName, isDirectory: true)
    }

    /// Where the PNGs are kept; nil keeps them in memory only.
    public nonisolated let cacheFolder: URL?
    private let session: URLSession
    private let maxBytes: Int
    private let maxFiles: Int
    private let timeout: TimeInterval
    /// Loaded images by the hash of their address.
    private var images: [String: NSImage] = [:]
    /// Addresses `image(for:)` already looked for on disk and didn't find, so a row redrawing doesn't read the disk again; `load(_:)` puts
    /// what it fetches in `images`.
    private var notOnDisk: Set<String> = []
    /// When each address last failed, and `network.count` when that load began. A row that asks again within `retryInterval` gets nothing, so
    /// a broken icon isn't fetched each time its row appears, unless the network came back since.
    private var failed: [String: (at: Date, networkCount: Int)] = [:]
    /// Rows ask again when its count changes, so an icon missed while the Mac was offline comes back by itself.
    public let network: NetworkReturns
    nonisolated static let retryInterval: TimeInterval = 600
    /// A saved icon older than this is fetched again when its site is visited.
    nonisolated static let refreshAge: TimeInterval = 7 * 86_400
    public let updates = IconUpdates()
    /// The clock, a seam for tests.
    var now: () -> Date = Date.init
    /// How many times the icons were removed: a fetch that began before a removal leaves no file behind.
    private var clearCount = 0
    private var inFlight: [String: (task: Task<NSImage?, Never>, networkCount: Int)] = [:]
    /// Decodes and scales a body to PNG data. A test seam; it is called from the main actor and, being nonisolated, runs off it.
    var decode: @Sendable (Data) async -> Data? = { FaviconLoader.scaledPNG($0) }

    /// How long a whole fetch may take, in seconds.
    public nonisolated static let defaultTimeout: TimeInterval = 10

    /// `configuration` should be `FaviconLoader.configuration()`; tests add only a `URLProtocol` stub to it. The loader makes its own
    /// session from a copy.
    public convenience init(
        cacheFolder: URL?, configuration: URLSessionConfiguration = FaviconLoader.configuration(),
        maxBytes: Int = 524_288, maxFiles: Int = 2000
    ) {
        self.init(
            cacheFolder: cacheFolder, configuration: configuration, maxBytes: maxBytes, maxFiles: maxFiles, timeout: Self.defaultTimeout, network: .shared
        )
    }

    /// The same with its own `timeout` (tests of a slow server) and `network`.
    init(
        cacheFolder: URL?, configuration: URLSessionConfiguration, maxBytes: Int, maxFiles: Int, timeout: TimeInterval, network: NetworkReturns
    ) {
        self.network = network
        self.cacheFolder = cacheFolder
        self.maxBytes = maxBytes
        self.maxFiles = maxFiles
        self.timeout = timeout
        let copy = (configuration.copy() as? URLSessionConfiguration) ?? FaviconLoader.configuration()
        copy.timeoutIntervalForRequest = timeout
        copy.timeoutIntervalForResource = timeout
        session = URLSession(configuration: copy, delegate: RedirectGuard(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    /// An ephemeral configuration with no cookies, no credentials and no URL cache, so a favicon request never tells a site who asks.
    public nonisolated static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    /// The cached image for an address: from memory, else from the cache folder (a 64 px PNG, so a row shows it on first paint after a
    /// relaunch). Never touches the network; a miss on disk is remembered until `load(_:)` brings the image.
    public func image(for faviconURL: String?) -> NSImage? {
        guard let faviconURL, let key = Self.key(for: faviconURL) else { return nil }
        if let image = images[key] { return image }
        guard let cacheFolder, !notOnDisk.contains(key) else { return nil }
        guard let png = Self.readCachedNow(cacheFolder.appendingPathComponent(key + ".png")), let image = Self.image(png) else {
            notOnDisk.insert(key)
            return nil
        }
        keep(image, key: key)
        return image
    }

    /// The image for an address: from memory, else the cache folder, else the network. Nil when the address isn't `http`/`https` or
    /// anything along the way fails; a failed address is not fetched again until `retryInterval` has passed or the network has come back.
    public func load(_ faviconURL: String) async -> NSImage? {
        guard let key = Self.key(for: faviconURL), let url = URL(string: faviconURL) else { return nil }
        if let image = images[key] { return image }
        let networkCount = network.count
        if let last = failed[key], last.networkCount == networkCount, abs(now().timeIntervalSince(last.at)) < Self.retryInterval { return nil }
        if let running = inFlight[key] {
            // A fetch that began before the network came back and failed says nothing about now: ask once more.
            if let image = await running.task.value { return image }
            return running.networkCount == networkCount ? nil : await load(faviconURL)
        }
        let task = Task { await self.fetchAndRecord(url, key: key, networkCount: networkCount) }
        inFlight[key] = (task, networkCount)
        return await task.value
    }

    /// Ends the in-flight entry before anyone waiting for the fetch goes on.
    private func fetchAndRecord(_ url: URL, key: String, networkCount: Int) async -> NSImage? {
        let image = await fetchAndKeep(url, key: key)
        inFlight[key] = nil
        if let image { keep(image, key: key) }
        failed[key] = image == nil ? (now(), networkCount) : nil
        return image
    }

    /// Removes the cache's own files beyond `maxFiles`, least recently used first. Files that aren't the cache's own are left alone.
    public func prune() {
        guard let cacheFolder else { return }
        Self.prune(folder: cacheFolder, keeping: maxFiles)
    }

    /// The site of a saved icon was just visited: an icon saved more than `refreshAge` ago is fetched again, and replaced when the picture is
    /// another one. Never called for a tab that isn't loaded, so no site is contacted that the user didn't visit. A failure keeps the old icon,
    /// and counts as one, so it isn't tried on every visit.
    public func refreshIfOld(_ faviconURL: String) async {
        guard let cacheFolder, let key = Self.key(for: faviconURL), let url = URL(string: faviconURL), inFlight[key] == nil else { return }
        let file = cacheFolder.appendingPathComponent(key + ".png")
        guard let saved = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.creationDate] as? Date,
              abs(now().timeIntervalSince(saved)) >= Self.refreshAge else { return }
        if let last = failed[key], abs(now().timeIntervalSince(last.at)) < Self.retryInterval { return }
        let clears = clearCount
        let old = await Self.readCached(file)
        guard inFlight[key] == nil else { return }
        let networkCount = network.count
        let task = Task { () -> NSImage? in
            defer { inFlight[key] = nil }
            guard let body = await Self.fetch(url, session: session, maxBytes: maxBytes, timeout: timeout),
                  let png = await decode(body), let image = Self.image(png) else {
                failed[key] = (now(), networkCount)
                return nil
            }
            failed[key] = nil
            guard clears == clearCount else { return image }
            // Written over the old one, which stays if this fails. Also when the picture is the same: the new date starts the next period.
            if await Self.store(png, at: file, in: cacheFolder, keeping: maxFiles) {
                try? FileManager.default.setAttributes([.creationDate: now()], ofItemAtPath: file.path)
            }
            if clears != clearCount { try? FileManager.default.removeItem(at: file) }
            guard png != old else { return image }
            keep(image, key: key)
            updates.count += 1
            return image
        }
        inFlight[key] = (task, networkCount)
        _ = await task.value
    }

    /// Clear History, all of it: forgets every icon, in memory and on disk. Only the cache's own files go. Every file is tried; the first
    /// failure is thrown.
    public func removeAllSiteIcons() async throws {
        clearCount += 1
        images = [:]
        failed = [:]
        guard let cacheFolder else { return }
        try await Self.removeAll(in: cacheFolder)
    }

    private func keep(_ image: NSImage, key: String) {
        if images.count >= maxFiles, let any = images.keys.first { images[any] = nil }
        images[key] = image
    }

    private func fetchAndKeep(_ url: URL, key: String) async -> NSImage? {
        let file = cacheFolder?.appendingPathComponent(key + ".png")
        // A cached file that no longer decodes is fetched again and replaced.
        if let file, let png = await Self.readCached(file), let image = Self.image(png) { return image }
        let clears = clearCount
        guard let body = await Self.fetch(url, session: session, maxBytes: maxBytes, timeout: timeout),
              let png = await decode(body) else { return nil }
        if let cacheFolder, let file, clears == clearCount {
            await Self.store(png, at: file, in: cacheFolder, keeping: maxFiles)
            // Removed while it was being written: the removal may have missed it.
            if clears != clearCount { try? FileManager.default.removeItem(at: file) }
        }
        return Self.image(png)
    }

    private static func image(_ png: Data) -> NSImage? {
        guard let image = NSImage(data: png) else { return nil }
        image.size = NSSize(width: pointSide, height: pointSide)
        return image
    }
}

// MARK: - Keys and files

extension FaviconLoader {
    /// The SHA-256 of the address, in lowercase hex, when it is an `http` or `https` URL with a host; nil otherwise.
    nonisolated static func key(for faviconURL: String) -> String? {
        guard faviconURL.utf8.count <= maxURLLength, let url = URL(string: faviconURL),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else { return nil }
        return SHA256.hash(data: Data(faviconURL.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// True for `<64 lowercase hex>.png`, the only names the cache writes or prunes.
    nonisolated static func isOwnFile(_ name: String) -> Bool {
        guard name.hasSuffix(".png") else { return false }
        let stem = name.dropLast(4)
        return stem.count == 64 && stem.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// A cached PNG, its use time refreshed so pruning keeps it; nil when it is missing or unreadable.
    nonisolated static func readCached(_ file: URL) async -> Data? { readCachedNow(file) }

    /// The same, read on the caller's thread.
    nonisolated static func readCachedNow(_ file: URL) -> Data? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return data
    }

    /// False when it could not be written; what was there before stays.
    @discardableResult
    nonisolated static func store(_ png: Data, at file: URL, in folder: URL, keeping maxFiles: Int) async -> Bool {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try png.write(to: file, options: .atomic)
        } catch {
            NSLog("Stave: could not cache a favicon: \(error)")
            return false
        }
        prune(folder: folder, keeping: maxFiles)
        return true
    }

    nonisolated static func removeAll(in folder: URL) async throws {
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        let own = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter(isOwnFile)
        var failure: (any Error)?
        for name in own {
            let file = folder.appendingPathComponent(name)
            // A file another removal or a prune already took is gone, which is all that was asked.
            do { try FileManager.default.removeItem(at: file) } catch where FileManager.default.fileExists(atPath: file.path) { failure = failure ?? error } catch {}
        }
        if let failure { throw failure }
    }

    nonisolated static func prune(folder: URL, keeping maxFiles: Int) {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else { return }
        let own = entries.filter { isOwnFile($0.lastPathComponent) }
        guard own.count > maxFiles else { return }
        let dated = own.map { url in
            (url, (try? url.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast)
        }
        for (url, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(maxFiles) {
            do { try FileManager.default.removeItem(at: url) } catch { NSLog("Stave: could not prune a favicon: \(error)") }
        }
    }
}

// MARK: - Fetching

extension FaviconLoader {
    /// The body, or nil when the fetch fails, isn't a 2xx `http`/`https` response, goes past `maxBytes` or takes longer than `timeout`.
    nonisolated static func fetch(_ url: URL, session: URLSession, maxBytes: Int, timeout: TimeInterval) async -> Data? {
        await withTaskGroup(of: Data?.self) { group in
            group.addTask { await download(url, session: session, maxBytes: maxBytes) }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private nonisolated static func download(_ url: URL, session: URLSession, maxBytes: Int) async -> Data? {
        do {
            let (bytes, response) = try await session.bytes(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let scheme = http.url?.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  http.expectedContentLength <= Int64(maxBytes) else {
                bytes.task.cancel()
                return nil
            }
            var data = Data()
            data.reserveCapacity(http.expectedContentLength > 0 ? Int(http.expectedContentLength) : 16_384)
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxBytes {
                    bytes.task.cancel()
                    return nil
                }
            }
            return data
        } catch {
            return nil
        }
    }
}

// MARK: - Decoding

extension FaviconLoader {
    /// The image scaled to fit `pixelSide` x `pixelSide`, as PNG data. Nil when the data isn't an image ImageIO reads, or every frame
    /// (an `.ico` holds several) is wider or taller than `maxPixelSide`; the check reads only the header, before any pixel is decoded.
    public nonisolated static func scaledPNG(_ data: Data) -> Data? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options), CGImageSourceGetType(source) != nil,
              let index = bestFrame(in: source),
              let image = CGImageSourceCreateImageAtIndex(source, index, options),
              image.width <= maxPixelSide, image.height <= maxPixelSide else { return nil }
        return render(image)
    }

    /// The smallest frame at least `pixelSide` on its short side, else the largest; only frames within `maxPixelSide`.
    private nonisolated static func bestFrame(in source: CGImageSource) -> Int? {
        let frames = (0..<CGImageSourceGetCount(source)).compactMap { index -> (index: Int, width: Int, height: Int)? in
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0, width <= maxPixelSide, height <= maxPixelSide else { return nil }
            return (index, width, height)
        }
        let bigEnough = frames.filter { min($0.width, $0.height) >= pixelSide }
        if let smallest = bigEnough.min(by: { $0.width * $0.height < $1.width * $1.height }) { return smallest.index }
        return frames.max(by: { $0.width * $0.height < $1.width * $1.height })?.index
    }

    private nonisolated static func render(_ image: CGImage) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: pixelSide, height: pixelSide, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.interpolationQuality = .high
        let side = CGFloat(pixelSide)
        let scale = min(side / CGFloat(image.width), side / CGFloat(image.height))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        context.draw(image, in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
        guard let scaled = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, scaled, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}

/// Refuses a redirect to anything but `http` or `https`, so a favicon can never be read from `file:` or another scheme.
final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let scheme = request.url?.scheme?.lowercased()
        completionHandler(scheme == "https" || scheme == "http" ? request : nil)
    }
}
