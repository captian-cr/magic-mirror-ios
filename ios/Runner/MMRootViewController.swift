import UIKit
import AVFoundation
import WebKit
import MetalKit

/// Magic Mirror iOS 主控制器（对齐 Android 应用内版 v1.7.9）：
/// 底层常驻 MTKView 原生美颜预览 → 上层透明 WKWebView 生成引擎（nativeBeauty:true，
/// 从 /beauty-h264 拉原生 H.264 外部视频轨）；封面/叠加/抽屉全部原生 UIKit。
final class MMRootViewController: UIViewController,
    AVCaptureVideoDataOutputSampleBufferDelegate,
    WKScriptMessageHandler,
    MMDrawerDelegate,
    UIImagePickerControllerDelegate,
    UINavigationControllerDelegate {

    private let prefs = UserDefaults.standard
    private let server = LocalAssetServer()
    private var nativePipeline: NativeBeautyPipeline?
    private var previewView: MTKView?
    private var webView: WKWebView?
    private var coverView: UIView?
    private var overlay: UIView?
    private var drawer: MMDrawer?
    private var overlayViews: [UIView] = []
    private var creditsLabel: UILabel?
    private var pauseButton: UIButton?
    private var bottomLabel: UILabel?
    private var refLabel: UILabel?
    private var refThumb: UIImageView?

    private var ratio = "portrait"
    private var model = "x2.2"
    private var apiKey = ""
    private var presets: [[String: Any]] = []
    private var models: [[String: Any]] = []
    private var modeIdx = 0
    private var presetIndex = -1
    private var refX: CGFloat = 0.04
    private var refY: CGFloat = -1
    private var cleanMode = true
    private var paused = false
    private var draggingRef = false
    private var customRefCounter = 0
    private var started = false

    private var targetW: Int { ratio == "landscape" ? 1920 : 1080 }
    private var targetH: Int { ratio == "landscape" ? 1080 : 1920 }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        ratio = prefs.string(forKey: "ratio") ?? "portrait"
        model = prefs.string(forKey: "model") ?? "x2.2"
        apiKey = prefs.string(forKey: "apiKey") ?? ""
        refX = prefs.object(forKey: "refX") as? CGFloat ?? 0.04
        refY = prefs.object(forKey: "refY") as? CGFloat ?? -1
        loadPresets()
        _ = server.start()
        server.statusJSON = { [weak self] in self?.nativePipeline?.statusJSON() ?? "{\"encoder\":\"none\",\"processorReady\":false}" }
        server.onReleaseNativeBeauty = { [weak self] in self?.stopNativePipeline() }
        buildCover()
    }

    override var prefersStatusBarHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        ratio == "landscape" ? .landscape : .portrait
    }

    private func loadPresets() {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("web/presets.json"),
              let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        presets = obj["modes"] as? [[String: Any]] ?? []
        models = obj["models"] as? [[String: Any]] ?? []
    }

    // MARK: - 封面
    private func buildCover() {
        let cover = MMGlowView(frame: view.bounds)
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        cover.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: cover.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: cover.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: cover.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: cover.trailingAnchor, constant: -24),
        ])
        let title = UILabel()
        title.text = "Magic Mirror"
        title.font = .boldSystemFont(ofSize: 30)
        let grad = CAGradientLayer()
        grad.colors = [UIColor(red: 0x7d/255, green: 0x8b/255, blue: 0xff/255, alpha: 1).cgColor,
                       UIColor(red: 0xb3/255, green: 0x88/255, blue: 0xff/255, alpha: 1).cgColor,
                       UIColor(red: 0x7d/255, green: 0xd3/255, blue: 0xfc/255, alpha: 1).cgColor]
        grad.startPoint = CGPoint(x: 0, y: 0.5); grad.endPoint = CGPoint(x: 1, y: 0.5)
        title.sizeToFit(); grad.frame = title.bounds; title.layer.mask = grad; title.textColor = .clear
        stack.addArrangedSubview(title)

        stack.addArrangedSubview(makeSegment("画面比例", [("portrait", "9:16 竖屏"), ("landscape", "16:9 横屏")], ratio) { [weak self] v in
            self?.ratio = v; self?.prefs.set(v, forKey: "ratio")
        })
        let modelItems = models.isEmpty ? [("x2.2","x2.2"),("x2.2-flash","x2.2-flash"),("x2.1","x2.1"),("x2.0","x2.0"),("x2.1-flash","x2.1-flash")] :
            models.compactMap { m -> (String, String)? in
                guard let id = m["id"] as? String else { return nil }
                return (id, m["label"] as? String ?? id)
            }
        stack.addArrangedSubview(makeSegment("模型", modelItems, model) { [weak self] v in
            self?.model = v; self?.prefs.set(v, forKey: "model")
        })
        let key = UITextField()
        key.placeholder = "API Key（已保存则留空）"
        key.text = apiKey
        key.textColor = .white
        key.backgroundColor = UIColor(red: 16/255, green: 18/255, blue: 25/255, alpha: 1)
        key.layer.cornerRadius = 14
        key.layer.borderWidth = 1
        key.layer.borderColor = UIColor(white: 1, alpha: 0.12).cgColor
        key.attributedPlaceholder = NSAttributedString(string: "API Key（已保存则留空）", attributes: [.foregroundColor: UIColor(red: 107/255, green: 114/255, blue: 128/255, alpha: 1)])
        key.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 12, height: 0))
        key.leftViewMode = .always
        key.font = .systemFont(ofSize: 13)
        key.widthAnchor.constraint(equalToConstant: 300).isActive = true
        key.heightAnchor.constraint(equalToConstant: 40).isActive = true
        stack.addArrangedSubview(key)

        let enter = UIButton(type: .system)
        enter.setTitle("进入", for: .normal)
        enter.titleLabel?.font = .boldSystemFont(ofSize: 15)
        enter.tintColor = .white
        enter.layer.cornerRadius = 22
        enter.clipsToBounds = true
        let eg = CAGradientLayer()
        eg.colors = [UIColor(red: 0x4f/255, green: 0x63/255, blue: 0xff/255, alpha: 1).cgColor,
                     UIColor(red: 0x7c/255, green: 0x5c/255, blue: 0xff/255, alpha: 1).cgColor,
                     UIColor(red: 0x9d/255, green: 0x6b/255, blue: 0xff/255, alpha: 1).cgColor]
        eg.frame = CGRect(x: 0, y: 0, width: 140, height: 46)
        enter.layer.insertSublayer(eg, at: 0)
        enter.widthAnchor.constraint(equalToConstant: 140).isActive = true
        enter.heightAnchor.constraint(equalToConstant: 46).isActive = true
        enter.addTarget(self, action: #selector(enterTapped(_:)), for: .touchUpInside)
        stack.addArrangedSubview(enter)
        coverView = cover
        view.addSubview(cover)
    }

    private func makeSegment(_ caption: String, _ items: [(String, String)], _ initial: String, _ onPick: @escaping (String) -> Void) -> MMSegBox {
        let box = MMSegBox(); box.axis = .vertical; box.alignment = .center; box.spacing = 8
        let cap = UILabel(); cap.text = caption; cap.font = .systemFont(ofSize: 12)
        cap.textColor = UIColor(white: 0.62, alpha: 1)
        box.addArrangedSubview(cap)
        let row = UIStackView(); row.axis = .horizontal; row.spacing = 7
        var buttons: [UIButton] = []
        for (value, text) in items {
            let b = UIButton(type: .system)
            b.setTitle(text, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 11)
            b.tag = buttons.count
            b.layer.cornerRadius = 15
            b.contentEdgeInsets = UIEdgeInsets(top: 7, left: 11, bottom: 7, right: 11)
            buttons.append(b); row.addArrangedSubview(b)
        }
        func paint(_ selected: String) {
            for (i, b) in buttons.enumerated() {
                let on = items[i].0 == selected
                b.backgroundColor = on ? UIColor(red: 91/255, green: 108/255, blue: 255/255, alpha: 0.20) : UIColor(red: 16/255, green: 18/255, blue: 25/255, alpha: 1)
                b.layer.borderWidth = on ? 2 : 1
                b.layer.borderColor = on ? UIColor(red: 91/255, green: 108/255, blue: 255/255, alpha: 1).cgColor : UIColor(white: 1, alpha: 0.12).cgColor
                b.tintColor = on ? UIColor(red: 244/255, green: 245/255, blue: 248/255, alpha: 1) : UIColor(red: 154/255, green: 160/255, blue: 174/255, alpha: 1)
            }
        }
        paint(initial)
        box.items = items; box.onPick = onPick; box.paint = paint
        box.addArrangedSubview(row)
        for b in buttons { b.addTarget(self, action: #selector(segTapped(_:)), for: .touchUpInside) }
        return box
    }

    @objc private func segTapped(_ sender: UIButton) {
        guard let box = sender.superview?.superview as? MMSegBox,
              sender.tag < box.items.count else { return }
        box.paint?(box.items[sender.tag].0)
        box.onPick?(box.items[sender.tag].0)
    }

    @objc private func enterTapped(_ sender: UIButton) {
        if let stack = coverView?.subviews.first as? UIStackView,
           let keyField = stack.arrangedSubviews.compactMap({ $0 as? UITextField }).first {
            let typed = keyField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !typed.isEmpty { apiKey = typed; prefs.set(typed, forKey: "apiKey") }
        }
        coverView?.removeFromSuperview()
        coverView = nil
        enterLive()
    }

    // MARK: - 直播：原生美颜预览常驻 + 透明 WKWebView 引擎
    private func enterLive() {
        started = true
        if let scene = view.window?.windowScene, #available(iOS 16.0, *) {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: ratio == "landscape" ? .landscape : .portrait)) { _ in }
        }
        let mt = MTKView(frame: view.bounds)
        mt.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mt.isOpaque = false
        mt.backgroundColor = .black
        view.insertSubview(mt, at: 0)
        previewView = mt
        let pipeline = NativeBeautyPipeline(hub: server.beautyHub, previewView: mt, width: targetW, height: targetH)
        nativePipeline = pipeline
        pipeline.start()
        startEngine()
        buildOverlay()
        buildDrawer()
    }

    private func stopNativePipeline() {
        nativePipeline?.stop()
        nativePipeline = nil
        previewView?.removeFromSuperview()
        previewView = nil
        if started {
            nativePipeline = NativeBeautyPipeline(hub: server.beautyHub, previewView: {
                let mt = MTKView(frame: view.bounds)
                mt.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                mt.isOpaque = false
                view.insertSubview(mt, at: 0)
                previewView = mt
                return mt
            }(), width: targetW, height: targetH)
            nativePipeline?.start()
        }
    }

    private func startEngine() {
        let config = WKWebViewConfiguration()
        let content = WKUserContentController()
        content.add(self, name: "mmBridge")
        config.userContentController = content
        let wv = WKWebView(frame: view.bounds, configuration: config)
        wv.backgroundColor = .clear
        wv.isOpaque = false
        wv.scrollView.isScrollEnabled = false
        wv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(wv)
        webView = wv

        let escapedKey = apiKey.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let cfg = "window.__MM_CONFIG__={\"apiKey\":\"\(escapedKey)\",\"model\":\"\(model)\"," +
            "\"width\":\(targetW),\"height\":\(targetH),\"fps\":30,\"port\":\(server.port),\"nativeBeauty\":true};"
        let base = "http://127.0.0.1:\(server.port)/engine.html"
        let html = "<!doctype html><html><head><meta charset='utf-8'>" +
            "<meta name='viewport' content='width=device-width,initial-scale=1'>" +
            "<style>html,body{margin:0;background:transparent;overflow:hidden}" +
            "#gen{position:fixed;inset:0;width:100%;height:100%;background:transparent;opacity:0;transition:opacity .18s}" +
            "#gen div,#gen video{background-color:transparent!important;object-fit:cover!important;width:100%;height:100%}" +
            "</style></head><body><script>\(cfg)</script><script src='http://127.0.0.1:\(server.port)/engine.js'></script></body></html>"
        wv.loadHTMLString(html, baseURL: URL(string: base))
    }

    // MARK: - 极简叠加层 + 手势
    private func buildOverlay() {
        let ov = UIView(frame: view.bounds)
        ov.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        ov.backgroundColor = .clear
        view.addSubview(ov)
        overlay = ov

        let credits = makeSmallLabel("积分 —", size: 11)
        credits.frame = CGRect(x: 16, y: 12, width: 110, height: 24)
        ov.addSubview(credits); creditsLabel = credits; overlayViews.append(credits)

        let pause = UIButton(type: .system)
        pause.setTitle("Ⅱ", for: .normal)
        pause.titleLabel?.font = .systemFont(ofSize: 17)
        pause.tintColor = UIColor(white: 0.95, alpha: 0.55)
        pause.frame = CGRect(x: view.bounds.width - 52, y: 10, width: 44, height: 44)
        pause.autoresizingMask = [.flexibleLeftMargin]
        pause.addTarget(self, action: #selector(onPausedTap), for: .touchUpInside)
        ov.addSubview(pause); pauseButton = pause; overlayViews.append(pause)

        let refLabel = makeSmallLabel("换装参考图", size: 10)
        refLabel.frame = CGRect(x: 16, y: view.bounds.height - 92, width: 90, height: 18)
        refLabel.autoresizingMask = [.flexibleTopMargin]
        ov.addSubview(refLabel); self.refLabel = refLabel; overlayViews.append(refLabel)

        let thumb = UIImageView(frame: CGRect(x: 16, y: view.bounds.height - 146, width: 52, height: 52))
        thumb.contentMode = .scaleAspectFill
        thumb.clipsToBounds = true
        thumb.layer.cornerRadius = 10
        thumb.alpha = 0.88
        thumb.backgroundColor = UIColor(white: 0.14, alpha: 1)
        thumb.isUserInteractionEnabled = true
        ov.addSubview(thumb); refThumb = thumb; overlayViews.append(thumb)
        thumb.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(onRefLongPress(_:))))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(onRefPan(_:)))
        pan.delegate = self
        thumb.addGestureRecognizer(pan)

        let bottom = makeSmallLabel("双击屏幕显示功能", size: 11)
        bottom.frame = CGRect(x: 0, y: view.bounds.height - 34, width: view.bounds.width, height: 20)
        bottom.autoresizingMask = [.flexibleWidth, .flexibleTopMargin]
        bottom.textAlignment = .center
        ov.addSubview(bottom); bottomLabel = bottom; overlayViews.append(bottom)

        let dbl = UITapGestureRecognizer(target: self, action: #selector(onDoubleTap))
        dbl.numberOfTapsRequired = 2
        view.addGestureRecognizer(dbl)
        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(onSwipeLeft))
        swipe.direction = .left
        view.addGestureRecognizer(swipe)
        layoutReference()
    }

    private func makeSmallLabel(_ text: String, size: CGFloat) -> UILabel {
        let l = UILabel(); l.text = text; l.font = .systemFont(ofSize: size)
        l.textColor = UIColor(white: 0.95, alpha: 0.52)
        l.layer.shadowColor = UIColor.black.cgColor; l.layer.shadowOffset = CGSize(width: 0, height: 1)
        return l
    }

    private func layoutReference() {
        guard let thumb = refThumb else { return }
        let maxX = max(0, view.bounds.width - thumb.frame.width)
        let maxY = max(0, view.bounds.height - thumb.frame.height)
        let y = refY < 0 ? max(0, view.bounds.height - 146) : refY * maxY
        thumb.frame.origin = CGPoint(x: min(max(refX * maxX, 0), maxX), y: min(max(y, 0), maxY))
    }

    @objc private func onRefLongPress(_ g: UILongPressGestureRecognizer) {
        if g.state == .began { draggingRef = true }
    }
    @objc private func onRefPan(_ g: UIPanGestureRecognizer) {
        guard draggingRef, let thumb = refThumb else { return }
        let p = g.translation(in: view)
        let maxX = max(0, view.bounds.width - thumb.frame.width)
        let maxY = max(0, view.bounds.height - thumb.frame.height)
        thumb.frame.origin = CGPoint(x: min(max(thumb.frame.origin.x + p.x, 0), maxX),
                                     y: min(max(thumb.frame.origin.y + p.y, 0), maxY))
        g.setTranslation(.zero, in: view)
        if g.state == .ended || g.state == .cancelled {
            draggingRef = false
            refX = maxX > 0 ? thumb.frame.origin.x / maxX : 0
            refY = maxY > 0 ? thumb.frame.origin.y / maxY : -1
            prefs.set(refX, forKey: "refX"); prefs.set(refY, forKey: "refY")
        }
    }

    @objc private func onPausedTap() {
        paused = !paused
        pauseButton?.setTitle(paused ? "▶" : "Ⅱ", for: .normal)
        eval("window.__mmEngine && window.__mmEngine.setPaused(\(paused))")
    }

    @objc private func onDoubleTap() {
        cleanMode = !cleanMode
        overlayViews.forEach { $0.isHidden = cleanMode }
        if cleanMode { drawer?.removeFromSuperview() }
        else if let d = drawer { view.addSubview(d) }
    }

    @objc private func onSwipeLeft() {
        guard cleanMode, modeIdx < presets.count else { return }
        let list = presets[modeIdx]["presets"] as? [[String: Any]] ?? []
        guard !list.isEmpty else { return }
        applyPreset(list[(presetIndex + 1) % list.count], mode: presets[modeIdx], index: (presetIndex + 1) % list.count)
    }

    private func buildDrawer() {
        let h = min(view.bounds.height * 0.62, 520)
        let d = MMDrawer(frame: CGRect(x: 0, y: view.bounds.height - h, width: view.bounds.width, height: h))
        d.autoresizingMask = [.flexibleWidth, .flexibleTopMargin]
        d.modes = presets
        d.beautyVals = Array(repeating: 0, count: 20)
        d.delegate = self
        drawer = d
        // 默认选虚拟试衣，与 Android 一致
        d.selectMode(key: "clothx")
    }

    // MARK: - MMDrawerDelegate
    func drawer(_ drawer: MMDrawer, didSelectPreset preset: [String: Any], mode: [String: Any], index: Int) {
        applyPreset(preset, mode: mode, index: index)
    }
    func drawerDidPickCustomRef(_ drawer: MMDrawer) {
        let pick = UIImagePickerController()
        pick.sourceType = .photoLibrary
        pick.delegate = self
        pick.allowsEditing = false
        present(pick, animated: true)
    }
    func drawer(_ drawer: MMDrawer, didSubmitPrompt prompt: String, refURL: String?) {
        paused = false; pauseButton?.setTitle("Ⅱ", for: .normal)
        let ref = refURL.map { "\"\(escape($0))\"" } ?? "undefined"
        eval("window.__mmEngine && window.__mmEngine.applyPreset({mode:'free',modeLabel:'自由输入',name:'自定义',prompt:'\(escape(prompt))',reference:\(ref),faceRestoration:false})")
        bottomLabel?.text = "自由输入 · 生成中"
    }
    func drawer(_ drawer: MMDrawer, didChangeBeauty vals: [Int], lutIndex: Int) {
        nativePipeline?.updateBeauty(vals: vals, lutIndex: lutIndex)
    }
    func drawer(_ drawer: MMDrawer, didChangeRatio landscape: Bool) {
        ratio = landscape ? "landscape" : "portrait"
        prefs.set(ratio, forKey: "ratio")
        eval("window.__mmEngine && window.__mmEngine.setRatio('\(ratio)')")
        if let scene = view.window?.windowScene, #available(iOS 16.0, *) {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscape : .portrait)) { _ in }
        }
        // 重建原生管线以匹配新画幅与方向
        stopNativePipeline()
    }
    func drawerDidClose(_ drawer: MMDrawer) {
        cleanMode = true
        overlayViews.forEach { $0.isHidden = true }
        drawer.removeFromSuperview()
    }

    private func applyPreset(_ item: [String: Any], mode: [String: Any], index: Int) {
        presetIndex = index
        modeIdx = presets.firstIndex { ($0["key"] as? String) == (mode["key"] as? String) } ?? modeIdx
        paused = false
        pauseButton?.setTitle("Ⅱ", for: .normal)
        if let s = item["thumb"] as? String, let u = URL(string: s) {
            URLSession.shared.dataTask(with: u) { [weak self] d, _, _ in
                if let d = d { DispatchQueue.main.async { self?.refThumb?.image = UIImage(data: d) } }
            }.resume()
        }
        let dict: [String: Any] = [
            "mode": mode["key"] as? String ?? "",
            "modeLabel": mode["label"] as? String ?? "",
            "name": item["name"] as? String ?? "",
            "prompt": item["prompt"] as? String ?? "",
            "reference": item["reference"] as? String ?? "",
            "faceRestoration": mode["faceRestoration"] as? Bool ?? false,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: dict),
           let json = String(data: data, encoding: .utf8) {
            eval("window.__mmEngine && window.__mmEngine.applyPreset(\(escape(json)))")
        }
        bottomLabel?.text = "\(dict["modeLabel"] as? String ?? "") · \(dict["name"] as? String ?? "")"
    }

    private func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    private func eval(_ js: String) {
        webView?.evaluateJavaScript(js) { _, err in
            if let e = err { print("[MM JS]", e.localizedDescription) }
        }
    }

    // MARK: - 自定义参考图（与 Android v1.4.3 一致：缩到 ≤1024 → 本地服务 → 云端上传）
    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picker.dismiss(animated: true)
        guard let img = info[.originalImage] as? UIImage,
              let jpeg = resizeJPEG(img, maxSide: 1024) else { return }
        customRefCounter += 1
        let id = "r\(Int(Date().timeIntervalSince1970 * 1000))-\(customRefCounter)"
        server.setCustomRef(id, data: jpeg)
        eval("window.__mmEngine && window.__mmEngine.uploadCustomRef('\(id)')")
        bottomLabel?.text = "参考图上传中…"
    }
    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { picker.dismiss(animated: true) }

    private func resizeJPEG(_ img: UIImage, maxSide: CGFloat) -> Data? {
        let s = img.size
        let scale = min(1, maxSide / max(s.width, s.height))
        let size = CGSize(width: max(1, s.width * scale), height: max(1, s.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let out = UIGraphicsImageRenderer(size: size, format: format).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
        return out.jpegData(compressionQuality: 0.88)
    }

    // MARK: - WKWebView 桥
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "mmBridge", let dict = message.body as? [String: Any], let type = dict["type"] as? String else { return }
        switch type {
        case "credits":
            if let v = dict["value"] as? NSNumber { creditsLabel?.text = "积分 \(v.intValue)" }
        case "status":
            if let s = dict["value"] as? String { bottomLabel?.text = s }
        case "onRefUploaded":
            if let json = dict["value"] as? String,
               let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
               let url = obj["url"] as? String, !url.isEmpty,
               modeIdx < presets.count {
                let mode = presets[modeIdx]
                let name = "自己的 \(customRefCounter)"
                let item: [String: Any] = ["name": name, "prompt": mode["prompt"] ?? "", "reference": url, "thumb": url]
                applyPreset(item, mode: mode, index: -1)
            } else {
                bottomLabel?.text = "参考图上传失败"
            }
        case "nativeBeautyRatio":
            if let s = dict["value"] as? String { print("[MM] native ratio", s) }
        case "releaseNativeBeauty":
            stopNativePipeline()
        default: break
        }
    }

    // MARK: - 生命周期：切后台自动暂停（停计费）
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if paused == false && started { onPausedTap() }
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let d = drawer {
            let h = min(view.bounds.height * 0.62, 520)
            d.frame = CGRect(x: 0, y: view.bounds.height - h, width: view.bounds.width, height: h)
        }
    }
    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        stopNativePipeline()
    }
}

