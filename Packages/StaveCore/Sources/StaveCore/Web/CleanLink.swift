import Foundation

/// An address without the parts that only tell a site where the visitor came from (Firefox and Brave offer the same). The list is Stave's own
/// and short on purpose: only names that advertising and mailing tools document as theirs, so no page loses a parameter it needs.
public enum CleanLink {
    private static let prefixes = ["utm_", "mtm_", "pk_", "hsa_"]
    private static let names: Set<String> = [
        "fbclid", "gclid", "gclsrc", "dclid", "gbraid", "wbraid", "msclkid", "yclid", "twclid", "ttclid", "li_fat_id", "igshid", "igsh",
        "mc_cid", "mc_eid", "_hsenc", "_hsmi", "mkt_tok", "vero_id", "oly_anon_id", "oly_enc_id", "s_cid", "_openstat",
    ]

    /// The address without its tracking parameters; the same string when it has none, or is no web address. What stays keeps its exact spelling.
    public static func cleaned(_ url: String) -> String {
        guard let scheme = URLScheme.scheme(of: url), scheme == "http" || scheme == "https", var parts = URLComponents(string: url),
              let query = parts.percentEncodedQuery else { return url }
        let pairs = query.split(separator: "&", omittingEmptySubsequences: false)
        let kept = pairs.filter { !isTracking($0.prefix { $0 != "=" }) }
        guard kept.count < pairs.count else { return url }
        parts.percentEncodedQuery = kept.isEmpty ? nil : kept.joined(separator: "&")
        return parts.string ?? url
    }

    private static func isTracking(_ name: Substring) -> Bool {
        let name = name.lowercased()
        return names.contains(name) || prefixes.contains { name.hasPrefix($0) }
    }
}
