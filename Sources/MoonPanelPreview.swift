import AppKit

extension UsagePanelController {
    /// --visual-preview-moon-test 使用健康预览快照，在已打开的原生窗口里检验两种面板。
    func verifyMoonForPreview() -> Bool {
        func fail(_ reason: String) -> Bool {
            fputs("KimiUsage moon test: FAIL: \(reason)\n", stderr)
            return false
        }
        guard previewSuppressesPersistence, design == .moon, panelLayout == .default, isOpen,
              let window = keyWindowForPreview() else { return fail("preview fixture") }
        let defaults = UserDefaults.standard
        let layoutData = defaults.data(forKey: KimiPanelLayout.defaultsKey)
        let style = defaults.string(forKey: KimiPanelDesign.key)
        let material = defaults.string(forKey: PanelBackgroundStyle.defaultsKey)
        func preferencesIntact() -> Bool {
            defaults.data(forKey: KimiPanelLayout.defaultsKey) == layoutData
                && defaults.string(forKey: KimiPanelDesign.key) == style
                && defaults.string(forKey: PanelBackgroundStyle.defaultsKey) == material
        }
        func descendants(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(descendants) }
        func chart() -> DailyBarChartCanvas? {
            arrangedContentViewsForTest.flatMap(descendants).compactMap { $0 as? DailyBarChartCanvas }.first
        }
        func checkTextHelp() -> Bool {
            guard let root = window.contentView else { return false }
            let fields = descendants(root).compactMap { $0 as? NSTextField }
            guard let updated = fields.first(where: { $0.identifier?.rawValue == "PanelRole.footer.updatedAt" })
                else { return false }
            if design == .classic { return updated.toolTip != nil }
            return fields.allSatisfy { field in
                guard let tip = field.toolTip else { return true }
                // 只有环比标题可补充面板未显示的计算区间或数据不足的原因。
                return ["日环比", "7日环比"].contains(field.stringValue) && !tip.contains(field.stringValue)
            }
        }
        func footer(_ role: String) -> NSButton? {
            descendants(footerContainerForTest).first { $0.identifier?.rawValue == "PanelRole.footer." + role } as? NSButton
        }
        func key(_ code: UInt16, _ text: String) -> Bool {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { return false }
            NSApp.sendEvent(event)
            return isOpen
        }
        func crossing(_ view: NSView, enter: Bool) -> Bool {
            guard let event = NSEvent.enterExitEvent(with: enter ? .mouseEntered : .mouseExited,
                location: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, trackingNumber: 0, userData: nil) else { return false }
            if enter { view.mouseEntered(with: event) } else { view.mouseExited(with: event) }
            return true
        }

        window.contentView?.layoutSubtreeIfNeeded()
        guard arrangedContentViewsForTest.count == 2,
              let card = arrangedContentViewsForTest.first as? MoonQuotaSection,
              let hero = card.readings.first(where: { $0.quota.windowDuration == QuotaPace.fiveHourDuration }),
              let week = card.readings.first(where: { $0.quota.windowDuration == QuotaPace.sevenDayDuration }),
              let month = card.readings.first(where: { $0.quota.windowDuration == QuotaPace.monthDuration }),
              hero.moon?.window === window, week.moon == nil, month.moon == nil,
              card.readings.count == 3 else { return fail("three windows and one moon") }
        // 转到未翻转的窗口坐标。这样即使父栈和子视图的 isFlipped 不同也能比较上下关系。
        let top = hero.convert(hero.bounds, to: nil)
        let left = week.convert(week.bounds, to: nil)
        let right = month.convert(month.bounds, to: nil)
        guard top.minY >= max(left.maxY, right.maxY), left.maxX < right.minX,
              abs(left.midY - right.midY) < 1, abs(left.width - right.width) < 1,
              top.minX <= left.minX, top.maxX >= right.maxX else {
            return fail("placement 5h=\(top) 7d=\(left) month=\(right)")
        }
        func usesInlineHelp(_ section: MoonQuotaSection) -> Bool {
            section.explanation.toolTip == nil && !section.explanation.allowsExpansionToolTips
                && section.readings.allSatisfy { row in
                    row.toolTip == nil && row.accessibilityHelp()?.contains(row.quota.allowanceHelp) == true
                }
        }
        guard usesInlineHelp(card), checkTextHelp() else { return fail("summary tooltip or missing accessibility help") }
        for row in card.readings {
            let meter = row.meter, width = meter.bounds.width
            guard row.window === window, !row.isHiddenOrHasHiddenAncestor, width > 0,
                  let remaining = row.quota.remainingRatio, let pace = row.quota.pace,
                  let marker = meter.markerX,
                  abs(meter.fillWidth - width * CGFloat(remaining)) < 0.01,
                  abs(marker - width * CGFloat(pace.referenceRatio)) < 0.01,
                  row.valueLabel.stringValue == Fmt.quotaPct(remaining),
                  row.resetLabel.bounds.width + 1 >= row.resetLabel.intrinsicContentSize.width,
                  !row.resetLabel.stringValue.isEmpty else { return fail("\(row.quota.title) meter or text") }
        }
        let resets = card.readings.map { $0.resetLabel.stringValue }
        guard crossing(week, enter: true), week.meter.comparing, usesInlineHelp(card),
              card.explanation.stringValue.contains(week.quota.title),
              card.readings.map({ $0.resetLabel.stringValue }) == resets else { return fail("7d hover") }
        week.performClick(nil)
        guard crossing(week, enter: false), crossing(month, enter: true), month.meter.comparing,
              !week.meter.comparing, crossing(month, enter: false), week.meter.comparing,
              card.explanation.stringValue.contains("已固定"), usesInlineHelp(card),
              card.readings.map({ $0.resetLabel.stringValue }) == resets else { return fail("pin 7d and inspect month") }
        guard window.makeFirstResponder(hero), hero.meter.comparing, crossing(month, enter: true),
              month.meter.comparing, crossing(month, enter: false), hero.meter.comparing,
              key(49, " "), hero.meter.comparing,
              card.explanation.stringValue.contains("已固定"), key(53, "\u{1b}"),
              !card.explanation.stringValue.contains("已固定") else { return fail("keyboard pin or Esc") }

        guard let daily = chart(), daily.compact, daily.dayList.count == 30, daily.selectedIndex == 29,
              daily.dayList[29].isToday, daily.bounds.width > 0 else { return fail("compact daily chart") }
        func pointAtDay(_ index: Int, click: Bool = false, in daily: DailyBarChartCanvas) -> Bool {
            let point = NSPoint(x: (CGFloat(index) + 0.5) * daily.bounds.width / 30, y: daily.bounds.midY)
            guard let event = NSEvent.mouseEvent(with: click ? .leftMouseDown : .mouseMoved,
                location: daily.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                else { return false }
            if click { daily.mouseDown(with: event) } else { daily.mouseMoved(with: event) }
            return daily.selectedIndex == index
        }
        guard pointAtDay(1, in: daily), crossing(daily, enter: false), daily.selectedIndex == 29,
              pointAtDay(0, click: true, in: daily), daily.baselineLabel == daily.dayList[0].label,
              pointAtDay(1, in: daily), daily.comparisonText?.contains("Token") == true, checkTextHelp(),
              crossing(daily, enter: false), daily.selectedIndex == 0,
              key(53, "\u{1b}"), daily.selectedIndex == 29, daily.baselineLabel == nil
              else { return fail("temporary daily reading and pinned return") }

        func matchesCards(_ layout: KimiPanelLayout) -> Bool {
            let rows = arrangedContentViewsForTest
            guard layout == panelLayout, rows.count == layout.visibleOrder.count else { return false }
            return zip(layout.visibleOrder, rows).allSatisfy { id, view in
                guard view.window === window, !view.isHiddenOrHasHiddenAncestor else { return false }
                if id == .quota {
                    if design == .classic { return view is QuotaSectionView }
                    guard let section = view as? MoonQuotaSection else { return false }
                    return usesInlineHelp(section)
                }
                let title = design == .moon && id == .brief ? "每日趋势" : id.title
                let children = descendants(view)
                if design == .moon {
                    guard let section = view as? MoonDetailSection,
                          !children.contains(where: { $0 is KimiCardSurface }),
                          let header = children.compactMap({ $0 as? KimiSectionHeading }).first,
                          header.disclosure.identifier?.rawValue == "kimi-heading-\(id.title)",
                          abs(section.rule.frame.width - section.bounds.width + 10) < 1,
                          abs(section.rule.frame.minX - 5) < 1 else { return false }
                } else if !(view is PanelCardView) { return false }
                return children.contains { ($0 as? NSTextField)?.stringValue == title }
            }
        }
        func choose(_ next: KimiPanelDesign) -> Bool {
            let menu = makePanelSettingsMenu()
            guard let options = menu.items.first(where: { $0.title.hasPrefix("面板样式") })?.submenu,
                  let index = options.items.firstIndex(where: { $0.representedObject as? String == next.rawValue }),
                  options.items[index].state == .off else { return false }
            options.performActionForItem(at: index)
            window.contentView?.layoutSubtreeIfNeeded()
            return design == next && isOpen && preferencesIntact()
        }
        guard let more = footer("details"), more.title == "查看明细",
              pointAtDay(0, click: true, in: daily) else { return fail("details action") }
        more.performClick(nil)
        guard matchesCards(.default), let detail = chart(), !detail.compact, detail.moonDetails,
              let back = footer("details"), back.title == "返回概览" else { return fail("detail sections") }
        guard detail.selectedIndex == 0, detail.baselineLabel == daily.dayList[0].label,
              pointAtDay(1, in: detail), detail.comparisonText?.contains("Token") == true, checkTextHelp(),
              crossing(detail, enter: false), detail.selectedIndex == 0, key(53, "\u{1b}"),
              detail.selectedIndex == 29, detail.baselineLabel == nil else { return fail("detail pin or Esc") }
        back.performClick(nil)
        guard arrangedContentViewsForTest.count == 2, chart()?.compact == true, preferencesIntact(),
              choose(.classic), matchesCards(.default), chart()?.compact == false, checkTextHelp(),
              footer("details") == nil, footer("version") != nil else { return fail("back and classic") }

        // 非默认布局能识别误用 restoreDefault 的回归。该覆盖仅存在于预览进程。
        var custom = KimiPanelLayout.default
        custom.move(.history, to: 1)
        custom.setVisible(false, for: .cache)
        custom.setExpanded(true, for: .tools)
        previewOverridePanelLayout(custom)
        guard choose(.moon), panelLayout == custom, chart()?.compact == true,
              let reopen = footer("details") else { return fail("return to moon") }
        reopen.performClick(nil)
        guard matchesCards(custom), choose(.classic), matchesCards(custom) else { return fail("custom layout") }
        previewOverridePanelLayout(.default)
        guard choose(.moon), panelLayout == .default, chart()?.compact == true,
              preferencesIntact() else { return fail("preference isolation") }
        return true
    }
}
