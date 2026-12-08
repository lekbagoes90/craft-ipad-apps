import UIKit
import WebKit
import UniformTypeIdentifiers

// =====================================================================================
//  CraftWebViewController.swift
//
//  Wrapper WKWebView untuk aplikasi ArtCraft berbasis Rust/egui + WebAssembly
//  (VectorCraft, EffectCraft, PhotoCraft, AniCraft) di iPadOS lewat LiveContainer.
//
//  Dua mode pemuatan halaman:
//    1. Skema kustom  app://localhost/  (WKURLSchemeHandler, MIME benar untuk .wasm)
//       Aktif bila Info.plist berisi  CraftUseCustomScheme = true  (workflow AniCraft
//       menulisnya), atau bundle ID diawali "com.storytold.anicraft".
//    2. Mode lama: server HTTP lokal  http://127.0.0.1:PORT  (LocalAssetServer).
//       Dipertahankan agar origin (IndexedDB / localStorage) aplikasi ArtCraft yang
//       sudah ada tidak berubah dan proyek tersimpan tidak "hilang".
// =====================================================================================

// MARK: - Skema kustom app://localhost/  (melayani folder "www" di dalam bundle)

/// Melayani file dari folder `www` di bundle lewat `app://localhost/...` dengan header MIME
/// yang benar (terutama `application/wasm`, supaya `WebAssembly.instantiateStreaming` jalan).
final class CraftBundleSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "app"
    static let host = "localhost"

    private struct Reply {
        let status: Int
        let headers: [String: String]
        let body: Data
    }

    private let rootDirectory: URL
    private let ioQueue = DispatchQueue(label: "craft.scheme.io", qos: .userInitiated, attributes: .concurrent)
    /// Task yang masih aktif. Hanya disentuh dari main thread.
    private var activeTasks = Set<ObjectIdentifier>()

    init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory.standardizedFileURL
        super.init()
    }

    private static let mimeTypes: [String: String] = [
        "html": "text/html; charset=utf-8",
        "htm": "text/html; charset=utf-8",
        "js": "application/javascript; charset=utf-8",
        "mjs": "application/javascript; charset=utf-8",
        "wasm": "application/wasm",
        "css": "text/css; charset=utf-8",
        "json": "application/json; charset=utf-8",
        "map": "application/json; charset=utf-8",
        "webmanifest": "application/manifest+json; charset=utf-8",
        "txt": "text/plain; charset=utf-8",
        "xml": "application/xml; charset=utf-8",
        "svg": "image/svg+xml",
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "gif": "image/gif",
        "webp": "image/webp",
        "avif": "image/avif",
        "ico": "image/x-icon",
        "woff": "font/woff",
        "woff2": "font/woff2",
        "ttf": "font/ttf",
        "otf": "font/otf",
        "mp3": "audio/mpeg",
        "ogg": "audio/ogg",
        "wav": "audio/wav",
        "mp4": "video/mp4",
        "webm": "video/webm"
    ]

    static func mimeType(forExtension ext: String) -> String {
        return mimeTypes[ext.lowercased()] ?? "application/octet-stream"
    }

    // MARK: Resolusi path -> file

    private func resolveFileURL(path rawPath: String) -> URL? {
        var path = rawPath
        if path.isEmpty || path == "/" { path = "/index.html" }

        let components = path.split(separator: "/", omittingEmptySubsequences: true).map { String($0) }
        // Cegah path traversal keluar dari folder www
        if components.contains("..") { return nil }

        var fileURL = rootDirectory
        for component in components {
            fileURL.appendPathComponent(component)
        }

        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory), isDirectory.boolValue {
            fileURL.appendPathComponent("index.html")
        }
        return fileURL
    }

    func hasResource(atPath path: String) -> Bool {
        guard let fileURL = resolveFileURL(path: path) else { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    // MARK: Respons

    private func plainReply(status: Int, text: String) -> Reply {
        let body = Data(text.utf8)
        return Reply(
            status: status,
            headers: [
                "Content-Type": "text/plain; charset=utf-8",
                "Content-Length": "\(body.count)",
                "Cache-Control": "no-store"
            ],
            body: body
        )
    }

    private static func parseRange(_ header: String, total: Int) -> (start: Int, end: Int)? {
        guard total > 0, header.hasPrefix("bytes=") else { return nil }
        let spec = header.dropFirst(6).split(separator: ",").first.map { String($0) } ?? ""
        let parts = spec
            .split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return nil }

        if parts[0].isEmpty {
            guard let suffix = Int(parts[1]), suffix > 0 else { return nil }
            return (max(0, total - suffix), total - 1)
        }
        guard let start = Int(parts[0]), start < total else { return nil }
        let end = Int(parts[1]).map { min($0, total - 1) } ?? (total - 1)
        guard end >= start else { return nil }
        return (start, end)
    }

    private func buildReply(for request: URLRequest) -> Reply {
        guard let url = request.url, let fileURL = resolveFileURL(path: url.path) else {
            return plainReply(status: 404, text: "Not found")
        }
        guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else {
            return plainReply(status: 404, text: "Not found")
        }

        var headers: [String: String] = [
            "Content-Type": Self.mimeType(forExtension: fileURL.pathExtension),
            "Cache-Control": "no-cache",
            "Accept-Ranges": "bytes",
            "Access-Control-Allow-Origin": "*",
            "X-Content-Type-Options": "nosniff"
        ]

        if let rangeHeader = request.value(forHTTPHeaderField: "Range"),
           let range = Self.parseRange(rangeHeader, total: data.count) {
            let slice = data.subdata(in: range.start..<(range.end + 1))
            headers["Content-Range"] = "bytes \(range.start)-\(range.end)/\(data.count)"
            headers["Content-Length"] = "\(slice.count)"
            return Reply(status: 206, headers: headers, body: slice)
        }

        headers["Content-Length"] = "\(data.count)"
        return Reply(status: 200, headers: headers, body: data)
    }

    // MARK: WKURLSchemeHandler

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask)
        activeTasks.insert(id)
        let request = urlSchemeTask.request

        ioQueue.async { [weak self] in
            guard let self = self else { return }
            let reply = self.buildReply(for: request)

            DispatchQueue.main.async {
                // Task sudah dihentikan WebKit (stop dipanggil): jangan disentuh lagi
                guard self.activeTasks.contains(id) else { return }
                self.activeTasks.remove(id)

                guard let url = request.url,
                      let response = HTTPURLResponse(
                        url: url,
                        statusCode: reply.status,
                        httpVersion: "HTTP/1.1",
                        headerFields: reply.headers
                      ) else {
                    urlSchemeTask.didFailWithError(URLError(.badServerResponse))
                    return
                }
                urlSchemeTask.didReceive(response)
                urlSchemeTask.didReceive(reply.body)
                urlSchemeTask.didFinish()
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        activeTasks.remove(ObjectIdentifier(urlSchemeTask))
    }
}

// MARK: - Peta tombol: UIKey / UIKeyCommand -> properti KeyboardEvent DOM

