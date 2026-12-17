import AppKit
import Foundation

/// 一条码表命中：词条来自哪个文件、哪个分组。
struct DictLexiconHit {
    let fileURL: URL
    /// `##` 后面的分组名；扁平码表为空。
    let groupName: String
    /// 给用户看的来源，例如「用户词 · 工作」「主词库」。
    let sourceTitle: String
    let entry: UserDictEntry

    // 同编码表的五列：词条、编码、权重、词库、分组。没有权重或分组就留空。
    var tableColumns: [String] {
        let group = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
        return [
            entry.text,
            entry.code,
            entry.weight.map(String.init) ?? "",
            Self.lexiconName(fileName: fileURL.lastPathComponent),
            group
        ]
    }

    static let columnTitles = ["词条", "编码", "权重", "词库", "分组"]
    static let tableFont = NSFont.systemFont(ofSize: 11)
    static let headerFont = NSFont.systemFont(ofSize: 11, weight: .semibold)

    // 按每列最宽的内容计算制表位，中英文混排也能上下对齐。
    static func alignedTable(_ hits: [DictLexiconHit], limit: Int = 40) -> NSAttributedString {
        let sorted = hits.sorted { a, b in
            let wa = a.entry.weight ?? -1
            let wb = b.entry.weight ?? -1
            if wa != wb { return wa > wb }
            if a.sourceTitle != b.sourceTitle { return a.sourceTitle < b.sourceTitle }
            return a.entry.text < b.entry.text
        }
        let shown = Array(sorted.prefix(limit))
        let rows = shown.map(\.tableColumns)
        let gap: CGFloat = 18
        var x: CGFloat = 0
        var stops: [NSTextTab] = []
        for index in 0..<(columnTitles.count - 1) {
            let headerWidth = textWidth(columnTitles[index], font: headerFont)
            let bodyWidth = rows.map { textWidth($0[index], font: tableFont) }.max() ?? 0
            x += max(headerWidth, bodyWidth) + gap
            stops.append(NSTextTab(textAlignment: .left, location: x, options: [:]))
        }
        let style = NSMutableParagraphStyle()
        style.tabStops = stops
        style.defaultTabInterval = 2000
        style.lineSpacing = 3

        let result = NSMutableAttributedString()
        result.append(NSAttributedString(string: columnTitles.joined(separator: "\t") + "\n", attributes: [
            .font: headerFont,
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: style
        ]))
        for (index, row) in rows.enumerated() {
            let line = row.joined(separator: "\t") + (index == rows.count - 1 ? "" : "\n")
            result.append(NSAttributedString(string: line, attributes: [
                .font: tableFont,
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: style
            ]))
        }
        let rest = sorted.count - shown.count
        if rest > 0 {
            result.append(NSAttributedString(string: "\n还有 \(rest) 条未列出", attributes: [
                .font: tableFont,
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: style
            ]))
        }
        return result
    }

    static func message(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: tableFont,
            .foregroundColor: NSColor.secondaryLabelColor
        ])
    }

    static func lexiconName(fileName: String) -> String {
        switch fileName {
        case "wubi86_jidian.dict.yaml":
            return "主词库"
        case "wubi86_jidian_user.dict.yaml":
            return "用户词"
        case "wubi86_jidian_user_hamster.dict.yaml":
            return "Hamster 词库"
        case "wubi86_jidian_extra.dict.yaml":
            return "扩展词库"
        default:
            return fileName.replacingOccurrences(of: ".dict.yaml", with: "")
        }
    }

    private static func textWidth(_ text: String, font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
}

/// 按编码 / 词面检索当前方案导入的码表，并支持从原文件删掉一行。
final class DictLexiconIndex {
    static let shared = DictLexiconIndex()

    private var byCode: [String: [DictLexiconHit]] = [:]
    private var byText: [String: [DictLexiconHit]] = [:]
    private var stamp = ""
    // 删词、调序、造词窗口开着时大于 0。关掉后整份索引释放，打字路径不留着。
    private var lookupHolds = 0
    // 只留有备注的词。主词库九万条里通常只有几百条，用来画候选备注。
    private var notesByText: [String: [NoteRef]] = [:]
    private var noteStamp = ""
    // 主词库没改时沿用上次解析出的导入列表，避免每次按键把整份码表读进内存。
    private var cachedLexiconFiles: [URL] = []
    private var cachedMainStamp = ""
    private let lock = NSLock()

