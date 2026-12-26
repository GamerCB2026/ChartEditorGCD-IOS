import UIKit
import WebKit

final class WebViewController: UIViewController, WKUIDelegate, WKNavigationDelegate {
    private var webView: WKWebView!
    private let bridge = GCDBridge()
    private let scheme = AssetSchemeHandler()
    private var popups: [(container: UIView, webView: WKWebView)] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.allowsAirPlayForMediaPlayback = true
        cfg.allowsPictureInPictureMediaPlayback = false
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = true
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        cfg.setURLSchemeHandler(scheme, forURLScheme: "gcd")
        cfg.userContentController.addUserScript(GCDBridge.userScript)
        cfg.userContentController.add(bridge, name: "gcd")

        let wv = WKWebView(frame: .zero, configuration: cfg)
        configureWebView(wv)
        view.addSubview(wv)
        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: view.topAnchor),
            wv.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            wv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        bridge.webView = wv
        bridge.hostController = self
        webView = wv

        if let url = URL(string: "gcd://app/index.html") {
            webView.load(URLRequest(url: url))
        }
    }

    private func configureWebView(_ wv: WKWebView) {
        wv.translatesAutoresizingMaskIntoConstraints = false
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.isOpaque = false
        wv.backgroundColor = .black
        wv.scrollView.backgroundColor = .black
        wv.scrollView.bounces = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.allowsBackForwardNavigationGestures = false
        if #available(iOS 16.4, *) { wv.isInspectable = false }
    }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }

    // MARK: - Popups internos (Test Song) con muteo automático de música de fondo

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url,
           let s = url.scheme?.lowercased(), ["http", "https"].contains(s) {
            UIApplication.shared.open(url)
            return nil
        }

        // Mantener el mismo WKWebViewConfiguration para que window.opener y postMessage funcionen.
        let container = UIView(frame: .zero)
        container.translatesAutoresizingMaskIntoConstraints = false
        container.backgroundColor = .black

        let child = WKWebView(frame: .zero, configuration: configuration)
        configureWebView(child)
        container.addSubview(child)

        // Botón cerrar (✕) arriba a la izquierda (Test Song reserva 50px en html.gcd-apk)
        let closeBtn = UIButton(type: .system)
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        closeBtn.setTitle("✕", for: .normal)
        closeBtn.setTitleColor(.white, for: .normal)
        closeBtn.titleLabel?.font = .systemFont(ofSize: 18, weight: .bold)
        closeBtn.backgroundColor = UIColor(white: 0.08, alpha: 0.78)
        closeBtn.layer.cornerRadius = 18
        closeBtn.layer.borderWidth = 1.2
        closeBtn.layer.borderColor = UIColor(white: 1.0, alpha: 0.28).cgColor
        closeBtn.accessibilityLabel = "Cerrar Test Song"
        closeBtn.addTarget(self, action: #selector(closeTopPopup), for: .touchUpInside)
        container.addSubview(closeBtn)

        view.addSubview(container)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: view.topAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            child.topAnchor.constraint(equalTo: container.topAnchor),
            child.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            child.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            closeBtn.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 8),
            closeBtn.leadingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.leadingAnchor, constant: 8),
            closeBtn.widthAnchor.constraint(equalToConstant: 36),
            closeBtn.heightAnchor.constraint(equalToConstant: 36)
        ])

        popups.append((container, child))
        self.webView.evaluateJavaScript("window.GCDTestSongFondo&&window.GCDTestSongFondo.entrar()", completionHandler: nil)
        return child
    }

    func webViewDidClose(_ webView: WKWebView) {
        closePopup(webView)
    }

    @objc private func closeTopPopup() {
        guard let last = popups.last else { return }
        closePopup(last.webView)
    }

    private func closePopup(_ target: WKWebView) {
        guard let idx = popups.firstIndex(where: { $0.webView === target }) else { return }
        let entry = popups.remove(at: idx)
        entry.webView.stopLoading()
        entry.webView.loadHTMLString("", baseURL: nil)
        entry.webView.navigationDelegate = nil
        entry.webView.uiDelegate = nil
        entry.container.removeFromSuperview()
        if popups.isEmpty {
            webView.evaluateJavaScript("window.GCDTestSongFondo&&window.GCDTestSongFondo.salir()", completionHandler: nil)
        }
    }

    // MARK: - Navegación y enlaces externos

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow); return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "gcd" || scheme == "about" || scheme == "blob" || scheme == "data" {
            decisionHandler(.allow); return
        }
        if scheme == "http" || scheme == "https" {
            UIApplication.shared.open(url)
            decisionHandler(.cancel); return
        }
        decisionHandler(.allow)
    }

    // MARK: - Recuperación ante cierre de WebContent por poca memoria (iPhone 8 Plus)

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView !== self.webView {
            closePopup(webView)
            bridge.showToast("Test Song se cerró por poca memoria")
            return
        }
        if let url = URL(string: "gcd://app/index.html") {
            self.webView.load(URLRequest(url: url))
        }
    }

    // MARK: - Diálogos JS (alert / confirm / prompt)

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        guard let presenter = topPresenter() else { completionHandler(); return }
        let alert = UIAlertController(title: "Slice GCD", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        presenter.present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        guard let presenter = topPresenter() else { completionHandler(false); return }
        let alert = UIAlertController(title: "Slice GCD", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancelar", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "Aceptar", style: .default) { _ in completionHandler(true) })
        presenter.present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        guard let presenter = topPresenter() else { completionHandler(nil); return }
        let alert = UIAlertController(title: "Slice GCD", message: prompt, preferredStyle: .alert)
        alert.addTextField { tf in tf.text = defaultText }
        alert.addAction(UIAlertAction(title: "Cancelar", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "Aceptar", style: .default) { _ in
            completionHandler(alert.textFields?.first?.text)
        })
        presenter.present(alert, animated: true)
    }

    private func topPresenter() -> UIViewController? {
        var vc: UIViewController? = self
        while let presented = vc?.presentedViewController {
            vc = presented
        }
        return vc
    }
}