struct CraftDOMKey {
    let key: String
    let code: String
    let keyCode: Int
    let location: Int
}

enum CraftKeyMap {
    private struct HIDEntry {
        let code: String
        let keyCode: Int
        let location: Int
        let fixedKey: String?
        let baseChar: String?
    }

    /// Tabel HID usage -> properti DOM. Memakai angka HID langsung (bukan nama enum UIKit).
    private static let hidTable: [Int: HIDEntry] = {
        var t: [Int: HIDEntry] = [:]

        // Huruf A-Z (HID 0x04...0x1D)
        for i in 0..<26 {
            let upper = String(Character(UnicodeScalar(UInt8(65 + i))))
            t[0x04 + i] = HIDEntry(code: "Key" + upper, keyCode: 65 + i, location: 0,
                                   fixedKey: nil, baseChar: upper.lowercased())
        }
        // Angka 1-9 lalu 0
        for i in 0..<9 {
            t[0x1E + i] = HIDEntry(code: "Digit\(i + 1)", keyCode: 49 + i, location: 0,
                                   fixedKey: nil, baseChar: "\(i + 1)")
        }
        t[0x27] = HIDEntry(code: "Digit0", keyCode: 48, location: 0, fixedKey: nil, baseChar: "0")

        // Tanda baca
        let punctuation: [(Int, String, Int, String)] = [
            (0x2D, "Minus", 189, "-"),
            (0x2E, "Equal", 187, "="),
            (0x2F, "BracketLeft", 219, "["),
            (0x30, "BracketRight", 221, "]"),
            (0x31, "Backslash", 220, "\\"),
            (0x33, "Semicolon", 186, ";"),
            (0x34, "Quote", 222, "'"),
            (0x35, "Backquote", 192, "`"),
            (0x36, "Comma", 188, ","),
            (0x37, "Period", 190, "."),
            (0x38, "Slash", 191, "/"),
            (0x64, "IntlBackslash", 226, "\\")
        ]
        for (hid, code, keyCode, ch) in punctuation {
            t[hid] = HIDEntry(code: code, keyCode: keyCode, location: 0, fixedKey: nil, baseChar: ch)
        }

        func named(_ hid: Int, _ code: String, _ key: String, _ keyCode: Int, _ location: Int = 0) {
            t[hid] = HIDEntry(code: code, keyCode: keyCode, location: location, fixedKey: key, baseChar: nil)
        }

        named(0x28, "Enter", "Enter", 13)
        named(0x29, "Escape", "Escape", 27)
        named(0x2A, "Backspace", "Backspace", 8)
        named(0x2B, "Tab", "Tab", 9)
        named(0x2C, "Space", " ", 32)
        named(0x39, "CapsLock", "CapsLock", 20)
        for i in 0..<12 {
            named(0x3A + i, "F\(i + 1)", "F\(i + 1)", 112 + i)
        }
        named(0x46, "PrintScreen", "PrintScreen", 44)
        named(0x47, "ScrollLock", "ScrollLock", 145)
        named(0x48, "Pause", "Pause", 19)
        named(0x49, "Insert", "Insert", 45)
        named(0x4A, "Home", "Home", 36)
        named(0x4B, "PageUp", "PageUp", 33)
        named(0x4C, "Delete", "Delete", 46)
        named(0x4D, "End", "End", 35)
        named(0x4E, "PageDown", "PageDown", 34)
        named(0x4F, "ArrowRight", "ArrowRight", 39)
        named(0x50, "ArrowLeft", "ArrowLeft", 37)
        named(0x51, "ArrowDown", "ArrowDown", 40)
        named(0x52, "ArrowUp", "ArrowUp", 38)

        // Keypad (location = 3)
        named(0x53, "NumLock", "NumLock", 144, 3)
        named(0x54, "NumpadDivide", "/", 111, 3)
        named(0x55, "NumpadMultiply", "*", 106, 3)
        named(0x56, "NumpadSubtract", "-", 109, 3)
        named(0x57, "NumpadAdd", "+", 107, 3)
        named(0x58, "NumpadEnter", "Enter", 13, 3)
        for i in 0..<9 {
            named(0x59 + i, "Numpad\(i + 1)", "\(i + 1)", 97 + i, 3)
        }
        named(0x62, "Numpad0", "0", 96, 3)
        named(0x63, "NumpadDecimal", ".", 110, 3)

        // Modifier (location 1 = kiri, 2 = kanan)
        named(0xE0, "ControlLeft", "Control", 17, 1)
        named(0xE1, "ShiftLeft", "Shift", 16, 1)
        named(0xE2, "AltLeft", "Alt", 18, 1)
        named(0xE3, "MetaLeft", "Meta", 91, 1)
        named(0xE4, "ControlRight", "Control", 17, 2)
        named(0xE5, "ShiftRight", "Shift", 16, 2)
        named(0xE6, "AltRight", "Alt", 18, 2)
        named(0xE7, "MetaRight", "Meta", 93, 2)

        return t
    }()

    /// Dari UIKey (tombol fisik yang ditekan). nil bila tombol tidak dikenal.
    static func info(for key: UIKey) -> CraftDOMKey? {
        let hid = Int(key.keyCode.rawValue)
        guard let entry = hidTable[hid] else { return nil }

        if let fixed = entry.fixedKey {
            return CraftDOMKey(key: fixed, code: entry.code, keyCode: entry.keyCode, location: entry.location)
        }

        let flags = key.modifierFlags
        let shift = flags.contains(.shift)
        let caps = flags.contains(.alphaShift)
        let ignoreModifiers = flags.contains(.control) || flags.contains(.command) || flags.contains(.alternate)

        func single(_ s: String) -> String? {
            let scalars = s.unicodeScalars
            guard scalars.count == 1, let first = scalars.first, first.value >= 0x20, first.value != 0x7F else {
                return nil
            }
            return s
        }

        var chosen: String? = single(ignoreModifiers ? key.charactersIgnoringModifiers : key.characters)
        if chosen == nil { chosen = single(key.charactersIgnoringModifiers) }
        if chosen == nil, let base = entry.baseChar {
            let isLetter = base.rangeOfCharacter(from: .letters) != nil
            chosen = (isLetter && (shift != caps)) ? base.uppercased() : base
        }
        return CraftDOMKey(key: chosen ?? "Unidentified", code: entry.code,
                           keyCode: entry.keyCode, location: entry.location)
    }

    private static let symbolTable: [String: (code: String, keyCode: Int, shifted: String)] = [
        "-": ("Minus", 189, "_"),
        "=": ("Equal", 187, "+"),
        "[": ("BracketLeft", 219, "{"),
        "]": ("BracketRight", 221, "}"),
        "\\": ("Backslash", 220, "|"),
        ";": ("Semicolon", 186, ":"),
        "'": ("Quote", 222, "\""),
        ",": ("Comma", 188, "<"),
        ".": ("Period", 190, ">"),
        "/": ("Slash", 191, "?"),
        "`": ("Backquote", 192, "~")
    ]

    private static let shiftedDigits: [Character] = Array(")!@#$%^&*(")