    // 码表第四列的备注，只在非空时收录。
    private struct NoteRef {
        var code: String
        var note: String
    }

    private init() {}

    // 造词或删词后丢弃缓存，下次查询按文件重新读。
    func invalidate() {
        lock.lock()
        invalidateUnlocked()
        lock.unlock()
    }

    // 删词、调序、造词开始时调用。打字显示编码不走这里。
    func beginLookup() {
        lock.lock()
        lookupHolds += 1
        lock.unlock()
    }

    // 与 beginLookup 成对。没有任何窗口还要查词时，丢掉整份码表索引。
    func endLookup() {
        lock.lock()
        lookupHolds = max(0, lookupHolds - 1)
        if lookupHolds == 0 {
            byCode = [:]
            byText = [:]
            stamp = ""
        }
        lock.unlock()
    }

    func hits(code: String) -> [DictLexiconHit] {
        lock.lock()
        defer { lock.unlock() }
        guard lookupHolds > 0 else { return [] }
        reloadIfNeeded()
        return byCode[code.lowercased()] ?? []
    }

    func hits(text: String) -> [DictLexiconHit] {
        lock.lock()
        defer { lock.unlock() }
        guard lookupHolds > 0 else { return [] }
        reloadIfNeeded()
        return byText[text] ?? []
    }

    // 候选条词后要标的备注：只查有备注的那些词，不把整份码表留在内存里。
    func displayNotes(texts: [String], preedit: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        reloadNotesIfNeeded()
        let prefix = preedit.lowercased().filter { $0.isASCII && $0.isLetter }
        let reverse = Self.isReverseLookup(preedit)
        return texts.map { text in
            let all = notesByText[text] ?? []
            guard !all.isEmpty else { return "" }
            // 反查时输入的是拼音，不对编码做筛选。
            let matched = reverse ? all : all.filter { prefix.isEmpty || $0.code.hasPrefix(prefix) }
            let pool = matched.isEmpty ? all : matched
            let exact = prefix.isEmpty ? [] : pool.filter { $0.code == prefix }
            let preferred = exact.isEmpty ? pool : exact
            return preferred.first { !$0.note.isEmpty }?.note ?? ""
        }
    }

    /// 当前输入下，这个候选最可能对应的码，以及同词的其它编码。
    func match(text: String, preedit: String) -> (hits: [DictLexiconHit], otherCodes: [String]) {
        lock.lock()
        defer { lock.unlock() }
        guard lookupHolds > 0 else { return ([], []) }
        reloadIfNeeded()
        let prefix = preedit.lowercased().filter { $0.isLetter }
        let all = (byText[text] ?? []).filter { prefix.isEmpty || $0.entry.code.hasPrefix(prefix) }
        guard !all.isEmpty else { return ([], []) }
        let exact = all.filter { $0.entry.code == prefix }
        let chosenCode: String
        if !exact.isEmpty {
            chosenCode = prefix
        } else {
            // 编码还没输完时，取最短的补全码（权重高的优先）。
            chosenCode = all.min { a, b in
                if a.entry.code.count != b.entry.code.count {
                    return a.entry.code.count < b.entry.code.count
                }
                return (a.entry.weight ?? 0) > (b.entry.weight ?? 0)
            }?.entry.code ?? all[0].entry.code
        }
        let chosen = all.filter { $0.entry.code == chosenCode }
        let others = Set(all.map(\.entry.code)).subtracting([chosenCode]).sorted()
        return (chosen, others)
    }

