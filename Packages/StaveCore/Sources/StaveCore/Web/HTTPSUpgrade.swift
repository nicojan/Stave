import Foundation

/// Which plain `http` addresses are tried over `https` first. WebKit does the trying and goes back to `http` by itself when the secure try
/// fails (`WKWebpagePreferences.HTTPSNavigationPolicy.automaticFallbackToHTTP`), as Safari does.
public enum HTTPSUpgrade {
    /// Names that only mean something on the user's own network, where a certificate is rare and the wait would be for nothing.
    private static let localSuffixes = [".local", ".localhost", ".lan", ".home", ".internal", ".intranet", ".corp", ".test", ".home.arpa"]

    /// A page load (not a form being sent) of a public site's `http` address on the standard port.
    public static func applies(to url: String, isMainFrame: Bool, method: String) -> Bool {
        guard isMainFrame, method.uppercased() == "GET", let parts = URLComponents(string: url), parts.scheme?.lowercased() == "http",
              parts.port == nil || parts.port == 80, let host = parts.host?.lowercased() else { return false }
        return isPublicName(host.hasSuffix(".") ? String(host.dropLast()) : host)
    }

    private static func isPublicName(_ host: String) -> Bool {
        guard host.contains("."), !host.contains(":"), !localSuffixes.contains(where: host.hasSuffix) else { return false }
        // An IPv4 address has no letters in its last part; no public top-level domain is a number.
        return host.split(separator: ".").last?.contains { $0.isLetter } ?? false
    }
}
