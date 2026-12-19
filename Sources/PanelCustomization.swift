import AppKit
import Foundation

// MARK: - 卡片布局模型（纯 Foundation，可离线断言）
// 稳定卡片 ID + order/hidden/collapsed，JSON 持久化。隐藏 ≠ 收起：隐藏卡仍照常获取数据。

enum KimiPanelCardID: String, CaseIterable, Codable {
    case quota, usage, brief, history, tools, cache

    var title: String {
        switch self {
        case .quota: return "剩余额度"
        case .usage: return "本机用量"
        case .brief: return "每日趋势 · 本机"
        case .history: return "额度周期回顾"
        case .tools: return "工具明细"
        case .cache: return "缓存命中"
        }
    }
}

enum KimiPanelMoveDirection {
    case up, down
    var offset: Int { self == .up ? -1 : 1 }
}

enum KimiPanelDragLogic {
    static let threshold: CGFloat = 4
    static func shouldBegin(from start: NSPoint, to current: NSPoint) -> Bool {
        hypot(current.x - start.x, current.y - start.y) >= threshold
    }
}

struct KimiPanelLayout: Equatable {
    private struct Stored: Codable {
        let order: [String]
        let hidden: [String]
        // Optional 同时区分旧版缺字段（nil）与显式空数组（全部展开）。
        let collapsed: [String]?
        // 旧布局没有此字段，继续尊重其周期展开状态。
        let useMoonHistoryDefault: Bool?
    }

    static let defaultsKey = "panelCardLayout.v1"
    static let collapsible: Set<KimiPanelCardID> = [.usage, .brief, .history, .tools, .cache]
    static let defaultCollapsed: Set<KimiPanelCardID> = [.tools, .cache]
    static let `default` = KimiPanelLayout(order: KimiPanelCardID.allCases, hidden: [])

    private(set) var order: [KimiPanelCardID]
    private(set) var hidden: Set<KimiPanelCardID>
    private(set) var collapsed: Set<KimiPanelCardID>
    private(set) var useMoonHistoryDefault = true

    init(order: [KimiPanelCardID], hidden: Set<KimiPanelCardID> = [],
         collapsed: Set<KimiPanelCardID> = KimiPanelLayout.defaultCollapsed) {
        self.order = order
        self.hidden = hidden
        self.collapsed = collapsed.intersection(Self.collapsible)
        useMoonHistoryDefault = !collapsed.contains(.history)
    }

    var visibleOrder: [KimiPanelCardID] { order.filter { !hidden.contains($0) } }
    var isDefaultArrangement: Bool {
        order == KimiPanelCardID.allCases && hidden.isEmpty
    }

    func isVisible(_ id: KimiPanelCardID) -> Bool { !hidden.contains(id) }
    func isExpanded(_ id: KimiPanelCardID) -> Bool { !collapsed.contains(id) }

    mutating func setVisible(_ visible: Bool, for id: KimiPanelCardID) {
        if visible { hidden.remove(id) } else { hidden.insert(id) }
    }

    mutating func setExpanded(_ expanded: Bool, for id: KimiPanelCardID) {
        guard Self.collapsible.contains(id) else { return }
        if id == .history { useMoonHistoryDefault = false }
        if expanded { collapsed.remove(id) } else { collapsed.insert(id) }
    }

    /// 「恢复默认」只恢复顺序与显隐，不清空用户折叠选择。
    mutating func restoreDefaultArrangement() {
        order = KimiPanelCardID.allCases
        hidden = []
    }

    mutating func move(_ id: KimiPanelCardID, direction: KimiPanelMoveDirection) {
        guard let index = order.firstIndex(of: id) else { return }
        move(id, to: index + direction.offset)
    }

    mutating func move(_ id: KimiPanelCardID, to destination: Int) {
        guard let source = order.firstIndex(of: id), !order.isEmpty else { return }
        let target = max(0, min(destination, order.count - 1))
        guard source != target else { return }
        let item = order.remove(at: source)
        order.insert(item, at: target)
    }

