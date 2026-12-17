import SwiftUI
import WebKit
import NexusEqualizerCore

/// Tela principal do iPhone/iPad: o mesmo NEXUS Studio (interface web em src/studio) que o Android
/// abre no StudioActivity. Os arquivos ficam no app em "StudioWeb" (gerados no CI com
/// `NEXUS_NATIVE=true npm run build`) e são servidos pelo esquema próprio nexus-studio://, porque
/// módulos JavaScript não carregam de file://.
/// A ponte é `webkit.messageHandlers.nexus` (veja src/native/bridge.ts): a interface manda o plano
/// nativo e o app aplica no motor de áudio do iOS (AudioIO) as 10 bandas, o ganho e o bypass.
/// O status real do motor volta para a interface por `window.__nexusNativeStatus`.
struct StudioScreen: View {
    @StateObject private var audioIO = AudioIO.shared

    var body: some View {
        Group {
            if StudioWeb.indexURL != nil {
                StudioWebView(audioIO: audioIO)
                    .ignoresSafeArea()
            } else {
                // Build sem a interface web empacotada: cai na tela nativa anterior.
                EqualizerView()
            }
        }
        .background(Color(red: 0.043, green: 0.043, blue: 0.051).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task {
            while !Task.isCancelled {
                audioIO.tick()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }
}

enum StudioWeb {
    static let scheme = "nexus-studio"
    static var root: URL? { Bundle.main.url(forResource: "StudioWeb", withExtension: nil) }
    static var indexURL: URL? {
        guard let root, FileManager.default.fileExists(atPath: root.appendingPathComponent("index.html").path) else { return nil }
        return URL(string: "\(scheme)://app/index.html")
    }
}

struct StudioWebView: UIViewRepresentable {
    let audioIO: AudioIO

    func makeCoordinator() -> Coordinator { Coordinator(audioIO: audioIO) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(StudioSchemeHandler(), forURLScheme: StudioWeb.scheme)
        config.userContentController.add(context.coordinator, name: "nexus")
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = UIColor(red: 0.043, green: 0.043, blue: 0.051, alpha: 1)
        web.scrollView.backgroundColor = web.backgroundColor
        // A interface já usa env(safe-area-inset-*); sem isso o iOS somaria a margem duas vezes.
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.bounces = false
        web.navigationDelegate = context.coordinator
        context.coordinator.web = web
        if let url = StudioWeb.indexURL { web.load(URLRequest(url: url)) }
        context.coordinator.startStatusUpdates()
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.stopStatusUpdates()
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "nexus")
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let audioIO: AudioIO
        weak var web: WKWebView?
        private var timer: Timer?
        private var lastStatus = ""

        init(audioIO: AudioIO) { self.audioIO = audioIO }

        // MARK: plano vindo da interface

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], body["type"] as? String == "plan",
                  let plan = body["plan"] as? [String: Any] else { return }
            apply(plan: plan)
            pushStatus(force: true)
        }

        private func number(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }

        private func apply(plan: [String: Any]) {
            let enabled = (plan["enabled"] as? Bool) ?? true
            let eq = plan["eq"] as? [String: Any]
            let freqs = (eq?["freqs"] as? [Any])?.compactMap(number) ?? []
            let gains = (eq?["gainsDb"] as? [Any])?.compactMap(number) ?? []
            let clamp = { (v: Double) in min(18, max(-18, v)) }
            // A curva vem em 31 pontos (1/3 de oitava). O motor do iOS tem 10 bandas: cada banda recebe
            // o ganho do ponto mais próximo (em oitavas) da sua frequência central.
            if freqs.count == gains.count, !freqs.isEmpty {
                for (index, centre) in StereoEqualizer.defaultFrequencies.enumerated() {
                    var best = 0
                    var bestDistance = Double.infinity
                    for (i, f) in freqs.enumerated() where f > 0 {
                        let d = abs(log2(f / centre))
                        if d < bestDistance { bestDistance = d; best = i }
                    }
                    audioIO.setBandGain(index: index, gainDB: clamp(gains[best]))
                }
            }
            let output = (number(plan["preampDb"]) ?? 0) + (number(plan["inputTrimDb"]) ?? 0) + (number(plan["outputDb"]) ?? 0)
            audioIO.setOutputGain(gainDB: clamp(output))
            audioIO.setBypassed(!enabled)
        }

        // MARK: status real do motor -> interface

        func startStatusUpdates() {
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.pushStatus(force: false) }
        }

        func stopStatusUpdates() { timer?.invalidate(); timer = nil }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { pushStatus(force: true) }

        private func pushStatus(force: Bool) {
            let state: String
            let message: String
            if audioIO.loopback {
                state = "unavailable"
                message = "Saída em loop. Escolha o alto-falante ou fone na saída de áudio."
            } else if audioIO.running && audioIO.hasPeer {
                state = "active"
                message = "Processando o áudio recebido pela extensão (\(audioIO.route))."
            } else {
                state = "idle"
                message = audioIO.hasPeer
                    ? "Extensão conectada, aguardando áudio."
                    : "Aguardando a extensão. No iOS 27, escolha NEXUS EQUALIZER na saída de áudio."
            }
            let payload: [String: Any] = ["platform": "ios", "state": state, "message": message]
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  let json = String(data: data, encoding: .utf8) else { return }
            if !force && json == lastStatus { return }
            lastStatus = json
            guard let quoted = try? JSONSerialization.data(withJSONObject: [json]),
                  let arg = String(data: quoted, encoding: .utf8)?.dropFirst().dropLast() else { return }
            web?.evaluateJavaScript("window.__nexusNativeStatus && window.__nexusNativeStatus(\(arg))")
        }

        // Só a própria interface abre dentro do app; links externos vão para o Safari.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { return decisionHandler(.cancel) }
            if url.scheme == StudioWeb.scheme || url.scheme == "about" { return decisionHandler(.allow) }
            if url.scheme == "https" || url.scheme == "http" { UIApplication.shared.open(url) }
            decisionHandler(.cancel)
        }
    }
}

/// Entrega os arquivos de StudioWeb para nexus-studio://app/...
final class StudioSchemeHandler: NSObject, WKURLSchemeHandler {
    private static let types: [String: String] = [
        "html": "text/html", "js": "text/javascript", "mjs": "text/javascript", "css": "text/css",
        "json": "application/json", "webmanifest": "application/manifest+json", "svg": "image/svg+xml",
        "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "webp": "image/webp", "ico": "image/x-icon",
        "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf", "wasm": "application/wasm",
        "mp3": "audio/mpeg", "wav": "audio/wav", "m4a": "audio/mp4",
    ]

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, let root = StudioWeb.root?.standardizedFileURL else {
            return task.didFailWithError(URLError(.badURL))
        }
        var path = url.path
        if path.isEmpty || path == "/" { path = "/index.html" }
        let file = root.appendingPathComponent(String(path.dropFirst())).standardizedFileURL
        // Nada fora da pasta StudioWeb.
        guard file.path.hasPrefix(root.path + "/"), let data = try? Data(contentsOf: file) else {
            return task.didFailWithError(URLError(.fileDoesNotExist))
        }
        let mime = Self.types[file.pathExtension.lowercased()] ?? "application/octet-stream"
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": mime, "Content-Length": "\(data.count)",
                                                      "Cache-Control": "no-cache"])!
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
