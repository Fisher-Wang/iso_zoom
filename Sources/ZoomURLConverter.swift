import Foundation

/// Converts standard Zoom invite links, personal room links, or raw meeting IDs
/// into Zoom Web Client URLs so they open cleanly inside the isolated Chrome
/// instance without triggering the native macOS zoommtg:// desktop client.
enum ZoomURLConverter {
    static let homeURL = "https://app.zoom.us/wc/home"

    /// Returns a Zoom Web Client URL if the input looks like a Zoom link or meeting ID,
    /// or passes through non-Zoom http(s) URLs directly (useful for testing/other web meetings).
    static func toWebClientURL(_ rawInput: String) -> String? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Raw meeting ID (e.g. "812 3456 7890" or "812-3456-7890" or "81234567890")
        let digitsOnly = trimmed.replacingOccurrences(of: #"[\s\-]"#, with: "", options: .regularExpression)
        if digitsOnly.range(of: #"^\d{9,13}$"#, options: .regularExpression) != nil {
            return "https://app.zoom.us/wc/\(digitsOnly)/join"
        }

        // 2. Extract first URL if the user pasted a whole Zoom invitation paragraph
        let candidateURLString: String
        if let extracted = extractFirstURL(from: trimmed) {
            candidateURLString = extracted
        } else if trimmed.lowercased().hasPrefix("zoom.us/") || trimmed.lowercased().contains(".zoom.us/") {
            candidateURLString = "https://\(trimmed)"
        } else {
            return nil
        }

        guard var components = URLComponents(string: candidateURLString),
              let host = components.host?.lowercased() else {
            return nil
        }

        // Handle zoommtg://zoom.us/join?confno=123456789&pwd=xxx
        if components.scheme?.lowercased() == "zoommtg" {
            let items = components.queryItems ?? []
            if let confno = items.first(where: { $0.name == "confno" })?.value, !confno.isEmpty {
                var out = URLComponents()
                out.scheme = "https"
                out.host = "app.zoom.us"
                out.path = "/wc/\(confno)/join"
                let filtered = items.filter { $0.name != "confno" && $0.name != "action" }
                if !filtered.isEmpty {
                    out.queryItems = filtered
                }
                return out.string
            }
        }

        // Handle standard Zoom domains: zoom.us, us06web.zoom.us, company.zoom.us, zoom.com.cn, etc.
        let isZoomHost = host == "zoom.us" || host.hasSuffix(".zoom.us") ||
                         host == "zoom.com" || host.hasSuffix(".zoom.com") ||
                         host == "zoom.com.cn" || host.hasSuffix(".zoom.com.cn")

        guard isZoomHost else {
            // Allow arbitrary http(s) URLs (e.g. Google Meet, Teams web, test audio page)
            if components.scheme == "http" || components.scheme == "https" {
                return candidateURLString
            }
            return nil
        }

        let path = components.path

        // Already a Zoom Web Client URL (/wc/...)
        if path.hasPrefix("/wc/") {
            return candidateURLString
        }

        // Convert /j/<meetingId> or /s/<meetingId> or /w/<webinarId> -> /wc/<id>/join
        let regex = try? NSRegularExpression(pattern: #"^/(?:j|s|w)/(\d{9,13})(?:/.*)?$"#)
        let nsPath = path as NSString
        if let match = regex?.firstMatch(in: path, range: NSRange(location: 0, length: nsPath.length)),
           match.numberOfRanges >= 2 {
            let meetingID = nsPath.substring(with: match.range(at: 1))
            components.scheme = "https"
            // Preserve corporate vanity host (e.g., acme.zoom.us) for SSO compatibility;
            // use app.zoom.us for generic zoom.us / usXXweb.zoom.us hosts.
            if host == "zoom.us" || host.range(of: #"^us\d+web\.zoom\.us$"#, options: .regularExpression) != nil {
                components.host = "app.zoom.us"
            }
            components.path = "/wc/\(meetingID)/join"
            return components.string
        }

        // Preserve any other Zoom URL (e.g. /my/personalroom) as-is over HTTPS
        components.scheme = "https"
        return components.string
    }

    /// Checks whether a string from the clipboard looks like a Zoom link or meeting ID.
    static func looksLikeZoomInvite(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count < 2000 else { return false }
        let lower = trimmed.lowercased()
        if lower.contains("zoom.us/") || lower.contains("zoom.com/") || lower.contains("zoommtg://") {
            return true
        }
        let digitsOnly = trimmed.replacingOccurrences(of: #"[\s\-]"#, with: "", options: .regularExpression)
        return digitsOnly.range(of: #"^\d{9,11}$"#, options: .regularExpression) != nil
    }

    private static func extractFirstURL(from text: String) -> String? {
        let pattern = #"(?:https?|zoommtg)://[^\s<>\"'\)\]]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
            return nil
        }
        let nsText = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: nsText.length)) else {
            return nil
        }
        return nsText.substring(with: match.range)
    }
}