    /// 插入位置按拖动前的行计算，最后一行之后的位置等于行数。
    @discardableResult
    mutating func move(_ id: KimiPanelCardID, toInsertionIndex insertion: Int) -> Bool {
        guard (0...order.count).contains(insertion), let index = order.firstIndex(of: id) else { return false }
        let destination = insertion > index ? insertion - 1 : insertion
        guard destination != index else { return false }
        order.remove(at: index)
        order.insert(id, at: destination)
        return true
    }

    /// 旧配置规范化：未知 ID 丢弃、hidden/collapsed 与合法集求交；缺失卡按默认相对位置插入。
    static func normalized(order savedOrder: [KimiPanelCardID], hidden savedHidden: Set<KimiPanelCardID>,
                           collapsed savedCollapsed: Set<KimiPanelCardID>) -> Self {
        var result: [KimiPanelCardID] = []
        for id in savedOrder where !result.contains(id) { result.append(id) }

        for id in KimiPanelCardID.allCases where !result.contains(id) {
            guard let defaultIndex = KimiPanelCardID.allCases.firstIndex(of: id) else { continue }
            let successors = KimiPanelCardID.allCases[KimiPanelCardID.allCases.index(after: defaultIndex)...]
            if let next = successors.first(where: { result.contains($0) }),
               let index = result.firstIndex(of: next) {
                result.insert(id, at: index)
            } else {
                result.append(id)
            }
        }
        let known = Set(KimiPanelCardID.allCases)
        return Self(order: result, hidden: savedHidden.intersection(known), collapsed: savedCollapsed)
    }

    static func decode(_ data: Data?) -> Self {
        guard let data, let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return .default }
        // 没有 collapsed 字段的旧布局使用工具和缓存默认收起；显式 [] 必须原样保留。
        let collapsed = stored.collapsed.map {
            Set($0.compactMap(KimiPanelCardID.init))
        } ?? defaultCollapsed
        var layout = normalized(order: stored.order.compactMap(KimiPanelCardID.init),
                                hidden: Set(stored.hidden.compactMap(KimiPanelCardID.init)),
                                collapsed: collapsed)
        layout.useMoonHistoryDefault = stored.useMoonHistoryDefault == true && !collapsed.contains(.history)
        return layout
    }

    func encoded() throws -> Data {
        let stored = Stored(order: order.map(\.rawValue),
                            hidden: KimiPanelCardID.allCases.filter { hidden.contains($0) }.map(\.rawValue),
                            collapsed: KimiPanelCardID.allCases.filter { collapsed.contains($0) }.map(\.rawValue),
                            useMoonHistoryDefault: useMoonHistoryDefault ? true : nil)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(stored)
    }
}

/// 存取隔离：生产读写 standard UserDefaults 的单 key；--self-test 使用进程内存字典。
enum KimiPanelLayoutStore {
    private static var memoryBackend: [String: Data]?

    @discardableResult
    static func beginMemoryOverride() -> () -> Void {
        memoryBackend = [:]
        return { memoryBackend = nil }
    }

    static func setRawDataForTest(_ data: Data) {
        memoryBackend?[KimiPanelLayout.defaultsKey] = data
    }

    static var hasValueForTest: Bool {
        memoryBackend?[KimiPanelLayout.defaultsKey] != nil
    }

    static func load() -> KimiPanelLayout {
        let data: Data?
        if let memoryBackend {
            data = memoryBackend[KimiPanelLayout.defaultsKey]
        } else {
            data = UserDefaults.standard.data(forKey: KimiPanelLayout.defaultsKey)
        }
        return KimiPanelLayout.decode(data)
    }

    static func save(_ layout: KimiPanelLayout) {
        guard let data = try? layout.encoded() else { return }
        if memoryBackend != nil {
            memoryBackend?[KimiPanelLayout.defaultsKey] = data
        } else {
            UserDefaults.standard.set(data, forKey: KimiPanelLayout.defaultsKey)
        }
    }
}

// MARK: - 原位卡片设置页

private enum KimiSettingsWidget {
    static func stack(orientation: NSUserInterfaceLayoutOrientation = .vertical,
                      alignment: NSLayoutConstraint.Attribute = .width,
                      spacing: CGFloat = 8) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = orientation
        stack.alignment = alignment
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    static func addFullWidth(_ view: NSView, to stack: NSStackView) {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    static func pin(_ view: NSView, to container: NSView) {
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
    }

    static func spacer() -> NSView {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.init(1), for: .horizontal)
        view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return view
    }

