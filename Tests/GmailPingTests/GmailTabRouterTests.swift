import JavaScriptCore
import XCTest
@testable import GmailPingCore

final class GmailTabRouterTests: XCTestCase {
    func testAccountRoutingAcrossBrowserWindows() throws {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail(error?.toString() ?? "Script error") }
        js.evaluateScript(GmailTabRouter.script)
        js.evaluateScript("""
        const a = 'a@example.com', b = 'b+work@example.com'
        const inbox = 'https://mail.google.com/mail/?authuser=b%2Bwork%40example.com#inbox'
        function gmailTab(title, url = 'https://mail.google.com/mail/u/0/#sent') {
            return {url: () => url, name: () => title, title: () => title}
        }
        function windowWith(tab) {
            const tabs = [tab]
            for (const key of ['url', 'title', 'name']) tabs[key] = () => tabs.map(t => t[key]())
            return {tabs, minimized: () => false, miniaturized: () => false}
        }
        let windows
        function Application() {
            return {windows: () => windows, activate() {}, Tab: props => gmailTab('', props.url)}
        }
        function scenario(safari, existing) {
            const first = windowWith(gmailTab('Subject - ' + b + ' - text - ' + a + ' - Gmail'))
            const second = windowWith(existing)
            windows = [first, second]
            run([safari ? 'com.apple.Safari' : 'com.google.Chrome', b, inbox])
            if (first.tabs.length === 2) return first.tabs[1].url() === inbox ? 'new' : 'wrong'
            const selected = safari ? second.currentTab === existing : second.activeTabIndex === 1
            return second.index === 1 && selected ? 'reused' : 'wrong'
        }
        """)
        for safari in ["true", "false"] {
            for (tab, expected) in [
                ("gmailTab('Inbox - B+WORK@example.com - Gmail')", "reused"),
                ("gmailTab('', inbox)", "reused"),
                ("gmailTab('Inbox - a@example.com - Gmail')", "new"),
                ("gmailTab('Gmail')", "new"),
                ("gmailTab('Inbox - b+work@example.com - Gmail', 'https://example.com/mail/')", "new")
            ] {
                XCTAssertEqual(js.evaluateScript("scenario(\(safari), \(tab))")?.toString(), expected)
            }
        }
    }
}
