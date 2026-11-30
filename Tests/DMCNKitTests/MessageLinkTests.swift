import Foundation
import Testing

@testable import DMCNKit

@Suite struct MessageLinkTests {
    private func link(_ text: String) -> MessageLink? {
        URL(string: text).flatMap(MessageLink.init)
    }

    @Test func aWebLinkIsOfferedWithTheSiteItReallyGoesTo() throws {
        let plain = try #require(link("https://Sample.Example/garden?x=1#top"))
        #expect(
            plain
                == .web(url: try #require(URL(string: "https://Sample.Example/garden?x=1#top")), host: "sample.example")
        )
        #expect(plain.address == "https://Sample.Example/garden?x=1#top")
        guard case .web(_, let host) = try #require(link("http://sample.example:8080/")) else {
            Issue.record("not a web link")
            return
        }
        #expect(host == "sample.example")
    }

    /// What sits before an `@` is a user name, not the site: the classic way to dress one
    /// address up as another.
    @Test func aNameBeforeTheAtSignIsNotTheSite() throws {
        guard case .web(_, let host) = try #require(link("https://bank.example@evil.example/login")) else {
            Issue.record("not a web link")
            return
        }
        #expect(host == "evil.example")
    }

    @Test func anAddressToWriteToIsOfferedAsOne() {
        #expect(link("mailto:ada@sample.example") == .mail(address: "ada@sample.example"))
        #expect(link("MAILTO:ada@sample.example?subject=Hello") == .mail(address: "ada@sample.example"))
        #expect(link("mailto:ada%2Btag@sample.example") == .mail(address: "ada+tag@sample.example"))
        #expect(link("mailto:ada@sample.example")?.address == "ada@sample.example")
    }

    @Test func anAddressThatIsNotOneIsRefused() {
        for text in [
            "mailto:", "mailto:?subject=x", "mailto:ada", "mailto:@sample.example", "mailto:ada@",
            "mailto:a@b.example,c@d.example", "mailto:a%20b@sample.example", "mailto:a@b@c.example",
        ] {
            #expect(link(text) == nil, "\(text)")
        }
    }

    /// Mail doesn't get to run script, read files or start another app.
    @Test func everythingElseIsRefused() {
        for text in [
            "javascript:alert(1)", "data:text/html,hi", "file:///etc/passwd", "tel:+15551234567", "sms:+15551234567",
            "ftp://sample.example/file", "itms-apps://apps.apple.com/app/id1", "someapp://open", "about:blank",
            "https:///nohost", "garden", "/relative/path", "//sample.example/protocol-relative",
        ] {
            #expect(link(text) == nil, "\(text)")
        }
    }
}
