// Runs entirely offscreen. Use "swift Scripts/mockups.swift" from the repository root.
import AppKit
import WebKit

@MainActor
final class Mockups: NSObject, WKNavigationDelegate {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("docs")
    let view: WKWebView
    private var loaded: CheckedContinuation<Void, Error>?

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let errors = """
            window.errors = [];
            addEventListener('error', e => errors.push(e.message || e.target.src || 'Resource failed'), true);
            addEventListener('unhandledrejection', e => errors.push(String(e.reason)));
            """
        config.userContentController.addUserScript(WKUserScript(source: errors, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1080, height: 716), configuration: config)
        super.init()
        view.navigationDelegate = self
        view.appearance = NSAppearance(named: .aqua)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded?.resume()
        loaded = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loaded?.resume(throwing: error)
        loaded = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFail: navigation, withError: error)
    }

    func open(_ scene: String, capture: Bool = true) async throws {
        var url = root.appendingPathComponent("mockups/index.html")
        url.append(queryItems: [URLQueryItem(name: "view", value: scene)])
        if capture { url.append(queryItems: [URLQueryItem(name: "capture", value: "1")]) }
        try await load(url)
        try await check("document.querySelector('#sidebar').children.length || !document.querySelector('#session').hidden")
    }

    func load(_ url: URL) async throws {
        try await withCheckedThrowingContinuation { continuation in
            loaded = continuation
            view.loadFileURL(url, allowingReadAccessTo: root)
        }
        try await Task.sleep(for: .milliseconds(480))
    }

    func check(_ predicate: String) async throws {
        let result = try await view.evaluateJavaScript("errors.length ? errors.join(' / ') : Boolean(\(predicate))")
        guard result as? Bool == true else {
            throw NSError(domain: "Mockups", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed \(predicate) — \(String(describing: result))"])
        }
    }

    func render(_ scene: String, as name: String) async throws {
        try await open(scene == "current-clipboard" ? "one-way" : scene)
        try await check("""
            [...document.images].every(i => i.complete && i.naturalWidth > 0) &&
            (session.hidden || (getComputedStyle(bar).opacity === '1' && bar.clientHeight === 32)) &&
            (!sheet.open || sheet.scrollHeight <= sheet.clientHeight + 1)
            """)
        let config = WKSnapshotConfiguration()
        // Put the bar and the relevant sheet at a legible scale in side-by-side reviews.
        if scene.hasPrefix("sharing") || scene == "current-clipboard" || (scene.hasPrefix("saved-") && scene != "saved-connect") {
            let height = scene == "current-clipboard" ? 606 : 508
            config.rect = CGRect(x: 185, y: 54, width: 630, height: height)
            try await check("""
                [bar, sheet.open ? sheet : pop].every(item => {
                    const rect = item.getBoundingClientRect();
                    return rect.left >= 185 && rect.right <= 815 && rect.top >= 54 && rect.bottom <= \(54 + height);
                }) && (sheet.open || pop.scrollHeight <= pop.clientHeight + 1)
                """)
        }
        config.snapshotWidth = NSNumber(value: config.rect.isEmpty ? view.frame.width : config.rect.width)
        try await save(config, as: name)
    }

    func save(_ config: WKSnapshotConfiguration, as name: String) async throws {
        let image = try await view.takeSnapshot(configuration: config)
        guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        else { throw CocoaError(.fileWriteUnknown) }
        let out = root.appendingPathComponent("mockups/\(name).png")
        try png.write(to: out)
        print("\(name).png, \(png.count) bytes")
    }

    func renderReview(_ directory: String, scenes: [(String, String)]) async throws {
        let original = view.frame.size
        defer { view.frame.size = original }
        view.frame.size = CGSize(width: 1320, height: 1020)
        try await load(root.appendingPathComponent("mockups/\(directory)/compare.html"))
        for (key, name) in scenes {
            _ = try await view.evaluateJavaScript("document.querySelector('nav a[href=\"#\(key)\"]').click()")
            try await Task.sleep(for: .milliseconds(350))
            try await check("""
                document.querySelector('#proposal').href.endsWith('view=\(key)') &&
                [...document.images].every(image => image.complete && image.naturalWidth > 0)
                """)
            let rect = try await view.evaluateJavaScript("JSON.parse(JSON.stringify(document.querySelector('section').getBoundingClientRect()))")
            guard let box = rect as? [String: CGFloat], let top = box["top"], let height = box["height"] else {
                throw CocoaError(.coderReadCorrupt)
            }
            let config = WKSnapshotConfiguration()
            config.rect = CGRect(x: 28, y: top - 20, width: view.frame.width - 56, height: height + 40).integral
            config.snapshotWidth = NSNumber(value: config.rect.width * (directory == "access" ? 0.9 : 0.625))
            try await save(config, as: "\(directory)/\(name)")
        }
    }

    func renderSharingDemo() async throws {
        try await open("sharing-copy", capture: false)
        // Offscreen WebKit can suspend the bar's reveal transition.
        _ = try await view.evaluateJavaScript("bar.style.transition = 'none'")
        try await check("""
            !sheet.open && !pop.hidden && getComputedStyle(bar).opacity === '1' &&
            $('#hostSample').textContent === $('#macSample').textContent &&
            $('#simulator').getBoundingClientRect().bottom <= innerHeight &&
            document.documentElement.scrollWidth <= innerWidth
            """)
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = NSNumber(value: view.frame.width * 0.625)
        try await save(config, as: "sharing/demo")
    }

    func test(_ name: String) async throws {
        let tests = root.deletingLastPathComponent().appendingPathComponent("Tests/Mockups")
        let script = try ["Browser", name].map { file in
            try String(contentsOf: tests.appendingPathComponent("\(file).js"), encoding: .utf8)
        }.joined(separator: "\n")
        _ = try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        try await check("errors.length === 0")
        print("\(name) passed")
    }

    func checkLinks() async throws {
        let base = root.appendingPathComponent("mockups")
        try await load(base.appendingPathComponent("session-controls/index.html"))
        try await check("!session.hidden && command('sharpen') && !document.querySelector('[data-action=benchmark]')")
        view.frame.size = CGSize(width: 505, height: 540)
        try await Task.sleep(for: .milliseconds(250))
        try await check("session.classList.contains('compact') && bar.clientWidth === 164")
        try await test("Compact")
        try await load(base.appendingPathComponent("sharing/index.html"))
        try await test("CompactSharing")
        view.frame.size = CGSize(width: 1080, height: 716)
        try await load(base.appendingPathComponent("debug.html"))
        try await check("!metrics.hidden && document.querySelector('[data-action=benchmark]')")
        view.appearance = NSAppearance(named: .darkAqua)
        try await open("sharing-inbox", capture: false)
        try await check("!pop.hidden && getComputedStyle(pop).color !== 'rgb(32, 33, 36)' && pop.scrollWidth <= pop.clientWidth")
        try await load(base.appendingPathComponent("hosting/index.html"))
        try await check("hostVisible() && getComputedStyle(content).color !== 'rgb(32, 33, 36)'")
        try await open("pin", capture: false)
        try await check("sheet.open && !$('#sheet').innerText.includes('4826') && $('#simulator').innerText.includes('4826')")
        try await check("$('#simulator').getBoundingClientRect().bottom <= innerHeight")
        try await load(base.appendingPathComponent("access/index.html"))
        try await check("sheet.open && $('.device-options') && $('#connections',sheet).checked && sheet.scrollHeight <= sheet.clientHeight + 1")
        try await open("saved-client", capture: false)
        try await check("!pop.hidden && !sheet.open && $('#simulator').getBoundingClientRect().bottom <= innerHeight")
        view.appearance = NSAppearance(named: .aqua)
        try await load(base.appendingPathComponent("compare.html"))
        try await test("Comparison")
        try await load(base.appendingPathComponent("sharing/compare.html"))
        try await test("Comparison")
        try await load(base.appendingPathComponent("access/compare.html"))
        try await test("Comparison")
    }

    func run() async throws {
        let scenes = [("computers","01-hosts"), ("desktop","02-desktop"),
                      ("stats","03-statistics"), ("debug","04-debug-statistics"),
                      ("hosting","05-hosting"), ("pin","06-pairing"), ("access","07-access"),
                      ("live","08-connected"), ("incoming","09-file"), ("lost","10-network"),
                      ("proposed","11-proposed"), ("one-way","12-clipboard"),
                      ("current-setup","13-current-setup"), ("any-ip","14-any-ip"),
                      ("restricted-ip","15-restricted-ip"), ("any-pin","16-any-pin"),
                      ("current-clipboard","17-current-clipboard"), ("sharing","18-sharing"),
                      ("sharing-live","19-sharing-live"), ("sharing-copy","20-copy-text"),
                      ("sharing-receive","21-receive-file"), ("sharing-progress","22-transfer"),
                      ("sharing-collision","23-file-conflict"), ("sharing-send","24-send-text"),
                      ("sharing-file","25-send-file"), ("sharing-inbox","26-incoming"),
                      ("auto-access","27-host-sharing"), ("auto-live","28-host-live"),
                      ("device-pin","29-device-pairing"), ("device-settings","30-device-settings"),
                      ("device-upgrade","31-device-review"), ("device-ready","32-device-ready"),
                      ("device-blocked","33-device-blocked"), ("saved-connect","34-saved-connect"),
                      ("saved-client","35-saved-client"), ("saved-limited","36-saved-limited"),
                      ("saved-ended","37-saved-ended"), ("current-devices","38-current-devices")]
        let selected = CommandLine.arguments.dropFirst()
        if selected.isEmpty || selected.contains("check") {
            try await open("computers", capture: false)
            try await test("Client")
        }
        if selected.isEmpty || selected.contains("check") || selected.contains("hosting-check") {
            try await open("hosting", capture: false)
            try await test("Hosting")
        }
        if selected.isEmpty || selected.contains("check") || selected.contains("device-check") {
            try await open("device-setup", capture: false)
            try await test("DeviceAccess")
        }
        if selected.isEmpty || selected.contains("check") || selected.contains("saved-check") {
            try await open("saved-connect", capture: false)
            try await test("SavedClient")
        }
        if selected.isEmpty || selected.contains("check") || selected.contains("file-check") {
            try await open("sharing", capture: false)
            try await test("AutomaticFiles")
        }
        if selected.isEmpty || selected.contains("check") || selected.contains("sharing-check") {
            try await open("sharing", capture: false)
            try await test("Sharing")
        }
        for (scene, name) in scenes where selected.isEmpty || selected.contains(scene) {
            try await render(scene, as: name)
        }
        if selected.isEmpty || selected.contains("check") || selected.contains("links") {
            try await checkLinks()
        }
        if selected.isEmpty || selected.contains("sharing-review") {
            try await renderReview("sharing", scenes: [("sharing", "client"), ("sharing-live", "directions"),
                ("sharing-copy", "automatic"), ("sharing-collision", "transfers"),
                ("auto-access", "approval"), ("any-ip", "host")])
        }
        if selected.isEmpty || selected.contains("access-review") {
            try await renderReview("access", scenes: [("device-settings", "devices"),
                ("device-pin", "pairing"), ("saved-client", "client")])
        }
        if selected.isEmpty || selected.contains("sharing-demo") {
            try await renderSharingDemo()
        }
    }
}
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
Task { @MainActor in
    do {
        try await Mockups().run()
        exit(0)
    } catch {
        print(error.localizedDescription, error)
        exit(1)
    }
}
app.run()
