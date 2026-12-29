import UIKit

protocol MMDrawerDelegate: AnyObject {
    func drawer(_ drawer: MMDrawer, didSelectPreset preset: [String: Any], mode: [String: Any], index: Int)
    func drawerDidPickCustomRef(_ drawer: MMDrawer)
    func drawer(_ drawer: MMDrawer, didSubmitPrompt prompt: String, refURL: String?)
    func drawer(_ drawer: MMDrawer, didChangeBeauty vals: [Int], lutIndex: Int)
    func drawer(_ drawer: MMDrawer, didChangeRatio landscape: Bool)
    func drawerDidClose(_ drawer: MMDrawer)
}

/// 应用内版同款功能抽屉：4 玩法 46 预设 / 自由输入 / 20 项美颜 + 4 预设 + 5 LUT。
final class MMDrawer: UIView, UITextViewDelegate {
    weak var delegate: MMDrawerDelegate?
    var modes: [[String: Any]] = []
    var customRefNames: [String] = []
    var customRefURL: String? = nil
    var beautyVals = Array(repeating: 0, count: 20)
    var lutIndex = 0
    var landscape = false

    private var tab: Int = 0              // 0..3 玩法, 4 自由输入, 5 美颜
    private var modeIdx = 0
    private var selPreset = -1
    private var beautyCat = 0             // 0 全部 1 肤质 2 妆容 3 美型
    private var beautySel = 0
    private let tabsRow = UIScrollView()
    private let subRow = UIView()
    private let pane = UIScrollView()
    private let ratioSeg = UISegmentedControl(items: ["竖屏", "横屏"])
    private let closeBtn = UIButton(type: .system)
    private let beautyNames = ["磨皮","微细","美白","均匀","红润","亮眼","清晰","腮红","眉妆","修容","高光","美瞳","瘦脸","大眼","瘦鼻","V脸","颧骨","额头","眼距","嘴宽"]
    private let lutNames = ["无","自然","冷白","韩系","奶油"]
    private let beautyPresets: [(String, [Int], Int)] = [
        ("自然",[50,30,22,15,18,30,20,28,0,18,20,0,35,28,20,25,0,0,0,0],1),
        ("冷白",[58,38,38,20,22,35,20,34,0,25,28,0,52,42,20,42,0,0,0,0],2),
        ("韩系",[58,38,38,20,30,42,20,32,25,28,36,38,52,46,20,42,0,0,0,0],3),
        ("男士",[36,32,12,15,8,25,25,0,0,22,12,0,20,0,15,0,0,0,0,0],1),
    ]

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 12/255, green: 14/255, blue: 20/255, alpha: 0.95)
        layer.cornerRadius = 18
        layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        layer.borderColor = UIColor(white: 1, alpha: 0.10).cgColor
        layer.borderWidth = 1
        buildShell()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildShell() {
        tabsRow.showsHorizontalScrollIndicator = false
        subRow.backgroundColor = UIColor(white: 1, alpha: 0.04)
        pane.showsVerticalScrollIndicator = false
        pane.alwaysBounceVertical = true
        addSubview(tabsRow); addSubview(subRow); addSubview(pane)

        ratioSeg.selectedSegmentIndex = landscape ? 1 : 0
        ratioSeg.tintColor = UIColor(red: 91/255, green: 108/255, blue: 255/255, alpha: 1)
        ratioSeg.addTarget(self, action: #selector(onRatio(_:)), for: .valueChanged)
        closeBtn.setTitle("×", for: .normal)
        closeBtn.titleLabel?.font = .systemFont(ofSize: 20)
        closeBtn.tintColor = UIColor(white: 0.65, alpha: 1)
        closeBtn.addTarget(self, action: #selector(onClose), for: .touchUpInside)
        subRow.addSubview(ratioSeg); subRow.addSubview(closeBtn)
        renderTabs()
        renderPane()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let top = bounds.height - 108
        tabsRow.frame = CGRect(x: 8, y: 0, width: bounds.width - 16, height: 46)
        subRow.frame = CGRect(x: 0, y: 46, width: bounds.width, height: 38)
        ratioSeg.frame = CGRect(x: 12, y: 4, width: 150, height: 30)
        closeBtn.frame = CGRect(x: bounds.width - 46, y: 0, width: 40, height: 38)
        pane.frame = CGRect(x: 0, y: 84, width: bounds.width, height: max(0, top - 84))
        tabsRow.contentSize = CGSize(width: max(tabsRow.bounds.width, CGFloat(tabsRow.subviews.count) * 82), height: 46)
        pane.contentSize = CGSize(width: pane.bounds.width, height: max(pane.bounds.height, pane.subviews.first?.bounds.height ?? 0))
    }

    @objc private func onClose() { delegate?.drawerDidClose(self) }
    @objc private func onRatio(_ seg: UISegmentedControl) {
        landscape = seg.selectedSegmentIndex == 1
        delegate?.drawer(self, didChangeRatio: landscape)
    }

    private func renderTabs() {
        tabsRow.subviews.forEach { $0.removeFromSuperview() }
        let labels = modes.map { $0["label"] as? String ?? "玩法" } + ["自由输入", "美颜"]
        var x: CGFloat = 4
        for (i, label) in labels.enumerated() {
            let b = UIButton(type: .system)
            b.setTitle(label, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 12)
            b.tag = i
            let on = i == tab
            b.backgroundColor = on ? UIColor(red: 91/255, green: 108/255, blue: 255/255, alpha: 0.24) : UIColor(red: 22/255, green: 25/255, blue: 36/255, alpha: 1)
            b.layer.cornerRadius = 14
            b.layer.borderWidth = on ? 2 : 1
            b.layer.borderColor = on ? UIColor(red: 91/255, green: 108/255, blue: 255/255, alpha: 1).cgColor : UIColor(white: 1, alpha: 0.10).cgColor
            b.tintColor = on ? .white : UIColor(white: 0.62, alpha: 1)
            b.frame = CGRect(x: x, y: 6, width: max(64, CGFloat(label.count) * 14 + 20), height: 32)
            b.addTarget(self, action: #selector(onTab(_:)), for: .touchUpInside)
            tabsRow.addSubview(b)
            x += b.frame.width + 6
        }
        tabsRow.contentSize = CGSize(width: x + 8, height: 46)
    }

    @objc private func onTab(_ sender: UIButton) {
        let i = sender.tag
        if i < modes.count { modeIdx = i; tab = i; selPreset = -1 }
        else { tab = i == modes.count ? 4 : 5 }
        renderTabs()
        renderPane()
    }

    func selectMode(key: String) {
        if let i = modes.firstIndex(where: { ($0["key"] as? String) == key }) {
            modeIdx = i; tab = i; selPreset = -1; renderTabs(); renderPane()
        }
    }

    private func renderPane() {
        pane.subviews.forEach { $0.removeFromSuperview() }
        if tab == 5 { renderBeauty(); return }
        if tab == 4 { renderFree(); return }
        guard modeIdx < modes.count else { return }
        let mode = modes[modeIdx]
        let presets = mode["presets"] as? [[String: Any]] ?? []
        let strip = UIScrollView()
        strip.showsHorizontalScrollIndicator = false
        var x: CGFloat = 8
        let add = UIButton(type: .system)
        add.setTitle("＋\n自己的", for: .normal)
        add.titleLabel?.numberOfLines = 2
        add.titleLabel?.font = .systemFont(ofSize: 11)
        add.tintColor = UIColor(white: 0.62, alpha: 1)
        add.backgroundColor = UIColor(white: 1, alpha: 0.04)
        add.layer.cornerRadius = 12
        add.layer.borderWidth = 1
        add.layer.borderColor = UIColor(white: 1, alpha: 0.28).cgColor
        add.frame = CGRect(x: x, y: 6, width: 76, height: 76)
        add.addTarget(self, action: #selector(onCustomRef), for: .touchUpInside)
        strip.addSubview(add); x += 84
        for (i, item) in presets.enumerated() {
            let card = UIView(frame: CGRect(x: x, y: 6, width: 76, height: 96))
            let img = UIImageView(frame: CGRect(x: 0, y: 0, width: 76, height: 76))
            img.contentMode = .scaleAspectFill
            img.clipsToBounds = true
            img.layer.cornerRadius = 12
            img.layer.borderWidth = selPreset == i ? 2 : 0
            img.layer.borderColor = UIColor(red: 91/255, green: 108/255, blue: 255/255, alpha: 1).cgColor
            img.backgroundColor = UIColor(white: 0.14, alpha: 1)
            if let s = item["thumb"] as? String, let u = URL(string: s) {
                URLSession.shared.dataTask(with: u) { d, _, _ in
                    if let d = d { DispatchQueue.main.async { img.image = UIImage(data: d) } }
                }.resume()
            }
            let name = UILabel(frame: CGRect(x: 0, y: 78, width: 76, height: 16))
            name.text = item["name"] as? String
            name.font = .systemFont(ofSize: 10)
            name.textColor = UIColor(white: 0.78, alpha: 1)
            name.textAlignment = .center
            card.addSubview(img); card.addSubview(name)
            let tap = UITapGestureRecognizer(target: self, action: #selector(onPresetTap(_:)))
            card.tag = i; card.addGestureRecognizer(tap); card.isUserInteractionEnabled = true
            strip.addSubview(card); x += 84
        }
        strip.frame = CGRect(x: 0, y: 0, width: pane.bounds.width, height: 108)
        strip.contentSize = CGSize(width: x + 8, height: 108)
        pane.addSubview(strip)
        pane.contentSize = CGSize(width: pane.bounds.width, height: 112)
    }

    @objc private func onCustomRef() { delegate?.drawerDidPickCustomRef(self) }

    @objc private func onPresetTap(_ g: UITapGestureRecognizer) {
        guard modes.indices.contains(modeIdx),
              let mode = modes[modeIdx] as [String: Any]?,
              let presets = mode["presets"] as? [[String: Any]],
              let idx = g.view?.tag, presets.indices.contains(idx) else { return }
        selPreset = idx
        delegate?.drawer(self, didSelectPreset: presets[idx], mode: mode, index: idx)
        renderPane()
    }

    private func renderFree() {
        let box = UIView(frame: CGRect(x: 8, y: 6, width: pane.bounds.width - 16, height: 240))
        let lab = UILabel(frame: CGRect(x: 4, y: 0, width: 200, height: 18))
        lab.text = "自由输入提示词"; lab.font = .systemFont(ofSize: 11); lab.textColor = UIColor(white: 0.62, alpha: 1)
        let tv = UITextView(frame: CGRect(x: 0, y: 22, width: box.bounds.width, height: 84))
        tv.text = UserDefaults.standard.string(forKey: "mm.freePrompt") ?? "视频中人物衣服替换成参考图中衣服"
        tv.font = .systemFont(ofSize: 13)
        tv.backgroundColor = UIColor(red: 16/255, green: 18/255, blue: 25/255, alpha: 1)
        tv.textColor = .white
        tv.layer.cornerRadius = 12
        tv.layer.borderColor = UIColor(white: 1, alpha: 0.14).cgColor
        tv.layer.borderWidth = 1
        tv.delegate = self
        let chip = UILabel(frame: CGRect(x: 4, y: 112, width: box.bounds.width - 8, height: 18))
        chip.font = .systemFont(ofSize: 11)
        chip.textColor = UIColor(red: 125/255, green: 211/255, blue: 252/255, alpha: 1)
        chip.text = customRefURL != nil ? "已选参考图" : "未选参考图（可选）"
        let pick = UIButton(type: .system)
        pick.setTitle("上传参考图", for: .normal)
        pick.frame = CGRect(x: 0, y: 140, width: 110, height: 36)
        pick.layer.cornerRadius = 16
        pick.backgroundColor = UIColor(red: 22/255, green: 25/255, blue: 36/255, alpha: 1)
        pick.tintColor = UIColor(white: 0.78, alpha: 1)
        pick.addTarget(self, action: #selector(onCustomRef), for: .touchUpInside)
        let gen = UIButton(type: .system)
        gen.setTitle("✦ 生成", for: .normal)
        gen.titleLabel?.font = .boldSystemFont(ofSize: 13)
        gen.frame = CGRect(x: 118, y: 140, width: 110, height: 36)
        gen.layer.cornerRadius = 16
        gen.backgroundColor = UIColor(red: 91/255, green: 108/255, blue: 255/255, alpha: 1)
        gen.tintColor = .white
        gen.addTarget(self, action: #selector(onRunFree(_:)), for: .touchUpInside)
        box.addSubview(lab); box.addSubview(tv); box.addSubview(chip); box.addSubview(pick); box.addSubview(gen)
        pane.addSubview(box)
        pane.contentSize = CGSize(width: pane.bounds.width, height: 252)
    }

    func textViewDidChange(_ textView: UITextView) {
        UserDefaults.standard.set(textView.text, forKey: "mm.freePrompt")
    }

    @objc private func onRunFree(_ sender: UIButton) {
        let tv = pane.subviews.compactMap { $0 as? UIView }.flatMap { $0.subviews }.compactMap { $0 as? UITextView }.first
        let prompt = (tv?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        delegate?.drawer(self, didSubmitPrompt: prompt, refURL: customRefURL)
    }

    // MARK: - 美颜面板
    private func renderBeauty() {
        var y: CGFloat = 6
        let w = pane.bounds.width - 12
        let catRow = makeRow(frame: CGRect(x: 6, y: y, width: w, height: 32))
        for (i, name) in ["全部","肤质","妆容","美型"].enumerated() {
            catRow.addSubview(pill(name, on: beautyCat == i, frame: CGRect(x: CGFloat(i) * 78, y: 0, width: 70, height: 30)) { [weak self] in
                self?.beautyCat = i; self?.renderBeauty()
            })
        }
        catRow.contentSize = CGSize(width: 320, height: 32)
        pane.addSubview(catRow); y += 38

        let presetRow = makeRow(frame: CGRect(x: 6, y: y, width: w, height: 32))
        for (i, p) in beautyPresets.enumerated() {
            presetRow.addSubview(pill(p.0, on: false, frame: CGRect(x: CGFloat(i) * 74, y: 0, width: 66, height: 30)) { [weak self] in
                guard let self = self else { return }
                self.beautyVals = p.1; self.lutIndex = p.2
                self.delegate?.drawer(self, didChangeBeauty: self.beautyVals, lutIndex: self.lutIndex)
                self.renderBeauty()
            })
        }
        presetRow.addSubview(pill("重置", on: false, frame: CGRect(x: 4 * 74, y: 0, width: 66, height: 30)) { [weak self] in
            guard let self = self else { return }
            self.beautyVals = Array(repeating: 0, count: self.beautyVals.count); self.lutIndex = 0
            self.delegate?.drawer(self, didChangeBeauty: self.beautyVals, lutIndex: self.lutIndex)
            self.renderBeauty()
        })
        presetRow.contentSize = CGSize(width: 5 * 74, height: 32)
        pane.addSubview(presetRow); y += 38

        let lutRow = makeRow(frame: CGRect(x: 6, y: y, width: w, height: 32))
        for (i, name) in lutNames.enumerated() {
            lutRow.addSubview(pill(name, on: lutIndex == i, frame: CGRect(x: CGFloat(i) * 74, y: 0, width: 66, height: 30)) { [weak self] in
                guard let self = self else { return }
                self.lutIndex = i
                self.delegate?.drawer(self, didChangeBeauty: self.beautyVals, lutIndex: self.lutIndex)
                self.renderBeauty()
            })
        }
        lutRow.contentSize = CGSize(width: 5 * 74, height: 32)
        pane.addSubview(lutRow); y += 38

        let range = beautyCat == 0 ? (0, 20) : beautyCat == 1 ? (0, 7) : beautyCat == 2 ? (7, 12) : (12, 20)
        let itemRow = makeRow(frame: CGRect(x: 6, y: y, width: w, height: 32))
        for i in range.0..<range.1 {
            let text = beautyVals[i] > 0 ? "\(beautyNames[i]) \(beautyVals[i])" : beautyNames[i]
            itemRow.addSubview(pill(text, on: beautySel == i, frame: CGRect(x: CGFloat(i - range.0) * 86, y: 0, width: 78, height: 30)) { [weak self] in
                self?.beautySel = i; self?.renderBeauty()
            })
        }
        itemRow.contentSize = CGSize(width: CGFloat(range.1 - range.0) * 86, height: 32)
        pane.addSubview(itemRow); y += 40

        let slider = UISlider(frame: CGRect(x: 16, y: y, width: w - 84, height: 30))
        slider.minimumValue = 0; slider.maximumValue = 100
        slider.value = Float(beautyVals[beautySel])
        slider.tintColor = UIColor(red: 91/255, green: 108/255, blue: 255/255, alpha: 1)
        let val = UILabel(frame: CGRect(x: w - 56, y: y, width: 44, height: 30))
        val.text = "\(beautyVals[beautySel])"
        val.font = .systemFont(ofSize: 12)
        val.textColor = UIColor(white: 0.8, alpha: 1)
        val.textAlignment = .right
        slider.tag = 901; val.tag = 902
        slider.addTarget(self, action: #selector(onBeautySlider(_:)), for: .valueChanged)
        let title = UILabel(frame: CGRect(x: 16, y: y + 32, width: 120, height: 16))
        title.text = beautyNames[beautySel]; title.font = .systemFont(ofSize: 11); title.textColor = UIColor(white: 0.62, alpha: 1)
        pane.addSubview(slider); pane.addSubview(val); pane.addSubview(title)
        pane.contentSize = CGSize(width: pane.bounds.width, height: y + 58)
    }

    @objc private func onBeautySlider(_ slider: UISlider) {
        let v = Int(slider.value.rounded())
        beautyVals[beautySel] = v
        (pane.viewWithTag(902) as? UILabel)?.text = "\(v)"
        delegate?.drawer(self, didChangeBeauty: beautyVals, lutIndex: lutIndex)
    }

    private func makeRow(frame: CGRect) -> UIScrollView {
        let s = UIScrollView(frame: frame)
        s.showsHorizontalScrollIndicator = false
        return s
    }

    private func pill(_ title: String, on: Bool, frame: CGRect, _ action: @escaping () -> Void) -> MMPillButton {
        let b = MMPillButton(type: .system)
        b.setTitle(title, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 11)
        b.frame = frame
        b.layer.cornerRadius = 14
        b.backgroundColor = on ? UIColor(red: 91/255, green: 108/255, blue: 255/255, alpha: 0.24) : UIColor(red: 22/255, green: 25/255, blue: 36/255, alpha: 1)
        b.layer.borderWidth = on ? 2 : 1
        b.layer.borderColor = on ? UIColor(red: 91/255, green: 108/255, blue: 255/255, alpha: 1).cgColor : UIColor(white: 1, alpha: 0.10).cgColor
        b.tintColor = on ? .white : UIColor(white: 0.65, alpha: 1)
        b.action = action
        b.addTarget(self, action: #selector(pillTap(_:)), for: .touchUpInside)
        return b
    }

    @objc private func pillTap(_ b: MMPillButton) { b.action?() }
}

private final class MMPillButton: UIButton {
    var action: (() -> Void)?
}
