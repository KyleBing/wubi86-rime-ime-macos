import AppKit
import Carbon
import InputMethodKit

// 候选条和光标旁的中/英提示各留一个。IMK 会为每个输入框留一个控制器，窗口不能跟着建。
enum IMEChrome {
    static let candidates = CandidatePanelController()
    static let modeHint = ModeHintController()
}

/// 玫枫五笔 IMK 控制器：inline preedit + 非激活候选条
@objc(MeifengInputController)
final class MeifengInputController: IMKInputController {
    enum ShiftEventSource: String {
        case imk
        case globalMonitor
    }

    private static weak var activeController: MeifengInputController?
    private static var serverActive = false
    static var hasActiveServer: Bool { serverActive && activeController != nil }
    // 全进程共用。每个输入框都有一个控制器，不能各建一套窗口。
    private var panel: CandidatePanelController { IMEChrome.candidates }
    private var modeHint: ModeHintController { IMEChrome.modeHint }
    private var currentClient: (any IMKTextInput)?
    // 中英模式跟输入法进程走，换输入框 / 新建控制器时不要丢。
    private static var sharedAsciiMode = false
    private var asciiMode: Bool {
        get { Self.sharedAsciiMode }
        set { Self.sharedAsciiMode = newValue }
    }
    // 取消已经排上、但输入框已经失焦的光标提示。
    private var caretHintToken = 0
    // 这段时间内系统清浮层时，保留刚出现的中/英提示。
    private var caretHintArmedUntil: Date?
    // 粘性与去重状态挂进程上：IMK 和全局监听可能各收一半或乱序收到同一按下/抬起。
    private static var shiftIsDown = false
    private static var shiftIsSticky = false
    private static var sawOtherKeyWithShift = false
    private static var lastFlagsTimestamp: TimeInterval = 0
    private static var lastFlagsKeyCode: UInt16 = 0
    private static var lastFlagsShiftDown = false
    private static var lastShiftDownTimestamp: TimeInterval = 0
    // 大写锁定状态；提示里大写优先于中英
    private var capsLockOn = false
    // 预置候选（date / time）由输入法自行分页，记录当前页与所属编码。
    private var specialPage = 0
    private var specialPreedit = ""
    // 输入法自己的标点候选，不交给 Rime。
    private var punctSymbols: [String] = []
    private var punctPage = 0
    // 数字后的半角标点只看上一次输入，不看光标前已经有的文字。
    private enum RecentInput {
        case other
        case digit
        // 上一次因为数字才上屏的半角标点，再按同一键换回中文。
        case halfWidthAfterDigit(String)
    }
    private var recentInput: RecentInput = .other
    // 中文引号、单引号：第一次前引号，第二次后引号。
    private var quotePair = PunctuationPrefs.PairState()
    // 四码打满且无候选时，Rime 不再收字母；多出来的英文攒在这里，标点时一并上屏
    private var unmatchedOverflow = ""
    // 强引用，避免设置窗口闪一下被释放
    private var preferencesWindowController: MeifengPreferencesWindowController?
    // 菜单交给另一个进程绘制，必须自己留着，否则项会被释放掉
    private var inputMenu: NSMenu?
    // 当前这次 handle 是否来自系统按键重复（长按退格加速用）
    private var handlingKeyRepeat = false