    /// Dari input UIKeyCommand (tombol pintasan).
    static func info(forCommandInput input: String, flags: UIKeyModifierFlags) -> CraftDOMKey? {
        let shift = flags.contains(.shift)

        switch input {
        case UIKeyCommand.inputUpArrow:
            return CraftDOMKey(key: "ArrowUp", code: "ArrowUp", keyCode: 38, location: 0)
        case UIKeyCommand.inputDownArrow:
            return CraftDOMKey(key: "ArrowDown", code: "ArrowDown", keyCode: 40, location: 0)
        case UIKeyCommand.inputLeftArrow:
            return CraftDOMKey(key: "ArrowLeft", code: "ArrowLeft", keyCode: 37, location: 0)
        case UIKeyCommand.inputRightArrow:
            return CraftDOMKey(key: "ArrowRight", code: "ArrowRight", keyCode: 39, location: 0)
        case UIKeyCommand.inputEscape:
            return CraftDOMKey(key: "Escape", code: "Escape", keyCode: 27, location: 0)
        case "\t":
            return CraftDOMKey(key: "Tab", code: "Tab", keyCode: 9, location: 0)
        default:
            break
        }

        guard input.unicodeScalars.count == 1, let scalar = input.unicodeScalars.first else { return nil }
        let v = Int(scalar.value)

        if v >= 97 && v <= 122 {
            let upper = input.uppercased()
            return CraftDOMKey(key: shift ? upper : input, code: "Key" + upper, keyCode: v - 32, location: 0)
        }
        if v >= 48 && v <= 57 {
            let digit = v - 48
            let key = shift ? String(shiftedDigits[digit]) : input
            return CraftDOMKey(key: key, code: "Digit\(digit)", keyCode: v, location: 0)
        }
        if let sym = symbolTable[input] {
            return CraftDOMKey(key: shift ? sym.shifted : input, code: sym.code, keyCode: sym.keyCode, location: 0)
        }
        return nil
    }
}

// MARK: - WKWebView subclass: dukungan keyboard fisik

/// WKWebView yang selalu boleh menjadi first responder dan meneruskan tombol fisik
/// (Bluetooth keyboard) ke pengendali di view controller.
final class CraftWebView: WKWebView {
    /// Menerima tombol fisik; mengembalikan himpunan tombol yang TIDAK ditangani (diteruskan ke super).
    var pressForwarder: ((_ presses: Set<UIPress>, _ isDown: Bool) -> Set<UIPress>)?
    var onDidResignFirstResponder: (() -> Void)?

    override var canBecomeFirstResponder: Bool { return true }

