import UIKit
import WebKit

final class WebViewController: UIViewController, WKScriptMessageHandler {

    private var web: WKWebView!
    private let link = TcpLink()
    private let clicker = ClickPlayer()
    private var pageReady = false
    private var toastLabel: UILabel?

    /// 屏显行先攒着，合一次下发（一行一次 evaluateJavaScript 会把 WebView 拖卡）
    private var lineBuf: [[String: Any]] = []
    /// 最近一屏：行号 → (属性 HEX, 正文 HEX, 文本)，反底诊断用
    private var seenRows: [Int: (String, String, String)] = [:]
    private var pendingFlush: DispatchWorkItem?

    /// 注入到网页里的 window.Native：把安卓 @JavascriptInterface 的接口原样搬过来。
    /// iOS 没有 USB 串口：hasSerial 恒为 false、usbDevices 恒为空，连接方式固定走网络。
    private static let shim = """
    (function(){
      var H = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.native;
      function post(o){ if (H) { try { H.postMessage(o); } catch(e){} } }
      window.__pendantEnc = 'auto';
      window.Native = {
        ready: function(){ post({m:'ready'}); },
        connect: function(h,p){ post({m:'connect', host: String(h), port: Number(p)}); },
        connectSerial: function(){},
        hasSerial: function(){ return false; },
        usbDevices: function(){ return '[]'; },
        disconnect: function(){ post({m:'disconnect'}); },
        setKeys: function(k){ post({m:'setKeys', k: String(k)}); },
        keysUp: function(){ post({m:'keysUp'}); },
        click: function(){ post({m:'click'}); },
        vibrate: function(){ post({m:'vibrate'}); },
        soundDiag: function(){ return 'iOS AVAudioPlayer'; },
        dumpScreen: function(){ post({m:'dumpScreen'}); },
        toast: function(t){ post({m:'toast', text: String(t)}); },
        setEnc: function(e){ post({m:'setEnc', enc: String(e)}); },
        getEnc: function(){ return window.__pendantEnc || 'auto'; }
      };
    })();
    """

    override func viewDidLoad() {
        super.viewDidLoad()
        UIApplication.shared.isIdleTimerDisabled = true
        view.backgroundColor = UIColor(red: 0.13, green: 0.14, blue: 0.16, alpha: 1.0)

        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.userContentController.addUserScript(
            WKUserScript(source: Self.shim, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.userContentController.add(self, name: "native")

        web = WKWebView(frame: .zero, configuration: cfg)
        web.isOpaque = false
        web.backgroundColor = UIColor(red: 0.13, green: 0.14, blue: 0.16, alpha: 1.0)
        web.scrollView.isScrollEnabled = false
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.allowsBackForwardNavigationGestures = false
        web.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(web)
        NSLayoutConstraint.activate([
            web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            web.topAnchor.constraint(equalTo: view.topAnchor),
            web.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        bindLink()

        if let url = Bundle.main.url(forResource: "index", withExtension: "html") {
            web.loadFileURL(url, allowingReadAccessTo: Bundle.main.bundleURL)
        }
    }

    override var prefersStatusBarHidden: Bool { return true }
    override var preferredStatusBarStyle: UIStatusBarStyle { return .lightContent }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func bindLink() {
        link.onOpen = { [weak self] in
            self?.pushEvent(["t": "open"])
        }
        link.onClose = { [weak self] reason in
            self?.flushLines()
            self?.pushEvent(["t": "close", "msg": reason])
        }
        link.onLine = { [weak self] ln in
            guard let self = self else { return }
            self.seenRows[ln.row] = (ln.attrHex, ln.textHex, ln.text)
            self.lineBuf.append([
                "row": ln.row,
                "text": ln.text,
                "enc": ln.enc,
                "ok": ln.ok,
                "attr": Int(ln.attr),
                "attrHex": ln.attrHex
            ])
            self.scheduleFlush()
        }
        link.onSync = { [weak self] in
            guard let self = self else { return }
            self.flushLines()                 // 一轮结束立刻刷一次
            self.pushEvent(["t": "sync"])
        }
        link.onKeys = { [weak self] code in
            self?.pushEvent(["t": "keys", "code": code])
        }
    }

    /// 70ms 内的多行合成一次下发；一轮结束时由 onSync 立刻冲刷
    private func scheduleFlush() {
        pendingFlush?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flushLines() }
        pendingFlush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.07, execute: work)
    }

    private func flushLines() {
        pendingFlush?.cancel()
        pendingFlush = nil
        guard !lineBuf.isEmpty else { return }
        let lines = lineBuf
        lineBuf.removeAll()
        pushEvent(["t": "screen", "lines": lines])
    }

    private func pushEvent(_ dict: [String: Any]) {
        guard pageReady else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
              let json = String(data: data, encoding: .utf8) else { return }
        let js = "window.PendantNative&&window.PendantNative.onEvent(" + json + ");"
        DispatchQueue.main.async { [weak self] in
            self?.web.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    private func showToast(_ text: String) {
        toastLabel?.removeFromSuperview()
        let label = UILabel()
        label.text = text
        label.font = UIFont.systemFont(ofSize: 13)
        label.textColor = .white
        label.backgroundColor = UIColor(white: 0.1, alpha: 0.85)
        label.textAlignment = .center
        label.numberOfLines = 2
        label.layer.cornerRadius = 8
        label.layer.masksToBounds = true
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -80),
            label.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.8),
            label.heightAnchor.constraint(greaterThanOrEqualToConstant: 34)
        ])
        toastLabel = label
        UIView.animate(withDuration: 0.25, delay: 2.2, options: [], animations: {
            label.alpha = 0
        }, completion: { _ in label.removeFromSuperview() })
    }

    // MARK: - JS → Native

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == "native",
              let body = message.body as? [String: Any],
              let m = body["m"] as? String else { return }

        switch m {
        case "dumpScreen":
            var sb = ""
            if seenRows.isEmpty {
                sb = "（还没收到屏显帧）"
            } else {
                for row in seenRows.keys.sorted() {
                    if let v = seenRows[row] {
                        let txt = v.2.replacingOccurrences(of: " ", with: "_").trimmingCharacters(in: .whitespaces)
                        sb += String(format: "行%02X attr=%@\n  hex=%@\n  txt=%@\n", row, v.0, v.1, txt)
                    }
                }
            }
            pushEvent(["t": "dump", "text": sb])

        case "ready":
            pageReady = true

        case "connect":
            let host = (body["host"] as? String) ?? ""
            let port = (body["port"] as? NSNumber)?.intValue ?? 0
            if host.isEmpty || port <= 0 || port > 65535 {
                pushEvent(["t": "close", "msg": "IP 或端口不合法"])
                return
            }
            link.connect(host: host, port: port)

        case "disconnect":
            link.disconnect()

        case "setKeys":
            link.setKeys((body["k"] as? String) ?? "0000")

        case "keysUp":
            link.keysUp()

        case "click":
            clicker.play()

        case "vibrate":
            clicker.vibrate()

        case "setEnc":
            let enc = (body["enc"] as? String) ?? "auto"
            let safe = ["gbk", "shift_jis", "utf-8", "ascii"].contains(enc) ? enc : "auto"
            PendantProtocol.setPreferEnc(safe)
            UserDefaults.standard.set(safe, forKey: "pendantb.enc")
            web.evaluateJavaScript("window.__pendantEnc='\(safe)';", completionHandler: nil)

        case "toast":
            showToast((body["text"] as? String) ?? "")

        default:
            break
        }
    }
}
