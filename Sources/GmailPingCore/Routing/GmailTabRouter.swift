import AppKit
import Foundation

enum GmailTabRouter {
    private static let routingLock = NSLock()
    private static let chromiumBrowsers: Set<String> = [
        "com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser",
        "com.vivaldi.Vivaldi", "org.chromium.Chromium"
    ]

    static func open(_ url: URL, for email: String) -> Bool {
        routingLock.lock()
        defer { routingLock.unlock() }
        guard let application = NSWorkspace.shared.urlForApplication(toOpen: url),
              let id = Bundle(url: application)?.bundleIdentifier,
              id == "com.apple.Safari" || chromiumBrowsers.contains(id),
              !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty
        else { return false }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-l", "JavaScript", "-e", script, id, email, url.absoluteString]
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    // JXA reads browser tab metadata without executing JavaScript inside Gmail.
    static let script = #"""
    function matchesAccount(url, title, email) {
        const page = /^https:\/\/mail\.google\.com\/mail\/(?:u\/([^/?#]+)\/?)?(?:\?([^#]*))?(?:#.*)?$/i.exec(url)
        if (!page) return false
        const target = email.toLowerCase()
        // Gmail normally redirects authuser to a browser-local numeric slot.
        // Its title ends with " - account@example.com - Gmail" (or a Workspace brand).
        const parts = (title || '').split(' - ')
        const owner = parts[parts.length - 2] || ''
        if (/^[^\s@]+@[^\s@]+$/.test(owner)) return owner.toLowerCase() === target

        const query = /(?:^|&)authuser=([^&]+)/.exec(page[2] || '')
        try {
            return [page[1], query && query[1]].some(value =>
                value && decodeURIComponent(value).toLowerCase() === target)
        } catch (_) { return false }
    }

    function run(args) {
        const [id, email, inbox] = args
        const browser = Application(id)
        const safari = id === 'com.apple.Safari'
        const windows = browser.windows()
        if (!windows.length) throw Error('No browser window')

        for (const win of windows) {
            const tabs = win.tabs
            const urls = tabs.url()
            if (!urls.some(url => /^https:\/\/mail\.google\.com\/mail\//i.test(url))) continue
            const titles = safari ? tabs.name() : tabs.title()
            for (let i = 0; i < urls.length; i++) {
                if (!matchesAccount(urls[i], titles[i], email)) continue
                const tab = tabs[i]
                if (!matchesAccount(tab.url(), safari ? tab.name() : tab.title(), email)) continue
                if (safari) win.currentTab = tab
                else win.activeTabIndex = i + 1
                if (safari && win.miniaturized()) win.miniaturized = false
                if (!safari && win.minimized()) win.minimized = false
                win.index = 1
                browser.activate()
                return
            }
        }
        const front = windows[0]
        const tab = browser.Tab({url: inbox})
        front.tabs.push(tab)
        // Once created, a focus failure must not trigger a second URL open.
        try {
            if (safari) front.currentTab = front.tabs[front.tabs.length - 1]
            else front.activeTabIndex = front.tabs.length
            if (safari && front.miniaturized()) front.miniaturized = false
            if (!safari && front.minimized()) front.minimized = false
            browser.activate()
        } catch (_) {}
    }
    """#
}
