import AppKit
import Foundation

// MARK: - 入口（支持 --once 命令行自检）

let cliArgs = CommandLine.arguments.dropFirst()
if cliArgs.contains("--help") {
    print("""
    KimiUsage — Kimi 用量菜单栏工具（无参数启动常驻应用）

    用法:
      --self-test        离线回归自检（只用临时数据，不读凭据、不联网）
      --tokens-once      只统计本地 token（不读凭据、不联网、不写缓存）
      --once             拉一次线上额度 + 本地统计后退出（读凭据、联网、可能续期并写缓存）
      --visual-preview…  原生面板离线预览（子选项见 docs/DEVELOPMENT.md）
      --help             显示本说明
    """)
    exit(0)
}
// 未知旗标一律拒绝：静默拉起常驻 GUI 会让用户无从察觉拼写错误
let knownLongFlags: Set<String> = ["--self-test", "--tokens-once", "--once", "--help"]
if let unknown = cliArgs.first(where: {
    $0.hasPrefix("--") && !knownLongFlags.contains($0) && !$0.hasPrefix("--visual-preview")
}) {
    fputs("KimiUsage: 未知参数 \(unknown)（--help 查看用法）\n", stderr)
    exit(2)
}

// 预览和自检应始终离线，冲突的模式不能静默进入真实读取或联网路径。
let selectedModes = knownLongFlags.filter { cliArgs.contains($0) }.count
    + (cliArgs.contains { $0.hasPrefix("--visual-preview") } ? 1 : 0)
if selectedModes > 1 {
    fputs("KimiUsage: 请只选择一种运行模式（--help 查看用法）\n", stderr)
    exit(2)
}

if cliArgs.contains("--self-test") {
    exit(KimiOfflineRegression.run())
}

private func tokenSummary(_ stat: TokenStat) -> String {
    "in=\(Fmt.tokens(stat.input)) out=\(Fmt.tokens(stat.output)) total=\(Fmt.tokens(stat.total))"
}

if cliArgs.contains("--tokens-once") {
    // 纯本地验收：不读凭据、不联网、不写扫描状态，打印分组和逐工具统计。
    let detailed = TokenAggregator.aggregateBothDetailed(persist: false)
    let diagnostics = detailed.scanDiagnostics
    diagnostics.forEach { print($0) }
    func printTokens(_ label: String, _ stats: (TokenStat, TokenStat, TokenStat)) {
        for (window, stat) in zip(["today", "7d", "30d"], [stats.0, stats.1, stats.2]) {
            print("\(label) \(window): \(tokenSummary(stat))")
        }
    }
    printTokens("work", detailed.work)
    printTokens("api", detailed.cli)
    for tool in detailed.tools where tool.installed || !tool.modelDays.isEmpty {
        let windows = tool.windows(now: detailed.asOf)
        if windows.month.total > 0 {
            printTokens(tool.id.displayName, windows)
        }
        if !tool.ok { print("\(tool.id.displayName): read failed") }
        if tool.id == .nowledge {
            let missing = tool.unreportedCalls(now: detailed.asOf)
            print("\(tool.id.displayName): built-in tasks only; unreported calls today=\(missing[0]) 7d=\(missing[1]) 30d=\(missing[2])")
        }
        if tool.id == .powerTools && tool.installed {
            print("Power Tools: direct API workers only. Translation, prediction and prompt enhancement excluded.")
        }
    }
    exit(diagnostics.isEmpty ? 0 : 1)
}

if cliArgs.contains("--once") {
    // 命令行自检模式：拉一次数据打印后退出
    let cred = CredStore.load()
    let group = DispatchGroup()
    // 网络回调来自不同线程，与 App 主路径同款经锁合并；避免 wait 超时后边写边读
    let onceLock = NSLock()
    var merged = UsageData()
    func applyResult(_ body: (inout UsageData) -> Void) {
        onceLock.lock()
        body(&merged)
        onceLock.unlock()
        group.leave()
    }
    if let key = cred.codeApiKey {
        group.enter()
        Fetcher.fetchCodeUsage(apiKey: key) { r in
            applyResult { $0.applyCodeUsage(r) }
        }
    } else { print("no kimiCode apiKey found") }
    if let token = cred.webToken {
        group.enter()
        Fetcher.fetchMonthUsageWithRetry(webToken: token) { r in
            applyResult { $0.applyMonthUsage(r) }
        }
    } else { print("no kimiWeb token found") }
    // 月度 401 时存在 刷新→重试 串行链（每段最长 15s），45s 内应全部返回
    let timedOut = group.wait(timeout: .now() + 45) == .timedOut
    onceLock.lock()
    let snapshot = merged
    onceLock.unlock()
    let detailed = TokenAggregator.aggregateBothDetailed()
    let diagnostics = detailed.scanDiagnostics
    diagnostics.forEach { print($0) }
    let now = Date()
    let five = UsageNumber.remaining(snapshot.fiveHourUsed, reset: snapshot.fiveHourReset, now: now)
    let month = UsageNumber.remaining(snapshot.monthUsed, reset: snapshot.monthReset, now: now)
    let bars = [("5H", snapshot.fiveHourUsed, snapshot.fiveHourReset),
                ("1M", snapshot.monthUsed, snapshot.monthReset)].map { label, used, reset in
        let line = StackImage.Line.quota(label: label, used: used, stale: false, reset: reset, now: now)
        return "\(line.label) \(line.value)"
    }
    print("menubar: " + bars.joined(separator: " / "))
    print("5h remaining=\(Fmt.pctLong(five)) reset=\(Fmt.dayTime(snapshot.fiveHourReset))")
    print("month remaining=\(Fmt.pctLong(month)) reset=\(Fmt.dayTime(snapshot.monthReset)) source=\(snapshot.monthSource?.rawValue ?? "--")")
    if let weekly = snapshot.sevenDayUsed {
        print("7d remaining=\(Fmt.pctLong(UsageNumber.remaining(weekly, reset: snapshot.sevenDayReset, now: now))) reset=\(Fmt.dayTime(snapshot.sevenDayReset))")
    }
    print("plan: \(snapshot.planName ?? "none")")
    let (tt, tw, tm) = detailed.work
    print("tokens today: \(tokenSummary(tt))")
    print("tokens 7d:    \(tokenSummary(tw))")
    print("tokens 30d:   \(tokenSummary(tm))")
    let (ct, cw, cm) = detailed.cli
    print("api tokens today: \(tokenSummary(ct))")
    print("api tokens 7d:    \(tokenSummary(cw))")
    print("api tokens 30d:   \(tokenSummary(cm))")
    if let e = snapshot.fiveHourError { print("5h error: \(e)") }
    if let e = snapshot.monthError { print("month error: \(e)") }
    if timedOut { fputs("KimiUsage --once: 等待网络结果超时（45s），以上为部分数据\n", stderr) }
    exit(timedOut || !snapshot.hasCompleteQuota || five == nil || month == nil || !diagnostics.isEmpty ? 1 : 0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)   // 不显示 Dock 图标
let delegate = AppDelegate()
app.delegate = delegate
app.run()
