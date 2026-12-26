import UIKit
import AVFoundation
import WebKit

/// 源摄像头画面始终是最底层：AVFoundation 前置摄像头走系统同一套 ISP，
/// 生成层只在真的出帧时渐显；暂停/清屏立刻回到源摄像头画面。
final class MMRootViewController: UIViewController, AVCaptureVideoDataOutputSampleBufferDelegate, WKScriptMessageHandler {
    private let prefs = UserDefaults.standard
    private let server = LocalAssetServer()
    private let cameraQueue = DispatchQueue(label: "mm.camera", qos: .userInitiated)
    private var session: AVCaptureSession?
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var webView: WKWebView?
    private var coverView: UIView?
    private var overlay: UIView?
    private var creditsLabel: UILabel?
    private var pauseButton: UIButton?
    private var bottomLabel: UILabel?
    private var refLabel: UILabel?
    private var refThumb: UIImageView?
    private var overlayViews: [UIView] = []

    private var ratio = "9:16"
    private var model = "x2.2"
    private var apiKey = ""
    private var outfitIndex = 0
    private var refX: CGFloat = 0.04
    private var refY: CGFloat = -1
    private var cleanMode = false
    private var paused = false
    private var draggingRef = false
    private var lastFrameAt: CFTimeInterval = 0
    private var frameBusy = false

