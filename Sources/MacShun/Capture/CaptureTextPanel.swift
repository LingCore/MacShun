// SPDX-License-Identifier: MIT

import AppKit

/// 只有显式查看识别结果才打开面板。快捷取字仍直接复制，不等待表格分析。
@MainActor
final class CaptureTextPanel: NSPanel, NSTableViewDataSource, NSTableViewDelegate {
    private static var openPanels: [CaptureTextPanel] = []
    private let board: NSPasteboard
    private let cancelled = Locked(false)
    private let mode = NSSegmentedControl(labels: [L("文字"), L("表格")], trackingMode: .selectOne, target: nil, action: nil)
    private let picker = NSPopUpButton()
    private let status = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let copyButton = NSButton()
    private let pin = NSButton()
    private let textScroll = NSTextView.scrollableTextView()
    private var textView: NSTextView { textScroll.documentView as! NSTextView }
    private let tableScroll = NSScrollView()
    private let table = NSTableView()
    private var tables: [CaptureTable] = []
    private var tableSource: CGImage?
    private var readingTables = false
    private var current: CaptureTable? {
        tables.indices.contains(picker.indexOfSelectedItem) ? tables[picker.indexOfSelectedItem] : nil
    }

    static func show(_ image: CGImage, table: Bool, board: NSPasteboard) {
        let panel = CaptureTextPanel(table: table, board: board)
        openPanels.append(panel)
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        panel.tableSource = image
        let flag = panel.cancelled
        Task { [weak panel] in
            let result = await ContentExtractor.readDocument(image, table: false, cancelled: flag)
            guard !flag.get() else { return }
            panel?.displayResult(result)
        }
    }