private final class MMSegBox: UIStackView {
    var items: [(String, String)] = []
    var onPick: ((String) -> Void)?
    var paint: ((String) -> Void)?
}

extension MMRootViewController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}

/// X-Lab 封面双层径向蓝紫光晕，底层 #08090d。
private final class MMGlowView: UIView {
    override func draw(_ rect: CGRect) {
        UIColor(red: 8/255, green: 9/255, blue: 13/255, alpha: 1).setFill()
        UIRectFill(rect)
        guard rect.width > 0, rect.height > 0 else { return }
        let ctx = UIGraphicsGetCurrentContext()
        let rgb: (CGFloat, CGFloat, CGFloat, CGFloat) = (91/255, 108/255, 255/255, 0.22)
        ctx?.saveGState()
        ctx?.translateBy(x: rect.width * 0.5, y: -rect.height * 0.1)
        let rx1 = rect.width * 1.2, ry1 = rect.height * 0.7
        ctx?.scaleBy(x: 1, y: ry1 / rx1)
        drawGlow(ctx, radius: rx1, stop: 0.62, r: rgb.0, g: rgb.1, b: rgb.2, a: rgb.3)
        ctx?.restoreGState()
        ctx?.saveGState()
        ctx?.translateBy(x: rect.width, y: rect.height * 1.05)
        let rx2 = rect.width * 0.9, ry2 = rect.height * 0.6
        ctx?.scaleBy(x: 1, y: ry2 / rx2)
        drawGlow(ctx, radius: rx2, stop: 0.60, r: 139/255, g: 92/255, b: 246/255, a: 0.16)
        ctx?.restoreGState()
    }
    private func drawGlow(_ ctx: CGContext?, radius: CGFloat, stop: CGFloat, r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        guard let ctx = ctx else { return }
        let colors = [UIColor(red: r, green: g, blue: b, alpha: a).cgColor, UIColor.clear.cgColor] as CFArray
        if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, stop]) {
            ctx.drawRadialGradient(grad, startCenter: .zero, startRadius: .zero, endCenter: .zero, endRadius: radius, options: [])
        }
    }
}