    private var outfits: [[String: Any]] = []
    private var targetW: Int { ratio == "16:9" ? 1280 : 720 }
    private var targetH: Int { ratio == "16:9" ? 720 : 1280 }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        ratio = prefs.string(forKey: "ratio") ?? "9:16"
        model = prefs.string(forKey: "model") ?? "x2.2"
        apiKey = prefs.string(forKey: "apiKey") ?? ""
        outfitIndex = min(max(prefs.integer(forKey: "outfit"), 0), 11)
        refX = prefs.object(forKey: "refX") as? CGFloat ?? 0.04
        refY = prefs.object(forKey: "refY") as? CGFloat ?? -1
        loadOutfits()
        buildCover()
    }

    override var prefersStatusBarHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        ratio == "16:9" ? .landscape : .portrait
    }

    private func loadOutfits() {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("web/outfits.json"),
              let data = try? Data(contentsOf: url),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        outfits = list
    }

    // MARK: - 封面：进入前调好画面比例和模型
    private func buildCover() {
        let cover = MMGlowView(frame: view.bounds)
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 24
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
        let titleGrad = CAGradientLayer()
        titleGrad.colors = [
            UIColor(red: 0x7d/255, green: 0x8b/255, blue: 0xff/255, alpha: 1).cgColor,
            UIColor(red: 0xb3/255, green: 0x88/255, blue: 0xff/255, alpha: 1).cgColor,
            UIColor(red: 0x7d/255, green: 0xd3/255, blue: 0xfc/255, alpha: 1).cgColor,
        ]
        titleGrad.startPoint = CGPoint(x: 0, y: 0.5)
        titleGrad.endPoint = CGPoint(x: 1, y: 0.5)
        titleGrad.locations = [0, 0.55, 1]
        title.sizeToFit()
        titleGrad.frame = title.bounds
        title.layer.mask = titleGrad
        title.textColor = .clear
        stack.addArrangedSubview(title)

        stack.addArrangedSubview(makeSegment("画面比例", [("9:16", "9:16 竖屏"), ("16:9", "16:9 横屏")], ratio) { [weak self] v in
            self?.ratio = v; self?.prefs.set(v, forKey: "ratio")
        })
        stack.addArrangedSubview(makeSegment("模型", [("x2.2", "x2.2"), ("x2.2-flash", "x2.2-flash"), ("x2.1", "x2.1")], model) { [weak self] v in
            self?.model = v; self?.prefs.set(v, forKey: "model")
        })

        let key = UITextField()
        key.placeholder = "API Key（已保存则留空）"
        key.text = apiKey
        key.isSecureTextEntry = false
        key.textColor = UIColor(red: 244/255, green: 245/255, blue: 248/255, alpha: 1)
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
        let enterGrad = CAGradientLayer()
        enterGrad.colors = [
            UIColor(red: 0x4f/255, green: 0x63/255, blue: 0xff/255, alpha: 1).cgColor,
            UIColor(red: 0x7c/255, green: 0x5c/255, blue: 0xff/255, alpha: 1).cgColor,
            UIColor(red: 0x9d/255, green: 0x6b/255, blue: 0xff/255, alpha: 1).cgColor,
        ]
        enterGrad.startPoint = CGPoint(x: 0, y: 0.5)
        enterGrad.endPoint = CGPoint(x: 1, y: 0.5)
        enterGrad.frame = CGRect(x: 0, y: 0, width: 140, height: 46)
        enter.layer.insertSublayer(enterGrad, at: 0)
        enter.widthAnchor.constraint(equalToConstant: 140).isActive = true
        enter.heightAnchor.constraint(equalToConstant: 46).isActive = true
        enter.addTarget(self, action: #selector(enterTapped(_:)), for: .touchUpInside)
        stack.addArrangedSubview(enter)
        coverView = cover
        view.addSubview(cover)
    }

    private func makeSegment(_ caption: String, _ items: [(String, String)], _ initial: String, _ onPick: @escaping (String) -> Void) -> UIView {
        let box = UIStackView()
        box.axis = .vertical
        box.alignment = .center
        box.spacing = 8
        let cap = UILabel()
        cap.text = caption
        cap.font = .systemFont(ofSize: 12)
        cap.textColor = UIColor(white: 0.62, alpha: 1)
        box.addArrangedSubview(cap)
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = 8
        var buttons: [UIButton] = []
        for (value, text) in items {
            let b = UIButton(type: .system)
            b.setTitle(text, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 12)
            b.tag = buttons.count
            b.layer.cornerRadius = 16
            b.contentEdgeInsets = UIEdgeInsets(top: 7, left: 14, bottom: 7, right: 14)
            buttons.append(b)
            row.addArrangedSubview(b)
        }
        func paint(_ selected: String) {
            for (i, b) in buttons.enumerated() {
                let on = items[i].0 == selected
                b.backgroundColor = on ? UIColor(red: 91/255, green: 108/255, blue: 255/255, alpha: 0.20)
                    : UIColor(red: 16/255, green: 18/255, blue: 25/255, alpha: 1)
                b.layer.borderWidth = on ? 2 : 1
                b.layer.borderColor = on ? UIColor(red: 91/255, green: 108/255, blue: 255/255, alpha: 1).cgColor
                    : UIColor(white: 1, alpha: 0.12).cgColor
                b.tintColor = on ? UIColor(red: 244/255, green: 245/255, blue: 248/255, alpha: 1)
                    : UIColor(red: 154/255, green: 160/255, blue: 174/255, alpha: 1)
            }
        }
        paint(initial)
        for (i, b) in buttons.enumerated() {
            b.addTarget(self, action: #selector(segTapped(_:)), for: .touchUpInside)
            b.accessibilityIdentifier = "\(caption):\(items[i].0)"
        }
        objc_setAssociatedObject(box, "seg", (items, buttons, onPick, paint), .OBJC_ASSOCIATION_RETAIN)
        box.addArrangedSubview(row)
        return box
    }

    @objc private func segTapped(_ sender: UIButton) {
        guard let box = sender.superview?.superview,
              let data = objc_getAssociatedObject(box, "seg") as? ([(String, String)], [UIButton], (String) -> Void, (String) -> Void) else { return }
        let (items, buttons, onPick, paint) = data
        guard sender.tag < items.count else { return }
        paint(items[sender.tag].0)
        onPick(items[sender.tag].0)
    }

    @objc private func enterTapped(_ sender: UIButton) {
        if let cover = coverView,
           let stack = cover.subviews.first as? UIStackView,
           let keyField = stack.arrangedSubviews.compactMap({ $0 as? UITextField }).first {
            let typed = keyField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !typed.isEmpty {
                apiKey = typed
                prefs.set(typed, forKey: "apiKey")
            }
        }
        coverView?.removeFromSuperview()
        coverView = nil
        enterLive()
    }

    // MARK: - 源摄像头（AVFoundation 前置） + 透明生成引擎
    private func enterLive() {
        if let scene = view.window?.windowScene {
            let orientation: UIInterfaceOrientation = ratio == "16:9" ? .landscapeRight : .portrait
            requestGeometryUpdate(with: orientation, scene: scene)
        }
        startCamera()
        startEngine()
        buildOverlay()
        syncOutfit()
    }

    private func requestGeometryUpdate(with orientation: UIInterfaceOrientation, scene: UIWindowScene) {
        if #available(iOS 16.0, *) {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: ratio == "16:9" ? .landscape : .portrait)) { _ in }
        }
        UIDevice.current.setValue(orientation.rawValue, forKey: "orientation")
    }

    private func startCamera() {
        guard AVCaptureDevice.authorizationStatus(for: .video) != .denied else { return }
        let captureSession = AVCaptureSession()
        // 与系统原相机同口径：按手机传感器原生比例出流，不用电脑式 16:9 硬预设
        captureSession.sessionPreset = .high
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
              let input = try? AVCaptureDeviceInput(device: device),
              captureSession.canAddInput(input) else { return }
        captureSession.addInput(input)

        let layer = AVCaptureVideoPreviewLayer(session: captureSession)
        layer.frame = view.bounds
        layer.videoGravity = .resizeAspectFill
        layer.connection?.videoOrientation = ratio == "16:9" ? .landscapeRight : .portrait
        layer.connection?.isVideoMirrored = true
        view.layer.insertSublayer(layer, at: 0)
        previewLayer = layer

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        output.setSampleBufferDelegate(self, queue: cameraQueue)
        if captureSession.canAddOutput(output) { captureSession.addOutput(output) }
        session = captureSession
        cameraQueue.async { captureSession.startRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        if paused || frameBusy || now - lastFrameAt < 1.0 / 15.0 { return }
        lastFrameAt = now
        frameBusy = true
        defer { frameBusy = false }
        guard let pixel = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ci = CIImage(cvPixelBuffer: pixel)
        let oriented: CIImage
        switch UIDevice.current.orientation {
        case .portrait: oriented = ci.oriented(.right)
        case .portraitUpsideDown: oriented = ci.oriented(.left)
        case .landscapeLeft: oriented = ci.oriented(.down)
        case .landscapeRight: oriented = ci.oriented(.up)
        default: oriented = ci.oriented(.right)
        }
        let context = CIContext(options: nil)
        guard let cg = context.createCGImage(oriented, from: oriented.extent) else { return }
        let src = UIImage(cgImage: cg)
        let fitted = centerCoverMirrored(src, w: targetW, h: targetH)
        guard let jpeg = fitted.jpegData(compressionQuality: 0.76) else { return }
        server.setFrame(jpeg)
    }

    private func centerCoverMirrored(_ src: UIImage, w: Int, h: Int) -> UIImage {
        let scale = max(CGFloat(w) / src.size.width, CGFloat(h) / src.size.height)
        let dw = src.size.width * scale
        let dh = src.size.height * scale
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format).image { ctx in
            // 前置自拍镜像，和系统原相机一致
            ctx.translateBy(x: CGFloat(w), y: 0)
            ctx.scaleBy(x: -1, y: 1)
            ctx.draw(src.cgImage!, in: CGRect(x: (CGFloat(w) - dw) / 2, y: (CGFloat(h) - dh) / 2, width: dw, height: dh))
        }
    }

    @objc private func onPausedTap() {
        paused = !paused
        pauseButton?.setTitle(paused ? "▶" : "Ⅱ", for: .normal)
        webView?.evaluateJavaScript("window.__mmEngine && window.__mmEngine.setPaused(\(paused))", completionHandler: nil)
    }

    // MARK: - 极简叠加层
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

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(onRefLongPress(_:)))
        longPress.minimumPressDuration = 0.42
        thumb.addGestureRecognizer(longPress)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(onRefPan(_:)))
        pan.delegate = self
        thumb.addGestureRecognizer(pan)

        let bottom = makeSmallLabel("虚拟换装", size: 11)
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
        let l = UILabel()
        l.text = text
        l.font = .systemFont(ofSize: size)
        l.textColor = UIColor(white: 0.95, alpha: 0.52)
        l.shadowColor = UIColor.black.cgColor
        l.shadowOffset = CGSize(width: 0, height: 1)
        return l
    }

    private func layoutReference() {
        guard let thumb = refThumb else { return }
        let maxX = max(0, view.bounds.width - thumb.frame.width)
        let maxY = max(0, view.bounds.height - thumb.frame.height)
        // 默认落在视频底部、紧贴"换装参考图"标签上方；拖动后按归一化坐标记忆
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
        thumb.frame.origin = CGPoint(
            x: min(max(thumb.frame.origin.x + p.x, 0), maxX),
            y: min(max(thumb.frame.origin.y + p.y, 0), maxY),
        )
        g.setTranslation(.zero, in: view)
        if g.state == .ended || g.state == .cancelled {
            draggingRef = false
            refX = thumb.frame.origin.x / maxX
            refY = thumb.frame.origin.y / maxY
            prefs.set(refX, forKey: "refX"); prefs.set(refY, forKey: "refY")
        }
    }

    @objc private func onDoubleTap() {
        cleanMode = !cleanMode
        overlayViews.forEach { $0.isHidden = cleanMode }
    }

    @objc private func onSwipeLeft() {
        guard !cleanMode, !outfits.isEmpty else { return }
        outfitIndex = (outfitIndex + 1) % outfits.count
        prefs.set(outfitIndex, forKey: "outfit")
        syncOutfit()
    }

    private func syncOutfit() {
        guard outfitIndex < outfits.count else { return }
        let item = outfits[outfitIndex]
        bottomLabel?.text = "虚拟换装 · \(item["name"] as? String ?? "")"
        if let urlStr = item["thumb"] as? String, let url = URL(string: urlStr) {
            URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
                if let data = data, let img = UIImage(data: data) {
                    DispatchQueue.main.async { self?.refThumb?.image = img }
                }
            }.resume()
        }
        webView?.evaluateJavaScript("window.__mmEngine && window.__mmEngine.applyOutfit(\(outfitIndex))", completionHandler: nil)
    }

    private func startEngine() {
        let port = server.start()
        let config = WKWebViewConfiguration()
        let content = WKUserContentController()
        content.add(self, name: "mmBridge")
        content.userContentController = content
        let wv = WKWebView(frame: view.bounds, configuration: config)
        wv.backgroundColor = .clear
        wv.isOpaque = false
        wv.scrollView.isScrollEnabled = false
        wv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(wv)
        webView = wv

        let escapedKey = apiKey.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let cfg = "window.__MM_CONFIG__={\"apiKey\":\"\(escapedKey)\",\"model\":\"\(model)\"," +
            "\"width\":\(targetW),\"height\":\(targetH),\"outfit\":\(outfitIndex),\"port\":\(port)};"
        let base = "http://127.0.0.1:\(port)/engine.html"
        let html = "<!doctype html><html><head><meta charset='utf-8'>" +
            "<meta name='viewport' content='width=device-width,initial-scale=1'>" +
            "<style>html,body{margin:0;background:transparent;overflow:hidden}" +
            "#gen{position:fixed;inset:0;width:100%;height:100%;background:transparent;opacity:0;transition:opacity .18s}" +
            "#gen div,#gen video{background-color:transparent!important;object-fit:cover!important;width:100%;height:100%}" +
            "</style></head><body><script>\(cfg)</script><script src='http://127.0.0.1:\(port)/engine.js'></script></body></html>"
        wv.loadHTMLString(html, baseURL: URL(string: base))
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any] else { return }
        if message.name == "mmBridge", let type = dict["type"] as? String {
            switch type {
            case "credits":
                if let value = dict["value"] as? NSNumber {
                    creditsLabel?.text = "积分 \(value.intValue)"
                }
            case "status":
                if let text = dict["text"] as? String {
                    bottomLabel?.text = text
                }
            default: break
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }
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
        let rgb: (CGFloat, CGFloat, CGFloat) = (91/255, 108/255, 255/255)
        ctx?.saveGState()
        ctx?.translateBy(x: rect.width * 0.5, y: -rect.height * 0.1)
        let rx1 = rect.width * 1.2, ry1 = rect.height * 0.7
        ctx?.scaleBy(x: 1, y: ry1 / rx1)
        drawGlow(ctx, radius: rx1, stop: 0.62, r: rgb.0, g: rgb.1, b: rgb.2, a: 0.22)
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
            ctx.drawRadialGradient(grad, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: radius, options: [])
        }
    }
}