    // 先让普通识别结果可用。只有打开表格时才向独立进程请求系统的表格结构分析。
    private func readTablesIfNeeded() {
        guard let image = tableSource else { return }
        tableSource = nil
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            readingTables = true
            spinner.isHidden = false
            spinner.startAnimation(nil)
            let flag = cancelled
            Task { [weak self] in
                let result = await ContentExtractor.readDocument(image, table: true, cancelled: flag)
                guard let self, !flag.get() else { return }
                self.readingTables = false
                if !self.mode.isEnabled, let result {
                    self.displayResult(result)
                    return
                }
                self.spinner.stopAnimation(nil)
                self.spinner.isHidden = true
                if !self.table.selectedRowIndexes.isEmpty, let current = self.current {
                    if self.mode.selectedSegment == 1 {
                        self.status.stringValue = L("%ld 行 × %ld 列", current.rows.count, current.rows.first?.count ?? 0)
                    }
                    return
                }
                if let result, !result.tables.isEmpty { self.setTables(result.tables) }
                if self.tables.isEmpty {
                    self.mode.selectedSegment = 0
                    self.mode.setEnabled(false, forSegment: 1)
                    self.switchView()
                    self.status.stringValue = L("未检测到表格，已显示文字")
                } else if self.mode.selectedSegment == 1 { self.switchView() }
            }
        }
        #endif
    }

    init(table requested: Bool, board: NSPasteboard) {
        self.board = board
        super.init(contentRect: CGRect(x: 0, y: 0, width: 560, height: 400),
                   styleMask: [.titled, .closable, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        title = L("识别结果")
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        contentMinSize = CGSize(width: 380, height: 248)
        level = .floating
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        mode.selectedSegment = requested ? 1 : 0
        mode.target = self
        mode.action = #selector(switchView)
        mode.isEnabled = false
        picker.target = self
        picker.action = #selector(switchView)
        picker.isHidden = true
        picker.setAccessibilityLabel(L("选择表格"))
        pin.setButtonType(.pushOnPushOff)
        pin.bezelStyle = .rounded
        pin.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: nil)
        pin.imagePosition = .imageOnly
        pin.toolTip = L("保持置顶")
        pin.setAccessibilityLabel(L("保持置顶"))
        pin.state = .on
        pin.target = self
        pin.action = #selector(togglePin)
        copyButton.title = L("复制全部")
        copyButton.bezelStyle = .rounded
        copyButton.target = self
        copyButton.action = #selector(copyResult)
        copyButton.isEnabled = false
        textView.isRichText = false
        textView.font = .systemFont(ofSize: 15)
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.isEditable = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.setAccessibilityLabel(L("识别文字"))
        textScroll.borderType = .bezelBorder
        table.delegate = self
        table.dataSource = self
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.style = .plain
        table.intercellSpacing = NSSize(width: 6, height: 3)
        table.usesAlternatingRowBackgroundColors = true
        table.gridStyleMask = [.solidVerticalGridLineMask, .solidHorizontalGridLineMask]
        table.rowHeight = 27
        table.columnAutoresizingStyle = .noColumnAutoresizing
        tableScroll.documentView = table
        tableScroll.hasHorizontalScroller = true
        tableScroll.hasVerticalScroller = true
        tableScroll.autohidesScrollers = true
        tableScroll.borderType = .bezelBorder
        tableScroll.isHidden = true
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.startAnimation(nil)
        status.stringValue = L("正在识别文字和表格…")
        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let body = NSView()
        body.wantsLayer = true
        contentView = body
        let headerSpace = NSView(), footerSpace = NSView()
        headerSpace.setContentHuggingPriority(.init(1), for: .horizontal)
        footerSpace.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = NSStackView(views: [mode, picker, headerSpace, pin])
        let footer = NSStackView(views: [spinner, status, footerSpace, copyButton])
        for bar in [header, footer] {
            bar.orientation = .horizontal
            bar.alignment = .centerY
            bar.spacing = 10
            bar.setHuggingPriority(.defaultLow, for: .horizontal)
        }
        for v in [header, textScroll, tableScroll, footer] {
            body.addSubview(v)
            v.translatesAutoresizingMaskIntoConstraints = false
            v.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 16).isActive = true
            v.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -16).isActive = true
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: body.topAnchor, constant: 12),
            footer.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -12),
            textScroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            textScroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -12),
            tableScroll.topAnchor.constraint(equalTo: textScroll.topAnchor),
            tableScroll.bottomAnchor.constraint(equalTo: textScroll.bottomAnchor),
            pin.widthAnchor.constraint(equalToConstant: 36),
            spinner.widthAnchor.constraint(equalToConstant: 16), spinner.heightAnchor.constraint(equalToConstant: 16)
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(updateCopy),
            name: NSTextView.didChangeSelectionNotification, object: textView)
    }

    override var canBecomeKey: Bool { true }

    override func close() {
        cancelled.set(true)
        tableSource = nil
        Self.openPanels.removeAll { $0 === self }
        super.close()
    }

    private func setTables(_ values: [CaptureTable]) {
        tables = values
        picker.removeAllItems()
        for i in values.indices { picker.addItem(withTitle: L("表格 %ld", i + 1)) }
    }

    func displayResult(_ result: CaptureDocument?) {
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        guard let result, !result.text.isEmpty || !result.tables.isEmpty else {
            status.stringValue = result == nil ? L("识别失败，请重试") : L("选区里没有识别到文字")
            if mode.selectedSegment == 1 { readTablesIfNeeded() }
            else { tableSource = nil }
            return
        }
        setTables(result.tables)
        #if compiler(>=6.2)
        if #unavailable(macOS 26.0) { tableSource = nil }
        #else
        tableSource = nil
        #endif
        textView.string = result.text
        textView.isEditable = true
        mode.isEnabled = true
        let requested = mode.selectedSegment == 1
        mode.setEnabled(!tables.isEmpty || tableSource != nil, forSegment: 1)
        if tables.isEmpty, tableSource == nil { mode.selectedSegment = 0 }
        switchView()
        if requested, tables.isEmpty, !readingTables { status.stringValue = L("未检测到表格，已显示文字") }
    }

    @objc private func togglePin() { level = pin.state == .on ? .floating : .normal }

    @objc private func switchView() {
        if mode.selectedSegment == 1 { readTablesIfNeeded() }
        let grid = mode.selectedSegment == 1 && current != nil
        textScroll.isHidden = grid
        tableScroll.isHidden = !grid
        picker.isHidden = !grid || tables.count < 2
        if grid, let current {
            table.deselectAll(nil)
            for column in table.tableColumns { table.removeTableColumn(column) }
            let n = current.rows.first?.count ?? 0
            contentView?.layoutSubtreeIfNeeded()
            for i in 0..<n {
                let column = NSTableColumn(identifier: .init(String(i)))
                column.title = L("第 %ld 列", i + 1)
                column.width = min(260, max(92, floor((tableScroll.contentSize.width - 12) / CGFloat(n)) - table.intercellSpacing.width))
                table.addTableColumn(column)
            }
            table.reloadData()
            table.scrollRowToVisible(0)
            status.stringValue = L("%ld 行 × %ld 列", current.rows.count, n)
            makeFirstResponder(table)
        } else {
            status.stringValue = L("可校对文字或选取片段复制")
            makeFirstResponder(textView)
        }
        if readingTables { status.stringValue = L("正在分析表格结构…") }
        updateCopy()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { current?.rows.count ?? 0 }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column, let i = Int(column.identifier.rawValue), let current,
              current.rows.indices.contains(row), current.rows[row].indices.contains(i) else { return nil }
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = (table.makeView(withIdentifier: id, owner: self) as? NSTableCellView) ?? NSTableCellView()
        if cell.textField == nil {
            cell.identifier = id
            let label = NSTextField(labelWithString: "")
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            cell.textField = label
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 5),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -5),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }
        cell.textField?.stringValue = current.rows[row][i].components(separatedBy: .newlines).joined(separator: " ")
        cell.toolTip = current.rows[row][i]
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateCopy() }

    @objc private func updateCopy() {
        let grid = !tableScroll.isHidden
        let selected = grid ? !table.selectedRowIndexes.isEmpty : textView.selectedRange().length > 0
        copyButton.title = selected ? L("复制所选") : L("复制全部")
        copyButton.isEnabled = mode.isEnabled && !(mode.selectedSegment == 1 && current == nil)
    }

    @objc func copyResult() {
        guard copyButton.isEnabled else { return }
        let item = NSPasteboardItem()
        if mode.selectedSegment == 1, let current {
            let output = current.export(selected: table.selectedRowIndexes)
            item.setString(output.text, forType: .string)
            item.setData(Data(output.html.utf8), forType: .html)
        } else {
            let range = textView.selectedRange()
            let text = range.length > 0 ? (textView.string as NSString).substring(with: range) : textView.string
            guard !text.isEmpty else { return }
            item.setString(text, forType: .string)
        }
        board.clearContents()
        status.stringValue = board.writeObjects([item]) ? L("已复制") : L("未能写入剪贴板")
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if mods.isEmpty, event.keyCode == KeyCode.escape, !textView.hasMarkedText() { close(); return true }
        if mods == .command || mods == .control {
            switch event.keyCode {
            case KeyCode.c: copyResult()
            case KeyCode.w: close()
            case KeyCode.a where !tableScroll.isHidden: table.selectAll(nil)
            case KeyCode.a: textView.selectAll(nil)
            case KeyCode.v where textView.isEditable && !textScroll.isHidden: textView.pasteAsPlainText(nil)
            case KeyCode.x where textView.isEditable && !textScroll.isHidden: textView.cut(nil)
            case KeyCode.z where !textScroll.isHidden: textView.undoManager?.undo()
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) { close() }
}
