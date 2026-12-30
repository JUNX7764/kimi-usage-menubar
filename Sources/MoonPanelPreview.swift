import AppKit

extension UsagePanelController {
    /// 用临时上内边距固定原生下拉位置，从页眉末端逐行检查到额度区内。
    private func verifyMoonPull(_ hero: MoonReading) -> Bool {
        let root = hoverPanelView
        guard let window = root.window, let scroll = hero.enclosingScrollView,
              scroll.verticalScrollElasticity == .allowed, let document = scroll.documentView else { return false }
        let clip = scroll.contentView
        let insets = clip.contentInsets, origin = clip.bounds.origin
        defer {
            clip.contentInsets = insets
            clip.scroll(to: origin)
            scroll.reflectScrolledClipView(clip)
        }
        let top = scroll.convert(scroll.bounds, to: root).maxY
        let pixel = 1 / window.backingScaleFactor
        for pull in [0, pixel, 12, 24, 7.5, pixel / 2, 0] {
            clip.contentInsets = NSEdgeInsets(top: pull, left: 0, bottom: 0, right: 0)
            clip.scroll(to: NSPoint(x: 0, y: pull))
            scroll.reflectScrolledClipView(clip)
            root.layoutSubtreeIfNeeded()
            let point = hero.convert(NSPoint(x: hero.bounds.midX, y: hero.bounds.midY), to: root.superview)
            guard abs(top - document.convert(document.bounds, to: root).maxY - pull) < 0.01,
                  root.hitTest(point) === hero else { return false }
            let area = NSRect(x: 0, y: top - ceil(pull) - 2, width: root.bounds.width, height: ceil(pull) + 4)
            guard let image = root.bitmapImageRepForCachingDisplay(in: area) else { return false }
            root.cacheDisplay(in: area, to: image)
            // 以同一位图内的页眉为参照，允许半像素位置混入额度区右侧的月晕渐变。
            for x in [Int(12 / pixel), image.pixelsWide / 2, image.pixelsWide - Int(18 / pixel)] {
                guard let sky = image.colorAt(x: x, y: 0)?.usingColorSpace(.sRGB),
                      max(sky.redComponent, sky.greenComponent, sky.blueComponent) < 0.35 else { return false }
                for y in 0..<image.pixelsHigh {
                    guard let p = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), p.alphaComponent > 0.99,
                          max(abs(p.redComponent - sky.redComponent), abs(p.greenComponent - sky.greenComponent),
                              abs(p.blueComponent - sky.blueComponent)) < 0.05 else {
                        print("Moon pull background mismatch (pt)", pull, "at pixel", x, y,
                              image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) as Any, "expected", sky)
                        return false
                    }
                }
            }
        }
        return true
    }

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
        func topReadoutFits() -> Bool {
            window.contentView?.layoutSubtreeIfNeeded()
            guard let readout = arrangedContentViewsForTest.flatMap(descendants).first(where: {
                $0.identifier?.rawValue == "kimi-moon-daily-reading"
            }) else { return false }
            let visible = descendants(readout).compactMap { $0 as? NSTextField }
                .filter { !$0.isHiddenOrHasHiddenAncestor }
            return visible.count >= 3 && visible.allSatisfy { $0.frame.width + 1 >= $0.intrinsicContentSize.width }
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
        func moonVersion() -> NSButton? {
            guard let root = window.contentView, let gear = headerSettingsButtonForTest,
                  let button = descendants(root).first(where: { $0.identifier?.rawValue == "PanelRole.header.version" }) as? NSButton,
                  !button.isHiddenOrHasHiddenAncestor, button.window === window,
                  button.attributedTitle.string == BuildInfo.version.split(separator: "-").first.map(String.init),
                  button.bounds.width >= button.attributedTitle.size().width,
                  button.convert(button.bounds, to: nil).maxX <= gear.convert(gear.bounds, to: nil).minX,
                  button.toolTip == nil, footer("version") == nil else { return nil }
            return button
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
        guard let version = moonVersion() else { return fail("moon header version") }
        let oldCheck = onCheckUpdate
        var checks = 0
        onCheckUpdate = { checks += 1 }
        version.performClick(nil)
        onCheckUpdate = oldCheck
        guard checks == 1, isOpen else { return fail("version update action") }
        guard arrangedContentViewsForTest.count == 2,
              let card = arrangedContentViewsForTest.first as? MoonQuotaSection,
              let hero = card.readings.first(where: { $0.quota.windowDuration == QuotaPace.fiveHourDuration }),
              let month = card.readings.first(where: { $0.quota.windowDuration == QuotaPace.monthDuration }),
              hero.moon?.window === window, month.moon == nil,
              card.readings.count == 2 else { return fail("5h, month and one moon") }
        guard verifyMoonPull(hero) else { return fail("summary pull background or reading hit") }
        guard let background = card.enclosingScrollView?.contentView.subviews.compactMap({ $0 as? MoonPullBackground }).first,
              !background.isHidden, !background.isAccessibilityElement(),
              background.hitTest(NSPoint(x: background.frame.midX, y: background.frame.midY)) == nil
        else { return fail("pull background intercepts input") }
        // 转到未翻转的窗口坐标。这样即使父栈和子视图的 isFlipped 不同也能比较上下关系。
        let top = hero.convert(hero.bounds, to: nil)
        let bottom = month.convert(month.bounds, to: nil)
        let fiveBar = hero.meter.convert(hero.meter.bounds, to: nil)
        let monthBar = month.meter.convert(month.meter.bounds, to: nil)
        // 画布边缘有透明留白，文字须避开最高的可见元素（带描边的匀速参考线）。
        guard let marker = month.meter.markerRect else { return fail("monthly reference") }
        let monthMarker = month.meter.convert(marker, to: nil)
        let value = month.valueLabel.convert(month.valueLabel.bounds, to: nil)
        // NSTextField 的边框可能超出文字对齐区 2pt，和约束一样按对齐区核对最右端。
        let reset = month.convert(month.resetLabel.alignmentRect(forFrame: month.resetLabel.frame), to: nil)
        guard top.minY >= bottom.maxY, abs(fiveBar.minX - top.minX - 21) < 1,
              abs(top.maxX - fiveBar.maxX - 21) < 1, abs(fiveBar.minX - monthBar.minX) < 1,
              abs(fiveBar.maxX - monthBar.maxX) < 1, abs(reset.maxX - monthBar.maxX) < 1,
              value.maxX < reset.minX, value.minY >= monthMarker.maxY, reset.minY >= monthMarker.maxY,
              value.width + 1 >= month.valueLabel.intrinsicContentSize.width else {
            return fail("placement 5h=\(top) month=\(bottom) value=\(value) reset=\(reset) meter=\(monthBar)")
        }
        // 企业账号显式返回周额度时，保留左右两列，避免旧布局退化成空白。
        var week = month.quota
        week.title = "7 天"
        week.windowDuration = QuotaPace.sevenDayDuration
        let enterprise = MoonQuotaSection(quotas: [hero.quota, week, month.quota], pinned: nil, onPin: { _ in })
        enterprise.widthAnchor.constraint(equalToConstant: top.width).isActive = true
        enterprise.setFrameSize(NSSize(width: top.width, height: enterprise.fittingSize.height))
        enterprise.layoutSubtreeIfNeeded()
        let left = enterprise.readings[1].frame, right = enterprise.readings[2].frame
        guard left.width > 0, abs(right.minX - left.maxX - 34) < 1, abs(left.width - right.width) < 1,
              abs(left.width + 34 + right.width - fiveBar.width) < 1,
              abs(left.midY - right.midY) < 1 else { return fail("weekly layout \(left) \(right)") }
        func usesInlineHelp(_ section: MoonQuotaSection) -> Bool {
            section.explanation.toolTip == nil && !section.explanation.allowsExpansionToolTips
                && section.readings.allSatisfy { row in
                    row.toolTip == nil && row.accessibilityHelp()?.contains(row.quota.allowanceHelp) == true
                }
        }
        guard card.readings.allSatisfy({ $0.window === window && !$0.isHiddenOrHasHiddenAncestor }),
              usesInlineHelp(card), checkTextHelp() else { return fail("summary visibility or accessibility help") }
        for row in card.readings + enterprise.readings {
            let meter = row.meter, width = meter.bounds.width
            let primary = row.moon != nil
            let expectedWidth = row === month || primary ? fiveBar.width : left.width
            guard width > 0, abs(width - expectedWidth) < 1,
                  let remaining = row.quota.remainingRatio, let pace = row.quota.pace,
                  let marker = meter.markerX, let line = meter.markerRect,
                  meter.trackRect.width == width, meter.trackRect.height == (primary ? 7 : 6),
                  meter.bounds.contains(line), line.width == 4, line.height == 16,
                  meter.markerCoreRect == line.insetBy(dx: 1, dy: 1),
                  line.midY == meter.trackRect.midY, marker >= line.minX, marker <= line.maxX,
                  meter.dotDiameter == 3.2,
                  meter.dotCenters.allSatisfy({ abs($0 - line.midX) > (line.width + meter.dotDiameter) / 2 + 1 }),
                  abs(meter.fillWidth - width * CGFloat(remaining)) < 0.01,
                  abs(marker - width * CGFloat(pace.referenceRatio)) < 0.01,
                  row.valueLabel.stringValue == Fmt.quotaPct(remaining),
                  row.resetLabel.bounds.width + 1 >= row.resetLabel.intrinsicContentSize.width,
                  !row.resetLabel.stringValue.isEmpty else { return fail("\(row.quota.title) meter or text") }
        }
        // 固定几何夹具，避免取决于预览启动时距离重置还有多久。
        for (row, divisions) in [(hero, 5), (month, 4), (enterprise.readings[1], 7), (enterprise.readings[2], 4)] {
            func sample(_ reference: Double?, remaining: Double = 0.003) -> MoonQuotaMeter {
                var quota = row.quota
                quota.pace = reference.map { QuotaPace(referenceRatio: $0) }
                quota.remainingRatio = remaining
                let bar = MoonQuotaMeter(model: quota, hero: row === hero)
                bar.setFrameSize(row.meter.bounds.size)
                return bar
            }
            let plain = sample(nil), width = plain.bounds.width
            let marks = (1..<divisions).map { width * CGFloat($0) / CGFloat(divisions) }
            let empty = sample(1, remaining: 0), full = sample(0, remaining: 1), even = sample(0.5, remaining: 0.5)
            for meter in [plain, empty, full, even] { meter.comparing = true }
            guard plain.markerRect == nil, plain.dotCenters == marks,
                  abs(plain.fillWidth - width * 0.003) < 0.001,
                  plain.gapRect == nil, even.gapRect == nil, empty.fillWidth == 0, full.fillWidth == width,
                  full.markerRect?.minX == 0, empty.markerRect?.maxX == width,
                  let gap = full.gapRect, gap == NSRect(x: 0, y: 0, width: width, height: 2),
                  empty.gapRect == gap, let marker = full.markerRect, gap.maxY < marker.minY,
                  sample(1 / Double(divisions)).dotCenters == Array(marks.dropFirst())
            else { return fail("\(row.quota.title) dots, endpoints or fractional fill") }
        }
        let resets = card.readings.map { $0.resetLabel.stringValue }
        guard crossing(month, enter: true), month.meter.comparing, usesInlineHelp(card),
              card.explanation.stringValue.contains(month.quota.title),
              card.readings.map({ $0.resetLabel.stringValue }) == resets else { return fail("month hover") }
        month.performClick(nil)
        guard crossing(month, enter: false), crossing(hero, enter: true), hero.meter.comparing,
              !month.meter.comparing, crossing(hero, enter: false), month.meter.comparing,
              card.isComparisonPinned, (month.accessibilityValue() as? String)?.contains("已固定") == true, usesInlineHelp(card),
              card.readings.map({ $0.resetLabel.stringValue }) == resets else { return fail("pin month and inspect 5h") }
        guard window.makeFirstResponder(hero), hero.meter.comparing, crossing(month, enter: true),
              month.meter.comparing, crossing(month, enter: false), hero.meter.comparing,
              key(49, " "), hero.meter.comparing,
              card.isComparisonPinned, key(53, "\u{1b}"),
              !card.isComparisonPinned else { return fail("keyboard pin or Esc") }

        guard let daily = chart(), daily.compact, daily.dayList.count == 30, daily.selectedIndex == 29,
              daily.dayList[29].isToday, daily.bounds.width > 0, topReadoutFits() else { return fail("compact daily chart or truncated readout") }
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
              pointAtDay(1, in: daily), daily.comparisonText?.contains("Token") == true, checkTextHelp(), topReadoutFits(),
              crossing(daily, enter: false), daily.selectedIndex == 0,
              key(53, "\u{1b}"), daily.selectedIndex == 29, daily.baselineLabel == nil
              else { return fail("temporary daily reading and pinned return") }

        func matchesCards(_ layout: KimiPanelLayout) -> Bool {
            let rows = arrangedContentViewsForTest
            let order = layout.visibleOrder(moon: design == .moon)
            guard layout == panelLayout, rows.count == order.count,
                  !background.isHidden == (design == .moon && order.first == .quota) else { return false }
            return zip(order, rows).allSatisfy { id, view in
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
                    if id == .brief && order.starts(with: [.quota, .brief]) {
                        return section.rule.isHidden && chart()?.hasTopReadout == true
                    }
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
        func topFrame(_ view: NSView) -> NSRect {
            let r = view.convert(view.bounds, to: nil)
            return NSRect(x: r.minX, y: window.frame.height - r.maxY, width: r.width, height: r.height)
        }
        let originalChart = topFrame(daily)
        let originalHero = topFrame(hero)
        more.performClick(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        guard matchesCards(.default), let detail = chart(), !detail.compact, detail.moonDetails, moonVersion() != nil,
              let back = footer("details"), back.title == "收起明细" else { return fail("detail sections") }
        let current = topFrame(detail)
        guard let nextCard = arrangedContentViewsForTest.first as? MoonQuotaSection,
              let nextHero = nextCard.readings.first(where: { $0.moon != nil }),
              abs(topFrame(nextHero).minY - originalHero.minY) < 1,
              abs(originalChart.minX - current.minX) < 1, abs(originalChart.minY - current.minY) < 1,
              abs(originalChart.width - current.width) < 1, abs(originalChart.height - current.height) < 1 else {
            return fail("daily chart moved: \(originalChart) -> \(current)")
        }
        guard verifyMoonPull(nextHero) else { return fail("detail pull background or reading hit") }
        guard detail.selectedIndex == 0, detail.baselineLabel == daily.dayList[0].label, topReadoutFits(),
              pointAtDay(1, in: detail), detail.comparisonText?.contains("Token") == true, checkTextHelp(),
              crossing(detail, enter: false), detail.selectedIndex == 0, key(53, "\u{1b}"),
              detail.selectedIndex == 29, detail.baselineLabel == nil, topReadoutFits() else { return fail("detail pin, Esc or truncated readout") }
        back.performClick(nil)
        guard arrangedContentViewsForTest.count == 2, chart()?.compact == true, preferencesIntact(),
              choose(.classic), matchesCards(.default), chart()?.compact == false, checkTextHelp(),
              footer("details") == nil, footer("version") != nil,
              let root = window.contentView, !descendants(root).contains(where: {
                  $0.identifier?.rawValue == "PanelRole.header.version"
              }) else { return fail("back and classic") }

        // 非默认布局能识别误用 restoreDefault 的回归。该覆盖仅存在于预览进程。
        var custom = KimiPanelLayout.default
        custom.move(.history, to: 0) // 明细中额度仍可见，但已不是首卡。
        custom.setVisible(false, for: .cache)
        custom.setExpanded(true, for: .tools)
        previewOverridePanelLayout(custom)
        guard choose(.moon), panelLayout == custom, chart()?.compact == true,
              let reopen = footer("details") else { return fail("return to moon") }
        reopen.performClick(nil)
        guard matchesCards(custom), choose(.classic), matchesCards(custom) else { return fail("custom layout") }

        // 模拟从旧版升级，明细和经典保留原设置，概览始终展示额度和 30 天趋势。
        func fixedSummary(_ layout: KimiPanelLayout) -> Bool {
            let rows = arrangedContentViewsForTest
            return panelLayout == layout && rows.count == 2 && rows.first is MoonQuotaSection && !background.isHidden
                && chart()?.compact == true && chart()?.dayList.count == 30 && topReadoutFits()
                && preferencesIntact()
        }
        let legacy = KimiPanelLayout.decode(Data(#"{"order":["usage","quota","brief"],"hidden":["quota","brief"]}"#.utf8))
        previewOverridePanelLayout(legacy)
        guard choose(.moon), fixedSummary(legacy), let open = footer("details") else { return fail("hidden summary") }
        open.performClick(nil)
        guard matchesCards(legacy), chart() == nil, choose(.classic), matchesCards(legacy) else {
            return fail("hidden cards leaked into details or classic")
        }
        previewOverridePanelLayout(.default)
        guard choose(.moon), let expand = footer("details") else { return fail("open before folding") }
        expand.performClick(nil)
        guard let fold = arrangedContentViewsForTest.flatMap(descendants).first(where: {
            $0.identifier?.rawValue == "kimi-heading-\(KimiPanelCardID.brief.title)"
        }) as? NSButton else { return fail("daily disclosure") }
        fold.performClick(nil)
        let folded = panelLayout
        // 折叠日图会让下面几张卡大幅让位。任何可点击控件的祖先都不能带平移动画。
        for button in arrangedContentViewsForTest.flatMap(descendants).compactMap({ $0 as? NSButton }) {
            var ancestor: NSView? = button
            while let view = ancestor {
                if view.layer?.animation(forKey: "fusion.move") != nil { return fail("moving hit target") }
                ancestor = view.superview
            }
        }
        guard !folded.isExpanded(.brief), chart() == nil, let close = footer("details") else { return fail("fold daily") }
        close.performClick(nil)
        guard fixedSummary(folded), let again = footer("details") else { return fail("folded summary") }
        again.performClick(nil)
        guard chart() == nil, panelLayout == folded else { return fail("lost disclosure") }

        showCardSettings()
        guard let editor = cardSettingsEditorForTest, background.isHidden else { return fail("hide all editor") }
        for id in KimiPanelCardID.allCases {
            guard let button = descendants(editor).first(where: {
                $0.identifier?.rawValue == "CardToggle.\(id.rawValue)"
            }) as? NSButton else { return fail("hide all toggle") }
            button.performClick(nil)
        }
        finishCardSettings()
        let hidden = panelLayout
        guard hidden.visibleOrder.isEmpty, background.isHidden, let exitDetails = footer("details") else { return fail("all hidden return") }
        exitDetails.performClick(nil)
        guard fixedSummary(hidden), footer("details") == nil, choose(.classic), chart() == nil,
              panelLayout == hidden else { return fail("all hidden summary or classic") }
        previewOverridePanelLayout(.default)
        guard choose(.moon), panelLayout == .default, chart()?.compact == true,
              preferencesIntact() else { return fail("preference isolation") }

        func rangeButton() -> NSButton? {
            arrangedContentViewsForTest.flatMap(descendants).first {
                $0.identifier?.rawValue == "kimi-trend-range"
            } as? NSButton
        }
        guard let thirty = chart(), let short = rangeButton(), pointAtDay(0, click: true, in: thirty),
              thirty.baselineLabel != nil else { return fail("range action or baseline") }
        short.performClick(nil)
        guard let seven = chart(), seven.dayList == Array(thirty.dayList.suffix(7)), seven.selectedIndex == 6,
              seven.baselineLabel == nil, seven.accessibilityLabel()?.contains("近 7 天") == true,
              let full = rangeButton() else { return fail("local 7-day range") }
        full.performClick(nil)
        guard chart()?.dayList == thirty.dayList, chart()?.selectedIndex == 29,
              let section = arrangedContentViewsForTest.first as? MoonQuotaSection,
              let reading = section.readings.first, let target = reading.quota.freshRatio,
              let globe = reading.moon else { return fail("restore 30 days") }
        var before = reading.quota
        before.remainingRatio = 0.17
        let old = [MoonQuotaSection.Snapshot(quota: before, ratio: before.remainingRatio)]
        section.updateMotion(from: old, manual: false, highlights: [])
        guard globe.shownRatio == target, reading.meter.shownRatio == target else { return fail("passive refresh") }
        section.updateMotion(from: old, manual: true, highlights: [])
        let expected = PanelMotion.reduced ? target : 0.17
        guard globe.shownRatio == expected, reading.meter.shownRatio == expected,
              reading.valueLabel.stringValue == Fmt.quotaPct(target),
              (reading.accessibilityValue() as? String)?.contains(Fmt.quotaPct(target)) == true
              else { return fail("manual transition or exact accessible target") }
        PanelMotion.stop(in: section)
        guard globe.shownRatio == target, reading.meter.shownRatio == target,
              preferencesIntact() else { return fail("motion cancellation") }
        return true
    }

    /// 月相明细中的异步刷新和布局，使用 --visual-preview-test 的内存模型和真实窗口。
    func verifyFusionUpdatesForPreview(_ original: UsagePanelModel, render: (UsagePanelModel) -> Bool) -> Bool {
        func fail(_ reason: String) -> Bool {
            fputs("KimiUsage fusion update test: FAIL: \(reason)\n", stderr)
            return false
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        guard previewSuppressesPersistence, let root = keyWindowForPreview()?.contentView,
              original.brief.days.count == 30 else { return fail("preview model") }
        func rangeFits(_ count: Int, amount: Double?, status: String?) -> NSButton? {
            root.layoutSubtreeIfNeeded()
            let views = arrangedContentViewsForTest.flatMap(descendants)
            guard let button = views.first(where: { $0.identifier?.rawValue == "kimi-trend-range" }) as? NSButton,
                  let readout = views.first(where: { $0.identifier?.rawValue == "kimi-moon-daily-reading" }),
                  let daily = views.compactMap({ $0 as? DailyBarChartCanvas }).first,
                  let value = views.first(where: { $0.identifier?.rawValue == "kimi-brief-value" }) as? NSTextField
            else { return nil }
            readout.scrollToVisible(readout.bounds)
            let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: root.superview)
            let fields = descendants(readout).compactMap { $0 as? NSTextField }.filter { !$0.isHiddenOrHasHiddenAncestor }
            let coverage = views.first(where: { $0.identifier?.rawValue == "kimi-trend-coverage" }) as? NSTextField
            guard button.attributedTitle.string == "近 \(count) 天", daily.dayList.count == count,
                  button.bounds.width + 0.5 >= button.intrinsicContentSize.width, root.hitTest(point) === button,
                  fields.allSatisfy({ $0.frame.width + 1 >= $0.intrinsicContentSize.width }),
                  value.stringValue == (amount.map(Fmt.tokens) ?? "数据不足"), coverage?.stringValue == status,
                  coverage?.isHiddenOrHasHiddenAncestor != true, daily.dayList.last?.covered == (amount != nil),
                  button.convert(button.bounds, to: readout).maxX <= readout.bounds.maxX + 1
            else { return nil }
            return button
        }
        for (amount, status) in [(123_456_789.0, nil), (123_456_789.0, "部分记录"),
                                 (12_345_678_910_111.0, "统计不完整"), (nil, nil)] as [(Double?, String?)] {
            var sample = original
            sample.brief.readFailed = status == "部分记录"
            for i in sample.brief.days.indices {
                sample.brief.days[i].total = amount ?? 0
                sample.brief.days[i].covered = amount != nil
                sample.brief.days[i].scanComplete = status == nil
            }
            guard render(sample) else { return false }
            for count in [30, 7] {
                guard let button = rangeFits(count, amount: amount, status: status) else {
                    return fail("\(count)-day range or readout clipped (\(status ?? "normal"), \(amount ?? -1))")
                }
                button.performClick(nil)
            }
        }

        func hasReceipt(_ text: String) -> Bool { containsReceiptForPreview(footerContainerForTest, text) }
        var sample = original
        sample.quotas[1].resetAt = nil
        sample.quotas[1].resetPresentation = nil
        for cause in ["reading", "reset", "failure"] {
            sample.quotas[0].remainingRatio = 0.64
            sample.refreshInFlight = false
            guard render(sample) else { return false }
            sample.refreshInFlight = true
            guard render(sample) else { return false }
            sample.quotas[0].remainingRatio = 0.58
            sample.quotas[1].remainingRatio = 0.39
            sample.refreshInFlight = false
            let message = "5 小时 64% → 58%"
            guard render(sample), hasReceipt(message) else { return fail("undated month suppressed 5H receipt") }
            sample.quotaLastOKText += " "
            guard render(sample), hasReceipt(message) else { return fail("unrelated update removed receipt") }
            switch cause {
            case "reading": sample.quotas[0].remainingRatio = 0.53
            case "reset": sample.quotas[0].resetAt = sample.quotas[0].resetAt?.addingTimeInterval(1)
            default: sample.usage.readFailed = true
            }
            guard render(sample), !hasReceipt(message) else { return fail("stale receipt after \(cause)") }
        }
        return render(original)
    }
}

extension UsagePanelController {
    /// 用当前 AppKit 控件的离屏绘制结果检查字形和 SF Symbol 的完整墨迹。只读假数据面板。
    func verifyMotionForPreview(open: (_ byHover: Bool) -> Void) -> Bool {
        func fail(_ why: String) -> Bool {
            fputs("KimiUsage motion test: FAIL: \(why)\n", stderr)
            return false
        }
        guard previewSuppressesPersistence, !isOpen, !popoverAnimatesForTest else { return fail("isolated static popover") }
        open(false)
        guard isOpen else { return fail("popover not open") }
        guard let window = hoverPanelView.window, let root = window.contentView else { return fail("no window") }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func chart() -> DailyBarChartCanvas? {
            arrangedContentViewsForTest.flatMap(descendants).compactMap { $0 as? DailyBarChartCanvas }.first
        }
        func button(_ name: String) -> NSButton? {
            descendants(root).first(where: { $0.identifier?.rawValue == name }) as? NSButton
        }
        let output = "--visual-preview-motion-output="
        let folder = CommandLine.arguments.first { $0.hasPrefix(output) }.map {
            URL(fileURLWithPath: String($0.dropFirst(output.count)), isDirectory: true)
        }
        func frame(_ name: String, check controls: [String] = []) -> Bool {
            guard isOpen, let root = hoverPanelView.window?.contentView else { return fail("popover closed at \(name)") }
            root.layoutSubtreeIfNeeded()
            if let folder {
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    guard let shot = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { return false }
                    root.cacheDisplay(in: root.bounds, to: shot)
                    guard let png = shot.representation(using: .png, properties: [:]) else { return false }
                    try png.write(to: folder.appendingPathComponent(name + ".png"), options: .atomic)
                } catch { return fail("writing \(name)") }
            }
            for id in controls {
                guard let control = button(id),
                      let image = control.bitmapImageRepForCachingDisplay(in: control.bounds)
                    else { return fail("missing \(id)") }
                let rect = control.bounds
                control.cacheDisplay(in: rect, to: image)
                let w = image.pixelsWide, h = image.pixelsHigh
                let scale = CGFloat(w) / rect.width
                guard w > 8, h > 8 else { return fail("empty button") }
                let dark = control.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                func luma(_ i: Int, _ j: Int) -> CGFloat {
                    guard let c = image.colorAt(x: i, y: j)?.usingColorSpace(.sRGB) else { return 0 }
                    let ink = (c.redComponent + 2 * c.greenComponent + c.blueComponent) / 4
                    return c.alphaComponent * (dark ? ink : 1 - ink)
                }
                let background = luma(2, h / 2)
                var left = w, right = w, top = h, bottom = h
                for j in 1..<(h - 1) {
                    for i in 1..<(w - 1) where abs(luma(i, j) - background) > 0.24 {
                        left = min(left, i)
                        right = min(right, w - 1 - i)
                        top = min(top, j)
                        bottom = min(bottom, h - 1 - j)
                    }
                }
                print("ink", name, id, "scale", scale, "padding px L/R/T/B", left, right, top, bottom)
                guard left + right < w, top + bottom < h, min(left, right) >= Int(scale * (id == "kimi-trend-range" ? 3 : 7)),
                      CGFloat(abs(left - right)) <= scale * 2, CGFloat(abs(top - bottom)) <= scale * 2
                else { return fail("\(id) ink not centered") }
                for fraction in [0.05, 0.5, 0.95] {
                    let pos = control.convert(NSPoint(x: fraction * rect.width, y: rect.height / 2), to: root.superview)
                    if root.hitTest(pos) !== control { return fail("\(id) hit area") }
                }
            }
            return true
        }
        func advance(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        let reduced = PanelMotion.reduced
        let details = "PanelRole.footer.details", range = "kimi-trend-range", refresh = "PanelRole.footer.refresh"
        let accents = !reduced && !PanelMotion.contrast
        func briefCard() -> NSView? {
            arrangedContentViewsForTest.first { card in
                descendants(card).contains { $0 is DailyBarChartCanvas || $0.identifier?.rawValue == "kimi-heading-" + KimiPanelCardID.brief.title }
            }
        }
        func sky() -> MoonPhaseView? { descendants(hoverPanelView).compactMap { $0 as? MoonPhaseView }.first }
        func clearOfEffects() -> Bool {
            descendants(hoverPanelView).allSatisfy { view in
                view.layer?.animation(forKey: "fusion.depth") == nil &&
                    !(view.layer?.sublayers ?? []).contains { $0.name == "fusion.press" || $0.name == "fusion.light" }
            }
        }
        // 实际月面位图中只有金色伴星的红通道明显高于蓝通道。按点统计重心，兼容不同倍率。
        func starX(_ moon: MoonPhaseView) -> CGFloat? {
            guard let bitmap = moon.bitmapImageRepForCachingDisplay(in: moon.bounds) else { return nil }
            moon.cacheDisplay(in: moon.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / moon.bounds.width
            var x = 0, count = 0
            for j in 0..<bitmap.pixelsHigh {
                for i in 0..<(bitmap.pixelsWide / 2) {
                    if let c = bitmap.colorAt(x: i, y: j)?.usingColorSpace(.sRGB), c.alphaComponent > 0.15,
                       c.redComponent > c.blueComponent + 0.16 { x += i; count += 1 }
                }
            }
            return count > 0 ? CGFloat(x) / CGFloat(count) / scale : nil
        }
        // 同步检查首帧和错峰时段。递归读子图层，覆盖额度条填充、扫光和卡片衬底。
        func motionKey(_ layer: CALayer) -> String? {
            if let key = layer.animationKeys()?.first(where: { $0.hasPrefix("fusion.") || $0 == "panel.refresh" }) {
                return key
            }
            for child in layer.sublayers ?? [] {
                if let key = motionKey(child) { return key }
            }
            return nil
        }
        func stationary(_ stage: String) -> Bool {
            guard isOpen, let layer = hoverPanelView.layer else { return fail("window missing at \(stage)") }
            hoverPanelView.layoutSubtreeIfNeeded()
            if let key = motionKey(layer) { return fail("\(key) at \(stage)") }
            let views = descendants(hoverPanelView)
            let labels = views.compactMap { $0 as? KimiAnimatedTokenLabel }
            guard clearOfEffects(), let daily = chart(), !daily.revealing, daily.growthProgress == 1,
                  views.compactMap({ $0 as? QuotaCycleChartCanvas }).allSatisfy({ !$0.revealing }),
                  !labels.isEmpty, labels.allSatisfy({ !$0.isAnimatingForTest && $0.stringValue == $0.accessibilityValue() })
            else { return fail("chart or reading at \(stage)") }
            if design == .moon {
                guard let section = arrangedContentViewsForTest.first as? MoonQuotaSection,
                      section.explanation.layer?.animation(forKey: "fusion.appear") == nil,
                      let moon = sky(), moon.lighting.phase == 1, moon.lighting.orbit == 1,
                      moon.shownRatio == section.readings.first?.quota.freshRatio,
                      section.readings.allSatisfy({ !$0.meter.revealing && $0.meter.shownRatio == $0.quota.freshRatio })
                else { return fail("moon or meter at \(stage)") }
            } else {
                guard let quota = arrangedContentViewsForTest.first as? QuotaSectionView, !quota.rows.isEmpty,
                      quota.rows.allSatisfy({ row in
                          guard let ratio = row.model.remainingRatio else { return false }
                          let width = row.progress.trackFrameForTest.width
                          return width > 0 && abs(row.progress.fillFrameForTest.width - width * ratio) < 0.01
                      }) else { return fail("quota bar at \(stage)") }
            }
            print("static", stage, "daily", daily.growthProgress, "labels", labels.count)
            return true
        }
        func checkOpening(_ name: String) -> Bool {
            guard stationary(name), frame(name) else { return false }
            let x = accents ? sky().flatMap(starX) : nil
            advance(0.08)
            guard stationary(name + "-mounted") else { return false }
            // 只改变当前预览视图的外观，复现挂窗后 AppKit 再次解析动态色并布局。
            let appearance = hoverPanelView.appearance
            let dark = hoverPanelView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            hoverPanelView.appearance = NSAppearance(named: dark ? .aqua : .darkAqua)
            applyBackgroundStyle()
            hoverPanelView.needsLayout = true
            advance(0.08)
            guard stationary(name + "-layout") else { return false }
            hoverPanelView.appearance = appearance
            advance(0.08)
            guard stationary(name + "-restored") else { return false }
            advance(PanelMotion.light)
            guard stationary(name + "-rest"), frame(name + "-rest") else { return false }
            if design == .moon, accents {
                guard let x, let end = sky().flatMap(starX), abs(x - end) < 0.5
                else { return fail("star moved at \(name)") }
            }
            return true
        }
        guard checkOpening("01-open") else { return false }
        // 通过设置页的「完成」动作触发整页过渡。开窗不再提供动画样本。
        showCardSettings()
        guard let editor = cardSettingsEditorForTest,
              let done = descendants(editor).compactMap({ $0 as? NSButton }).first(where: { $0.title == "完成" }),
              done.sendAction(done.action, to: done.target), !showingCardSettings,
              let first = chart(), first.revealing == !reduced else { return fail("settings return") }
        advance(0.08)
        let initialMoon = sky()
        let initialX = accents ? initialMoon.flatMap(starX) : nil
        let initialLight = initialMoon?.lighting
        let surfaces = arrangedContentViewsForTest.compactMap { ($0 as? PanelCardView)?.surface }
        let scales = surfaces.prefix(3).compactMap { $0.layer?.presentation()?.transform.m11 }
        advance(0.16)
        if accents {
            guard let card = briefCard(), let wave = PanelMotion.lightSample(card),
                  wave.opacity > 0.08, wave.position > 0.04, wave.position < 0.98 else { return fail("card light") }
            print("settings return", "surface scales", scales, "brief light", wave)
            if design == .moon {
                guard let moon = initialMoon, let a = initialLight, let x = initialX, let y = starX(moon),
                      y > x + 3, moon.lighting.rim > 0, moon.lighting.glow > 0,
                      moon.lighting.goldAngle > a.goldAngle, moon.lighting.silverAngle > a.silverAngle,
                      moon.shownRatio == (arrangedContentViewsForTest.first as? MoonQuotaSection)?.readings.first?.quota.freshRatio
                else { return fail("moon orbit, light or exact phase") }
                print("orbit", x, y, "rim", moon.lighting.rim, "halo", moon.lighting.glow)
            } else {
                guard scales.count >= 2, scales[0] > scales[1], scales[1] < 0.999,
                      surfaces.allSatisfy({ $0.superview?.layer?.presentation()?.transform.m11 ?? 1 == 1 })
                else { return fail("surface depth without moving controls") }
            }
        } else if !clearOfEffects() || initialLight.map({ $0.phase != 1 }) == true {
            return fail("decorative motion under accessibility preferences")
        }
        guard frame("02-growth") else { return false }
        advance(PanelMotion.light)
        guard clearOfEffects(), initialMoon.map({ $0.lighting.phase == 1 }) != false else { return fail("resting ornaments") }
        if let moon = initialMoon, accents {
            guard let finalX = starX(moon), let initialX, finalX > initialX + 22 else { return fail("stationary orbit endpoint") }
            print("resting star", finalX)
        }
        guard !first.revealing, frame("03-rest", check: design == .moon ? [details, range, refresh] : [refresh])
            else { return fail("settled panel") }
        guard let hover = button(design == .moon ? details : refresh),
              let enter = NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)
            else { return fail("hover control") }
        let prior = hover.frame
        hover.mouseEntered(with: enter)
        hover.updateLayer()
        guard let hoverColor = hover.layer?.backgroundColor,
              (hover.layer?.animation(forKey: "fusion.hover") != nil) == !reduced else { return fail("hover feedback") }
        // 在悬停途中模拟外观重解析为等透明度、不同 RGB 的颜色，不能残留旧插值。
        let resolved = NSColor(srgbRed: 0.13, green: 0.72, blue: 0.48, alpha: hoverColor.alpha)
        PanelMotion.tint(hover, resolved)
        guard hover.layer?.animation(forKey: "fusion.hover") == nil,
              hover.layer?.backgroundColor == resolved.cgColor else { return fail("stale hover after recoloring") }
        hover.updateLayer()
        guard hover.layer?.backgroundColor == hoverColor,
              hover.layer?.animation(forKey: "fusion.hover") == nil else { return fail("hover color restoration") }
        hover.isHighlighted = true
        hover.updateLayer()
        guard hover.frame == prior, hover.layer?.backgroundColor != hoverColor,
              (hover.layer?.animation(forKey: "fusion.hover") != nil) == !reduced
            else { return fail("press feedback") }
        hover.isHighlighted = false
        hover.mouseExited(with: enter)
        hover.updateLayer()
        // 明细动作由新按钮承接边框。独立测试无需重建的刷新按钮。
        guard let action = button(refresh) else { return fail("refresh button") }
        let actionFrame = action.frame
        action.isHighlighted = true
        action.isHighlighted = false
        if accents {
            var samples: [CGFloat] = []
            for _ in 0..<14 {
                advance(0.017)
                if let spot = PanelMotion.pressSample(action), spot.opacity > 0.1 { samples.append(spot.position) }
            }
            print("press rim inset", samples)
            guard let peak = samples.firstIndex(where: { $0 > 2.6 }),
                  let rebound = samples[peak...].firstIndex(where: { $0 < 0.65 }),
                  samples[rebound...].contains(where: { $0 > 1.15 && $0 < 2.2 }),
                  action.frame == actionFrame else { return fail("press did not damp or changed hit area") }
        } else if PanelMotion.pressSample(action) != nil { return fail("unwanted press") }
        // 在与系统按钮一致的动作上打断。明细共享夜空和日柱进度，经典折叠使用相反方向。
        let toggleID = design == .moon ? details : "kimi-heading-" + KimiPanelCardID.brief.title
        func sendToggle() -> Bool {
            guard let b = button(toggleID) else { return false }
            return b.sendAction(b.action, to: b.target)
        }
        func switchRange() -> Bool {
            guard let b = button(range) else { return false }
            return b.sendAction(b.action, to: b.target)
        }
        if design == .moon {
            guard switchRange(), switchRange(), chart()?.dayList.count == 30 else { return fail("range round trip") }
            advance(0.09)
        }
        guard let progress = chart()?.growthProgress else { return fail("missing daily chart") }
        guard sendToggle() else { return fail("first scene change") }
        if design == .moon {
            guard sky() === initialMoon, chart()?.growthProgress == progress, chart()?.revealing == !reduced
            else { return fail("interrupted sky or daily growth") }
        }
        advance(0.11)
        let outward = briefCard().flatMap(PanelMotion.lightSample)
        let pressed = button(toggleID).flatMap { design == .moon ? $0 : $0.superview }.flatMap(PanelMotion.pressSample)
        guard sendToggle(), let restored = chart(), let card = briefCard() else { return fail("reverse scene") }
        let start = PanelMotion.lightSample(card)
        let restart = button(toggleID).flatMap { design == .moon ? $0 : $0.superview }.flatMap(PanelMotion.pressSample)
        advance(0.10)
        let inward = PanelMotion.lightSample(card)
        if accents {
            guard let outward, let start, let inward, let pressed, let restart,
                  outward.opacity > 0.1, inward.opacity > 0.1,
                  abs(outward.position - start.position) < 0.045, abs(pressed.position - restart.position) < 0.35,
                  design == .moon ? inward.position < start.position : inward.position > start.position
            else { return fail("scene or press discontinuity") }
            print("reverse", outward, start, inward, "rim", pressed, restart, "daily", progress, restored.growthProgress)
        } else if outward != nil || start != nil || inward != nil { return fail("unwanted scene light") }
        advance(PanelMotion.light)
        guard clearOfEffects(), !restored.revealing else { return fail("scene did not settle") }
        if design == .moon {
            let width = button(range)?.bounds.width
            guard let more = button(details), window.makeFirstResponder(more),
                  let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
                    isARepeat: false, keyCode: 49) else { return fail("focus") }
            more.keyDown(with: key)
            guard button(details)?.title == "收起明细" else { return fail("keyboard disclosure") }
            advance(PanelMotion.move + 0.10)
            guard frame("04-detail", check: [details, range]), button(details)?.bounds.width == prior.width
                else { return fail("disclosure width") }
            for days in [7, 30, 7] {
                guard let action = button(range) else { return fail("range button") }
                action.performClick(nil)
                guard let daily = chart(), daily.dayList.count == days, daily.revealing == !reduced
                    else { return fail("fast range switch") }
            }
            advance(0.12)
            guard frame("05-range") else { return false }
            advance(PanelMotion.light)
            guard frame("06-seven", check: [range, details]), button(range)?.bounds.width == width
                else { return fail("range width") }
            // 直接派发按钮动作，避免 performClick 的原生按下等待吞掉同一事务内的反转。
            func pressDetails() -> Bool {
                guard let b = button(details) else { return false }
                return b.sendAction(b.action, to: b.target)
            }
            func arrow() -> CALayer? {
                button(details)?.subviews.compactMap { ($0 as? NSImageView)?.layer }.first
            }
            guard pressDetails(), button(details)?.title == "查看明细",
                  let closing = arrow(), (closing.animation(forKey: "fusion.turn") != nil) == !reduced,
                  pressDetails(), button(details)?.title == "收起明细", let reopened = arrow(),
                  reopened.animation(forKey: "fusion.turn") == nil
            else { return fail("reversal before the first frame") }
            guard pressDetails(), let moving = arrow() else { return fail("closing arrow") }
            advance(0.10)
            let shown = moving.presentation()?.transform
            let began = moving.animation(forKey: "fusion.turn")?.beginTime
            guard let change = button(range), change.sendAction(change.action, to: change.target),
                  let replacement = arrow(), replacement.animation(forKey: "fusion.turn")?.beginTime == began
            else { return fail("range switch interrupted the disclosure") }
            guard pressDetails(), button(details)?.title == "收起明细", let reversed = arrow()
            else { return fail("reverse disclosure") }
            let turn = reversed.animation(forKey: "fusion.turn") as? CAKeyframeAnimation
            if reduced {
                guard turn == nil else { return fail("reduced motion reversed arrow") }
            } else {
                guard let shown, let start = (turn?.values?.first as? NSValue)?.caTransform3DValue,
                      abs(shown.m12) > 0.05,
                      hypot(shown.m11 + start.m11, shown.m12 + start.m12) < 0.08
                else { return fail("opposite chevrons must meet at the visible angle") }
            }
            button(details)?.performClick(nil)
            guard button(details)?.title == "查看明细" else { return fail("close detail") }
        } else {
            let id = "kimi-heading-" + KimiPanelCardID.brief.title
            func toggle() -> Bool {
                guard let b = button(id) else { return false }
                return b.sendAction(b.action, to: b.target)
            }
            guard toggle(), chart() == nil, toggle(), chart() != nil,
                  button(id)?.layer?.animation(forKey: "fusion.turn") == nil
            else { return fail("heading reversed before first frame") }
            guard toggle(), let closing = button(id)?.layer else { return fail("heading arrow") }
            advance(0.08)
            let shown = closing.presentation()?.transform
            guard toggle(), let opened = button(id)?.layer else { return fail("heading reversal") }
            let turn = opened.animation(forKey: "fusion.turn") as? CAKeyframeAnimation
            if reduced {
                guard turn == nil else { return fail("reduced heading motion") }
            } else {
                guard let shown, shown.m12 < 0, let start = (turn?.values?.first as? NSValue)?.caTransform3DValue,
                      abs(atan2(start.m12, start.m11) - .pi / 2 - atan2(shown.m12, shown.m11)) < 0.08
                else { return fail("right and down chevrons must meet at the visible angle") }
            }
            button(id)?.performClick(nil)
            guard chart() == nil else { return fail("collapse") }
            button(id)?.performClick(nil)
            guard chart()?.revealing == !reduced else { return fail("expand") }
            advance(0.12)
            guard frame("04-expand") else { return false }
            // 周期选择的底色与点击区独立。在首帧前和行进途中分别反向。
            func tap(_ id: String) -> Bool {
                guard let b = button(id) else { return false }
                b.scrollToVisible(b.bounds)
                return b.sendAction(b.action, to: b.target)
            }
            let toolsID = "kimi-heading-" + KimiPanelCardID.tools.title
            func period() -> KimiPeriodSelector? {
                button("kimi-period-tools-1")?.superview as? KimiPeriodSelector
            }
            let month = "kimi-period-tools-2", week = "kimi-period-tools-1"
            guard tap(toolsID), let left = period()?.selectionX, tap(month), tap(week),
                  period()?.displayedX == left, tap(month), let right = period()?.selectionX, right > left
            else { return fail("period immediate reversal") }
            advance(0.08)
            guard let mid = period()?.displayedX, tap(week), let new = period(),
                  reduced ? new.displayedX == left : (mid > left && mid < right && abs(mid - new.displayedX) < 2)
            else { return fail("period visible reversal") }
            print("period", left, mid, new.displayedX, right)
            advance(PanelMotion.move + 0.04)
            guard new.displayedX == left, tap(toolsID) else { return fail("period did not settle") }
            if let daily = chart() { daily.scrollToVisible(daily.bounds) }
        }
        // 固定比较后重开，恢复的月面和额度条也须直接就位。
        let section = arrangedContentViewsForTest.first as? MoonQuotaSection
        if design == .moon {
            guard let section, let hero = section.readings.first else { return fail("moon reading") }
            let beforePin = section.explanation.stringValue
            guard hero.sendAction(hero.action, to: hero.target),
                  section.isComparisonPinned, hero.meter.revealing == accents,
                  beforePin == section.explanation.stringValue ||
                      (section.explanation.layer?.animation(forKey: "fusion.appear") != nil) == !reduced,
                  let moon = hero.moon, (moon.lighting.phase < 1) == accents else { return fail("pin lighting") }
        }
        // 在真实切换或展开的中途关闭，同时中断柱图和键盘读数过渡。
        guard design == .moon ? switchRange() : (sendToggle() && sendToggle()),
              let active = chart(), active.revealing == !reduced,
              let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 123) else { return fail("selection") }
        active.keyDown(with: key)
        let value = descendants(root).compactMap { $0 as? KimiAnimatedTokenLabel }.first
        guard value?.isAnimatingForTest == !reduced else { return fail("number transition") }
        if let refresh = button(refresh) { refresh.isHighlighted = true }
        close()
        guard !active.revealing, value?.isAnimatingForTest == false,
              section?.readings.first?.meter.revealing != true,
              section?.readings.first?.moon?.lighting.phase ?? 1 == 1 else { return fail("hidden animation") }
        guard clearOfEffects() else { return fail("ornaments after close") }
        for byHover in [false, true] {
            guard !isOpen else { return fail("close before reopen") }
            open(byHover)
            guard presentedByHover == byHover, checkOpening(byHover ? "08-hover" : "07-reopen") else { return fail("reopen") }
            if design == .moon, (arrangedContentViewsForTest.first as? MoonQuotaSection)?.isComparisonPinned != true {
                return fail("lost pinned comparison")
            }
            let reopenedMoon = sky()
            close()
            guard clearOfEffects(), reopenedMoon.map({ $0.lighting.phase == 1 }) != false else { return fail("active close") }
        }
        print("KimiUsage motion test: PASS", design.rawValue, "reduced", reduced)
        return true
    }
}
