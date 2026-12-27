import Foundation
import Network
import StaveCore
import Testing
import WebKit

@testable import StaveWeb

/// A CONNECT proxy on this Mac that stands in for a public site with no `https`: it hangs up on TLS and, over plain HTTP, answers every request
/// itself, asking for a password first. Nothing leaves the machine.
private final class PlainSiteProxy: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "PlainSiteProxy")
    private let lock = NSLock()
    private var log: [String] = []
    var lines: [String] { lock.withLock { log } }
    var port: NWEndpoint.Port { listener.port! }

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] in self?.serve($0) }
        listener.start(queue: queue)
        for _ in 0..<200 where listener.port == nil || listener.port == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try #require(listener.port != nil)
    }

    func stop() { listener.cancel() }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection)
    }

    private func read(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self, let data, error == nil else { return connection.cancel() }
            guard data.first != 0x16 else { return connection.cancel() } // a TLS hello on port 443: this site doesn't speak it
            let head = String(decoding: data, as: UTF8.self)
            let first = head.components(separatedBy: "\r\n")[0]
            lock.withLock { log.append(first) }
            if first.hasPrefix("CONNECT") {
                send("HTTP/1.1 200 Connection established\r\n\r\n", on: connection)
            } else if head.lowercased().contains("authorization: basic") {
                send("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 13\r\n\r\n<p>inside</p>", on: connection)
            } else {
                send("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"plain\"\r\nContent-Length: 0\r\n\r\n", on: connection)
            }
            if !complete { read(connection) }
        }
    }

    private func send(_ text: String, on connection: NWConnection) {
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
    }
}

extension WebKitTests.PageDelegateTests {
    /// A public site without `https`: the secure try fails, WebKit goes back to `http` by itself, the sign-in sheet still comes, and the page
    /// commits once, as `http`, with no failure panel.
    @Test func aSiteWithoutHTTPSFallsBackAndCanStillAskForAPassword() async throws {
        guard #available(macOS 15.2, *) else { return }
        let proxy = try await PlainSiteProxy()
        defer { proxy.stop() }
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        events.authAnswer = AuthAnswer(user: "u", password: "p")
        let request = request()
        let page = host.page(for: request, writer: writer)
        defer { host.close(page.tabID) }
        page.webView.configuration.websiteDataStore.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: proxy.port))]
        host.loadTyped("http://plain.example.com/", in: page.tabID)
        for _ in 0..<400 where page.status.committedURL == nil && page.status.failure == nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(proxy.lines.contains { $0.hasPrefix("CONNECT plain.example.com:443") }, "https was tried: \(proxy.lines)")
        #expect(page.status.committedURL == "http://plain.example.com/", "\(proxy.lines) \(String(describing: page.status.failure))")
        #expect(page.status.failure == nil && page.commitCount == 1)
        #expect(events.authQuestions.count == 1)
    }
}
