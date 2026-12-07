import UIKit
import WebKit
import UniformTypeIdentifiers

// MARK: - WKWebView subclass: hardware keyboard support

/// WKWebView khusus yang selalu bisa menjadi first responder dan meneruskan
/// semua event tombol fisik (Bluetooth keyboard) ke WebKit tanpa tertahan.
final class CraftWebView: WKWebView {
    override var canBecomeFirstResponder: Bool { return true }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesBegan(presses, with: event)
    }

    override func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesChanged(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesCancelled(presses, with: event)
    }
}

final class CraftWebViewController: UIViewController, WKScriptMessageHandler, WKUIDelegate, WKNavigationDelegate, UIGestureRecognizerDelegate, UIDocumentPickerDelegate {
    private var webView: CraftWebView!
    private var server: LocalAssetServer?
    private var currentPort: UInt16?
    private var urlObservation: NSKeyValueObservation?

    private var didInitialLoad = false
    private var connectRetryCount = 0

    // Import file: completion dari runOpenPanel ditahan sampai picker selesai atau dibatalkan
    private var openPanelCompletion: (([URL]?) -> Void)?

    // Tipe file yang bisa dipilih dari Files / iCloud Drive / Photos
    private static let importContentTypes: [UTType] = [.item, .image, .svg, .json, .data]