    /// 从命中的那个码表文件里删掉对应的一行。
    func remove(_ hit: DictLexiconHit) throws {
        lock.lock()
        defer { lock.unlock() }
        let raw = try String(contentsOf: hit.fileURL, encoding: .utf8)
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.components(separatedBy: "\n")
        var group = ""
        var removed = false
        for index in lines.indices {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("##") {
                group = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                continue
            }
            guard !removed, let entry = UserDictWriter.parseEntryLine(line) else { continue }
            guard entry.text == hit.entry.text, entry.code == hit.entry.code, group == hit.groupName else { continue }
            lines.remove(at: index)
            removed = true
            break
        }
        guard removed else {
            throw NSError(domain: "DictLexiconIndex", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "词库里已经没有「\(hit.entry.text)」。"
            ])
        }
        var out = lines.joined(separator: "\n")
        if normalized.hasSuffix("\n"), !out.hasSuffix("\n") {
            out += "\n"
        }
        try out.write(to: hit.fileURL, atomically: true, encoding: .utf8)
        UserDictWriter.markNeedsDeploy()
        invalidateUnlocked()
    }

    // 只改这一行的权重列，分组、备注和文件里的先后顺序保持不动。
    func updateWeight(_ hit: DictLexiconHit, to weight: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        let raw = try String(contentsOf: hit.fileURL, encoding: .utf8)
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.components(separatedBy: "\n")
        var group = ""
        var updated = false
        for index in lines.indices {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("##") {
                group = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                continue
            }
            guard !updated, let entry = UserDictWriter.parseEntryLine(line) else { continue }
            guard entry.text == hit.entry.text, entry.code == hit.entry.code, group == hit.groupName else { continue }
            lines[index] = Self.lineReplacingWeight(line, weight: weight)
            updated = true
        }
        guard updated else {
            throw NSError(domain: "DictLexiconIndex", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "词库里已经没有「\(hit.entry.text)」。"
            ])
        }
        var out = lines.joined(separator: "\n")
        if normalized.hasSuffix("\n"), !out.hasSuffix("\n") {
            out += "\n"
        }
        try out.write(to: hit.fileURL, atomically: true, encoding: .utf8)
        UserDictWriter.markNeedsDeploy()
        invalidateUnlocked()
    }

    // 第三列是权重。有备注或词根时留在后面，不整行重写。
    private static func lineReplacingWeight(_ line: String, weight: Int) -> String {
        let value = String(weight)
        if line.contains("\t") {
            var parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            while parts.count < 3 { parts.append("") }
            parts[2] = value
            return parts.joined(separator: "\t")
        }
        var parts = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        if parts.count >= 3 {
            parts[2] = value
            return parts.joined(separator: " ")
        }
        return line + "\t" + value
    }

    // z 开头、后面只有字母或结束符 '，与方案里的反查规则一致。
    private static func isReverseLookup(_ preedit: String) -> Bool {
        let compact = preedit.lowercased().filter { $0.isASCII && ($0.isLetter || $0 == "'") }
        return compact.range(of: #"^z[a-z]*'?$"#, options: .regularExpression) != nil
    }

    private func invalidateUnlocked() {
        stamp = ""
        byCode = [:]
        byText = [:]
        noteStamp = ""
        notesByText = [:]
    }

    // MARK: - 索引

    private func reloadIfNeeded() {
        let files = currentFiles()
        let next = files.map(Self.fileStamp).joined(separator: "\n")
        guard next != stamp else { return }
        var codes: [String: [DictLexiconHit]] = [:]
        var texts: [String: [DictLexiconHit]] = [:]
        for url in files {
            index(url: url, codes: &codes, texts: &texts)
        }
        byCode = codes
        byText = texts
        stamp = next
    }

    // 有备注才留下。整份词条索引只在删词、调序、造词时建立。
    private func reloadNotesIfNeeded() {
        let files = currentFiles()
        let next = files.map(Self.fileStamp).joined(separator: "\n")
        guard next != noteStamp else { return }
        var notes: [String: [NoteRef]] = [:]
        for url in files {
            for (text, refs) in collectNotes(from: url) {
                notes[text, default: []].append(contentsOf: refs)
            }
        }
        notesByText = notes
        noteStamp = next
    }

    private func collectNotes(from url: URL) -> [String: [NoteRef]] {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var notes: [String: [NoteRef]] = [:]
        raw.enumerateLines { line, _ in
            guard let entry = UserDictWriter.parseEntryLine(line), !entry.note.isEmpty else { return }
            notes[entry.text, default: []].append(NoteRef(code: entry.code, note: entry.note))
        }
        return notes
    }

    private func currentFiles() -> [URL] {
        let dir = RimeResourceDeployer.resolveUserDataURL()
        let mainURL = dir.appendingPathComponent(WubiDictEncoder.selectedMainDictName)
        let mainStamp = Self.fileStamp(mainURL)
        if mainStamp == cachedMainStamp {
            return cachedLexiconFiles
        }
        let files = lexiconFiles(mainURL: mainURL, dir: dir)
        cachedLexiconFiles = files
        cachedMainStamp = mainStamp
        return files
    }

    private static func fileStamp(_ url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let modified = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let size = values?.fileSize ?? 0
        return "\(url.path)|\(modified)|\(size)"
    }

    // 主词库加上它 import_tables 里列出的码表。只读到导入段结束，不把词条正文读进来。
    private func lexiconFiles(mainURL: URL, dir: URL) -> [URL] {
        var urls: [URL] = []
        guard FileManager.default.fileExists(atPath: mainURL.path) else { return urls }
        urls.append(mainURL)
        var inImport = false
        Self.forEachHeaderLine(of: mainURL) { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "..." { return false }
            if trimmed.hasPrefix("import_tables:") {
                inImport = true
                return true
            }
            guard inImport else { return true }
            if trimmed.isEmpty || trimmed.hasPrefix("#") { return true }
            guard trimmed.hasPrefix("-") else { return false }
            var name = trimmed
            while name.hasPrefix("-") {
                name.removeFirst()
            }
            name = name.trimmingCharacters(in: .whitespaces)
            if let hash = name.firstIndex(of: "#") {
                name = String(name[..<hash]).trimmingCharacters(in: .whitespaces)
            }
            guard !name.isEmpty else { return true }
            let file = name.hasSuffix(".dict.yaml") ? name : name + ".dict.yaml"
            let url = dir.appendingPathComponent(file)
            if FileManager.default.fileExists(atPath: url.path), !urls.contains(url) {
                urls.append(url)
            }
            return true
        }
        return urls
    }

    // 按行读文件头。body 返回 false 时停止，不继续读后面的词条。
    private static func forEachHeaderLine(of url: URL, _ body: (String) -> Bool) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        var pending = Data()
        var stop = false
        while !stop {
            let chunk = (try? handle.read(upToCount: 4096)) ?? Data()
            if chunk.isEmpty {
                if !pending.isEmpty {
                    stop = !body(Self.decodeHeaderLine(pending))
                }
                break
            }
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 0x0A) {
                var line = pending.prefix(upTo: newline)
                pending.removeSubrange(..<pending.index(after: newline))
                if line.last == 0x0D { line.removeLast() }
                if !body(Self.decodeHeaderLine(line)) {
                    stop = true
                    break
                }
            }
            if pending.count > 1_048_576 { break }
        }
    }

    private static func decodeHeaderLine(_ data: Data) -> String {
        String(data: data, encoding: .utf8) ?? ""
    }

    private func index(
        url: URL,
        codes: inout [String: [DictLexiconHit]],
        texts: inout [String: [DictLexiconHit]]
    ) {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return }
        let fileName = url.lastPathComponent
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let grouped = normalized.contains("\n##") || normalized.hasPrefix("##")
        var group = ""
        for line in normalized.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("##") {
                group = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                continue
            }
            guard let entry = UserDictWriter.parseEntryLine(line) else { continue }
            let hit = DictLexiconHit(
                fileURL: url,
                groupName: group,
                sourceTitle: sourceTitle(fileName: fileName, groupName: group, grouped: grouped),
                entry: entry
            )
            codes[entry.code, default: []].append(hit)
            texts[entry.text, default: []].append(hit)
        }
    }

    // 文件名换成用户能看懂的词库名；分组码表再带上组名。
    private func sourceTitle(fileName: String, groupName: String, grouped: Bool) -> String {
        let base = DictLexiconHit.lexiconName(fileName: fileName)
        guard grouped else { return base }
        let name = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "\(base) · 未分组" }
        return "\(base) · \(name)"
    }
}

extension NSTextView {
    // 表格按内容变宽，超出窗口时横向滚动，避免换行把列拆开。
    func configureAsLexiconTable() {
        isVerticallyResizable = true
        isHorizontallyResizable = true
        textContainer?.widthTracksTextView = false
        textContainer?.heightTracksTextView = false
        textContainer?.containerSize = NSSize(width: 8000, height: CGFloat.greatestFiniteMagnitude)
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    }

    func setLexiconTable(_ text: NSAttributedString) {
        textStorage?.setAttributedString(text)
    }
}