    private func log(_ msg: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(msg)\n"
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/MeifengWubi-ime.log")
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: url.path) {
                if let handle = try? FileHandle(forWritingTo: url) {
                    defer { try? handle.close() }
                    try? handle.seekToEnd()
                    try? handle.write(contentsOf: data)
                }
            } else {
                try? data.write(to: url)
            }
        }
        NSLog("[MeifengWubi] %@", msg)
    }

    override init!(server: IMKServer!, delegate: Any!, client inputClient: Any!) {
        super.init(server: server, delegate: delegate, client: inputClient)
        currentClient = inputClient as? IMKTextInput
        log("init controller client=\(String(describing: inputClient))")
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(inputSourceChanged),
            name: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil
        )
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
    }

    // 必须声明，否则部分系统路径不会把按键交给 handle
    override func recognizedEvents(_ sender: Any!) -> Int {
        Int(NSEvent.EventTypeMask.keyDown.rawValue | NSEvent.EventTypeMask.flagsChanged.rawValue)
    }

    override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        currentClient = (sender as? IMKTextInput) ?? (client() as? IMKTextInput)
        Self.activeController = self
        Self.serverActive = true
        ShiftTapMonitor.refreshSelected()
        RimeSession.shared.prepareInBackground()
        let busy = RimeSession.shared.menuExplanation
        log("activateServer rime=\(busy ?? "ready") ascii=\(asciiMode) client=\(currentClient != nil)")
        // 记录当前大小写状态，光标提示要优先显示「大写」
        capsLockOn = NSEvent.modifierFlags.contains(.capsLock)
        // 光标出现时先标出当前中/英，避免打字后才发现要切换。可在设置里关闭。
        // 腾讯宿主失活栈脆弱，切入时也不主动刷光标几何提示。
        if IMEAppearancePrefs.showCaretModeHint, !IMEHostWorkarounds.skipsClientTeardown() {
            scheduleModeHintAtCaret()
        }
    }

    override func deactivateServer(_ sender: Any!) {
        caretHintToken += 1
        caretHintArmedUntil = nil
        commitOrClearPending()
        clearPunctuation()
        recentInput = .other
        quotePair.reset()
        // 新输入框可能已经激活并画出提示，这里不能把那一套收掉。
        hideSharedChrome()
        if Self.activeController === self {
            Self.serverActive = false
        }
        if !IMEHostWorkarounds.skipsClientTeardown() {
            clearMarkedText()
        }
        super.deactivateServer(sender)
        log("deactivateServer")
    }

    override func hidePalettes() {
        clearPunctuation()
        // 光标提示刚排上时，有的客户端会顺手清一次浮层，这时别把提示清掉。
        if Self.activeController === self,
           let until = caretHintArmedUntil, Date() < until {
            super.hidePalettes()
            return
        }
        hideSharedModeHint()
        super.hidePalettes()
    }

    override func commitComposition(_ sender: Any!) {
        commitOrClearPending(forceCommitRaw: true)
        clearPunctuation()
        clearMarkedText()
    }

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        // 系统偶发传入 NSNull，直接读 event 会在输入法进程里崩。
        if event == nil || (event as AnyObject) is NSNull { return false }
        guard let event else { return false }
        // 这次按键若结束了编码，再加载自动同步写回的用户词。
        defer { UserDictEngineReload.flushIfIdle() }
        // 按键最终交给当前软件时记下，用来判断下一次标点是不是紧跟数字。
        var passToClient = false
        defer { if passToClient { noteKeyPassedToClient(event) } }
        currentClient = (sender as? IMKTextInput) ?? currentClient
        Self.activeController = self
        // isARepeat 只对 keyDown / keyUp 有效。flagsChanged 上读会触发 NSEvent 断言。
        handlingKeyRepeat = false

        if event.type == .flagsChanged {
            let toggled = Self.applyShiftFlags(event, source: .imk)
            // 删除确认框、排序框、造词框开着时吞掉 flagsChanged，不切换中英。
            if DeleteCandidatePanel.shared.isOpen
                || CandidateRankPanel.shared.isOpen
                || QuickAddWordPanel.shared.isOpen {
                return true
            }
            return toggled
        }
        guard event.type == .keyDown else { return false }
        handlingKeyRepeat = event.isARepeat
        Self.syncShiftFromKeyDown(event)
        if DeleteCandidatePanel.shared.isOpen {
            return DeleteCandidatePanel.shared.handleKey(event)
        }
        if CandidateRankPanel.shared.isOpen {
            return CandidateRankPanel.shared.handleKey(event)
        }
        // 开始输入后收起模式提示，避免盖住编码或候选。
        modeHint.hide()

        if let editing = QuickAddWordPanel.shared.claimEditingKey(event) {
            // 造词框自己吃掉的键（移动光标、退格、编码框直输）打断「刚输入了数字」。
            if editing {
                recentInput = .other
            }
            return editing
        }

        guard RimeSession.shared.beginInput() else {
            log("handle: rime not ready (\(RimeSession.shared.menuExplanation ?? "busy"))")
            passToClient = true
            return false
        }
        defer { RimeSession.shared.endInput() }

        // 候选出现时：造词那组修饰键 + 数字，删除对应候选。要放在 Command 提前返回之前。
        if handleDeleteCandidateShortcut(event) {
            return true
        }
        // 同一组修饰键 + 0：拖动排序当前候选，只改被拖动那一条的权重。
        if handleRankCandidatesShortcut(event) {
            return true
        }

        // 有 Command 交给系统
        if event.modifierFlags.contains(.command) {
            return false
        }

        // 回车清码：编码中按回车只清掉编码，不把字母上屏。放在标点之前，避免被 Rime 当作上屏处理。
        if !asciiMode, RimeBehaviorPrefs.enterClearsCode,
           event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter),
           event.modifierFlags.intersection([.control, .option]).isEmpty,
           RimeSession.shared.bridgeEngine.peekSnapshot()?.isComposing == true {
            unmatchedOverflow = ""
            RimeSession.shared.bridgeEngine.clearComposition()
            clearPunctuation()
            clearMarkedText()
            specialPreedit = ""
            specialPage = 0
            recentInput = .other
            return true
        }

        // 退格：有溢出码先削溢出；无编码时直接交给宿主，长按回删才跟系统一样快。
        if !asciiMode,
           event.keyCode == UInt16(kVK_Delete),
           event.modifierFlags.intersection([.control, .option, .command]).isEmpty {
            if !unmatchedOverflow.isEmpty {
                unmatchedOverflow.removeLast()
                return consumeRimeUpdate()
            }
            if punctSymbols.isEmpty,
               RimeSession.shared.bridgeEngine.peekSnapshot()?.isComposing != true {
                passToClient = true
                return false
            }
        }

        // 标点在输入法里处理。有候选时交给 Rime，避免打断翻页和选词；无候选时先顶英文上屏再出标点。
        if !asciiMode, let handled = handlePunctuationKey(event) {
            return handled
        }

        // 预置候选不在 Rime 菜单里，选词 / 翻页键需自行处理。
        if !asciiMode, let handled = handleSpecialCandidateKey(event) {
            return handled
        }

        // 数字选词。只有 1–9 才取上下文，字母键不再为了这次判断问一遍 librime。
        if let chars = event.charactersIgnoringModifiers,
           let ch = chars.first,
           ch >= "1", ch <= "9",
           let snap = RimeSession.shared.bridgeEngine.snapshot(),
           snap.isComposing {
            let idx = Int(String(ch))! - 1
            if idx < snap.candidates.count {
                return selectCandidate(index: idx)
            }
        }

        if asciiMode {
            passToClient = true
            return false
        }

        guard let mapped = MacKeyMapper.map(event: event) else {
            passToClient = true
            return false
        }

        let engine = RimeSession.shared.bridgeEngine
        let letter: Character? = {
            guard let ch = event.charactersIgnoringModifiers?.first?.lowercased().first else { return nil }
            guard ch.isASCII, ch.isLetter else { return nil }
            return ch
        }()
        let beforeRaw = letter != nil ? engine.rawInput() : ""
        let handled = engine.processKey(mapped.keyCode, modifiers: mapped.modifiers)
        if handled { applyFourCodePolicies() }
        if let letter { absorbRejectedLetter(letter, beforeRaw: beforeRaw) }
        if handled || !unmatchedOverflow.isEmpty {
            return consumeRimeUpdate()
        }
        if engine.snapshot()?.isComposing == true {
            return true
        }
        passToClient = true
        return false
    }

    // MARK: - Private

    // 必须在造词面板成为关键窗口前读取，否则原应用的选区可能已经收起。
    static func selectedTextFromActiveClient() -> String? {
        guard let controller = activeController,
              let client = controller.currentClient ?? (controller.client() as? IMKTextInput) else {
            return nil
        }
        let range = client.selectedRange()
        guard range.location != NSNotFound, range.length > 0,
              let selected = client.attributedSubstring(from: range)?.string else {
            return nil
        }
        let text = selected.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    // 当前编码命中预置候选时，按设置里的选词 / 翻页键操作；返回 nil 表示交给 Rime 继续处理。
    private func handleSpecialCandidateKey(_ event: NSEvent) -> Bool? {
        guard let snap = RimeSession.shared.bridgeEngine.snapshot(),
              snap.isComposing,
              let preedit = snap.preedit,
              let special = DateTimeCandidates.candidates(for: preedit),
              !special.isEmpty,
              event.modifierFlags.intersection([.control, .option]).isEmpty,
              let ch = event.charactersIgnoringModifiers?.first else {
            return nil
        }
        let pageSize = IMEAppearancePrefs.pageSize
        let pageCount = (special.count + pageSize - 1) / pageSize
        syncSpecialPage(preedit: preedit)

        // 选中当前页第 n 个（0 起）。
        func pick(_ n: Int) -> Bool {
            let index = specialPage * pageSize + n
            guard n < pageSize, special.indices.contains(index) else { return true }
            commitSpecial(special[index])
            return true
        }

        // 翻页到头 / 到尾即停，不循环。
        func turn(_ delta: Int) -> Bool {
            let target = min(max(specialPage + delta, 0), pageCount - 1)
            if target != specialPage {
                specialPage = target
                showCandidates(special, preedit: preedit)
            }
            return true
        }

        if let digit = ch.wholeNumberValue, (1...9).contains(digit) {
            return pick(digit - 1)
        }
        if ch == " " {
            return pick(0)
        }
        if RimeBehaviorPrefs.secondThirdKeys == .semicolonApostrophe {
            if ch == ";" { return pick(1) }
            if ch == "'" { return pick(2) }
        }

        let paging = RimeBehaviorPrefs.pagingKeys
        let minusEqual = paging == .minusEqual || paging == .minusAndComma
        let commaPeriod = paging == .commaPeriod || paging == .minusAndComma
        let brackets = paging == .brackets
        switch ch {
        case "-" where minusEqual, "," where commaPeriod, "[" where brackets:
            return turn(-1)
        case "=" where minusEqual, "." where commaPeriod, "]" where brackets:
            return turn(1)
        default:
            break
        }
        // PageUp / PageDown 也可翻页。
        switch Int(event.keyCode) {
        case kVK_PageUp:
            return turn(-1)
        case kVK_PageDown:
            return turn(1)
        default:
            return nil
        }
    }

    // 拦截标点。组字且无候选时先顶编码上屏再出标点；有候选时返回 nil，继续交给 Rime。
    private func handlePunctuationKey(_ event: NSEvent) -> Bool? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.control) || flags.contains(.option) {
            return nil
        }
        let snap = RimeSession.shared.bridgeEngine.peekSnapshot()
        let composing = snap?.isComposing == true
        let ch = event.characters

        if !punctSymbols.isEmpty {
            if event.keyCode == 53 {
                clearPunctuation()
                return true
            }
            if let ch, handlePunctuationNavigation(ch, keyCode: event.keyCode) {
                return true
            }
            // 标点候选开着时再按标点，改输出这一颗。
            if let ch, !composing, let item = PunctuationPrefs.item(for: ch) {
                applyPunctuation(item)
                return true
            }
            clearPunctuation()
            return nil
        }

        guard let ch, let item = PunctuationPrefs.item(for: ch) else {
            return nil
        }
        if composing {
            let preedit = snap?.preedit ?? ""
            let hasSpecial = DateTimeCandidates.candidates(for: preedit) != nil
            // 有候选（含日期时间预置）时不拦截，留给翻页和选词。
            if hasSpecial || !(snap?.candidates.isEmpty ?? true) {
                return nil
            }
            commitRawComposition()
        } else if !unmatchedOverflow.isEmpty {
            commitRawComposition()
        }
        applyPunctuation(item)
        return true
    }

    /// 把当前编码（英文）和四码之后多出来的字母直接上屏并清空组字。调用方须已持有 beginInput。
    private func commitRawComposition() {
        let overflow = unmatchedOverflow
        unmatchedOverflow = ""
        let engine = RimeSession.shared.bridgeEngine
        let snap = engine.peekSnapshot()
        let composing = snap?.isComposing == true
        guard composing || !overflow.isEmpty else { return }
        var raw = ""
        if composing {
            let preedit = snap?.preedit ?? ""
            let typed = engine.rawInput()
            let code = typed.isEmpty ? preedit : typed
            raw = String(code.filter { $0.isLetter || $0.isNumber })
        }
        let combined = raw + overflow
        if !combined.isEmpty {
            insertText(combined)
        }
        engine.clearComposition()
        clearMarkedText()
        hideSharedCandidatePanel()
        specialPreedit = ""
        specialPage = 0
    }

    // 标点候选的选词和翻页。处理了返回 true。
    private func handlePunctuationNavigation(_ ch: String, keyCode: UInt16) -> Bool {
        let pageSize = IMEAppearancePrefs.pageSize
        let pageCount = max((punctSymbols.count + pageSize - 1) / pageSize, 1)
        func pick(_ n: Int) -> Bool {
            let index = punctPage * pageSize + n
            guard n < pageSize, punctSymbols.indices.contains(index) else { return true }
            commitPunctuation(punctSymbols[index])
            return true
        }
        func turn(_ delta: Int) -> Bool {
            let target = min(max(punctPage + delta, 0), pageCount - 1)
            if target != punctPage {
                punctPage = target
                showPunctuationPage()
            }
            return true
        }
        if let digit = Int(ch), (1...9).contains(digit) {
            return pick(digit - 1)
        }
        if ch == " " {
            return pick(0)
        }
        let paging = RimeBehaviorPrefs.pagingKeys
        let minusEqual = paging == .minusEqual || paging == .minusAndComma
        let commaPeriod = paging == .commaPeriod || paging == .minusAndComma
        let brackets = paging == .brackets
        switch ch {
        case "-" where minusEqual, "," where commaPeriod, "[" where brackets:
            return turn(-1)
        case "=" where minusEqual, "." where commaPeriod, "]" where brackets:
            return turn(1)
        default:
            break
        }
        switch Int(keyCode) {
        case kVK_PageUp:
            return turn(-1)
        case kVK_PageDown:
            return turn(1)
        default:
            return false
        }
    }

    private func applyPunctuation(_ item: PunctuationPrefs.Item) {
        let symbols = PunctuationPrefs.symbols(for: item.key)
        let mode = PunctuationPrefs.mode(for: item.key)
        // 数字后的半角标点单独处理，不走候选列表。
        if let decision = halfWidthPunctuationDecision(primary: symbols.first ?? item.key) {
            commitPunctuation(
                decision.text,
                replacingUTF16Length: decision.replaceUTF16,
                followsDigit: decision.followsDigit
            )
            return
        }
        if mode == .direct {
            commitPunctuation(quotePair.directSymbol(key: item.key, symbols: symbols))
            return
        }
        punctSymbols = symbols
        punctPage = 0
        showPunctuationPage()
    }

    private func showPunctuationPage() {
        let pageSize = IMEAppearancePrefs.pageSize
        let start = min(punctPage * pageSize, max(punctSymbols.count - 1, 0))
        let page = Array(punctSymbols[start..<min(start + pageSize, punctSymbols.count)])
        panel.show(candidates: page, codes: [], caretRect: insertionCaretRect()) { [weak self] idx in
            guard let self else { return }
            let index = self.punctPage * pageSize + idx
            guard self.punctSymbols.indices.contains(index) else { return }
            self.commitPunctuation(self.punctSymbols[index])
        }
    }

    private func commitPunctuation(_ text: String, replacingUTF16Length: Int = 0, followsDigit: Bool = false) {
        let inserted = insertText(text, replacingUTF16Length: replacingUTF16Length)
        // 半角是跟着数字上的，记下它，下一次同一键才能换回中文。
        if inserted, followsDigit {
            recentInput = .halfWidthAfterDigit(text)
        }
        clearPunctuation()
    }

    private struct PunctuationCommit {
        let text: String
        let replaceUTF16: Int
        let followsDigit: Bool
    }

    // 上一次输入是数字时上屏半角；再按一次，把这个半角换回中文标点。
    // 不读光标前的正文。句号是「.」，逗号是「,」，冒号是「:」。
    private func halfWidthPunctuationDecision(primary: String) -> PunctuationCommit? {
        let rules: [(chinese: String, ascii: String)] = [
            ("。", "."),
            ("，", ","),
            ("：", ":")
        ]
        guard let rule = rules.first(where: { $0.chinese == primary }) else { return nil }
        switch recentInput {
        case .digit:
            return PunctuationCommit(text: rule.ascii, replaceUTF16: 0, followsDigit: true)
        case .halfWidthAfterDigit(let ascii) where ascii == rule.ascii:
            return PunctuationCommit(text: rule.chinese, replaceUTF16: ascii.utf16.count, followsDigit: false)
        default:
            return nil
        }
    }

    private func isPlainDigit(_ ch: Character) -> Bool {
        (ch >= "0" && ch <= "9") || (ch >= "０" && ch <= "９")
    }

    // 直通给当前软件的按键不会经过 insertText，这里单独记上一次输入。
    private func noteKeyPassedToClient(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) || flags.contains(.control) || flags.contains(.option) {
            return
        }
        switch Int(event.keyCode) {
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
             kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown,
             kVK_Delete, kVK_ForwardDelete:
            recentInput = .other
            return
        default:
            break
        }
        guard let ch = event.characters, ch.utf16.count == 1 else { return }
        if ch.first?.isNewline == true {
            recentInput = .other
            return
        }
        noteRecentInput(ch)
    }

    // 上一次真正写进去的文字。只有末尾是数字，下一次才走半角标点。
    private func noteRecentInput(_ string: String) {
        guard let last = string.last else { return }
        recentInput = isPlainDigit(last) ? .digit : .other
    }

    private func clearPunctuation() {
        punctSymbols = []
        punctPage = 0
        hideSharedCandidatePanel()
    }

    // 编码变化时回到预置候选第一页。
    private func syncSpecialPage(preedit: String) {
        if preedit != specialPreedit {
            specialPreedit = preedit
            specialPage = 0
        }
    }

    // 预置候选上屏并清空 Rime 编码。
    private func commitSpecial(_ text: String) {
        insertText(text)
        unmatchedOverflow = ""
        RimeSession.shared.bridgeEngine.clearComposition()
        hideSharedCandidatePanel()
        clearMarkedText()
        specialPreedit = ""
        specialPage = 0
    }

    static func noteInputSourceInactive() {
        serverActive = false
        resetShiftState()
    }

    private static func resetShiftState() {
        shiftIsDown = false
        shiftIsSticky = false
        sawOtherKeyWithShift = false
    }

    private static func syncShiftFromKeyDown(_ event: NSEvent) {
        let ts = event.timestamp
        if event.modifierFlags.contains(.shift) {
            if ts == 0 || ts >= lastShiftDownTimestamp {
                sawOtherKeyWithShift = true
            }
        } else if shiftIsDown, ts == 0 || ts > lastShiftDownTimestamp {
            // 仅当按键晚于最近一次 Shift 按下时才复位，避免晚到的普通键打断刚按下的 Shift。
            resetShiftState()
        }
    }

    // IMK 与全局监听共用。按事件硬件时间戳去重并忽略乱序旧事件；松手立刻切，无防抖。
    @discardableResult
    static func applyShiftFlags(_ event: NSEvent, source: ShiftEventSource) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let shiftDown = flags.contains(.shift)
        let ts = event.timestamp
        let keyCode = event.keyCode
        let now = ProcessInfo.processInfo.systemUptime
        let hasValidTimestamp = ts > 0 && ts <= now + 5.0

        if hasValidTimestamp {
            if ts < lastFlagsTimestamp {
                return false
            }
            if ts == lastFlagsTimestamp, keyCode == lastFlagsKeyCode, shiftDown == lastFlagsShiftDown {
                return false
            }
            lastFlagsTimestamp = ts
            lastFlagsKeyCode = keyCode
            lastFlagsShiftDown = shiftDown
        }

        if DeleteCandidatePanel.shared.isOpen
            || CandidateRankPanel.shared.isOpen
            || QuickAddWordPanel.shared.isOpen {
            shiftIsDown = shiftDown
            shiftIsSticky = false
            sawOtherKeyWithShift = false
            return false
        }

        let controller = activeController
        let caps = flags.contains(.capsLock)
        if let controller, caps != controller.capsLockOn {
            controller.capsLockOn = caps
            controller.modeHint.show(
                asciiMode: controller.asciiMode,
                capsLock: caps,
                caretRect: controller.insertionCaretRect()
            )
        }

        let otherMods = flags.intersection([.command, .control, .option])
        let wasShiftDown = shiftIsDown
        shiftIsDown = shiftDown

        if shiftDown {
            if !otherMods.isEmpty {
                sawOtherKeyWithShift = true
                shiftIsSticky = false
            } else if !wasShiftDown {
                // 只在纯 Shift 的按下边沿臂卫；按住期间的重复/伴随修饰事件不清空 sawOtherKeyWithShift。
                sawOtherKeyWithShift = false
                shiftIsSticky = true
                if hasValidTimestamp {
                    lastShiftDownTimestamp = ts
                }
            }
            return false
        }

        let shouldToggle = wasShiftDown && shiftIsSticky && !sawOtherKeyWithShift
        shiftIsSticky = false
        sawOtherKeyWithShift = false
        // 输入习惯关掉后，单按 Shift 不再切中英；大写锁定提示仍走上面。
        guard shouldToggle, RimeBehaviorPrefs.shiftTogglesAscii else { return false }

        sharedAsciiMode.toggle()
        if let controller {
            controller.log("shift toggle ascii=\(sharedAsciiMode) source=\(source.rawValue)")
            let caret = controller.insertionCaretRect()
            if controller.asciiMode {
                controller.commitOrClearPending(forceCommitRaw: true)
                controller.hideSharedCandidatePanel()
                controller.clearMarkedText()
            }
            controller.modeHint.show(
                asciiMode: controller.asciiMode,
                capsLock: controller.capsLockOn,
                caretRect: caret
            )
        } else {
            IMEAppDelegate.appendLaunchLog("shift toggle ascii=\(sharedAsciiMode) source=\(source.rawValue) noController")
        }
        return true
    }

    // 空码清空、四码唯一都只在打满四码时发生，共用一次上下文。
    // 前三码用原始输入就能排除，不必先取候选。
    private func applyFourCodePolicies() {
        let clear = RimeBehaviorPrefs.clearEmptyCode
        let unique = RimeBehaviorPrefs.autoSelectUniqueFourCode
        guard clear || unique else { return }
        let engine = RimeSession.shared.bridgeEngine
        let typed = engine.rawInput()
        if !typed.isEmpty, !Self.isFullFourCode(typed) { return }
        guard let snap = engine.peekSnapshot(), snap.isComposing else { return }
        let preedit = snap.preedit ?? ""
        let code = typed.isEmpty ? preedit : typed
        guard Self.isFullFourCode(code) else { return }
        guard DateTimeCandidates.candidates(for: preedit) == nil else { return }
        if clear, snap.candidates.isEmpty {
            unmatchedOverflow = ""
            engine.clearComposition()
            return
        }
        guard unique, engine.candidateCount(upTo: 2) == 1 else { return }
        _ = engine.selectCandidate(index: 0)
    }

    // 恰好四码字母且不以 z 开头（z 是反查前缀）
    private static func isFullFourCode(_ code: String) -> Bool {
        guard code.count == 4, code.first?.lowercased() != "z" else { return false }
        return code.allSatisfy { $0.isASCII && $0.isLetter }
    }

    private func isUnmatched(_ snap: RimeContextSnapshot) -> Bool {
        guard snap.isComposing else { return false }
        if DateTimeCandidates.candidates(for: snap.preedit ?? "") != nil { return false }
        return snap.candidates.isEmpty
    }

    private func displayPreedit(_ preedit: String) -> String {
        guard !unmatchedOverflow.isEmpty else { return preedit }
        let typed = RimeSession.shared.bridgeEngine.rawInput()
        let code = typed.isEmpty ? preedit : typed
        return code + unmatchedOverflow
    }

    private func absorbRejectedLetter(_ letter: Character, beforeRaw: String) {
        let engine = RimeSession.shared.bridgeEngine
        let after = engine.rawInput()
        if after != beforeRaw {
            if let snap = engine.peekSnapshot(), !isUnmatched(snap) {
                unmatchedOverflow = ""
            }
            return
        }
        guard let snap = engine.peekSnapshot(), isUnmatched(snap) else { return }
        unmatchedOverflow.append(letter)
    }

    @discardableResult
    private func consumeRimeUpdate() -> Bool {
        let engine = RimeSession.shared.bridgeEngine
        guard let snap = engine.snapshot() else { return true }

        if !snap.candidates.isEmpty { unmatchedOverflow = "" }
        if let commit = snap.commitText, !commit.isEmpty {
            insertText(commit + unmatchedOverflow)
            unmatchedOverflow = ""
            clearMarkedText()
        } else if !snap.isComposing, !unmatchedOverflow.isEmpty {
            insertText(unmatchedOverflow)
            unmatchedOverflow = ""
            clearMarkedText()
        }

        let rimePreedit = snap.preedit ?? ""
        let preedit = displayPreedit(rimePreedit)
        let special = DateTimeCandidates.candidates(for: rimePreedit)
        let texts: [String] = special ?? snap.candidates.map(\.text)
        // 备注来自 Rime 候选的 comment；预置候选（日期时间）没有备注。
        let comments: [String] = special == nil ? snap.candidates.map { $0.comment ?? "" } : []

        if snap.isComposing || !texts.isEmpty || !unmatchedOverflow.isEmpty {
            setMarkedText(preedit)
            showCandidates(texts, comments: comments, preedit: rimePreedit)
        } else {
            hideSharedCandidatePanel()
            if snap.commitText == nil || snap.commitText?.isEmpty == true {
                clearMarkedText()
            }
        }
        return true
    }

    private func selectCandidate(index: Int) -> Bool {
        let engine = RimeSession.shared.bridgeEngine
        let preedit = engine.snapshot()?.preedit ?? ""
        if let special = DateTimeCandidates.candidates(for: preedit) {
            // index 为当前页内序号，换算到整张预置列表。
            syncSpecialPage(preedit: preedit)
            let absolute = specialPage * IMEAppearancePrefs.pageSize + index
            if special.indices.contains(absolute) {
                commitSpecial(special[absolute])
            }
            return true
        }
        guard engine.selectCandidate(index: index) else { return true }
        return consumeRimeUpdate()
    }

    private func showCandidates(_ texts: [String], comments: [String] = [], preedit: String) {
        // 没有候选时只保留编码下划线，不弹出空候选窗。
        guard !texts.isEmpty else {
            hideSharedCandidatePanel()
            return
        }
        // 用整段编码的屏幕范围定位，让候选窗从编码左侧正下方开始
        let caret = markedTextScreenRect(preedit: preedit)
        let pageSize = IMEAppearancePrefs.pageSize
        var page = Array(texts.prefix(pageSize))
        if DateTimeCandidates.candidates(for: preedit) != nil {
            // 预置候选按当前页切片；Rime 候选本身已是当前页。
            syncSpecialPage(preedit: preedit)
            let start = min(specialPage * pageSize, max(texts.count - 1, 0))
            page = Array(texts[start..<min(start + pageSize, texts.count)])
        }
        // 长按退格时跳过编码和备注，先把候选刷出来；松手后的单次按键再补上。
        let pageRime = Array(comments.prefix(page.count))
        let codes = handlingKeyRepeat ? [] : candidateCodes(for: page, rimeComments: pageRime, preedit: preedit)
        let pageComments = handlingKeyRepeat ? [] : candidateComments(comments, for: page, preedit: preedit)
        panel.show(candidates: page, codes: codes, comments: pageComments, caretRect: caret) { [weak self] idx in
            _ = self?.selectCandidate(index: idx)
        }
    }

    // 备注：普通输入用码表第四列。z 反查时 librime 的 comment 就是这条词的五笔码，按备注画。
    private func candidateComments(_ rime: [String], for texts: [String], preedit: String) -> [String] {
        guard IMEAppearancePrefs.showCommentInPanel,
              DateTimeCandidates.candidates(for: preedit) == nil else {
            return []
        }
        let typed = RimeSession.shared.bridgeEngine.rawInput()
        let input = typed.isEmpty ? preedit : typed
        let reverse = Self.isReverseLookup(input)
        let notes = DictLexiconIndex.shared.displayNotes(texts: texts, preedit: input)
        return texts.indices.map { i in
            let value = rime.indices.contains(i)
                ? rime[i].trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            if reverse {
                let code = Self.reverseLookupNote(value, text: texts[i])
                if !code.isEmpty { return code }
            } else if !value.isEmpty, !value.hasPrefix("~") {
                // ~ 开头是还没打完的编码，画在补码位置，不当成备注。
                return value
            }
            return notes.indices.contains(i) ? notes[i] : ""
        }
    }

    // 词后编码：补码来自 librime comment 里 ~ 后面的字母。反查的五笔码走备注，这里留空。
    private func candidateCodes(for texts: [String], rimeComments: [String], preedit: String) -> [String] {
        guard IMEAppearancePrefs.showPreeditInPanel, DateTimeCandidates.candidates(for: preedit) == nil else {
            return []
        }
        let typed = RimeSession.shared.bridgeEngine.rawInput()
        let input = typed.isEmpty ? preedit : typed
        if Self.isReverseLookup(input) {
            return Array(repeating: "", count: texts.count)
        }
        let prefix = input.lowercased().filter { $0.isASCII && $0.isLetter }
        let showFull = IMEAppearancePrefs.codeDetail == .full
        return texts.indices.map { i in
            let comment = rimeComments.indices.contains(i) ? rimeComments[i] : ""
            return Self.codeFromCompletionComment(comment, prefix: prefix, showFull: showFull)
        }
    }

    // 反查备注：comment 里的五笔码原样显示。没有这段时按拆字规则补一个码。
    private static func reverseLookupNote(_ comment: String, text: String) -> String {
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, !trimmed.hasPrefix("~"), commentHasCode(trimmed) {
            return trimmed
        }
        return WubiDictEncoder.encode(word: text)
    }

    // comment 里有字母才当成编码，避开「拼音」这类提示。
    private static func commentHasCode(_ comment: String) -> Bool {
        comment.lowercased().contains { $0.isASCII && $0.isLetter }
    }

    // z 开头、后面只有字母或结束符 '，与方案里的反查规则一致。
    private static func isReverseLookup(_ preedit: String) -> Bool {
        let compact = preedit.lowercased().filter { $0.isASCII && ($0.isLetter || $0 == "'") }
        return compact.range(of: #"^z[a-z]*'?$"#, options: .regularExpression) != nil
    }

    // ~ 后面是还没打的字母。完整编码等于已经打过的加上这一段；刚好打满时 comment 为空。
    private static func codeFromCompletionComment(_ comment: String, prefix: String, showFull: Bool) -> String {
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        let remainder = trimmed.hasPrefix("~") ? String(trimmed.dropFirst()) : ""
        if showFull { return prefix + remainder }
        return remainder
    }

    // 只有当前这个输入框还能动共享浮层。
    private func hideSharedCandidatePanel() {
        guard Self.activeController === self else { return }
        panel.hide()
    }

    private func hideSharedModeHint() {
        guard Self.activeController === self else { return }
        modeHint.hide()
    }

    private func hideSharedChrome() {
        hideSharedCandidatePanel()
        hideSharedModeHint()
    }

    // 聚焦后隔一小段再量光标。激活当帧客户端经常还没把插入点算出来。
    private func scheduleModeHintAtCaret() {
        caretHintToken += 1
        let token = caretHintToken
        // 覆盖重试和大约一秒的显示时间。
        caretHintArmedUntil = Date().addingTimeInterval(1.4)
        revealModeHintAtCaret(token: token, attemptsLeft: 8)
    }

    private func revealModeHintAtCaret(token: Int, attemptsLeft: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
            guard let self, token == self.caretHintToken, Self.activeController === self else { return }
            if let caret = self.focusedInsertionCaretRect() {
                // 读当前按键状态，聚焦后才按下的 Caps Lock 也能反映出来
                let caps = NSEvent.modifierFlags.contains(.capsLock)
                self.capsLockOn = caps
                self.modeHint.show(asciiMode: self.asciiMode, capsLock: caps, caretRect: caret)
                return
            }
            guard attemptsLeft > 1 else { return }
            self.revealModeHintAtCaret(token: token, attemptsLeft: attemptsLeft - 1)
        }
    }

    // 当前插入点的屏幕矩形。段尾用前一个字的右缘，避免下标越界拿到空矩形。
    private func focusedInsertionCaretRect() -> NSRect? {
        guard let client = currentClient ?? (client() as? IMKTextInput) else { return nil }
        let selected = client.selectedRange()
        guard selected.location != NSNotFound else { return nil }

        var index = selected.location
        var atTrailingEdge = false
        if index > 0 {
            index -= 1
            atTrailingEdge = true
        }

        var rect = NSRect.zero
        _ = client.attributes(forCharacterIndex: index, lineHeightRectangle: &rect)
        if !IMEHostWorkarounds.isUsableCaretRect(rect) {
            return nil
        }
        if atTrailingEdge {
            rect.origin.x += max(rect.width, 0)
        }
        rect.size.width = 1
        if rect.height < 1 {
            rect.size.height = 16
        }
        IMEHostWorkarounds.rememberValidCaretRect(rect)
        return rect
    }

    /// 当前插入点的屏幕矩形，供模式提示贴在光标旁。
    private func insertionCaretRect() -> NSRect {
        guard let client = currentClient ?? (client() as? IMKTextInput) else {
            return IMEHostWorkarounds.fallbackCaretRect()
        }
        var caret = NSRect.zero
        _ = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &caret)
        if !IMEHostWorkarounds.isUsableCaretRect(caret) {
            return IMEHostWorkarounds.fallbackCaretRect()
        }
        if caret.height < 1 {
            caret.size.height = 16
        }
        IMEHostWorkarounds.rememberValidCaretRect(caret)
        return caret
    }

    /// 当前下划线编码（marked text）的屏幕矩形，供候选窗定位到编码下方
    private func markedTextScreenRect(preedit: String) -> NSRect {
        if let rect = QuickAddWordPanel.shared.compositionScreenRect() {
            return rect
        }
        guard let client = currentClient ?? (client() as? IMKTextInput) else {
            return IMEHostWorkarounds.fallbackCaretRect()
        }

        var start = NSRect.zero
        _ = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &start)

        // 无有效几何时：上次光标 → 焦点框 → 鼠标（微信以前直接用鼠标所以会跟指针跑）
        if !IMEHostWorkarounds.isUsableCaretRect(start) {
            return IMEHostWorkarounds.fallbackCaretRect()
        }

        // 取编码末字符位置，拼出整段 preedit 宽度
        let utf16Len = preedit.utf16.count
        if utf16Len > 1 {
            var end = NSRect.zero
            _ = client.attributes(forCharacterIndex: utf16Len - 1, lineHeightRectangle: &end)
            if end.width > 0 || end.height > 0 {
                let minX = min(start.origin.x, end.origin.x)
                let maxX = max(start.origin.x + max(start.width, 1), end.origin.x + max(end.width, 1))
                let minY = min(start.origin.y, end.origin.y)
                let maxY = max(start.origin.y + start.height, end.origin.y + end.height)
                let combined = NSRect(
                    x: minX,
                    y: minY,
                    width: max(maxX - minX, 1),
                    height: max(maxY - minY, 16)
                )
                IMEHostWorkarounds.rememberValidCaretRect(combined)
                return combined
            }
        }
        IMEHostWorkarounds.rememberValidCaretRect(start)
        return start
    }

    // Control / Option 下 characters 可能为空，数字行和数字键盘都认。
    private func digitIndex(for event: NSEvent) -> Int? {
        if let ch = event.charactersIgnoringModifiers?.first,
           let number = ch.wholeNumberValue,
           (1...9).contains(number) {
            return number - 1
        }
        switch Int(event.keyCode) {
        case kVK_ANSI_1, kVK_ANSI_Keypad1: return 0
        case kVK_ANSI_2, kVK_ANSI_Keypad2: return 1
        case kVK_ANSI_3, kVK_ANSI_Keypad3: return 2
        case kVK_ANSI_4, kVK_ANSI_Keypad4: return 3
        case kVK_ANSI_5, kVK_ANSI_Keypad5: return 4
        case kVK_ANSI_6, kVK_ANSI_Keypad6: return 5
        case kVK_ANSI_7, kVK_ANSI_Keypad7: return 6
        case kVK_ANSI_8, kVK_ANSI_Keypad8: return 7
        case kVK_ANSI_9, kVK_ANSI_Keypad9: return 8
        default: return nil
        }
    }

    // 造词修饰键 + 1–9：弹出删除确认，并说明词库、权重和同编码词。
    private func handleDeleteCandidateShortcut(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let carbon = QuickAddPrefs.carbonModifiers(from: flags)
        guard carbon != 0, carbon == QuickAddPrefs.modifiers else { return false }
        if QuickAddWordPanel.shared.isOpen { return false }
        guard let index = digitIndex(for: event) else { return false }
        guard let snap = RimeSession.shared.bridgeEngine.snapshot(), snap.isComposing else { return false }
        let preedit = snap.preedit ?? ""
        if DateTimeCandidates.candidates(for: preedit) != nil {
            DeleteCandidatePanel.shared.presentUnavailable("这是预置的日期或时间候选，不在词库里，不能删除。")
            return true
        }
        guard index < snap.candidates.count else { return true }
        let text = snap.candidates[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return true }
        DeleteCandidatePanel.shared.present(candidate: text, preedit: preedit) { [weak self] code in
            self?.restoreComposition(code)
        }
        return true
    }

    // 排序快捷键（默认 ⌃⌥0，可在设置里单独改）：弹出当前候选的排序窗口。
    private func handleRankCandidatesShortcut(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let carbon = QuickAddPrefs.carbonModifiers(from: flags)
        guard RankShortcutPrefs.matches(keyCode: event.keyCode, carbonModifiers: carbon) else { return false }
        if QuickAddWordPanel.shared.isOpen || DeleteCandidatePanel.shared.isOpen {
            return false
        }
        guard let snap = RimeSession.shared.bridgeEngine.snapshot(), snap.isComposing else { return false }
        let preedit = snap.preedit ?? ""
        if DateTimeCandidates.candidates(for: preedit) != nil {
            CandidateRankPanel.shared.presentUnavailable("这是预置的日期或时间候选，没有词库权重，不能排序。")
            return true
        }
        let raw = RimeSession.shared.bridgeEngine.rawInput()
        let compact = raw.lowercased().filter { $0.isASCII && ($0.isLetter || $0 == "'") }
        if compact.range(of: #"^z[a-z]*'?$"#, options: .regularExpression) != nil {
            CandidateRankPanel.shared.presentUnavailable("拼音反查的顺序不由五笔权重决定，不能在这里调整。")
            return true
        }
        let texts = RimeSession.shared.bridgeEngine.allCandidateTexts().map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        guard !texts.isEmpty else { return true }
        CandidateRankPanel.shared.present(preedit: preedit, candidates: texts) { [weak self] code in
            self?.restoreComposition(code)
        }
        return true
    }

    // 删词会重建 Rime 会话，把删除前的编码重新输进去。
    private func restoreComposition(_ preedit: String) {
        let engine = RimeSession.shared.bridgeEngine
        for scalar in preedit.unicodeScalars {
            let value = Int32(scalar.value)
            guard (0x20...0x7E).contains(value) else { continue }
            _ = engine.processKey(value, modifiers: 0)
        }
        _ = consumeRimeUpdate()
    }

    @discardableResult
    private func insertText(_ string: String, replacingUTF16Length: Int = 0) -> Bool {
        if QuickAddWordPanel.shared.insertComposedText(string, replacingUTF16Length: replacingUTF16Length) {
            noteRecentInput(string)
            return true
        }
        QuickAddWordPanel.noteCommittedWord(string)
        guard let client = currentClient ?? (client() as? IMKTextInput) else {
            log("insertText FAILED no client: \(string)")
            return false
        }
        if replacingUTF16Length > 0 {
            let selected = client.selectedRange()
            if selected.location != NSNotFound, selected.length == 0, selected.location >= replacingUTF16Length {
                let range = NSRange(location: selected.location - replacingUTF16Length, length: replacingUTF16Length)
                client.insertText(string, replacementRange: range)
                noteRecentInput(string)
                return true
            }
        }
        client.insertText(string, replacementRange: NSRange(location: NSNotFound, length: NSNotFound))
        noteRecentInput(string)
        return true
    }

    private func setMarkedText(_ string: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
        let marked = NSAttributedString(string: string, attributes: attrs)
        if QuickAddWordPanel.shared.setComposition(
            marked,
            selectionRange: NSRange(location: string.count, length: 0)
        ) {
            return
        }
        guard let client = currentClient ?? (client() as? IMKTextInput) else {
            log("setMarkedText FAILED no client: \(string)")
            return
        }
        client.setMarkedText(
            marked,
            selectionRange: NSRange(location: string.count, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
        )
    }

    private func clearMarkedText() {
        if QuickAddWordPanel.shared.clearComposition() {
            return
        }
        guard let client = currentClient ?? (client() as? IMKTextInput) else { return }
        client.setMarkedText(
            "",
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
        )
    }

    private func commitOrClearPending(forceCommitRaw: Bool = false) {
        guard RimeSession.shared.beginInput() else { return }
        defer { RimeSession.shared.endInput() }
        let engine = RimeSession.shared.bridgeEngine
        if let snap = engine.snapshot() {
            if let commit = snap.commitText, !commit.isEmpty {
                insertText(commit)
            } else if forceCommitRaw {
                let raw = (snap.preedit ?? "").filter { $0.isLetter || $0.isNumber }
                let combined = String(raw) + unmatchedOverflow
                if !combined.isEmpty { insertText(combined) }
            }
        }
        unmatchedOverflow = ""
        engine.clearComposition()
    }

    @objc private func inputSourceChanged() {
        // 每个控制器都会收到。只让当前这个处理，避免把别的输入框的编码清掉。
        guard Self.activeController === self else { return }
        guard let bundleId = Bundle.main.bundleIdentifier else { return }
        let current = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let ptr = TISGetInputSourceProperty(current, kTISPropertyBundleID)
        let currentId = ptr.map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String }
        if currentId != bundleId {
            Self.noteInputSourceInactive()
            caretHintToken += 1
            caretHintArmedUntil = nil
            commitOrClearPending(forceCommitRaw: true)
            hideSharedChrome()
            if !IMEHostWorkarounds.skipsClientTeardown() {
                clearMarkedText()
            }
        }
    }

    override func menu() -> NSMenu! {
        // 状态栏菜单属于 TextInputMenuAgent。自动启用时它的响应链里没有本控制器，项会被关掉并隐藏。
        let menu = NSMenu(title: "玫枫五笔")
        menu.autoenablesItems = false
        if let explanation = RimeSession.shared.menuExplanation {
            let status = NSMenuItem(title: explanation, action: nil, keyEquivalent: "")
            status.isEnabled = false
            menu.addItem(status)
            menu.addItem(.separator())
            RimeSession.shared.prepareInBackground()
        }
        let deploy = NSMenuItem(
            title: "部署",
            action: #selector(deployFromMenu(_:)),
            keyEquivalent: ""
        )
        deploy.target = self
        deploy.isEnabled = !RimeSession.shared.isBusy
        menu.addItem(deploy)
        // ⌘, 是各 App 打开自己设置的系统默认键，输入法菜单不能占用。
        let prefs = NSMenuItem(
            title: "玫枫五笔设置…",
            action: #selector(openPreferences(_:)),
            keyEquivalent: ""
        )
        prefs.target = self
        prefs.isEnabled = true
        menu.addItem(prefs)
        inputMenu = menu
        return menu
    }

    // 菜单栏手动全量部署，并让当前输入法进程立刻重载
    @objc func deployFromMenu(_ sender: Any?) {
        let outcome = RimeSession.shared.performExternalDeploy {
            RimeConfigDeploy.deployNow()
        }
        let alert = NSAlert()
        switch outcome.result {
        case .success where outcome.restarted:
            alert.messageText = "部署完成"
            alert.informativeText = "当前词库配置已重新部署。"
        case .success:
            alert.messageText = "部署完成，但输入法重载失败"
            alert.informativeText = "请重新切换输入法；若仍无法输入，请重启输入法进程。"
            alert.alertStyle = .warning
        case .failure(let message):
            alert.messageText = "部署失败"
            alert.informativeText = message
            alert.alertStyle = .warning
        }
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    /// 菜单栏「设置」入口（绕过仅依赖 nib / 空 window 的默认实现）
    @objc func openPreferences(_ sender: Any?) {
        log("openPreferences")
        showPreferences(sender)
    }

    override func showPreferences(_ sender: Any!) {
        log("showPreferences")
        if preferencesWindowController == nil {
            preferencesWindowController = MeifengPreferencesWindowController()
        }
        preferencesWindowController?.showWindow(sender)
    }

    @objc private func toggleAscii() {
        asciiMode.toggle()
        let caret = insertionCaretRect()
        if asciiMode {
            commitOrClearPending(forceCommitRaw: true)
            hideSharedCandidatePanel()
            clearMarkedText()
        }
        modeHint.show(asciiMode: asciiMode, capsLock: capsLockOn, caretRect: caret)
    }
}