    // Jangan jadi target sistem fokus UIKit (cegah panah / Tab memindahkan fokus UIKit)
    override var canBecomeFocused: Bool { return false }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        onDidResignFirstResponder?()
        return result
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = pressForwarder?(presses, true) ?? presses
        if !remaining.isEmpty { super.pressesBegan(remaining, with: event) }
    }

    override func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesChanged(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = pressForwarder?(presses, false) ?? presses
        if !remaining.isEmpty { super.pressesEnded(remaining, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = pressForwarder?(presses, false) ?? presses
        if !remaining.isEmpty { super.pressesCancelled(remaining, with: event) }
    }
}

// MARK: - View controller

final class CraftWebViewController: UIViewController, WKScriptMessageHandler, WKUIDelegate, WKNavigationDelegate, UIGestureRecognizerDelegate, UIDocumentPickerDelegate {
    private var webView: CraftWebView!
    private var server: LocalAssetServer?
    private var schemeHandler: CraftBundleSchemeHandler?
    private var currentPort: UInt16?
    private var urlObservation: NSKeyValueObservation?

    private var didInitialLoad = false
    private var connectRetryCount = 0
    private var didShowLoadError = false

    // Keyboard
    private var isTextInputFocused = false
    private var heldKeyCodes = Set<Int>()
    private var recentKeyCommandAt: [String: CFTimeInterval] = [:]

    // Import file: completion dari runOpenPanel ditahan sampai picker selesai atau dibatalkan
    private var openPanelCompletion: (([URL]?) -> Void)?
    // Export file: folder sementara yang dibersihkan setelah picker selesai
    private var pendingExportDirectory: URL?

    // Tipe file yang bisa dipilih dari Files / iCloud Drive / Photos
    private static let importContentTypes: [UTType] = {
        var types: [UTType] = [.item, .data, .image, .svg, .json, .png, .jpeg, .gif]
        for ext in ["anicraft", "fla", "xfl", "svg", "json", "png", "jpg", "jpeg", "gif"] {
            if let type = UTType(filenameExtension: ext) { types.append(type) }
        }
        return types
    }()

    /// Skema kustom aktif? (Info.plist CraftUseCustomScheme, atau bundle ID AniCraft)
    private static var usesCustomScheme: Bool {
        if let flag = Bundle.main.object(forInfoDictionaryKey: "CraftUseCustomScheme") as? Bool, flag {
            return true
        }
        return (Bundle.main.bundleIdentifier ?? "").hasPrefix("com.storytold.anicraft")
    }

    // Roda mouse / trackpad (gulir tidak langsung, tanpa sentuhan jari) -> WheelEvent
    private lazy var mouseScrollPan: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleMouseScroll(_:)))
        pan.allowedScrollTypesMask = [.continuous, .discrete]
        pan.allowedTouchTypes = []          // hanya event gulir, bukan sentuhan jari / Pencil
        pan.cancelsTouchesInView = false
        pan.delegate = self
        return pan
    }()

    // Cubit trackpad -> zoom
    private lazy var trackpadPinch: UIPinchGestureRecognizer = {
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handleTrackpadPinch(_:)))
        pinch.cancelsTouchesInView = false
        pinch.delegate = self
        return pinch
    }()

    // Klik kanan mouse / trackpad (secondary click)
    private lazy var secondaryClickTap: UITapGestureRecognizer = {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleSecondaryClick(_:)))
        tap.buttonMaskRequired = .secondary
        tap.numberOfTapsRequired = 1
        tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        tap.cancelsTouchesInView = false
        tap.delegate = self
        return tap
    }()

    private enum Keys {
        static let lastPort = "craft.lastPort"
        static let lastRelativeURL = "craft.lastRelativeURL"
    }

    override var prefersStatusBarHidden: Bool {
        return true
    }

    override var prefersHomeIndicatorAutoHidden: Bool {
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

        // Skema kustom app://localhost/ (harus didaftarkan SEBELUM WKWebView dibuat)
        if Self.usesCustomScheme {
            let wwwURL = Bundle.main.url(forResource: "www", withExtension: nil)
                ?? Bundle.main.resourceURL?.appendingPathComponent("www")
            if let wwwURL = wwwURL {
                let handler = CraftBundleSchemeHandler(rootDirectory: wwwURL)
                config.setURLSchemeHandler(handler, forURLScheme: CraftBundleSchemeHandler.scheme)
                schemeHandler = handler
            }
        }

        let contentController = WKUserContentController()
        contentController.add(self, name: "craftSaveFile")
        contentController.add(self, name: "craftInputFocus")

        // Jembatan desktop: ekspor file (blob/<a download>), showSaveFilePicker, toolbar bantu
        contentController.addUserScript(WKUserScript(
            source: Self.injectedDesktopBridgeJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))

        // Auto-focus <canvas> untuk keyboard eksternal
        contentController.addUserScript(WKUserScript(
            source: Self.keyboardFocusJS,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))

        // Import file: polyfill window.showOpenFilePicker -> <input type="file"> (dialog Files iPad)
        contentController.addUserScript(WKUserScript(
            source: Self.openFilePickerPolyfillJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))

        // Input: keyboard fisik, roda mouse / cubit trackpad -> WheelEvent, klik kanan, stylus
        contentController.addUserScript(WKUserScript(
            source: Self.inputBridgeJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))

        // Stylus / sentuhan: tanpa seleksi teks, callout, atau gestur sentuh bawaan
        contentController.addUserScript(WKUserScript(
            source: Self.stylusCSSJS,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))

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

        // Matikan scroll & bounce bawaan: layar tidak ikut bergeser saat mouse di-scroll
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

        // Tampil sebagai Safari desktop macOS supaya eframe/egui memakai layout & shortcut desktop penuh
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_5) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"

        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        // Keyboard fisik: tombol yang sampai ke web view diteruskan ke JavaScript
        webView.pressForwarder = { [weak self] presses, isDown in
            guard let self = self else { return presses }
            return self.forwardPresses(presses, isDown: isDown)
        }
        // Fokus berpindah dari web view -> kembalikan (kecuali ada alert / picker yang tampil)
        webView.onDidResignFirstResponder = { [weak self] in
            self?.refocusIfIdle()
        }

        // Setiap sentuhan -> pastikan webView jadi first responder (tanpa mengganggu touch ke canvas)
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleAnyTouch))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        webView.addGestureRecognizer(tap)

        // Roda mouse / trackpad, cubit trackpad, klik kanan
        webView.addGestureRecognizer(mouseScrollPan)
        webView.addGestureRecognizer(trackpadPinch)
        webView.addGestureRecognizer(secondaryClickTap)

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
        nc.addObserver(self, selector: #selector(windowDidBecomeKey),
                       name: UIWindow.didBecomeKeyNotification, object: nil)
    }

    // MARK: - Fokus keyboard

    @objc private func handleAnyTouch() {
        focusWebViewForKeyboard()
    }

    @objc private func windowDidBecomeKey() {
        focusWebViewForKeyboard()
        focusCanvasViaJS()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        return true
    }

    /// Paksa WKWebView menjadi first responder. Keyboard virtual TIDAK muncul karena tidak ada
    /// elemen teks yang fokus; ia baru muncul bila halaman memfokuskan <input> / <textarea>.
    private func focusWebViewForKeyboard() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let webView = self.webView, webView.window != nil else { return }
            if !webView.isFirstResponder { _ = webView.becomeFirstResponder() }
        }
    }

    private func focusCanvasViaJS() {
        let js = "if (window.__craftFocusCanvas) { window.__craftFocusCanvas(); }"
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    /// Dipanggil saat web view melepas first responder.
    private func refocusIfIdle() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.presentedViewController == nil, self.view.window != nil else { return }
            self.focusWebViewForKeyboard()
        }
    }

    /// Setelah alert / picker ditutup.
    private func refocusSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self = self, self.presentedViewController == nil else { return }
            self.focusWebViewForKeyboard()
            self.focusCanvasViaJS()
        }
    }

    private func setTextInputFocused(_ typing: Bool) {
        isTextInputFocused = typing
        // Mengetik di <input>/<textarea> -> web view harus first responder agar teks (dan keyboard
        // virtual, bila perlu) masuk ke elemen itu. Tidak mengetik -> kembali ke mode tombol pintasan.
        focusWebViewForKeyboard()
    }

    // MARK: - Keyboard fisik: pressesBegan / pressesEnded

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        // Pastikan webView menerima tombol fisik walau fokus sempat hilang
        if !webView.isFirstResponder { _ = webView.becomeFirstResponder() }
        let remaining = forwardPresses(presses, isDown: true)
        if !remaining.isEmpty { super.pressesBegan(remaining, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = forwardPresses(presses, isDown: false)
        if !remaining.isEmpty { super.pressesEnded(remaining, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = forwardPresses(presses, isDown: false)
        if !remaining.isEmpty { super.pressesCancelled(remaining, with: event) }
    }

    /// Meneruskan tombol fisik ke event JS keydown / keyup. Mengembalikan tombol yang tidak ditangani.
    private func forwardPresses(_ presses: Set<UIPress>, isDown: Bool) -> Set<UIPress> {
        var unhandled = Set<UIPress>()

        for press in presses {
            guard let key = press.key, let info = CraftKeyMap.info(for: key) else {
                unhandled.insert(press)
                continue
            }
            let hid = Int(key.keyCode.rawValue)
            let flags = key.modifierFlags

            if isDown {
                // Sedang mengetik di <input>/<textarea>: biarkan WebKit menanganinya
                if isTextInputFocused {
                    unhandled.insert(press)
                    continue
                }
                // Tombol ini baru saja dikirim lewat UIKeyCommand: jangan kirim dobel
                if let t = recentKeyCommandAt[info.code], CACurrentMediaTime() - t < 0.15 {
                    continue
                }
                let isRepeat = !heldKeyCodes.insert(hid).inserted
                sendKey(type: "keydown", info: info, flags: flags, isRepeat: isRepeat)
            } else {
                if heldKeyCodes.contains(hid) {
                    heldKeyCodes.remove(hid)
                    sendKey(type: "keyup", info: info, flags: flags, isRepeat: false)
                } else if isTextInputFocused {
                    unhandled.insert(press)
                }
                // else: tombol sudah ditangani UIKeyCommand (tap = keydown + keyup), abaikan
            }
        }
        return unhandled
    }

    private func sendKey(type: String, info: CraftDOMKey, flags: UIKeyModifierFlags, isRepeat: Bool) {
        guard let webView = webView else { return }
        let args: [String: Any] = [
            "type": type,
            "key": info.key,
            "code": info.code,
            "keyCode": info.keyCode,
            "location": info.location,
            "ctrl": flags.contains(.control),
            "shift": flags.contains(.shift),
            "alt": flags.contains(.alternate),
            "meta": flags.contains(.command),
            "isRepeat": isRepeat
        ]
        webView.callAsyncJavaScript(
            "if (window.__craftKey) { window.__craftKey(type, key, code, keyCode, location, ctrl, shift, alt, meta, isRepeat); }",
            arguments: args,
            in: nil,
            in: .page,
            completionHandler: nil
        )
    }

    private func releaseAllHeldKeys() {
        heldKeyCodes.removeAll()
        webView?.evaluateJavaScript("if (window.__craftReleaseKeys) { window.__craftReleaseKeys(); }", completionHandler: nil)
    }

    // MARK: - Keyboard fisik: UIKeyCommand (kombinasi Ctrl / Cmd / Alt / Shift, huruf, panah)

    /// Dibuat sekali. Prioritas atas perilaku sistem (iOS 15+) supaya Cmd+Z, Ctrl+K, panah, Tab, dll.
    /// tidak dibajak sistem iPadOS. Cmd/Ctrl+V sengaja tidak didaftarkan agar tempel native tetap jalan.
    private lazy var hardwareKeyCommands: [UIKeyCommand] = buildKeyCommands()

    override var keyCommands: [UIKeyCommand]? {
        // Saat mengetik di <input>/<textarea> semua tombol dibiarkan native
        if isTextInputFocused { return nil }
        return hardwareKeyCommands
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(handleKeyCommand(_:)) {
            return !isTextInputFocused
        }
        return super.canPerformAction(action, withSender: sender)
    }

    private func buildKeyCommands() -> [UIKeyCommand] {
        let action = #selector(handleKeyCommand(_:))
        var commands: [UIKeyCommand] = []

        func add(_ input: String, _ flags: UIKeyModifierFlags) {
            let command = UIKeyCommand(input: input, modifierFlags: flags, action: action)
            if #available(iOS 15.0, *) {
                command.wantsPriorityOverSystemBehavior = true
            }
            commands.append(command)
        }

        let combos: [UIKeyModifierFlags] = [
            [], [.shift],
            [.control], [.command], [.alternate],
            [.control, .shift], [.command, .shift], [.alternate, .shift],
            [.control, .alternate], [.command, .alternate], [.control, .command]
        ]

        // Huruf, angka, tanda baca: termasuk shortcut alat V, A, P, Q, K, S, T, J
        var textInputs = "abcdefghijklmnopqrstuvwxyz0123456789".map { String($0) }
        textInputs += ["-", "=", "[", "]", "\\", ";", "'", ",", ".", "/", "`"]
        for input in textInputs {
            for flags in combos {
                if input == "v" && (flags.contains(.command) || flags.contains(.control)) { continue }
                add(input, flags)
            }
        }

        // Panah: dengan semua kombinasi modifier
        let arrows = [
            UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow,
            UIKeyCommand.inputLeftArrow, UIKeyCommand.inputRightArrow
        ]
        for input in arrows {
            for flags in combos { add(input, flags) }
        }

        // Tab dan Escape (rawan dibajak sistem fokus UIKit)
        add("\t", [])
        add("\t", [.shift])
        add(UIKeyCommand.inputEscape, [])

        return commands
    }

    @objc private func handleKeyCommand(_ command: UIKeyCommand) {
        guard !isTextInputFocused,
              let input = command.input,
              let info = CraftKeyMap.info(forCommandInput: input, flags: command.modifierFlags) else { return }

        let flags = command.modifierFlags
        recentKeyCommandAt[info.code] = CACurrentMediaTime()

        // UIKeyCommand hanya memberi satu aksi (tanpa lepas tombol): kirim keydown lalu keyup
        sendKey(type: "keydown", info: info, flags: flags, isRepeat: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            self?.sendKey(type: "keyup", info: info, flags: flags, isRepeat: false)
        }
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
        releaseAllHeldKeys()
    }

    @objc private func appDidEnterBackground() {
        saveLastRoute()
    }

    @objc private func appDidReceiveMemoryWarning() {
        saveLastRoute()
    }

    // MARK: - Muat halaman (skema kustom atau server lokal)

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
        if Self.usesCustomScheme {
            loadFromScheme()
            return
        }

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

    /// Mode skema kustom: app://localhost/<rute terakhir>
    private func loadFromScheme() {
        DispatchQueue.main.async {
            guard let handler = self.schemeHandler else {
                self.showError("Missing bundled 'www' directory inside the app bundle.")
                return
            }

            let saved = UserDefaults.standard.string(forKey: Keys.lastRelativeURL) ?? "/index.html"
            var relative = saved.hasPrefix("/") ? saved : "/index.html"
            // Rute tersimpan harus menunjuk ke file yang benar-benar ada di www
            let pathOnly = URLComponents(string: relative)?.path ?? "/index.html"
            if !handler.hasResource(atPath: pathOnly) { relative = "/index.html" }

            let base = "\(CraftBundleSchemeHandler.scheme)://\(CraftBundleSchemeHandler.host)"
            let url = URL(string: base + relative) ?? URL(string: base + "/index.html")!
            self.webView.load(URLRequest(url: url, cachePolicy: .useProtocolCachePolicy))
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

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // Halaman baru: tidak ada elemen teks yang fokus
        isTextInputFocused = false
        heldKeyCodes.removeAll()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        connectRetryCount = 0
        saveLastRoute()
        focusWebViewForKeyboard()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if Self.usesCustomScheme {
            if !didShowLoadError {
                didShowLoadError = true
                showError("Failed to load app: \(error.localizedDescription)")
            }
            return
        }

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
        } else if Self.usesCustomScheme {
            loadFromScheme()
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

    /// Link target=_blank / window.open: buka di Safari, bukan di dalam wrapper.
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" || scheme == "mailto" {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
        return nil
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        switch message.name {
        case "craftSaveFile":
            handleSaveFile(message.body)
        case "craftInputFocus":
            if let body = message.body as? [String: Any], let typing = body["typing"] as? Bool {
                setTextInputFocused(typing)
            }
        default:
            break
        }
    }

    // MARK: - Ekspor file native (simpan ke aplikasi Files iPadOS)

    private func handleSaveFile(_ body: Any) {
        guard let dict = body as? [String: Any],
              let filename = dict["filename"] as? String,
              let base64 = dict["base64"] as? String,
              let fileData = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
            return
        }

        let safeName = filename.isEmpty ? "Untitled" : (filename as NSString).lastPathComponent
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("craft-export-\(UUID().uuidString)", isDirectory: true)
        let tempURL = directory.appendingPathComponent(safeName)

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try fileData.write(to: tempURL, options: .atomic)
            cleanupPendingExport()
            pendingExportDirectory = directory

            let picker = UIDocumentPickerViewController(forExporting: [tempURL], asCopy: true)
            picker.delegate = self
            picker.modalPresentationStyle = .formSheet
            topPresenter().present(picker, animated: true)
        } catch {
            showError("Could not save file: \(error.localizedDescription)")
        }
    }

    private func cleanupPendingExport() {
        if let directory = pendingExportDirectory {
            try? FileManager.default.removeItem(at: directory)
            pendingExportDirectory = nil
        }
    }

    // MARK: - Impor file: WKUIDelegate runOpenPanel -> UIDocumentPickerViewController (asCopy)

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
        if let handler = openPanelCompletion {
            openPanelCompletion = nil
            handler(urls)
        } else {
            cleanupPendingExport()
        }
        refocusSoon()
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        if let handler = openPanelCompletion {
            openPanelCompletion = nil
            handler(nil)
        } else {
            cleanupPendingExport()
        }
        refocusSoon()
    }

    // MARK: - Roda mouse / trackpad -> WheelEvent di <canvas>

    /// UIPanGestureRecognizer hanya menerima gulir tidak langsung (roda mouse / trackpad) karena
    /// allowedTouchTypes kosong, sehingga jari & Apple Pencil tidak ikut terbaca di sini.
    /// Delta dan posisi kursor diteruskan ke JavaScript, yang membentuk WheelEvent di <canvas>.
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

    /// Cubit di trackpad -> zoom. Cubit dua jari di layar ditangani script sentuhan di halaman.
    @objc private func handleTrackpadPinch(_ gr: UIPinchGestureRecognizer) {
        guard let webView = webView else { return }
        if gr.numberOfTouches >= 2 {
            gr.scale = 1
            return
        }
        guard gr.state == .changed else { return }

        let ratio = Double(gr.scale)
        gr.scale = 1
        guard ratio > 0, ratio != 1 else { return }

        let loc = gr.location(in: webView)
        let r = String(format: "%.5f", ratio)
        let px = String(format: "%.1f", Double(loc.x))
        let py = String(format: "%.1f", Double(loc.y))
        let js = "if (window.__craftNativePinch) { window.__craftNativePinch(\(r), \(px), \(py)); }"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - Klik kanan (secondary click)

    @objc private func handleSecondaryClick(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended, let webView = webView else { return }
        let loc = gr.location(in: webView)
        let px = String(format: "%.1f", Double(loc.x))
        let py = String(format: "%.1f", Double(loc.y))
        // Tunda sedikit: bila WebKit sudah mengirim pointerdown button 2 sendiri, JS melewati kiriman ini
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            let js = "if (window.__craftSecondaryClick) { window.__craftSecondaryClick(\(px), \(py)); }"
            self?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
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
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in
            completionHandler()
            self?.refocusSoon()
        })
        topPresenter().present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            completionHandler(false)
            self?.refocusSoon()
        })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in
            completionHandler(true)
            self?.refocusSoon()
        })
        topPresenter().present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            completionHandler(nil)
            self?.refocusSoon()
        })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in
            completionHandler(alert.textFields?.first?.text)
            self?.refocusSoon()
        })
        topPresenter().present(alert, animated: true)
    }

    private func showError(_ text: String) {
        DispatchQueue.main.async {
            let title = (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String) ?? "Craft iPad Wrapper"
            let alert = UIAlertController(title: title, message: text, preferredStyle: .alert)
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

    // MARK: - Injected: jembatan input (keyboard fisik, roda mouse, cubit trackpad, klik kanan, stylus)

    private static let inputBridgeJS = #"""
    (function() {
        if (window.__craftInputBridgeInstalled) return;
        window.__craftInputBridgeInstalled = true;

        // ----- Opsi -----
        // UA diset ke macOS, jadi egui memakai Cmd untuk shortcut. true: Ctrl+tombol juga dianggap Cmd+tombol.
        var CTRL_AS_COMMAND = true;
        // true: roda mouse selalu zoom (perilaku lama). false: roda mouse diteruskan apa adanya
        // (pan / gulir), dan zoom lewat Ctrl/Cmd + roda atau cubit trackpad.
        var SCROLL_ALWAYS_ZOOMS = false;

        function nowMs() {
            return (window.performance && performance.now) ? performance.now() : Date.now();
        }
        function canvasEl() { return document.querySelector("canvas"); }
        function isTextField(el) {
            if (!el) return false;
            var tag = (el.tagName || "").toUpperCase();
            return tag === "INPUT" || tag === "TEXTAREA" || el.isContentEditable === true;
        }
        function isTyping() { return isTextField(document.activeElement); }

        // ----- Pelacakan posisi kursor & status modifier -----
        var lastX = -1, lastY = -1;
        var nativeMods = { ctrl: false, shift: false, alt: false, meta: false };
        var heldSynthetic = {};   // code -> { key, keyCode, location } untuk tombol hasil kiriman Swift

        function readNative(e) {
            if (!e.isTrusted) return;
            nativeMods.ctrl = !!e.ctrlKey;
            nativeMods.shift = !!e.shiftKey;
            nativeMods.alt = !!e.altKey;
            nativeMods.meta = !!e.metaKey;
            if (typeof e.clientX === "number") { lastX = e.clientX; lastY = e.clientY; }
        }
        ["keydown", "keyup", "pointerdown", "pointermove", "pointerup", "mousedown", "mousemove", "mouseup"].forEach(function(t) {
            window.addEventListener(t, readNative, { capture: true, passive: true });
        });

        function heldHas(a, b) { return !!(heldSynthetic[a] || heldSynthetic[b]); }
        function currentMods() {
            return {
                ctrl: nativeMods.ctrl || heldHas("ControlLeft", "ControlRight"),
                shift: nativeMods.shift || heldHas("ShiftLeft", "ShiftRight"),
                alt: nativeMods.alt || heldHas("AltLeft", "AltRight"),
                meta: nativeMods.meta || heldHas("MetaLeft", "MetaRight")
            };
        }

        // ----- Keyboard: kirim KeyboardEvent ke <canvas> (bubbles -> document -> window) -----
        function dispatchKey(type, key, code, keyCode, location, ctrl, shift, alt, meta, isRepeat) {
            var target = canvasEl() || document.body || document.documentElement;
            if (!target) return;
            var ev = new KeyboardEvent(type, {
                key: key, code: code, location: location || 0, repeat: !!isRepeat,
                ctrlKey: !!ctrl, shiftKey: !!shift, altKey: !!alt, metaKey: !!meta,
                bubbles: true, cancelable: true, composed: true, view: window
            });
            try {
                Object.defineProperty(ev, "keyCode", { get: function() { return keyCode; } });
                Object.defineProperty(ev, "which", { get: function() { return keyCode; } });
            } catch (e) {}
            target.dispatchEvent(ev);
        }

        var nativeKeyTs = {};   // "keydown:KeyK" -> waktu event native terakhir

        // Event keyboard native (WebKit): jadikan satu sumber. Salin versi ternormalisasi (Ctrl -> juga Cmd),
        // blok yang asli. Saat mengetik di <input>/<textarea> semuanya dibiarkan native.
        function onNativeKey(e) {
            if (!e.isTrusted) return;
            nativeKeyTs[e.type + ":" + (e.code || "")] = nowMs();
            if (isTyping()) return;

            var k = (e.key || "").toLowerCase();
            var clip = (e.ctrlKey || e.metaKey) && !e.altKey && (k === "c" || k === "v" || k === "x");
            if (clip && e.metaKey) return;          // Cmd+C/V/X: biarkan native utuh (salin / tempel)

            e.stopImmediatePropagation();
            if (!clip) e.preventDefault();          // Ctrl+C/V/X: aksi bawaan (clipboard) tetap boleh jalan
            dispatchKey(e.type, e.key, e.code, e.keyCode, e.location,
                        e.ctrlKey, e.shiftKey, e.altKey,
                        e.metaKey || (CTRL_AS_COMMAND && e.ctrlKey), e.repeat);
        }
        window.addEventListener("keydown", onNativeKey, { capture: true, passive: false });
        window.addEventListener("keyup", onNativeKey, { capture: true, passive: false });

        // Dipanggil dari Swift (pressesBegan / pressesEnded / UIKeyCommand). Dilewati bila WebKit sudah
        // mengirim event yang sama secara native (mencegah dobel).
        window.__craftKey = function(type, key, code, keyCode, location, ctrl, shift, alt, meta, isRepeat) {
            if (isTyping()) return false;
            var ts = nativeKeyTs[type + ":" + code];
            if (ts && (nowMs() - ts) < 150) return false;

            if (type === "keydown") {
                heldSynthetic[code] = { key: key, keyCode: keyCode, location: location };
            } else {
                delete heldSynthetic[code];
            }
            dispatchKey(type, key, code, keyCode, location, ctrl, shift, alt,
                        meta || (CTRL_AS_COMMAND && ctrl), isRepeat);
            return true;
        };

        // Lepas semua tombol yang masih "tertekan" (fokus hilang / app ke latar belakang)
        window.__craftReleaseKeys = function() {
            Object.keys(heldSynthetic).forEach(function(code) {
                var h = heldSynthetic[code];
                dispatchKey("keyup", h.key, code, h.keyCode, h.location, false, false, false, false, false);
            });
            heldSynthetic = {};
            nativeMods = { ctrl: false, shift: false, alt: false, meta: false };
        };
        window.addEventListener("blur", function() { window.__craftReleaseKeys(); });
        document.addEventListener("visibilitychange", function() {
            if (document.visibilityState !== "visible") window.__craftReleaseKeys();
        });

        // Tombol bantu di toolbar (Undo / Redo / Delete): tap keydown + keyup, Ctrl+Cmd bersama
        window.__craftSynthTap = function(key, code, keyCode, cmd, shift) {
            dispatchKey("keydown", key, code, keyCode, 0, cmd, shift, false, cmd, false);
            setTimeout(function() {
                dispatchKey("keyup", key, code, keyCode, 0, cmd, shift, false, cmd, false);
            }, 20);
        };

        // ----- Pelacakan fokus <input>/<textarea> -> Swift (mode tombol pintasan vs mengetik) -----
        var lastTyping = false;
        function notifyTyping() {
            var t = isTyping();
            if (t === lastTyping) return;
            lastTyping = t;
            try {
                window.webkit.messageHandlers.craftInputFocus.postMessage({ typing: t });
            } catch (e) {}
        }
        document.addEventListener("focusin", notifyTyping, true);
        document.addEventListener("focusout", function() { setTimeout(notifyTyping, 0); }, true);

        // ----- Roda mouse & cubit trackpad -> WheelEvent di <canvas> -----
        var lastNativeZoomWheel = 0;

        // Wheel native tanpa Ctrl/Cmd diblokir: gulir datang dari jembatan native (Swift) sehingga tidak dobel.
        window.addEventListener("wheel", function(e) {
            if (!e.isTrusted) return;
            if (e.ctrlKey || e.metaKey) { lastNativeZoomWheel = nowMs(); return; }
            e.preventDefault();
            e.stopImmediatePropagation();
        }, { capture: true, passive: false });

        function emitWheel(dx, dy, x, y, o) {
            // WebKit sudah mengirim zoom (Ctrl+wheel) sendiri barusan: jangan dobel
            if ((o.ctrl || o.meta) && (nowMs() - lastNativeZoomWheel) < 150) return;

            var px = (x >= 0) ? x : lastX;
            var py = (y >= 0) ? y : lastY;
            if (px < 0 || py < 0) { px = window.innerWidth / 2; py = window.innerHeight / 2; }

            var target = canvasEl() || document.elementFromPoint(px, py) || document.body;
            if (!target) return;
            target.dispatchEvent(new WheelEvent("wheel", {
                deltaX: dx, deltaY: dy, deltaMode: 0,
                ctrlKey: !!o.ctrl, metaKey: !!o.meta, altKey: !!o.alt, shiftKey: !!o.shift,
                clientX: px, clientY: py,
                bubbles: true, cancelable: true, composed: true, view: window
            }));
        }

        // Dari UIPanGestureRecognizer (roda mouse / gulir dua jari di trackpad)
        window.__craftNativeScroll = function(dx, dy, x, y) {
            var m = currentMods();
            var zoomLike = SCROLL_ALWAYS_ZOOMS || m.ctrl || m.meta;
            emitWheel(dx, dy, x, y, { ctrl: zoomLike, meta: zoomLike, alt: m.alt, shift: m.shift });
        };

        // Dari UIPinchGestureRecognizer (cubit trackpad). ratio = perubahan skala sejak event terakhir.
        // eframe memperlakukan ctrl+wheel "palsu" sebagai pinch dengan faktor exp(0.01 * -deltaY).
        window.__craftNativePinch = function(ratio, x, y) {
            if (!(ratio > 0)) return;
            emitWheel(0, -100 * Math.log(ratio), x, y, { ctrl: true, meta: false, alt: false, shift: false });
        };

        // ----- Klik kanan -----
        var lastNativeSecondary = 0;
        function markSecondary(e) {
            if (e.isTrusted && e.button === 2) lastNativeSecondary = nowMs();
        }
        window.addEventListener("pointerdown", markSecondary, true);
        window.addEventListener("mousedown", markSecondary, true);

        // Tidak ada menu pop-up / callout bawaan Safari; event tetap sampai ke aplikasi
        window.addEventListener("contextmenu", function(e) {
            if (e.isTrusted) lastNativeSecondary = nowMs();
            e.preventDefault();
        }, { capture: true, passive: false });

        // Dari Swift (UITapGestureRecognizer buttonMaskRequired = .secondary). Dipakai hanya bila WebKit
        // tidak mengirim pointerdown button 2 / contextmenu sendiri.
        window.__craftSecondaryClick = function(x, y) {
            if ((nowMs() - lastNativeSecondary) < 700) return false;
            var target = canvasEl() || document.elementFromPoint(x, y) || document.body;
            if (!target) return false;
            var m = currentMods();
            var base = {
                bubbles: true, cancelable: true, composed: true, view: window,
                clientX: x, clientY: y, screenX: x, screenY: y,
                button: 2, buttons: 2,
                ctrlKey: m.ctrl, shiftKey: m.shift, altKey: m.alt, metaKey: m.meta
            };
            var ptr = { pointerId: 1, pointerType: "mouse", isPrimary: true };
            function pe(type, extra) {
                var o = {};
                for (var k in base) o[k] = base[k];
                for (var p in ptr) o[p] = ptr[p];
                for (var q in extra) o[q] = extra[q];
                return new PointerEvent(type, o);
            }
            function me(type, extra) {
                var o = {};
                for (var k in base) o[k] = base[k];
                for (var q in extra) o[q] = extra[q];
                return new MouseEvent(type, o);
            }
            target.dispatchEvent(pe("pointerdown", {}));
            target.dispatchEvent(me("mousedown", {}));
            target.dispatchEvent(me("contextmenu", {}));
            setTimeout(function() {
                target.dispatchEvent(pe("pointerup", { buttons: 0 }));
                target.dispatchEvent(me("mouseup", { buttons: 0 }));
            }, 30);
            return true;
        };

        // ----- Stylus (Apple Pencil): PointerEvent tetap sampai ke aplikasi; MouseEvent ikut dikirim -----
        // untuk aplikasi yang hanya mendengarkan mousedown / mousemove / mouseup.
        var penTarget = null;

        function mouseInit(e, buttons) {
            return {
                bubbles: true, cancelable: true, composed: true, view: window,
                clientX: e.clientX, clientY: e.clientY, screenX: e.screenX, screenY: e.screenY,
                button: 0, buttons: buttons, detail: 1,
                ctrlKey: e.ctrlKey, shiftKey: e.shiftKey, altKey: e.altKey, metaKey: e.metaKey
            };
        }

        window.addEventListener("pointerdown", function(e) {
            if (!e.isTrusted || e.pointerType !== "pen" || e.button > 0) return;
            var t = document.elementFromPoint(e.clientX, e.clientY) || document.body;
            if (!t || isTextField(t)) return;      // input teks tetap memakai perilaku native

            // preventDefault mencegah mouse kompatibilitas ganda dan seleksi teks.
            // Tanpa stopPropagation: PointerEvent tetap sampai ke aplikasi.
            e.preventDefault();
            penTarget = t;
            if (window.__craftFocusCanvas) window.__craftFocusCanvas();
            t.dispatchEvent(new MouseEvent("mousedown", mouseInit(e, 1)));
        }, true);

        window.addEventListener("pointermove", function(e) {
            if (!e.isTrusted || e.pointerType !== "pen" || !penTarget) return;
            penTarget.dispatchEvent(new MouseEvent("mousemove", mouseInit(e, 1)));
        }, true);

        function endPen(e) {
            if (!e.isTrusted || e.pointerType !== "pen" || !penTarget) return;
            var t = penTarget;
            penTarget = null;
            t.dispatchEvent(new MouseEvent("mouseup", mouseInit(e, 0)));
        }
        window.addEventListener("pointerup", endPen, true);
        window.addEventListener("pointercancel", endPen, true);
    })();
    """#

    // MARK: - Injected: Stylus / sentuhan CSS (touch-action, seleksi, callout)

    private static let stylusCSSJS = #"""
    (function() {
        if (document.getElementById("craft-stylus-css")) return;
        var s = document.createElement("style");
        s.id = "craft-stylus-css";
        s.textContent =
            "html, body, canvas, svg { touch-action: none; -webkit-user-select: none; user-select: none;" +
            " -webkit-touch-callout: none; -webkit-tap-highlight-color: transparent; }" +
            " canvas { outline: none; }" +
            " input, textarea, [contenteditable=\"true\"] { -webkit-user-select: text; user-select: text; }";
        (document.head || document.documentElement).appendChild(s);
    })();
    """#

    // MARK: - Injected iPadOS Desktop Bridge (ekspor file + toolbar bantu sentuh / Pencil)

    private static let injectedDesktopBridgeJS = #"""
    (function() {
        // 1. Ubah Blob menjadi Base64 lalu kirim ke Swift (UIDocumentPickerViewController -> aplikasi Files)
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

        // 2. Tangkap <a download="nama" href="blob:..."> yang dipakai rfd / eframe di WebAssembly
        //    (.anicraft, .gif, .png, .svg, .json, ...), baik lewat a.click() maupun klik biasa.
        const originalClick = HTMLAnchorElement.prototype.click;

        function handleDownloadAnchor(a) {
            if (!a || a.__craftBypass) return false;
            const href = a.href || "";
            if (!a.hasAttribute("download")) return false;
            if (!(href.startsWith("blob:") || href.startsWith("data:"))) return false;

            const fname = a.getAttribute("download") || "document";
            fetch(href)
                .then(function(r) { return r.blob(); })
                .then(function(blob) { sendBlobToNativeFiles(blob, fname); })
                .catch(function() {
                    a.__craftBypass = true;
                    try { originalClick.call(a); } finally { a.__craftBypass = false; }
                });
            return true;
        }

        HTMLAnchorElement.prototype.click = function() {
            if (handleDownloadAnchor(this)) return;
            return originalClick.apply(this, arguments);
        };

        document.addEventListener("click", function(e) {
            const a = (e.target && e.target.closest) ? e.target.closest("a") : null;
            if (a && handleDownloadAnchor(a)) {
                e.preventDefault();
                e.stopImmediatePropagation();
            }
        }, true);

        // 3. Polyfill window.showSaveFilePicker agar aplikasi yang memakai File System Access API
        //    menyimpan lewat aplikasi Files iPadOS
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

        // 4. Kunci viewport + toolbar bantu (Undo / Redo / Delete / Right-Click / Keyboard / Reload)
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

            // Kirim tombol pintasan lewat jembatan input (satu kali keydown + keyup di <canvas>)
            function sendKeyShortcut(key, code, keyCode, ctrlOrCmd, shift) {
                if (window.__craftSynthTap) {
                    window.__craftSynthTap(key, code, keyCode, Boolean(ctrlOrCmd), Boolean(shift));
                    return;
                }
                const opts = {
                    key: key, code: code, keyCode: keyCode, which: keyCode,
                    ctrlKey: Boolean(ctrlOrCmd), metaKey: Boolean(ctrlOrCmd), shiftKey: Boolean(shift),
                    bubbles: true, cancelable: true
                };
                const target = document.querySelector("canvas") || document.body;
                target.dispatchEvent(new KeyboardEvent("keydown", opts));
                setTimeout(function() { target.dispatchEvent(new KeyboardEvent("keyup", opts)); }, 20);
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
                <button id="craft-reload-btn" class="helper-btn" title="Reload / Fetch Latest Cloud Update">🔄</button>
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

            // Keyboard virtual HANYA muncul lewat tombol ini (atau saat <input>/<textarea> diketuk)
            kbBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                let input = document.getElementById("craft-kb-input");
                if (!input) {
                    input = document.createElement("input");
                    input.id = "craft-kb-input";
                    input.type = "text";
                    input.style.cssText = "position:fixed;opacity:0;pointer-events:none;left:0;top:0;width:1px;height:1px;";
                    document.body.appendChild(input);
                }
                if (document.activeElement === input) {
                    input.blur();
                } else {
                    input.focus();
                }
            });

            reloadBtn.addEventListener("pointerdown", function(e) {
                e.stopPropagation();
                const title = (document.title || "").toLowerCase().replace(/[^a-z0-9]/g, "");
                // Mode server lokal (http://127.0.0.1): ambil update cloud. Mode app://localhost: muat ulang lokal.
                if (location.protocol === "http:" && navigator.onLine && title) {
                    window.location.replace("https://milanista86.github.io/craft-ipad-apps/" + title + "/?ipa=1&v=" + Date.now());
                } else {
                    window.location.reload();
                }
            });

            // Ubah ketukan "armed" di canvas menjadi klik kanan desktop (button 2)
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
