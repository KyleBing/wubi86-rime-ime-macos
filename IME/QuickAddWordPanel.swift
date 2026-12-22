import AppKit
import Carbon

/// 全局快捷键弹出的造词窗口：输入词条后自动填编码，写入当前选中分组。
final class QuickAddWordPanel: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    static let shared = QuickAddWordPanel()

    private let panel: NSPanel
    private let wordField = NSTextField(string: "")
    private let codeField = NSTextField(string: "")
    private let stepControl = NSSegmentedControl(labels: ["5", "10"], trackingMode: .selectOne, target: nil, action: nil)
    private let placementLabel = NSTextField(labelWithString: "")
    private let groupBoard = QuickAddGroupBoard()
    private let groupScroll = NSScrollView()
    private let addButton = NSButton(title: "添加", target: nil, action: nil)
    private let addCloseButton = NSButton(title: "添加并关闭", target: nil, action: nil)
    private let status = NSTextField(wrappingLabelWithString: "")
    private let sameCodeBoard = QuickAddSameCodeBoard()
    private let sameCodeEmpty = NSTextField(labelWithString: "")
    private let sameCodeScroll = NSScrollView()
    private let sameCodeTitle = NSTextField(labelWithString: "同编码词条")
    private let root = NSStackView()
    private var groupTitles: [String] = []
    private var selectedGroupIndex = 0
    // 当前编码下已有的同码词，按权重从高到低。
    private var peers: [SameCodePeer] = []
    // 新词想插到同码词的哪一位。0 最前，peers.count 最后。
    private var insertIndex = 0
    private var lookupPending = false
    private var step = UserDefaults.standard.integer(forKey: Keys.step) == 10 ? 10 : 5
    // 窗口开着才留整份码表索引，关掉就放掉。
    private var holdsLookup = false
    // 最近一次上屏的词，短时间内打开造词窗时填进词条框。
    private static var lastCommittedWord = ""
    private static var lastCommittedAt: Date?
    private let contentWidth: CGFloat = 500
    private var groupScrollHeight: NSLayoutConstraint?
    private var sameCodeScrollHeight: NSLayoutConstraint?

    private enum Keys {
        static let step = "candidate.rankWeightStep"
    }

    private override init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 120),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        panel.title = "添加自造词"
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // 关掉窗口时不要跟着隐藏，否则点一下别的软件造词框就没了。
        panel.hidesOnDeactivate = false
        panel.delegate = self
        build()
        installTitleLogo()
    }

    // 候选上屏后记下来，供接下来打开的造词窗预填。
    static func noteCommittedWord(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains(where: { WubiDictEncoder.isChineseHanzi($0) }) else { return }
        lastCommittedWord = trimmed
        lastCommittedAt = Date()
    }

    // 两分钟内选过的词才自动填入，避免很久以后打开造词窗还带着旧词。
    private static func recentCommittedWord() -> String? {
        guard let at = lastCommittedAt, Date().timeIntervalSince(at) < 120 else { return nil }
        return lastCommittedWord.isEmpty ? nil : lastCommittedWord
    }

    var isOpen: Bool { panel.isVisible }

    // 造词框正在编辑文本（光标在词条或编码里）。
    var isEditingText: Bool {
        panel.isVisible && (panel.isKeyWindow || panel.firstResponder is NSTextView)
    }

    // 词条框需要走 Rime 组字；编码框仍直接接收 ASCII。
    var acceptsComposedText: Bool {
        panel.isVisible && focusedTextField() === wordField
    }

    /// 造词框开着时按键留在词条框里，不送进当前软件，也不把输入法进程变成前台。
    func claimEditingKey(_ event: NSEvent) -> Bool? {
        guard panel.isVisible else { return nil }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            _ = ensureFieldEditor()
            return performStandardEdit(event)
        }
        if event.keyCode == UInt16(kVK_Escape) {
            panel.performClose(nil)
            return true
        }
        if event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter) {
            // 词条仍在组字时先交给 Rime 上屏，下一次回车再添加。
            if acceptsComposedText,
               RimeSession.shared.bridgeEngine.snapshot()?.isComposing == true {
                return nil
            }
            _ = commitWord(closeAfter: false)
            return true
        }
        if event.keyCode == UInt16(kVK_Tab) {
            focusNextField(shift: flags.contains(.shift))
            return true
        }
        guard let editor = ensureFieldEditor() else { return true }
        if acceptsComposedText {
            let composing = RimeSession.shared.bridgeEngine.snapshot()?.isComposing == true
            if !composing, isTextNavigationEvent(event, flags: flags) {
                editor.interpretKeyEvents([event])
                return true
            }
            // 普通文字键和组字期间的编辑键交回输入控制器，再把结果定向写入词条框。
            return nil
        }
        editor.interpretKeyEvents([event])
        return true
    }

    // 输入控制器提交的候选只写入词条框，不写回原来的应用。
    // replacingUTF16Length > 0 时替换光标前同样长度的文字（再按一次把半角标点换成中文）。
    @discardableResult
    func insertComposedText(_ text: String, replacingUTF16Length: Int = 0) -> Bool {
        guard acceptsComposedText, let editor = ensureFieldEditor() else { return false }
        if replacingUTF16Length > 0 {
            let selected = editor.selectedRange()
            if selected.length == 0, selected.location >= replacingUTF16Length {
                let range = NSRange(location: selected.location - replacingUTF16Length, length: replacingUTF16Length)
                editor.insertText(text, replacementRange: range)
                return true
            }
        }
        editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        return true
    }

    @discardableResult
    func setComposition(_ text: NSAttributedString, selectionRange: NSRange) -> Bool {
        guard acceptsComposedText, let editor = ensureFieldEditor() else { return false }
        editor.setMarkedText(
            text,
            selectedRange: selectionRange,
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        return true
    }

    @discardableResult
    func clearComposition() -> Bool {
        guard acceptsComposedText, let editor = ensureFieldEditor() else { return false }
        if editor.hasMarkedText() {
            editor.unmarkText()
        }
        return true
    }

    // 候选窗定位到词条框当前光标，而不是原应用的输入位置。
    func compositionScreenRect() -> NSRect? {
        guard acceptsComposedText, let editor = ensureFieldEditor() else { return nil }
        let range = editor.selectedRange()
        let rect = editor.firstRect(forCharacterRange: range, actualRange: nil)
        return rect.width > 0 || rect.height > 0 ? rect : nil
    }

    // 非激活面板也能拿到字段编辑器，这样不用把输入法进程激活到前台。
    private func ensureFieldEditor() -> NSTextView? {
        if let editor = panel.firstResponder as? NSTextView { return editor }
        if !panel.isKeyWindow {
            panel.makeKey()
        }
        let field = focusedTextField() ?? wordField
        panel.makeFirstResponder(field)
        return panel.firstResponder as? NSTextView
    }

    private func focusedTextField() -> NSTextField? {
        guard let editor = panel.firstResponder as? NSTextView else { return nil }
        if editor === wordField.currentEditor() { return wordField }
        if editor === codeField.currentEditor() { return codeField }
        return nil
    }

    private func focusNextField(shift: Bool) {
        let fields = [wordField, codeField]
        let current = focusedTextField() ?? wordField
        let index = fields.firstIndex(where: { $0 === current }) ?? 0
        let next = shift ? (index + fields.count - 1) % fields.count : (index + 1) % fields.count
        panel.makeFirstResponder(fields[next])
    }

    // 没在组字时，光标移动和删除由词条框自己处理。
    private func isTextNavigationEvent(_ event: NSEvent, flags: NSEvent.ModifierFlags) -> Bool {
        if flags.contains(.control) || flags.contains(.option) { return true }
        switch Int(event.keyCode) {
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
             kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown,
             kVK_Delete, kVK_ForwardDelete:
            return true
        default:
            return false
        }
    }

    func showPanel(prefill selectedText: String? = nil) {
        // 同编码列表要查整份码表，关掉窗口再放掉。
        holdLookup()
        // 标题栏图标在窗口显示后才稳定出现，弹出时再刷一次
        installTitleLogo()
        reloadGroups()
        step = UserDefaults.standard.integer(forKey: Keys.step) == 10 ? 10 : 5
        stepControl.selectedSegment = step == 10 ? 1 : 0
        insertIndex = 0
        // 优先使用快捷键触发时读取到的完整选区；不支持读取选区的应用再回退到最近上屏内容。
        let prefill = selectedText ?? Self.recentCommittedWord() ?? ""
        wordField.stringValue = prefill
        if prefill.isEmpty {
            codeField.stringValue = ""
        } else {
            codeField.stringValue = WubiDictEncoder.encode(word: prefill)
        }
        refreshSameCode()
        setStatus("", color: .secondaryLabelColor)
        panel.layoutIfNeeded()
        reloadGroups()
        rebuildSameCodeChips()
        panel.center()
        // 不调用 activate。输入法进程一旦变成前台，别的软件就挂不上状态栏菜单。
        panel.orderFrontRegardless()
        panel.makeKey()
        panel.makeFirstResponder(wordField)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.installTitleLogo()
            // 窗口刚显示时滚动区才有真实宽度，再按这个宽度排一次方块。
            self.reloadGroups()
            self.rebuildSameCodeChips()
        }
    }

    func windowWillClose(_ notification: Notification) {
        dropLookup()
    }

    // 和 beginLookup 成对。窗口没关又打开时不要重复持有。
    private func holdLookup() {
        guard !holdsLookup else { return }
        holdsLookup = true
        DictLexiconIndex.shared.beginLookup()
    }

    private func dropLookup() {
        guard holdsLookup else { return }
        holdsLookup = false
        DictLexiconIndex.shared.endLookup()
    }

    private func build() {
        wordField.placeholderString = "输入后回车添加"
        wordField.delegate = self
        wordField.font = .systemFont(ofSize: 13)
        codeField.placeholderString = "自动生成，可修改"
        codeField.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        codeField.delegate = self
        // 允许选择、复制；长词条可在框内滚动
        for field in [wordField, codeField] {
            field.isEditable = true
            field.isSelectable = true
            field.cell?.isScrollable = true
        }

        stepControl.segmentDistribution = .fillEqually
        stepControl.selectedSegment = step == 10 ? 1 : 0
        stepControl.target = self
        stepControl.action = #selector(stepChanged)
        stepControl.setContentHuggingPriority(.required, for: .horizontal)
        stepControl.toolTip = "新词相对旁边同码词增减的权重"
        placementLabel.font = .systemFont(ofSize: 12)
        placementLabel.textColor = .secondaryLabelColor
        placementLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        groupBoard.onSelect = { [weak self] index in
            self?.selectGroup(index)
        }
        groupScroll.documentView = groupBoard
        groupScroll.hasVerticalScroller = true
        groupScroll.autohidesScrollers = true
        groupScroll.borderType = .noBorder
        groupScroll.drawsBackground = false
        groupScroll.verticalScrollElasticity = .automatic
        groupScroll.translatesAutoresizingMaskIntoConstraints = false

        addButton.target = self
        addButton.action = #selector(addWord)
        addButton.bezelStyle = .rounded
        // 回车键默认按钮，颜色交给系统（不要手写 bezel / 文字色，否则会变成蓝底黑字）
        addButton.keyEquivalent = "\r"
        panel.defaultButtonCell = addButton.cell as? NSButtonCell
        addCloseButton.target = self
        addCloseButton.action = #selector(addWordAndClose)
        addCloseButton.bezelStyle = .rounded

        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.maximumNumberOfLines = 2
        status.isHidden = true
        // 换行高度按内容区宽度算，避免空提示把窗口撑高。
        status.preferredMaxLayoutWidth = contentWidth - 32
        status.setContentHuggingPriority(.required, for: .vertical)

        sameCodeTitle.font = .systemFont(ofSize: 12, weight: .medium)
        sameCodeEmpty.font = .systemFont(ofSize: 12)
        sameCodeEmpty.textColor = .secondaryLabelColor
        sameCodeEmpty.isHidden = true
        sameCodeEmpty.setContentCompressionResistancePriority(.required, for: .vertical)
        sameCodeEmpty.setContentHuggingPriority(.required, for: .vertical)
        sameCodeBoard.onChooseInsertIndex = { [weak self] index in
            self?.chooseInsertIndex(index)
        }
        sameCodeBoard.onPreviewInsertIndex = { [weak self] index in
            guard let self else { return }
            self.insertIndex = index
            self.updatePlacementHint()
        }
        sameCodeScroll.documentView = sameCodeBoard
        sameCodeScroll.hasVerticalScroller = true
        sameCodeScroll.autohidesScrollers = true
        sameCodeScroll.borderType = .bezelBorder
        sameCodeScroll.drawsBackground = false

        let wordRow = labeled("词条", wordField)
        let codeRow = labeled("编码", codeField)
        let weightRow = labeled("幅度", weightControls())
        let groupRow = labeled("分组", groupScroll, alignment: .top)
        let form = NSStackView(views: [wordRow, codeRow, weightRow, groupRow])
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 8

        // 底栏：按钮水平居中
        let leadingSpacer = NSView()
        let trailingSpacer = NSView()
        leadingSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        trailingSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let footer = NSStackView(views: [leadingSpacer, addButton, addCloseButton, trailingSpacer])
        footer.orientation = .horizontal
        footer.alignment = .centerY

        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 8
        root.edgeInsets = NSEdgeInsets(top: 10, left: 0, bottom: 10, right: 0)
        root.setContentHuggingPriority(.required, for: .vertical)
        root.setContentCompressionResistancePriority(.required, for: .vertical)
        // 没提示时不占位，窗口只包住表单和底栏。
        root.detachesHiddenViews = true
        root.addArrangedSubview(form)
        root.addArrangedSubview(sameCodeTitle)
        root.addArrangedSubview(sameCodeEmpty)
        root.addArrangedSubview(sameCodeScroll)
        root.addArrangedSubview(status)
        root.addArrangedSubview(footer)
        root.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = NSView()
        panel.contentView?.addSubview(root)
        guard let content = panel.contentView else { return }
        let groupHeight = groupScroll.heightAnchor.constraint(equalToConstant: 32)
        let sameHeight = sameCodeScroll.heightAnchor.constraint(equalToConstant: 72)
        groupScrollHeight = groupHeight
        sameCodeScrollHeight = sameHeight
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            root.topAnchor.constraint(equalTo: content.topAnchor),

            form.widthAnchor.constraint(equalTo: root.widthAnchor),
            sameCodeTitle.widthAnchor.constraint(equalTo: form.widthAnchor),
            sameCodeEmpty.widthAnchor.constraint(equalTo: form.widthAnchor),
            sameCodeScroll.widthAnchor.constraint(equalTo: form.widthAnchor),
            sameHeight,
            footer.widthAnchor.constraint(equalTo: form.widthAnchor),
            leadingSpacer.widthAnchor.constraint(equalTo: trailingSpacer.widthAnchor),
            wordRow.widthAnchor.constraint(equalTo: form.widthAnchor),
            codeRow.widthAnchor.constraint(equalTo: form.widthAnchor),
            weightRow.widthAnchor.constraint(equalTo: form.widthAnchor),
            groupRow.widthAnchor.constraint(equalTo: form.widthAnchor),
            codeField.widthAnchor.constraint(equalTo: wordField.widthAnchor),
            groupScroll.widthAnchor.constraint(equalTo: wordField.widthAnchor),
            groupHeight,
            addButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 72),
            addCloseButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 96)
        ])
        fitPanel(anchorTop: false)
    }

    // 标题栏左侧文档图标位换成品牌 Logo（SettingsLogo，不用 AppIcon）。
    private func installTitleLogo() {
        guard let logo = loadBrandLogo() else { return }
        // 指向 Logo 文件以唤出标题栏 proxy 图标按钮
        if let url = brandLogoURL() {
            panel.representedURL = url
        } else {
            panel.representedURL = URL(fileURLWithPath: "/")
        }
        logo.size = NSSize(width: 16, height: 16)
        if let button = panel.standardWindowButton(.documentIconButton) {
            button.image = logo
            // 禁止点图标跳到 Finder
            button.action = nil
            button.target = nil
        }
    }

    private func brandLogoURL() -> URL? {
        let name = BrandIcon.settingsResourceName
        if let resources = Bundle.main.resourceURL {
            let url = resources.appendingPathComponent("\(name).png")
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return Bundle.main.url(forResource: name, withExtension: "png")
    }

    // 只用透明枫叶 Logo，不用圆角 App 图标。
    private func loadBrandLogo() -> NSImage? {
        if let url = brandLogoURL(), let img = NSImage(contentsOf: url) {
            return img
        }
        if let img = Bundle.main.image(forResource: BrandIcon.settingsResourceName) {
            return img
        }
        return BrandIcon.settingsImage()
    }

    // 按内容需要的高度收缩或撑开。窗口偏矮时 bounds 会被裁成当前高度，所以用 fittingSize。
    private func fitPanel(anchorTop: Bool) {
        guard panel.contentView != nil else { return }
        let oldMaxY = panel.frame.maxY
        panel.layoutIfNeeded()
        root.layoutSubtreeIfNeeded()
        var height = ceil(root.fittingSize.height)
        if height < 1 {
            height = ceil(root.bounds.height)
        }
        guard height > 1 else { return }
        // 已经一样高就不要反复 setContentSize，避免布局来回抖。
        if abs(panel.contentView!.bounds.height - height) > 0.5 {
            panel.setContentSize(NSSize(width: contentWidth, height: height))
        }
        guard anchorTop, panel.isVisible else { return }
        var frame = panel.frame
        frame.origin.y += oldMaxY - frame.maxY
        if abs(frame.origin.y - panel.frame.origin.y) > 0.5 || abs(frame.height - panel.frame.height) > 0.5 {
            panel.setFrame(frame, display: true)
        }
    }

    private func setStatus(_ message: String, color: NSColor) {
        status.stringValue = message
        status.textColor = color
        status.isHidden = message.isEmpty
        fitPanel(anchorTop: panel.isVisible)
    }

    private func reloadGroups() {
        let document = UserDictWriter.loadActiveDocument()
        let groups = document.groups.isEmpty ? [UserDictGroup(name: "")] : document.groups
        selectedGroupIndex = min(QuickAddPrefs.selectedGroupIndex, max(0, groups.count - 1))
        groupTitles = groups.map(\.displayName)
        let width = max(groupScroll.contentView.bounds.width, contentWidth - 32 - 44)
        groupBoard.reload(
            titles: groupTitles,
            selected: selectedGroupIndex,
            width: width
        )
        let contentHeight = groupBoard.contentHeight
        // 分组名按正常字号完整换行展示；组特别多时再在这块里滚动。
        groupScrollHeight?.constant = min(max(contentHeight, 22), 188)
        fitPanel(anchorTop: panel.isVisible)
    }

    private func selectGroup(_ index: Int) {
        guard groupTitles.indices.contains(index) else { return }
        selectedGroupIndex = index
        groupBoard.setSelected(index)
    }

    @objc private func stepChanged() {
        step = stepControl.selectedSegment == 1 ? 10 : 5
        UserDefaults.standard.set(step, forKey: Keys.step)
        rebuildSameCodeChips()
        updatePlacementHint()
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        // 词条或编码里按回车，直接添加
        if (control === wordField || control === codeField),
           commandSelector == #selector(NSResponder.insertNewline(_:)) {
            _ = commitWord(closeAfter: false)
            return true
        }
        return false
    }

    func controlTextDidChange(_ obj: Notification) {
        let field = obj.object as? NSTextField
        if field === wordField {
            let word = wordField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let encoded = WubiDictEncoder.encode(word: word)
            let previous = codeField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !encoded.isEmpty {
                codeField.stringValue = encoded
            }
            // 词条改了会重填编码。程序改编码框不会走编码框的变更回调，这里要重新查同码词。
            if !encoded.isEmpty, encoded != previous {
                refreshSameCode(resetInsert: true)
            } else if lookupPending {
                refreshSameCode(resetInsert: false)
            } else {
                rebuildSameCodeChips()
                updatePlacementHint()
                fitPanel(anchorTop: panel.isVisible)
            }
        } else if field === codeField {
            refreshSameCode(resetInsert: true)
        }
    }

    // 按当前编码列出各词库里已有的同码词。
    private func refreshSameCode(resetInsert: Bool = true) {
        let code = codeField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let show = !code.isEmpty
        sameCodeTitle.isHidden = !show
        sameCodeEmpty.isHidden = true
        sameCodeScroll.isHidden = !show
        if resetInsert {
            insertIndex = 0
        }
        guard show else {
            peers = []
            lookupPending = false
            sameCodeBoard.reload(peers: [], newText: "", insertIndex: 0, step: step, width: chipAreaWidth())
            updatePlacementHint()
            fitPanel(anchorTop: panel.isVisible)
            return
        }
        lookupPending = true
        peers = []
        sameCodeTitle.stringValue = "同编码词条"
        sameCodeEmpty.stringValue = "正在查找…"
        sameCodeEmpty.isHidden = false
        sameCodeScroll.isHidden = true
        updatePlacementHint()
        fitPanel(anchorTop: panel.isVisible)
        let requested = code
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let hits = DictLexiconIndex.shared.hits(code: requested)
            DispatchQueue.main.async {
                guard let self else { return }
                let current = self.codeField.stringValue
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                guard current == requested else { return }
                self.lookupPending = false
                self.sameCodeHits = hits
                self.rebuildSameCodeChips()
                self.updatePlacementHint()
                self.fitPanel(anchorTop: self.panel.isVisible)
            }
        }
    }

    // 暂存最近一次查询，词条变化时不用重新扫码表。
    private var sameCodeHits: [DictLexiconHit] = []

    private func chipAreaWidth() -> CGFloat {
        max(sameCodeScroll.contentView.bounds.width, contentWidth - 32)
    }

    private func rebuildSameCodeChips() {
        let word = wordField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        peers = SameCodePeers.make(from: sameCodeHits, replacing: word)
        if insertIndex > peers.count {
            insertIndex = peers.count
        }
        sameCodeTitle.isHidden = codeField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if lookupPending {
            sameCodeEmpty.stringValue = "正在查找…"
            sameCodeEmpty.isHidden = false
            sameCodeScroll.isHidden = true
            fitPanel(anchorTop: panel.isVisible)
            return
        }
        if peers.isEmpty {
            sameCodeTitle.stringValue = "同编码词条"
            sameCodeEmpty.stringValue = "当前词库里没有这个编码，保存时不写权重。"
            sameCodeEmpty.isHidden = sameCodeTitle.isHidden
            sameCodeScroll.isHidden = true
            fitPanel(anchorTop: panel.isVisible)
            return
        }
        sameCodeEmpty.isHidden = true
        sameCodeScroll.isHidden = false
        sameCodeTitle.stringValue = "同编码词条（\(peers.count)）· 拖动新词调整位置"
        sameCodeBoard.reload(
            peers: peers,
            newText: word,
            insertIndex: insertIndex,
            step: step,
            width: chipAreaWidth()
        )
        sameCodeScrollHeight?.constant = min(max(sameCodeBoard.contentHeight, 40), 148)
        fitPanel(anchorTop: panel.isVisible)
    }

    @objc private func addWord() {
        _ = commitWord(closeAfter: false)
    }

    @objc private func addWordAndClose() {
        _ = commitWord(closeAfter: true)
    }

    // 写入当前分组。closeAfter 为真时成功后关掉窗口。
    @discardableResult
    private func commitWord(closeAfter: Bool) -> Bool {
        let code = codeField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let text = wordField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            setStatus("词条不能为空。", color: .systemOrange)
            return false
        }
        guard !code.isEmpty, (1...4).contains(code.count) else {
            setStatus(
                code.isEmpty
                    ? "无法自动编码。请到「词库目录」生成单字字典，或手填编码。"
                    : "编码需 1–4 位。",
                color: .systemOrange
            )
            return false
        }
        guard groupTitles.indices.contains(selectedGroupIndex) else {
            setStatus("请选择分组。", color: .systemOrange)
            return false
        }
        if lookupPending {
            setStatus("正在查找同编码词，请稍后再添加。", color: .systemOrange)
            return false
        }
        // 没有同码词就不写权重；有的话按拖到的名次和幅度计算。
        let weight = computedWeight()
        do {
            try UserDictWriter.addEntry(
                UserDictEntry(code: code, text: text, weight: weight),
                toGroupIndex: selectedGroupIndex
            )
            QuickAddPrefs.selectedGroupIndex = selectedGroupIndex
            // 不要走 deployNow：它会 finalize 正在用的 librime，菜单还在但按键全部失效
            DictLexiconIndex.shared.invalidate()
            let groupTitle = groupTitles.indices.contains(selectedGroupIndex)
                ? groupTitles[selectedGroupIndex]
                : "当前分组"
            setStatus("已写入，正在重新加载词库…", color: .secondaryLabelColor)
            RimeSession.shared.reloadUserDictionaryInBackground { [weak self] reloaded in
                guard let self else { return }
                if reloaded {
                    if closeAfter {
                        self.panel.performClose(nil)
                        return
                    }
                    self.setStatus("已添加到「\(groupTitle)」。", color: .secondaryLabelColor)
                    self.wordField.stringValue = ""
                    self.codeField.stringValue = ""
                    self.insertIndex = 0
                    self.refreshSameCode()
                    self.panel.makeFirstResponder(self.wordField)
                } else {
                    self.setStatus("已写入，但词库重载失败。", color: .systemRed)
                }
            }
            return true
        } catch {
            setStatus(error.localizedDescription, color: .systemRed)
            return false
        }
    }

    // 没有同码词时不写权重；有的话按当前插入位置和幅度计算。
    private func computedWeight() -> Int? {
        let weights = peers.map(\.weight)
        guard !weights.isEmpty else { return nil }
        return CandidateRankWeight.inserted(at: insertIndex, among: weights, step: step)
    }

    private func updatePlacementHint() {
        let code = codeField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else {
            placementLabel.stringValue = ""
            return
        }
        if lookupPending {
            placementLabel.stringValue = "正在查找同码词…"
            return
        }
        guard let weight = computedWeight() else {
            placementLabel.stringValue = "没有同码词，不写权重"
            return
        }
        let actual = CandidateRankWeight.index(for: weight, among: peers.map(\.weight))
        placementLabel.stringValue = "第 \(actual + 1) 位 · 权重 \(weight)"
    }

    private func weightControls() -> NSView {
        let row = NSStackView(views: [stepControl, placementLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    private func chooseInsertIndex(_ index: Int) {
        insertIndex = index
        rebuildSameCodeChips()
        updatePlacementHint()
        fitPanel(anchorTop: panel.isVisible)
    }

    // Command+A / C / V / X / Z。输入法进程没有编辑菜单时，这些快捷键不会自动生效。
    private func performStandardEdit(_ event: NSEvent) -> Bool {
        guard let editor = panel.firstResponder as? NSTextView,
              let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        switch key {
        case "a":
            editor.selectAll(nil)
        case "c":
            editor.copy(nil)
        case "x":
            editor.cut(nil)
        case "v":
            editor.paste(nil)
        case "z":
            if event.modifierFlags.contains(.shift) {
                editor.undoManager?.redo()
            } else {
                editor.undoManager?.undo()
            }
        default:
            return false
        }
        return true
    }

    private func labeled(
        _ title: String,
        _ field: NSView,
        alignment: NSLayoutConstraint.Attribute = .centerY
    ) -> NSView {
        let caption = NSTextField(labelWithString: title)
        caption.font = .systemFont(ofSize: 12)
        caption.alignment = .right
        caption.translatesAutoresizingMaskIntoConstraints = false
        caption.widthAnchor.constraint(equalToConstant: 36).isActive = true
        caption.setContentHuggingPriority(.required, for: .horizontal)
        field.translatesAutoresizingMaskIntoConstraints = false
        // 标签固定宽度，输入框占满这一行剩余空间
        field.setContentHuggingPriority(.init(1), for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [caption, field])
        row.orientation = .horizontal
        row.alignment = alignment
        row.distribution = .fill
        row.spacing = 8
        return row
    }
}

// MARK: - 方块

private struct QuickAddChipItem {
    enum Kind {
        case group(Int)
        case peer(Int)
        case newWord
        case moveToEnd
    }

    var title: String
    var kind: Kind
    var selected = false
}

/// 分组名按正常字号横向换行。选中的高亮，名称完整显示。
private final class QuickAddGroupBoard: NSView {
    var onSelect: ((Int) -> Void)?
    private(set) var contentHeight: CGFloat = 22
    private var labels: [QuickAddGroupNameView] = []
    private let rowHeight: CGFloat = 20
    private let spacingX: CGFloat = 12
    private let spacingY: CGFloat = 6

    override var isFlipped: Bool { true }

    func reload(titles: [String], selected: Int, width: CGFloat) {
        labels.forEach { $0.removeFromSuperview() }
        labels = titles.enumerated().map { index, title in
            let label = QuickAddGroupNameView(title: title, index: index)
            label.isSelected = index == selected
            addSubview(label)
            return label
        }
        layoutNames(width: width)
    }

    func setSelected(_ index: Int) {
        for label in labels {
            label.isSelected = label.index == index
        }
    }

    private func layoutNames(width: CGFloat) {
        let maxWidth = max(width, 80)
        var x: CGFloat = 0
        var y: CGFloat = 0
        for label in labels {
            let size = label.fittingNameSize(maxWidth: maxWidth, height: rowHeight)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacingY
            }
            label.frame = NSRect(x: x, y: y, width: size.width, height: size.height)
            x += size.width + spacingX
        }
        contentHeight = labels.isEmpty ? 0 : y + rowHeight
        frame = NSRect(x: 0, y: 0, width: maxWidth, height: max(contentHeight, 1))
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let label = labels.first(where: { $0.frame.contains(point) }) else { return }
        onSelect?(label.index)
    }
}

private final class QuickAddGroupNameView: NSView {
    let index: Int
    private let title: String
    private let label = NSTextField(labelWithString: "")
    var isSelected = false {
        didSet { applyStyle() }
    }

    init(title: String, index: Int) {
        self.title = title
        self.index = index
        super.init(frame: .zero)
        label.stringValue = title
        label.font = .systemFont(ofSize: 13)
        label.lineBreakMode = .byClipping
        label.drawsBackground = false
        label.isBordered = false
        label.isEditable = false
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func fittingNameSize(maxWidth: CGFloat, height: CGFloat) -> NSSize {
        // 按选中时的半粗体量宽度，选中前后都不会裁字。
        let previous = label.font
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.sizeToFit()
        let width = min(ceil(label.fittingSize.width) + 1, maxWidth)
        label.font = previous
        return NSSize(width: max(width, 12), height: height)
    }

    private func applyStyle() {
        if isSelected {
            label.font = .systemFont(ofSize: 13, weight: .semibold)
            label.textColor = .controlAccentColor
        } else {
            label.font = .systemFont(ofSize: 13, weight: .regular)
            label.textColor = .secondaryLabelColor
        }
    }

    override func mouseDown(with event: NSEvent) {
        superview?.mouseDown(with: event)
    }
}

/// 横向换行排列的方块。同编码词用这一套。
private class QuickAddChipBoard: NSView {
    var onSelect: ((Int) -> Void)?
    var contentHeight: CGFloat { layoutHeight }
    fileprivate var layoutHeight: CGFloat = 28
    private var items: [QuickAddChipItem] = []
    private var chips: [QuickAddChipView] = []
    private let chipHeight: CGFloat = 26
    private let spacingX: CGFloat = 6
    private let spacingY: CGFloat = 6

    override var isFlipped: Bool { true }

    func reload(titles: [String], selected: Int, width: CGFloat) {
        items = titles.enumerated().map { index, title in
            QuickAddChipItem(title: title, kind: .group(index), selected: index == selected)
        }
        rebuildChips()
        layoutChips(width: width)
    }

    func setSelected(_ index: Int) {
        for i in items.indices {
            if case .group(let group) = items[i].kind {
                items[i].selected = group == index
            }
        }
        for (i, chip) in chips.enumerated() where items.indices.contains(i) {
            chip.apply(items[i])
        }
    }

    fileprivate func rebuildChips() {
        chips.forEach { $0.removeFromSuperview() }
        chips = items.map { item in
            let chip = QuickAddChipView()
            chip.apply(item)
            addSubview(chip)
            return chip
        }
    }

    @discardableResult
    fileprivate func layoutChips(width: CGFloat) -> CGFloat {
        let maxWidth = max(width, 80)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for (index, chip) in chips.enumerated() {
            let size = chip.fittingChipSize(maxWidth: maxWidth, height: chipHeight)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacingY
                rowHeight = 0
            }
            chip.frame = NSRect(x: x, y: y, width: size.width, height: size.height)
            chip.itemIndex = index
            x += size.width + spacingX
            rowHeight = max(rowHeight, size.height)
        }
        layoutHeight = chips.isEmpty ? 0 : y + rowHeight
        frame = NSRect(x: 0, y: 0, width: maxWidth, height: max(layoutHeight, 1))
        return layoutHeight
    }

    fileprivate func chipIndex(at point: NSPoint) -> Int? {
        chips.firstIndex { $0.frame.contains(point) }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = chipIndex(at: point), items.indices.contains(index) else { return }
        if case .group(let group) = items[index].kind {
            onSelect?(group)
        }
    }
}

/// 同码词横向换行。点现有词插到它前面，拖动新词时用虚线框占位。
private final class QuickAddSameCodeBoard: QuickAddChipBoard {
    var onChooseInsertIndex: ((Int) -> Void)?
    var onPreviewInsertIndex: ((Int) -> Void)?

    private var peers: [SameCodePeer] = []
    private var newText = ""
    private var insertIndex = 0
    private var step = 5
    private var boardWidth: CGFloat = 400
    private var dragging = false
    private var dragOriginIndex = 0
    private var dragHoverIndex: Int?
    private var overlay: QuickAddChipView?
    private var placeholder: QuickAddPlaceholderView?
    private var dragGrab = NSPoint.zero

    func reload(peers: [SameCodePeer], newText: String, insertIndex: Int, step: Int, width: CGFloat) {
        if dragging { return }
        self.peers = peers
        self.newText = newText
        self.insertIndex = insertIndex
        self.step = step
        boardWidth = width
        rebuildSlots()
    }

    private func rebuildSlots() {
        let weights = peers.map(\.weight)
        guard !weights.isEmpty else {
            reload(titles: [], selected: -1, width: boardWidth)
            return
        }
        let weight = CandidateRankWeight.inserted(at: insertIndex, among: weights, step: step)
        let actual = CandidateRankWeight.index(for: weight, among: weights)
        let limit = min(peers.count, 40)
        var next: [QuickAddChipItem] = []
        let fresh = QuickAddChipItem(title: newText.isEmpty ? "新词" : newText, kind: .newWord)
        if actual >= limit {
            for index in 0..<limit {
                next.append(QuickAddChipItem(title: peers[index].text, kind: .peer(index)))
            }
            next.append(fresh)
        } else {
            for index in 0...limit {
                if index == actual { next.append(fresh) }
                if index < limit {
                    next.append(QuickAddChipItem(title: peers[index].text, kind: .peer(index)))
                }
            }
        }
        if actual < peers.count {
            next.append(QuickAddChipItem(title: "末", kind: .moveToEnd))
        }
        setItems(next)
        layoutChips(width: boardWidth)
        if dragging {
            hideNewWordChip()
            placePlaceholder()
        }
    }

    private func setItems(_ next: [QuickAddChipItem]) {
        // 父类 items 是 private，这里通过重新加载实现不了异构芯片，改为自己重建。
        storedChips.forEach { $0.removeFromSuperview() }
        storedItems = next
        storedChips = next.map { item in
            let chip = QuickAddChipView()
            chip.apply(item)
            addSubview(chip)
            return chip
        }
        // 拖动时占位框和新词浮层要留在方块上面。
        if let placeholder { addSubview(placeholder) }
        if let overlay { addSubview(overlay) }
    }

    private var storedItems: [QuickAddChipItem] = []
    private var storedChips: [QuickAddChipView] = []

    @discardableResult
    override func layoutChips(width: CGFloat) -> CGFloat {
        boardWidth = max(width, 80)
        let maxWidth = boardWidth
        var x: CGFloat = 4
        var y: CGFloat = 6
        var rowHeight: CGFloat = 0
        for (index, chip) in storedChips.enumerated() {
            let size = chip.fittingChipSize(maxWidth: maxWidth - 8, height: 26)
            if x > 4, x + size.width > maxWidth - 4 {
                x = 4
                y += rowHeight + 6
                rowHeight = 0
            }
            chip.frame = NSRect(x: x, y: y, width: size.width, height: size.height)
            chip.itemIndex = index
            x += size.width + 6
            rowHeight = max(rowHeight, size.height)
        }
        let height = storedChips.isEmpty ? 0 : y + rowHeight + 6
        frame = NSRect(x: 0, y: 0, width: maxWidth, height: max(height, 1))
        layoutHeight = height
        return height
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let start = convert(event.locationInWindow, from: nil)
        guard let index = storedChips.firstIndex(where: { $0.frame.contains(start) }),
              storedItems.indices.contains(index) else { return }
        let item = storedItems[index]
        var draggingNow = false
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .keyDown]) {
            switch next.type {
            case .leftMouseDragged:
                let point = convert(next.locationInWindow, from: nil)
                if !draggingNow {
                    guard case .newWord = item.kind else { continue }
                    guard hypot(point.x - start.x, point.y - start.y) >= 4 else { continue }
                    draggingNow = true
                    beginDrag(from: index, at: start)
                }
                updateDrag(at: point)
            case .leftMouseUp:
                if draggingNow {
                    finishDrag(commit: true)
                } else {
                    handleClick(item)
                }
                return
            case .keyDown where draggingNow && next.keyCode == UInt16(kVK_Escape):
                finishDrag(commit: false)
                return
            default:
                break
            }
        }
    }

    private func handleClick(_ item: QuickAddChipItem) {
        switch item.kind {
        case .peer(let index):
            onChooseInsertIndex?(index)
        case .moveToEnd:
            onChooseInsertIndex?(peers.count)
        case .newWord, .group:
            break
        }
    }

    private func beginDrag(from index: Int, at point: NSPoint) {
        dragging = true
        dragOriginIndex = insertIndex
        dragHoverIndex = insertIndex
        let chip = storedChips[index]
        dragGrab = NSPoint(x: point.x - chip.frame.minX, y: point.y - chip.frame.minY)
        let ghost = QuickAddChipView()
        ghost.apply(QuickAddChipItem(title: chip.title, kind: .newWord))
        ghost.frame = chip.frame
        ghost.wantsLayer = true
        ghost.layer?.masksToBounds = false
        ghost.layer?.shadowColor = NSColor.black.cgColor
        ghost.layer?.shadowOpacity = 0.22
        ghost.layer?.shadowRadius = 6
        ghost.layer?.shadowOffset = CGSize(width: 0, height: -2)
        addSubview(ghost)
        overlay = ghost
        let box = QuickAddPlaceholderView(frame: chip.frame)
        addSubview(box)
        placeholder = box
        hideNewWordChip()
    }

    private func updateDrag(at point: NSPoint) {
        guard dragging, let overlay else { return }
        overlay.frame.origin = NSPoint(x: point.x - dragGrab.x, y: point.y - dragGrab.y)
        let target = targetInsertIndex(at: point)
        movePreview(to: target)
        placePlaceholder()
        overlay.frame.origin = NSPoint(x: point.x - dragGrab.x, y: point.y - dragGrab.y)
        addSubview(overlay)
    }

    private func movePreview(to index: Int) {
        guard index != insertIndex else { return }
        let weights = peers.map(\.weight)
        guard !weights.isEmpty else { return }
        let nextPlace = CandidateRankWeight.index(
            for: CandidateRankWeight.inserted(at: index, among: weights, step: step),
            among: weights
        )
        let currentPlace = CandidateRankWeight.index(
            for: CandidateRankWeight.inserted(at: insertIndex, among: weights, step: step),
            among: weights
        )
        // 权重相同的一段不能插到中间，名次没变就先别重排。
        guard nextPlace != currentPlace else { return }
        insertIndex = index
        dragHoverIndex = index
        onPreviewInsertIndex?(index)
        rebuildSlots()
    }

    private func hideNewWordChip() {
        for (index, item) in storedItems.enumerated() where storedChips.indices.contains(index) {
            if case .newWord = item.kind {
                storedChips[index].alphaValue = 0
            }
        }
    }

    private func placePlaceholder() {
        guard let placeholder else { return }
        if let chip = storedChips.enumerated().first(where: { storedItems[$0.offset].kind.isNewWord })?.element {
            placeholder.frame = chip.frame
            placeholder.isHidden = false
        } else {
            placeholder.isHidden = true
        }
    }

    // 落在哪条词上，新词就插到它前面。
    private func targetInsertIndex(at point: NSPoint) -> Int {
        if storedChips.isEmpty { return insertIndex }
        if let first = storedChips.first, point.y < first.frame.minY - 4 {
            return 0
        }
        if let last = storedChips.last, point.y > last.frame.maxY + 8 {
            return peers.count
        }
        var bestDistance = CGFloat.greatestFiniteMagnitude
        var bestIndex = insertIndex
        var bestMidY = CGFloat.greatestFiniteMagnitude
        for (index, chip) in storedChips.enumerated() where storedItems.indices.contains(index) {
            let target: Int
            switch storedItems[index].kind {
            case .newWord:
                target = insertIndex
            case .peer(let peer):
                target = peer
            case .moveToEnd:
                target = peers.count
            case .group:
                continue
            }
            let dx = max(0, max(chip.frame.minX - point.x, point.x - chip.frame.maxX))
            let dy = max(0, max(chip.frame.minY - point.y, point.y - chip.frame.maxY))
            let distance = hypot(dx, dy)
            if distance < bestDistance - 0.5 || (abs(distance - bestDistance) <= 0.5 && chip.frame.midY < bestMidY) {
                bestDistance = distance
                bestIndex = target
                bestMidY = chip.frame.midY
            }
        }
        return bestIndex
    }

    private func finishDrag(commit: Bool) {
        guard dragging else { return }
        let chosen = dragHoverIndex ?? insertIndex
        overlay?.removeFromSuperview()
        overlay = nil
        placeholder?.removeFromSuperview()
        placeholder = nil
        dragging = false
        storedChips.forEach { $0.alphaValue = 1 }
        if commit {
            insertIndex = chosen
            onChooseInsertIndex?(chosen)
        } else {
            insertIndex = dragOriginIndex
            onPreviewInsertIndex?(dragOriginIndex)
            rebuildSlots()
        }
        dragHoverIndex = nil
    }
}

