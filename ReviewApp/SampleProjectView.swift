import SwiftUI
import WebKit

/// The sample uses the host's review interface and a private, device-local catalogue.
struct SampleProjectView: UIViewRepresentable {
    func makeCoordinator() -> SampleResources { SampleResources() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.setURLSchemeHandler(context.coordinator, forURLScheme: SampleResources.scheme)
        config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "saveSample")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: SampleResources.start))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: SampleResources) {
        view.stopLoading()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "saveSample", contentWorld: .page)
    }
}

final class SampleResources: NSObject, WKURLSchemeHandler, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    static let scheme = "sam-sample"
    static let start = URL(string: "sam-sample://library/?view=clips&project=camera-tests")!
    private let storeKey = "samReviewSampleEdits.v1"
    private let titles = ["Camera A - Colour bars", "Camera B - Motion test", "Camera C - Lighting test"]

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        decisionHandler(url?.scheme == Self.scheme && url?.host == Self.start.host ? .allow : .cancel)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard message.frameInfo.isMainFrame, message.frameInfo.request.url?.scheme == Self.scheme,
              message.frameInfo.request.url?.host == Self.start.host,
              let changes = message.body as? [String: Any], JSONSerialization.isValidJSONObject(changes),
              let bytes = try? JSONSerialization.data(withJSONObject: changes), bytes.count <= 1_000_000 else {
            replyHandler(nil, "Unable to save these sample edits.")
            return
        }
        UserDefaults.standard.set(bytes, forKey: storeKey)
        replyHandler(true, nil)
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        do {
            guard let url = task.request.url, url.host == Self.start.host else { throw URLError(.badURL) }
            let type: String
            let bytes: Data
            switch url.path {
            case "/sample-data.js":
                type = "text/javascript"
                bytes = try sampleData()
            case "/sample.js":
                type = "text/javascript"
                bytes = try resource("SampleProject", "js")
            case "/", "":
                type = "text/html"
                let scripts = """
                <script src="/sample-data.js"></script><script src="/sample.js"></script><script src="/app.js"></script>
                """
                bytes = Data(WebApp.html.replacingOccurrences(of: "<script src=\"/app.js\"></script>", with: scripts).utf8)
            default:
                guard let asset = WebApp.assets[url.path] else { throw URLError(.resourceUnavailable) }
                type = asset.contentType
                bytes = Data(asset.body.utf8)
            }
            let policy = "default-src 'none'; script-src 'self'; style-src 'self'; media-src blob:; img-src blob: data:; connect-src 'none'; form-action 'none'; base-uri 'none'"
            guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": type, "Content-Security-Policy": policy, "Cache-Control": "no-store"]) else { throw URLError(.badServerResponse) }
            task.didReceive(response)
            task.didReceive(bytes)
            task.didFinish()
        } catch { task.didFailWithError(error) }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}

    private func resource(_ title: String, _ ext: String) throws -> Data {
        guard let url = Bundle.main.url(forResource: title, withExtension: ext) else { throw URLError(.fileDoesNotExist) }
        return try Data(contentsOf: url)
    }

    private func sampleData() throws -> Data {
        let media = try titles.enumerated().map { index, title -> [String: Any] in
            let movie = try resource(title, "mp4")
            return ["id": "cam-\(index + 1)", "title": title, "bytes": movie.count,
                    "movie": movie.base64EncodedString(), "poster": try resource(title, "jpg").base64EncodedString()]
        }
        let bytes = UserDefaults.standard.data(forKey: storeKey)
        let edits = bytes.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        var script = Data("window.sampleProjectData = ".utf8)
        script.append(try JSONSerialization.data(withJSONObject: ["media": media, "edits": edits]))
        return script
    }
}
