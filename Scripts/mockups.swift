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
        try await withCheckedThrowingContinuation { continuation in
            loaded = continuation
            view.loadFileURL(url, allowingReadAccessTo: root)
        }
        try await Task.sleep(for: .milliseconds(scene == "discover" ? 950 : 480))
        try await check("document.querySelector('#sidebar').children.length || !document.querySelector('#session').hidden")
    }

    func check(_ predicate: String) async throws {
        let result = try await view.evaluateJavaScript("errors.length ? errors.join(' / ') : Boolean(\(predicate))")
        guard result as? Bool == true else {
            throw NSError(domain: "Mockups", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed \(predicate) — \(String(describing: result))"])
        }
    }

    func render(_ scene: String, as name: String) async throws {
        try await open(scene)
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = NSNumber(value: view.frame.width)
        let image = try await view.takeSnapshot(configuration: config)
        guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        else { throw CocoaError(.fileWriteUnknown) }
        let out = root.appendingPathComponent("mockups/\(name).png")
        try png.write(to: out)
        print("\(scene) → \(name).png, \(png.count) bytes")
    }

    func test(_ name: String) async throws {
        let file = root.deletingLastPathComponent().appendingPathComponent("Tests/Mockups/\(name).js")
        let script = try String(contentsOf: file, encoding: .utf8)
        _ = try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        try await check("errors.length === 0")
        print("\(name) passed")
    }

    func run() async throws {
        let scenes = [("computers","01-hosts"), ("desktop","02-desktop"),
                      ("stats","03-statistics"), ("debug","04-debug-statistics")]
        let selected = CommandLine.arguments.dropFirst()
        if selected.isEmpty || selected.contains("check") {
            try await open("computers", capture: false)
            try await test("Client")
        }
        for (scene, name) in scenes where selected.isEmpty || selected.contains(scene) {
            try await render(scene, as: name)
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