private extension QuickAddChipItem.Kind {
    var isNewWord: Bool {
        if case .newWord = self { return true }
        return false
    }
}

private final class QuickAddChipView: NSView {
    private let label = NSTextField(labelWithString: "")
    private(set) var title = ""
    var itemIndex = 0
    private var item: QuickAddChipItem?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.alignment = .center
        label.lineBreakMode = .byClipping
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if let item { apply(item) }
    }

    func apply(_ item: QuickAddChipItem) {
        self.item = item
        title = item.title
        label.stringValue = item.title
        layer?.borderWidth = 0
        switch item.kind {
        case .group:
            if item.selected {
                layer?.backgroundColor = NSColor.controlAccentColor.cgColor
                label.textColor = .white
            } else {
                paintChip(fill: Self.peerFill, text: .labelColor)
            }
        case .newWord:
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = NSColor.controlAccentColor.cgColor
            }
            label.textColor = .white
        case .moveToEnd:
            paintChip(fill: Self.endFill, text: .labelColor)
        case .peer:
            // 实心灰底，避免淡底和文字、窗口底色糊在一起。
            paintChip(fill: Self.peerFill, text: .labelColor)
        }
    }

    private func paintChip(fill: NSColor, text: NSColor) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = fill.cgColor
            layer?.borderWidth = 1
            layer?.borderColor = Self.peerBorder.cgColor
        }
        label.textColor = text
    }

    // 接近系统灰块，浅色和深色下都和正文拉开。
    private static let peerFill = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.32, green: 0.32, blue: 0.34, alpha: 1)
            : NSColor(srgbRed: 0.86, green: 0.86, blue: 0.88, alpha: 1)
    }

    private static let endFill = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.24, green: 0.24, blue: 0.26, alpha: 1)
            : NSColor(srgbRed: 0.92, green: 0.92, blue: 0.94, alpha: 1)
    }

    private static let peerBorder = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.48, green: 0.48, blue: 0.50, alpha: 1)
            : NSColor(srgbRed: 0.68, green: 0.68, blue: 0.71, alpha: 1)
    }

    func fittingChipSize(maxWidth: CGFloat, height: CGFloat) -> NSSize {
        label.sizeToFit()
        // 文字框自身还有左右内边距，按 fittingSize 留足，避免词被裁成省略号。
        let width = min(max(ceil(label.fittingSize.width) + 18, 36), maxWidth)
        return NSSize(width: width, height: height)
    }

    override func mouseDown(with event: NSEvent) {
        superview?.mouseDown(with: event)
    }
}

private final class QuickAddPlaceholderView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.75, dy: 0.75)
        let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
        NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
        path.fill()
        path.lineWidth = 1.5
        path.setLineDash([3, 2], count: 2, phase: 0)
        NSColor.controlAccentColor.setStroke()
        path.stroke()
    }
}