    static func label(_ text: String, size: CGFloat = 12,
                      weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor,
                      wrapping: Bool = true) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = NSFont.systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.maximumNumberOfLines = wrapping ? 0 : 1
        label.cell?.lineBreakMode = wrapping ? .byWordWrapping : .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }
}

final class KimiCardSettingsRowView: NSView {
    enum DropEdge { case top, bottom }

    let cardID: KimiPanelCardID
    let checkbox: NSButton
    let upButton: NSButton
    let downButton: NSButton
    let titleLabel: NSTextField
    let handle: NSImageView
    private weak var editor: KimiCardSettingsView?
    var onToggle: ((Bool) -> Void)?
    var onMove: ((KimiPanelMoveDirection) -> Void)?
    var isDragging = false { didSet { if oldValue != isDragging { needsDisplay = true } } }
    var dropEdge: DropEdge? { didSet { if oldValue != dropEdge { needsDisplay = true } } }

    init(cardID: KimiPanelCardID, visible: Bool, editor: KimiCardSettingsView) {
        self.cardID = cardID
        self.editor = editor
        checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        checkbox.identifier = NSUserInterfaceItemIdentifier("CardToggle.\(cardID.rawValue)")
        checkbox.state = visible ? .on : .off
        checkbox.font = .systemFont(ofSize: 12)
        checkbox.setAccessibilityLabel("显示\(cardID.title)")
        if !editor.moon { checkbox.toolTip = "显示\(cardID.title)" }
        titleLabel = KimiSettingsWidget.label(cardID.title, size: 12, wrapping: false)
        titleLabel.setAccessibilityElement(false)
        handle = NSImageView(image: NSImage(systemSymbolName: "line.3.horizontal",
                                            accessibilityDescription: nil) ?? NSImage())
        handle.contentTintColor = editor.secondaryText
        handle.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        if !editor.moon { handle.toolTip = "拖动排序" }
        handle.setAccessibilityElement(false)

        func moveButton(_ symbol: String, _ identifier: String, _ accessibility: String) -> NSButton {
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
            let button = NSButton(image: image ?? NSImage(), target: nil, action: nil)
            button.isBordered = false
            button.contentTintColor = .labelColor
            button.identifier = NSUserInterfaceItemIdentifier(identifier)
            button.setAccessibilityLabel("\(accessibility)\(cardID.title)")
            button.toolTip = editor.moon ? accessibility : "\(accessibility)\(cardID.title)"
            button.widthAnchor.constraint(equalToConstant: 24).isActive = true
            button.heightAnchor.constraint(equalToConstant: 24).isActive = true
            return button
        }
        upButton = moveButton("arrow.up", "CardMoveUp.\(cardID.rawValue)", "上移")
        downButton = moveButton("arrow.down", "CardMoveDown.\(cardID.rawValue)", "下移")

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        checkbox.target = self
        checkbox.action = #selector(toggleCard(_:))
        upButton.target = self
        upButton.action = #selector(rowMoveUp(_:))
        downButton.target = self
        downButton.action = #selector(rowMoveDown(_:))

        let row = KimiSettingsWidget.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
        for view in [handle, checkbox, titleLabel, KimiSettingsWidget.spacer(), upButton, downButton] {
            row.addArrangedSubview(view)
        }
        handle.widthAnchor.constraint(equalToConstant: 16).isActive = true
        handle.heightAnchor.constraint(equalToConstant: 24).isActive = true
        row.heightAnchor.constraint(equalToConstant: 26).isActive = true
        addSubview(row)
        KimiSettingsWidget.pin(row, to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func toggleCard(_ sender: NSButton) { onToggle?(sender.state == .on) }
    @objc private func rowMoveUp(_ sender: NSButton) { onMove?(.up) }
    @objc private func rowMoveDown(_ sender: NSButton) { onMove?(.down) }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let parent = superview else { return nil }
        let local = convert(point, from: parent)
        guard bounds.contains(local) else { return nil }
        return button(at: local) == nil ? self : super.hitTest(point)
    }

    private func button(at point: NSPoint) -> NSButton? {
        [checkbox, upButton, downButton].first {
            convert($0.bounds, from: $0).contains(point)
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        for view in [handle, titleLabel] {
            addCursorRect(convert(view.bounds, from: view), cursor: .openHand)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard button(at: point) == nil else { return }
        editor?.beginDrag(cardID, at: event.locationInWindow)
    }
    override func mouseDragged(with event: NSEvent) { editor?.updateDrag(at: event.locationInWindow) }
    override func mouseUp(with event: NSEvent) { editor?.finishDrag(at: event.locationInWindow) }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if isDragging {
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        if let dropEdge {
            let y = ((dropEdge == .top) == isFlipped) ? bounds.minY : bounds.maxY - 2
            NSColor.controlAccentColor.setFill()
            NSRect(x: bounds.minX + 2, y: y, width: max(0, bounds.width - 4), height: 2).fill()
        }
    }
}

final class KimiCardSettingsView: NSView {
    private struct Drag {
        let id: KimiPanelCardID
        let start: NSPoint
        var active = false
    }

    private(set) var layout: KimiPanelLayout
    fileprivate let secondaryText: NSColor
    fileprivate let moon: Bool
    var onLayoutChange: ((KimiPanelLayout) -> Void)?
    private let rowsStack = KimiSettingsWidget.stack(spacing: 2)
    private var rows: [KimiCardSettingsRowView] = []
    private var drag: Drag?
    private var layoutBeforeReset: KimiPanelLayout?
    private var restoreButton: NSButton!
    private var doneButton: NSButton!

    init(layout: KimiPanelLayout, secondaryText: NSColor, doneTarget: AnyObject?, doneAction: Selector?, moon: Bool = false) {
        self.layout = layout
        self.secondaryText = secondaryText
        self.moon = moon
        super.init(frame: .zero)
        restoreButton = NSButton(title: "恢复默认卡片布局", target: self, action: #selector(restoreDefault))
        doneButton = NSButton(title: "完成", target: doneTarget, action: doneAction)
        doneButton.keyEquivalent = "\r"
        doneButton.keyEquivalentModifierMask = []
        doneButton.toolTip = "完成（Esc）"
        doneButton.setAccessibilityLabel("完成卡片设置")
        doneButton.setAccessibilityHelp("也可按 Escape 键完成")
        doneButton.bezelStyle = .rounded
        doneButton.controlSize = .regular
        translatesAutoresizingMaskIntoConstraints = false

        let root = KimiSettingsWidget.stack(spacing: 8)
        KimiSettingsWidget.addFullWidth(
            KimiSettingsWidget.label("卡片显示与排序", size: 13, weight: .semibold, wrapping: false), to: root)
        KimiSettingsWidget.addFullWidth(
            KimiSettingsWidget.label("拖动排序。改动自动保存，隐藏后仍会更新。",
                                     size: 11, color: secondaryText), to: root)
        KimiSettingsWidget.addFullWidth(rowsStack, to: root)

        let buttons = KimiSettingsWidget.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
        buttons.addArrangedSubview(restoreButton)
        buttons.addArrangedSubview(KimiSettingsWidget.spacer())
        buttons.addArrangedSubview(doneButton)
        KimiSettingsWidget.addFullWidth(buttons, to: root)

        addSubview(root)
        KimiSettingsWidget.pin(root, to: self)
        rebuildRows()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var initialKeyView: NSView { rows.first?.checkbox ?? restoreButton }
    private func row(_ id: KimiPanelCardID) -> KimiCardSettingsRowView? {
        rows.first { $0.cardID == id }
    }

    private func rebuildRows() {
        _ = cancelDragIfNeeded()
        for row in rows {
            rowsStack.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        rows = layout.order.map { id in
            let row = KimiCardSettingsRowView(cardID: id, visible: layout.isVisible(id), editor: self)
            row.onToggle = { [weak self] visible in
                guard let self else { return }
                self.layout.setVisible(visible, for: id)
                self.layoutBeforeReset = nil
                self.refreshRowStates()
                self.onLayoutChange?(self.layout)
            }
            row.onMove = { [weak self] direction in
                guard let self else { return }
                self.layout.move(id, direction: direction)
                self.layoutBeforeReset = nil
                self.rebuildRows()
                if let moved = self.row(id) {
                    let same = direction == .up ? moved.upButton : moved.downButton
                    let other = direction == .up ? moved.downButton : moved.upButton
                    let next = same.isEnabled ? same : other
                    if moved.window?.makeFirstResponder(next) == true { next.scrollToVisible(next.bounds) }
                }
                self.onLayoutChange?(self.layout)
            }
            return row
        }
        for row in rows { KimiSettingsWidget.addFullWidth(row, to: rowsStack) }
        refreshRowStates()
        rowsStack.needsLayout = true
    }

    private func refreshRowStates() {
        for (index, row) in rows.enumerated() {
            row.upButton.isEnabled = index > 0
            row.downButton.isEnabled = index < rows.count - 1
            row.checkbox.nextKeyView = row.upButton
            row.upButton.nextKeyView = row.downButton
            row.downButton.nextKeyView = index + 1 < rows.count ? rows[index + 1].checkbox : restoreButton
            row.titleLabel.textColor = layout.isVisible(row.cardID) ? .labelColor : secondaryText
        }
        restoreButton.title = layoutBeforeReset == nil ? "恢复默认卡片布局" : "撤销恢复"
        restoreButton.setAccessibilityLabel(restoreButton.title)
        restoreButton.isEnabled = layoutBeforeReset != nil || !layout.isDefaultArrangement
        restoreButton.nextKeyView = doneButton
        doneButton.nextKeyView = rows.first?.checkbox
    }

    @objc private func restoreDefault() {
        if let previous = layoutBeforeReset {
            layout = previous
            layoutBeforeReset = nil
        } else {
            guard !layout.isDefaultArrangement else { return }
            layoutBeforeReset = layout
            layout.restoreDefaultArrangement()
        }
        rebuildRows()
        onLayoutChange?(layout)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { _ = cancelDragIfNeeded() }
        super.viewWillMove(toWindow: newWindow)
    }

    fileprivate func beginDrag(_ id: KimiPanelCardID, at point: NSPoint) {
        _ = cancelDragIfNeeded()
        drag = Drag(id: id, start: point)
    }

    fileprivate func updateDrag(at point: NSPoint) {
        guard let drag else { return }
        if !drag.active {
            guard KimiPanelDragLogic.shouldBegin(from: drag.start, to: point) else { return }
            self.drag?.active = true
            row(drag.id)?.isDragging = true
        }
        let insertion = insertionIndex(at: point)
        let source = layout.order.firstIndex(of: drag.id)
        let target: KimiCardSettingsRowView?
        let edge: KimiCardSettingsRowView.DropEdge
        if let insertion, let source, insertion != source, insertion != source + 1 {
            let last = insertion == layout.order.count
            target = last ? rows.last : row(layout.order[insertion])
            edge = last ? .bottom : .top
        } else {
            target = nil
            edge = .top
        }
        for row in rows { row.dropEdge = row === target ? edge : nil }
        (insertion == nil ? NSCursor.operationNotAllowed : NSCursor.closedHand).set()
    }

    fileprivate func finishDrag(at point: NSPoint) {
        guard let drag else { return }
        let insertion = drag.active ? insertionIndex(at: point) : nil
        _ = cancelDragIfNeeded()
        guard drag.active, let insertion, layout.move(drag.id, toInsertionIndex: insertion) else { return }
        layoutBeforeReset = nil
        rebuildRows()
        if let checkbox = row(drag.id)?.checkbox, checkbox.window?.makeFirstResponder(checkbox) == true {
            checkbox.scrollToVisible(checkbox.bounds)
        }
        onLayoutChange?(layout)
    }

    @discardableResult
    func cancelDragIfNeeded() -> Bool {
        guard let drag else { return false }
        self.drag = nil
        row(drag.id)?.isDragging = false
        for row in rows where row.dropEdge != nil { row.dropEdge = nil }
        if drag.active { NSCursor.arrow.set() }
        return true
    }

    private func insertionIndex(at point: NSPoint) -> Int? {
        guard window?.isVisible == true else { return nil }
        let location = rowsStack.convert(point, from: nil)
        guard rowsStack.visibleRect.contains(location) else { return nil }
        return rowsStack.arrangedSubviews.firstIndex { row in
            rowsStack.isFlipped ? location.y < row.frame.midY : location.y > row.frame.midY
        } ?? layout.order.count
    }

    /// 真实窗口拖动守门：阈值、插入线、Esc、拖出取消和恢复默认撤销。
    func verifyDragForPreview() -> Bool {
        guard layout == .default, let window, let first = row(.quota), let brief = row(.brief) else { return false }
        let originalOnChange = onLayoutChange
        var commits = 0
        onLayoutChange = { value in commits += 1; originalOnChange?(value) }
        defer {
            _ = cancelDragIfNeeded()
            onLayoutChange = originalOnChange
        }
        func position(_ view: NSView, fromTop fraction: CGFloat = 0.5) -> NSPoint {
            let y = view.bounds.minY + view.bounds.height * (view.isFlipped ? fraction : 1 - fraction)
            return view.convert(NSPoint(x: view.bounds.midX, y: y), to: nil)
        }
        @discardableResult
        func send(_ type: NSEvent.EventType, at point: NSPoint) -> Bool {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { return false }
            window.sendEvent(event)
            return true
        }
        window.contentView?.layoutSubtreeIfNeeded()
        let start = position(first.titleLabel)
        let belowThreshold = NSPoint(x: start.x + 2, y: start.y)
        guard send(.leftMouseDown, at: start), send(.leftMouseDragged, at: belowThreshold),
              drag?.active != true, send(.leftMouseUp, at: belowThreshold), commits == 0 else { return false }
        let end = position(brief, fromTop: 0.75)
        guard send(.leftMouseDown, at: start), send(.leftMouseDragged, at: end),
              drag?.active == true, layout == .default, first.isDragging,
              send(.leftMouseUp, at: end),
              layout.order == [.usage, .brief, .quota, .history, .tools, .cache], commits == 1,
              let moved = row(.quota), let usage = row(.usage) else { return false }

        window.contentView?.layoutSubtreeIfNeeded()
        let handle = position(moved.handle)
        let top = position(usage, fromTop: 0.25)
        guard send(.leftMouseDown, at: handle), send(.leftMouseDragged, at: top),
              usage.dropEdge == .top, send(.leftMouseUp, at: top),
              layout == .default, commits == 2, let restored = row(.quota) else { return false }

        window.contentView?.layoutSubtreeIfNeeded()
        let handleAtTop = position(restored.handle)
        guard let currentBrief = row(.brief) else { return false }
        let rowCenter = position(currentBrief, fromTop: 0.75)
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else { return false }
        guard send(.leftMouseDown, at: handleAtTop), send(.leftMouseDragged, at: rowCenter),
              drag?.active == true else { return false }
        NSApp.sendEvent(escape)
        guard window.isVisible, drag == nil,
              send(.leftMouseUp, at: rowCenter), layout == .default, commits == 2,
              rows.allSatisfy({ !$0.isDragging && $0.dropEdge == nil }) else { return false }

        let outside = NSPoint(x: -20, y: rowCenter.y)
        let blank = NSPoint(x: position(restored.upButton).x - 17, y: handleAtTop.y)
        guard send(.leftMouseDown, at: blank), send(.leftMouseDragged, at: rowCenter),
              drag?.active == true, send(.leftMouseDragged, at: outside),
              rows.allSatisfy({ $0.dropEdge == nil }), send(.leftMouseUp, at: outside),
              layout == .default, commits == 2 else { return false }

        // 恢复默认 → 同一会话内撤销；折叠集合在两种操作中均不改变。
        layout.setVisible(false, for: .tools)
        rebuildRows()
        onLayoutChange?(layout)
        let collapsed = layout.collapsed
        restoreDefault()
        guard layout.isDefaultArrangement, layoutBeforeReset != nil, layout.collapsed == collapsed else { return false }
        restoreDefault()
        guard !layout.isVisible(.tools), layout.collapsed == collapsed else { return false }
        layout.setVisible(true, for: .tools)
        layoutBeforeReset = nil
        rebuildRows()
        onLayoutChange?(layout)
        return layout == .default
    }
}