    // Roda mouse / trackpad -> zoom kanvas (hanya gulir tidak langsung, tanpa sentuhan jari)
    private lazy var mouseScrollPan: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleMouseScroll(_:)))
        pan.allowedScrollTypesMask = [.continuous, .discrete]
        pan.maximumNumberOfTouches = 0
        pan.cancelsTouchesInView = false
        pan.delegate = self
        return pan
    }()

    private enum Keys {
        static let lastPort = "craft.lastPort"
        static let lastRelativeURL = "craft.lastRelativeURL"
    }

    override var prefersStatusBarHidden: Bool {
        return true
    }

    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        return [.all]
    }

    override var canBecomeFirstResponder: Bool { return true }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1.0)
        setupWebView()
        setupObservers()

        // Load HANYA satu kali di sini (bukan di viewWillAppear / didBecomeActive)
        if !didInitialLoad {
            didInitialLoad = true
            startLocalServerAndLoad()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        focusWebViewForKeyboard()
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        // Pastikan webView menerima tombol fisik walau fokus sempat hilang
        if !webView.isFirstResponder { _ = webView.becomeFirstResponder() }
        super.pressesBegan(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesEnded(presses, with: event)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Setup

    private func setupWebView() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.preferredContentMode = .desktop
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let contentController = WKUserContentController()
        contentController.add(self, name: "craftSaveFile")

        let bridgeScript = WKUserScript(
            source: Self.injectedDesktopBridgeJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        contentController.addUserScript(bridgeScript)

        // Auto-focus <canvas> untuk keyboard eksternal
        let focusScript = WKUserScript(
            source: Self.keyboardFocusJS,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        contentController.addUserScript(focusScript)

        // Import file: polyfill window.showOpenFilePicker -> <input type="file"> (dialog Files iPad)
        let openPickerScript = WKUserScript(
            source: Self.openFilePickerPolyfillJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        contentController.addUserScript(openPickerScript)

        // Input: jembatan roda mouse -> zoom, dan jembatan stylus (pen) -> MouseEvent
        let inputBridgeScript = WKUserScript(
            source: Self.wheelAndPenBridgeJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        contentController.addUserScript(inputBridgeScript)

        // Stylus: tidak memicu seleksi teks / kaca pembesar iPadOS
        let stylusCSSScript = WKUserScript(
            source: Self.stylusCSSJS,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        contentController.addUserScript(stylusCSSScript)

        config.userContentController = contentController

        // Penyimpanan PERSISTEN (IndexedDB, localStorage, OPFS, cache). Jangan pernah .nonPersistent()
        config.websiteDataStore = WKWebsiteDataStore.default()

        webView = CraftWebView(frame: view.bounds, configuration: config)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = view.backgroundColor
        webView.scrollView.backgroundColor = view.backgroundColor
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = false
        webView.scrollView.alwaysBounceVertical = false
        webView.scrollView.alwaysBounceHorizontal = false
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.pinchGestureRecognizer?.isEnabled = false
        // Stylus: goresan awal tidak ditunda sistem
        webView.scrollView.delaysContentTouches = false

        // Cegah halaman keluar tidak sengaja karena geser swipe back/forward
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false

        // Present as Desktop macOS Safari so eframe/egui uses full desktop layout & shortcuts
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_5) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"

        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        // Setiap sentuhan -> pastikan webView jadi first responder (tanpa mengganggu touch ke canvas)
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleAnyTouch))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        webView.addGestureRecognizer(tap)

        // Roda mouse / trackpad -> zoom
        webView.addGestureRecognizer(mouseScrollPan)

        // Simpan rute aktif terakhir setiap kali URL berubah (termasuk perubahan #hash)
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] _, _ in
            self?.saveLastRoute()
        }
    }

    private func setupObservers() {
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(appDidBecomeActive),
                       name: UIApplication.didBecomeActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(appWillResignActive),
                       name: UIApplication.willResignActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(appDidEnterBackground),
                       name: UIApplication.didEnterBackgroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(appDidReceiveMemoryWarning),
                       name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    // MARK: - Keyboard focus helpers

    @objc private func handleAnyTouch() {
        focusWebViewForKeyboard()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        return true
    }

    private func focusWebViewForKeyboard() {
        guard let webView = webView else { return }
        DispatchQueue.main.async {
            if webView.window != nil && !webView.isFirstResponder {
                _ = webView.becomeFirstResponder()
            }
        }
    }

    private func focusCanvasViaJS() {
        let js = "if (window.__craftFocusCanvas) { window.__craftFocusCanvas(); }"
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - App state

    @objc private func appDidBecomeActive() {
        // JANGAN memanggil load() di sini. Hanya pulihkan bila halaman memang kosong.
        if webView.url == nil && !webView.isLoading && didInitialLoad {
            startLocalServerAndLoad()
        } else {
            focusWebViewForKeyboard()
            focusCanvasViaJS()
        }
    }

    @objc private func appWillResignActive() {
        saveLastRoute()
    }

    @objc private func appDidEnterBackground() {
        saveLastRoute()
    }

    @objc private func appDidReceiveMemoryWarning() {
        saveLastRoute()
    }

    // MARK: - Local server + load (tunggal)

    /// Port stabil (tidak memakai hashValue Swift yang diacak di tiap peluncuran),
    /// sehingga origin http://127.0.0.1:PORT selalu sama dan IndexedDB/localStorage tidak "hilang".
    private static func stablePort(for identifier: String) -> UInt16 {
        var hash: UInt64 = 5381
        for byte in identifier.utf8 {
            hash = (hash &* 33) &+ UInt64(byte)
        }
        return UInt16(18000 + (hash % 1000))
    }

    private func preferredPort() -> UInt16 {
        let saved = UserDefaults.standard.integer(forKey: Keys.lastPort)
        if saved >= 1024 && saved <= 65535 {
            return UInt16(saved)
        }
        return Self.stablePort(for: Bundle.main.bundleIdentifier ?? "craft")
    }

    private func startLocalServerAndLoad() {
        guard let wwwURL = Bundle.main.url(forResource: "www", withExtension: nil) else {
            showError("Missing bundled 'www' directory inside the app bundle.")
            return
        }

        let localServer = LocalAssetServer(rootDirectory: wwwURL)
        self.server = localServer

        localServer.start(preferredPort: preferredPort()) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let port):
                self.currentPort = port
                UserDefaults.standard.set(Int(port), forKey: Keys.lastPort)
                self.loadLastOrStartPage(port: port)
            case .failure(let error):
                self.showError("Failed to start local Wasm server: \(error.localizedDescription)")
            }
        }
    }

    private func loadLastOrStartPage(port: UInt16) {
        DispatchQueue.main.async {
            let relative = UserDefaults.standard.string(forKey: Keys.lastRelativeURL) ?? "/index.html"
            let safeRelative = relative.hasPrefix("/") ? relative : "/index.html"
            let urlString = "http://127.0.0.1:\(port)\(safeRelative)"
            let url = URL(string: urlString) ?? URL(string: "http://127.0.0.1:\(port)/index.html")!
            let request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy)
            self.webView.load(request)
        }
    }

    private func saveLastRoute() {
        guard let url = webView?.url,
              url.host == "127.0.0.1" || url.host == "localhost" else { return }
        var relative = url.path.isEmpty ? "/index.html" : url.path
        if let query = url.query, !query.isEmpty { relative += "?\(query)" }
        if let fragment = url.fragment, !fragment.isEmpty { relative += "#\(fragment)" }
        UserDefaults.standard.set(relative, forKey: Keys.lastRelativeURL)
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        connectRetryCount = 0
        saveLastRoute()
        focusWebViewForKeyboard()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        // Server lokal bisa mati saat app disuspend iPadOS -> nyalakan ulang & muat rute terakhir
        if nsError.domain == NSURLErrorDomain,
           nsError.code == NSURLErrorCannotConnectToHost || nsError.code == NSURLErrorNetworkConnectionLost,
           connectRetryCount < 3 {
            connectRetryCount += 1
            server = nil
            startLocalServerAndLoad()
        }
    }

    /// iPad Gen 9 (3GB RAM): iPadOS sering mematikan proses WebContent di latar belakang.
    /// Pulihkan ke halaman/proyek terakhir, bukan ke beranda.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView.url != nil {
            webView.reload()
        } else if let port = currentPort {
            loadLastOrStartPage(port: port)
        } else {
            startLocalServerAndLoad()
        }
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Izinkan semua navigasi (termasuk tombol update cloud bawaan). Gestur back/forward sudah dimatikan.
        decisionHandler(.allow)
    }

    // MARK: - Native File Export Bridge (Save to iPadOS Files App)

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "craftSaveFile",
              let body = message.body as? [String: Any],
              let filename = body["filename"] as? String,
              let base64 = body["base64"] as? String,
              let fileData = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
            return
        }

        let safeName = filename.isEmpty ? "Untitled" : (filename as NSString).lastPathComponent
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(safeName)

        do {
            try fileData.write(to: tempURL, options: .atomic)
            let picker = UIDocumentPickerViewController(forExporting: [tempURL], asCopy: true)
            picker.modalPresentationStyle = .formSheet
            topPresenter().present(picker, animated: true)
        } catch {
            showError("Could not save file: \(error.localizedDescription)")
        }
    }

    // MARK: - Import file: WKUIDelegate runOpenPanel -> UIDocumentPickerViewController (asCopy)

    @available(iOS 18.4, *)
    func webView(_ webView: WKWebView,
                 runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        // Picker lama yang masih menggantung dibatalkan dulu agar completion-nya tidak hilang
        if let pending = openPanelCompletion {
            openPanelCompletion = nil
            pending(nil)
        }

        // Tanpa jendela aktif, picker tidak bisa ditampilkan: batalkan agar WKWebView tidak hang
        guard view.window != nil else {
            completionHandler(nil)
            return
        }

        openPanelCompletion = completionHandler

        // asCopy: true -> file dari Files / iCloud Drive disalin ke sandbox dan terbaca tanpa error izin
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: CraftWebViewController.importContentTypes,
            asCopy: true
        )
        picker.delegate = self
        picker.allowsMultipleSelection = parameters.allowsMultipleSelection
        picker.modalPresentationStyle = .formSheet
        topPresenter().present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let handler = openPanelCompletion
        openPanelCompletion = nil
        handler?(urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        let handler = openPanelCompletion
        openPanelCompletion = nil
        handler?(nil)
    }

    // MARK: - Roda mouse / trackpad -> zoom kanvas

    /// UIPanGestureRecognizer hanya menerima gulir tidak langsung (roda mouse / trackpad) karena
    /// maximumNumberOfTouches = 0, sehingga jari & Apple Pencil tidak ikut terbaca di sini.
    /// Delta dan posisi kursor diteruskan ke JavaScript sebagai WheelEvent ber-Ctrl.
    @objc private func handleMouseScroll(_ gr: UIPanGestureRecognizer) {
        guard let webView = webView else { return }
        let t = gr.translation(in: webView)
        guard t.x != 0 || t.y != 0 else { return }
        gr.setTranslation(.zero, in: webView)

        let loc = gr.location(in: webView)
        // Konvensi DOM WheelEvent: deltaY positif = gulir ke bawah (berlawanan dengan translasi UIKit)
        let dx = String(format: "%.2f", -Double(t.x))
        let dy = String(format: "%.2f", -Double(t.y))
        let px = String(format: "%.1f", Double(loc.x))
        let py = String(format: "%.1f", Double(loc.y))
        let js = "if (window.__craftNativeScroll) { window.__craftNativeScroll(\(dx), \(dy), \(px), \(py)); }"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - WKUIDelegate (Native JS Alerts / Confirmations / Prompts)

    private func topPresenter() -> UIViewController {
        var top: UIViewController = self
        while let presented = top.presentedViewController {
            top = presented
        }
        return top
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        topPresenter().present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
        topPresenter().present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
            completionHandler(alert.textFields?.first?.text)
        })
        topPresenter().present(alert, animated: true)
    }

    private func showError(_ text: String) {
        DispatchQueue.main.async {
            let alert = UIAlertController(title: "Craft iPad Wrapper", message: text, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            self.topPresenter().present(alert, animated: true)
        }
    }

    // MARK: - Injected: Auto-focus canvas + persistent storage request

    private static let keyboardFocusJS = #"""
    (function() {
        if (window.__craftFocusInstalled) return;
        window.__craftFocusInstalled = true;

        function isTyping() {
            var a = document.activeElement;
            if (!a) return false;
            var tag = (a.tagName || "").toUpperCase();
            return tag === "INPUT" || tag === "TEXTAREA" || a.isContentEditable === true;
        }

        function prepareTarget() {
            var c = document.querySelector("canvas");
            if (c) {
                if (!c.hasAttribute("tabindex")) c.setAttribute("tabindex", "0");
                c.style.outline = "none";
                return c;
            }
            if (document.body) {
                if (!document.body.hasAttribute("tabindex")) document.body.setAttribute("tabindex", "0");
                document.body.style.outline = "none";
            }
            return null;
        }

        function focusCanvas() {
            if (isTyping()) return;
            var target = prepareTarget() || document.body;
            if (!target) return;
            try { target.focus({ preventScroll: true }); } catch (e) { try { target.focus(); } catch (e2) {} }
        }
        window.__craftFocusCanvas = focusCanvas;

        // Fokus awal saat dimuat
        focusCanvas();
        window.addEventListener("load", focusCanvas);
        setTimeout(focusCanvas, 300);
        setTimeout(focusCanvas, 1200);
        setTimeout(focusCanvas, 3000);

        // Canvas eframe dibuat setelah Wasm siap -> pantau sampai muncul
        try {
            var observer = new MutationObserver(function() {
                if (document.querySelector("canvas")) {
                    focusCanvas();
                    observer.disconnect();
                }
            });
            observer.observe(document.documentElement, { childList: true, subtree: true });
        } catch (e) {}

        // Saat canvas disentuh/diklik: fokuskan canvas, kecuali pengguna sedang mengetik di input/textarea
        function onPointer() {
            setTimeout(function() { if (!isTyping()) focusCanvas(); }, 0);
        }
        window.addEventListener("pointerdown", onPointer, false);
        window.addEventListener("touchend", onPointer, { passive: true });
        window.addEventListener("focus", focusCanvas);
        document.addEventListener("visibilitychange", function() {
            if (document.visibilityState === "visible") focusCanvas();
        });

        // Minta penyimpanan persisten agar IndexedDB/OPFS tidak dibersihkan sistem
        try {
            if (navigator.storage && navigator.storage.persist) {
                navigator.storage.persist().catch(function() {});
            }
        } catch (e) {}
    })();
    """#

    // MARK: - Injected: Import file polyfill (showOpenFilePicker -> <input type="file">)

    private static let openFilePickerPolyfillJS = #"""
    (function() {
        if (window.__craftOpenPickerInstalled) return;
        window.__craftOpenPickerInstalled = true;

        function acceptFrom(options) {
            var out = [];
            ((options && options.types) || []).forEach(function(t) {
                var acc = (t && t.accept) ? t.accept : {};
                Object.keys(acc).forEach(function(mime) {
                    out.push(mime);
                    (acc[mime] || []).forEach(function(ext) { out.push(ext); });
                });
            });
            return out.join(",");
        }

        function abortError() {
            try {
                return new DOMException("The user aborted a request.", "AbortError");
            } catch (e) {
                var err = new Error("The user aborted a request.");
                err.name = "AbortError";
                return err;
            }
        }

        // Dipanggil dari gestur pengguna (tombol): input file dibuka lewat dialog native iPadOS
        window.showOpenFilePicker = function(options) {
            return new Promise(function(resolve, reject) {
                var input = document.createElement("input");
                input.type = "file";
                input.multiple = !!(options && options.multiple);
                var accept = acceptFrom(options);
                if (accept) input.accept = accept;
                input.style.cssText = "position:fixed;left:-9999px;top:-9999px;opacity:0;";

                input.addEventListener("change", function() {
                    var files = Array.prototype.slice.call(input.files || []);
                    input.remove();
                    if (!files.length) { reject(abortError()); return; }
                    resolve(files.map(function(f) {
                        return { kind: "file", name: f.name, getFile: function() { return Promise.resolve(f); } };
                    }));
                });
                input.addEventListener("cancel", function() {
                    input.remove();
                    reject(abortError());
                });

                (document.body || document.documentElement).appendChild(input);
                input.click();
            });
        };
    })();
    """#

    // MARK: - Injected: Wheel (roda mouse -> zoom) + Stylus (Apple Pencil -> MouseEvent)

    private static let wheelAndPenBridgeJS = #"""
    (function() {
        if (window.__craftInputBridgeInstalled) return;
        window.__craftInputBridgeInstalled = true;

        // ----- Lacak posisi kursor terakhir (untuk jembatan roda) -----
        var lastX = -1, lastY = -1;
        function track(e) { lastX = e.clientX; lastY = e.clientY; }
        window.addEventListener("pointermove", track, { capture: true, passive: true });
        window.addEventListener("mousemove", track, { capture: true, passive: true });

        // ----- Roda native (trusted, tanpa Ctrl) diblokir: zoom datang dari jembatan native -----
        // Mencegah zoom ganda bila WebKit juga mengirim wheel native untuk gulir yang sama.
        window.addEventListener("wheel", function(e) {
            if (!e.isTrusted || e.ctrlKey || e.metaKey) return;
            e.preventDefault();
            e.stopImmediatePropagation();
        }, { capture: true, passive: false });

        // Dipanggil dari Swift (UIPanGestureRecognizer): gulir -> WheelEvent ber-Ctrl di bawah kursor
        window.__craftNativeScroll = function(dx, dy, x, y) {
            var px = (x >= 0) ? x : lastX;
            var py = (y >= 0) ? y : lastY;
            if (px < 0 || py < 0) {
                px = window.innerWidth / 2;
                py = window.innerHeight / 2;
            }
            var target = document.elementFromPoint(px, py) || document.querySelector("canvas") || document.body;
            if (!target) return;
            target.dispatchEvent(new WheelEvent("wheel", {
                deltaX: dx,
                deltaY: dy,
                deltaMode: 0,
                ctrlKey: true,
                metaKey: true,
                clientX: px,
                clientY: py,
                bubbles: true,
                cancelable: true,
                view: window
            }));
        };

        // ----- Stylus (Apple Pencil / pen): pointer pen -> MouseEvent sinkron -----
        // Untuk aplikasi yang hanya mendengarkan mousedown/mousemove/mouseup.
        var penTarget = null;

        function isTextField(el) {
            if (!el) return false;
            var tag = (el.tagName || "").toUpperCase();
            return tag === "INPUT" || tag === "TEXTAREA" || el.isContentEditable === true;
        }

        function mouseInit(e, buttons) {
            return {
                bubbles: true,
                cancelable: true,
                composed: true,
                view: window,
                clientX: e.clientX,
                clientY: e.clientY,
                screenX: e.screenX,
                screenY: e.screenY,
                button: 0,
                buttons: buttons,
                detail: 1
            };
        }

        window.addEventListener("pointerdown", function(e) {
            if (e.pointerType !== "pen" || e.button > 0) return;
            var t = document.elementFromPoint(e.clientX, e.clientY) || document.body;
            if (!t || isTextField(t)) return;   // input teks tetap memakai perilaku native

            // preventDefault mencegah mouse kompatibilitas ganda dan seleksi teks
            e.preventDefault();
            e.stopImmediatePropagation();
            penTarget = t;
            if (window.__craftFocusCanvas) window.__craftFocusCanvas();
            t.dispatchEvent(new MouseEvent("mousedown", mouseInit(e, 1)));
        }, true);

        window.addEventListener("pointermove", function(e) {
            if (e.pointerType !== "pen" || !penTarget) return;
            e.preventDefault();
            e.stopImmediatePropagation();
            penTarget.dispatchEvent(new MouseEvent("mousemove", mouseInit(e, 1)));
        }, true);

        function endPen(e) {
            if (e.pointerType !== "pen" || !penTarget) return;
            e.preventDefault();
            e.stopImmediatePropagation();
            var t = penTarget;
            penTarget = null;
            t.dispatchEvent(new MouseEvent("mouseup", mouseInit(e, 0)));
        }
        window.addEventListener("pointerup", endPen, true);
        window.addEventListener("pointercancel", endPen, true);
    })();
    """#

    // MARK: - Injected: Stylus CSS (touch-action & seleksi)

    private static let stylusCSSJS = #"""
    (function() {
        if (document.getElementById("craft-stylus-css")) return;
        var s = document.createElement("style");
        s.id = "craft-stylus-css";
        s.textContent =
            "body, canvas, svg { touch-action: none; -webkit-user-select: none; user-select: none; -webkit-touch-callout: none; }" +
            " input, textarea, [contenteditable=\"true\"] { -webkit-user-select: text; user-select: text; }";
        (document.head || document.documentElement).appendChild(s);
    })();
    """#

    // MARK: - Injected iPadOS Desktop Bridge (File Saving + Touch/Pencil Ergonomics)

    private static let injectedDesktopBridgeJS = #"""
    (function() {
        // 1. Helper to convert a Blob to Base64 and send to Swift's UIDocumentPickerViewController
        function sendBlobToNativeFiles(blob, filename) {
            const reader = new FileReader();
            reader.onloadend = function() {
                const dataUrl = reader.result || "";
                const commaIndex = dataUrl.indexOf(",");
                const base64 = commaIndex >= 0 ? dataUrl.substring(commaIndex + 1) : dataUrl;
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.craftSaveFile) {
                    window.webkit.messageHandlers.craftSaveFile.postMessage({
                        filename: filename || "download",
                        base64: base64
                    });
                }
            };
            reader.readAsDataURL(blob);
        }

        // 2. Intercept <a download="filename" href="blob:..."> clicks used by rfd / eframe on WebAssembly
        const originalClick = HTMLAnchorElement.prototype.click;
        HTMLAnchorElement.prototype.click = function() {
            const hasDownload = this.hasAttribute("download") || Boolean(this.download);
            const href = this.href || "";
            if (hasDownload && (href.startsWith("blob:") || href.startsWith("data:"))) {
                const fname = this.getAttribute("download") || this.download || "document";
                fetch(href)
                    .then(r => r.blob())
                    .then(blob => sendBlobToNativeFiles(blob, fname))
                    .catch(() => originalClick.apply(this, arguments));
                return;
            }
            return originalClick.apply(this, arguments);
        };

        // 3. Polyfill window.showSaveFilePicker so apps using File System Access API save cleanly to iPadOS Files
        if (!window.showSaveFilePicker) {
            window.showSaveFilePicker = async function(options) {
                const suggestedName = (options && options.suggestedName) ? options.suggestedName : "document";
                return {
                    name: suggestedName,
                    createWritable: async function() {
                        const chunks = [];
                        return {
                            write: async function(data) {
                                if (data && data.data) {
                                    chunks.push(data.data);
                                } else {
                                    chunks.push(data);
                                }
                            },
                            close: async function() {
                                const blob = new Blob(chunks);
                                sendBlobToNativeFiles(blob, suggestedName);
                            }
                        };
                    }
                };
            };
        }

        // 4. Lock viewport & add optional floating Touch Helper for right-click & on-screen keyboard
        window.addEventListener("DOMContentLoaded", function() {
            let meta = document.querySelector('meta[name="viewport"]');
            if (!meta) {
                meta = document.createElement("meta");
                meta.name = "viewport";
                document.head.appendChild(meta);
            }
            meta.content = "width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no, viewport-fit=cover";

            const style = document.createElement("style");
            style.textContent = `
                html, body, canvas {
                    overscroll-behavior: none !important;
                    -webkit-touch-callout: none !important;
                    -webkit-user-select: none !important;
                    user-select: none !important;
                    touch-action: none !important;
                }
                input, textarea, [contenteditable="true"] {
                    -webkit-user-select: text !important;
                    user-select: text !important;
                }
                #craft-ipad-helper {
                    position: fixed;
                    right: 12px;
                    bottom: 12px;
                    z-index: 2147483647;
                    display: flex;
                    align-items: center;
                    gap: 6px;
                    background: rgba(24, 24, 28, 0.82);
                    backdrop-filter: blur(10px);
                    -webkit-backdrop-filter: blur(10px);
                    border: 1px solid rgba(255, 255, 255, 0.16);
                    border-radius: 999px;
                    padding: 4px 8px;
                    font: 600 12px/1 -apple-system, BlinkMacSystemFont, sans-serif;
                    color: #f0f0f5;
                    box-shadow: 0 4px 16px rgba(0,0,0,0.35);
                }
                #craft-ipad-helper.collapsed .helper-btn {
                    display: none;
                }
                #craft-ipad-helper button {
                    appearance: none;
                    border: none;
                    background: rgba(255, 255, 255, 0.1);
                    color: #f0f0f5;
                    padding: 5px 9px;
                    border-radius: 999px;
                    font: inherit;
                    cursor: pointer;
                }
                #craft-ipad-helper button.active {
                    background: #0a84ff;
                    color: #fff;
                }
            `;
            document.head.appendChild(style);

            if (document.getElementById("craft-ipad-helper")) return;

            const toast = document.createElement("div");
            toast.id = "craft-ipad-toast";
            toast.style.cssText = "position:fixed;top:34px;left:50%;transform:translateX(-50%);z-index:2147483647;background:rgba(20,20,24,0.88);color:#fff;border:1px solid rgba(255,255,255,0.16);border-radius:999px;padding:6px 14px;font:600 12px/1 -apple-system,BlinkMacSystemFont,sans-serif;pointer-events:none;opacity:0;transition:opacity 0.15s ease;box-shadow:0 4px 12px rgba(0,0,0,0.35);";
            document.body.appendChild(toast);
            let toastTimer = null;
            function showToast(text) {
                toast.textContent = text;
                toast.style.opacity = "1";
                if (toastTimer) clearTimeout(toastTimer);
                toastTimer = setTimeout(function() { toast.style.opacity = "0"; }, 650);
            }

            function sendKeyShortcut(key, code, keyCode, ctrlOrCmd, shift) {
                const opts = {
                    key: key, code: code, keyCode: keyCode, which: keyCode,
                    ctrlKey: Boolean(ctrlOrCmd), metaKey: Boolean(ctrlOrCmd), shiftKey: Boolean(shift),
                    bubbles: true, cancelable: true
                };
                const target = document.querySelector("canvas") || window;
                target.dispatchEvent(new KeyboardEvent("keydown", opts));
                window.dispatchEvent(new KeyboardEvent("keydown", opts));
                setTimeout(function() {
                    target.dispatchEvent(new KeyboardEvent("keyup", opts));
                    window.dispatchEvent(new KeyboardEvent("keyup", opts));
                }, 20);
            }

            let isRightClickArmed = false;
            const bar = document.createElement("div");
            bar.id = "craft-ipad-helper";
            bar.className = "collapsed";
            bar.innerHTML = `
                <button id="craft-undo-btn" class="helper-btn" title="Undo (Ctrl+Z)">↩️</button>
                <button id="craft-redo-btn" class="helper-btn" title="Redo (Ctrl+Y)">↪️</button>
                <button id="craft-del-btn" class="helper-btn" title="Delete Selected">⌫</button>
                <button id="craft-rc-btn" class="helper-btn" title="Tap then touch canvas to Right-Click">Right-Click</button>
                <button id="craft-kb-btn" class="helper-btn" title="Toggle iPad On-Screen Keyboard">⌨️</button>
                <button id="craft-reload-btn" class="helper-btn" title="Fetch Latest Cloud Update">🔄</button>
                <button id="craft-toggle-btn" title="Tap to open tools, or drag to move">⚙️</button>
            `;
            document.body.appendChild(bar);

            const undoBtn = document.getElementById("craft-undo-btn");
            const redoBtn = document.getElementById("craft-redo-btn");
            const delBtn = document.getElementById("craft-del-btn");
            const rcBtn = document.getElementById("craft-rc-btn");
            const kbBtn = document.getElementById("craft-kb-btn");
            const reloadBtn = document.getElementById("craft-reload-btn");
            const toggleBtn = document.getElementById("craft-toggle-btn");

            let dragStart = null;
            let didDragPill = false;
            toggleBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                toggleBtn.setPointerCapture(e.pointerId);
                const rect = bar.getBoundingClientRect();
                dragStart = { x: e.clientX, y: e.clientY, left: rect.left, top: rect.top };
                didDragPill = false;
            });
            toggleBtn.addEventListener("pointermove", function(e) {
                if (!dragStart) return;
                const dx = e.clientX - dragStart.x;
                const dy = e.clientY - dragStart.y;
                if (Math.hypot(dx, dy) > 6) {
                    didDragPill = true;
                    const rect = bar.getBoundingClientRect();
                    bar.style.left = Math.min(Math.max(6, dragStart.left + dx), window.innerWidth - rect.width - 6) + "px";
                    bar.style.top = Math.min(Math.max(6, dragStart.top + dy), window.innerHeight - rect.height - 6) + "px";
                    bar.style.right = "auto";
                    bar.style.bottom = "auto";
                }
            });
            toggleBtn.addEventListener("pointerup", function(e) {
                if (!dragStart) return;
                e.stopPropagation();
                if (!didDragPill) bar.classList.toggle("collapsed");
                dragStart = null;
                didDragPill = false;
            });

            undoBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                sendKeyShortcut("z", "KeyZ", 90, true, false);
                showToast("↩️ Undo");
            });
            redoBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                sendKeyShortcut("y", "KeyY", 89, true, false);
                showToast("↪️ Redo");
            });
            delBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                sendKeyShortcut("Delete", "Delete", 46, false, false);
                sendKeyShortcut("Backspace", "Backspace", 8, false, false);
            });
            rcBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                isRightClickArmed = !isRightClickArmed;
                rcBtn.classList.toggle("active", isRightClickArmed);
                if (isRightClickArmed) showToast("Tap canvas to Right-Click");
            });

            kbBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                let input = document.querySelector("input, textarea");
                if (!input) {
                    input = document.createElement("input");
                    input.type = "text";
                    input.style.cssText = "position:fixed;opacity:0;pointer-events:none;left:0;top:0;width:1px;height:1px;";
                    document.body.appendChild(input);
                }
                input.focus();
            });

            reloadBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                const title = (document.title || "").toLowerCase().replace(/[^a-z0-9]/g, "");
                if (navigator.onLine && title) {
                    window.location.replace("https://milanista86.github.io/craft-ipad-apps/" + title + "/?ipa=1&v=" + Date.now());
                } else {
                    window.location.reload();
                }
            });

            // Convert armed tap on canvas into a desktop right-click (button 2)
            window.addEventListener("pointerdown", function(e) {
                if (!isRightClickArmed) return;
                if (bar.contains(e.target)) return;
                isRightClickArmed = false;
                rcBtn.classList.remove("active");
                e.stopImmediatePropagation();
                e.preventDefault();

                const target = e.target;
                const opts = {
                    bubbles: true,
                    cancelable: true,
                    clientX: e.clientX,
                    clientY: e.clientY,
                    screenX: e.screenX,
                    screenY: e.screenY,
                    button: 2,
                    buttons: 2
                };
                target.dispatchEvent(new PointerEvent("pointerdown", opts));
                target.dispatchEvent(new MouseEvent("mousedown", opts));
                target.dispatchEvent(new MouseEvent("contextmenu", opts));
                target.dispatchEvent(new PointerEvent("pointerup", { ...opts, buttons: 0 }));
                target.dispatchEvent(new MouseEvent("mouseup", { ...opts, buttons: 0 }));
            }, true);

            let touchState = null;
            window.addEventListener("touchstart", function(e) {
                if (bar.contains(e.target)) return;
                const count = e.touches.length;
                if (count >= 2) {
                    const pts = [];
                    for (let i = 0; i < count; i++) pts.push({ x: e.touches[i].clientX, y: e.touches[i].clientY });
                    const dist = count === 2 ? Math.hypot(pts[1].x - pts[0].x, pts[1].y - pts[0].y) : 0;
                    touchState = {
                        maxFingers: Math.max(touchState ? touchState.maxFingers : 0, count),
                        startTime: touchState ? touchState.startTime : Date.now(),
                        startPts: pts,
                        lastDist: dist,
                        maxMove: touchState ? touchState.maxMove : 0
                    };
                }
            }, { passive: true });

            window.addEventListener("touchmove", function(e) {
                if (!touchState) return;
                const count = e.touches.length;
                if (count >= 2 && touchState.startPts.length >= 2) {
                    const dx0 = e.touches[0].clientX - touchState.startPts[0].x;
                    const dy0 = e.touches[0].clientY - touchState.startPts[0].y;
                    touchState.maxMove = Math.max(touchState.maxMove, Math.hypot(dx0, dy0));
                    if (count === 2) {
                        const x0 = e.touches[0].clientX, y0 = e.touches[0].clientY;
                        const x1 = e.touches[1].clientX, y1 = e.touches[1].clientY;
                        const newDist = Math.hypot(x1 - x0, y1 - y0);
                        const deltaDist = touchState.lastDist - newDist;
                        if (Math.abs(deltaDist) > 3 && touchState.maxMove > 12) {
                            const canvas = document.querySelector("canvas");
                            if (canvas) {
                                canvas.dispatchEvent(new WheelEvent("wheel", {
                                    deltaY: deltaDist * 1.4,
                                    ctrlKey: true,
                                    metaKey: true,
                                    clientX: (x0 + x1) / 2,
                                    clientY: (y0 + y1) / 2,
                                    bubbles: true,
                                    cancelable: true
                                }));
                            }
                            touchState.lastDist = newDist;
                        }
                    }
                }
            }, { passive: true });

            window.addEventListener("touchend", function(e) {
                if (!touchState) return;
                if (e.touches.length === 0) {
                    const elapsed = Date.now() - touchState.startTime;
                    if (elapsed < 260 && touchState.maxMove < 14) {
                        if (touchState.maxFingers === 2) {
                            sendKeyShortcut("z", "KeyZ", 90, true, false);
                            showToast("↩️ Undo");
                        } else if (touchState.maxFingers === 3) {
                            sendKeyShortcut("y", "KeyY", 89, true, false);
                            showToast("↪️ Redo");
                        }
                    }
                    touchState = null;
                }
            }, { passive: true });

            window.addEventListener("touchcancel", function() { touchState = null; }, { passive: true });
        });
    })();
    """#
}
