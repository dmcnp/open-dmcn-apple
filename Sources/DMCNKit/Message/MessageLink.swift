import Foundation

/// Where a link in a message goes, once it has been decided that it may go anywhere.
///
/// A message is someone else's HTML, so a link in it says nothing true about itself: the words
/// shown can name one site and the address another. So a link is never followed where it is
/// tapped. It is read here, and the person is shown the address itself before anything opens.
/// Only two kinds get that far. Everything else (scripts, files, phone numbers, another app's own
/// scheme) is refused: mail doesn't get to start other apps.
public enum MessageLink: Sendable, Equatable {
    /// A web page. `host` is the name of the site as the system will resolve it, which for a
    /// name outside ASCII is its `xn--` form: the form a look-alike name can't hide in.
    case web(url: URL, host: String)
    /// An address to write to.
    case mail(address: String)

    public init?(_ url: URL) {
        switch url.scheme?.lowercased() {
        case "http", "https":
            // The host, and not what sits before an `@`: `https://bank.example@evil.example/`
            // goes to evil.example.
            guard let host = url.host(percentEncoded: true)?.lowercased(), !host.isEmpty else { return nil }
            self = .web(url: url, host: host)
        case "mailto":
            let text = url.absoluteString.dropFirst("mailto:".count)
            let address = String(text.prefix { $0 != "?" }).removingPercentEncoding ?? ""
            // One address, and one that looks like one. A list, or anything odd, isn't offered.
            let parts = address.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }),
                !address.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "," })
            else { return nil }
            self = .mail(address: address)
        default:
            return nil
        }
    }

    /// The address in full, to show and to copy.
    public var address: String {
        switch self {
        case .web(let url, _): url.absoluteString
        case .mail(let address): address
        }
    }
}
