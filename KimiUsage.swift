import Cocoa
import Foundation
import SQLite3
import CoreFoundation
import CryptoKit
import Darwin

enum UsageNumber {
    static func finite(_ value: Any?) -> Double? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let number = Double(trimmed), number.isFinite else { return nil }
            return number
        }
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let result = number.doubleValue
        return result.isFinite ? result : nil
    }

    static func remaining(_ used: Double?) -> Double? {
        used.map { max(0, min(1, 1 - $0)) }
    }

    static func remaining(_ used: Double?, reset: Date?, now: Date) -> Double? {
        if let reset, reset <= now { return nil }
        return remaining(used)
    }

    static func unitRatio(_ value: Any?) -> Double? {
        guard let number = finite(value), (0...1).contains(number) else { return nil }
        return number
    }
}

enum AtomicJSONFile {
    static func replace(_ data: Data, at path: String, mode: Int16? = nil) throws {
        let directory = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let existingMode = (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)
            .map { Int16(truncating: $0) }
        let requested = mode ?? existingMode ?? 0o600
        let safeMode = requested & 0o600 == 0 ? 0o600 : requested & 0o600
        let temp = directory + "/." + (path as NSString).lastPathComponent + "." + UUID().uuidString + ".tmp"
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var fdOpen = true
        var shouldRemove = true
        defer {
            if fdOpen { _ = close(fd) }
            if shouldRemove { _ = unlink(temp) }
        }
        var offset = 0
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < data.count {
                let count = write(fd, base.advanced(by: offset), data.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                guard count > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
                offset += count
            }
        }
        guard fchmod(fd, mode_t(safeMode)) == 0, fsync(fd) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard close(fd) == 0 else {
            fdOpen = false
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        fdOpen = false
        guard rename(temp, path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        shouldRemove = false
    }
}

/// One refresh at a time. A timer request during a refresh is dropped; manual requests coalesce
/// into at most one full follow-up round.
final class RefreshGate {
    private let lock = NSLock()
    private var active = false
    private var queuedManual = false

    func begin(manual: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !active else { if manual { queuedManual = true }; return false }
        active = true
        return true
    }

    /// Abandon an obsolete account round; its callbacks must not finish this gate.
    func reset() { lock.lock(); active = false; queuedManual = false; lock.unlock() }

    /// Returns true when the caller must immediately run the queued manual round.
    func finish() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if queuedManual { queuedManual = false; return true }
        active = false
        return false
    }
}

enum RefreshSchedule {
    static func shouldRunSlow(manual: Bool, lastAttempt: Date?, now: Date) -> Bool {
        manual || lastAttempt.map { now < $0 || now.timeIntervalSince($0) >= 300 } ?? true
    }
}

enum DataFreshness {
    static func updated(_ previous: Date?, succeeded: Bool, at: Date) -> Date? {
        succeeded ? at : previous
    }

    static func isStale(lastSuccess: Date?, hasData: Bool, now: Date, after: TimeInterval) -> Bool {
        guard hasData else { return false }
        guard let lastSuccess = lastSuccess else { return true }
        return now.timeIntervalSince(lastSuccess) > after
    }
}

/// Code 返回共享月度，Web 只在当轮 Code 缺少有效月度时补位。
enum MonthlySource: String { case code, web }

/// 日图覆盖口径：有记录的日期恒为已覆盖；缺键日只有在首轮扫描完成、本轮无失败来源
/// 且无个别文件失败时才可证为真实 0，否则缺失占位（数据不足），绝不补零伪装趋势。
/// 单文件失败不置错误、推进成功时间，但统计可能偏少，覆盖仍不完全。
enum DailyCoverage {
    static func scanDiagnostics(workError: String?, cliError: String?,
                                workFailedFiles: Int, cliFailedFiles: Int) -> [String] {
        var messages: [String] = []
        for (name, error, count) in [("work", workError, workFailedFiles), ("api", cliError, cliFailedFiles)] {
            if let error { messages.append("\(name) tokens error: \(error)") }
            if count > 0 {
                messages.append("\(name) tokens incomplete: failedFiles=\(count)（统计不完整）")
            }
        }
        return messages
    }

    static func missingDayCovered(scanCompleted: Bool, workError: String?, cliError: String?,
                                  workFailedFiles: Int = 0, cliFailedFiles: Int = 0) -> Bool {
        scanCompleted && workError == nil && cliError == nil
            && workFailedFiles == 0 && cliFailedFiles == 0
    }
}

/// status.json 写盘去重策略：内容指纹忽略轮询时间的自然前进，
/// 内容变化立即写入；内容不变时仅按心跳间隔（60s）降频写一次，保留诊断活性。
struct StatusWritePolicy {
    var lastWrite: Date?
    let heartbeatInterval: TimeInterval

    init(heartbeatInterval: TimeInterval = 60) {
        self.heartbeatInterval = heartbeatInterval
    }

    /// 只忽略成功时间的滚动，首次成功、错误、过期、额度数值和来源变化仍立即落盘。
    /// 比较用副本不参与实际写盘，写出的时间戳始终取最新快照。
    static func fingerprint(_ status: [String: Any]) throws -> Data {
        var fields = status
        fields.removeValue(forKey: "lastAttemptAt")
        if let times = fields["lastSuccessAt"] as? [String: String] {
            fields["lastSuccessAt"] = times.mapValues { !$0.isEmpty }
        }
        for window in ["month", "sevenDay"] {
            guard var details = fields[window] as? [String: Any],
                  let time = details["lastSuccessAt"] as? String else { continue }
            details["lastSuccessAt"] = !time.isEmpty
            fields[window] = details
        }
        return try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
    }

    /// 只判定本次是否需要写入；必须由调用方在原子写成功后调用 didWrite。
    /// 写盘失败不推进心跳，下一次渲染仍可补写。
    func shouldWrite(contentChanged: Bool, now: Date) -> Bool {
        let heartbeatDue = lastWrite.map { now < $0 || now.timeIntervalSince($0) >= heartbeatInterval } ?? true
        return contentChanged || heartbeatDue
    }

    mutating func didWrite(at now: Date) {
        lastWrite = now
    }
}

// MARK: - 凭证读取（与 Kimi 桌面端共用本地配置）

struct Credentials: Equatable {
    var codeApiKey: String?   // credentials.kimiCode.apiKey
    var webToken: String?     // credentials.kimiWeb.accessToken
}

enum CredStore {
    static let configPath = NSHomeDirectory()
        + "/Library/Application Support/kimi-desktop/daimon-share/daimon/config.json"

    // nil means the document could not be read or parsed, not a confirmed logout.
    static func load() -> Credentials {
        readSnapshot(at: configPath) ?? Credentials(codeApiKey: nil, webToken: nil)
    }

    static func readSnapshot(at path: String = configPath) -> Credentials? {
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cred = obj["credentials"] as? [String: Any] else { return nil }
        // A malformed subtree is not evidence that the user logged out.
        for key in ["kimiCode", "kimiWeb"] {
            if let value = cred[key], !(value is NSNull), !(value is [String: Any]) { return nil }
        }
        let code = cred["kimiCode"] as? [String: Any]
        let web = cred["kimiWeb"] as? [String: Any]
        for value in [code?["apiKey"], web?["accessToken"]] {
            if let value, !(value is NSNull), !(value is String) { return nil }
        }
        func nonempty(_ value: Any?) -> String? {
            guard let value = value as? String, !value.isEmpty else { return nil }
            return value
        }
        return Credentials(codeApiKey: nonempty(code?["apiKey"]), webToken: nonempty(web?["accessToken"]))
    }

    // Only rotations written by this process are proven to belong to the same login.
    private static let rotationLock = NSLock()
    private static var rotations: [String: String] = [:]
    private static var rotationOrder: [String] = []
    static func mergeOwnRotation(at path: String, expected: WebTokens,
                                 access: String, refresh: String?) throws -> (access: String, wrote: Bool) {
        rotationLock.lock(); defer { rotationLock.unlock() }
        let result = try mergeWebTokens(at: path, expected: expected, access: access, refresh: refresh)
        if result.wrote, expected.access != result.access {
            rotationOrder.removeAll { $0 == expected.access }
            rotationOrder.append(expected.access)
            rotations[expected.access] = result.access
            while rotationOrder.count > 32 {
                rotations.removeValue(forKey: rotationOrder.removeFirst())
            }
        }
        return result
    }
    static func isOwnRotation(from: String?, to: String?) -> Bool {
        guard let from, let to else { return false }
        rotationLock.lock(); defer { rotationLock.unlock() }
        var current = from
        var seen = Set<String>()
        while seen.insert(current).inserted, let next = rotations[current] {
            if next == to { return true }
            current = next
        }
        return false
    }

    struct WebTokens {
        var access: String
        var refresh: String
    }

    static func webTokens(at path: String) -> WebTokens? {
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let credentials = obj["credentials"] as? [String: Any],
              let web = credentials["kimiWeb"] as? [String: Any],
              let access = web["accessToken"] as? String, !access.isEmpty,
              let refresh = web["refreshToken"] as? String, !refresh.isEmpty else { return nil }
        return WebTokens(access: access, refresh: refresh)
    }

    /// Merge only rotated Kimi web credentials into the latest document. If the official client
    /// changed either auth field during the request, keep its values and return the fresh access token.
    static func mergeWebTokens(at path: String, expected: WebTokens,
                               access: String, refresh: String?, now: Date = Date()) throws -> (access: String, wrote: Bool) {
        // 跨进程互斥：App 与 --once CLI 可能并存，读-改-写窗口内互相覆盖会丢失刚轮换的凭据
        // （flock 失败不阻断合并，退化为无锁路径；close 时自动释放锁）
        let lockPath = (path as NSString).deletingLastPathComponent + "/.kimi-usage-cred.lock"
        let lockFD = open(lockPath, O_WRONLY | O_CREAT, mode_t(0o600))
        if lockFD >= 0 { _ = flock(lockFD, LOCK_EX) }
        defer { if lockFD >= 0 { close(lockFD) } }

        guard let data = FileManager.default.contents(atPath: path),
              var obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var credentials = obj["credentials"] as? [String: Any],
              var web = credentials["kimiWeb"] as? [String: Any],
              let latestAccess = web["accessToken"] as? String,
              let latestRefresh = web["refreshToken"] as? String else {
            throw NSError(domain: "KimiUsage.CredStore", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "credential document missing required Kimi web fields"])
        }
        guard latestAccess == expected.access, latestRefresh == expected.refresh else {
            return (latestAccess, false)
        }
        web["accessToken"] = access
        if let refresh = refresh, !refresh.isEmpty { web["refreshToken"] = refresh }
        web["updatedAt"] = ISO8601DateFormatter().string(from: now)
        credentials["kimiWeb"] = web
        obj["credentials"] = credentials
        let updated = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        try AtomicJSONFile.replace(updated, at: path)
        return (access, true)
    }
}

/// Main-thread account identity tracker. An unreadable file does not imply logout.
struct AccountScope {
    private(set) var credentials: Credentials?
    private(set) var generation = 0
    mutating func reconcile(_ next: Credentials?) -> Bool {
        guard let next, next != credentials else { return false }
        let old = credentials
        credentials = next
        if let old, old.codeApiKey == next.codeApiKey,
           CredStore.isOwnRotation(from: old.webToken, to: next.webToken) { return false }
        generation += 1
        return true
    }
}

// MARK: - 用量数据模型

struct ModelTokenStat {
    var input: Double = 0
    var output: Double = 0
    var total: Double { input + output }
}

struct TokenStat {
    var input: Double = 0    // 含缓存读取/创建的输入
    var output: Double = 0
    var models: [String: ModelTokenStat] = [:]
    var total: Double { input + output }
    var isEmpty: Bool { input == 0 && output == 0 }
}

struct UsageData {
    var fiveHourUsed: Double?      // 0..1
    var fiveHourReset: Date?
    var sevenDayUsed: Double?      // 0..1
    var sevenDayReset: Date?
    var monthUsed: Double?         // 0..1
    var monthReset: Date?
    var planName: String?          // 订阅套餐名（GetSubscription subscription.goods.title）
    var accountName: String?       // 登录账号昵称（GET /api/user name）
    var accountPhone: String?      // 仅接收打码后的手机号
    fileprivate var accountRead = false  // 成功的空资料也应替换上一轮，失败时保留旧资料
    var fiveHourError: String?
    var sevenDayError: String?
    var monthError: String?
    var monthSource: MonthlySource?
    /// 只给本轮 Code 请求标记可重试的传输异常，不从本地化的错误字符串猜测身份或数据错误。
    var transientCodeFailure = false
    // 会员响应与最终选用的月度额度来源相互独立。成功但无套餐时清除上次的名称。
    fileprivate(set) var subscriptionRead = false
    private(set) var lastCodeMonthReset: Date?  // 校验连续多次 Web 备援时保留 Code 确认的截止点
    private(set) var codeObservedAt: Date?  // 当轮 Code 响应到达时刻，独立于主线程排队时间
    var monthObservedAt: Date?   // 额度响应到达时间，不能被本机扫描或其他接口完成时间覆盖
    var workTokensError: String?   // Work 会话目录已安装但不可读（保留旧值、不推进成功时间）
    var cliTokensError: String?    // API 客户端部分或全部不可读（失败来源保留旧值）
    /// 个别会话文件读取不完整数（含计数异常）：仍推进成功时间，缺键日不证零、比较数据不足。
    var workTokensFailedFiles: Int = 0
    var cliTokensFailedFiles: Int = 0
    // v1.5 用量洞察：合并视图（Work + API 客户端）、逐日序列与逐工具贡献，同一扫描快照派生
    var mergedDays: TokenAggregator.ModelDays = [:]
    var daily: [String: [Double]] = [:]
    var tools: [TokenAggregator.ToolStats] = []
    /// 缓存命中卡装配快照（六源分子分母同源；nil = 慢轮未跑过）
    var cache: TokenAggregator.CacheSnapshot?
    /// 首轮本地扫描是否已完成：完成前缺失日一律视为覆盖未证实（数据不足），不得显示全零/持平
    var scanCompleted: Bool = false

    var hasCompleteQuota: Bool {
        fiveHourUsed != nil && monthUsed != nil && fiveHourError == nil && monthError == nil
    }

    mutating func applyStatistics(_ d: TokenAggregator.BothStats) {
        workTokensError = d.workError; cliTokensError = d.cliError
        workTokensFailedFiles = d.workFailedFiles; cliTokensFailedFiles = d.cliFailedFiles
        mergedDays = d.mergedDays; daily = d.daily; tools = d.tools; cache = d.cache
        scanCompleted = true
    }

    mutating func clearAccountData() {
        transientCodeFailure = false
        fiveHourUsed = nil; fiveHourReset = nil; fiveHourError = nil
        sevenDayUsed = nil; sevenDayReset = nil; sevenDayError = nil
        monthUsed = nil; monthReset = nil; monthError = nil
        monthSource = nil; monthObservedAt = nil; lastCodeMonthReset = nil; codeObservedAt = nil
        subscriptionRead = false; accountRead = false
        planName = nil; accountName = nil; accountPhone = nil
    }

    /// 对同一轮的 Code / Web 响应归并。月度用量、重置时间和采样时刻始终取自同一个来源。
    mutating func applyCodeUsage(_ result: UsageData, at observedAt: Date = Date()) {
        codeObservedAt = observedAt
        transientCodeFailure = result.transientCodeFailure
        fiveHourUsed = result.fiveHourUsed
        fiveHourReset = result.fiveHourReset
        fiveHourError = result.fiveHourError
        sevenDayUsed = result.sevenDayUsed
        sevenDayReset = result.sevenDayReset
        sevenDayError = result.sevenDayError
        if let reset = fiveHourReset, reset <= observedAt { fiveHourError = QuotaOverview.awaitingReset }
        if let reset = sevenDayReset, reset <= observedAt { sevenDayError = QuotaOverview.awaitingReset }
        mergeMonth(result, source: .code, at: observedAt)
    }

    mutating func applyMonthUsage(_ result: UsageData, at observedAt: Date = Date()) {
        subscriptionRead = result.subscriptionRead || result.monthError == nil || result.planName != nil
        planName = result.planName
        mergeMonth(result, source: .web, at: observedAt)
    }

    mutating func acceptSubscription(_ round: UsageData, signedIn: Bool) {
        if !signedIn || round.subscriptionRead { planName = signedIn ? round.planName : nil }
    }

    /// 缺截止时间仍可展示比例。已到期的响应只能提示等待，不能抢占另一个有效来源。
    private mutating func mergeMonth(_ result: UsageData, source: MonthlySource, at observed: Date) {
        let elapsed = result.monthReset.map { $0 <= observed } ?? false
        if source == .code, let reset = result.monthReset, reset > observed {
            // 本轮即使比例非法，仍可用服务端明确给出的未来截止点排除错期的会员余额。
            // 只有接纳有效 Code 读数时才会把它写入跨轮校验的状态。
            lastCodeMonthReset = reset
            if monthSource == .web, !Self.samePeriod(monthReset, reset) {
                monthSource = nil; monthUsed = nil; monthReset = nil; monthObservedAt = nil
                monthError = "月度重置时间不一致"
            }
        }
        guard !elapsed, result.monthError == nil,
              let used = result.monthUsed, (0...1).contains(used) else {
            if monthSource == nil {
                if elapsed { monthReset = result.monthReset }
                // 等待重置优先。两端都失败时固定展示会员接口的登录/网络提示，不受返回顺序影响。
                if monthReset != nil {
                    monthError = QuotaOverview.awaitingReset
                } else if source == .web || monthError == nil {
                    monthError = result.monthError ?? "未返回月度总额"
                }
            }
            return
        }
        if source == .web {
            if monthSource == .code, monthReset.map({ $0 > observed }) ?? true { return }
            if let reset = lastCodeMonthReset, reset > observed, !Self.samePeriod(result.monthReset, reset) {
                monthError = "月度重置时间不一致"
                return
            }
        }
        setMonth(result, source: source, at: observed)
    }

    private static func samePeriod(_ web: Date?, _ code: Date) -> Bool {
        web.map { abs($0.timeIntervalSince(code)) <= 2 } ?? false
    }

    private mutating func setMonth(_ result: UsageData, source: MonthlySource, at observedAt: Date) {
        monthUsed = result.monthUsed
        monthReset = result.monthReset
        monthError = nil
        if source == .code, let reset = monthReset { lastCodeMonthReset = reset }
        monthSource = source
        monthObservedAt = observedAt
    }

    /// 只接受本轮新额度。快轮缺月度时允许已确认的 Web 备援等到下个慢轮，不刷新其成功时间。
    mutating func acceptMonth(_ round: UsageData, includeWeb: Bool) {
        if let source = round.monthSource, let observed = round.monthObservedAt {
            if source == .web {
                guard includeWeb else { return }
                if let reset = lastCodeMonthReset, reset > observed, !Self.samePeriod(round.monthReset, reset) {
                    monthError = "月度重置时间不一致"
                    return
                }
            }
            setMonth(round, source: source, at: observed)
        } else if !includeWeb && monthSource == .web {
            if let reset = round.lastCodeMonthReset, !Self.samePeriod(monthReset, reset) {
                monthError = "月度重置时间不一致"
            }
        } else {
            monthError = round.monthError
            if monthUsed == nil { monthReset = round.monthReset }
        }
    }

    /// 额度和历史异步到达。新鲜、同周期且数值相符的 Code 观测无需在每轮轮询时闪回「上次记录」。
    func matchesMonthlyRecord(_ record: QuotaCycleRecord?, freshSince: Date) -> Bool {
        guard let record, monthSource == .code, monthError == nil,
              let observed = monthObservedAt, observed >= freshSince, record.lastObservedAt >= freshSince,
              let reset = monthReset, let used = monthUsed else { return false }
        return record.matchesReset(reset) && abs(record.lastObservedUsedPercent - used * 100) < 1e-9
    }
}

enum ScanStateFile {
    static func encoded<T: Encodable>(_ state: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(state)
    }

    /// Content-stable cache persistence: unchanged bytes are not rewritten.
    @discardableResult
    static func writeIfChanged(_ data: Data, to path: String) throws -> Bool {
        if let old = FileManager.default.contents(atPath: path), old == data { return false }
        try AtomicJSONFile.replace(data, at: path)
        return true
    }
}

// MARK: - 本地会话 token 统计（增量扫描 daimon wire.jsonl）
//
// 能耗优化（2026-09-15）：旧实现每 60s 全量读全部 jsonl（当时约 891 个文件 / 583MB），
// 单次扫描 ~17s CPU，常驻每天烧掉数小时 CPU。现改为增量扫描：
// 每个文件记录字节偏移 + 按日（本地时区 yyyy-MM-dd）聚合的 input/output，
// 持久化到 ~/Library/Application Support/KimiUsage/scan-state.json；
// 每次刷新未变化的文件只做一次 stat，有追加才读增量字节，
// 今日/近7天/近30天窗口由按日聚合即时求和（与旧逻辑等值）。

enum TokenAggregator {
    static let sessionsRoot = NSHomeDirectory()
        + "/Library/Application Support/kimi-desktop/daimon-share/daimon/runtime/kimi-code/home/sessions"
    // API 客户端会话目录：独立 Kimi Code CLI + Proma / Claude Code（Claude SDK 可混接多家 API）
    // 注意：Proma 会话日志位置两度迁移：sdk-config/projects →（≈2026-07）sdk-config/sessions →（≈2026-08-26）agent-sessions
    //（2026-10-09 实测：sdk-config/sessions 与 agent-sessions 是同一批会话的并行双写——
    //  近 40 天所有 Kimi 会话 workspace 两侧全有，简单会话数值完全一致、重会话 sdk 侧
    //  多记子请求/续写调用；两者都扫会双算，近 40 天多记 226.8M。只取 agent-sessions，
    //  与 Token Monitor 的 proma 来源同款口径；sdk 侧 08-26 前独有历史在 30 天窗口外）
    static let apiSessionsRoots = [
        NSHomeDirectory() + "/.kimi-code/sessions",
        NSHomeDirectory() + "/.proma/sdk-config/projects",
        NSHomeDirectory() + "/.proma/agent-sessions",
        NSHomeDirectory() + "/.claude/projects"
    ]

    typealias ModelDays = [String: [String: [Double]]]  // day -> model -> [input, output]
    /// 平行缓存明细（day -> model -> [cacheRead, cacheCreation]）：只增不改，
    /// 绝不参与 days/modelDays 的既有 input/output 累加（用量数字零改动红线）。
    typealias CacheDays = [String: [String: [Double]]]

    // days 保留用于兼容旧缓存与对账；modelDays 是窗口汇总和模型明细的共同数据源。
    // cacheDays 是同名聚合趟内的平行缓存明细：旧 JSON 缺字段按空值起（revision bump 后自然重建）。
    struct FileScanState: Codable {
        var offset: UInt64 = 0
        var days: [String: [Double]] = [:]
        var modelDays: ModelDays = [:]
        var cacheDays: CacheDays = [:]
        /// 已出现 usage.record 的 Work 文件，在追加后重扫以重新匹配镜像。
        var preferUsageRecord: Bool = false
        var scanRevision: Int? = nil
        /// 已聚合日键的时区。每个文件独立记录，读取失败时保留旧标记，恢复后仍需重新归日。
        var dayTimeZoneID: String?
        /// 文件未增长或无法取得 inode 时，mtime 变化触发重扫。
        var mtime: Date? = nil
        /// rename / 原子替换导致文件身份变化时重扫。CLI 在原文件变长时还要核对已读前缀。
        var inode: UInt64? = nil
        var consumedDigest: Data?
        var invalidCountsDay: String?

        init() {}

        // 旧缓存 JSON 没有 cacheDays 键：合成 Decodable 会因缺键抛错并连带丢弃整个 ScanState
        // （Hermes/ZCode 历史快照随之丢失），因此显式解码并把缺字段按空值起。
        private enum CodingKeys: String, CodingKey {
            case offset, days, modelDays, cacheDays, preferUsageRecord, scanRevision, dayTimeZoneID, mtime, inode
            case consumedDigest, invalidCountsDay
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            offset = try c.decodeIfPresent(UInt64.self, forKey: .offset) ?? 0
            days = try c.decodeIfPresent([String: [Double]].self, forKey: .days) ?? [:]
            modelDays = try c.decodeIfPresent(ModelDays.self, forKey: .modelDays) ?? [:]
            cacheDays = try c.decodeIfPresent(CacheDays.self, forKey: .cacheDays) ?? [:]
            preferUsageRecord = try c.decodeIfPresent(Bool.self, forKey: .preferUsageRecord) ?? false
            scanRevision = try c.decodeIfPresent(Int.self, forKey: .scanRevision) ?? nil
            dayTimeZoneID = try c.decodeIfPresent(String.self, forKey: .dayTimeZoneID)
            mtime = try c.decodeIfPresent(Date.self, forKey: .mtime) ?? nil
            inode = try c.decodeIfPresent(UInt64.self, forKey: .inode) ?? nil
            consumedDigest = try c.decodeIfPresent(Data.self, forKey: .consumedDigest)
            invalidCountsDay = try c.decodeIfPresent(String.self, forKey: .invalidCountsDay)
        }
    }
    struct ScanState: Codable {
        var work: [String: FileScanState] = [:]   // Kimi Work 本地会话
        var cli: [String: FileScanState] = [:]    // API 客户端（仅 Kimi 模型）
        var hermes: HermesState?                  // hermes（sqlite 快照差分）
        var godwitModelDays: ModelDays?
        var powerToolsModelDays: ModelDays?
        var nowledge: NowledgeUsageReader.Snapshot?
        var zcodeDays: [String: [Double]]?         // 最近一次成功快照（兼容旧调用）
        var zcodeModelDays: ModelDays?             // 同一快照的模型维度
    }
    /// hermes session_model_usage 是 (session,model,...) 级累计行：rows 存上次快照，
    /// 每次刷新做差，delta 按行的 last_seen 归入该 row 自己的 days。
    /// rowDays 分行保存，键变化/行删除时同步撤掉旧贡献，避免换 key 后新行全量回填造成双算。
    struct HermesState: Codable {
        var rows: [String: [Double]] = [:]                 // rowKey -> [累计input, 累计output]
        var rowDays: [String: [String: [Double]]] = [:]    // rowKey -> dayKey -> [input, output]
        /// 平行缓存明细（缓存命中卡）：rowKey -> [累计cacheRead, 累计cacheWrite] 与按日贡献。
        /// 与 rows/rowDays 同一扫描趟、同一差分语义；旧 JSON 缺字段按空值起，input 快照不受影响。
        var rowCache: [String: [Double]] = [:]
        var rowCacheDays: [String: [String: [Double]]] = [:]

        private enum CodingKeys: String, CodingKey { case rows, rowDays, rowCache, rowCacheDays }
        init() {}
        // 同 FileScanState：旧 JSON 缺缓存字段按空值起，不得让整份 ScanState 解码失败。
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            rows = try c.decodeIfPresent([String: [Double]].self, forKey: .rows) ?? [:]
            rowDays = try c.decodeIfPresent([String: [String: [Double]]].self, forKey: .rowDays) ?? [:]
            rowCache = try c.decodeIfPresent([String: [Double]].self, forKey: .rowCache) ?? [:]
            rowCacheDays = try c.decodeIfPresent([String: [String: [Double]]].self, forKey: .rowCacheDays) ?? [:]
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(rows, forKey: .rows)
            try c.encode(rowDays, forKey: .rowDays)
            try c.encode(rowCache, forKey: .rowCache)
            try c.encode(rowCacheDays, forKey: .rowCacheDays)
        }
        var days: [String: [Double]] {
            var total: [String: [Double]] = [:]
            for days in rowDays.values {
                for (day, v) in days {
                    var a = total[day] ?? [0, 0]
                    a[0] += v[0]; a[1] += v[1]
                    total[day] = a
                }
            }
            return total
        }
        var modelDays: ModelDays {
            var result: ModelDays = [:]
            for (key, days) in rowDays {
                let fields = key.split(separator: "|", omittingEmptySubsequences: false)
                let model = fields.count > 1 ? TokenAggregator.normalizedModel(String(fields[1])) : "未知模型"
                for (day, value) in days {
                    var current = result[day]?[model] ?? [0, 0]
                    current[0] += value[0]; current[1] += value[1]
                    result[day, default: [:]][model] = current
                }
            }
            return result
        }
        /// 平行缓存明细的按日 × 模型视图（镜像 modelDays，同一套 key 解析与模型归一）。
        var cacheModelDays: CacheDays {
            var result: CacheDays = [:]
            for (key, days) in rowCacheDays {
                let fields = key.split(separator: "|", omittingEmptySubsequences: false)
                let model = fields.count > 1 ? TokenAggregator.normalizedModel(String(fields[1])) : "未知模型"
                for (day, value) in days {
                    var current = result[day]?[model] ?? [0, 0]
                    current[0] += value[0]; current[1] += value[1]
                    result[day, default: [:]][model] = current
                }
            }
            return result
        }
        /// 裁剪窗口外日贡献与平行缓存明细，保留行累计快照（重装后可继续差分）。
        mutating func pruneDays(cutoffKey: String) {
            rowDays = rowDays.mapValues { $0.filter { $0.key >= cutoffKey } }
            rowCacheDays = rowCacheDays.mapValues { $0.filter { $0.key >= cutoffKey } }
        }
    }

    // v6：增加按天按模型聚合并重建文件缓存；保留旧 Hermes / ZCode 快照。
    static let statePath = NSHomeDirectory()
        + "/Library/Application Support/KimiUsage/scan-state-v6.json"
    private static var state: ScanState?
    private static let lock = NSLock()

    // 只关心近 30 天窗口，日聚合保留 31 天余量
    private static let retainSeconds: TimeInterval = 31 * 86400

    // 扫描身份指纹键组：fileIdentifier（inode）自 macOS 13.3 起提供，而部署目标是 13.0；
    // 更低版本系统取不到 inode（提取处同步门控返回 nil）→ 自动退回 mtime+size 语义，
    // 与 inode 引入前的行为一致。同一次 stat 取得，零额外 I/O。
    private static let scanResourceKeys: [URLResourceKey] = {
        if #available(macOS 13.3, *) {
            return [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .fileIdentifierKey]
        }
        return [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
    }()
    /// 键集合与键组同源；resourceValues(forKeys:) 每文件调用，集合预先构造避免热路径重复分配。
    private static let scanResourceKeySet = Set(scanResourceKeys)

    // inode 指纹门控：不可得时 scan 回退为 mtime 整体复位（3023285 语义：替换必重扫，
    // 接受追加全量重扫的能耗代价，正确性与已审基线一致）。--self-test 经 override 在
    // 13.3+ 二进制内模拟 13.0-13.2 回退分支（SIM 段），双分支语义在任意系统段都有
    // 真实执行锁定，解除旧版回退分支「更长替换漏检 → 自检必败 → 更新死锁」。
    // 注意：勿在真实 13.0-13.2 系统上置 true——gate=true 而 inode=nil 是错配态
    // （只影响测试断言选支；扫描行为以局部 inodeAvailable = inode != nil 为准）。
    static var fileIdentifierGateOverride: Bool?
    static var inodeGateAvailable: Bool {
        if let overridden = fileIdentifierGateOverride { return overridden }
        if #available(macOS 13.3, *) { return true }
        return false
    }

    /// 纯函数、线程安全且不受非公历日历（如佛历/和历）影响的日键（yyyy-MM-dd）；
    /// 始终采用传入日历的实时时区（默认当前系统时区），保证字典序可与 cutoffKey 直接比较。
    static func dayString(from date: Date, calendar: Calendar = .current) -> String {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let c = gregorian.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Claude SDK / ZCode 可混接多家 API，按 model 字段甄别 Kimi。
    /// 缺失模型默认不归属；可信 Kimi Code 目录的旧格式由调用方单独放行。
    static func isKimiModel(_ model: String?) -> Bool {
        guard let m = model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !m.isEmpty else { return false }
        if m.contains("kimi") || m.contains("moonshot") { return true }
        return m.hasPrefix("k") && m.count > 1 && m[m.index(after: m.startIndex)].isNumber
    }

    static func normalizedModel(_ model: String?) -> String {
        var name = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name.lowercased().hasPrefix("kimi-code/") {
            name = String(name.dropFirst("kimi-code/".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let known = ["k3.1-pro", "k3-256k", "k3", "kimi-for-coding"]
        if known.contains(name.lowercased()) { return name.lowercased() }
        return name.isEmpty ? "未知模型" : name
    }

    static func modelDisplayName(_ model: String) -> String {
        let name = normalizedModel(model)
        switch name {
        case "k3.1-pro": return "K3.1 Pro"
        case "k3-256k": return "K3-256k"
        case "k3": return "K3"
        case "kimi-for-coding": return "Kimi for Coding"
        default: return name
        }
    }

    /// JSON 解码允许任意长度的数组，但统计值必须成对。只重建受影响的文件或行，
    /// 不让一处残缺的缓存导致下标越界，也不丢掉其他来源的历史增量。
    static func decodedState(_ data: Data) throws -> ScanState {
        var result = try JSONDecoder().decode(ScanState.self, from: data)
        func validPair(_ pair: [Double]) -> Bool {
            pair.count == 2 && pair.allSatisfy { $0 >= 0 && $0.isFinite }
        }
        func valid(_ pairs: [String: [Double]]) -> Bool {
            pairs.values.allSatisfy(validPair)
        }
        func intact(_ file: FileScanState) -> Bool {
            valid(file.days) && file.modelDays.values.allSatisfy(valid) && file.cacheDays.values.allSatisfy(valid)
        }
        result.work = result.work.filter { intact($0.value) }
        result.cli = result.cli.filter { intact($0.value) }
        if var hermes = result.hermes {
            // 累计基线与按日贡献必须一起复位，否则下次求差会漏计或双计。
            var invalid = Set<String>()
            for rows in [hermes.rows, hermes.rowCache] {
                for (key, pair) in rows where !validPair(pair) { invalid.insert(key) }
            }
            for rows in [hermes.rowDays, hermes.rowCacheDays] {
                for (key, days) in rows where !valid(days) { invalid.insert(key) }
            }
            for key in invalid {
                hermes.rows[key] = nil; hermes.rowDays[key] = nil
                hermes.rowCache[key] = nil; hermes.rowCacheDays[key] = nil
            }
            result.hermes = hermes
        }
        if result.godwitModelDays?.values.allSatisfy(valid) == false { result.godwitModelDays = nil }
        if result.powerToolsModelDays?.values.allSatisfy(valid) == false { result.powerToolsModelDays = nil }
        if let snapshot = result.nowledge, !snapshot.models.values.allSatisfy(valid)
            || snapshot.unreported.values.contains(where: { $0 < 0 }) { result.nowledge = nil }
        if let days = result.zcodeDays, !valid(days) { result.zcodeDays = nil }
        if let days = result.zcodeModelDays, !days.values.allSatisfy(valid) {
            result.zcodeModelDays = nil  // 仍有合法旧版总量时沿用「未知模型」回退。
        }
        return result
    }

    private static func loadState() -> ScanState {
        if let s = state { return s }
        if let data = FileManager.default.contents(atPath: statePath),
           let s = try? decodedState(data) {
            state = s
            return s
        }
        // 保留旧缓存；文件通过 scanRevision 全量重建，sqlite 快照继续增量对账。
        let oldPath = statePath.replacingOccurrences(of: "scan-state-v6.json", with: "scan-state-v5.json")
        let s = (FileManager.default.contents(atPath: oldPath)).flatMap { try? decodedState($0) } ?? ScanState()
        state = s
        return s
    }

    private static func saveState(_ s: ScanState) {
        do { try ScanStateFile.writeIfChanged(ScanStateFile.encoded(s), to: statePath) }
        catch { NSLog("[KimiUsage] scan cache save failed: %@", error.localizedDescription) }
    }

    /// 双路统计 + 失败面：work/cli 各自的错误（已安装来源部分或全部不可读时非 nil）。
    /// mergedDays / daily / tools 为 v1.5 用量洞察的合并视图：与 work+cli 同一扫描快照派生，
    /// 逐工具窗口之和 = 合并总量（原始精度）。
    struct BothStats {
        // 仅命令行分来源取窗口。两个来源沿用扫描时刻，避免跨午夜。
        let asOf: Date
        let workDays: ModelDays
        let cliDays: ModelDays
        var work: (TokenStat, TokenStat, TokenStat) { statWindows(workDays, now: asOf) }
        var cli: (TokenStat, TokenStat, TokenStat) { statWindows(cliDays, now: asOf) }
        var workError: String?
        var cliError: String?
        /// 个别会话文件读取不完整数（>0 = 该来源覆盖不完全：不报错、推进成功时间，
        /// 但缺键日不证零、比较条显示数据不足）
        var workFailedFiles: Int
        var cliFailedFiles: Int
        var mergedDays: ModelDays
        var daily: [String: [Double]]
        var tools: [ToolStats]
        /// 缓存命中卡装配快照（逐源；zcode 缓存读取失败 → 该源 (input, cache) 同退）
        var cache: CacheSnapshot

        var scanDiagnostics: [String] {
            DailyCoverage.scanDiagnostics(workError: workError, cliError: cliError,
                                          workFailedFiles: workFailedFiles, cliFailedFiles: cliFailedFiles)
        }
    }

    static func aggregateBothDetailed(persist: Bool = true) -> BothStats {
        lock.lock(); defer { lock.unlock() }
        var st = loadState()
        let calendar = Calendar.current
        let workScan = scan(roots: [sessionsRoot], kimiOnly: false, calendar: calendar, into: &st.work)
        let cliScan = scan(roots: apiSessionsRoots, kimiOnly: true, calendar: calendar, into: &st.cli)
        var hermesOK: Bool?   // nil = 未安装（state.db 不存在），不算失败
        let hermesInstalled = FileManager.default.fileExists(atPath: hermesDBPath)
        if hermesInstalled {
            hermesOK = scanHermes(into: &st)
        }
        var zcodeOK: Bool?    // nil = 未安装（db.sqlite 不存在），不算失败
        // 一次事务配对读取 ZCode 用量和缓存。用量失败时沿用旧贡献，缓存卡排除该来源。
        var zcodeCacheDays: CacheDays?
        if FileManager.default.fileExists(atPath: zcodeDBPath) {
            let snapshot = readZCodeSnapshot(into: &st, at: zcodeDBPath, now: Date())
            zcodeOK = snapshot.ok
            zcodeCacheDays = snapshot.cache
        }
        let aggNow = Date()
        let cutoffKey = dayString(from: aggNow.addingTimeInterval(-retainSeconds))
        st.zcodeDays = st.zcodeDays?.filter { $0.key >= cutoffKey }
        st.zcodeModelDays = st.zcodeModelDays?.filter { $0.key >= cutoffKey }
        if !hermesInstalled, var hermesSnapshot = st.hermes {
            // 卸载后不再扫描：行累计快照保留（重装可续差分），过期日贡献与缓存明细随窗口裁剪
            hermesSnapshot.pruneDays(cutoffKey: cutoffKey)
            st.hermes = hermesSnapshot
        }
        let clients = readClients(home: NSHomeDirectory(), state: &st,
                                  cutoff: aggNow.addingTimeInterval(-retainSeconds), now: aggNow)
        let installedClients = clients.filter { $0.tool.installed }
        state = st
        if persist { saveState(st) }
        // 旧缓存没有模型维度时保留总量并归入未知模型；数据库恢复后会自动替换为真实模型。
        let zcodeModels = st.zcodeModelDays ?? (st.zcodeDays ?? [:]).mapValues { ["未知模型": $0] }
        let hermesModelDays = st.hermes?.modelDays ?? [:]
        let extraModels = mergeSourceModelDays(hermesModelDays, zcodeModels)
        // 单趟分区：work / cli 各自只扫一遍文件字典，同时产出逐工具 modelDays、cacheDays 与全量窗口输入。
        let workPartition = partitionFileDays(st.work, partitions: [
            (id: .work, roots: [sessionsRoot])
        ])
        let cliPartition = partitionFileDays(st.cli, partitions: [
            (id: .cli, roots: [apiSessionsRoots[0]]),
            (id: .proma, roots: Array(apiSessionsRoots[1...2])),
            (id: .claude, roots: [apiSessionsRoots[3]])
        ])
        let workToolModelDays = workPartition.toolModelDays[.work] ?? [:]
        let workToolCacheDays = workPartition.toolCacheDays[.work] ?? [:]
        let cliToolModelDays = cliPartition.toolModelDays[.cli] ?? [:]
        let cliToolCacheDays = cliPartition.toolCacheDays[.cli] ?? [:]
        let promaToolModelDays = cliPartition.toolModelDays[.proma] ?? [:]
        let promaToolCacheDays = cliPartition.toolCacheDays[.proma] ?? [:]
        let claudeToolModelDays = cliPartition.toolModelDays[.claude] ?? [:]
        let claudeToolCacheDays = cliPartition.toolCacheDays[.claude] ?? [:]
        // v1.5 用量洞察：逐工具贡献（Work + 各类 API 客户端），与上方窗口同一扫描快照。
        var tools: [ToolStats] = [
            fileToolStats(id: .work, roots: [sessionsRoot], okRoots: workScan.okRoots, modelDays: workToolModelDays),
            fileToolStats(id: .cli, roots: [apiSessionsRoots[0]], okRoots: cliScan.okRoots, modelDays: cliToolModelDays),
            fileToolStats(id: .proma, roots: Array(apiSessionsRoots[1...2]), okRoots: cliScan.okRoots, modelDays: promaToolModelDays),
            fileToolStats(id: .claude, roots: [apiSessionsRoots[3]], okRoots: cliScan.okRoots, modelDays: claudeToolModelDays)
        ]
        if hermesOK != nil {
            tools.append(ToolStats(id: .hermes, modelDays: hermesModelDays,
                                   installed: true, ok: hermesOK == true))
        } else if let cached = uninstalledCacheTool(id: .hermes, modelDays: hermesModelDays) {
            tools.append(cached)
        }
        if zcodeOK != nil {
            tools.append(ToolStats(id: .zcode, modelDays: zcodeModels, installed: true, ok: zcodeOK == true))
        } else if let cached = uninstalledCacheTool(id: .zcode, modelDays: zcodeModels) {
            tools.append(cached)
        }
        tools.append(contentsOf: clients.map(\.tool))
        var mergedDays: ModelDays = [:]
        for tool in tools { mergeModelDays(into: &mergedDays, from: tool.modelDays) }
        // 缓存命中卡 v2（各源分别配对）：文件源按 root 分区（与 fileToolStats 同款前缀规则），
        // 分子 cacheDays 与分母 modelDays 同区拆，防来源行分子分母错位；Hermes 来自同一段行
        // 快照；ZCode 缓存读取失败 → 该源 (input, cache) 同退（整体缺席，不静默造 0）。
        // 「整体」= 保留源合并，数学与 v1 全源合并一致（self-test 有 parity 断言）。
        var cacheSources: [CacheSnapshot.SourcePair] = [
            CacheSnapshot.SourcePair(id: .work, modelDays: workToolModelDays, cacheDays: workToolCacheDays),
            CacheSnapshot.SourcePair(id: .cli, modelDays: cliToolModelDays, cacheDays: cliToolCacheDays),
            CacheSnapshot.SourcePair(id: .proma, modelDays: promaToolModelDays, cacheDays: promaToolCacheDays),
            CacheSnapshot.SourcePair(id: .claude, modelDays: claudeToolModelDays, cacheDays: claudeToolCacheDays),
            CacheSnapshot.SourcePair(id: .hermes, modelDays: hermesModelDays,
                                     cacheDays: st.hermes?.cacheModelDays ?? [:])
        ]
        if let zcodeCacheDays {
            cacheSources.append(CacheSnapshot.SourcePair(id: .zcode, modelDays: zcodeModels,
                                                         cacheDays: zcodeCacheDays))
        }
        for client in clients {
            if let cache = client.cache {
                cacheSources.append(.init(id: client.tool.id, modelDays: client.tool.modelDays, cacheDays: cache))
            }
        }
        let cacheSnapshot = assembleCacheSnapshot(sources: cacheSources)
        var cliAllModelDays = cliPartition.allModelDays
        mergeModelDays(into: &cliAllModelDays, from: extraModels)
        for client in clients { mergeModelDays(into: &cliAllModelDays, from: client.tool.modelDays) }
        return BothStats(
            asOf: aggNow, workDays: workPartition.allModelDays, cliDays: cliAllModelDays,
            workError: sourceError(installed: workScan.installed, enumerated: workScan.enumerated, hermesOK: nil),
            cliError: sourceError(installed: cliScan.installed + installedClients.count,
                                  enumerated: cliScan.enumerated + installedClients.filter { $0.tool.ok }.count,
                                  hermesOK: hermesOK, zcodeOK: zcodeOK, apiTools: tools),
            workFailedFiles: workScan.failedFiles,
            cliFailedFiles: cliScan.failedFiles,
            mergedDays: mergedDays,
            daily: dailyTotals(mergedDays),
            tools: tools,
            cache: cacheSnapshot)
    }

    static func mergeModelDays(into target: inout ModelDays, from source: ModelDays) {
        // 在聚合边界归一，也兼容旧缓存里的提供商前缀，不必重建 API 来源；
        // removeValue 移出内层字典避免 Swift Dictionary Copy-on-Write 重复拷贝。
        for (day, models) in source {
            guard !models.isEmpty else { continue }
            var dayBucket = target.removeValue(forKey: day) ?? [:]
            for (rawModel, value) in models {
                let model = normalizedModel(rawModel)
                if dayBucket[model] != nil {
                    dayBucket[model]![0] += value[0]
                    dayBucket[model]![1] += value[1]
                } else {
                    dayBucket[model] = [value[0], value[1]]
                }
            }
            target[day] = dayBucket
        }
    }

    static func mergeCacheDays(into target: inout CacheDays, from source: CacheDays) {
        // 两种日桶都按模型归一、逐项相加，使用同一实现以免分子分母分叉。
        mergeModelDays(into: &target, from: source)
    }

    static func mergeSourceModelDays(_ first: ModelDays, _ second: ModelDays) -> ModelDays {
        var result: ModelDays = [:]
        mergeModelDays(into: &result, from: first)
        mergeModelDays(into: &result, from: second)
        return result
    }

    /// 缓存明细合并（镜像 mergeSourceModelDays）：多来源同模型同日 cache 求和，模型名同边界归一。
    static func mergeSourceCacheDays(_ first: CacheDays, _ second: CacheDays) -> CacheDays {
        var result: CacheDays = [:]
        mergeCacheDays(into: &result, from: first)
        mergeCacheDays(into: &result, from: second)
        return result
    }

    /// 文件状态字典的按日 × 模型聚合（buckets 的模型维度拆分，供缓存卡分母复用同源 input）。
    static func modelDays(from files: [String: FileScanState]) -> ModelDays {
        var result: ModelDays = [:]
        for (_, st) in files { mergeModelDays(into: &result, from: st.modelDays) }
        return result
    }

    /// 文件状态字典的平行缓存明细聚合（与 modelDays(from:) 逐文件同源配对）。
    static func cacheDays(from files: [String: FileScanState]) -> CacheDays {
        var result: CacheDays = [:]
        for (_, st) in files { mergeCacheDays(into: &result, from: st.cacheDays) }
        return result
    }

    /// 失败面判定：有已安装来源（目录 / sqlite 库存在）但无一可读 → 错误；
    /// 全部未安装（路径不存在）返回 nil——没装对应工具时该来源自然为 0，不算失败；
    /// 部分来源失败时返回提示，并保留失败来源最近一次贡献。
    /// 个别文件打不开（权限/损坏）不产生错误：其余文件仍统计出数，该来源视为本轮扫描
    /// 成功、成功时间正常推进；覆盖不完全由 failedFiles 计数单独表达（见 BothStats / UsageData），
    /// 缺键日不证零、比较条显示数据不足，避免把不确定数据包装成精确比较。
    static func sourceError(installed: Int, enumerated: Int, hermesOK: Bool?, zcodeOK: Bool? = nil,
                            apiTools: [ToolStats] = []) -> String? {
        let anySource = installed > 0 || hermesOK != nil || zcodeOK != nil
        let anySuccess = enumerated > 0 || hermesOK == true || zcodeOK == true
        guard anySource && (!anySuccess || enumerated < installed || hermesOK == false || zcodeOK == false)
        else { return nil }
        let failed = apiTools.filter { $0.id != .work && $0.installed && !$0.ok }
        if !failed.isEmpty {
            let name = failed.map { $0.id.displayName }.joined(separator: "、")
            let cached = failed.contains { !$0.modelDays.isEmpty } ? "，保留已有记录" : ""
            return "\(name) 暂不可读\(cached)"
        }
        return anySuccess ? "部分来源读取失败，显示上次数据" : "会话目录 / 客户端用量数据库均不可读"
    }

    /// 本地日历日键（yyyy-MM-dd）：日偏移与格式化统一使用公历 + 传入时区，支持注入 Calendar 以便测试 DST/跨月/非公历。
    static func dayKey(_ offset: Int, from now: Date, calendar: Calendar = .current) -> String {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let date = gregorian.date(byAdding: .day, value: offset, to: now)
            ?? now.addingTimeInterval(Double(offset) * 86400)
        return dayString(from: date, calendar: gregorian)
    }

    /// 日键（yyyy-MM-dd）的展示标签 MM/DD；异常键原样返回。比较条区间与日图刻度共用。
    static func dayLabel(_ key: String) -> String {
        let parts = key.split(separator: "-")
        return parts.count == 3 ? "\(parts[1])/\(parts[2])" : key
    }

    /// 窗口起算日：含今天共 7 / 30 个日历日（Calendar 日历日运算，覆盖 DST 与跨月；
    /// 此前为固定 86400 秒回退，跨夏令时日界会漂移一天）
    static func windowCutoffs(now: Date, calendar: Calendar = .current) -> (d7: String, d30: String) {
        (dayKey(-6, from: now, calendar: calendar), dayKey(-29, from: now, calendar: calendar))
    }

    /// 全解析符号链接的绝对路径（realpath(3)）；路径不存在时原样返回。
    /// 枚举器产出的 url.path 是 realpath 形式（如 /var → /private/var；URL 的
    /// resolvingSymlinksInPath 不解析根级链接），前缀清理必须同口径才能匹配上
    static func realPath(_ p: String) -> String {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(p, &buf) != nil else { return p }
        return String(cString: buf)
    }

    /// 同 inode 变大也可能是清空后重写。短文件核对完整前缀，大文件只核对首尾各 4 KiB。
    /// 不持久化任何原文。offset 指向上次最后一个完整换行，不包含正在写入的尾行。
    private static func consumedDigest(_ file: FileHandle, through offset: UInt64) throws -> Data {
        var hash = SHA256()
        func sample(at start: UInt64, count: Int) throws {
            try file.seek(toOffset: start)
            guard let bytes = try file.read(upToCount: count), bytes.count == count else {
                throw CocoaError(.fileReadUnknown)
            }
            hash.update(data: bytes)
        }
        if offset <= 8192 {
            try sample(at: 0, count: Int(offset))
        } else {
            try sample(at: 0, count: 4096)
            try sample(at: offset - 4096, count: 4096)
        }
        return Data(hash.finalize())
    }

    /// 验证读前、读后是同一份文件，仅在整份读取成功时由 scan 提交局部快照。
    private static func readJSONL(at path: String, size: Int, inode: UInt64?, kimiOnly: Bool,
                                  trusted: Bool, cutoffKey: String, calendar: Calendar,
                                  into state: inout FileScanState) throws {
        // 根目录允许链接，叶子只读普通文件。命名管道不能阻塞整个刷新队列。
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size == size, inode == nil || inode == info.st_ino else {
            throw CocoaError(.fileReadUnknown)
        }
        let before = UsageFileFingerprint(info)
        if state.offset > 0 {
            let digest = try consumedDigest(file, through: state.offset)
            if digest != state.consumedDigest { state = FileScanState() }
        }
        try file.seek(toOffset: state.offset)
        let data = try file.readToEnd() ?? Data()
        let lastNewline = data.lastIndex(of: 0x0a)
        if kimiOnly, inode != nil, let end = lastNewline {
            state.consumedDigest = try consumedDigest(file, through: state.offset + UInt64(end + 1))
        }
        guard lstat(path, &info) == 0, UsageFileFingerprint(info) == before else {
            throw CocoaError(.fileReadUnknown)
        }
        guard let end = lastNewline else { return }
        let complete = data[..<end]
        guard String(data: complete, encoding: .utf8) != nil else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        if kimiOnly {
            parseLines(complete, kimiOnly: true, cutoffKey: cutoffKey, allowMissingModel: trusted,
                       calendar: calendar, into: &state)
        } else {
            parseWorkLines(complete, cutoffKey: cutoffKey, calendar: calendar, into: &state)
        }
        state.offset += UInt64(end + 1)
    }

    /// 增量扫描 roots 下的 jsonl：未变化文件只 stat，CLI 追加文件验证边界后只解析新增字节；
    /// 已被删除的文件从状态中剔除（旧全量逻辑下删除即不再计入，保持一致）。
    /// 返回 (已安装 root 数, 成功枚举 root 数, 单文件读取失败数)：目录不存在 = 未安装；
    /// 单文件失败只计入 failedFiles 表达覆盖不完全，不置来源错误
    static func scan(roots: [String], kimiOnly: Bool, calendar: Calendar = .current,
                     into files: inout [String: FileScanState]) -> (installed: Int, enumerated: Int, okRoots: [String], failedFiles: Int) {
        let now = Date()
        let cutoff = now.addingTimeInterval(-retainSeconds)
        let cutoffKey = dayString(from: cutoff, calendar: calendar)
        let zoneID = calendar.timeZone.identifier
        var seen = Set<String>()
        var enumedRoots: [String] = []
        var installed = 0
        var failedFiles = 0
        // trusted 判定的目标路径每轮只解析一次（此前每个文件重复 realPath）
        let trustedRoot = realPath(apiSessionsRoots[0])

        for root in roots {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root, isDirectory: &isDir) else { continue }
            installed += 1
            // 符号链接 root 按解析后的真实路径枚举与建状态键：enumerator 对根级符号链接
            // 会 ENOTDIR 失败（整个 root 被静默跳过）；普通 root 解析结果不变，零行为差异。
            // dangling symlink 已被上方 fileExists 挡掉（遵循链接，目标消失 = 未安装）。
            // 每个 root 只解析一次，enumedRoots 与下方 trusted 判定复用同一值。
            let realRoot = realPath(root)
            // 不是目录（异常）或枚举失败都算该 root 不可读；未枚举成功不入 enumedRoots
            var enumerationFailed = false
            guard isDir.boolValue, let enumerator = FileManager.default.enumerator(
                at: URL(fileURLWithPath: realRoot),
                includingPropertiesForKeys: Self.scanResourceKeys,
                options: [.skipsHiddenFiles],
                errorHandler: { _, _ in enumerationFailed = true; return true })
            else { continue }

            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                let path = url.path
                guard seen.insert(path).inserted else { continue }
                guard let vals = try? url.resourceValues(forKeys: Self.scanResourceKeySet)
                else { failedFiles += 1; continue }
                if vals.isDirectory == true {
                    seen.remove(path)
                    continue
                }
                guard let size = vals.fileSize, size >= 0 else { failedFiles += 1; continue }
                let sizeU = UInt64(size)
                let mtime = vals.contentModificationDate
                let inode: UInt64?
                if #available(macOS 13.3, *) {
                    inode = Self.inodeGateAvailable ? vals.fileIdentifier : nil
                } else {
                    inode = nil
                }
                var st = files[path] ?? FileScanState()
                // 旧解析器允许布尔或负数进入计数，未变文件也需要重建。
                let revision = kimiOnly ? 5 : 7
                // 本地日归属可能随时区变化。复用或增量追加前先核对同一时区，否则从头解析。
                // 只替换局部副本；读取失败时 files 仍保留旧快照，下轮可重试。
                if st.dayTimeZoneID != zoneID { st = FileScanState() }
                // 同一时区内，大小、修订与身份指纹（mtime + inode）四重一致才跳过
                // （绝大多数文件走这里）；同 offset 的整文件替换（等长换内容）靠 mtime 识别，
                // mtime 相同但 inode 变化（cp -p 保mtime 替换）靠 inode 识别
                let unchanged = st.offset == sizeU && st.mtime == mtime && st.inode == inode
                if unchanged && st.scanRevision == revision {
                    if let invalid = st.invalidCountsDay, invalid >= cutoffKey { failedFiles += 1 }
                    // 未变文件也需随日期滑动裁剪超出保留窗的旧日键；无过期键时不回写字典，保持 writeIfChanged 零写盘。
                    let hasStale = st.days.keys.contains(where: { $0 < cutoffKey })
                        || st.modelDays.keys.contains(where: { $0 < cutoffKey })
                        || st.cacheDays.keys.contains(where: { $0 < cutoffKey })
                    if hasStale {
                        st.days = st.days.filter { $0.key >= cutoffKey }
                        st.modelDays = st.modelDays.filter { $0.key >= cutoffKey }
                        st.cacheDays = st.cacheDays.filter { $0.key >= cutoffKey }
                        files[path] = st
                    }
                    continue
                }
                // 初扫或升级时跳过窗口外且无贡献的旧文件。修订升级不应重读整批历史日志。
                // 不沿用旧摘要，之后若有追加会从头核对。
                if st.offset == 0 || unchanged, st.days.isEmpty, st.modelDays.isEmpty, st.cacheDays.isEmpty,
                   st.invalidCountsDay == nil, let mtime, mtime < cutoff {
                    st = FileScanState()
                    st.offset = sizeU; st.scanRevision = revision; st.dayTimeZoneID = zoneID
                    st.mtime = mtime; st.inode = inode
                    files[path] = st; continue
                }
                // 复位判定（按 inode 可用性分支）：
                // - inode 可得（13.3+）：文件变短（截断/轮换）、inode 变化（rename/原子写
                //   替换）、同 inode 等长仅 mtime 变（原地改写）→ 清零重扫。同 inode 变大时
                //   由 readJSONL 检查前缀摘要，只有吻合才从旧偏移继续。
                // - inode 不可得（13.0-13.2 回退 / SIM）：mtime 变化即复位（3023285 语义：
                //   更长/等长替换必重扫，接受追加全量重扫，正确性与已审基线一致）。
                // 旧缓存 mtime 为 nil → 与真实值不等 → 一次性全量重建（升级语义）。
                let inodeAvailable = inode != nil
                if sizeU < st.offset
                    || (inodeAvailable && st.inode != inode)
                    || (inodeAvailable && sizeU == st.offset && st.mtime != mtime)
                    || (!inodeAvailable && st.mtime != mtime) {
                    st = FileScanState()
                }

                // Work 的请求与用量可跨刷新追加，文件变更时重扫以恢复请求上下文。
                if st.scanRevision != revision || !kimiOnly { st = FileScanState() }
                do {
                    // Foundation 解码临时对象按文件释放，避免一次全扫持有整批会话的内存。
                    try autoreleasepool {
                        try readJSONL(at: path, size: size, inode: inode, kimiOnly: kimiOnly,
                                      trusted: realRoot == trustedRoot, cutoffKey: cutoffKey,
                                      calendar: calendar, into: &st)
                    }
                } catch {
                    failedFiles += 1
                    continue
                }
                if let invalid = st.invalidCountsDay, invalid >= cutoffKey { failedFiles += 1 }
                st.scanRevision = revision
                st.dayTimeZoneID = zoneID
                st.mtime = mtime
                st.inode = inode
                st.days = st.days.filter { $0.key >= cutoffKey }
                st.modelDays = st.modelDays.filter { $0.key >= cutoffKey }
                st.cacheDays = st.cacheDays.filter { $0.key >= cutoffKey }
                files[path] = st
            }
            // enumerator 非空不代表完整遍历。未能访问的子目录不能按「文件已删」清缓存。
            if !enumerationFailed { enumedRoots.append(realRoot) }
        }

        // 枚举成功的 root 里已不存在的文件：从状态剔除，停止计入窗口
        // （枚举失败的 root 不动，避免目录临时不可用时误清状态；
        //  先快照再删——迭代中变更字典可能跳过条目）
        let vanished = files.keys.filter { path in
            !seen.contains(path) && enumedRoots.contains(where: { path.hasPrefix($0 + "/") })
        }
        for path in vanished {
            files.removeValue(forKey: path)
        }
        return (installed, enumedRoots.count, enumedRoots, failedFiles)
    }

    // hermes 用量库（sqlite，只读打开，绝不写入）
    private static let hermesDBPath = NSHomeDirectory() + "/.hermes/state.db"

    /// hermes 的 Kimi 用量：只读查询 billing_base_url 指向 kimi.com / moonshot 的累计行。
    /// 每行独立保存快照差分与按日贡献；换 key / 删除行时旧贡献同步移除，
    /// 避免 provider、mode、task 等主键字段变化后，新行全量回填而旧行仍计入。
    /// 返回是否成功读取（库文件不存在由调用方先行排除，不算失败）。
    static func scanHermes(into st: inout ScanState, at path: String = hermesDBPath) -> Bool {
        guard let next = UsageDatabase.read(at: path, { db in
            readHermes(db: db, previous: st.hermes)
        }) else { return false }
        st.hermes = next
        return true
    }

    private static func readHermes(db: OpaquePointer, previous: HermesState?) -> HermesState? {
        let sql = """
            SELECT session_id, model, billing_provider, billing_base_url, billing_mode, task,
                   input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, last_seen
            FROM session_model_usage
            WHERE billing_base_url LIKE '%kimi.com%' OR billing_base_url LIKE '%moonshot%'
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        let cutoffKey = dayString(from: Date().addingTimeInterval(-retainSeconds))
        var hs = previous ?? HermesState()
        var alive = Set<String>()
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { return nil }
            func col(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            let key = (0...5).map { col(Int32($0)) }.joined(separator: "|")
            alive.insert(key)
            // 与文件来源口径一致：input 含 cache read/write
            guard let input = UsageDatabase.tokenCount(stmt, 6),
                  let cumOut = UsageDatabase.tokenCount(stmt, 7),
                  let cumCacheRead = UsageDatabase.tokenCount(stmt, 8),
                  let cumCacheWrite = UsageDatabase.tokenCount(stmt, 9) else { return nil }
            let cumIn = input + cumCacheRead + cumCacheWrite
            let lastSeen = sqlite3_column_double(stmt, 10)
            let old = hs.rows[key] ?? [0, 0]
            var dIn = cumIn - old[0], dOut = cumOut - old[1]
            if dIn < 0 || dOut < 0 { dIn = max(dIn, 0); dOut = max(dOut, 0) }  // 计数被重置：rebase，不倒扣
            hs.rows[key] = [cumIn, cumOut]
            let oldCache = hs.rowCache[key] ?? [0, 0]
            var dCacheRead = cumCacheRead - oldCache[0], dCacheWrite = cumCacheWrite - oldCache[1]
            if dCacheRead < 0 || dCacheWrite < 0 { dCacheRead = max(dCacheRead, 0); dCacheWrite = max(dCacheWrite, 0) }
            hs.rowCache[key] = [cumCacheRead, cumCacheWrite]
            let rowDayKey = (dIn > 0 || dOut > 0 || dCacheRead > 0 || dCacheWrite > 0) && lastSeen > 0
                ? dayString(from: Date(timeIntervalSince1970: lastSeen))
                : nil
            var days = hs.rowDays[key] ?? [:]
            if (dIn > 0 || dOut > 0), let dayKey = rowDayKey {
                if dayKey >= cutoffKey {
                    var day = days[dayKey] ?? [0, 0]
                    day[0] += dIn; day[1] += dOut
                    days[dayKey] = day
                }
            }
            hs.rowDays[key] = days.filter { $0.key >= cutoffKey }
            var cacheDays = hs.rowCacheDays[key] ?? [:]
            if (dCacheRead > 0 || dCacheWrite > 0), let dayKey = rowDayKey {
                if dayKey >= cutoffKey {
                    var day = cacheDays[dayKey] ?? [0, 0]
                    day[0] += dCacheRead; day[1] += dCacheWrite
                    cacheDays[dayKey] = day
                }
            }
            hs.rowCacheDays[key] = cacheDays.filter { $0.key >= cutoffKey }
        }
        // 换 key / 删除行时，快照和按日贡献必须一起撤掉，不能只清快照。
        hs.rows = hs.rows.filter { alive.contains($0.key) }
        hs.rowDays = hs.rowDays.filter { alive.contains($0.key) }
        hs.rowCache = hs.rowCache.filter { alive.contains($0.key) }
        hs.rowCacheDays = hs.rowCacheDays.filter { alive.contains($0.key) }
        return hs
    }

    // ZCode 用量库：model_usage 每次逻辑请求一行；turn_usage / JSONL 是其汇总或并行日志，不叠加。
    private static let zcodeDBPath = NSHomeDirectory() + "/.zcode/cli/db/db.sqlite"

    static func readZCodeSnapshot(into state: inout ScanState, at path: String, now: Date)
        -> (ok: Bool, cache: CacheDays?) {
        guard let snapshot = UsageDatabase.read(at: path, timeout: 1_000, { db in
            readZCodeSnapshot(db: db, now: now)
        }) else { return (false, nil) }
        state.zcodeModelDays = snapshot.models
        state.zcodeDays = days(from: snapshot.models)
        return (true, snapshot.cache)
    }

    /// 同一只读事务内获取两份明细，避免两次 SELECT 之间新增的请求只进入分子。
    /// 仅缓存列缺失时，用量仍可独立更新。
    static func readZCodeSnapshot(db: OpaquePointer, now: Date) -> (models: ModelDays, cache: CacheDays?)? {
        guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        guard let models = scanZCodeModelDays(db: db, now: now) else { return nil }
        return (models, scanZCodeCacheDays(db: db, now: now))
    }

    static func days(from modelDays: ModelDays) -> [String: [Double]] {
        modelDays.mapValues { models in
            models.values.reduce([0, 0]) { [$0[0] + $1[0], $0[1] + $1[1]] }
        }
    }

    /// 直接按 started_at 索引读取近 31 天明细，天然支持历史回填，无需持久化扫描状态。
    /// input_tokens 已包含 cache read/write（provider_total = input + output），缓存字段不能再加。
    /// error / running 行若已有非零 token 也计入；cancelled 行通常为零，无需按状态丢弃真实消耗。
    static func scanZCodeModelDays(at path: String = zcodeDBPath, now: Date = Date()) -> ModelDays? {
        UsageDatabase.read(at: path, timeout: 1_000) { scanZCodeModelDays(db: $0, now: now) }
    }

    /// 共享连接内核（SQL 与路径版完全一致，token 扫描 SQL 不动）。
    static func scanZCodeModelDays(db: OpaquePointer, now: Date) -> ModelDays? {
        let sql = """
            SELECT model_id, input_tokens, output_tokens, started_at
            FROM model_usage
            WHERE started_at >= ?
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        let cutoff = now.addingTimeInterval(-retainSeconds)
        sqlite3_bind_int64(stmt, 1, Int64(cutoff.timeIntervalSince1970 * 1000))
        let cutoffKey = dayString(from: cutoff)
        var days: ModelDays = [:]
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { return nil }
            let model = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            guard isKimiModel(model) else { continue }
            let startedAt = sqlite3_column_double(stmt, 3)
            guard startedAt > 0 else { continue }
            let dayKey = dayString(from: Date(timeIntervalSince1970: startedAt / 1000))
            guard dayKey >= cutoffKey else { continue }
            guard let input = UsageDatabase.tokenCount(stmt, 1),
                  let output = UsageDatabase.tokenCount(stmt, 2) else { return nil }
            var value = days[dayKey]?[model] ?? [0, 0]
            value[0] += input
            value[1] += output
            days[dayKey, default: [:]][model] = value
        }
        return days
    }

    /// 缓存命中卡的 ZCode 独立 sibling reader（红线：不动 scanZCodeModelDays 的 token 扫描 SQL，
    /// 避免 ZCode 主线数字回归）。行集必须与 scanZCodeModelDays 完全一致：同 WHERE
    /// （started_at >= 毫秒 cutoff，31 天余量）、同 isKimiModel 过滤、同日桶规则——error/running
    /// 行若已有非零 token 同样计入（input 含 error 行的现状），保证分子分母行集一致。
    /// 缺表 / 缺列（LIMIT 0 探针 schema 守卫）/ 库打不开 → 返回 nil（失败）：
    /// 装配层将该源 (input, cache) 同退，不静默置零（见 assembleCacheSnapshot）。
    /// input_tokens 一并 SELECT（token 路径同列），保持两 reader 的 schema 依赖一致。
    static func scanZCodeCacheDays(at path: String = zcodeDBPath, now: Date = Date()) -> CacheDays? {
        UsageDatabase.read(at: path, timeout: 1_000) { scanZCodeCacheDays(db: $0, now: now) }
    }

    /// 共享连接内核：schema 守卫 / SQL 与路径版完全一致。
    static func scanZCodeCacheDays(db: OpaquePointer, now: Date) -> CacheDays? {
        // LIMIT 0 探针 schema 守卫：no such table / no such column 都按失败返回 nil（装配层同退该源）
        guard sqlite3_exec(db, "SELECT model_id, input_tokens, cache_read_input_tokens, "
            + "cache_creation_input_tokens, started_at FROM model_usage LIMIT 0", nil, nil, nil) == SQLITE_OK
        else { return nil }
        let sql = """
            SELECT model_id, input_tokens, cache_read_input_tokens, cache_creation_input_tokens, started_at
            FROM model_usage
            WHERE started_at >= ?
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        let cutoff = now.addingTimeInterval(-retainSeconds)
        sqlite3_bind_int64(stmt, 1, Int64(cutoff.timeIntervalSince1970 * 1000))
        let cutoffKey = dayString(from: cutoff)
        var days: CacheDays = [:]
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { return nil }
            let model = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            guard isKimiModel(model) else { continue }
            let startedAt = sqlite3_column_double(stmt, 4)
            guard startedAt > 0 else { continue }
            let dayKey = dayString(from: Date(timeIntervalSince1970: startedAt / 1000))
            guard dayKey >= cutoffKey else { continue }
            guard let read = UsageDatabase.tokenCount(stmt, 2),
                  let creation = UsageDatabase.tokenCount(stmt, 3) else { return nil }
            var value = days[dayKey]?[model] ?? [0, 0]
            value[0] += read
            value[1] += creation
            days[dayKey, default: [:]][model] = value
        }
        return days
    }

    /// 缓存卡装配（纯函数，可离线断言）：分子与分母必须同源。
    /// v2 按源保留快照对（各源分别配对，与「工具明细」同款 root 分区）：文件源分子分母来自
    /// 同一 FileScanState 按 root 拆分（cacheDays 与 modelDays 同区拆，防分子分母错位），
    /// Hermes 来自同一段行快照；ZCode sibling reader 失败（nil）→ 该源整体缺席
    /// （input 与 cache 同退，防「新分子配旧分母」错位），其余来源照常渲染，不静默造 0。
    /// 「整体」= 保留源合并（modelDays/cacheDays 与 v1 全源合并同数学，self-test 有 parity 断言）。
    struct CacheSnapshot {
        /// 单源快照对：分子（cacheDays）与分母（modelDays）同源装配，按 ToolID 标识。
        struct SourcePair {
            var id: ToolID
            var modelDays: ModelDays = [:]
            var cacheDays: CacheDays = [:]
        }
        /// 保留源（按装配序；ZCode 读取失败时缺席；零用量源不在此剔除——由行装配按窗口隐藏）
        var sources: [SourcePair] = []
        var modelDays: ModelDays = [:]   // 「整体」分母：保留源合并（复用现有聚合，不重算）
        var cacheDays: CacheDays = [:]   // 「整体」分子：保留源合并
    }

    static func assembleCacheSnapshot(sources: [CacheSnapshot.SourcePair]) -> CacheSnapshot {
        var snapshot = CacheSnapshot()
        snapshot.sources = sources
        var modelDays: ModelDays = [:]
        var cacheDays: CacheDays = [:]
        for source in sources {
            mergeModelDays(into: &modelDays, from: source.modelDays)
            mergeCacheDays(into: &cacheDays, from: source.cacheDays)
        }
        snapshot.modelDays = modelDays
        snapshot.cacheDays = cacheDays
        return snapshot
    }

    // 请求 ID / agent + turnStep 关联不依赖耗时，兼容工具执行导致延迟的双写。
    // 缺少请求上下文的旧日志，仍只匹配时间和位置邻近的事件。
    static func parseWorkLines(_ text: String, cutoffKey: String, calendar: Calendar = .current,
                               into st: inout FileScanState) {
        parseWorkLines(Data(text.utf8), cutoffKey: cutoffKey, calendar: calendar, into: &st)
    }

    private static func parseWorkLines(_ data: Data, cutoffKey: String, calendar: Calendar,
                                       into st: inout FileScanState) {
        struct WorkRequest {
            let lineIndex: Int
            let milliseconds: Double
            let model: String?
            let kind: String?
            let turnStep: String?
            let requestID: String?
        }
        struct WorkEvent {
            let lineIndex: Int
            let agent: String
            let kind: String
            let milliseconds: Double
            let usage: String
            let requestID: String?
            let requestIndex: Int?
            let hasRequestContext: Bool
            var object: [String: Any]
            var model: String?
        }
        func name(_ value: Any?) -> String? {
            guard let value = value as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        func requestID(_ object: [String: Any]) -> String? {
            let event = object["event"] as? [String: Any] ?? [:]
            return name(object["request_id"]) ?? name(object["requestId"])
                ?? name(event["request_id"]) ?? name(event["requestId"])
        }
        var requests: [String: WorkRequest] = [:]
        var events: [WorkEvent] = []
        let markers = ["llm.request", "usage.record", "context.append_loop_event"].map { Data($0.utf8) }
        for (index, line) in jsonLines(data).enumerated() {
            // 只解析请求和逐调用用量；subagent.completed 是子会话汇总，不能再次计入。
            guard markers.contains(where: { line.range(of: $0) != nil }),
                  var obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let kind = obj["type"] as? String,
                  let ms = obj["time"] as? Double else { continue }
            let agent = name(obj["agentId"]) ?? ""
            if kind == "llm.request" {
                requests[agent] = WorkRequest(lineIndex: index, milliseconds: ms,
                    model: name(obj["model"]) ?? name(obj["modelAlias"]), kind: name(obj["kind"]),
                    turnStep: name(obj["turnStep"]), requestID: requestID(obj))
                continue
            }
            guard kind == "usage.record" || kind == "context.append_loop_event",
                  let usage = (obj["event"] as? [String: Any])?["usage"] as? [String: Any] ?? obj["usage"] as? [String: Any],
                  let encoded = try? JSONSerialization.data(withJSONObject: usage, options: [.sortedKeys]),
                  let value = String(data: encoded, encoding: .utf8) else { continue }
            let event = obj["event"] as? [String: Any] ?? [:]
            let id = requestID(obj)
            var request = requests[agent]
            if let active = request {
                let conflictingID = id != nil && active.requestID != nil && id != active.requestID
                if ms < active.milliseconds || conflictingID { request = nil }
                if kind == "context.append_loop_event" {
                    let turn = name(event["turnId"])
                    let step = (event["step"] as? Int).map(String.init)
                    let turnStep = turn.flatMap { t in step.map { "\(t).\($0)" } }
                    if active.kind != "loop" || turnStep == nil || turnStep != active.turnStep { request = nil }
                }
            }
            let message = obj["message"] as? [String: Any] ?? [:]
            let model = name(message["model"]) ?? name(obj["model"]) ?? name(event["model"]) ?? request?.model
            if let model { obj["model"] = model }
            events.append(WorkEvent(lineIndex: index, agent: agent, kind: kind, milliseconds: ms, usage: value,
                                    requestID: id, requestIndex: request?.lineIndex,
                                    hasRequestContext: requests[agent] != nil, object: obj, model: model))
        }
        var paired = Set<Int>()
        func compatible(_ i: Int, _ j: Int) -> Bool {
            let a = events[i], b = events[j]
            return a.agent == b.agent && a.usage == b.usage
                && (a.requestID == nil || b.requestID == nil || a.requestID == b.requestID)
                && (a.model == nil || b.model == nil || a.model == b.model)
        }
        func pair(_ i: Int, _ j: Int) {
            // 匹配成功后，缺模型的 record 也可使用另一侧明确记录的模型。
            for (target, source) in [(i, j), (j, i)] where events[target].model == nil {
                if let model = events[source].model {
                    events[target].model = model
                    events[target].object["model"] = model
                }
            }
            paired.insert(i); paired.insert(j)
        }
        // 仅在同 ID 两侧各一条且用量一致时，才作为可验证的关联。
        var loopsByID: [String: [Int]] = [:], recordsByID: [String: [Int]] = [:]
        for i in events.indices {
            guard let id = events[i].requestID else { continue }
            if events[i].kind == "usage.record" { recordsByID[id, default: []].append(i) }
            else { loopsByID[id, default: []].append(i) }
        }
        for (id, loops) in loopsByID {
            guard loops.count == 1, let records = recordsByID[id], records.count == 1,
                  compatible(loops[0], records[0]) else { continue }
            pair(loops[0], records[0])
        }
        var byRequest: [Int: [Int]] = [:]
        for i in events.indices {
            if let request = events[i].requestIndex { byRequest[request, default: []].append(i) }
        }
        for group in byRequest.values {
            let records = group.filter { events[$0].kind == "usage.record" }
            let loops = group.filter { events[$0].kind == "context.append_loop_event" }
            guard records.count == 1, loops.count == 1,
                  !paired.contains(records[0]), !paired.contains(loops[0]), compatible(records[0], loops[0]) else { continue }
            pair(records[0], loops[0])
        }
        // 不凭用量和日期推断：没有冲突 ID 时，限相邻用量事件且时间非常接近。
        if events.count > 1 {
            for i in 0..<(events.count - 1) {
                let j = i + 1, a = events[i], b = events[j]
                guard !paired.contains(i), !paired.contains(j), a.kind != b.kind, compatible(i, j),
                      b.lineIndex - a.lineIndex <= 20, abs(a.milliseconds - b.milliseconds) <= 5_000,
                      !(a.hasRequestContext && a.requestIndex == nil),
                      !(b.hasRequestContext && b.requestIndex == nil),
                      a.requestIndex == nil || b.requestIndex == nil || a.requestIndex == b.requestIndex else { continue }
                pair(i, j)
            }
        }
        let skip = Set(events.indices.filter { paired.contains($0) && events[$0].kind == "context.append_loop_event" }.map { events[$0].lineIndex })
        for event in events where !skip.contains(event.lineIndex) {
            parseLineObject(event.object, kimiOnly: false, cutoffKey: cutoffKey, calendar: calendar, into: &st)
        }
        st.preferUsageRecord = events.contains { $0.kind == "usage.record" }
    }

    /// 按 LF 字节切分。JSON 允许行尾 CR，跳过空 CRLF 以保持 Work 的镜像行距不变。
    /// 在原始 UTF-8 上查找 ASCII 字段，避免非用量行的字符分割、规范化及反复转码。
    private static func jsonLines(_ data: Data) -> [Data] {
        data.split(separator: 0x0a).filter { $0.count != 1 || $0.first != 0x0d }
    }

    /// 解析一批完整行，把 usage 按日累加进 st.days（解析逻辑与旧全量版一致）
    static func parseLines(_ text: String, kimiOnly: Bool,
                           cutoffKey: String, preferUsageRecord: Bool = false, allowMissingModel: Bool = false,
                           calendar: Calendar = .current, into st: inout FileScanState) {
        parseLines(Data(text.utf8), kimiOnly: kimiOnly, cutoffKey: cutoffKey, preferUsageRecord: preferUsageRecord,
                   allowMissingModel: allowMissingModel, calendar: calendar, into: &st)
    }

    private static func parseLines(_ data: Data, kimiOnly: Bool, cutoffKey: String,
                                   preferUsageRecord: Bool = false, allowMissingModel: Bool,
                                   calendar: Calendar, into st: inout FileScanState) {
        let marker = Data("\"usage\"".utf8)
        for line in jsonLines(data) where line.range(of: marker) != nil {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            parseLineObject(obj, kimiOnly: kimiOnly, cutoffKey: cutoffKey,
                            preferUsageRecord: preferUsageRecord, allowMissingModel: allowMissingModel,
                            calendar: calendar, into: &st)
        }
    }

    /// 直接解析已反序列化的单行对象：parseWorkLines 已完成 JSON 解析与镜像配对，
    /// 走此入口避免"再序列化整行 → 再解析一遍"的双重开销（口径与 parseLines 完全一致）。
    static func parseLineObject(_ obj: [String: Any], kimiOnly: Bool,
                                cutoffKey: String, preferUsageRecord: Bool = false, allowMissingModel: Bool = false,
                                calendar: Calendar = .current, into st: inout FileScanState) {
        // Proma result 行的 modelUsage / 顶层 usage 都是全会话累计汇总，逐条 assistant 行已含每次调用。
        // 有些 result 没有 modelUsage，必须按 type 一并跳过，不能只判断 modelUsage 字段。
        if obj["modelUsage"] != nil { return }
        let rowType = obj["type"] as? String
        if kimiOnly && rowType == "result" { return }
        // Kimi Code 的 usage.record 与 context.append_loop_event 是同一次调用的双写。
        // API 只取前者；Kimi Work 旧文件只有 loop 时保留 loop，新文件出现 record 后只取 record。
        if rowType == "context.append_loop_event" && (kimiOnly || preferUsageRecord) { return }
        // 时间：kimi 系为 time(ms epoch)；Claude SDK 为 timestamp(ISO8601)；Proma 会话为 _createdAt(ms)
        let t: Date
        if let ms = obj["time"] as? Double {
            t = Date(timeIntervalSince1970: ms / 1000)
        } else if let ts = ISO.parse(obj["timestamp"] as? String) {
            t = ts
        } else if let ms = obj["_createdAt"] as? Double {
            t = Date(timeIntervalSince1970: ms / 1000)
        } else { return }
        // usage 位置：event.usage（Kimi Work）/ 顶层（kimi-code CLI）/ message.usage（Claude SDK）
        let usage = (obj["event"] as? [String: Any])?["usage"] as? [String: Any]
            ?? obj["usage"] as? [String: Any]
            ?? (obj["message"] as? [String: Any])?["usage"] as? [String: Any]
        guard let usage = usage else { return }
        let event = obj["event"] as? [String: Any] ?? [:]
        let rawModel = (obj["message"] as? [String: Any])?["model"] as? String
            ?? obj["model"] as? String ?? event["model"] as? String
        // 混接客户端只统计 Kimi 模型的行；可信旧格式与 Work 旧镜像归入未知模型。
        if kimiOnly {
            guard isKimiModel(rawModel) || (allowMissingModel && (rawModel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)) else { return }
        }
        let model = normalizedModel(rawModel)
        let dayKey = dayString(from: t, calendar: calendar)
        guard dayKey >= cutoffKey else { return }
        // JSONSerialization 会将 Bool 桥接为 NSNumber。整行校验后才同步提交输入、输出与缓存。
        func sum(_ keys: [String]) -> Double? {
            var result = 0.0
            for key in keys {
                guard let raw = usage[key], !(raw is NSNull) else { continue }
                guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                      value.doubleValue >= 0, value.doubleValue <= Double(Int64.max) else { return nil }
                result += value.doubleValue
            }
            return result
        }
        guard let other = sum(["inputOther", "input_tokens", "input"]),
              let cacheRead = sum(["inputCacheRead", "cache_read_input_tokens", "cacheRead"]),
              let cacheCreation = sum(["inputCacheCreation", "cache_creation_input_tokens", "cacheWrite"]),
              let output = sum(["output", "output_tokens"]) else {
            st.invalidCountsDay = max(st.invalidCountsDay ?? "", dayKey)
            return
        }
        let input = other + cacheRead + cacheCreation
        var day = st.days[dayKey] ?? [0, 0]
        day[0] += input
        day[1] += output
        st.days[dayKey] = day
        var modelDay = st.modelDays[dayKey]?[model] ?? [0, 0]
        modelDay[0] += input
        modelDay[1] += output
        st.modelDays[dayKey, default: [:]][model] = modelDay
        if cacheRead != 0 || cacheCreation != 0 {
            var cache = st.cacheDays[dayKey]?[model] ?? [0, 0]
            cache[0] += cacheRead
            cache[1] += cacheCreation
            st.cacheDays[dayKey, default: [:]][model] = cache
        }
    }

    /// 从按日 × 模型聚合计算三个窗口（今天及含今天的近 7 / 30 个日历日）。
    /// 模型名须已归一；各模型之和等于周期总量；日图与周期共用同一份数据。
    static func statWindows(_ days: ModelDays, now: Date = Date())
        -> (today: TokenStat, week: TokenStat, month: TokenStat) {
        let todayKey = dayString(from: now)
        let (d7Key, d30Key) = windowCutoffs(now: now)
        var today = TokenStat(), week = TokenStat(), month = TokenStat()
        func add(_ value: [Double], model: String, to stat: inout TokenStat) {
            stat.input += value[0]; stat.output += value[1]
            var current = stat.models[model] ?? ModelTokenStat()
            current.input += value[0]; current.output += value[1]
            stat.models[model] = current
        }
        for (day, models) in days where day >= d30Key && day <= todayKey {
            for (model, value) in models {
                add(value, model: model, to: &month)
                if day >= d7Key { add(value, model: model, to: &week) }
                if day == todayKey { add(value, model: model, to: &today) }
            }
        }
        return (today, week, month)
    }

    /// 缓存明细的窗口汇总（镜像 statWindows 的日窗口边界与「今日 < 7 天 < 30 天」包含关系）：
    /// day→model→[cacheRead, cacheCreation] 求和，模型键与 modelDays 同为已归一名。
    static func cacheWindows(_ cacheDays: CacheDays, now: Date = Date())
        -> (today: [String: [Double]], week: [String: [Double]], month: [String: [Double]]) {
        let todayKey = dayString(from: now)
        let (d7Key, d30Key) = windowCutoffs(now: now)
        var today: [String: [Double]] = [:]
        var week: [String: [Double]] = [:]
        var month: [String: [Double]] = [:]
        func add(_ model: String, _ value: [Double], to target: inout [String: [Double]]) {
            var current = target[model] ?? [0, 0]
            current[0] += value[0]
            current[1] += value[1]
            target[model] = current
        }
        for (day, models) in cacheDays where day >= d30Key && day <= todayKey {
            for (model, value) in models {
                add(model, value, to: &month)
                if day >= d7Key { add(model, value, to: &week) }
                if day == todayKey { add(model, value, to: &today) }
            }
        }
        return (today, week, month)
    }

    /// 按日 × 模型聚合同步生成窗口汇总与明细，保证各模型之和等于周期总量。
    static func buckets(_ files: [String: FileScanState], extraModelDays: ModelDays = [:])
        -> (TokenStat, TokenStat, TokenStat) {
        var allDays: ModelDays = [:]
        for (_, st) in files {
            mergeModelDays(into: &allDays, from: st.modelDays)
        }
        mergeModelDays(into: &allDays, from: extraModelDays)
        return statWindows(allDays)
    }

    /// 合并视图的逐日总量（不补零；缺键是否为真实 0 由覆盖状态决定）。
    static func dailyTotals(_ days: ModelDays) -> [String: [Double]] {
        var result: [String: [Double]] = [:]
        for (day, models) in days {
            var total = result[day] ?? [0, 0]
            for (_, value) in models {
                total[0] += value[0]; total[1] += value[1]
            }
            result[day] = total
        }
        return result
    }

    /// 每日趋势 · 本机的固定对比项（较昨日 / 较前 7 天）。
    /// 区间以 D=今天为基准、本地日历日运算；仅当覆盖可证实（失败来源在区间内无贡献）才出百分比。
    struct Comparison {
        enum Value {
            case percent(Double)   // 相对变化（%）
            case flat              // 两期持平（含两期均为 0）
            case added(Double)     // 基期为 0、本期为正：不产生无穷百分比
            case insufficient      // 覆盖未证实，不编造百分比
        }
        let day: Value
        let week: Value
        let dayDetail: String      // 具体日期区间与公式（悬停 / VoiceOver）
        let weekDetail: String
    }

    static func comparisons(daily: [String: [Double]], staleTokensInWindow: Double,
                            now: Date = Date(), calendar: Calendar = .current,
                            coverageProven: Bool = true, scanCompleted: Bool = true) -> Comparison {
        func key(_ offset: Int) -> String { dayKey(offset, from: now, calendar: calendar) }
        func total(_ from: Int, _ to: Int) -> Double {
            var sum = 0.0
            for offset in from...to {
                if let value = daily[key(offset)] { sum += value[0] + value[1] }
            }
            return sum
        }
        if staleTokensInWindow > 0 || !coverageProven || !scanCompleted {
            let reason = scanCompleted ? "部分来源或文件读取失败，数据不完整" : "首次本地扫描未完成，覆盖未证实"
            return Comparison(day: .insufficient, week: .insufficient,
                              dayDetail: reason, weekDetail: reason)
        }
        func value(_ current: Double, _ previous: Double) -> Comparison.Value {
            if current == previous { return .flat }
            if previous == 0 { return .added(current) }
            let pct = (current - previous) / previous * 100
            if abs(pct) < 0.05 { return .flat }   // GLM 同款：一位小数下防 ±0.0%
            return .percent(pct)
        }
        let dayDetail = "比较区间 \(dayLabel(key(-1)))–\(dayLabel(key(0)))（今日未结束）· （最近1日总量−前1日总量）÷前1日总量"
        let weekDetail = "比较区间 \(dayLabel(key(-13)))–\(dayLabel(key(-7))) 与 \(dayLabel(key(-6)))–\(dayLabel(key(0)))（今日未结束）· （最近7日总量−前7日总量）÷前7日总量"
        return Comparison(day: value(total(0, 0), total(-1, -1)),
                          week: value(total(-6, 0), total(-13, -7)),
                          dayDetail: dayDetail, weekDetail: weekDetail)
    }

    /// 失败来源（保留旧快照）在比较区间 [D-13, D] 内的贡献量；> 0 时比较不可证实。
    static func staleTokensInWindow(tools: [ToolStats], now: Date = Date(),
                                    calendar: Calendar = .current) -> Double {
        let startKey = dayKey(-13, from: now, calendar: calendar)
        let endKey = dayKey(0, from: now, calendar: calendar)
        var total = 0.0
        for tool in tools where tool.installed && !tool.ok {
            for (day, models) in tool.modelDays where day >= startKey && day <= endKey {
                for (_, value) in models { total += value[0] + value[1] }
            }
        }
        return total
    }

    /// sqlite 来源卸载后的缓存行：库文件已消失但窗口内仍有真实历史贡献——保留计入合并视图，
    /// 不算读取失败（区别于「暂时不可读」），行内状态由 UI 标「标准路径未发现」。
    static func uninstalledCacheTool(id: ToolID, modelDays: ModelDays) -> ToolStats? {
        modelDays.isEmpty ? nil : ToolStats(id: id, modelDays: modelDays, installed: false, ok: true)
    }

    // MARK: 逐工具维度（v1.5 用量洞察）

    /// 面板「工具明细」的来源维度：Work 与各类 API 客户端各自独立聚合。
    enum ToolID: String, CaseIterable {
        case work, cli, proma, claude, hermes, zcode, godwit, powerTools, nowledge

        var displayName: String {
            switch self {
            case .work: return "Kimi Work"
            case .cli: return "Kimi CLI"
            case .proma: return "Proma"
            case .claude: return "Claude Code"
            case .hermes: return "Hermes"
            case .zcode: return "ZCode"
            case .godwit: return "Godwit"
            case .powerTools: return "Power Tools"
            case .nowledge: return "Nowledge Mem"
            }
        }

        /// 工具占比条按来源固定分色，不随周期或用量排序改变；与 CodexUsage 的多色系方向一致。
        var shareColor: NSColor {
            switch self {
            case .work: return PanelAccent.codex.color
            case .cli: return PanelAccent.external.color
            case .proma: return .systemTeal
            case .claude: return .systemOrange
            case .hermes: return .systemPurple
            case .zcode: return .systemGreen
            case .godwit: return .systemPink
            case .powerTools: return .systemBrown
            case .nowledge: return .systemIndigo
            }
        }
    }

    struct ToolStats {
        let id: ToolID
        let modelDays: ModelDays
        let installed: Bool
        let ok: Bool   // 本轮读取成功；installed 且 !ok = 保留上次快照（stale）
        var unreportedByDay: [String: Int64] = [:]
        func windows(now: Date = Date()) -> (today: TokenStat, week: TokenStat, month: TokenStat) {
            statWindows(modelDays, now: now)
        }
    }

    /// 从文件状态字典聚合单个工具的按日 × 模型贡献。
    static func toolModelDays(_ files: [String: FileScanState],
                              under roots: [String] = []) -> ModelDays {
        let bases = roots.map { base -> (exact: String, prefix: String) in
            let resolved = realPath(base)
            return (resolved, resolved + "/")
        }   // realpath 与前缀提升到每根一次，不在逐文件循环内重复
        var days: ModelDays = [:]
        for (path, st) in files {
            if !bases.isEmpty && !bases.contains(where: { path == $0.exact || path.hasPrefix($0.prefix) }) {
                continue
            }
            mergeModelDays(into: &days, from: st.modelDays)
        }
        return days
    }

    /// 文件状态字典的平行缓存明细按 root 分区聚合（镜像 toolModelDays 同一 realpath 前缀规则；
    /// 缓存卡 v2 逐源拆分：cacheDays 与 modelDays 必须同区拆，防来源行分子分母错位）。
    static func toolCacheDays(_ files: [String: FileScanState],
                              under roots: [String] = []) -> CacheDays {
        let bases = roots.map { base -> (exact: String, prefix: String) in
            let resolved = realPath(base)
            return (resolved, resolved + "/")
        }
        var days: CacheDays = [:]
        for (path, st) in files {
            if !bases.isEmpty && !bases.contains(where: { path == $0.exact || path.hasPrefix($0.prefix) }) {
                continue
            }
            mergeCacheDays(into: &days, from: st.cacheDays)
        }
        return days
    }

    struct PartitionedFileDays {
        var allModelDays: ModelDays = [:]
        var toolModelDays: [ToolID: ModelDays] = [:]
        var toolCacheDays: [ToolID: CacheDays] = [:]
    }

    /// 单趟遍历文件状态字典，同时产出全量 modelDays 与各工具分区的 (modelDays, cacheDays)，
    /// 避免在 aggregateBothDetailed 中对同一文件字典反复扫描。
    static func partitionFileDays(_ files: [String: FileScanState],
                                  partitions: [(id: ToolID, roots: [String])]) -> PartitionedFileDays {
        // 嵌套目录优先匹配更具体的根。多个工具指向同一目录时优先原路径，再按固定顺序选一个。
        let roots = partitions.enumerated().flatMap { index, partition in
            partition.roots.map { root in
                let path = realPath(root)
                // /var 等祖先也可能是链接，判断根目录本身，不能直接比较完整路径。
                var info = stat()
                let direct = lstat(root, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
                return (index: index, prefix: path + "/", direct: direct)
            }
        }.sorted {
            if $0.prefix.utf8.count != $1.prefix.utf8.count { return $0.prefix.utf8.count > $1.prefix.utf8.count }
            if $0.direct != $1.direct { return $0.direct }
            return $0.index < $1.index
        }
        var allModelDays: ModelDays = [:]
        var partModels = Array(repeating: ModelDays(), count: partitions.count)
        var partCaches = Array(repeating: CacheDays(), count: partitions.count)
        for (path, st) in files {
            // 旧符号链接改指别处时，原路径快照不能只留在命令行合计里。
            guard let idx = roots.first(where: { path.hasPrefix($0.prefix) })?.index else { continue }
            mergeModelDays(into: &allModelDays, from: st.modelDays)
            mergeModelDays(into: &partModels[idx], from: st.modelDays)
            mergeCacheDays(into: &partCaches[idx], from: st.cacheDays)
        }
        var result = PartitionedFileDays(allModelDays: allModelDays)
        for idx in partitions.indices {
            result.toolModelDays[partitions[idx].id] = partModels[idx]
            result.toolCacheDays[partitions[idx].id] = partCaches[idx]
        }
        return result
    }

    /// 组装逐工具贡献与安装/读取状态。okRoots 为本轮枚举成功的 realpath 集合；
    /// 失败 root 的旧快照贡献保留（工具明细标「部分记录 · 缓存」）。
    private static func fileToolStats(id: ToolID, roots: [String], okRoots: [String],
                                      modelDays: ModelDays) -> ToolStats {
        var installed = false
        var ok = true
        for root in roots {
            guard FileManager.default.fileExists(atPath: root) else { continue }
            installed = true
            if !okRoots.contains(realPath(root)) { ok = false }
        }
        return ToolStats(id: id, modelDays: modelDays, installed: installed, ok: ok)
    }
}

enum ISO {
    // formatter 创建有开销，复用静态实例（旧实现每次调用新建，全量扫描时是热点）；
    // URLSession 回调与 TokenAggregator 后台扫描可并发调用，需以锁保护非线程安全的 ISO8601DateFormatter。
    private static let lock = NSLock()
    private static let frac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    static func parse(_ s: String?) -> Date? {
        guard let s = s else { return nil }
        lock.lock(); defer { lock.unlock() }
        return frac.date(from: s) ?? plain.date(from: s)
    }
}

// MARK: - 网络请求

enum Fetcher {
    /// 网络层可注入 transport（与 UpdateChecker 同款语义），默认 URLSession.shared。
    /// 仅 --self-test 在 App 启动前的单线程测试阶段改写，并在退出前恢复；生产路径不得写入。
    typealias Transport = (URLRequest, @escaping (Data?, URLResponse?, Error?) -> Void) -> Void
    static var transport: Transport = { request, completion in
        URLSession.shared.dataTask(with: request, completionHandler: completion).resume()
    }
    /// 仅 --self-test 在 App 启动前注入临时假凭据路径，并在退出前恢复 nil。
    /// nil = 真实 CredStore.configPath；生产路径不得写入，测试绝不触碰真实配置文件。
    static var configPathOverride: String?

    /// 用 refreshToken 自刷新 web token（GET /api/auth/token/refresh，Bearer 带 refreshToken）。
    /// 服务端每次会轮换 refresh_token，必须把新 token 对写回 config.json，否则刷新链会断。
    /// 成功返回新 accessToken（寿命 ~30 天），失败返回 nil。
    ///
    /// 单飞化：月度与账号两条 401 链可能同轮并发触发续期，并发使用同一 refreshToken
    /// 会在服务端互相作废。同一时刻只发一次真实请求，其余调用方共享本次结果。
    private static let refreshGateLock = NSLock()
    private static var refreshWaiters: [String: [(String?) -> Void]] = [:]
    static func refreshWebToken(expectedAccess: String? = nil, completion: @escaping (String?) -> Void) {
        let path = Fetcher.configPathOverride ?? CredStore.configPath
        // 读取当前凭据与登记等待者必须在同一临界区，避免错过刚结束的续期。
        // 所有 completion 都在释放锁后调用，允许回调立即触发下一次请求。
        refreshGateLock.lock()
        guard let expected = CredStore.webTokens(at: path) else {
            refreshGateLock.unlock()
            completion(nil)
            return
        }
        if let expectedAccess, expected.access != expectedAccess {
            refreshGateLock.unlock()
            completion(CredStore.isOwnRotation(from: expectedAccess, to: expected.access) ? expected.access : nil)
            return
        }
        if refreshWaiters[expected.access] != nil {
            refreshWaiters[expected.access]!.append(completion)
            refreshGateLock.unlock(); return
        }
        refreshWaiters[expected.access] = [completion]
        refreshGateLock.unlock()
        performRefreshWebToken(path: path, expected: expected) { result in
            refreshGateLock.lock()
            let waiters = refreshWaiters.removeValue(forKey: expected.access) ?? []
            refreshGateLock.unlock()
            for waiter in waiters { waiter(result) }
        }
    }

    private static func performRefreshWebToken(path: String, expected: CredStore.WebTokens,
                                               completion: @escaping (String?) -> Void) {
        guard let url = URL(string: "https://www.kimi.com/api/auth/token/refresh") else {
            completion(nil); return
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "GET"
        req.setValue("Bearer \(expected.refresh)", forHTTPHeaderField: "Authorization")
        req.setValue("mac", forHTTPHeaderField: "x-msh-platform")
        req.setValue("3.1.2", forHTTPHeaderField: "x-msh-version")
        req.setValue("KimiUsage-Menubar/1.0", forHTTPHeaderField: "User-Agent")
        transport(req) { data, resp, err in
            guard err == nil, let data = data,
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let at = body["access_token"] as? String, !at.isEmpty else {
                completion(nil); return
            }
            do {
                let write = try CredStore.mergeOwnRotation(at: path, expected: expected,
                    access: at, refresh: body["refresh_token"] as? String)
                if write.wrote {
                    NSLog("[KimiUsage] web token self-refresh saved")
                    completion(write.access)
                } else {
                    // A concurrent external edit can be a different account; do not retry with it.
                    completion(nil)
                }
            } catch {
                NSLog("[KimiUsage] web token refresh write failed: %@", error.localizedDescription)
                completion(nil)
            }
        }
    }

    /// 个人版的两个限制是滚动 5 小时和共享月度。旧 usage 即使返回 100/100
    /// 也没有周期标识，不能据此补周额度。仅显式 limit_7d 可提供额外的企业周窗。
    static func parseCodeUsagePayload(_ obj: [String: Any]) -> UsageData {
        if let usages = obj["usages"] as? [String: Any] {
            var result = UsageData()
            // 单窗口解析：键缺失报缺失文案；键存在（非字典也算存在但损坏）而
            // used_ratio 缺失/越界/非法时报无效文案；reset_time 缺省或解析失败即为 nil。
            func window(_ key: String) -> (used: Double?, reset: Date?, error: String?) {
                guard let entry = usages[key] as? [String: Any] else {
                    return (nil, nil, usages[key] != nil ? "invalid" : "missing")
                }
                let reset = ISO.parse(entry["reset_time"] as? String)
                guard let valid = UsageNumber.unitRatio(entry["used_ratio"]) else {
                    return (nil, key == "limit_month_total" ? reset : nil, "invalid")
                }
                return (valid, reset, nil)
            }
            let five = window("limit_5h")
            if let used = five.used { result.fiveHourUsed = used; result.fiveHourReset = five.reset }
            else { result.fiveHourError = five.error == "missing" ? "missing 5H window" : "invalid 5H usage limit/used/remaining" }
            let seven = window("limit_7d")
            result.sevenDayUsed = seven.used
            result.sevenDayReset = seven.reset
            if seven.error == "invalid" { result.sevenDayError = "invalid 7D used_ratio" }
            // limit_month_code 不能代替所有会员功能共享的总额。
            let month = window("limit_month_total")
            result.monthUsed = month.used
            result.monthReset = month.reset
            if let error = month.error {
                result.monthError = error == "missing" ? "未返回月度总额" : "月度比例无效"
            }
            return result
        }
        var result = UsageData()
        result.monthError = "未返回月度总额"
        // 旧格式的 limits 只识别有明确时长的 5 小时窗口。
        var sawFiveHour = false
        if let limits = obj["limits"] as? [Any] {
            for case let entry as [String: Any] in limits {
                guard let window = entry["window"] as? [String: Any],
                      let detail = entry["detail"] as? [String: Any] else { continue }
                let dur = window["duration"] as? Int ?? 0
                let unit = window["timeUnit"] as? String ?? ""
                let isFiveHour = (unit == "TIME_UNIT_MINUTE" && dur == 300)
                    || (unit == "TIME_UNIT_HOUR" && dur == 5)
                guard isFiveHour else { continue }
                sawFiveHour = true
                guard let limit = UsageNumber.finite(detail["limit"]), limit > 0 else { continue }
                let ratio: Double?
                if detail["used"] != nil {
                    if let used = UsageNumber.finite(detail["used"]), used >= 0, used <= limit {
                        ratio = used / limit
                    } else { ratio = nil }
                } else if let remaining = UsageNumber.finite(detail["remaining"]),
                          remaining >= 0, remaining <= limit {
                    ratio = (limit - remaining) / limit
                } else { ratio = nil }
                guard let validRatio = ratio else { continue }
                result.fiveHourUsed = validRatio
                result.fiveHourReset = ISO.parse(detail["resetTime"] as? String)
                break
            }
        }
        if result.fiveHourUsed == nil {
            result.fiveHourError = sawFiveHour ? "invalid 5H usage limit/used/remaining" : "missing 5H window"
        }
        return result
    }

    static func fetchCodeUsage(apiKey: String, completion: @escaping (UsageData) -> Void) {
        var result = UsageData()
        guard let url = URL(string: "https://api.kimi.com/coding/v1/usages") else {
            result.fiveHourError = "bad url"; result.monthError = "bad url"
            completion(result); return
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("KimiUsage-Menubar/1.0", forHTTPHeaderField: "User-Agent")

        transport(req) { data, resp, err in
            defer { completion(result) }
            // 先看 HTTP 状态码再解析：网关 5xx 返回 HTML 时也能报出真实状态码而非 "bad response"
            if let err = err {
                if let error = err as? URLError {
                    result.transientCodeFailure = [.timedOut, .cannotFindHost, .cannotConnectToHost,
                        .networkConnectionLost, .dnsLookupFailed, .notConnectedToInternet].contains(error.code)
                }
                result.fiveHourError = err.localizedDescription
                result.monthError = err.localizedDescription
                return
            }
            guard let http = resp as? HTTPURLResponse else {
                result.fiveHourError = "bad response"; result.monthError = "bad response"
                return
            }
            if http.statusCode != 200 {
                result.transientCodeFailure = [408, 429].contains(http.statusCode) || (500...599).contains(http.statusCode)
                result.fiveHourError = "HTTP \(http.statusCode)"
                result.monthError = "HTTP \(http.statusCode)"
                return
            }
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                result.fiveHourError = "bad response"
                result.monthError = "bad response"
                return
            }
            result = parseCodeUsagePayload(obj)
        }
    }

    /// 本月总额度：Kimi 订阅接口（OMNI 余额）+ 套餐名（与 GLM/Codex 面板标题同款逻辑）
    static func parseMonthUsagePayload(_ obj: [String: Any]) -> UsageData {
        var result = UsageData()
        result.subscriptionRead = obj["balances"] is [Any] || obj["subscription"] != nil
        if let balances = obj["balances"] as? [Any],
           let balance = balances.lazy.compactMap({ $0 as? [String: Any] }).first(where: { ($0["feature"] as? String) == "FEATURE_OMNI" }) {
            result.monthUsed = UsageNumber.unitRatio(balance["amountUsedRatio"])
            result.monthReset = ISO.parse(balance["expireTime"] as? String)
            if result.monthUsed == nil { result.monthError = "invalid amountUsedRatio" }
        } else {
            result.monthError = "no omni balance"
        }
        if let goods = (obj["subscription"] as? [String: Any])?["goods"] as? [String: Any],
           let title = (goods["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            result.planName = title
        }
        return result
    }

    private enum WebEndpoint: String {
        case subscription = "https://www.kimi.com/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscription"
        case account = "https://www.kimi.com/api/user"
    }

    /// 两个会员接口共用鉴权和重试。只有实际 HTTP 401 可以触发写回凭据的续期链。
    private static func fetchWebJSON(_ endpoint: WebEndpoint, webToken: String, retry401: Bool,
                                     completion: @escaping ([String: Any]?, String?) -> Void) {
        guard let url = URL(string: endpoint.rawValue) else { completion(nil, "bad url"); return }
        var req = URLRequest(url: url, timeoutInterval: 15)
        if endpoint == .subscription {
            req.httpMethod = "POST"
            req.httpBody = Data("{}".utf8)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        req.setValue("Bearer \(webToken)", forHTTPHeaderField: "Authorization")
        req.setValue("mac", forHTTPHeaderField: "x-msh-platform")
        req.setValue("3.1.2", forHTTPHeaderField: "x-msh-version")
        req.setValue("KimiUsage-Menubar/1.0", forHTTPHeaderField: "User-Agent")
        transport(req) { data, response, error in
            if let error { completion(nil, error.localizedDescription); return }
            guard let http = response as? HTTPURLResponse else { completion(nil, "bad response"); return }
            if http.statusCode == 401 && retry401 {
                refreshWebToken(expectedAccess: webToken) { token in
                    guard let token else {
                        completion(nil, "HTTP 401（自刷新失败，请打开一次 Kimi 桌面端重新登录）")
                        return
                    }
                    fetchWebJSON(endpoint, webToken: token, retry401: false, completion: completion)
                }
                return
            }
            guard http.statusCode == 200 else { completion(nil, "HTTP \(http.statusCode)"); return }
            guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(nil, "bad response"); return
            }
            completion(object, nil)
        }
    }

    static func fetchMonthUsageWithRetry(webToken: String, completion: @escaping (UsageData) -> Void) {
        fetchWebJSON(.subscription, webToken: webToken, retry401: true) { object, error in
            guard let object else { completion(UsageData(monthError: error)); return }
            completion(parseMonthUsagePayload(object))
        }
    }

    // MARK: 登录账号信息（GET www.kimi.com/api/user，头部账号行）

    /// 保留服务端常规掩码。意外收到完整号码时只保留尾号，避免写入界面和 status.json。
    static func parseKimiAccountPayload(_ obj: [String: Any]) -> (name: String?, phone: String?) {
        func clean(_ key: String) -> String? {
            guard let s = obj[key] as? String else { return nil }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        let name = clean("name") ?? clean("shared_user_name")
        guard let phone = clean("phone") else { return (name, nil) }
        let digits = phone.filter(\.isNumber)
        if phone.contains("*"), digits.count <= 7 { return (name, phone) }
        guard digits.count >= 8 else { return (name, nil) }
        return (name, "****" + digits.suffix(4))
    }

    static func fetchKimiAccountWithRetry(webToken: String,
        completion: @escaping (_ name: String?, _ phone: String?, _ error: String?) -> Void) {
        fetchWebJSON(.account, webToken: webToken, retry401: true) { object, error in
            guard let object else { completion(nil, nil, error); return }
            let parsed = parseKimiAccountPayload(object)
            completion(parsed.name, parsed.phone, nil)
        }
    }
}

// MARK: - 菜单栏堆叠两行文字渲染

enum StackImage {
    struct Line: Equatable {
        let label: String
        let value: String
        let remaining: Int?
        /// 匀速进度差档位；nil = 未请求、参考不可用或无剩余值，数值沿用剩余比例配色。
        var paceTier: MenuBarPaceTier? = nil

        static func quota(label: String, used: Double?, stale: Bool, reset: Date?, now: Date,
                          error: String? = nil, quietRetry: Bool = false,
                          paceDuration: TimeInterval? = nil,
                          monthlyHistory: QuotaCycleSnapshot? = nil,
                          lastOK: Date? = nil) -> Line {
            let elapsed = resetElapsed(reset, now: now)
            // reset 已到时，上次剩余比例不再代表当前窗口，绝不能继续显示旧百分比。
            let remaining = UsageNumber.remaining(used, reset: reset, now: now)
            // 仅首次自动请求短暂失败且有未到期的可信旧值时，等下一轮再给菜单栏加标记。
            let deferBadge = quietRetry && remaining != nil && reset != nil
            var paceTier: MenuBarPaceTier? = nil
            if let paceDuration, let remaining {
                // 余额是 lastOK 时刻的采样，参考线对齐同一时刻；否则 10 秒轮询间隙里参考持续前进、档位漂移。
                // 报错或过期保留的旧值同样按采样时刻比较，⚠ 标记仍由上面的原规则单独决定。
                let pace = QuotaPace.make(remainingRatio: remaining, reset: reset, now: lastOK ?? now,
                                          duration: paceDuration, error: nil, stale: false,
                                          monthlyHistory: monthlyHistory)
                if let pace {
                    let referenceInt = Int((pace.referenceRatio * 100).rounded())
                    let remainingInt = Int((remaining * 100).rounded(.toNearestOrEven))
                    paceTier = MenuBarPaceTier.tier(difference: remainingInt - referenceInt,
                                                    exhausted: remaining <= 0)
                }
            }
            return Line(label: stale || elapsed || (error != nil && !deferBadge) ? "⚠ " + label : label,
                        value: Fmt.barPct(remaining),
                        remaining: Fmt.quotaTierPercent(remaining),
                        paceTier: paceTier)
        }
    }

    static func resetElapsed(_ reset: Date?, now: Date) -> Bool {
        reset.map { $0 <= now } == true
    }

    private static func labelAttributed(_ label: String, font: NSFont, appearance: NSAppearance? = nil) -> NSAttributedString {
        // 生产保留动态 labelColor，让每条菜单栏各自解析；显式外观仅用于离线像素测试。
        // AppKit 对富文本动态墨色的离线解析不稳定，测试路径必须固定到该外观的实际墨色。
        let labelColor: NSColor
        if let appearance {
            labelColor = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .white : .black
        } else {
            labelColor = .labelColor
        }
        return NSAttributedString(string: label, attributes: [
            .font: font,
            .foregroundColor: labelColor
        ])
    }

    private static func valueAttributed(_ line: Line, font: NSFont) -> NSAttributedString {
        let color: NSColor
        if line.value != "--", let tier = line.paceTier {
            color = tier.color()
        } else {
            color = RemainingColorTier(remaining: line.remaining).color()
        }
        return NSAttributedString(string: line.value, attributes: [
            .font: font,
            .foregroundColor: color
        ])
    }

    // badge 左列定位沿用 GlmUsage 几何：badge 挂在标签列左侧，仅警示时占宽。
    static func geometry(badge1Width: CGFloat, badge2Width: CGFloat,
                         text1Width: CGFloat, text2Width: CGFloat)
            -> (textX: CGFloat, badge1X: CGFloat?, badge2X: CGFloat?, width: CGFloat) {
        let margin: CGFloat = 1
        let gap: CGFloat = 2
        let hasBadge = badge1Width > 0 || badge2Width > 0
        let textX = margin + (hasBadge ? ceil(max(badge1Width, badge2Width)) + gap : 0)
        let badge1X = badge1Width > 0 ? textX - gap - ceil(badge1Width) : nil
        let badge2X = badge2Width > 0 ? textX - gap - ceil(badge2Width) : nil
        let width = textX + ceil(max(text1Width, text2Width)) + margin
        return (textX, badge1X, badge2X, width)
    }

    static func make(line1: Line, line2: Line, appearance: NSAppearance? = nil) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .semibold)
        // Line.label 内嵌的 "⚠ " 拆为左侧 badge（同 GlmUsage 的 badge 列），正文 label 不带警示符。
        let badge1Text = line1.label.hasPrefix("⚠ ") ? "⚠" : ""
        let badge2Text = line2.label.hasPrefix("⚠ ") ? "⚠" : ""
        let label1 = line1.label.hasPrefix("⚠ ") ? String(line1.label.dropFirst(2)) : line1.label
        let label2 = line2.label.hasPrefix("⚠ ") ? String(line2.label.dropFirst(2)) : line2.label
        let l1 = labelAttributed(label1, font: font, appearance: appearance)
        let l2 = labelAttributed(label2, font: font, appearance: appearance)
        let v1 = valueAttributed(line1, font: font)
        let v2 = valueAttributed(line2, font: font)
        let b1 = badge1Text.isEmpty ? nil : labelAttributed(badge1Text, font: font, appearance: appearance)
        let b2 = badge2Text.isEmpty ? nil : labelAttributed(badge2Text, font: font, appearance: appearance)
        let g = geometry(badge1Width: b1?.size().width ?? 0, badge2Width: b2?.size().width ?? 0,
                         text1Width: l1.size().width, text2Width: l2.size().width)
        // 固定标签槽消除 H/M 比例字宽差（1M 字宽 15.74pt，槽宽 16pt），两行数值右对齐到同一 rightEdge：
        // 数字与 % 的字宽固定，右对齐使 %、个位、十位同时对齐（99%/99%、100%/99%、5%/99% 均对齐）。
        // rightEdge 按当前最大数值宽定位，画布随之收紧（两位百分比 42pt，含 100% 时 49pt），不为 100% 预留空位。
        let labelSlot = ceil(labelAttributed("1M", font: font).size().width)
        let rightEdge = g.textX + labelSlot + max(v1.size().width, v2.size().width)
        let w = ceil(rightEdge + 1)
        let draw = {
            // 单项保留原位置。两项同时异常时复用 5H 的居中图标。
            if let b1, let x = g.badge1X { b1.draw(at: NSPoint(x: x, y: 5.5)) }
            else if let b2, let x = g.badge2X { b2.draw(at: NSPoint(x: x, y: 0.5)) }
            l1.draw(at: NSPoint(x: g.textX, y: 10.5))
            l2.draw(at: NSPoint(x: g.textX, y: 0.5))
            v1.draw(at: NSPoint(x: rightEdge - v1.size().width, y: 10.5))
            v2.draw(at: NSPoint(x: rightEdge - v2.size().width, y: 0.5))
        }
        let img = NSImage(size: NSSize(width: w, height: 21), flipped: false) { _ in
            // 正常时不钉死绘制外观，由系统按每条菜单栏各自解析动态颜色，兼容双屏不同底色。
            // 显式外观仅供离线像素测试使用，生产渲染始终跟随菜单栏自身外观。
            if let appearance = appearance {
                appearance.performAsCurrentDrawingAppearance(draw)
            } else {
                draw()
            }
            return true
        }
        img.isTemplate = false   // 保留百分比的柔彩色；动态色由系统按各屏菜单栏外观解析
        img.cacheMode = .never   // 小图直接重绘，避免菜单栏外观变化后复用旧颜色位图
        return img
    }
}

// MARK: - 格式化

enum Fmt {
    /// 消除按 used 和按 usedPercent 换算在半个百分点处的浮点尾差。
    private static func normalizedPercent(_ ratio: Double) -> Double {
        (ratio * 100 * 1e9).rounded() / 1e9
    }
    static func quotaTierPercent(_ ratio: Double?) -> Int? {
        guard let ratio, ratio.isFinite, (0...1).contains(ratio) else { return nil }
        let rounded = Int(normalizedPercent(ratio).rounded(.toNearestOrEven))
        return rounded == 20 && QuotaOverview.belowWarningThreshold(ratio) ? 19 : rounded
    }
    /// 额度读数和历史共用，保留端点和低量警示。
    static func quotaPct(_ ratio: Double?) -> String {
        guard let ratio, (0...1).contains(ratio) else { return "--" }
        let percent = normalizedPercent(ratio)
        if ratio > 0 && percent < 1 { return "<1%" }
        if ratio < 1 && percent >= 99.5 { return ">99%" }
        let rounded = Int(percent.rounded(.toNearestOrEven))
        if rounded == 20 && QuotaOverview.belowWarningThreshold(ratio) { return "<20%" }
        return "\(rounded)%"
    }
    /// 菜单栏专用整数百分比：不带 < / > 符号（99.5% 以上显示 100%，不足 0.5% 显示 0%）；颜色档位仍走 quotaTierPercent。
    static func barPct(_ ratio: Double?) -> String {
        guard let ratio, (0...1).contains(ratio) else { return "--" }
        let percent = normalizedPercent(ratio)
        let rounded = min(max(Int(percent.rounded(.toNearestOrEven)), 0), 100)
        return "\(rounded)%"
    }
    static func pct(_ v: Double?) -> String {
        guard let v = v else { return "--" }
        let p = v * 100
        if p > 0 && p < 1 { return "<1%" }
        return String(format: "%.0f%%", p)
    }
    static func pctLong(_ v: Double?) -> String {
        guard let v = v else { return "暂无数据" }
        return String(format: "%.2f%%", v * 100)
    }
    // 展示用 formatter 静态缓存：菜单每轮重建要调多次，新建 DateFormatter 开销大
    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "HH:mm"
        return f
    }()
    private static let dayTimeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
    private static let resetDateTimeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "MM-dd EEE HH:mm"
        return f
    }()
    static func resetDateTime(_ d: Date?) -> String {
        guard let d = d else { return "" }
        return resetDateTimeFmt.string(from: d)
    }
    static func time(_ d: Date?) -> String {
        guard let d = d else { return "" }
        return timeFmt.string(from: d)
    }
    // 最后成功时间的占位口径：无记录用 "--"（time() 对 nil 返回空串，不适合过期提示行）
    static func lastOK(_ d: Date?) -> String {
        guard let d = d else { return "--" }
        return time(d)
    }
    // 自诊断 JSON 用；仅主线程调用，static 单次构造避免每次刷新重复分配
    static let iso8601 = ISO8601DateFormatter()
    static func dayTime(_ d: Date?) -> String {
        guard let d = d else { return "" }
        return dayTimeFmt.string(from: d)
    }
    // token 数量缩写：999 / 12.3K / 1.23M / 1.23B
    static func tokens(_ v: Double) -> String {
        if v >= 1_000_000_000 { return String(format: "%.2fB", v / 1_000_000_000) }
        if v >= 1_000_000 { return String(format: "%.2fM", v / 1_000_000) }
        if v >= 10_000 { return String(format: "%.1fK", v / 1_000) }
        if v >= 1_000 { return String(format: "%.2fK", v / 1_000) }
        return String(format: "%.0f", v)
    }
}


// 从应用直接启动更新子进程，保留 TCC 的责任应用归属。
// nohup 与独立的临时脚本确保应用退出换包后，子进程仍能完成更新或回滚。
// 进度在下拉面板内原位展示（更新按钮变进度行），不再弹独立窗口、不抢占焦点：
// 任务与 UI 解耦，关闭面板不影响更新，重开面板时根据这里的状态恢复进度行；
// 失败另用 alert 兜底，因为那一刻面板可能已经关闭。
final class UpdateProgressController: NSObject {
    static let shared = UpdateProgressController()
    static let didChangeNotification = Notification.Name("KimiUsage.UpdateProgress.didChange")

    enum Phase: Equatable {
        case idle, preparing, downloading, verifying, staging, installing, finished, failed
    }

    private(set) var phase: Phase = .idle
    private(set) var fraction: Double = 0   // 仅 downloading 阶段有意义，0–100
    /// 进行中（含安装重启阶段）；失败/结束后恢复为可点击的更新按钮
    var isActive: Bool { [.preparing, .downloading, .verifying, .staging, .installing].contains(phase) }
    var statusLine: String {
        switch phase {
        case .idle: return ""
        case .preparing: return "正在准备更新…"
        case .downloading: return "正在下载更新… \(Int(fraction))%"
        case .verifying: return "正在校验更新…"
        case .staging: return "正在准备安装…"
        case .installing: return "正在安装并重启…"
        case .finished: return "更新完成，正在重启…"
        case .failed: return "更新失败"
        }
    }
    /// 安装阶段的重启预告：用户需要知道应用即将自己退出，不是异常消失
    var detailLine: String? {
        phase == .installing ? "应用将自动退出并重启，无需手动操作" : nil
    }

    private static let progressPercentRegex = try? NSRegularExpression(pattern: #"([0-9]+(?:\.[0-9]+)?)%"#)

    private var timer: Timer?
    private var directory: URL?

    func start(script: String, targetTag: String, appPath: String) {
        guard !isActive else { return }   // 进度行已替换按钮，这里再兜底防重入
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("usage-update-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            directory = dir
            let copiedScript = dir.appendingPathComponent("update.sh")
            try FileManager.default.copyItem(atPath: script, toPath: copiedScript.path)
            let wrapper = dir.appendingPathComponent("run.sh")
            let wrapperText = """
            #!/bin/bash
            cd "$1" || exit 1
            export UPDATE_PROGRESS_FILE="$1/progress"
            /bin/bash "$1/update.sh" "$2" "$3" > "$1/log" 2>&1
            result=$?
            printf '%s' "$result" > "$1/result"
            if [ "$result" -ne 0 ] && /usr/bin/grep -q '4/5' "$1/log"; then
                detail=$(/usr/bin/grep '!!' "$1/log" | /usr/bin/tail -1)
                /usr/bin/osascript - "${detail:-更新未完成，请查看日志。}" "$1/log" <<'APPLESCRIPT' >/dev/null 2>&1
            on run argv
                display dialog ((item 1 of argv) & return & return & "日志：" & (item 2 of argv)) with title "更新失败" buttons {"好"} default button 1 with icon caution
            end run
            APPLESCRIPT
            fi
            if [ "$result" -eq 0 ]; then /bin/sleep 5; /bin/rm -rf "$1"; fi
            exit "$result"
            """
            try wrapperText.write(to: wrapper, atomically: true, encoding: .utf8)
            phase = .preparing
            fraction = 0
            notify()
            let launch = Process()
            launch.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
            launch.arguments = ["/bin/bash", wrapper.path, dir.path, targetTag, appPath]
            launch.currentDirectoryURL = dir
            launch.standardInput = FileHandle.nullDevice
            launch.standardOutput = FileHandle.nullDevice; launch.standardError = FileHandle.nullDevice
            try launch.run()
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.refresh() }
        } catch {
            finishError("无法启动更新，请稍后重试。")
        }
    }

    private func notify() {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    private func setPhase(_ newPhase: Phase, fraction newFraction: Double? = nil) {
        let changed = phase != newPhase || (newFraction.map { $0 != fraction } ?? false)
        phase = newPhase
        if let newFraction = newFraction { fraction = newFraction }
        if changed { notify() }
    }

    private func refresh() {
        guard let dir = directory else { return }
        let log = (try? String(contentsOf: dir.appendingPathComponent("log"), encoding: .utf8)) ?? ""
        if log.contains("4/5") || log.contains("5/5") { setPhase(.installing) }
        else if log.contains("3/5") { setPhase(.staging) }
        else if log.contains("2/5") { setPhase(.verifying) }
        else if log.contains("==> 下载 ") {
            var value: Double?
            if let text = try? String(contentsOf: dir.appendingPathComponent("progress"), encoding: .utf8),
               let regex = Self.progressPercentRegex,
               let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
               let range = Range(match.range(at: 1), in: text) {
                if let percent = Double(text[range]), (0...100).contains(percent) { value = percent }
            }
            setPhase(.downloading, fraction: value)   // 百分比尚未写出时保留旧值
        }
        // shell 先创建空文件再写入退出码，不能把中间的空串当成更新失败。
        if let result = try? String(contentsOf: dir.appendingPathComponent("result"), encoding: .utf8),
           !result.isEmpty {
            if result != "0" {
                let detail = log.components(separatedBy: .newlines).last(where: { $0.contains("!!") }) ?? "更新未完成，请查看日志。"
                finishError(detail.replacingOccurrences(of: "!! ", with: ""))
            } else {
                // 正常路径下旧进程已被脚本替换重启，走不到这里；兜底停止轮询
                timer?.invalidate(); timer = nil
                setPhase(.finished)
            }
        }
    }

    private func finishError(_ detail: String) {
        timer?.invalidate(); timer = nil
        phase = .failed
        notify()   // 先恢复面板里的更新按钮，再模态弹窗
        let alert = NSAlert(); alert.messageText = "更新失败"; alert.informativeText = detail
        if let dir = directory { alert.informativeText += "\n\n日志：\(dir.appendingPathComponent("log").path)" }
        alert.addButton(withTitle: "好"); alert.runModal()
        directory = nil
    }

    /// 视觉预览专用：不启动子进程，仅呈现进行中的进度行。
    func simulateForPreview(phase previewPhase: Phase, fraction previewFraction: Double) {
        phase = previewPhase
        fraction = previewFraction
    }
}

/// 下拉面板内的更新进度行：原位替换「新版本可用」按钮。
/// 自身订阅进度通知刷新文本与进度条，避免每 0.25s 重建整个面板；
/// 面板关闭后重开，rebuildContent 会新建本行并同步到当前进度。
final class UpdateProgressRowView: NSView {
    private let status = PanelUI.label("", size: 12, weight: .semibold, wrapping: false)
    private let detail = PanelUI.label("", size: 10, color: .secondaryLabelColor)
    private let bar = NSProgressIndicator()
    private var observer: NSObjectProtocol?
    private var previousPhase: UpdateProgressController.Phase?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        status.alignment = .left
        detail.alignment = .left
        bar.style = .bar
        bar.translatesAutoresizingMaskIntoConstraints = false
        let stack = PanelUI.stack(spacing: 6)
        PanelUI.addFullWidth(status, to: stack)
        PanelUI.addFullWidth(bar, to: stack)
        PanelUI.addFullWidth(detail, to: stack)
        addSubview(stack)
        PanelUI.pin(stack, to: self)
        observer = NotificationCenter.default.addObserver(
            forName: UpdateProgressController.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.sync() }
        sync()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let observer = observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func sync() {
        let controller = UpdateProgressController.shared
        let changedPhase = previousPhase != nil && previousPhase != controller.phase
        previousPhase = controller.phase
        status.stringValue = controller.statusLine
        if changedPhase {
            PanelMotion.appear(status, offset: 2)
            NSAccessibility.post(element: status, notification: .valueChanged)
        }
        detail.stringValue = controller.detailLine ?? ""
        detail.isHidden = controller.detailLine == nil
        if controller.phase == .downloading {
            if bar.isIndeterminate { bar.stopAnimation(nil) }
            bar.isIndeterminate = false
            bar.minValue = 0; bar.maxValue = 100
            bar.doubleValue = controller.fraction
        } else {
            if !bar.isIndeterminate { bar.isIndeterminate = true }
            if !controller.isActive || PanelMotion.reduced || window == nil { bar.stopAnimation(nil) }
            else { bar.startAnimation(nil) }
        }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { bar.stopAnimation(nil) } else { sync() }
    }
    func updateMotionPreference() { sync() }
    func stop() { bar.stopAnimation(nil) }
}

// MARK: - 版本与更新检查（成熟项目惯例，Sparkle 生态同款语义：只认 GitHub Release，
// 不认 main 分支 commit——日常 push 与用户无关，发布了更高版本才提示。
// build.sh 打包时写 Info.plist 自定义键；就地更新脚本随包内置，见 Resources/update.sh）

/// 构建版本：build.sh 打包时写入产物 Info.plist 自定义键（CUBuildVersion，git describe），
/// 运行时读 Bundle。仓库模板没有该键 → 非 build.sh 产物（直接 swiftc 的裸二进制）为 unknown，
/// 此时更新检查自然禁用、菜单显示「版本 unknown」。不生成第二个 .swift：多文件编译下
/// 只有 main.swift 允许 top-level 代码，可执行入口已迁至根目录 main.swift。
enum BuildInfo {
    static let version = (Bundle.main.infoDictionary?["CUBuildVersion"] as? String) ?? "unknown"
}

/// 更新判定的纯逻辑：Release 版本号比较（--self-test 覆盖）。
/// 提示的唯一触发条件是「GitHub 发布了更高版本的 Release」；commit hash 回答的是
/// 「分支动没动」，不代表存在可安装的新版本。
enum UpdateCheck {
    static let apiURL = URL(string: "https://api.github.com/repos/JUNX7764/kimi-usage-menubar/releases?per_page=20")!
    static let repositoryURL = URL(string: "https://github.com/JUNX7764/kimi-usage-menubar")!
    static let releasesPage = repositoryURL.appendingPathComponent("releases", isDirectory: false)
    /// GitHub 匿名限额 60 次/小时/IP，30 分钟一查仅 2 次/小时；ETag/304 条件请求不耗配额
    static let interval: TimeInterval = 30 * 60

    /// 版本号归一化：v1.0.1 / v1.0.1-3-gabc / v1.0.1-dirty → [1, 0, 1]；
    /// 破折号后缀（预发布/dirty/git describe 尾巴）丢弃，任一段非数字视为无法比较
    static func normalized(_ v: String) -> [Int]? {
        guard v.range(of: #"^v?[0-9]+(\.[0-9]+)+(-.+)?\z"#, options: .regularExpression) != nil else {
            return nil
        }
        let core = v.dropFirst(v.hasPrefix("v") ? 1 : 0).prefix { $0 != "-" }
        var parts: [Int] = []
        for seg in core.split(separator: ".") {
            guard let n = Int(seg), n >= 0 else { return nil }
            parts.append(n)
        }
        return parts.isEmpty ? nil : parts
    }

    /// 已装版本是否低于远端 Release 版本。任一侧无法解析（unknown / 裸二进制 / 非法 tag）
    /// = 不提示；逐段数值比较（1.10 > 1.9），短侧补 0（1.2 == 1.2.0）
    static func isOutdated(local: String, remote: String) -> Bool {
        guard var l = normalized(local), var r = normalized(remote) else { return false }
        if l.count < r.count { l.append(contentsOf: repeatElement(0, count: r.count - l.count)) }
        if r.count < l.count { r.append(contentsOf: repeatElement(0, count: l.count - r.count)) }
        for i in 0..<l.count where l[i] != r[i] {
            return l[i] < r[i]
        }
        return false
    }

    /// GitHub 按创建时间倒序返回 Release；空 Release 或附件上传不完整时跳过，
    /// 与 update.sh 选择同一个「最近可安装版本」，避免提示后下载 404。
    static func latestDownloadableRelease(in releases: [[String: Any]]) -> (tag: String, notes: String)? {
        for release in releases {
            // 本地 git describe 可有后缀，远端目标必须满足 update.sh 的 TARGET_TAG 格式。
            guard let tag = release["tag_name"] as? String,
                  tag.range(of: #"^v?[0-9]+(\.[0-9]+)+\z"#, options: .regularExpression) != nil, normalized(tag) != nil,
                  release["draft"] as? Bool != true, release["prerelease"] as? Bool != true
            else { continue }
            let assets = release["assets"] as? [[String: Any]] ?? []
            let names = Set(assets.compactMap { $0["name"] as? String })
            if names.contains("KimiUsage.zip") && names.contains("KimiUsage.zip.sha256") {
                return (tag, release["body"] as? String ?? "")
            }
        }
        return nil
    }

    static func displayNotes(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "本版本暂未提供详细更新说明" }
        return trimmed.components(separatedBy: .newlines).map { line in
            var value = line
            if let range = value.range(of: #"^#{1,6}\s+"#, options: .regularExpression) { value.removeSubrange(range) }
            if let range = value.range(of: #"^\s*[-*]\s+"#, options: .regularExpression) { value.replaceSubrange(range, with: "• ") }
            return value.replacingOccurrences(of: "**", with: "")
        }.joined(separator: "\n")
    }

    static func latestDownloadableTag(in releases: [[String: Any]]) -> String? {
        latestDownloadableRelease(in: releases)?.tag
    }
}

/// 更新检查状态：低频匿名请求 GitHub，失败静默保留旧结论（不打扰主刷新，也不弹任何东西）。
/// 状态只在主线程读写（回调统一 dispatch 回主线程），无需加锁。
final class UpdateChecker {
    static let shared = UpdateChecker()
    private(set) var available = false
    private(set) var targetTag: String?
    private(set) var releaseNotes = ""
    private var etag: String?
    private var hasValidRelease = false
    private var lastCheck: Date?
    private var inFlight = false
    private var waiters: [() -> Void] = []
    private(set) var lastError = false
    typealias Transport = (URLRequest, @escaping (Data?, URLResponse?, Error?) -> Void) -> Void
    private let transport: Transport
    private let localVersion: String

    init(localVersion: String = BuildInfo.version, transport: @escaping Transport = { request, completion in
        URLSession.shared.dataTask(with: request, completionHandler: completion).resume()
    }) {
        self.localVersion = localVersion
        self.transport = transport
    }

    /// force=false 时按 interval 节流；completion 固定主线程回调
    func check(force: Bool = false, completion: @escaping () -> Void = {}) {
        if inFlight { waiters.append(completion); return }
        if !force, let last = lastCheck, (0..<UpdateCheck.interval).contains(Date().timeIntervalSince(last)) {
            completion()
            return
        }
        inFlight = true
        var req = URLRequest(url: UpdateCheck.apiURL, timeoutInterval: 15)
        req.cachePolicy = .reloadIgnoringLocalCacheData   // ETag/304 语义自己管，不用 URLCache
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("KimiUsage/1.0 (menubar; update check)", forHTTPHeaderField: "User-Agent")
        if let etag = etag { req.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        transport(req) { [weak self] data, resp, err in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.inFlight = false
                self.lastCheck = Date()
                let http = resp as? HTTPURLResponse
                let releases = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] }
                self.lastError = !(err == nil && ((http?.statusCode == 304 && self.hasValidRelease) ||
                    (http?.statusCode == 200 && releases != nil)))
                if http?.statusCode == 304 && !self.lastError {
                    // 内容未变：结论保持
                } else if err == nil, http?.statusCode == 200, let releases {
                    // releases 已在上方解析一次，直接复用，不重复解码同一响应体
                    self.hasValidRelease = true
                    if let release = UpdateCheck.latestDownloadableRelease(in: releases) {
                        let tag = release.tag
                        self.releaseNotes = release.notes
                        self.available = UpdateCheck.isOutdated(local: self.localVersion, remote: tag)
                        self.targetTag = self.available ? tag : nil
                    } else {
                        self.available = false
                        self.targetTag = nil
                        self.releaseNotes = ""
                    }
                    self.etag = http?.value(forHTTPHeaderField: "ETag").flatMap { $0.isEmpty ? nil : $0 }
                }
                completion()
                let pending = self.waiters
                self.waiters.removeAll()
                pending.forEach { $0() }
            }
        }
    }
}

enum RemainingColorTier: Equatable {
    case green, normal, orange, red

    init(remaining: Int?) {
        guard let remaining = remaining else { self = .normal; return }
        switch remaining {
        case 80...: self = .green
        case 40..<80: self = .normal
        case 20..<40: self = .orange
        default: self = .red
        }
    }

    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255,
                alpha: 1)
    }

    func color(for appearance: NSAppearance) -> NSColor {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        switch self {
        case .green: return Self.rgb(dark ? 0x96CDA7 : 0x3E8660)
        case .normal: return .labelColor
        case .orange: return Self.rgb(dark ? 0xE5A37D : 0xB46539)
        case .red: return Self.rgb(dark ? 0xF08B94 : 0xC8404A)
        }
    }

    /// 动态颜色：不钉死绘制外观，由系统在每条菜单栏绘制时按该栏外观解析——
    /// 双屏两条栏底色不同（扩展屏全屏深色栏 + 主屏浅色栏）也能各自正确
    func color() -> NSColor {
        NSColor(name: nil) { appearance in self.color(for: appearance) }
    }
}

/// 菜单栏数值的速度差配色：按「剩余 − 匀速参考」的整数百分点差分六档，只供 `StackImage` 数值使用。
/// 面板、月光视图和其余读数继续走 `RemainingColorTier` 的剩余比例配色，两者互不影响。
enum MenuBarPaceTier: Equatable {
    case cyan, green, normal, yellow, orange, red

    /// 正差 = 比匀速参考剩得多（节余），负差 = 超前消耗。剩余为 0 一律红；无差值回常规色。
    static func tier(difference: Int?, exhausted: Bool) -> MenuBarPaceTier {
        if exhausted { return .red }
        guard let difference else { return .normal }
        switch difference {
        case 16...: return .cyan
        case 6...15: return .green
        case 0...5: return .normal
        case (-5)...(-1): return .yellow
        case (-15)...(-6): return .orange
        default: return .red
        }
    }

    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255,
                alpha: 1)
    }

    func color(for appearance: NSAppearance) -> NSColor {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        switch self {
        case .cyan: return Self.rgb(dark ? 0x4FD2E8 : 0x0F7D95)
        case .green: return Self.rgb(dark ? 0x96CDA7 : 0x3E8660)
        case .normal: return .labelColor
        case .yellow: return Self.rgb(dark ? 0xF5D833 : 0x7D6C00)
        case .orange: return Self.rgb(dark ? 0xF59B45 : 0xB85A14)
        case .red: return Self.rgb(dark ? 0xFF6B6B : 0xBC1E2D)
        }
    }

    /// 动态颜色：与 `RemainingColorTier.color()` 同理，由系统按每条菜单栏外观解析。
    func color() -> NSColor {
        NSColor(name: nil) { appearance in self.color(for: appearance) }
    }
}


// MARK: - 自定义下拉面板（typed model + 原生 AppKit 组件）

struct UsagePanelModel: Equatable {
    enum NoticeLevel: Equatable { case info, warning, error }
    struct Notice: Equatable {
        var text: String
        var level: NoticeLevel
        var shortText: String? = nil
    }
    typealias ScanStatus = (error: String?, lastSuccess: Date?, stale: Bool, failedFiles: Int)

    static func scanNotices(work: ScanStatus, cli: ScanStatus) -> [Notice] {
        [("Kimi Work", work), ("API 客户端", cli)].compactMap { name, status in
            if !status.stale && status.error == nil {
                guard status.failedFiles > 0 else { return nil }
                return Notice(text: "\(name) · \(status.failedFiles) 个文件有异常，统计不完整", level: .warning)
            }
            if status.error == nil && status.failedFiles == 0 {
                let last = status.lastSuccess.map { Fmt.dayTime($0) } ?? "--"
                return Notice(text: "\(name) · ⚠ 已过期 · 最后成功 \(last)", level: .warning)
            }
            var parts = [name]
            if status.stale { parts.append("已过期") }
            if let reason = status.error { parts.append(reason) }
            if status.failedFiles > 0 { parts.append("\(status.failedFiles) 个文件有异常") }
            if let last = status.lastSuccess { parts.append("上次成功 " + Fmt.dayTime(last)) }
            return Notice(text: parts.joined(separator: " · "), level: status.error == nil ? .warning : .error)
        }
    }

    struct Quota: Equatable {
        var title: String
        var resetText: String
        var remainingRatio: Double?
        var remaining: Int? { Fmt.quotaTierPercent(remainingRatio) }
        /// 匀速参考 T；nil = 当前窗口缺少可信计算条件，不绘制竖线。
        var pace: QuotaPace? = nil
        /// 窗口结构独立于 pace：即使参考不可用，仍按完整窗口绘制等分圆点。
        var windowDuration: TimeInterval? = nil
        var resetPresentation: QuotaOverview.ResetPresentation? = nil
        var notices: [Notice]

        enum ReadingIssue { case failed, stale }
        var readingIssue: ReadingIssue?
        // 仅存于当前进程的展示快照。不能从脱敏后的账号行或格式化到分钟的日期判断同一轮。
        var generation: Int? = nil
        var resetAt: Date? = nil

        var freshRatio: Double? {
            guard readingIssue == nil, !notices.contains(where: { $0.level != .info }),
                  resetPresentation?.phase != .elapsed, let ratio = remainingRatio,
                  (0...1).contains(ratio) else { return nil }
            return ratio
        }

        enum Change: Equatable { case direct, unchanged, interpolate, expired, reset }

        func change(from old: Self, now: Date) -> Change {
            guard let generation, generation == old.generation, title == old.title,
                  let windowDuration, windowDuration == old.windowDuration,
                  let end = resetAt, let previousEnd = old.resetAt else { return .direct }
            guard let after = freshRatio, end > now else {
                return old.freshRatio != nil && previousEnd == end ? .expired : .direct
            }
            if end != previousEnd {
                // 刚过期又被校时到未来的同一窗口，只恢复读数，不播放重置高光。
                let advanced = end.timeIntervalSince(previousEnd) > QuotaCyclePolicy().resetJitter
                return previousEnd <= now && advanced &&
                    (old.freshRatio != nil || old.resetPresentation?.phase == .elapsed) ? .reset : .direct
            }
            guard let before = old.freshRatio else { return .direct }
            return abs(after - before) > 8 * Double.ulpOfOne ? .interpolate : .unchanged
        }
        var usesReadingDetails: Bool { readingIssue != nil }
        var compactIssue: String? {
            guard let readingIssue, resetPresentation?.phase != .elapsed else { return nil }
            return readingIssue == .stale ? "已过期" : notices.first?.shortText ?? "未更新"
        }

        var divisions: Int { QuotaOverview.divisions(for: windowDuration) }
        var resetDisplayText: String { resetPresentation?.text ?? resetText }
        var resetOriginalText: String { resetPresentation?.originalTime ?? resetText }

        var paceDetail: String? {
            guard let remainingRatio, let pace else { return nil }
            return pace.detail(remainingRatio: remainingRatio,
                               remainingText: Fmt.quotaPct(remainingRatio),
                               referenceText: Fmt.pct(pace.referenceRatio))
        }

        var comparison: QuotaOverview.Comparison? {
            QuotaOverview.comparison(remainingRatio: remainingRatio, pace: pace,
                duration: pace?.subscriptionDuration ?? windowDuration,
                resetElapsed: resetPresentation?.phase == .elapsed,
                degraded: notices.contains { $0.level != .info })
        }

        var allowanceHelp: String {
            guard let detail = comparison?.detail else { return resetOriginalText + "\n匀速估算暂不可用" }
            let basis = windowDuration == QuotaPace.monthDuration
                ? (pace?.subscriptionDuration == nil ? "按 30 天估算" : "按本期实际订阅时长折算")
                : "按整轮时长和剩余额度匀速折算"
            return resetOriginalText + "\n" + detail + "\n" + basis + "，实际可用时长取决于使用速度。"
        }
    }
    struct TokenModel: Equatable {
        var name: String
        var total: String
        var input: String
        var output: String
    }
    struct TokenBucket: Equatable {
        var summaryLabel: String
        var detailLabel: String
        var total: String
        var input: String
        var output: String
        var models: [TokenModel]
    }
    struct TokenSection: Equatable {
        var readFailed = false
        var title: String
        var accent: PanelAccent
        var buckets: [TokenBucket]
        var notices: [Notice]
    }
    enum ComparisonDirection: Equatable { case up, down, flat }
    struct BriefDay: Equatable {
        var label: String        // MM/DD
        var total: Double
        var input: Double
        var output: Double
        var covered: Bool        // false = 覆盖未证实：缺失占位，不补零
        var isToday: Bool
        // 部分来源读取失败仍展示可用柱，但不可当作一个完整历史日比较。
        var scanComplete = true
        var reading: KimiDailyComparison.Reading {
            .init(covered: covered && scanComplete, isToday: isToday, total: total)
        }
    }
    struct BriefComparison: Equatable {
        var label: String        // 较昨日 / 较前 7 天
        var text: String         // +17.7% / −3.3% / 持平 / 新增 / —（数据不足）
        var direction: ComparisonDirection
        var detail: String       // 具体日期区间与公式（悬停 / VoiceOver）
    }
    struct BriefSection: Equatable {
        var readFailed = false
        var days: [BriefDay]
        var day: BriefComparison
        var week: BriefComparison
        var notices: [Notice]
    }
    struct ToolRow: Equatable {
        var id: TokenAggregator.ToolID
        var name: String
        var total: String
        var share: Double        // 0...1
        var shareText: String
        var status: String
        var exactTotal: String
        var breakdown: String
        var detail: String { "\(status) · \(exactTotal) Token · 占比 \(shareText)\n\(breakdown)" }
        var supplementalDetail: String { "\(status) · \(exactTotal) Token\n\(breakdown)" }
    }
    struct ToolsSection: Equatable {
        var readFailed = false
        var scanComplete = true
        var periods: [[ToolRow]] // [今日, 近 7 天, 近 30 天]
        var notices: [Notice]
    }
    struct CacheRow: Equatable {
        var name: String         // 模型显示名 /「整体」
        var hitText: String      // "97% 命中" / "— 命中"（整数百分比；「—」= 窗口内无缓存读写证据）
        var inputText: String    // "输入196M"（Fmt.tokens）
        var isOverall: Bool      // 「整体」行恒置顶，不可展开
        var hitRatio: Double? = nil   // 原始比率用于月相标尺。无证据时不绘制，区别于真实 0%。
    }
    /// v2 来源行：可展开的逐源汇总（id 为 ToolID.rawValue，控制器 expandedCacheSources 键）；
    /// models 为该源窗口内模型行（input 降序、input ≤ 0 已过滤），同模型跨源各自显示该源数字。
    struct CacheSourceRow: Equatable {
        var id: String
        var name: String
        var hitText: String
        var inputText: String
        var models: [CacheRow]
        var hitRatio: Double? = nil
    }
    /// 单窗口行集：「整体」行置顶不可展开；零用量源不出行；来源行按窗口 input 降序
    /// （tie 按 ToolID 固定序）；整体行与来源行分子分母同源装配。
    struct CachePeriodRows: Equatable {
        var overall: CacheRow?
        var sources: [CacheSourceRow]
    }
    struct CacheSection: Equatable {
        var readFailed = false
        var scanComplete = true
        var periods: [CachePeriodRows] // [今日, 近 7 天, 近 30 天]；每段「整体」行恒置顶
        /// 由各源快照对预计算三窗口行（v2 来源行结构）。分母复用现有聚合的各模型窗口 input
        /// （与「本机用量」同源，不重算）；input ≤ 0 不进任何行（除零守卫，也不出行）；
        /// 窗口内 cache_read == 0 且 cache_creation == 0 → 「—」（区分「无缓存证据」与「0% 命中」）；
        /// 零用量源不显示行；来源行按窗口 input 降序（tie 按 ToolID 固定序）；
        /// 「整体」= 保留源合并（全来源全模型合计比值，全部模型无证据 → 同「—」规则），
        /// 数学与 v1 全源合并一致。
        static func building(sources: [TokenAggregator.CacheSnapshot.SourcePair],
                             now: Date = Date()) -> CacheSection {
            // 「整体」= 保留源合并（与 v1 全源合并同数学）；行内模型与来源合计同口径：
            // 仅 input > 0 的模型进入分子分母（input ≤ 0 不进任何行）。
            var mergedModelDays: TokenAggregator.ModelDays = [:]
            var mergedCacheDays: TokenAggregator.CacheDays = [:]
            for source in sources {
                TokenAggregator.mergeModelDays(into: &mergedModelDays, from: source.modelDays)
                TokenAggregator.mergeCacheDays(into: &mergedCacheDays, from: source.cacheDays)
            }
            let mergedStats = TokenAggregator.statWindows(mergedModelDays, now: now)
            let mergedCaches = TokenAggregator.cacheWindows(mergedCacheDays, now: now)
            struct SourceWindow {
                let id: TokenAggregator.ToolID
                let stat: TokenStat
                let cache: [String: [Double]]
                let displayInput: Double   // 来源行排序键：input > 0 模型的 input 合计
            }
            let toolOrder = TokenAggregator.ToolID.allCases
            let entries: [[SourceWindow]] = sources.map { source in
                let stats = TokenAggregator.statWindows(source.modelDays, now: now)
                let caches = TokenAggregator.cacheWindows(source.cacheDays, now: now)
                return [(stats.today, caches.today), (stats.week, caches.week), (stats.month, caches.month)]
                    .map { stat, cache in
                        let displayInput = stat.models.values
                            .filter { $0.input > 0 }.reduce(0) { $0 + $1.input }
                        return SourceWindow(id: source.id, stat: stat, cache: cache, displayInput: displayInput)
                    }
            }
            // 「—」规则：窗口内 cache_read 与 cache_creation 均为 0 → 「—」，区分「无缓存数据」与「0% 命中」
            func hitRate(_ read: Double, _ creation: Double, input: Double) -> (text: String, ratio: Double?) {
                guard read > 0 || creation > 0, input.isFinite, input > 0,
                      read >= 0, read <= input else { return ("— 命中", nil) }
                let ratio = read / input
                return ("\(Int((ratio * 100).rounded()))% 命中", ratio)
            }
            func overallRow(_ stat: TokenStat, _ cache: [String: [Double]]) -> CacheRow? {
                let models = stat.models.filter { $0.value.input > 0 }
                guard !models.isEmpty else { return nil }
                var totalInput = 0.0, totalRead = 0.0, totalCreation = 0.0
                for (model, value) in models {
                    let cacheValue = cache[model] ?? [0, 0]
                    totalInput += value.input
                    totalRead += cacheValue[0]
                    totalCreation += cacheValue[1]
                }
                let hit = hitRate(totalRead, totalCreation, input: totalInput)
                return CacheRow(name: "整体", hitText: hit.text,
                                inputText: "输入\(Fmt.tokens(totalInput))", isOverall: true, hitRatio: hit.ratio)
            }
            func sourceRow(_ window: SourceWindow) -> CacheSourceRow? {
                // 嵌套模型行：input 降序（tie 按模型名）；input ≤ 0 不进任何行
                let models = window.stat.models.filter { $0.value.input > 0 }
                    .sorted { lhs, rhs in
                        if lhs.value.input != rhs.value.input { return lhs.value.input > rhs.value.input }
                        return lhs.key < rhs.key
                    }
                guard !models.isEmpty else { return nil }   // 零用量源不显示行
                var modelRows: [CacheRow] = []
                var totalInput = 0.0, totalRead = 0.0, totalCreation = 0.0
                for (model, value) in models {
                    let cacheValue = window.cache[model] ?? [0, 0]
                    totalInput += value.input
                    totalRead += cacheValue[0]
                    totalCreation += cacheValue[1]
                    let modelHit = hitRate(cacheValue[0], cacheValue[1], input: value.input)
                    modelRows.append(CacheRow(name: TokenAggregator.modelDisplayName(model),
                                              hitText: modelHit.text,
                                              inputText: "输入\(Fmt.tokens(value.input))", isOverall: false,
                                              hitRatio: modelHit.ratio))
                }
                let sourceHit = hitRate(totalRead, totalCreation, input: totalInput)
                return CacheSourceRow(id: window.id.rawValue, name: window.id.displayName,
                                      hitText: sourceHit.text, inputText: "输入\(Fmt.tokens(totalInput))",
                                      models: modelRows, hitRatio: sourceHit.ratio)
            }
            var periods: [CachePeriodRows] = []
            for index in 0..<3 {
                // 来源行排序：窗口 input 降序，tie 按 ToolID 固定序；零用量源（无行）不占位
                let ordered = entries
                    .map { $0[index] }
                    .sorted { lhs, rhs in
                        if lhs.displayInput != rhs.displayInput { return lhs.displayInput > rhs.displayInput }
                        return (toolOrder.firstIndex(of: lhs.id) ?? 0) < (toolOrder.firstIndex(of: rhs.id) ?? 0)
                    }
                    .compactMap { sourceRow($0) }
                periods.append(CachePeriodRows(
                    overall: overallRow([mergedStats.today, mergedStats.week, mergedStats.month][index],
                                        [mergedCaches.today, mergedCaches.week, mergedCaches.month][index]),
                    sources: ordered))
            }
            return CacheSection(periods: periods)
        }
    }

    var updateItem: NSMenuItem?
    var title: String
    var planName: String?        // 套餐名标签（缺失隐藏）
    var accountLine: String?     // 头部账号行（CodexUsage 同款布局：标题行下一行账号信息）
    var quotas: [Quota]
    var usage: TokenSection      // 本机用量：合并本机全部来源，口径见 docs/DEVELOPMENT.md
    var brief: BriefSection      // 每日趋势 · 本机：近 30 天日图 + 较昨日/较前 7 天
    var tools: ToolsSection      // 工具明细：逐来源占比
    var cache: CacheSection = CacheSection(periods: [])   // 缓存命中：三窗口预计算行（分子分母同源装配）
    var history: QuotaCycleSnapshot   // 月度额度回顾：typed 快照，视图不读磁盘/网络/凭据
    var historyLastRecordOnly = false
    var historyResetElapsed = false   // 只比较跨过重置点的状态变化，不让时钟使每次面板刷新都重建。
    var notices: [Notice]
    var version: String
    var refreshItem: NSMenuItem
    /// 底栏单行化（2026-11-22）：quotaLastOKText = 5 小时额度成功时间展示文案（HH:mm），
    /// 空串 = 无数据（底栏显示「—」）；refreshInFlight 仅手动刷新在飞为 true，
    /// 自动 10s 轮询不置位；fiveHourErrorLine = 5 小时额度失败行（含「最后成功」原文，
    /// 与额度卡 notice 同源），nil = 无失败。
    var quotaLastOKText: String = ""
    /// 手动操作实际在飞：从首次点击起立即为 true，用于防重入和完成回执。
    var refreshInFlight: Bool = false
    /// 约 0.2 秒后才为 true；底栏仅据此切换“刷新中…”，快速完成不闪屏。
    var refreshBusyVisible: Bool = false
    var fiveHourErrorLine: String?
    var loginRequired = false
    var scanningLocalUsage = false

    /// 到期等待、部分成功和真实零余额仍按窗口分行展示。
    var quotaPlaceholder: String? {
        guard !quotas.isEmpty,
              quotas.allSatisfy({ $0.remainingRatio == nil && $0.resetPresentation?.phase != .elapsed }) else { return nil }
        if loginRequired { return "请先登录 Kimi 桌面端，再点下方刷新。" }
        if quotas.allSatisfy({ $0.notices.isEmpty }) { return "正在读取账号额度…" }
        if quotas.allSatisfy({ !$0.notices.isEmpty }) { return "暂时无法读取额度，请稍后刷新。" }
        return nil
    }

    /// 等值比较（供面板展开期间「无变化跳过重建」使用，L1 半项）。
    /// 模型树全量核查过：嵌套类型均为纯值语义（无 NSObject/NSView/class 字段），
    /// QuotaCycleSnapshot 已是值类型 Equatable；NSMenuItem 实例字段（refreshItem，
    /// 自启开关与退出项不在面板模型——唯一入口在 ⚙ 面板设置菜单）是唯一的引用字段，
    /// 每轮重建都是新实例，指针比较永不等（CodexUsage 教训），故排除出比较：
    /// refreshItem 标题/动作/快捷键恒定，updateItem 以有无代理（更新按钮行显隐）。
    /// 底栏成功时间为 HH:mm 分钟粒度、brief 日标签为日粒度——
    /// 按各自展示精度参与比较，跨分钟/跨日内容真变时重建，显示语义不变；
    /// 其余文本/数值均来自既有存储快照，轮内稳定。
    static func == (lhs: UsagePanelModel, rhs: UsagePanelModel) -> Bool {
        (lhs.updateItem == nil) == (rhs.updateItem == nil)
            && lhs.title == rhs.title
            && lhs.planName == rhs.planName
            && lhs.accountLine == rhs.accountLine
            && lhs.quotas == rhs.quotas
            && lhs.usage == rhs.usage
            && lhs.brief == rhs.brief
            && lhs.tools == rhs.tools
            && lhs.cache == rhs.cache
            && lhs.history == rhs.history
            && lhs.historyResetElapsed == rhs.historyResetElapsed
            && lhs.historyLastRecordOnly == rhs.historyLastRecordOnly
            && lhs.notices == rhs.notices
            && lhs.version == rhs.version
            && lhs.quotaLastOKText == rhs.quotaLastOKText
            && lhs.refreshInFlight == rhs.refreshInFlight
            && lhs.refreshBusyVisible == rhs.refreshBusyVisible
            && lhs.fiveHourErrorLine == rhs.fiveHourErrorLine
            && lhs.loginRequired == rhs.loginRequired
            && lhs.scanningLocalUsage == rhs.scanningLocalUsage
    }
}

// MARK: - 仅面板展示副本：脱敏、失败汇总与刷新回执（不修改真实账号/凭据模型）

extension UsagePanelModel {
    func hidingAccountInfo() -> Self {
        var display = self
        if accountLine != nil { display.accountLine = "当前账号" }
        return display
    }

    /// 保留原始异常用于刷新判定和辅助功能。相同原因、相同成功时间的多个窗口只列一行。
    var readingDetails: [String] {
        var groups: [(titles: [String], text: String)] = []
        for quota in quotas where !loginRequired && quota.usesReadingDetails {
            for item in quota.notices {
                if let i = groups.firstIndex(where: { $0.text == item.text }) {
                    if !groups[i].titles.contains(quota.title) { groups[i].titles.append(quota.title) }
                } else {
                    groups.append(([quota.title], item.text))
                }
            }
        }
        let quotaDetails = groups.map { $0.titles.joined(separator: "、") + " · " + $0.text }
        return quotaDetails + (usage.readFailed ? usage.notices.map(\.text) : [])
    }

    // 失败回执依据原始读数，不能因为原因从卡片移进详情就误报刷新成功。
    var hasRefreshFailure: Bool {
        if usage.readFailed || brief.readFailed || tools.readFailed || cache.readFailed
            || (!loginRequired && (fiveHourErrorLine != nil || quotas.contains { $0.notices.contains { $0.level == .error } })) {
            return true
        }
        return [usage.notices, brief.notices, tools.notices, notices].contains { $0.contains { $0.level == .error } }
    }

    static func refreshWindows(_ quotas: [Quota]) -> [KimiPanelRefreshResult.Window] {
        quotas.map { quota in
            KimiPanelRefreshResult.Window(
                title: quota.title,
                remaining: quota.remainingRatio,
                valid: quota.freshRatio != nil && quota.notices.isEmpty)
        }
    }

    /// 回执只属于产生它的那组读数。倒计时、匀速参考或历史快照单独更新不撤销回执。
    func keepsRefreshReceipt(from previous: Self) -> Bool {
        guard !loginRequired, !hasRefreshFailure, quotas.count == previous.quotas.count else { return false }
        return zip(previous.quotas, quotas).allSatisfy { a, b in
            a.generation == b.generation && a.title == b.title && a.windowDuration == b.windowDuration
                && a.resetAt == b.resetAt && a.remainingRatio == b.remainingRatio
                && b.freshRatio != nil && b.notices.isEmpty
        }
    }

    func refreshResult(from before: [Quota], recovering: Bool = false, now: Date = Date()) -> KimiPanelRefreshResult? {
        guard !hasRefreshFailure, !loginRequired, before.count == quotas.count,
              let generation = quotas.first?.generation else { return nil }
        var confirmed = [Int]()
        for (i, b) in quotas.enumerated() {
            let a = before[i]
            guard a.generation == generation, b.generation == generation, a.title == b.title,
                  a.windowDuration == b.windowDuration, b.windowDuration != nil,
                  b.freshRatio != nil, b.notices.isEmpty, b.resetAt.map({ $0 > now }) ?? true else { return nil }
            if recovering { continue }
            guard a.freshRatio != nil, a.notices.isEmpty else { return nil }
            // 缺时间的窗口可正常读取，但不能推断它的增减，也不能据此宣称全部无变化。
            guard let oldEnd = a.resetAt, let end = b.resetAt else { continue }
            guard oldEnd == end else { return nil }
            confirmed.append(i)
        }
        if recovering { return .init(text: "已恢复更新", changedWindows: []) }
        let result = KimiPanelRefreshResult.comparing(Self.refreshWindows(confirmed.map { before[$0] }),
            Self.refreshWindows(confirmed.map { quotas[$0] }), format: Fmt.quotaPct)
        if confirmed.count < quotas.count, result?.changedWindows.isEmpty ?? true {
            return .init(text: "刷新成功", changedWindows: [])
        }
        return result
    }
}

enum PanelAccent: Equatable {
    case codex, external

    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255,
                alpha: 1)
    }

    var color: NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            switch self {
            case .codex: return Self.rgb(dark ? 0x85B5ED : 0x204B80)
            case .external: return Self.rgb(dark ? 0x86BDE8 : 0x2B6F9E)
            }
        }
    }

    var symbol: String {
        switch self {
        case .codex: return "square.stack.3d.up.fill"
        case .external: return "square.stack.3d.up"
        }
    }
}

enum PanelUI {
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

    static func label(_ text: String, size: CGFloat = 12,
                      weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor,
                      wrapping: Bool = true,
                      monospacedDigits: Bool = false) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = monospacedDigits
            ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
            : NSFont.systemFont(ofSize: size, weight: weight)
        label.textColor = color == .secondaryLabelColor ? KimiPanelMaterial.secondary : color
        label.maximumNumberOfLines = wrapping ? 0 : 1
        label.cell?.lineBreakMode = wrapping ? .byWordWrapping : .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    static func symbol(_ name: String, size: CGFloat = 16,
                       color: NSColor = .secondaryLabelColor) -> NSImageView {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        let view = NSImageView(image: image ?? NSImage())
        view.contentTintColor = color
        view.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }

    static func spacer() -> NSView {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.init(1), for: .horizontal)
        view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return view
    }

    static func separator() -> NSBox {
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return line
    }

    static func notices(_ notices: [UsagePanelModel.Notice]) -> [NSView] {
        notices.map { notice in
            let color: NSColor
            switch notice.level {
            case .info: color = .secondaryLabelColor
            // 语义色：warning/数据过期统一橙色，与 RemainingColorTier.orange 同款动态色
            case .warning: color = RemainingColorTier.orange.color()
            case .error: color = .systemRed
            }
            return label(notice.text, size: 11, color: color)
        }
    }

    /// 卡片统一头部：图标固定 14pt，标题统一 12pt semibold，尾部依次放入 accessory 视图。
    /// 不折叠的额度标题与可折叠的 KimiSectionHeading 使用相同的间距和字号。
    static func cardHeader(icon: String, iconColor: NSColor = PanelAccent.codex.color, title: String,
                           trailing: [NSView] = []) -> NSStackView {
        let header = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
        header.addArrangedSubview(PanelUI.symbol(icon, size: 14, color: iconColor))
        header.addArrangedSubview(PanelUI.label(title, size: 12, weight: .semibold, wrapping: false))
        header.addArrangedSubview(PanelUI.spacer())
        for view in trailing { header.addArrangedSubview(view) }
        return header
    }

}

/// 面板背景样式（头部「背景样式」菜单的三选一）：
/// - solid：自绘纯色层（PanelSolidBackgroundView，opacity=1）
/// - liquidGlass：macOS 26+ 原生 Popover 背景与逐卡玻璃，旧系统降级为经典毛玻璃。
/// - classicMaterial：NSVisualEffectView(.popover) 加中性遮罩降低桌面透色。
/// 持久化使用单个 UserDefaults key；缺省与非法值一律回退 solid。
enum PanelBackgroundStyle: String, CaseIterable {
    case solid
    case liquidGlass
    case classicMaterial

    static let defaultsKey = "panelBackgroundStyle"

    var menuTitle: String {
        switch self {
        case .solid: return "纯色"
        case .liquidGlass: return "液态玻璃"
        case .classicMaterial: return "经典毛玻璃"
        }
    }

    /// 缺省（nil/空）与非法值都回退 solid，不让坏数据挡住面板。
    static func parse(_ raw: String?) -> PanelBackgroundStyle {
        return PanelBackgroundStyle(rawValue: raw ?? "") ?? .solid
    }
}

/// 样式存取隔离：生产读写 standard UserDefaults 的单 key；--self-test 经 beginMemoryOverride
/// 换成进程内存字典——绝不在用户 Preferences 创建 suite plist，也不读写真实偏好。
/// 仅主线程访问（生产：样式选择在主线程菜单动作；测试：单线程启动前阶段）。
enum PanelBackgroundStyleStore {
    private static var memoryBackend: [String: String]?

    /// --self-test 启用内存 backend；返回值用于恢复生产存取（配合 defer）。
    @discardableResult
    static func beginMemoryOverride() -> () -> Void {
        memoryBackend = [:]
        return { memoryBackend = nil }
    }

    /// --self-test 注入原始存储值（含非法值）验证回退；仅内存 backend 下生效。
    static func setRawForTest(_ raw: String) {
        memoryBackend?[PanelBackgroundStyle.defaultsKey] = raw
    }

    /// --self-test 检查底层是否仍为空（缺省/未持久化断言）。
    static var hasValueForTest: Bool {
        return memoryBackend?[PanelBackgroundStyle.defaultsKey] != nil
    }

    static func load() -> PanelBackgroundStyle {
        let raw: String?
        if let memoryBackend {
            raw = memoryBackend[PanelBackgroundStyle.defaultsKey]
        } else {
            raw = UserDefaults.standard.string(forKey: PanelBackgroundStyle.defaultsKey)
        }
        return PanelBackgroundStyle.parse(raw)
    }

    static func save(_ style: PanelBackgroundStyle) {
        if memoryBackend != nil {
            memoryBackend?[PanelBackgroundStyle.defaultsKey] = style.rawValue
        } else {
            UserDefaults.standard.set(style.rawValue, forKey: PanelBackgroundStyle.defaultsKey)
        }
    }
}

final class PanelSolidBackgroundView: NSView {
    var moon = false { didSet { if oldValue != moon { needsDisplay = true } } }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (moon ? MoonPalette.paper : KimiPanelMaterial.canvas).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

class PanelActionButton: NSButton {
    enum Style {
        case plain, prominent
        /// 底栏版本胶囊专用视觉态（常驻 6% / hover 12%），只影响该按钮，
        /// 不改动其他按钮的普通 hover 分支（0/8%）。
        case pillNeutral
        case moonHeader
        /// 轻量操作：蓝色浅底，悬停时加深。
        case accentSubtle
    }

    /// 经典版在底栏保留原胶囊，月相版在固定页眉展示同一版本、更新状态和检查入口。
    static func versionButton(model: UsagePanelModel, target: AnyObject?, moon: Bool) -> PanelActionButton {
        let shortVersion = model.version.hasPrefix("版本 ")
            ? String(model.version.dropFirst("版本 ".count)) : model.version
        let version = PanelActionButton()
        version.style = moon ? .moonHeader : .pillNeutral
        version.available = moon && model.updateItem != nil
        version.target = target
        version.action = #selector(UsagePanelController.requestUpdateCheck)
        version.isBordered = false
        version.setButtonType(.momentaryChange)
        (version.cell as? NSButtonCell)?.highlightsBy = []
        version.cell?.wraps = false   // 单行硬保证：wrap 布局会把内部 title field 撑出边界、破坏单行居中
        version.wantsLayer = true
        version.layer?.cornerRadius = 12
        version.alignment = .center
        // attributedTitle 不吃 button.alignment：富文本按字符串自身段落属性排版（缺省左对齐），
        // 显式居中段落才能保证胶囊左右 padding 对称
        let versionParagraph = NSMutableParagraphStyle()
        versionParagraph.alignment = .center
        version.attributedTitle = NSAttributedString(string: shortVersion, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: moon ? (version.available ? MoonPalette.gold : MoonPalette.mist) : NSColor.labelColor,
            .paragraphStyle: versionParagraph])
        if !moon { version.toolTip = "\(BuildInfo.version) · 点击检查更新" }
        version.setAccessibilityLabel("\(model.version)，点击检查更新")
        if moon { version.setAccessibilityHelp(BuildInfo.version) }
        version.identifier = NSUserInterfaceItemIdentifier(moon ? "PanelRole.header.version" : "PanelRole.footer.version")
        version.heightAnchor.constraint(equalToConstant: 24).isActive = true
        version.widthAnchor.constraint(greaterThanOrEqualToConstant: ceil(version.attributedTitle.size().width) + (moon ? 14 : 24)).isActive = true
        // 更新圆点：钉挂胶囊右上（top/trailing −2，可越界 2pt），有可用更新才显示；
        // 纯展示不截获点击（PanelActionButton.hitTest 承接整个胶囊区域）
        let dot = PanelAccentDotView()
        dot.moon = moon
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.layer?.masksToBounds = true
        dot.isHidden = model.updateItem == nil
        version.addSubview(dot)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
            dot.topAnchor.constraint(equalTo: version.topAnchor, constant: -2),
            dot.trailingAnchor.constraint(equalTo: version.trailingAnchor, constant: -2)])
        return version
    }

    var menuItem: NSMenuItem?
    var menuTracking = false { didSet { needsDisplay = true } }
    private var available = false
    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            needsDisplay = true
            // 重建控件的操作在动作接收处播放一次，避免按下和派发各弹一次。
            if isEnabled && isHighlighted, identifier?.rawValue != "PanelRole.footer.details",
               identifier?.rawValue != "kimi-trend-range" { PanelMotion.press(self) }
        }
    }
    var style: Style = .plain { didSet { needsDisplay = true } }
    private var hovered = false { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let pressed = isEnabled && isHighlighted
            let active = isEnabled && (hovered || menuTracking || pressed)
            let tint: NSColor
            switch style {
            case .prominent:
                tint = NSColor(srgbRed: 0.06, green: 0.16, blue: 0.32, alpha: pressed ? 0.64 : active ? 0.83 : 1)
            case .plain:
                let more = identifier?.rawValue == "PanelRole.footer.details"
                tint = (more ? MoonDetailSection.ink : NSColor.labelColor)
                    .withAlphaComponent(pressed ? 0.24 : active ? 0.15 : (more ? 0.08 : 0))
                if more { layer?.cornerRadius = 8 }
            case .pillNeutral:
                tint = NSColor.labelColor.withAlphaComponent(pressed ? 0.22 : active ? 0.14 : 0.06)
            case .moonHeader:
                tint = (available ? MoonPalette.gold : NSColor.white)
                    .withAlphaComponent(pressed ? 0.26 : active ? 0.16 : (available ? 0.09 : 0))
            case .accentSubtle:
                tint = PanelAccent.codex.color.withAlphaComponent(pressed ? 0.32 : active ? 0.22 : 0.13)
                layer?.cornerCurve = .continuous
                layer?.cornerRadius = identifier?.rawValue == "PanelRole.footer.refresh" ? 14 : 8
            }
            PanelMotion.tint(self, tint)
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    // 行内文本/附件（版本胶囊右上角更新圆点等）只负责显示；整个按钮区域统一接收鼠标事件，
    // 圆点等纯展示子视图不截获点击。
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHiddenOrHasHiddenAncestor else { return nil }
        guard let parent = superview else { return super.hitTest(point) }
        return bounds.contains(convert(point, from: parent)) ? self : nil
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
}

/// 6px 更新提示圆点（版本胶囊右上角钉挂，可越出按钮边界 2pt）：主题蓝 accent 随明暗外观
/// 即时刷新；纯展示不参与命中——PanelActionButton.hitTest 对 bounds 内点一律返回按钮自身，
/// 圆点不会截获点击（点击区域保持整个胶囊）。
final class PanelAccentDotView: NSView {
    var moon = false
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (moon ? MoonPalette.gold : PanelAccent.codex.color).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// 面板根容器：底栏退出按钮移除后 ⌘Q 失去常驻 responder（NSMenuItem keyEquivalent 仅在
/// 菜单跟踪期间有效），在此兜底拦截面板窗口内的 ⌘Q 转交 quitHandler（先收起面板再退出，
/// 与旧 footer 退出按钮的 performAction 语义一致）；其余按键原样交还 super（子视图遍历继续，
/// 刷新胶囊的 ⌘R 不受影响，也不抢系统级 ⌘ 组合键）。
final class PanelRootView: NSView {
    var quitHandler: (() -> Void)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "q" {
            quitHandler?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

class PanelCardView: NSView {
    // Kimi 的四列用量表比 GLM 更占横向空间，采用比 GLM 14pt 更紧凑的内边距。
    static let contentInset: CGFloat = 10
    static let verticalInset: CGFloat = 10

    let contentStack = PanelUI.stack(spacing: 4)
    let surface = KimiCardSurface(frame: .zero)

    init(padding: CGFloat? = nil) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = KimiPanelMaterial.radius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = false
        surface.frame = bounds
        surface.autoresizingMask = [.width, .height]
        addSubview(surface)
        let horizontalPadding = padding ?? Self.contentInset
        let verticalPadding = padding ?? Self.verticalInset
        addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: topAnchor, constant: verticalPadding),
            contentStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontalPadding),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -horizontalPadding),
            contentStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -verticalPadding)
        ])
    }

    convenience init(containing view: NSView, padding: CGFloat? = nil) {
        self.init(padding: padding)
        PanelUI.addFullWidth(view, to: contentStack)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

}

final class PanelHeaderView: NSView {
    /// 标题行右侧「面板设置」按钮（无 target/action 时为 nil）。
    private(set) var panelSettingsButton: NSButton?
    /// settingsTarget/settingsAction：标题行右侧 ⚙ 统一面板设置入口（生产由 UsagePanelController 注入）。
    init(model: UsagePanelModel, settingsTarget: AnyObject? = nil, settingsAction: Selector? = nil, moon: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        // 最外层一行：icon + 标题区 + 弹性间隔 + 面板设置按钮（24×24）。
        // 按钮固定在 header trailing，套餐文字长短只影响中间标题区。
        let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 8)
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 32),
            icon.heightAnchor.constraint(equalToConstant: 32)
        ])
        if !moon { row.addArrangedSubview(icon) }
        let titles = PanelUI.stack(spacing: 2)
        titles.alignment = .leading
        let titleRow = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
        let title = PanelUI.label(moon ? "Kimi" : model.title, size: moon ? 19 : 15, weight: .semibold,
                                  color: moon ? .white : .labelColor, wrapping: false)
        // 标题与套餐都完整保留；横向空间不足时只压缩下方账号行，避免刷新后标题被截断。
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        titleRow.addArrangedSubview(title)
        if let plan = model.planName, !plan.isEmpty {
            let tag: NSView
            if moon {
                let field = PanelUI.label(" ·  " + plan, size: 11.5, color: MoonPalette.mist, wrapping: false)
                field.allowsExpansionToolTips = true
                tag = field
            } else {
                tag = PlanTagView(text: plan)
                tag.toolTip = plan
            }
            tag.setAccessibilityLabel("套餐 \(plan)")
            titleRow.addArrangedSubview(tag)
        }
        PanelUI.addFullWidth(titleRow, to: titles)
        if let accountLine = model.accountLine, !accountLine.isEmpty {
            // 长昵称不换行，截断展开也只使用当前面板已处理过的账号文字。
            let accountLabel = PanelUI.label(accountLine, size: 11, color: moon ? MoonPalette.mist : KimiPanelMaterial.secondary, wrapping: false)
            accountLabel.setPanelTextHelp(accountLine, moon: moon)
            PanelUI.addFullWidth(accountLabel, to: titles)
        }
        row.addArrangedSubview(titles)
        row.addArrangedSubview(PanelUI.spacer())
        if moon {
            let version = PanelActionButton.versionButton(model: model, target: settingsTarget, moon: true)
            row.addArrangedSubview(version)
            row.setCustomSpacing(3, after: version)
        }
        if let settingsTarget, let settingsAction {
            // 右上角 ⚙ 设置入口（PanelActionButton 自带 hover 底）：image-only、24×24 +
            // cornerRadius 12 = 圆形 hover 底。target/action 直连 showPanelSettingsMenu，
            // 不经 performAction（menuItem 为 nil 的按钮走按钮自身 target/action，见其兜底）。
            let settingsButton = PanelActionButton()
            if moon { settingsButton.style = .moonHeader }
            settingsButton.isBordered = false
            settingsButton.setButtonType(.momentaryChange)
            (settingsButton.cell as? NSButtonCell)?.highlightsBy = []
            settingsButton.image = NSImage(systemSymbolName: "gearshape",
                                           accessibilityDescription: "面板设置")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: moon ? 13 : 11, weight: .medium))
            settingsButton.imagePosition = .imageOnly
            settingsButton.contentTintColor = moon ? MoonPalette.mist : KimiPanelMaterial.secondary
            settingsButton.identifier = NSUserInterfaceItemIdentifier("PanelRole.header.settings")
            settingsButton.target = settingsTarget
            settingsButton.action = settingsAction
            settingsButton.wantsLayer = true
            settingsButton.layer?.cornerRadius = 12
            settingsButton.toolTip = "面板设置"
            settingsButton.setAccessibilityLabel("面板设置")
            settingsButton.widthAnchor.constraint(equalToConstant: 24).isActive = true
            settingsButton.heightAnchor.constraint(equalToConstant: 24).isActive = true
            row.addArrangedSubview(settingsButton)
            panelSettingsButton = settingsButton
        }
        addSubview(row)
        PanelUI.pin(row, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 套餐名标签：新旧套餐分别显示原名，仅共用视觉等级。
final class PlanTagView: NSView {
    private let label: NSTextField
    private let tierColor: NSColor

    static func presentation(for text: String) -> (name: String, color: NSColor) {
        let hex: UInt32
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let displayName: String
        switch name {
        case "FREE": hex = 0x949BA6; displayName = name
        case "GO", "ANDANTE": hex = 0x16A6A1; displayName = name == "ANDANTE" ? "Andante" : name
        case "PLUS", "MODERATO": hex = 0x2887E8; displayName = name == "MODERATO" ? "Moderato" : name
        case "PRO", "ALLEGRETTO": hex = 0x8B5CF6; displayName = name == "ALLEGRETTO" ? "Allegretto" : name
        case "MAX", "ALLEGRO": hex = 0xE2A23A; displayName = name == "ALLEGRO" ? "Allegro" : name
        case "ULTRA", "VIVACE": hex = 0xE46B45; displayName = name == "VIVACE" ? "Vivace" : name
        default: hex = 0x949BA6; displayName = "UNKNOWN"
        }
        return (displayName, NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                       green: CGFloat((hex >> 8) & 0xff) / 255,
                       blue: CGFloat(hex & 0xff) / 255, alpha: 1))
    }

    init(text: String) {
        let presentation = Self.presentation(for: text)
        tierColor = presentation.color
        label = PanelUI.label(presentation.name, size: 11, color: tierColor, wrapping: false)
        label.lineBreakMode = .byTruncatingTail
        // 优先保留套餐全名；空间不足时让账号行和弹性间隔先收缩。
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            widthAnchor.constraint(lessThanOrEqualToConstant: 150),
            heightAnchor.constraint(equalToConstant: 18)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = self.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            self.layer?.backgroundColor = self.tierColor.withAlphaComponent(dark ? 0.20 : 0.12).cgColor
            self.layer?.cornerRadius = 5
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class QuotaProgressView: NSView, PanelMotionParticipant {
    private let shine = CAGradientLayer()
    var motionRatio: Double? {
        guard !muted, let remainingRatio, bounds.width > 0 else { return nil }
        guard fill.animation(forKey: "fusion.fill") != nil, let visible = fill.presentation() else { return remainingRatio }
        return min(1, max(0, Double(visible.bounds.width / bounds.width)))
    }

    func reveal(from old: Double? = nil, delay: TimeInterval = 0) {
        guard !muted, let ratio = remainingRatio, window != nil, !PanelMotion.reduced,
              !visibleRect.isEmpty, bounds.width > 0 else { return }
        let width = fill.bounds.width
        let start = old.map { CGFloat($0) * bounds.width } ?? (width * 0.14)
        if !showsComparison && abs(start - width) > 0.5 {
            PanelMotion.animate(fill, "bounds.size.width", from: start, to: width,
                                duration: PanelMotion.move, key: "fill", delay: delay)
        }
        guard ratio > 0, !PanelMotion.contrast else { return }
        PanelMotion.animate(shine, "position.x", from: -shine.bounds.width / 2, to: width + shine.bounds.width / 2,
                            duration: PanelMotion.light, key: "shine", delay: delay)
    }

    func finishMotion() {
        fill.removeAnimation(forKey: "fusion.fill")
        shine.removeAnimation(forKey: "fusion.shine")
        gapLine.removeAnimation(forKey: "fusion.gap")
        paceMarker.removeAnimation(forKey: "fusion.marker")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { finishMotion() }
    }

    static let trackHeight: CGFloat = 8
    // 轨道上下各留 5pt，下方 3pt 间距 + 2pt 差值线。交互不改变行高。
    static let canvasHeight: CGFloat = 18
    static let markerHeight: CGFloat = 14
    static let markerWidth: CGFloat = 4
    static let dotDiameter: CGFloat = 3.2

    private let remainingRatio: Double?
    private let pace: QuotaPace?
    private let muted: Bool
    fileprivate let comparison: QuotaOverview.Comparison?
    private let track = CALayer()
    private let fill = CAGradientLayer()
    private let paceMarker = CALayer()
    private let gapLine = CALayer()
    fileprivate var comparisonColor: NSColor {
        guard let comparison, comparison.difference != 0 else { return .labelColor }
        if comparison.difference > 0 { return RemainingColorTier.green.color() }
        return NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
                return RemainingColorTier.orange.color(for: appearance)
            }
            return NSColor(srgbRed: 0.78, green: 0.36, blue: 0.17, alpha: 1)
        }
    }
    private let dots: [(base: CALayer, overlay: CALayer)]
    private var hovered = false { didSet { reportInteraction() } }
    private var focused = false { didSet { reportInteraction() } }
    private(set) var showsComparison = false
    var onInteraction: ((Bool) -> Void)?

    init(remainingRatio: Double?, pace: QuotaPace?, divisions: Int, muted: Bool = false,
         comparison: QuotaOverview.Comparison? = nil) {
        self.remainingRatio = remainingRatio
        self.pace = pace
        self.muted = muted
        self.comparison = muted ? nil : comparison
        let count = max(1, divisions)
        dots = (1..<count).map { _ in
            let base = CALayer()
            base.cornerRadius = Self.dotDiameter / 2
            base.masksToBounds = true
            let overlay = CALayer()
            base.addSublayer(overlay)
            return (base, overlay)
        }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        focusRingType = .default
        // 竖线可在 0%/100% 端点完整显示，不能用轨道圆角裁掉。
        layer?.masksToBounds = false
        track.cornerRadius = Self.trackHeight / 2
        track.masksToBounds = true
        fill.cornerRadius = Self.trackHeight / 2
        fill.startPoint = CGPoint(x: 0, y: 0.5)
        fill.endPoint = CGPoint(x: 1, y: 0.5)
        fill.anchorPoint = CGPoint(x: 0, y: 0.5)
        fill.masksToBounds = true
        shine.startPoint = CGPoint(x: 0, y: 0.5)
        shine.endPoint = CGPoint(x: 1, y: 0.5)
        shine.colors = [0.0, 0.38, 0.0].map { NSColor.white.withAlphaComponent($0).cgColor }
        fill.addSublayer(shine)
        track.addSublayer(fill)
        dots.forEach { track.addSublayer($0.base) }
        layer?.addSublayer(track)
        paceMarker.cornerRadius = 1
        paceMarker.borderWidth = 1
        if pace != nil { layer?.addSublayer(paceMarker) }
        gapLine.cornerRadius = 1
        gapLine.isHidden = true
        if self.comparison != nil { layer?.addSublayer(gapLine) }
        heightAnchor.constraint(equalToConstant: Self.canvasHeight).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { comparison != nil }

    override func becomeFirstResponder() -> Bool {
        guard acceptsFirstResponder, super.becomeFirstResponder() else { return false }
        focused = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        focused = false
        return true
    }

    override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 0, dy: 2) }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 6, yRadius: 6).fill()
    }

    func setRowHovered(_ value: Bool) { hovered = value }

    private func reportInteraction() {
        let next = comparison != nil && (hovered || focused)
        guard next != showsComparison else { return }
        showsComparison = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutGapLine()
        CATransaction.commit()
        if next, window != nil {
            // 比较时立刻展示真实终点，差值线从参考线向该点展开。
            fill.removeAnimation(forKey: "fusion.fill")
            if !gapLine.isHidden {
                PanelMotion.animate(gapLine, "transform.scale.x", from: 0, to: 1,
                                    duration: PanelMotion.content, key: "gap")
            }
            PanelMotion.animate(paceMarker, "transform.scale.y", from: 0.58, to: 1,
                                duration: PanelMotion.feedback, key: "marker")
        }
        onInteraction?(next)
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            track.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
            // 经典版用同一组品牌蓝串联正常额度和图表。警示分级、灰态与系统菜单栏独立。
            let tier = RemainingColorTier(remaining: Fmt.quotaTierPercent(remainingRatio))
            let ink = tier == .normal ? PanelAccent.codex.color : tier.color(for: effectiveAppearance)
            fill.backgroundColor = muted ? NSColor.tertiaryLabelColor.cgColor : ink.cgColor
            let light = ink.blended(withFraction: 0.24, of: .white) ?? ink
            fill.colors = muted || PanelMotion.contrast ? nil : [light.cgColor, ink.cgColor]
            // 对齐 Codex/GLM：label 实芯 + windowBackground 1pt 外缘，跨轨道与填充保持可辨。
            gapLine.backgroundColor = comparisonColor.cgColor
            paceMarker.backgroundColor = NSColor.labelColor.cgColor
            paceMarker.borderColor = NSColor.windowBackgroundColor.cgColor

            // 灰轨上用深色点，彩色或过期灰填充上用浅色点；深色外观反转。
            // overlay 按填充边缘裁切，因此圆点跨界时两侧仍分别保持对比。
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let trackDot = (dark ? NSColor.white : NSColor.black).withAlphaComponent(0.35).cgColor
            let fillDot = (dark ? NSColor.black : NSColor.white).withAlphaComponent(0.55).cgColor
            for dot in dots {
                dot.base.backgroundColor = trackDot
                dot.overlay.backgroundColor = fillDot
            }
        }
    }
    override func layout() {
        super.layout()
        let validRemaining = remainingRatio.flatMap {
            $0.isFinite && (0...1).contains($0) ? CGFloat($0) : nil
        }
        let trackY = (bounds.height - Self.trackHeight) / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.frame = CGRect(x: 0, y: trackY, width: bounds.width, height: Self.trackHeight)
        fill.frame = CGRect(x: 0, y: 0, width: bounds.width * (validRemaining ?? 0),
                            height: Self.trackHeight)
        let lightWidth = min(84, fill.bounds.width * 0.64)
        shine.frame = CGRect(x: -lightWidth, y: 0, width: lightWidth, height: Self.trackHeight)
        paceMarker.isHidden = pace == nil || bounds.width <= 0
        if let pace {
            // 以竖线中心在 [w/2, width-w/2] 内移动，0%/100% 都保留完整 4pt 宽度。
            let travel = max(0, bounds.width - Self.markerWidth)
            paceMarker.frame = CGRect(x: travel * CGFloat(pace.referenceRatio),
                                      y: track.frame.midY - Self.markerHeight / 2,
                                      width: Self.markerWidth, height: Self.markerHeight)
        }
        layoutGapLine()
        layoutDots()
        CATransaction.commit()
    }

    private func layoutGapLine() {
        // 用实际图层坐标而非百分比重算：参考线两端有半个线宽的内缩。
        let end = track.frame.minX + fill.frame.maxX
        let reference = paceMarker.frame.midX
        guard showsComparison, let comparison, comparison.difference != 0,
              !paceMarker.isHidden, bounds.width >= Self.markerWidth, end != reference else {
            gapLine.isHidden = true
            return
        }
        let y = isFlipped ? track.frame.maxY + 3 : track.frame.minY - 5
        gapLine.anchorPoint = CGPoint(x: reference < end ? 0 : 1, y: 0.5)
        gapLine.frame = CGRect(x: min(end, reference), y: y, width: abs(end - reference), height: 2)
        gapLine.isHidden = false
    }

    private func layoutDots() {
        let diameter = Self.dotDiameter
        let width = track.bounds.width
        let y = (track.bounds.height - diameter) / 2
        let fillEnd = fill.frame.maxX
        let markerSpan = paceMarker.isHidden ? nil : paceMarker.frame.minX..<paceMarker.frame.maxX
        for (index, dot) in dots.enumerated() {
            let x = width * CGFloat(index + 1) / CGFloat(dots.count + 1)
            let frame = CGRect(x: x - diameter / 2, y: y, width: diameter, height: diameter)
            dot.base.frame = frame
            let filledWidth = max(0, min(diameter, fillEnd - frame.minX))
            dot.overlay.frame = CGRect(x: 0, y: 0, width: filledWidth, height: diameter)
            // 参考线是更高优先级的信息；1pt 余量避免圆点贴边干扰线轮廓。
            let paddedSpan = (frame.minX - 1)..<(frame.maxX + 1)
            dot.base.isHidden = width <= 0 || markerSpan?.overlaps(paddedSpan) == true
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// 图形本身不截获鼠标；整行 tracking 与 Tab 焦点仍可驱动原位说明。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // 离线自检和原生预览共用真实图层几何，不用截图目测替代断言。
    var gapFrameForTest: CGRect? { gapLine.isHidden ? nil : gapLine.frame }
    var trackFrameForTest: CGRect { track.frame }
    var fillFrameForTest: CGRect { fill.frame }
    var fillColorForTest: CGColor? { fill.backgroundColor }
    var dotLayersForTest: [(base: CALayer, overlay: CALayer)] { dots }
    var markerFrameForTest: CGRect? { pace == nil ? nil : paceMarker.frame }
    var markerBorderWidthForTest: CGFloat { paceMarker.borderWidth }
    var markerColorsForTest: (background: CGColor?, border: CGColor?) {
        (paceMarker.backgroundColor, paceMarker.borderColor)
    }
}

final class QuotaWindowView: NSView {
    let progress: QuotaProgressView
    let model: UsagePanelModel.Quota
    let title: String
    let remainingLabel: NSTextField
    private var tracking: NSTrackingArea?
    private(set) var resetLabel: NSTextField!
    private(set) var warningLabel: NSTextField?
    private static let titleWidth: CGFloat = 38
    private static let valueWidth: CGFloat = 42

    init(model: UsagePanelModel.Quota) {
        let muted = model.resetPresentation?.phase == .elapsed || model.notices.contains { $0.level != .info }
        self.model = model
        self.title = model.title
        let remainingColor: NSColor = muted ? .secondaryLabelColor : NSColor(name: nil) { appearance in
            RemainingColorTier(remaining: model.remaining).color(for: appearance)
        }
        remainingLabel = PanelUI.label(Fmt.quotaPct(model.remainingRatio),
            size: 14, weight: .semibold, color: remainingColor,
            wrapping: false, monospacedDigits: true)
        progress = QuotaProgressView(remainingRatio: model.remainingRatio, pace: model.pace,
            divisions: model.divisions, muted: muted, comparison: model.comparison)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 2)
        let main = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
        main.heightAnchor.constraint(equalToConstant: 24).isActive = true
        let shortTitle = model.title.replacingOccurrences(of: "窗口", with: "")
        let title = PanelUI.label(shortTitle, size: 12, weight: .semibold, wrapping: false)
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        title.widthAnchor.constraint(equalToConstant: Self.titleWidth).isActive = true
        main.addArrangedSubview(title)
        remainingLabel.alignment = .right
        remainingLabel.widthAnchor.constraint(equalToConstant: Self.valueWidth).isActive = true
        main.addArrangedSubview(remainingLabel)
        let spacer = PanelUI.spacer()
        main.addArrangedSubview(spacer)
        main.setCustomSpacing(2, after: remainingLabel)
        main.setCustomSpacing(0, after: spacer)
        let approaching = model.resetPresentation?.phase == .approaching
        let issue = model.compactIssue ?? model.notices.first(where: { $0.level == .warning })?.shortText
        let normalTint: NSColor = approaching ? PanelAccent.codex.color : .secondaryLabelColor
        let reset = PanelUI.label(issue ?? model.resetDisplayText, size: issue == nil ? 12 : 11,
            weight: approaching ? .semibold : .regular,
            color: issue == nil ? normalTint : (model.usesReadingDetails ? .secondaryLabelColor : RemainingColorTier.orange.color()),
            wrapping: false, monospacedDigits: true)
        resetLabel = reset
        reset.identifier = NSUserInterfaceItemIdentifier("quotaReset-\(model.title)")
        reset.alignment = .right
        reset.toolTip = model.resetOriginalText
        reset.setAccessibilityLabel(model.resetPresentation?.phase == .elapsed
            ? "\(model.resetDisplayText)，原定 \(model.resetOriginalText)" : model.resetOriginalText)
        if let issue { reset.setAccessibilityLabel(issue + "，" + model.resetOriginalText) }
        reset.setContentHuggingPriority(.required, for: .horizontal)
        reset.setContentCompressionResistancePriority(.required, for: .horizontal)
        main.addArrangedSubview(reset)
        PanelUI.addFullWidth(main, to: root)
        PanelUI.addFullWidth(progress, to: root)

        if let comparison = progress.comparison, comparison.needsWarning(reset: model.resetPresentation) {
            // 紧张时重置时间与差值同时可见，悬停/聚焦仍会绘制差值线。
            reset.toolTip = model.allowanceHelp
            let warning = PanelUI.label(comparison.detail, size: 11, weight: .medium,
                color: RemainingColorTier.red.color(), monospacedDigits: true)
            warning.toolTip = model.allowanceHelp
            PanelUI.addFullWidth(warning, to: root)
            warningLabel = warning
        } else if let comparison = progress.comparison {
            let detail = comparison.detail
            reset.toolTip = model.allowanceHelp
            let normalText = reset.stringValue
            let normalColor = reset.textColor
            let normalFont = reset.font
            let detailColor = progress.comparisonColor
            let detailFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            progress.onInteraction = { [weak reset, weak main] active in
                guard let reset else { return }
                var text = active ? detail : normalText
                if active, let main, main.bounds.width > 0 {
                    let available = main.bounds.width - Self.titleWidth - Self.valueWidth - 12
                    text = [detail, comparison.compactDetail].first {
                        ($0 as NSString).size(withAttributes: [.font: detailFont]).width <= available
                    } ?? comparison.status
                }
                PanelMotion.appear(reset, from: 0.57, offset: 2)
                reset.stringValue = text
                reset.textColor = active ? detailColor : normalColor
                reset.font = active ? detailFont : normalFont
                reset.setAccessibilityLabel(active ? model.allowanceHelp : model.resetOriginalText)
            }
        }
        if let paceDetail = model.paceDetail {
            let help = model.comparison == nil ? paceDetail : model.allowanceHelp
            toolTip = help
            main.toolTip = help
            progress.toolTip = help
            progress.setAccessibilityElement(true)
            progress.setAccessibilityRole(.staticText)
            progress.setAccessibilityLabel("\(model.title)额度")
            let spoken = [paceDetail, model.comparison?.detail,
                          model.comparison == nil ? nil : "可用时长为按完整窗口计算的匀速估算"]
                .compactMap { $0 }.joined(separator: "；")
            progress.setAccessibilityValue(spoken)
        }
        if issue == nil && !model.usesReadingDetails {
            for notice in PanelUI.notices(model.notices) { PanelUI.addFullWidth(notice, to: root) }
        }
        addSubview(root)
        PanelUI.pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        guard progress.acceptsFirstResponder else { return }
        let area = NSTrackingArea(rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { progress.setRowHovered(true) }
    override func mouseExited(with event: NSEvent) { progress.setRowHovered(false) }

    var resetLabelForTest: NSTextField { resetLabel }
}

/// 当前套餐的额度窗口与各自异常状态组成一张完整卡片；每窗上行为标题/余量/重置，下行为全宽进度条。
final class QuotaSectionView: PanelCardView {
    /// 手动刷新反馈只短暂强调实际变动的读数，不改变字体或行高。
    var rows: [QuotaWindowView] { contentStack.arrangedSubviews.compactMap { $0 as? QuotaWindowView } }

    func updateMotion(from old: [UsagePanelModel.Quota], ratios: [String: Double], highlights: [String], manual: Bool) {
        let now = Date()
        for row in rows {
            guard let previous = old.first(where: { $0.title == row.title }) else { continue }
            switch row.model.change(from: previous, now: now) {
            case .interpolate where manual:
                if let ratio = ratios[row.title] { row.progress.reveal(from: ratio) }
            case .reset:
                row.progress.reveal()
                PanelMotion.pulse(row.resetLabel, color: PanelAccent.codex.color)
            default: break
            }
            if highlights.contains(row.title) { Self.flash(row.remainingLabel) }
        }
    }

    static func flash(_ label: NSTextField) {
        guard !PanelMotion.reduced, label.window != nil else { return }
        label.wantsLayer = true
        let flash = CABasicAnimation(keyPath: "backgroundColor")
        label.effectiveAppearance.performAsCurrentDrawingAppearance {
            flash.fromValue = PanelAccent.codex.color.withAlphaComponent(0.23).cgColor
        }
        flash.toValue = NSColor.clear.cgColor
        flash.duration = PanelMotion.receipt
        label.layer?.cornerRadius = 4
        label.layer?.add(flash, forKey: "panel.refresh")
    }

    init(quotas: [UsagePanelModel.Quota]) {
        super.init()
        contentStack.spacing = 6
        // 对齐 Codex/GLM：卡头不设置“重置时间”列头，仅在至少一窗有线时展示图例。
        var trailing: [NSView] = []
        if quotas.contains(where: { $0.pace != nil }) {
            let legend = PanelUI.label("│ 匀速参考", size: 10, color: .secondaryLabelColor, wrapping: false)
            legend.identifier = NSUserInterfaceItemIdentifier("QuotaHeader.paceLegend")
            legend.toolTip = "参考线表示按剩余时间匀速使用时的剩余额度"
            legend.setContentCompressionResistancePriority(.required, for: .horizontal)
            trailing.append(legend)
        }
        let heading = PanelUI.cardHeader(icon: "stopwatch", title: KimiPanelCardID.quota.title, trailing: trailing)
        PanelUI.addFullWidth(heading, to: contentStack)
        for (index, quota) in quotas.enumerated() {
            let view = QuotaWindowView(model: quota)
            PanelUI.addFullWidth(view, to: contentStack)
            if index < quotas.count - 1 { contentStack.setCustomSpacing(6, after: view) }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class UsagePanelController: NSObject, NSPopoverDelegate {
    var onClose: (() -> Void)?
    /// 退出请求（⚙ 菜单退出项 / 面板窗口内 ⌘Q 兜底共用）：语义在宿主（NSApp.terminate /
    /// preview 计数）；面板收起由 PanelRootView.quitHandler 在调用前完成。
    var onQuitRequest: (() -> Void)?
    var onCheckUpdate: (() -> Void)?
    private var updateConfirmation: (tag: String, notes: String)?
    var onConfirmUpdate: ((String, String) -> Void)?
    // 五张内容卡的折叠状态统一存入 panelLayout；工具和缓存缺省收起。
    private var usageExpanded: Bool { panelLayout.isExpanded(.usage) }
    private var briefExpanded: Bool { showingMoonSummary || panelLayout.isExpanded(.brief) }
    private var toolsExpanded: Bool { panelLayout.isExpanded(.tools) }
    private var cacheExpanded: Bool { panelLayout.isExpanded(.cache) }
    private var historyExpanded: Bool {
        panelLayout.isExpanded(.history) && !(usesMoon && panelLayout.useMoonHistoryDefault)
    }
    /// 月度额度回顾浏览状态：页锚点/固定选择/浏览窗口都在控制器，视图每次重建即销毁，
    /// 不能藏视图里。关闭重开与刷新保留本进程状态；重启进程回到默认（最新页、默认选择）；
    /// 凭据作用域切换由 AppDelegate 调 resetQuotaHistoryBrowsing() 整体重置。
    private var quotaBrowser = QuotaCycleBrowser()
    private var cycleBaselineID: UUID?
    /// 上次渲染时的轮次 ID 序列：刷新带来新轮次时把页锚点跟到固定选择，不跳回最新页。
    private var quotaHistoryRecordIDs: [UUID] = []
    private var toolPeriodIndex = 1   // 工具明细默认「7 天」（板块折叠状态独立于周期选择）
    private var cachePeriodIndex = 1  // 缓存命中默认「近 7 天」；in-memory 不落盘，对齐 toolPeriodIndex 现状
    private var briefSelectedIndex: Int?   // 旧索引仅作标签消失时的合理回退
    private var briefSelectedLabel: String?
    private var briefBaselineLabel: String?
    private var briefRangeDays = 30
    private var expandedUsageBuckets: Set<Int> = []
    /// 缓存命中卡来源行展开态（v2）：键为 ToolID.rawValue；in-memory 不落盘，模式对齐 expandedUsageBuckets
    private var expandedCacheSources: Set<String> = []
    private var updateMessage: String?
    private var updateMessageDismissal: DispatchWorkItem?
    var previewWidth: CGFloat?
    /// 预览专用外观：show 之后再赋给 popover.appearance（show 前设置会得到空内容窗口）；
    /// 生产路径恒为 nil，popover 沿用系统继承外观。
    var previewAppearance: NSAppearance?
    var isOpen: Bool { popover.isShown }
    var popoverAnimatesForTest: Bool { popover.animates }

    private let popover = NSPopover()
    private let contentController = NSViewController()
    /// 悬停显示状态面板（Sources/PanelHover.swift）：面板体内首次点击回调（宿主复位 hover
    /// 呈现标记，转固定常开语义）；图标点击不经此回调，由宿主 togglePanel 分派。
    var onPanelBodyClick: (() -> Void)?
    /// 悬停显示状态面板：菜单勾选态读取与运行时翻转都委托宿主（AppDelegate 持有
    /// PanelHoverController）；未注入时按偏好存储默认（开启）展示。
    var hoverPanelMenuStateProvider: (() -> Bool)?
    var hoverPanelToggleHandler: (() -> Void)?
    /// 开机自启（⚙ 设置菜单）：勾选态与翻转都委托宿主——plist 是真值、LaunchAgent 操作
    /// 与显式关闭记忆都在宿主；未注入时按未勾选展示（真值只能在宿主解析）。
    var loginItemMenuStateProvider: (() -> Bool)?
    var loginItemToggleHandler: (() -> Void)?
    /// 退出 KimiUsage（⚙ 设置菜单 ⌘Q）：语义在宿主（NSApp.terminate / preview 计数）；
    /// 未注入时菜单项点击静默（--self-test 的隔离控制器不退出进程）。
    var quitItemHandler: (() -> Void)?
    // effect/solid 暴露为 internal：--self-test 断言背景层显隐及实际底色，生产路径只经 applyBackgroundStyle() 驱动。
    let effect = NSVisualEffectView()
    let solid = PanelSolidBackgroundView()
    private let veil = KimiMaterialVeil(frame: .zero)
    private var material = KimiPanelMaterial.solid
    var previewIncreaseContrastOverride: Bool?
    private let headerContainer = MoonHeaderBackground()
    private let footerContainer = NSView()
    private let scrollView = NSScrollView()
    private let moonPullBackground = MoonPullBackground()
    private let stack = PanelUI.stack(spacing: 8)
    private var model: UsagePanelModel?
    private var renderedModel: UsagePanelModel?
    private var renderedLayout: KimiPanelLayout?
    private var renderedCards: [KimiPanelCardID: NSView] = [:]
    private(set) var design = KimiPanelDesign.classic
    private var moonDetails = false
    private var moonPinned: String?
    private var classicPosition: KimiPanelReadingPosition?
    fileprivate var usesMoon: Bool { design == .moon }
    // 下载或安装仅添加进度行，仍可按需查看本页的读取详情。
    fileprivate var showingMainPage: Bool { !showingCardSettings && updateConfirmation == nil }
    private var showingMoonContent: Bool { usesMoon && showingMainPage }
    fileprivate var showingMoonSummary: Bool { showingMoonContent && (!moonDetails || presentedByHover) }
    fileprivate var showsMoonFailureDetails: Bool {
        showingMoonContent && visiblePanelCards.contains(.quota) && model?.quotaPlaceholder == nil
    }
    fileprivate var canToggleMoonDetails: Bool {
        // 明细中隐藏最后一张卡后，仍能返回概览。
        showingMoonContent && (!showingMoonSummary || panelLayout.visibleOrder.contains { $0 != .quota })
    }
    /// 概览是一层展示，不向卡片偏好写入临时排序、显隐和开合。
    private var visiblePanelCards: [KimiPanelCardID] {
        showingMoonSummary ? [.quota, .brief] : panelLayout.visibleOrder(moon: usesMoon)
    }

    func loadDesign(_ value: KimiPanelDesign, details: Bool = false) {
        design = value
        moonDetails = details
        needsRebuild = true
    }

    private var continuousDetails: Bool {
        showingMoonContent && !showingMoonSummary
    }
    private var savedPosition: KimiPanelReadingPosition?
    private var returnPosition: KimiPanelReadingPosition?
    fileprivate private(set) var showingFailures = false
    private var positionBeforeDetails: KimiPanelReadingPosition?
    private var initialQuotas: [UsagePanelModel.Quota]?
    private var recovering = false
    private var refreshReceipt: KimiPanelRefreshResult?
    private var pendingHighlights: [String] = []
    private var receiptDismissal: DispatchWorkItem?
    /// hover 打开且尚未固定。此状态只影响展示副本与打开锚点，不进入底层账号模型。
    var presentedByHover = false
    private var hideAccountOnHover = PanelHoverPrivacyPreference.load()
    private var activeDailyChart: DailyBarChartCanvas? {
        renderedCards[.brief].flatMap { card in
            allDescendants(card).compactMap { $0 as? DailyBarChartCanvas }.first
        }
    }
    var displayedAccountLineForTest: String? { renderedModel?.accountLine }
    // 面板关闭时 update() 只存 model 不拆建视图，打开时一次性重建；
    // 打开期间同一轮刷新的多次 update 合并到下一个 runloop 只重排一次。
    private var needsRebuild = false
    private var layoutScheduled = false
    // 异步闭包只服务同一次打开。关闭后即使立即重开，也不再执行上一窗口的布局与固定动作。
    private var presentationID = 0
    private var moonDetailPosition: KimiPanelReadingPosition?
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private weak var anchorButton: NSStatusBarButton?
    private var resizePreviewAnchor: NSWindow?
    /// 悬停显示状态面板用：面板内容视图（跨开合复用，NSTrackingArea 装一次即可）。
    var hoverPanelView: NSView { contentController.view }
    /// 悬停显示状态面板用：popover 窗口屏幕矩形（关闭时为 nil）。
    var panelWindowFrameForHover: NSRect? { contentController.view.window?.frame }
    private static let maximumWidth: CGFloat = 330
    private var panelWidth = UsagePanelController.maximumWidth

    // MARK: 背景样式（PanelBackgroundStyle）
    // 用户已保存偏好；预览覆盖（--visual-preview-background=）优先于它渲染，且两者都不经 reduce 透明度改写。
    private(set) var storedBackgroundStyle = PanelBackgroundStyleStore.load()
    /// 预览专用：强制按指定样式渲染（不读 UserDefaults、不落盘），供背景矩阵截图回归。
    var previewBackgroundOverride: PanelBackgroundStyle?
    /// 预览专用：强制按「降低透明度」渲染（不读真实无障碍状态），供 reduce 回归截图。
    var previewReduceTransparencyOverride: Bool?
    /// 预览模式下禁用持久化：--visual-preview* 运行的是真实二进制，不能改写用户真实偏好。
    var previewSuppressesPersistence = false
    /// --self-test 注入：模拟旧系统液态玻璃不可用；生产按系统版本判定，运行期不再改动。
    static var liquidGlassSupportOverride: Bool?
    static var isLiquidGlassSupported: Bool {
        if let overridden = liquidGlassSupportOverride { return overridden }
        if #available(macOS 26.0, *) { return true }
        return false
    }

    // MARK: 卡片布局（KimiPanelLayout，PanelCustomization.swift）
    // 卡片显隐与纵向排序；⚙ → 卡片显示与排序… 原位编辑。隐藏卡数据照常获取，
    // 折叠状态/每日选中不受影响。持久化与背景样式同款：预览与 --self-test 不写真实偏好。
    private(set) var panelLayout = KimiPanelLayoutStore.load()
    private(set) var showingCardSettings = false
    /// 当前设置页编辑器（进出设置页都会重建；生产焦点接管与恢复都经它）。
    private weak var currentCardSettingsEditor: KimiCardSettingsView?
    /// --self-test 用访问器：与生产读取同一属性。
    var cardSettingsEditorForTest: KimiCardSettingsView? { currentCardSettingsEditor }

    private var workspaceObserver: NSObjectProtocol?
    private var persistenceEnabled: Bool { previewBackgroundOverride == nil && !previewSuppressesPersistence }
    /// 预览专用：popover 窗口屏幕坐标与层级（背板定位与屏幕合成截图用）。
    var previewWindowInfoForTest: (frame: NSRect, level: NSWindow.Level)? {
        guard let window = contentController.view.window else { return nil }
        return (window.frame, window.level)
    }
    /// --self-test 用：内容视图身份（切换背景样式不得重建内容）；未建内容时先补一次重建。
    var arrangedContentViewsForTest: [NSView] {
        if stack.arrangedSubviews.isEmpty && model != nil { rebuildContent() }
        return stack.arrangedSubviews
    }
    /// --self-test 用：读取真实 footer 工厂创建的底栏子树（版本/刷新胶囊、更新时间标签；
    /// 退出按钮已移除，退出仅存 ⚙ 菜单）。
    var footerContainerForTest: NSView { footerContainer }
    func containsReceiptForPreview(_ view: NSView, _ text: String) -> Bool {
        allDescendants(view).contains { ($0 as? NSTextField)?.stringValue == text }
    }
    /// --self-test 用：按指定面板宽度强制重建并布局内容栈，返回各行（几何/顺序断言用）。
    /// 面板保持关闭：不依赖屏幕、窗口或 Popover 展示路径。
    @discardableResult
    func rebuildContentForTest(width: CGFloat) -> [NSView] {
        panelWidth = min(width, Self.maximumWidth)
        rebuildContent()
        stack.frame = NSRect(x: 0, y: 0, width: panelWidth - 32, height: 200_000)
        stack.layoutSubtreeIfNeeded()
        return stack.arrangedSubviews
    }
    /// 预览菜单烟测用：头部真实的「面板设置」按钮（经 PanelHeaderView 记录）。
    private weak var headerViewForTest: PanelHeaderView?
    var headerSettingsButtonForTest: NSButton? { headerViewForTest?.panelSettingsButton }
    /// 预览菜单烟测用：当前弹出中的面板设置菜单（popUp 结束后为 nil）。
    private(set) var activePanelMenu: NSMenu?
    /// 预览菜单烟测用：面板 local/global monitor 是否处于安装状态。
    var backgroundMonitorsActiveForTest: Bool { localMonitor != nil || globalMonitor != nil }

    override init() {
        super.init()
        let root = PanelRootView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: 320))
        // ⌘Q 兜底接线（底栏退出按钮已移除）：先收起面板再退出，复刻旧 footer 退出按钮
        // performAction 的「只有退出先收面板」语义；preview/自检共用该根视图，行为一致
        root.quitHandler = { [weak self] in
            guard let self else { return }
            self.close()
            self.onQuitRequest?()
        }
        contentController.view = root
        configureContent()
        popover.contentViewController = contentController
        // 自动截图或定时合成事件期间隔离真实桌面焦点变化；生产、菜单跟踪等仍为 transient。
        let isolatedPreview = CommandLine.arguments.contains { arg in
            ["--visual-preview-panel-test", "--visual-preview-motion-test", "--visual-preview-hover-test", "--visual-preview-key-test",
             "--visual-preview-test", "--visual-preview-moon-test"].contains(arg)
                || arg.hasPrefix("--visual-preview-output=") || arg.hasPrefix("--visual-preview-popover-test=")
        }
        popover.behavior = isolatedPreview ? .applicationDefined : .transient
        popover.animates = false
        popover.delegate = self
        applyBackgroundStyle()
        // 系统无障碍设置变化（含降低透明度）实时套用；不重建内容、不改写已保存偏好。
        // 该通知必须注册在 NSWorkspace 的专属 notificationCenter 上，default center 收不到。
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: NSWorkspace.shared, queue: .main
        ) { [weak self] _ in self?.applyBackgroundStyle() }
    }

    deinit {
        if let localMonitor = localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor = globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let workspaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver) }
    }

    private func configureContent() {
        let container = contentController.view
        container.wantsLayer = true
        container.layer?.cornerRadius = 20
        container.layer?.masksToBounds = true

        effect.frame = container.bounds
        effect.autoresizingMask = [.width, .height]
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 20
        effect.layer?.masksToBounds = true
        container.addSubview(effect)

        solid.frame = container.bounds
        solid.autoresizingMask = [.width, .height]
        solid.wantsLayer = true
        solid.layer?.cornerRadius = 20
        solid.layer?.masksToBounds = true
        container.addSubview(solid)
        veil.frame = container.bounds
        veil.autoresizingMask = [.width, .height]
        container.addSubview(veil)
        for background in [container, effect, solid] { background.layer?.cornerCurve = .continuous }

        for view in [headerContainer, footerContainer] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.verticalScrollElasticity = .allowed
        scrollView.horizontalScrollElasticity = .none

        container.addSubview(headerContainer)
        container.addSubview(scrollView)
        container.addSubview(footerContainer)
        NSLayoutConstraint.activate([
            headerContainer.topAnchor.constraint(equalTo: container.topAnchor),
            headerContainer.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            headerContainer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: headerContainer.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footerContainer.topAnchor),
            footerContainer.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            footerContainer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            footerContainer.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])

        stack.alignment = .centerX
        stack.spacing = 10
        // 顶部与底部为卡片阴影预留绘制空间；滚动视图只裁主容器边缘。
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        scrollView.documentView = stack
        let clip = scrollView.contentView
        // 底色与文档共用裁剪坐标，随原生回弹移动。向首行背后延伸 1pt，盖住像素取整的接缝。
        clip.addSubview(moonPullBackground, positioned: .below, relativeTo: stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: clip.topAnchor),
            stack.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            moonPullBackground.bottomAnchor.constraint(equalTo: stack.topAnchor, constant: 1),
            moonPullBackground.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            moonPullBackground.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            moonPullBackground.heightAnchor.constraint(equalTo: clip.heightAnchor, constant: 1)
        ])
    }

    private func presentation(_ raw: UsagePanelModel) -> UsagePanelModel {
        presentedByHover && hideAccountOnHover ? raw.hidingAccountInfo() : raw
    }

    fileprivate func invalidateRefreshFeedback() {
        initialQuotas = nil
        recovering = false
        pendingHighlights = []
        if refreshReceipt != nil, let card = renderedCards[.quota] {
            for view in allDescendants(card) { view.layer?.removeAnimation(forKey: "panel.refresh") }
        }
        refreshReceipt = nil
        receiptDismissal?.cancel()
        receiptDismissal = nil
    }

    private func updateRefreshFeedback(previous: UsagePanelModel?, next: UsagePanelModel) {
        guard isOpen else { return }
        if refreshReceipt != nil, let previous, !next.keepsRefreshReceipt(from: previous) {
            invalidateRefreshFeedback()
        }
        if next.refreshInFlight && previous?.refreshInFlight != true {
            invalidateRefreshFeedback()
            initialQuotas = previous?.quotas
            recovering = previous?.hasRefreshFailure == true
        }
        guard !next.refreshInFlight, previous?.refreshInFlight == true else { return }
        defer { initialQuotas = nil; recovering = false }
        guard let before = initialQuotas,
              let result = next.refreshResult(from: before, recovering: recovering) else { return }
        refreshReceipt = result
        if showingMainPage { pendingHighlights = result.changedWindows }
        let dismissal = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.refreshReceipt = nil
            self.receiptDismissal = nil
            if self.isOpen, let model = self.model { self.installChrome(model: self.presentation(model)) }
        }
        receiptDismissal = dismissal
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.9, execute: dismissal)
    }

    func update(model: UsagePanelModel) {
        update(model: model, panelIsOpen: isOpen)
    }

    /// panelIsOpen 参数供离线自检绕过真实 popover 展示路径（面板无需真开即可断言等值跳过）。
    func update(model: UsagePanelModel, panelIsOpen: Bool) {
        let previous = self.model
        let visible = presentation(model)
        self.model = model
        updateRefreshFeedback(previous: previous, next: model)

        // 设置编辑器与长更新说明在后台刷新期间保持原视图和内部滚动位置；页头/底栏仍即时更新。
        if panelIsOpen && (showingCardSettings || updateConfirmation != nil) {
            installChrome(model: visible)
            return
        }
        // 更新阶段由独立控制器发布，进入或退出进度态时业务快照可能完全相同。
        if panelIsOpen, renderedModel == visible, previous?.refreshInFlight == model.refreshInFlight,
           stack.arrangedSubviews.contains(where: { $0 is UpdateProgressRowView }) == UpdateProgressController.shared.isActive {
            return
        }
        if panelIsOpen {
            guard !layoutScheduled else { return }
            layoutScheduled = true
            let id = presentationID
            DispatchQueue.main.async { [weak self] in
                guard let self, self.presentationID == id else { return }
                self.layoutScheduled = false
                guard !self.showingCardSettings, self.updateConfirmation == nil else {
                    self.pendingHighlights = []
                    return
                }
                let oldSection = (self.renderedCards[.quota] as? MoonQuotaSection)?.motionSnapshot
                let oldQuotas = self.renderedModel?.quotas ?? []
                let rows = (self.renderedCards[.quota] as? QuotaSectionView)?.rows ?? []
                var ratios: [String: Double] = [:]
                for row in rows { ratios[row.title] = row.progress.motionRatio }
                let wasBusy = self.renderedModel?.refreshInFlight == true
                let hadBusyText = self.renderedModel?.refreshBusyVisible == true
                self.refreshPanelLayout(reusingStableCards: true)
                let manual = wasBusy || self.model?.refreshInFlight == true || !self.pendingHighlights.isEmpty
                if let quota = self.renderedCards[.quota] as? QuotaSectionView {
                    quota.updateMotion(from: oldQuotas, ratios: ratios, highlights: self.pendingHighlights, manual: manual)
                } else if let quota = self.renderedCards[.quota] as? MoonQuotaSection {
                    quota.updateMotion(from: oldSection, manual: manual, highlights: self.pendingHighlights)
                }
                let started = !wasBusy && self.model?.refreshInFlight == true
                let finished = wasBusy && self.model?.refreshInFlight == false
                if started || finished || (!hadBusyText && self.model?.refreshBusyVisible == true) {
                    let footer = self.allDescendants(self.footerContainer)
                    let refresh = footer.first { $0.identifier?.rawValue == "PanelRole.footer.refresh" }
                    if finished {
                        if let status = footer.first(where: { $0.identifier?.rawValue == "PanelRole.footer.updatedAt" }) {
                            PanelMotion.appear(status, from: 0.42, offset: 3)
                        }
                        if let refresh { PanelMotion.pulse(refresh, color: PanelAccent.codex.color) }
                    } else {
                        (refresh as? PanelSymbolButton)?.turnSymbol(from: 1.5 * .pi, duration: PanelMotion.light)
                    }
                }
                self.pendingHighlights = []
            }
        } else {
            needsRebuild = true
        }
    }

    private func clear(container: NSView) {
        for view in container.subviews { view.removeFromSuperview() }
    }

    private func installChrome(model: UsagePanelModel) {
        let window = contentController.view.window
        let previousDetails = isOpen && canToggleMoonDetails ? moonDetailsButton : nil
        let ongoingTurn = previousDetails?.activeTurn
        let focus = (window?.firstResponder as? NSView).flatMap { view in
            view.isDescendant(of: headerContainer) || view.isDescendant(of: footerContainer) ? view.identifier : nil
        }
        clear(container: headerContainer)
        clear(container: footerContainer)

        let header = PanelHeaderView(model: model, settingsTarget: self,
                                     settingsAction: #selector(showPanelSettingsMenu(_:)), moon: usesMoon)
        headerViewForTest = header
        headerContainer.wantsLayer = true
        headerContainer.enabled = usesMoon
        headerContainer.contrast = material.increasedContrast
        solid.moon = usesMoon
        let headerLine = PanelUI.separator()
        headerLine.isHidden = usesMoon
        headerContainer.addSubview(header)
        headerContainer.addSubview(headerLine)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: headerContainer.topAnchor, constant: usesMoon ? 13 : 12),
            header.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor, constant: usesMoon ? 21 : 16),
            header.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor, constant: -16),
            headerLine.topAnchor.constraint(equalTo: header.bottomAnchor, constant: usesMoon ? 6 : 12),
            headerLine.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor, constant: 16),
            headerLine.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor, constant: -16),
            headerLine.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor)
        ])

        let footerLine = PanelUI.separator()
        let footer = PanelFooterView(model: model, updateMessage: updateMessage,
                                     refreshReceipt: refreshReceipt?.text, target: self)
        footerContainer.addSubview(footerLine)
        footerContainer.addSubview(footer)
        NSLayoutConstraint.activate([
            footerLine.topAnchor.constraint(equalTo: footerContainer.topAnchor),
            footerLine.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor, constant: usesMoon ? 21 : 16),
            footerLine.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor, constant: usesMoon ? -21 : -16),
            footer.topAnchor.constraint(equalTo: footerLine.bottomAnchor, constant: 8),
            footer.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor, constant: 16),
            footer.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor, constant: -16),
            footer.bottomAnchor.constraint(equalTo: footerContainer.bottomAnchor, constant: usesMoon ? -9 : -12)
        ])
        // 固定悬停预览、切换天数或刷新也会重建底栏。同一箭头沿用原动画的时间线。
        if let ongoingTurn, ongoingTurn.angle != 0, !PanelMotion.reduced,
           let more = moonDetailsButton, more.title == previousDetails?.title {
            more.resumeTurn(ongoingTurn)
        }
        if let focus, let replacement = (allDescendants(header) + allDescendants(footer)).first(where: { $0.identifier == focus }) {
            window?.makeFirstResponder(replacement)
        }
    }

    private func addContentRow(_ view: NSView, at index: Int? = nil) {
        (view as? PanelCardView)?.surface.apply(material)
        (view as? MoonQuotaSection)?.applyContrast(material.increasedContrast)
        if let index { stack.insertArrangedSubview(view, at: index) }
        else { stack.addArrangedSubview(view) }
        let width = view is MoonQuotaSection ? panelWidth : panelWidth - 32
        if let constraint = view.constraints.first(where: {
            ($0.firstItem as? NSView) === view && $0.firstAttribute == .width && $0.secondItem == nil
        }) {
            constraint.constant = width
            constraint.isActive = true
        } else {
            view.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
    }

    private func cardContent(_ id: KimiPanelCardID, unchangedFrom old: UsagePanelModel,
                             to new: UsagePanelModel) -> Bool {
        switch id {
        case .quota: return old.quotas == new.quotas && old.loginRequired == new.loginRequired
        case .usage: return old.usage == new.usage
        case .brief: return old.brief == new.brief && old.scanningLocalUsage == new.scanningLocalUsage
        case .history:
            return old.history == new.history && old.historyResetElapsed == new.historyResetElapsed
                && old.historyLastRecordOnly == new.historyLastRecordOnly
        case .tools: return old.tools == new.tools
        case .cache: return old.cache == new.cache
        }
    }

    private func makeCard(_ id: KimiPanelCardID, model: UsagePanelModel) -> NSView {
        let continuous = continuousDetails
        func section(_ content: NSView, expanded: Bool) -> NSView {
            if continuous { return MoonDetailSection(containing: content, expanded: expanded) }
            return PanelCardView(containing: content)
        }
        switch id {
        case .quota:
            if let prompt = model.quotaPlaceholder {
                let content = PanelUI.stack(spacing: 6)
                PanelUI.addFullWidth(PanelUI.cardHeader(icon: "stopwatch", title: id.title), to: content)
                PanelUI.addFullWidth(PanelUI.label(prompt, size: 12, color: .secondaryLabelColor), to: content)
                return PanelCardView(containing: content)
            }
            if usesMoon, [QuotaPace.fiveHourDuration, QuotaPace.monthDuration]
                .allSatisfy({ duration in model.quotas.contains { $0.windowDuration == duration } }) {
                return MoonQuotaSection(quotas: model.quotas, pinned: moonPinned) { [weak self] in self?.moonPinned = $0 }
            }
            return QuotaSectionView(quotas: model.quotas)
        case .usage:
            let view = TokenSectionView(model: model.usage, expanded: usageExpanded,
                expandedBuckets: expandedUsageBuckets, target: self, action: #selector(toggleUsage),
                bucketAction: #selector(toggleUsageBucket(_:)), moonDetails: continuous)
            return section(view, expanded: usageExpanded)
        case .brief:
            var brief = model.brief
            if usesMoon, briefRangeDays == 7 { brief.days = Array(brief.days.suffix(7)) }
            let selectedIndex = briefSelectedLabel.flatMap { label in
                brief.days.firstIndex { $0.label == label }
            } ?? briefSelectedIndex
            if let baseline = briefBaselineLabel, !brief.days.contains(where: { day in
                day.label == baseline && KimiDailyComparison.comparableAmount(day.reading) != nil
            }) {
                briefBaselineLabel = nil
            }
            let compact = showingMoonSummary
            let seaLead = continuous && visiblePanelCards.starts(with: [.quota, .brief]) && model.quotaPlaceholder == nil
            let pinnedDay = briefBaselineLabel.flatMap { baseline in
                brief.days.firstIndex { $0.label == baseline }
            }
            let initialDay = compact ? pinnedDay : selectedIndex ?? (continuous ? pinnedDay : nil)
            let view = DailyBriefSectionView(model: brief, expanded: briefExpanded,
                selectedIndex: initialDay, baselineLabel: briefBaselineLabel,
                target: self, action: #selector(toggleBrief),
                onSelect: { [weak self, days = brief.days] index, label in
                    let transient = compact || (continuous && days.indices.contains(index) && days[index].isToday)
                    self?.briefSelectedIndex = transient ? nil : index
                    self?.briefSelectedLabel = transient ? nil : label
                },
                onBaseline: { [weak self] label in self?.briefBaselineLabel = label }, compact: compact,
                moonDetails: continuous, seaLead: seaLead, scanning: model.scanningLocalUsage,
                rangeAction: usesMoon && model.brief.days.count == 30 ? #selector(toggleTrendRange) : nil)
            if compact || seaLead {
                return MoonDetailSection(containing: view, expanded: briefExpanded, followsQuota: true)
            }
            return section(view, expanded: briefExpanded)
        case .history:
            return section(makeQuotaHistoryView(model: model), expanded: historyExpanded)
        case .tools:
            let view = ToolBreakdownView(model: model.tools, periodIndex: toolPeriodIndex, expanded: toolsExpanded,
                target: self, periodAction: #selector(toggleToolPeriod(_:)), toggleAction: #selector(toggleTools),
                moonDetails: continuous)
            return section(view, expanded: toolsExpanded)
        case .cache:
            let view = CacheSectionView(model: model.cache, periodIndex: cachePeriodIndex,
                expanded: cacheExpanded, expandedSources: expandedCacheSources, target: self,
                periodAction: #selector(toggleCachePeriod(_:)),
                sourceAction: #selector(toggleCacheSource(_:)),
                toggleAction: #selector(toggleCache),
                toggleAllAction: #selector(toggleAllCacheSources(_:)), moonDetails: continuous)
            return section(view, expanded: cacheExpanded)
        }
    }

    private func rebuildContent(reusingStableCards: Bool = false, replacing changedCard: KimiPanelCardID? = nil,
                                changingDetails: Bool = false) {
        guard let raw = model else { return }
        let model = presentation(raw)
        if raw.readingDetails.isEmpty { showingFailures = false }
        let oldCards = renderedCards
        let oldModel = renderedModel
        let oldLayout = renderedLayout
        let visibleCards = visiblePanelCards
        if let pinned = moonPinned {
            let prior = oldModel?.quotas.first { $0.title == pinned }
            if !model.quotas.contains(where: {
                $0.title == pinned && $0.comparison != nil && $0.generation == prior?.generation && $0.resetAt == prior?.resetAt
            }) { moonPinned = nil }
        }
        let lunarFirst = showingMoonContent && visibleCards.first == .quota && model.quotaPlaceholder == nil
            && model.updateItem == nil && !UpdateProgressController.shared.isActive && !showingFailures
        // 局部刷新、二级页和完整重建都按最终首行判断，额度窗口不全时可能回退为经典卡。
        defer { moonPullBackground.isHidden = !lunarFirst || !(stack.arrangedSubviews.first is MoonQuotaSection) }
        let side: CGFloat = showingMoonContent && visibleCards.contains(.quota) && model.quotaPlaceholder == nil ? 0 : 16
        let grouped = continuousDetails && !visibleCards.isEmpty
        stack.edgeInsets = NSEdgeInsets(top: lunarFirst ? 0 : 12, left: side,
            bottom: grouped || showingMoonSummary ? 0 : 12, right: side)
        stack.spacing = grouped || (showingMoonSummary && lunarFirst) ? 0 : 10
        installChrome(model: model)
        // 正常轮询只替换变化的卡。未变的图表不离开 window，保留焦点、tracking 和临时选择。
        if reusingStableCards, let oldModel, !model.scanningLocalUsage, !oldModel.scanningLocalUsage,
           let oldLayout, oldLayout.visibleOrder(moon: usesMoon) == panelLayout.visibleOrder(moon: usesMoon),
           showingMainPage, !UpdateProgressController.shared.isActive, !showingFailures,
           model.updateItem == nil, model.notices.isEmpty,
           !oldCards.isEmpty, stack.arrangedSubviews.count == oldCards.count,
           visibleCards.count == oldCards.count, visibleCards.allSatisfy({ oldCards[$0] != nil }) {
            for (index, id) in visibleCards.enumerated()
                where id == changedCard || oldLayout.isExpanded(id) != panelLayout.isExpanded(id)
                   || !cardContent(id, unchangedFrom: oldModel, to: model) {
                guard let old = oldCards[id] else { continue }
                let card = makeCard(id, model: model)
                stack.removeArrangedSubview(old)
                old.removeFromSuperview()
                addContentRow(card, at: index)
                renderedCards[id] = card
            }
            renderedModel = model
            renderedLayout = panelLayout
            return
        }
        // 两页顶部的同一块夜空保持挂窗，保留在途光照、额度插值与键盘焦点。
        // 只有读数、代际和顺序完全匹配才复用。换号、提示、重排沿用正常重建。
        let keepSky = changingDetails && lunarFirst && oldModel?.quotas == model.quotas
            && oldModel?.accountLine == model.accountLine && oldCards[.quota] is MoonQuotaSection
            && stack.arrangedSubviews.first === oldCards[.quota]
        let sky = keepSky ? oldCards[.quota] : nil
        for row in stack.arrangedSubviews where row !== sky {
            stack.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        renderedCards = [:]
        // 更新说明独占内容区，避免说明下方冻结的旧额度在换号后继续可见。
        if let confirmation = updateConfirmation, !showingCardSettings {
            addContentRow(makeUpdateConfirmation(tag: confirmation.tag, notes: confirmation.notes))
            renderedModel = model
            renderedLayout = panelLayout
            stack.needsLayout = true
            return
        }
        if UpdateProgressController.shared.isActive {
            addContentRow(UpdateProgressRowView())
        } else if let update = model.updateItem {
            let button = makeActionButton(update, .prominent)
            button.heightAnchor.constraint(equalToConstant: 30).isActive = true
            addContentRow(button)
        }
        if showingFailures && showingMainPage {
            let details = PanelUI.stack(spacing: 5)
            PanelUI.addFullWidth(PanelUI.label("读取详情", size: 12, weight: .medium), to: details)
            for reason in model.readingDetails {
                PanelUI.addFullWidth(PanelUI.label(reason, size: 11, color: .secondaryLabelColor), to: details)
            }
            addContentRow(PanelCardView(containing: details))
        }
        if showingCardSettings {
            addContentRow(PanelCardView(containing: makeCardSettingsEditor()))
            for notice in PanelUI.notices(model.notices) { addContentRow(notice) }
            renderedModel = model
            renderedLayout = panelLayout
            stack.needsLayout = true
            return
        }
        if visibleCards.isEmpty {
            addContentRow(makeAllHiddenPlaceholder())
        } else {
            var addedScanPrompt = false
            for id in visibleCards {
                if id == .quota, let sky { renderedCards[id] = sky; continue }
                // 首轮扫描完成前只占用第一张可见本机卡的位置。
                if model.scanningLocalUsage, !showingMoonSummary, id != .quota, id != .history {
                    if !addedScanPrompt {
                        addContentRow(PanelCardView(containing: PanelUI.label("正在统计本机用量…", color: .secondaryLabelColor)))
                        addedScanPrompt = true
                    }
                    continue
                }
                let canReuse = reusingStableCards && id != changedCard && oldLayout?.isExpanded(id) == panelLayout.isExpanded(id)
                    && oldLayout?.isVisible(id) == true
                    && oldModel.map { cardContent(id, unchangedFrom: $0, to: model) } == true
                let card = canReuse ? oldCards[id] : nil
                let view = card ?? makeCard(id, model: model)
                addContentRow(view)
                renderedCards[id] = view
            }
        }
        for notice in PanelUI.notices(model.notices) { addContentRow(notice) }
        // 紧邻分区共用一条分隔线；非数据行（更新、扫描、失败提示）仍需单独留白。
        if grouped {
            for row in stack.arrangedSubviews where !(row is MoonDetailSection || row is MoonQuotaSection) {
                stack.setCustomSpacing(10, after: row)
            }
        }
        renderedModel = model
        renderedLayout = panelLayout
        stack.needsLayout = true
    }

    @objc fileprivate func toggleFailureDetails() {
        guard showingMainPage, model?.readingDetails.isEmpty == false else { return }
        if !showingFailures { positionBeforeDetails = readingPosition() }
        showingFailures.toggle()
        refreshPanelLayout()
        if showingFailures { scroll(to: 0) }
        if let row = stack.arrangedSubviews.first { PanelMotion.appear(row, from: 0.42) }
        let control = allDescendants(footerContainer).first { $0.identifier?.rawValue == "failureDetails" }
        control?.window?.makeFirstResponder(control)
    }

    /// 全部卡片隐藏时的空态：说明语义（隐藏 ≠ 停止统计）并给一键恢复。
    private func makeAllHiddenPlaceholder() -> NSView {
        let content = PanelUI.stack(spacing: 7)
        PanelUI.addFullWidth(PanelUI.label("所有卡片已隐藏", size: 13, weight: .semibold), to: content)
        PanelUI.addFullWidth(PanelUI.label("数据仍在后台正常获取与统计；可在右上角 ⚙ 设置菜单 → 卡片显示与排序中重新开启。",
                                           size: 11, color: .secondaryLabelColor), to: content)
        let restore = NSButton(title: "恢复默认卡片布局", target: self, action: #selector(restoreDefaultCardLayout))
        restore.setAccessibilityLabel("恢复默认卡片布局")
        PanelUI.addFullWidth(restore, to: content)
        return PanelCardView(containing: content)
    }

    /// 原位卡片设置页：显隐 + 排序 + 恢复默认 + 完成；修改即时写内存并按 persistenceEnabled 落盘。
    private func makeCardSettingsEditor() -> NSView {
        let editor = KimiCardSettingsView(layout: panelLayout, secondaryText: KimiPanelMaterial.secondary,
                                          doneTarget: self, doneAction: #selector(finishCardSettings), moon: usesMoon)
        editor.onLayoutChange = { [weak self] layout in
            guard let self else { return }
            self.panelLayout = layout
            if self.persistenceEnabled { KimiPanelLayoutStore.save(layout) }
        }
        currentCardSettingsEditor = editor
        return editor
    }

    func showUpdateConfirmation(tag: String, notes: String) {
        updateConfirmation = (tag, notes)
        refreshPanelLayout()
        PanelMotion.appear(scrollView)
    }

    func verifyUpdateConfirmationForPreview() -> Bool {
        var confirmed: [String] = []
        onConfirmUpdate = { tag, _ in confirmed.append(tag) }
        showUpdateConfirmation(tag: "v999.0.0", notes: "版本说明")
        guard updateConfirmation?.tag == "v999.0.0", confirmed.isEmpty, moonPullBackground.isHidden else { return false }
        cancelUpdateConfirmation()
        guard updateConfirmation == nil, confirmed.isEmpty,
              !moonPullBackground.isHidden == (stack.arrangedSubviews.first is MoonQuotaSection) else { return false }
        showUpdateConfirmation(tag: "v999.0.0", notes: "版本说明")
        confirmUpdate()
        guard updateConfirmation == nil, confirmed == ["v999.0.0"] else { return false }
        showUpdateConfirmation(tag: "v999.0.0", notes: Array(repeating: "更新说明内容", count: 40).joined(separator: "\n"))
        contentController.view.layoutSubtreeIfNeeded()
        func textScroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.documentView is NSTextView { return scroll }
            for child in view.subviews { if let found = textScroll(in: child) { return found } }
            return nil
        }
        guard let scroll = textScroll(in: stack), let document = scroll.documentView else { return false }
        document.layoutSubtreeIfNeeded()
        let bottom = max(0, document.frame.height - scroll.contentView.bounds.height)
        guard bottom > 0 else { return false }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
        guard scroll.contentView.bounds.origin.y > 0 else { return false }
        popoverDidClose(Notification(name: NSPopover.didCloseNotification))
        return updateConfirmation == nil && confirmed.count == 1
    }

    private func makeUpdateConfirmation(tag: String, notes: String) -> NSView {
        let content = PanelUI.stack(spacing: 7)
        PanelUI.addFullWidth(PanelUI.label("发现新版本 \(tag)", size: 13, weight: .semibold), to: content)
        PanelUI.addFullWidth(PanelUI.label("当前版本 \(BuildInfo.version)", size: 11, color: .secondaryLabelColor), to: content)
        PanelUI.addFullWidth(PanelUI.label("本次更新", size: 12, weight: .semibold), to: content)
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: panelWidth - 32, height: 100))
        text.isEditable = false; text.isSelectable = true; text.drawsBackground = false
        text.font = NSFont.systemFont(ofSize: 12); text.textColor = .labelColor
        text.textContainerInset = NSSize(width: 0, height: 2)
        text.textContainer?.widthTracksTextView = true
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false
        let displayedNotes = UpdateCheck.displayNotes(notes)
        let styledNotes = NSMutableAttributedString(string: displayedNotes, attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor
        ])
        let noteText = displayedNotes as NSString
        for line in displayedNotes.components(separatedBy: "\n") where ["新增", "优化", "修复"].contains(line.trimmingCharacters(in: .whitespaces)) {
            let range = noteText.range(of: line)
            if range.location != NSNotFound { styledNotes.addAttribute(.font, value: NSFont.systemFont(ofSize: 12, weight: .semibold), range: range) }
        }
        text.textStorage?.setAttributedString(styledNotes)
        let notesScroll = NSScrollView()
        notesScroll.translatesAutoresizingMaskIntoConstraints = false
        notesScroll.drawsBackground = false; notesScroll.hasVerticalScroller = true
        notesScroll.autohidesScrollers = true; notesScroll.documentView = text
        let notesBox = NSBox()
        notesBox.translatesAutoresizingMaskIntoConstraints = false
        notesBox.boxType = .custom
        notesBox.borderWidth = 1
        notesBox.borderColor = .separatorColor
        notesBox.fillColor = NSColor.controlBackgroundColor.withAlphaComponent(0.35)
        notesBox.cornerRadius = 7
        notesBox.contentViewMargins = .zero
        notesBox.addSubview(notesScroll)
        NSLayoutConstraint.activate([
            notesScroll.topAnchor.constraint(equalTo: notesBox.topAnchor, constant: 7),
            notesScroll.bottomAnchor.constraint(equalTo: notesBox.bottomAnchor, constant: -7),
            notesScroll.leadingAnchor.constraint(equalTo: notesBox.leadingAnchor, constant: 9),
            notesScroll.trailingAnchor.constraint(equalTo: notesBox.trailingAnchor, constant: -9)
        ])
        let measured = (text.string as NSString).boundingRect(
            with: NSSize(width: panelWidth - 62, height: 10000),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: 12)]).height
        notesBox.heightAnchor.constraint(equalToConstant: min(134, max(48, ceil(measured) + 22))).isActive = true
        PanelUI.addFullWidth(notesBox, to: content)
        PanelUI.addFullWidth(PanelUI.label("安装完成后，应用将自动重启。", size: 11, color: .secondaryLabelColor), to: content)
        let buttons = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 5)
        buttons.addArrangedSubview(PanelUI.spacer())
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancelUpdateConfirmation))
        let install = NSButton(title: "下载并安装", target: self, action: #selector(confirmUpdate))
        for button in [cancel, install] { button.bezelStyle = .rounded; buttons.addArrangedSubview(button) }
        PanelUI.addFullWidth(buttons, to: content)
        return content
    }

    @objc private func cancelUpdateConfirmation() {
        updateConfirmation = nil
        refreshPanelLayout()
        animateContentChange()
    }
    @objc private func confirmUpdate() {
        guard let confirmation = updateConfirmation else { return }
        updateConfirmation = nil
        AnonymousStats.updateConfirmed()
        onConfirmUpdate?(confirmation.tag, confirmation.notes)
        refreshPanelLayout()
    }

    private func readingPosition() -> KimiPanelReadingPosition {
        KimiPanelReadingPosition(stack: stack, cards: renderedCards, clip: scrollView.contentView)
    }

    private func scroll(to y: CGFloat) {
        let clip = scrollView.contentView
        let lower = min(0, clip.bounds.height - stack.frame.height)
        clip.scroll(to: NSPoint(x: 0, y: min(0, max(y, lower))))
        scrollView.reflectScrolledClipView(clip)
    }

    private func restore(_ position: KimiPanelReadingPosition?) {
        scroll(to: position?.target(in: stack, cards: renderedCards) ?? 0)
    }

    var readingOffsetForTest: CGFloat { scrollView.contentView.bounds.minY }
    var readingCardForTest: KimiPanelCardID? { readingPosition().card }

    /// 仅在面板内切换样式、恢复布局或返回主页面时播放。开窗、挂窗和外观重排直接显示最终内容。
    private func animateContentChange() {
        guard isOpen, !PanelMotion.reduced else { return }
        PanelMotion.appear(headerContainer, from: 0.56)
        let visible = stack.arrangedSubviews.filter { !$0.visibleRect.isEmpty }
        for (index, card) in visible.enumerated() {
            let delay = PanelMotion.stagger(index + 1)
            if let moon = card as? MoonQuotaSection {
                // 保持页眉和夜空连成一体，读数与月盘分别出现。
                for (i, row) in moon.readings.enumerated() {
                    PanelMotion.appear(row.valueLabel, from: 0.32, offset: 7, delay: PanelMotion.stagger(i))
                    PanelMotion.appear(row.resetLabel, from: 0.48, offset: 3, delay: PanelMotion.stagger(i + 1))
                    row.meter.illuminate()
                    row.moon?.illuminate(opening: true)
                }
                PanelMotion.appear(moon.explanation, from: 0.40, offset: 3, delay: PanelMotion.stagger(3))
            } else {
                revealDepth(in: card, index: index, delay: delay)
                PanelMotion.appear(card, from: presentedByHover ? 0.54 : 0.36, delay: delay)
                if let classic = card as? QuotaSectionView {
                    for (i, row) in classic.rows.enumerated() {
                        PanelMotion.appear(row.remainingLabel, from: 0.55, offset: 4, delay: PanelMotion.stagger(i))
                        row.progress.reveal(delay: PanelMotion.stagger(i))
                    }
                } else {
                    revealGraphics(in: card)
                }
            }
        }
        PanelMotion.appear(footerContainer, from: 0.60, delay: PanelMotion.stagger(3))
    }

    private func revealDepth(in card: NSView, index: Int, delay: TimeInterval) {
        let views = allDescendants(card)
        let point: CGPoint
        if usesMoon, let chart = views.first(where: { $0 is DailyBarChartCanvas }) as? DailyBarChartCanvas {
            point = chart.convert(chart.selectedPoint, to: card)
        } else if let heading = views.first(where: { $0 is KimiSectionHeading }) as? KimiSectionHeading {
            point = heading.lightOrigin(in: card)
        } else {
            point = CGPoint(x: 22, y: card.isFlipped ? 12 : card.bounds.height - 12)
        }
        PanelMotion.enter(card, at: point, depth: index, delay: delay)
    }

    private func revealGraphics(in card: NSView) {
        var index = 0
        for view in allDescendants(card) {
            if let chart = view as? DailyBarChartCanvas { chart.reveal() }
            else if let cycles = view as? QuotaCycleChartCanvas { cycles.reveal() }
            else if let bar = view as? ShareBarView, !bar.visibleRect.isEmpty {
                bar.reveal(delay: PanelMotion.stagger(index))
                index += 1
            } else if let preview = view as? MoonSummaryGraphic {
                PanelMotion.appear(preview, from: 0.25, offset: 3)
            }
        }
    }

    private var moonDetailsButton: PanelSymbolButton? {
        allDescendants(footerContainer).first { $0.identifier?.rawValue == "PanelRole.footer.details" } as? PanelSymbolButton
    }

    private func refreshPanelLayout(reusingStableCards: Bool = false, replacing changedCard: KimiPanelCardID? = nil,
                                    anchor: NSView? = nil, changingDetails: Bool = false) {
        let reading = readingPosition()
        let clip = scrollView.contentView
        let anchorY = anchor.flatMap { $0.window == nil ? nil : PanelMotion.top($0, in: clip) }
        let animated = (changedCard != nil || changingDetails) && isOpen && !PanelMotion.reduced
        let priorTurn = animated && changingDetails ? moonDetailsButton?.activeTurn?.angle : nil
        let priorPress = animated && changingDetails ? moonDetailsButton.flatMap(PanelMotion.pressSample) : nil
        let sharedChart = animated && changingDetails ? activeDailyChart : nil
        let growth = sharedChart?.growthProgress
        let chartLight = sharedChart == nil ? nil : renderedCards[.brief].flatMap(PanelMotion.lightSample)
        let cardTops = animated ? renderedCards.mapValues { PanelMotion.top($0, in: clip) } : [:]
        let rowTops = animated ? changedCard.flatMap { renderedCards[$0] }.map { motionRows(in: $0) } : nil
        let previousViews = animated ? changedCard.flatMap { renderedCards[$0] }.map(allDescendants) ?? [] : []
        let oldChip = previousViews.compactMap { $0 as? KimiPeriodSelector }.first
        let chipOrigin = oldChip?.displayedX
        let priorCycle = previousViews.compactMap { $0 as? QuotaCycleChartCanvas }.first
        let cursorOrigin = priorCycle?.displayedIndex
        let secondaryPage = showingCardSettings || updateConfirmation != nil
        if secondaryPage && returnPosition == nil { returnPosition = reading }
        let responder = contentController.view.window?.firstResponder as? NSView
        let focusedQuota = (responder as? QuotaProgressView)?.accessibilityLabel()
        let hadCanvasFocus = responder is QuotaCycleChartCanvas
        let hadDailyFocus = contentController.view.window?.firstResponder is DailyBarChartCanvas
        let editorFocusIdentifier = currentEditorFocusIdentifier()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let focusedID = responder.flatMap { $0.isDescendant(of: stack) ? $0.identifier : nil }
        rebuildContent(reusingStableCards: reusingStableCards || changedCard != nil, replacing: changedCard,
                       changingDetails: changingDetails)
        if let focusedID, focusedID.rawValue.hasPrefix("kimi-"),
           responder?.window == nil,
           let replacement = allDescendants(stack).first(where: { $0.identifier == focusedID && $0.acceptsFirstResponder }) {
            replacement.window?.makeFirstResponder(replacement)
        }
        if hadCanvasFocus { restoreCanvasFocus(QuotaCycleChartCanvas.self) }
        if hadDailyFocus { restoreCanvasFocus(DailyBarChartCanvas.self) }
        if let focusedQuota, let replacement = allDescendants(stack).first(where: {
            $0 is QuotaProgressView && $0.accessibilityLabel() == focusedQuota && $0.acceptsFirstResponder
        }) { replacement.window?.makeFirstResponder(replacement) }
        restoreCardSettingsEditorFocus(identifier: editorFocusIdentifier)
        if let button = anchorButton, let window = button.window {
            layoutPanel(buttonWindow: window)
            if secondaryPage {
                scroll(to: 0)
            } else {
                let previous = showingFailures ? nil : positionBeforeDetails
                restore(previous ?? returnPosition ?? reading)
                if !showingFailures { positionBeforeDetails = nil }
                returnPosition = nil
            }
        }
        if changingDetails {
            restore(showingMoonSummary ? nil : moonDetailPosition)
        } else if let name = anchor?.identifier, let anchorY, let changedCard, let card = renderedCards[changedCard],
                  let replacement = allDescendants(card).first(where: { $0.identifier == name }) {
            // 子行重建后将点按的行锚定在原处，底部不足一屏时交给 scroll(to:) 钳制。
            scroll(to: clip.bounds.minY + anchorY - PanelMotion.top(replacement, in: clip))
        }
        CATransaction.commit()
        guard animated else { return }
        let visible = renderedCards.filter { !$0.value.visibleRect.isEmpty }.sorted {
            PanelMotion.top($0.value, in: clip) < PanelMotion.top($1.value, in: clip)
        }
        for (i, entry) in visible.enumerated() {
            let (id, view) = entry
            if let top = cardTops[id] {
                // 折叠后卡片直接落在新命中区，错峰只影响透明度。
                if abs(top - PanelMotion.top(view, in: clip)) > 0.5 {
                    PanelMotion.appear(view, from: 0.67, delay: PanelMotion.stagger(i))
                }
            } else {
                revealDepth(in: view, index: i, delay: PanelMotion.stagger(i))
                PanelMotion.appear(view, from: 0.32, delay: PanelMotion.stagger(i))
                revealGraphics(in: view)
            }
        }
        if let changedCard, let card = renderedCards[changedCard] {
            let views = allDescendants(card)
            let selector = views.compactMap { $0 as? KimiPeriodSelector }.first
            let switched = oldChip != nil && selector != nil && oldChip?.selectionX != selector?.selectionX
            if let chipOrigin, switched { selector?.slide(from: chipOrigin) }
            if let priorCycle, let cursorOrigin,
               let next = views.compactMap({ $0 as? QuotaCycleChartCanvas }).first,
               priorCycle.items.map(\.id) == next.items.map(\.id) {
                next.moveSelection(from: cursorOrigin)
            } else if anchor == nil || switched {
                revealGraphics(in: card)
            }
            let rows = motionRows(in: card).filter { !$0.value.view.visibleRect.isEmpty }
                .sorted { $0.value.y < $1.value.y }
            for (index, entry) in rows.enumerated() {
                let (key, row) = entry
                if let old = rowTops?[key] {
                    if switched || abs(old.y - row.y) > 0.5 {
                        PanelMotion.appear(row.view, from: 0.52, delay: PanelMotion.stagger(index))
                    }
                } else { PanelMotion.appear(row.view, from: 0.30, delay: PanelMotion.stagger(index)) }
            }
            if let name = anchor?.identifier, !switched,
               let button = views.first(where: { $0.identifier == name }) {
                PanelMotion.press(button)
                PanelMotion.pulse(button, color: PanelAccent.codex.color)
            }
        }
        if changingDetails {
            // 上下箭头本身相差半圈。反向时接续旧符号的可见角度，按剩余弧长缩短时长。
            let remaining = Double.pi - abs(priorTurn ?? 0)
            if remaining > 0 {
                moonDetailsButton?.turnSymbol(from: showingMoonSummary ? -remaining : remaining,
                                              duration: PanelMotion.move * remaining / .pi)
            }
            if let button = moonDetailsButton { PanelMotion.press(button, from: priorPress) }
            if let previous = sharedChart, let chart = activeDailyChart, let card = renderedCards[.brief],
               previous.dayList == chart.dayList, let growth {
                chart.continueGrowth(from: growth)
                // 以同一列为起点连接日图和下方环比。没有旧读数图层或截图。
                PanelMotion.focus(card, at: chart.convert(chart.selectedPoint, to: card),
                                  opening: !showingMoonSummary, from: chartLight)
                if !showingMoonSummary, let comparisons = allDescendants(card).first(where: { $0 is ComparisonRowView }),
                   !comparisons.isHiddenOrHasHiddenAncestor {
                    PanelMotion.appear(comparisons, from: 0.40, offset: 3, delay: PanelMotion.stagger(1))
                }
            }
        }
    }

    private func motionRows(in card: NSView) -> [String: (view: NSView, y: CGFloat)] {
        var rows: [String: (view: NSView, y: CGFloat)] = [:]
        for view in allDescendants(card) {
            guard let key = (view as? CacheModelRowView)?.motionKey ?? view.identifier?.rawValue, key.hasPrefix("kimi-row-") ||
                key.hasPrefix("kimi-bucket-") || key.hasPrefix("kimi-cache-source-") else { continue }
            rows[key] = (view, PanelMotion.top(view, in: card))
        }
        return rows
    }

    private func persistPanelLayout() {
        if persistenceEnabled { KimiPanelLayoutStore.save(panelLayout) }
    }

    private func setCardExpanded(_ expanded: Bool, for id: KimiPanelCardID) {
        let current = id == .history ? historyExpanded : panelLayout.isExpanded(id)
        guard current != expanded else { return }
        panelLayout.setExpanded(expanded, for: id)
        persistPanelLayout()
    }

    private func allDescendants(_ root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { allDescendants($0) }
    }

    /// 设置页编辑器持有焦点时返回焦点控件的 identifier（否则 nil）。
    private func currentEditorFocusIdentifier() -> String? {
        guard showingCardSettings, let editor = currentCardSettingsEditor,
              let responder = contentController.view.window?.firstResponder as? NSView,
              allDescendants(editor).contains(responder) else { return nil }
        return responder.identifier?.rawValue
    }

    private func restoreCardSettingsEditorFocus(identifier: String?) {
        guard showingCardSettings, let identifier, let editor = currentCardSettingsEditor,
              let window = contentController.view.window else { return }
        guard let target = allDescendants(editor).first(where: {
            $0.identifier?.rawValue == identifier
        }) else { return }
        window.makeFirstResponder(target)
    }
    private func toggleCard(_ id: KimiPanelCardID) {
        func heading() -> KimiSectionHeading? {
            guard let card = renderedCards[id] else { return nil }
            return allDescendants(card).first { $0 is KimiSectionHeading } as? KimiSectionHeading
        }
        let priorTurn = heading()?.displayedTurn ?? 0
        let rim = heading().flatMap(PanelMotion.pressSample)
        let light = renderedCards[id].flatMap(PanelMotion.lightSample)
        let expanded = id == .history ? !historyExpanded : !panelLayout.isExpanded(id)
        setCardExpanded(expanded, for: id)
        refreshPanelLayout(replacing: id)
        if let heading = heading(), let card = renderedCards[id] {
            heading.animateToggle(expanding: expanded, priorTurn: priorTurn)
            PanelMotion.press(heading, from: rim)
            PanelMotion.focus(card, at: heading.lightOrigin(in: card), opening: expanded, from: light)
        }
    }

    @objc private func toggleUsage() { toggleCard(.usage) }
    @objc private func toggleBrief() { toggleCard(.brief) }
    @objc private func toggleTrendRange() {
        guard usesMoon, showingMainPage, model?.brief.days.count == 30 else { return }
        func rangeButton() -> PanelSymbolButton? {
            renderedCards[.brief].flatMap { card in
                allDescendants(card).first { $0.identifier?.rawValue == "kimi-trend-range" } as? PanelSymbolButton
            }
        }
        let old = rangeButton()
        let prior = old.flatMap(PanelMotion.pressSample)
        let remaining = Double.pi - abs(old?.activeTurn?.angle ?? 0)
        briefRangeDays = briefRangeDays == 30 ? 7 : 30
        briefBaselineLabel = nil
        briefSelectedLabel = nil
        briefSelectedIndex = nil
        refreshPanelLayout(replacing: .brief)
        if let button = rangeButton() {
            PanelMotion.press(button, from: prior)
            if remaining > 0 {
                button.turnSymbol(from: briefRangeDays == 7 ? remaining : -remaining,
                                  duration: PanelMotion.move * remaining / .pi)
            }
        }
    }
    @objc private func toggleTools() { toggleCard(.tools) }
    @objc private func toggleCache() { toggleCard(.cache) }
    @objc private func toggleHistory() { toggleCard(.history) }

    // MARK: 月度额度回顾：浏览状态与交互（状态在控制器，视图无重建即可销毁）

    /// 凭据作用域切换（AppDelegate 代际递增处调用）：清空页锚点、固定选择与浏览窗口。
    /// 重启进程不经过这里——新控制器自带默认状态，天然回到最新页。
    func resetQuotaHistoryBrowsing() {
        invalidateRefreshFeedback()
        moonDetailPosition = nil
        moonPinned = nil
        quotaBrowser.reset()
        cycleBaselineID = nil
        quotaHistoryRecordIDs = []
        if model != nil && showingMainPage { refreshPanelLayout() }
    }

    /// 测试断言用：当前浏览状态（页锚点、固定选择、浏览窗口）。
    var quotaBrowserForTest: QuotaCycleBrowser { quotaBrowser }

    private func makeQuotaHistoryView(model: UsagePanelModel) -> QuotaCycleHistorySectionView {
        let items = QuotaCyclePresentation.items(from: model.history, resetElapsed: model.historyResetElapsed,
                                                 lastRecordOnly: model.historyLastRecordOnly)
        let chronologicalIDs = items.map(\.id)
        if chronologicalIDs != quotaHistoryRecordIDs {
            // 刷新带来新轮次：只在固定选择存在时把页锚点跟过去保证可见，否则保持当前页。
            quotaBrowser.noteRecordsChanged(chronologicalIDs: chronologicalIDs)
            quotaHistoryRecordIDs = chronologicalIDs
        }
        let total = items.count
        let windowSize = quotaBrowser.windowSize
        let range = QuotaCycleBrowser.windowedRange(
            total: total, windowSize: windowSize, pageOffset: quotaBrowser.olderPage)
        let browsable = QuotaCycleBrowser.browsableCount(total: total, windowSize: windowSize)
        let pageCount = browsable == 0 ? 0 : (browsable - 1) / QuotaCyclePresentation.pageSize + 1
        // 额度与观测快照独立到达。同一条当前记录暂不可比时仅暂停，保留基准供追平或 Esc 取消。
        let baseline = items.first {
            $0.id == cycleBaselineID && ($0.comparable || $0.id == model.history.current?.id)
        }
        if baseline == nil { cycleBaselineID = nil }
        let state = QuotaCycleViewState(
            visibleItems: Array(items[range]),
            pageOffset: min(max(0, quotaBrowser.olderPage), max(0, pageCount - 1)),
            pageCount: pageCount,
            hasMoreBeyondWindow: QuotaCycleBrowser.hasMoreBeyondWindow(
                total: total, windowSize: windowSize),
            pinnedID: quotaBrowser.selectedCycleID,
            currentSummary: items.last?.currentSummary)
        return QuotaCycleHistorySectionView(
            model: model.history, state: state, expanded: historyExpanded,
            target: self, action: #selector(toggleHistory),
            onPin: { [weak self] id in self?.quotaHistoryPin(id) },
            onPage: { [weak self] delta in self?.quotaHistoryPage(delta) },
            onExtendWindow: { [weak self] in self?.quotaHistoryExtendWindow() },
            onStep: { [weak self] delta in self?.quotaHistoryStep(delta) },
            moonDetails: continuousDetails, baseline: continuousDetails ? baseline : nil,
            onBaseline: { [weak self] in self?.cycleBaselineID = $0 })
    }

    /// 点击固定选择：只记录稳定 ID，不重建面板（悬停/点击不发网络、不写盘）。
    private func quotaHistoryPin(_ id: UUID) {
        quotaBrowser.select(id)
    }

    /// 翻页按钮：在已载入窗口内 ±1 页；翻页后默认选中本屏最新一轮（最右）。
    private func quotaHistoryPage(_ delta: Int) {
        guard let model else { return }
        let items = QuotaCyclePresentation.items(from: model.history)
        let total = items.count
        guard total > 0 else { return }
        let windowSize = quotaBrowser.windowSize
        let browsable = QuotaCycleBrowser.browsableCount(total: total, windowSize: windowSize)
        let maxPage = max(0, (browsable - 1) / QuotaCyclePresentation.pageSize)
        let target = quotaBrowser.olderPage + delta
        guard target >= 0, target <= maxPage else { return }
        if delta > 0 { quotaBrowser.showOlderPage() } else { quotaBrowser.showNewerPage() }
        let range = QuotaCycleBrowser.windowedRange(
            total: total, windowSize: windowSize, pageOffset: quotaBrowser.olderPage)
        quotaBrowser.select(items[range].last?.id)
        refreshPanelLayout(replacing: .history)
    }

    /// 「更早记录」：浏览窗口每次扩展一批（首批 12，之后每次 +12），不设存储上限；
    /// 当前页位置不动，用户继续翻页或按方向键进入新载入的更早记录。
    private func quotaHistoryExtendWindow() {
        quotaBrowser.loadEarlier()
        refreshPanelLayout(replacing: .history)
    }

    /// 方向键逐组：在全部轮次（旧→新）内移动固定选择，跨页自动翻页；
    /// 目标落在当前浏览窗口之外时按 12 的批次扩展窗口（键盘可到达全部历史）；
    /// 到达最早/最新一轮时钳住不动。
    private func quotaHistoryStep(_ delta: Int) {
        guard let model else { return }
        let items = QuotaCyclePresentation.items(from: model.history)
        let total = items.count
        guard total > 0 else { return }
        let chronologicalIDs = items.map(\.id)
        var index = total - 1
        if let pinned = quotaBrowser.selectedCycleID,
           let pinnedIndex = chronologicalIDs.firstIndex(of: pinned) {
            index = pinnedIndex
        }
        index += delta
        guard index >= 0, index < total else { return }
        // 窗口之外的更早目标：按 12 一批扩展直到覆盖（每次 loadEarlier 恰好 +12）。
        while index < max(0, total - quotaBrowser.windowSize) {
            quotaBrowser.loadEarlier()
        }
        quotaBrowser.reveal(chronologicalIDs[index], chronologicalIDs: chronologicalIDs)
        refreshPanelLayout(replacing: .history)
        restoreCanvasFocus(QuotaCycleChartCanvas.self)
    }

    /// 重建后把第一响应者还给图表画布，方向键可连续逐组（与日图点击后行为一致）。
    private func restoreCanvasFocus<Canvas: NSView>(_ type: Canvas.Type) {
        guard let window = contentController.view.window,
              let canvas = allDescendants(stack).first(where: { $0 is Canvas }) else { return }
        window.makeFirstResponder(canvas)
    }

    @objc private func toggleToolPeriod(_ sender: NSButton) {
        guard sender.tag != toolPeriodIndex else { return }
        toolPeriodIndex = sender.tag
        refreshPanelLayout(replacing: .tools, anchor: sender)
    }
    // 缓存命中周期行：与 toggleToolPeriod 同款语义（in-memory，不落盘）
    @objc private func toggleCachePeriod(_ sender: NSButton) {
        guard sender.tag != cachePeriodIndex else { return }
        cachePeriodIndex = sender.tag
        refreshPanelLayout(replacing: .cache, anchor: sender)
    }
    @objc private func toggleUsageBucket(_ sender: NSButton) {
        if expandedUsageBuckets.contains(sender.tag) { expandedUsageBuckets.remove(sender.tag) }
        else { expandedUsageBuckets.insert(sender.tag) }
        refreshPanelLayout(replacing: .usage, anchor: sender)
    }
    // 缓存命中来源行展开/收起（v2）：与 toggleUsageBucket 同款语义（in-memory Set + 面板重建）；
    // 来源行以 sourceID（ToolID.rawValue）标识，不受周期切换或行序变化影响。
    @objc private func toggleCacheSource(_ sender: NSButton) {
        guard let id = (sender as? CacheSourceRowView)?.sourceID else { return }
        if expandedCacheSources.contains(id) { expandedCacheSources.remove(id) }
        else { expandedCacheSources.insert(id) }
        refreshPanelLayout(replacing: .cache, anchor: sender)
    }

    /// 缓存卡「整体」行尾的全量折叠按钮（v2.2）：对当前周期可见来源一键展开/收起。
    /// 语义：全部展开 → 全部收起；部分/全部收起 → 全部展开。仅操作本周期来源集合，
    /// 其他周期记忆的展开态不受影响；改动走面板重建刷新按钮 glyph 与行渲染。
    @objc private func toggleAllCacheSources(_ sender: NSButton) {
        guard let model,
              model.cache.periods.indices.contains(cachePeriodIndex),
              !model.cache.periods[cachePeriodIndex].sources.isEmpty else { return }
        let sources = model.cache.periods[cachePeriodIndex].sources
        let allExpanded = sources.allSatisfy { expandedCacheSources.contains($0.id) }
        if allExpanded {
            sources.forEach { expandedCacheSources.remove($0.id) }
        } else {
            sources.forEach { expandedCacheSources.insert($0.id) }
        }
        refreshPanelLayout(replacing: .cache, anchor: sender)
    }
    @objc fileprivate func requestUpdateCheck() { onCheckUpdate?() }
    // 版本点击等临时状态行；dismissAfter 到点后自动清除（与 CodexUsage 一致）
    func setUpdateMessage(_ message: String?, dismissAfter: TimeInterval? = nil) {
        updateMessageDismissal?.cancel()
        updateMessageDismissal = nil
        updateMessage = message
        // 临时检查更新反馈只改固定底栏，不重建更新说明、卡片或滚动区。
        if isOpen, let model {
            installChrome(model: presentation(model))
            if message != nil { PanelMotion.appear(footerContainer, from: 0.72) }
        }
        if message != nil, let delay = dismissAfter {
            let dismissal = DispatchWorkItem { [weak self] in self?.setUpdateMessage(nil) }
            updateMessageDismissal = dismissal
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: dismissal)
        }
    }

    private func makeActionButton(_ item: NSMenuItem, _ style: PanelActionButton.Style,
                                  title overrideTitle: String? = nil) -> PanelActionButton {
        let button = PanelActionButton()
        button.menuItem = item
        button.style = style
        button.target = self
        button.action = #selector(performAction(_:))
        button.translatesAutoresizingMaskIntoConstraints = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 6
        button.alignment = .center
        button.keyEquivalent = item.keyEquivalent
        button.keyEquivalentModifierMask = item.keyEquivalentModifierMask
        button.toolTip = item.toolTip
        // 可见键盘焦点圈：面板内 Tab / Full Keyboard Access 能定位到操作按钮
        button.focusRingType = .default
        let title = overrideTitle ?? item.title
        let prominent = style == .prominent
        let textColor: NSColor = prominent ? .white : .labelColor
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: prominent ? .semibold : .regular),
            .foregroundColor: textColor
        ])
        button.setButtonType(.momentaryChange)
        button.isBordered = false
        (button.cell as? NSButtonCell)?.highlightsBy = []
        button.cell?.wraps = true
        button.cell?.lineBreakMode = .byWordWrapping
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: style == .plain ? 26 : 30).isActive = true
        return button
    }

    @objc private func performAction(_ sender: PanelActionButton) {
        // menuItem 为 nil 的按钮（⚙ 头部设置入口等直连 target/action 的用法）回退走按钮
        // 自身 target/action：否则该类按钮经 performAction 路径时点击会静默无效。
        // 回退排除 action == performAction 自身，防漏配 menuItem 的按钮无限递归。
        guard let item = sender.menuItem, let action = item.action else {
            guard let target = sender.target, let action = sender.action,
                  action != #selector(performAction(_:)) else { return }
            _ = NSApp.sendAction(action, to: target, from: sender)
            return
        }
        // 只有「退出」先收起面板；刷新等保持面板打开，动作结果就地可见
        if action == #selector(AppDelegate.onQuit) { close() }
        DispatchQueue.main.async {
            _ = NSApp.sendAction(action, to: item.target, from: item)
        }
    }

    /// 用实际控件检查读取详情、非目标提示、原有更新横幅和版本按钮，仅读取内存预览模型。
    func verifyNoticesForPreview() -> Bool {
        guard previewSuppressesPersistence, isOpen, let original = model else { return false }
        func fail(_ reason: String) -> Bool {
            fputs("KimiUsage notice test: \(reason)\n", stderr)
            return false
        }
        func detailButtons() -> [NSButton] {
            allDescendants(footerContainer).compactMap { $0 as? NSButton }
                .filter { $0.identifier?.rawValue == "failureDetails" }
        }
        func labels() -> [String] {
            allDescendants(stack).compactMap { ($0 as? NSTextField)?.stringValue }
        }
        func render(_ next: UsagePanelModel) {
            update(model: next, panelIsOpen: false)
            refreshPanelLayout(reusingStableCards: true)
        }
        func leadingRowsAreConsistent() -> Bool {
            let rows = stack.arrangedSubviews
            return rows.filter { $0 is UpdateProgressRowView }.count == (UpdateProgressController.shared.isActive ? 1 : 0)
                && !moonPullBackground.isHidden == (rows.first is MoonQuotaSection)
        }
        func lastUpdateFits() -> Bool {
            contentController.view.layoutSubtreeIfNeeded()
            guard let time = allDescendants(footerContainer).first(where: {
                $0.identifier?.rawValue == "PanelRole.footer.updatedAt"
            }) as? NSTextField else { return false }
            return time.stringValue.isEmpty || time.frame.width + 1 >= time.intrinsicContentSize.width
        }
        let messages = original.readingDetails
        guard leadingRowsAreConsistent() else { return fail("update progress or initial pull background") }
        let args = CommandLine.arguments
        if !messages.isEmpty {
            guard lastUpdateFits() else { return fail("last update clipped") }
            var busy = original
            busy.refreshInFlight = true
            busy.refreshBusyVisible = true
            installChrome(model: busy)
            guard lastUpdateFits() else { return fail("last update clipped during refresh") }
            installChrome(model: original)
        }
        contentController.view.layoutSubtreeIfNeeded()
        let updated = allDescendants(footerContainer).first {
            $0.identifier?.rawValue == "PanelRole.footer.updatedAt"
        } as? NSTextField
        if original.loginRequired {
            guard updated?.stringValue == "未登录" else { return fail("login footer changed") }
        } else if messages.isEmpty {
            let expected = original.fiveHourErrorLine != nil ? "5 小时未更新"
                : original.quotaLastOKText.isEmpty ? "—" : "5 小时额度 \(original.quotaLastOKText) 更新"
            guard updated?.stringValue == expected else { return fail("ordinary footer changed") }
        }
        if args.contains("--visual-preview-transient") || args.contains("--visual-preview-states")
            || args.contains("--visual-preview-partial") || args.contains("--visual-preview-zcode-failure") {
            guard !messages.isEmpty else { return fail("missing reading details") }
        } else if !args.contains("--visual-preview-unavailable") && !args.contains("--visual-preview-long") {
            guard messages.isEmpty else { return fail("unrelated notice was moved into reading details") }
        }
        guard !showingFailures, messages.allSatisfy({ !labels().contains($0) }),
              !labels().contains("读取详情"), detailButtons().count == (messages.isEmpty ? 0 : 1) else {
            return fail("initial details leaked or indicator count wrong")
        }
        let available = args.contains("--visual-preview-update-available")
        let active = UpdateProgressController.shared.isActive
        let banners = stack.arrangedSubviews.compactMap { $0 as? PanelActionButton }
            .filter { $0.menuItem?.title == "⬆ 新版本可用，点击更新" }
        guard banners.count == (available && !active ? 1 : 0),
              let version = (allDescendants(headerContainer) + allDescendants(footerContainer))
                .first(where: { $0.identifier?.rawValue.hasSuffix(".version") == true }) as? NSButton,
              let dot = version.subviews.first(where: { $0 is PanelAccentDotView }),
              dot.isHidden == !available else { return fail("original update banner or version dot changed") }
        var checks = 0
        onCheckUpdate = { checks += 1 }
        version.performClick(nil)
        guard checks == 1, updateConfirmation == nil else { return fail("version must still check for updates") }
        if visiblePanelCards.contains(.history),
           args.contains("--visual-preview-quota-save-failed") || args.contains("--visual-preview-quota-load-failed") {
            let wasExpanded = historyExpanded
            if !wasExpanded { toggleHistory() }
            if args.contains("--visual-preview-quota-save-failed") {
                guard labels().filter({ $0.contains("历史未保存") }) == ["历史未保存，当前记录仅在本次运行中可见"]
                    else { return fail("duplicate or missing save warning") }
            } else {
                guard labels().contains("历史记录读取失败"), !usesMoon || labels().contains("历史读取失败")
                    else { return fail("history read failure changed") }
            }
            toggleHistory()
            let summary = args.contains("--visual-preview-quota-save-failed") ? "历史未保存" : "历史读取失败"
            guard labels().contains(summary) else { return fail("history failure missing from collapsed card") }
            if wasExpanded { toggleHistory() }
        }
        if original.loginRequired {
            guard messages == (original.usage.readFailed ? original.usage.notices.map(\.text) : []) else { return fail("login repeated as a quota failure") }
        } else if CommandLine.arguments.contains("--visual-preview-unavailable"),
                  original.usage.notices.isEmpty, messages.count != 1 {
            return fail("identical quota failures should share one explanation")
        }
        if original.usage.readFailed, original.refreshResult(from: original.quotas) != nil {
            return fail("incomplete scan generated a success receipt")
        }
        guard !messages.isEmpty else { return true }
        guard let button = detailButtons().first, button.image != nil, button.frame.width >= 20,
              button.accessibilityHelp() == messages.joined(separator: "\n") else { return fail("inaccessible details") }
        if CommandLine.arguments.contains("--visual-preview-scroll-end"), !scrollToEndForPreview() {
            return fail("expected a scrollable set of cards")
        }
        let priorOffset = readingOffsetForTest
        button.performClick(nil)
        guard leadingRowsAreConsistent(), showingFailures, detailButtons().first?.accessibilityLabel() == "收起读取详情",
              messages.allSatisfy({ text in labels().filter { $0 == text }.count == 1 }) else {
            return fail("detail click lost or duplicated diagnostics")
        }
        detailButtons().first?.performClick(nil)
        guard leadingRowsAreConsistent(), !showingFailures, !labels().contains("读取详情"), abs(priorOffset - readingOffsetForTest) < 1 else {
            return fail("detail collapse did not restore position")
        }
        detailButtons().first?.performClick(nil)
        guard let window = keyWindowForPreview(),
              let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                  windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                  charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else { return fail("Escape event") }
        NSApp.sendEvent(escape)
        guard isOpen, !showingFailures else { return fail("Escape must close only the reading details") }
        detailButtons().first?.performClick(nil)
        var restored = original
        restored.usage.notices = []
        restored.usage.readFailed = false
        restored.fiveHourErrorLine = nil
        restored.quotas = original.quotas.map { var q = $0; q.notices = []; q.readingIssue = nil; return q }
        render(restored)
        guard leadingRowsAreConsistent(), !showingFailures, detailButtons().isEmpty, !labels().contains("读取详情"),
              abs(priorOffset - readingOffsetForTest) < 1 else {
            return fail("recovery retained details")
        }
        render(original)
        guard !showingFailures, detailButtons().count == 1 && !labels().contains("读取详情") else {
            return fail("recurrence opened details automatically")
        }
        return true
    }

    // Verify independent disclosure and retained error notices using the real view tree.
    func verifyPreviewInteractions(expectScroll: Bool) -> Bool {
        func labels(_ view: NSView) -> [String] {
            (view as? NSTextField).map { [$0.stringValue] } ?? []
                + view.subviews.flatMap { labels($0) }
        }
        // 全卡片交互测试从月相固定概览进入明细。概览本身另由 moon-test 和 notice-test 覆盖。
        if showingMoonSummary { toggleMoonDetails() }
        guard isOpen, usageExpanded, briefExpanded else {
            fputs("KimiUsage visual test: missing panel or initial expanded cards\n", stderr); return false
        }
        if toolsExpanded, model?.tools.periods.first?.isEmpty == false {
            contentController.view.layoutSubtreeIfNeeded()
            let toolLabels = allViews(stack).compactMap { $0 as? NSTextField }
            guard toolLabels.contains(where: { $0.stringValue.hasPrefix("Power Tools 仅统计直连 API") }) else {
                fputs("KimiUsage visual test: original Power Tools explanation missing\n", stderr)
                return false
            }
            for name in ["Power Tools", "Godwit", "Nowledge Mem"] {
                guard let field = toolLabels.first(where: { $0.stringValue == name }),
                      field.frame.width + 1 >= field.intrinsicContentSize.width,
                      let tip = field.toolTip, tip.contains("Token"), tip.contains("输入"), tip.contains("输出"),
                      tip.contains("占比") == !usesMoon, tip.hasPrefix(name + "\n") == !usesMoon else {
                    fputs("KimiUsage visual test: missing or truncated \(name) details\n", stderr)
                    return false
                }
            }
        }
        if expectScroll {
            guard scrollToEndForPreview(), let model = model else {
                fputs("KimiUsage visual test: expected scrollable fixture\n", stderr); return false
            }
            let originalReading = readingPosition()
            let oldOrigin = scrollView.contentView.bounds.origin
            guard abs(oldOrigin.y) > 1 else { return false }
            update(model: model)
            let refreshedOrigin = scrollView.contentView.bounds.origin
            guard isOpen, abs(refreshedOrigin.y - oldOrigin.y) < 1 else { return false }
            let sender = NSButton(); sender.tag = 0
            toggleUsageBucket(sender)
            let expandedOrigin = scrollView.contentView.bounds.origin
            // 展开前一张卡会改变绝对偏移，应保持卡片相对锚点，而非旧的像素坐标。
            guard isOpen, abs(expandedOrigin.y - scrollView.contentView.constrainBoundsRect(
                NSRect(x: 0, y: originalReading.target(in: stack, cards: renderedCards),
                       width: scrollView.contentView.bounds.width, height: scrollView.contentView.bounds.height)).minY) < 1
                else { fputs("KimiUsage visual test: lost expanded anchor\n", stderr); return false }
            toggleUsageBucket(sender)
            let collapsedOrigin = scrollView.contentView.bounds.origin
            guard isOpen, abs(collapsedOrigin.y - oldOrigin.y) < 1 else {
                fputs("KimiUsage visual test: lost collapsed anchor\n", stderr); return false
            }
            print("KimiUsage nonzero scroll: before=\(oldOrigin.y) refresh=\(refreshedOrigin.y) expand=\(expandedOrigin.y) collapse=\(collapsedOrigin.y)")
        }
        guard let model = model else { return false }
        let expectedErrors = model.usage.notices.filter { $0.level == .error }.map(\.text)
        let requiresErrors = CommandLine.arguments.contains("--visual-preview-states") || CommandLine.arguments.contains("--visual-preview-long")
        guard !requiresErrors || expectedErrors.count == 2 else {
            fputs("KimiUsage visual test: expected two fixture usage errors, got \(expectedErrors.count)\n", stderr); return false
        }
        if !expectedErrors.isEmpty {
            guard let button = allDescendants(footerContainer).first(where: { $0.identifier?.rawValue == "failureDetails" }) as? NSButton,
                  button.accessibilityLabel() == "查看读取详情", button.toolTip != nil,
                  !labels(stack).contains(where: { expectedErrors.contains($0) }) else { return false }
            button.performClick(nil)
        }
        func verifyErrors(_ stage: String) -> Bool {
            let actual = labels(stack).filter { expectedErrors.contains($0) }
            guard actual.sorted() == expectedErrors.sorted() else {
                fputs("KimiUsage visual test: \(stage) notices expected=\(expectedErrors), actual=\(actual)\n", stderr); return false
            }
            return true
        }
        guard verifyErrors("initial") else { return false }
        // 真实窗口中模拟一次刷新重建，方向键焦点应留在新的日图上。
        guard let window = keyWindowForPreview(),
              let daily = allDescendants(stack).first(where: { $0 is DailyBarChartCanvas }),
              window.makeFirstResponder(daily) else { return false }
        refreshPanelLayout()
        guard let restored = window.firstResponder as? DailyBarChartCanvas, restored !== daily,
              restored.window === window else {
            fputs("KimiUsage visual test: daily chart lost keyboard focus\n", stderr); return false
        }
        window.makeFirstResponder(nil)
        toggleUsage()
        guard !usageExpanded, briefExpanded, verifyErrors("first collapse"),
              let todayTotal = model.usage.buckets.first?.total,
              labels(stack).contains((model.usage.readFailed ? "今日已读" : "今日") + " · " + todayTotal) else {
            fputs("KimiUsage visual test: first collapse state or notices\n", stderr); return false
        }
        toggleBrief()
        let completeMonth = model.brief.days.count == 30 && model.brief.days.allSatisfy(\.scanComplete)
        guard !usageExpanded, !briefExpanded, verifyErrors("second collapse"),
              let monthlyTotal = model.usage.buckets.last?.total,
              let briefHeader = headingButton(axLabel: "展开\(KimiPanelCardID.brief.title)")?.superview,
              labels(briefHeader).contains(completeMonth ? "30 天 · \(monthlyTotal)" : "数据不足") else {
            fputs("KimiUsage visual test: second collapse state or notices\n", stderr); return false
        }
        toggleUsage()
        guard usageExpanded, !briefExpanded else {
            fputs("KimiUsage visual test: first expansion state\n", stderr); return false
        }
        toggleBrief()
        guard usageExpanded, briefExpanded, verifyErrors("re-expanded") else {
            fputs("KimiUsage visual test: second expansion state or notices\n", stderr); return false
        }
        guard verifyTokenBucketInteractionsForPreview() else {
            fputs("KimiUsage visual test: model bucket interactions or alignment\n", stderr); return false
        }
        // 选择工具周期不折叠卡片，摘要跟随所选周期。结束时还原预览初始状态。
        let toolsInitiallyExpanded = toolsExpanded
        if !toolsExpanded { toggleTools() }
        headingButton(axLabel: "工具明细周期：今日")?.performClick(nil)
        guard toolsExpanded, toolPeriodIndex == 0, cachePeriodIndex == 1,
              let leader = model.tools.periods.first?.first else {
            fputs("KimiUsage visual test: tool period selection changed card state\n", stderr); return false
        }
        toggleTools()
        guard !toolsExpanded, headingButton(axLabel: "工具明细周期：今日") == nil,
              let toolHeader = headingButton(axLabel: "展开工具明细")?.superview,
              labels(toolHeader).contains(model.tools.scanComplete ? "今日 · \(leader.name) \(leader.shareText)" : "今日") else {
            fputs("KimiUsage visual test: tool summary or collapsed period controls incorrect\n", stderr); return false
        }
        toggleTools()
        headingButton(axLabel: "工具明细周期：7 天")?.performClick(nil)
        guard toolPeriodIndex == 1, toolsExpanded else { return false }
        if !toolsInitiallyExpanded { toggleTools() }
        // 缓存命中卡守门（v2 fixture 固定）：整体置顶行、来源行数值与展开态 AX 播报、
        // 默认展开 Kimi Work 后嵌套模型行文案齐备。默认周期「7 天」= day 0 与 day -3 两天；
        // k3.1-pro 双源各 98%；来源行名称标签带「› / ⌄」前缀，行名经 AX 标签断言（无前缀）；
        // v2.1 数值拆两列，命中率与输入量为两个独立 label。
        guard !cacheExpanded else { return false }
        toggleCache()
        let cacheTexts = labels(stack)
        for expected in ["缓存命中", "整体", "K3.1 Pro",
                         "97% 命中", "输入\(Fmt.tokens(129_400_000))",
                         "98% 命中", "输入\(Fmt.tokens(80_000_000))",
                         "输入\(Fmt.tokens(48_000_000))",
                         "— 命中", "输入\(Fmt.tokens(1_400_000))"] where !cacheTexts.contains(expected) {
            fputs("KimiUsage visual test: cache hit card missing \(expected)\n", stderr); return false
        }
        func allViews(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { allViews($0) } }
        func cacheSourceRows() -> [CacheSourceRowView] {
            allViews(stack).compactMap { $0 as? CacheSourceRowView }
                .sorted { $0.sourceID < $1.sourceID }
        }
        func cacheRow(_ id: String) -> CacheSourceRowView? {
            cacheSourceRows().first { $0.sourceID == id }
        }
        // v2.1 布局守门 A：周期 pill 用工具明细同款短标签（「今日 / 7 天 / 30 天」），
        // AX 播报短标签显示名；pill 组必须与卡头标题同行（长标签会在 330pt 卡头换行）。
        func cacheLabel(_ text: String) -> NSTextField? {
            allViews(stack).compactMap { $0 as? NSTextField }.first { $0.stringValue == text }
        }
        func headingButton(axLabel: String) -> NSButton? {
            allViews(stack).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == axLabel }
        }
        guard headingButton(axLabel: "缓存命中周期：今日") != nil,
              headingButton(axLabel: "缓存命中周期：7 天") != nil,
              headingButton(axLabel: "缓存命中周期：30 天") != nil,
              headingButton(axLabel: "缓存命中周期：近 7 天") == nil else {
            fputs("KimiUsage visual test: cache period buttons must use tool-card short labels\n", stderr); return false
        }
        guard let cacheTitle = cacheLabel("缓存命中"),
              let periodProbe = headingButton(axLabel: "缓存命中周期：30 天"),
              let selector = periodProbe.superview as? KimiPeriodSelector,
              abs(selector.bounds.height - 24) < 0.5,
              let collapseCache = headingButton(axLabel: "折叠缓存命中") else {
            fputs("KimiUsage visual test: cache header title, period button or disclosure missing\n", stderr); return false
        }
        // hitTest 接受父视图坐标，模拟卡头标题和周期按钮各自的中心点。
        guard let heading = selector.superview as? KimiSectionHeading, let parent = heading.superview else { return false }
        func headerHit(_ view: NSView) -> NSView? {
            let center = NSPoint(x: view.bounds.midX, y: view.bounds.midY)
            return heading.hitTest(view.convert(center, to: parent))
        }
        guard headerHit(cacheTitle) === heading, headerHit(periodProbe) === periodProbe else {
            fputs("KimiUsage visual test: header intercepted period selector or missed title\n", stderr); return false
        }
        let cacheTitleFrame = cacheTitle.convert(cacheTitle.bounds, to: stack)
        let periodProbeFrame = periodProbe.convert(periodProbe.bounds, to: stack)
        let cacheToggleFrame = collapseCache.convert(collapseCache.bounds, to: stack)
        guard abs(cacheTitleFrame.midY - periodProbeFrame.midY) < 4,
              abs(cacheTitleFrame.midY - cacheToggleFrame.midY) < 4 else {
            fputs("KimiUsage visual test: cache period pills and disclosure must stay on the header line\n", stderr); return false
        }
        // 收起后用当前周期的命中率替代按钮，再展开恢复 work 的模型明细。
        collapseCache.performClick(nil)
        let cacheOverallGone = !allViews(stack).contains { $0.identifier?.rawValue == "kimi-cache-overall-row" }
        guard !cacheExpanded, cacheOverallGone, cacheSourceRows().isEmpty,
              headingButton(axLabel: "展开缓存命中") != nil,
              headingButton(axLabel: "缓存命中周期：7 天") == nil,
              let cacheHeader = headingButton(axLabel: "展开缓存命中")?.superview,
              labels(cacheHeader).contains(model.cache.scanComplete ? "7 天 · 97%" : "7 天") else {
            fputs("KimiUsage visual test: cache card collapse must hide details but retain its header\n", stderr); return false
        }
        headingButton(axLabel: "展开缓存命中")?.performClick(nil)
        guard cacheExpanded, expandedCacheSources == ["work"],
              headingButton(axLabel: "折叠缓存命中") != nil,
              labels(stack).contains("K3.1 Pro") else {
            fputs("KimiUsage visual test: cache card expansion must restore source expansion state\n", stderr); return false
        }
        headingButton(axLabel: "缓存命中周期：30 天")?.performClick(nil)
        guard cacheExpanded, cachePeriodIndex == 2, toolPeriodIndex == 1,
              let lastPeriodTotal = model.cache.periods.last?.overall?.inputText,
              labels(stack).contains(lastPeriodTotal) else {
            fputs("KimiUsage visual test: cache period selection failed\n", stderr); return false
        }
        headingButton(axLabel: "缓存命中周期：7 天")?.performClick(nil)
        guard cachePeriodIndex == 1, cacheExpanded, expandedCacheSources == ["work"] else { return false }
        // v2.1 布局守门 B：数值两列（hit/input）三行类型（整体/来源/嵌套模型）共用同一列缘——
        // 经 alignmentRect（Auto Layout 列缘语义；wrapping label 自带 ±2pt 对齐内缩）断言
        // 三行类型的 hit/input 列宽与列缘精确等于 CacheDetailColumns 共享常量、gap 8pt，
        // 即「命中」「输入」起点跨行垂直对齐。
        func cacheColumnRects(_ identifier: String) -> [NSRect] {
            allViews(stack).compactMap { $0 as? NSTextField }
                .filter { $0.identifier?.rawValue == identifier }
                .map { label in label.alignmentRect(forFrame: label.convert(label.bounds, to: stack)) }
        }
        contentController.view.layoutSubtreeIfNeeded()
        stack.layoutSubtreeIfNeeded()
        let hitColumnRects = cacheColumnRects("kimi-cache-hit")
        let inputColumnRects = cacheColumnRects("kimi-cache-input")
        guard hitColumnRects.count >= 3, inputColumnRects.count == hitColumnRects.count else {
            fputs("KimiUsage visual test: cache detail column labels missing (need two shared columns)\n", stderr); return false
        }
        guard hitColumnRects.allSatisfy({ abs($0.width - CacheDetailColumns.hitWidth) < 0.5
                                          && abs($0.minX - hitColumnRects[0].minX) < 0.5 }),
              inputColumnRects.allSatisfy({ abs($0.width - CacheDetailColumns.inputWidth) < 0.5
                                            && abs($0.minX - inputColumnRects[0].minX) < 0.5 }),
              inputColumnRects.allSatisfy({ abs($0.minX - hitColumnRects[0].maxX
                                                - CacheDetailColumns.columnGap) < 0.5 }) else {
            fputs("KimiUsage visual test: cache detail columns must share edges across row types\n", stderr); return false
        }
        // v2.1 布局守门 C：层级呼吸感——整体行与来源组 4pt、展开组尾行与下一来源行 2pt
        //（其余行距走默认 5pt）；行视图经 identifier 定位，间距经 stack customSpacing(after:) 读回。
        func cacheRowView(_ identifier: String) -> NSView? {
            allViews(stack).first { $0.identifier?.rawValue == identifier }
        }
        guard let cacheRootStack = cacheRow("work")?.superview as? NSStackView,
              let cacheOverallRow = cacheRowView("kimi-cache-overall-row"),
              let workGroupTailRow = cacheRowView("kimi-cache-model-row") else {
            fputs("KimiUsage visual test: cache rows or root stack missing for spacing gate\n", stderr); return false
        }
        guard abs(cacheRootStack.customSpacing(after: cacheOverallRow) - 4) < 0.5,
              abs(cacheRootStack.customSpacing(after: workGroupTailRow) - 2) < 0.5 else {
            fputs("KimiUsage visual test: cache card spacing rhythm must be 4 after overall / 2 after expanded group\n", stderr); return false
        }
        // v2 来源行交互守门：三来源行齐备且展开态 AX 播报正确（work 已展开、其余收起）、
        // 视觉顺序按窗口 input 降序（Work 80M > CLI 48M > Hermes 1.4M）、悬停高亮沿 bucket 行；
        // 点击展开 Hermes → 嵌套模型行出现，再点击收起 → 消失，展开切换不改整体行数字；
        // 「整体」行不可展开（无播报「整体」的可点击行）。
        let sourceRows = cacheSourceRows()
        let cacheRows = [cacheOverallRow, workGroupTailRow] + sourceRows
        guard cacheRows.allSatisfy({ row in
            guard let name = allViews(row).compactMap({ $0 as? NSTextField }).first else { return false }
            return usesMoon ? name.toolTip == nil && name.allowsExpansionToolTips && row.toolTip == nil
                : name.toolTip != nil
        }) else {
            fputs("KimiUsage visual test: cache name help mismatch\n", stderr); return false
        }
        guard sourceRows.count == 3, sourceRows.allSatisfy({ $0.verifyHoverForPreview() }) else {
            fputs("KimiUsage visual test: cache source rows missing or hover broken\n", stderr); return false
        }
        let axTexts = sourceRows.compactMap { $0.accessibilityLabel() }
        for expected in ["Kimi Work，98% 命中，输入\(Fmt.tokens(80_000_000))，收起模型明细",
                         "Kimi CLI，98% 命中，输入\(Fmt.tokens(48_000_000))，展开模型明细",
                         "Hermes，— 命中，输入\(Fmt.tokens(1_400_000))，展开模型明细"] where !axTexts.contains(expected) {
            fputs("KimiUsage visual test: cache source row AX missing \(expected)\n", stderr); return false
        }
        func rowFrame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: stack) }
        guard let workFrame = cacheRow("work").map(rowFrame),
              let cliFrame = cacheRow("cli").map(rowFrame),
              let hermesFrame = cacheRow("hermes").map(rowFrame),
              workFrame.minY > cliFrame.minY, cliFrame.minY > hermesFrame.minY else {
            fputs("KimiUsage visual test: cache source rows must sort by window input desc\n", stderr); return false
        }
        guard let hermesRow = cacheRow("hermes"), window.makeFirstResponder(hermesRow) else {
            fputs("KimiUsage visual test: cache hermes source row missing\n", stderr); return false
        }
        hermesRow.performClick(nil)
        var cacheLabelsAfter = labels(stack)
        guard cacheLabelsAfter.contains("Kimi for Coding"),
              cacheLabelsAfter.contains("— 命中"), cacheLabelsAfter.contains("输入\(Fmt.tokens(1_400_000))"),
              cacheLabelsAfter.contains("97% 命中"), cacheLabelsAfter.contains("输入\(Fmt.tokens(129_400_000))") else {
            fputs("KimiUsage visual test: cache hermes expansion missing nested rows or overall drifted\n", stderr); return false
        }
        guard let hermesRowAfterExpand = cacheRow("hermes"), window.firstResponder === hermesRowAfterExpand else {
            fputs("KimiUsage visual test: cache hermes row or focus lost after expand\n", stderr); return false
        }
        hermesRowAfterExpand.performClick(nil)
        cacheLabelsAfter = labels(stack)
        guard !cacheLabelsAfter.contains("Kimi for Coding"),
              cacheLabelsAfter.contains("— 命中"), cacheLabelsAfter.contains("输入\(Fmt.tokens(1_400_000))"),
              cacheLabelsAfter.contains("97% 命中"), cacheLabelsAfter.contains("输入\(Fmt.tokens(129_400_000))") else {
            fputs("KimiUsage visual test: cache hermes collapse failed or overall drifted\n", stderr); return false
        }
        // v2.2.1 全量折叠按钮：紧随「整体」标题，一键展开/收起当前周期全部来源
        //（点击链路真实走 toggleAllCacheSources）。icon 固定双 chevron，开合语义在 AX/tooltip；
        // 注意：点击后面板整体重建，按钮实例随之更换——每次断言前必须按 identifier 重新查找
        func findToggleAll() -> NSButton? {
            allViews(stack).compactMap({ $0 as? NSButton })
                .first(where: { $0.identifier?.rawValue == "kimi-cache-toggle-all" })
        }
        guard let toggleAll = findToggleAll(), window.makeFirstResponder(toggleAll) else {
            fputs("KimiUsage visual test: cache toggle-all button missing or unfocusable\n", stderr); return false
        }
        guard toggleAll.accessibilityLabel() == "全部展开来源" else {
            fputs("KimiUsage visual test: cache toggle-all must offer expand-all when partially expanded\n", stderr); return false
        }
        toggleAll.performClick(nil)   // → 全部展开
        guard let toggleAllExpanded = findToggleAll(), window.firstResponder === toggleAllExpanded else {
            fputs("KimiUsage visual test: cache toggle-all or focus lost after rebuild\n", stderr); return false
        }
        var labelsAll = labels(stack)
        // 折叠态断言用来源行 chevron glyph（"⌄/› 名称"）：「K3.1 Pro」等模型名在本机用量
        // 展开的 bucket 明细里也存在，跨卡同名会撞车（守门顺序在用量 gate 之后）
        let allExpandedRows = ["⌄ Kimi Work", "⌄ Kimi CLI", "⌄ Hermes"].allSatisfy { labelsAll.contains($0) }
        guard toggleAllExpanded.accessibilityLabel() == "全部收起来源",
              allExpandedRows, labelsAll.contains("Kimi for Coding") else {
            fputs("KimiUsage visual test: cache toggle-all expand-all failed\n", stderr); return false
        }
        toggleAllExpanded.performClick(nil)   // → 全部收起
        guard let toggleAllCollapsed = findToggleAll(), window.firstResponder === toggleAllCollapsed else {
            fputs("KimiUsage visual test: cache toggle-all or focus lost after collapse rebuild\n", stderr); return false
        }
        window.makeFirstResponder(nil)
        labelsAll = labels(stack)
        let allCollapsedRows = ["› Kimi Work", "› Kimi CLI", "› Hermes"].allSatisfy { labelsAll.contains($0) }
        let labelOK = toggleAllCollapsed.accessibilityLabel() == "全部展开来源"
        let nestedGone = !labelsAll.contains("Kimi for Coding")
        if !(labelOK && allCollapsedRows && nestedGone) {
            fputs("KimiUsage visual test: cache toggle-all collapse-all failed (labelOK=\(labelOK) collapsed=\(allCollapsedRows) nestedGone=\(nestedGone))\n", stderr); return false
        }
        // 恢复守门默认态（work 展开），块尾 in-memory 断言依赖
        expandedCacheSources = ["work"]
        refreshPanelLayout()
        // 「整体」行不可展开：整体行是无交互 NSView，不存在 accessibilityLabel 以「整体」开头的按钮
        let overallClickables = allViews(stack).compactMap { $0 as? NSButton }
            .filter { ($0.accessibilityLabel() ?? "").hasPrefix("整体") }
        guard overallClickables.isEmpty else {
            fputs("KimiUsage visual test: overall cache row must not be expandable\n", stderr); return false
        }
        // 展开状态 in-memory 保留（展开态跨面板重建不丢；此处仅 work 处于展开态）
        update(model: model)
        return expandedCacheSources == ["work"] && labels(stack).contains("K3.1 Pro")
    }

    func previewQuotaGap(surplus: Bool) {
        guard previewSuppressesPersistence else { return }
        if let section = renderedCards[.quota] as? MoonQuotaSection {
            // 周额度出现时月度会移到第三个位置。按周期选择节余样例。
            let duration = surplus ? QuotaPace.monthDuration : QuotaPace.fiveHourDuration
            section.readings.first { $0.quota.windowDuration == duration }?.onInspect?(true)
            return
        }
        let index = surplus ? 1 : 0
        let bars = allDescendants(stack).compactMap { $0 as? QuotaProgressView }
        if bars.indices.contains(index) { bars[index].setRowHovered(true) }
    }

    func expandAllTokenBucketsForPreview() {
        expandedUsageBuckets = [0, 1, 2]
        refreshPanelLayout()
    }

    /// 视觉预览：预展开缓存命中卡一个来源行（守门嵌套行文案需要；生产路径不调用，不落盘）
    func expandCacheSourceForPreview(_ id: String) {
        expandedCacheSources.insert(id)
    }

    /// 视觉预览：展开工具明细（默认折叠，单独开关验证行布局）
    func expandToolsForPreview() {
        setCardExpanded(true, for: .tools)
        refreshPanelLayout()
    }

    /// 使用真实 Popover 的滚动区、焦点及本地 Esc monitor；数据和偏好均为当前预览进程副本。
    func verifyReadingForPreview() -> Bool {
        func fail(_ reason: String) -> Bool {
            fputs("KimiUsage panel test: FAIL: \(reason)\n", stderr)
            return false
        }
        guard previewSuppressesPersistence, let button = anchorButton, let initial = model,
              initial.brief.days.count == 30, !toolsExpanded, !cacheExpanded else { return fail("fixture") }
        func key(_ code: UInt16, _ text: String) -> Bool {
            guard let window = contentController.view.window,
                  let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { return false }
            NSApp.sendEvent(event)
            return true
        }
        func escape() -> Bool { key(53, "\u{1b}") }
        // 走真实窗口分派：单击标题、空白和图标，各只切换一次，其他卡片保持原视图。
        func usageHeader() -> KimiSectionHeading? {
            renderedCards[.usage].flatMap { allDescendants($0).compactMap { $0 as? KimiSectionHeading }.first }
        }
        guard let host = keyWindowForPreview(), let stableChart = activeDailyChart else { return fail("window or chart") }
        for (index, x) in [45.0, 95.0, 9.0].enumerated() {
            guard let header = usageHeader() else { return fail("heading \(index)") }
            header.scrollToVisible(header.bounds)
            let point = header.convert(.init(x: x, y: header.bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: host.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
                    else { return fail("heading event") }
                NSApp.sendEvent(event)
            }
            guard usageExpanded == (index == 1), activeDailyChart === stableChart else {
                return fail("heading click or unrelated refresh \(index)")
            }
        }
        guard let toggle = usageHeader()?.disclosure, host.makeFirstResponder(toggle), key(49, " "),
              usageExpanded, host.firstResponder === usageHeader()?.disclosure,
              stableChart === activeDailyChart else { return fail("keyboard disclosure or focus") }
        host.makeFirstResponder(nil)
        // 让额度不在首位，以实际非零偏移验证两条入口互不覆盖。
        panelLayout.move(.quota, to: 1)
        toggleCache()
        expandToolsForPreview()
        expandAllTokenBucketsForPreview()
        guard let brief = renderedCards[.brief] else { return fail("brief missing") }
        scroll(to: -KimiPanelReadingPosition.top(of: brief, in: stack) - 7)
        let reading = readingPosition()
        guard reading.scrollY < -10, reading.card != nil else { return fail("fixture did not scroll: \(reading), clip=\(scrollView.contentView.bounds), stack=\(stack.frame), card=\(brief.frame)") }
        close()
        presentedByHover = true
        show(anchoredTo: button)
        let anchored = usesMoon
            ? showingMoonSummary && abs(readingOffsetForTest) < 1 && stack.arrangedSubviews.first is MoonQuotaSection
            : readingCardForTest == .quota
        guard anchored, displayedAccountLineForTest == "当前账号",
              model?.accountLine == initial.accountLine, !allDescendants(headerContainer).contains(where: {
                  $0.toolTip == initial.accountLine || ($0 as? NSTextField)?.stringValue == initial.accountLine
              }) else { return fail("hover anchor/privacy") }
        close()
        show(anchoredTo: button)
        guard abs(readingOffsetForTest - reading.scrollY) < 1, displayedAccountLineForTest == initial.accountLine,
              let chart = activeDailyChart, let window = keyWindowForPreview(), window.makeFirstResponder(chart)
              else { return fail("click did not restore reading: \(readingOffsetForTest), expected \(reading.scrollY)") }
        var partial = initial.brief.days[0]
        partial.scanComplete = false
        guard KimiDailyComparison.comparableAmount(partial.reading) == nil else { return fail("partial day") }
        guard key(49, " "), chart.baselineLabel == nil,
              key(123, "\u{f702}"), key(49, " "), let base = chart.baselineLabel,
              key(123, "\u{f702}"), let text = chart.comparisonText, text.contains("Token"),
              (chart.accessibilityValue() as? String)?.contains(text) == true else { return fail("keyboard comparison or AX") }
        let selected = chart.selectedIndex
        var next = initial
        next.quotas[0].remainingRatio = 0.64
        self.model = next
        refreshPanelLayout(reusingStableCards: true)
        guard activeDailyChart === chart, window.firstResponder === chart,
              abs(readingOffsetForTest - reading.scrollY) < 1 else { return fail("stable chart or anchor") }
        next.brief.days[0].total = 0
        self.model = next
        refreshPanelLayout(reusingStableCards: true)
        guard let replacement = activeDailyChart, replacement !== chart, replacement.baselineLabel == base,
              replacement.selectedIndex == selected, replacement.comparisonText == text,
              window.firstResponder === replacement, escape(), isOpen, replacement.baselineLabel == nil
              else { return fail("changed chart rebuild or comparison Esc") }
        func mouse(_ type: NSEvent.EventType, _ index: Int) -> Bool {
            let point = replacement.convert(NSPoint(x: (CGFloat(index) + 0.5) * replacement.bounds.width / 30,
                                                   y: replacement.bounds.midY), to: nil)
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                else { return false }
            if type == .mouseMoved { replacement.mouseMoved(with: event) }
            else { replacement.mouseDown(with: event) }
            return true
        }
        guard mouse(.leftMouseDown, 0), replacement.baselineLabel == next.brief.days[0].label,
              mouse(.mouseMoved, 1), replacement.comparisonText?.contains("+") == true,
              mouse(.mouseMoved, 29), replacement.comparisonText?.contains("不可比较") == true else { return fail("zero / mouse / today") }
        showCardSettings()
        guard let editor = currentCardSettingsEditor else { return fail("editor") }
        update(model: initial)
        guard editor === currentCardSettingsEditor, escape(), !showingCardSettings,
              briefBaselineLabel == next.brief.days[0].label, isOpen, abs(readingOffsetForTest - reading.scrollY) < 1
              else { return fail("settings or layered Esc") }
        showUpdateConfirmation(tag: "v999.0.0", notes: String(repeating: "离线说明\n", count: 70))
        guard let notes = allDescendants(stack).compactMap({ $0 as? NSTextView }).first,
              let clip = notes.enclosingScrollView?.contentView else { return fail("notes") }
        clip.scroll(to: NSPoint(x: 0, y: 80))
        let y = clip.bounds.minY
        update(model: next)
        guard renderedCards.isEmpty, y > 0, notes.window === window, clip.bounds.minY == y, escape(), isOpen,
              updateConfirmation == nil, abs(readingOffsetForTest - reading.scrollY) < 1,
              briefBaselineLabel == next.brief.days[0].label, escape(), isOpen, briefBaselineLabel == nil,
              escape(), !isOpen else { return fail("notes or final Esc") }
        return true
    }

    /// 卡片设置原生交互守门（--visual-preview-card-settings-test，preview-only，真实窗口）：
    /// 打开设置页 → 显隐复选框 / 上移按钮 / 完成 / 重开保留 / 全隐藏空态 / 恢复默认，
    /// 全部真实按钮事件（performClick）；断言焦点落编辑器、布局应用到内容卡、
    /// 真实 UserDefaults 未被写（previewSuppressesPersistence）。离线 self-test 只覆盖
    /// 无窗口安全的模型与结构断言，不在此重复。
    func runCardSettingsTestForPreview() -> Bool {
        func fail(_ message: String) -> Bool {
            fputs("KimiUsage card settings test: FAIL: \(message)\n", stderr)
            return false
        }
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        let defaultsKey = KimiPanelLayout.defaultsKey
        let storedBefore = UserDefaults.standard.data(forKey: defaultsKey)
        func cardTitleSequence() -> [String] {
            stack.arrangedSubviews.map { row in
                if let lunar = row as? MoonQuotaSection, lunar.readings.count == 2 {
                    return KimiPanelCardID.quota.title
                }
                if row is MoonDetailSection, descendants(row).contains(where: {
                    $0.identifier?.rawValue == "kimi-heading-\(KimiPanelCardID.brief.title)"
                }) { return KimiPanelCardID.brief.title }
                return descendants(row).compactMap { ($0 as? NSTextField)?.stringValue }
                    .first { ["剩余额度", "本机用量", "每日趋势 · 本机", "月度额度回顾", "工具明细", "缓存命中"].contains($0) }
            }.compactMap { $0 }
        }
        func editorButton(in view: NSView, _ identifier: String) -> NSButton? {
            descendants(view).first { $0.identifier?.rawValue == identifier } as? NSButton
        }
        // 打开设置页（与菜单动作同路径）；焦点必须落到编辑器（GLM 实测坑：残留焦点会被 Space 重入）
        showCardSettings()
        guard showingCardSettings, let editor = cardSettingsEditorForTest else {
            return fail("card settings editor missing")
        }
        if let window = contentController.view.window,
           window.firstResponder !== editor.initialKeyView {
            return fail("settings editor did not take initial focus")
        }
        let expected: [KimiPanelCardID] = usesMoon
            ? [.quota, .brief, .usage, .history, .tools, .cache] : KimiPanelCardID.allCases
        guard editor.layout.order(moon: usesMoon) == expected else {
            return fail("editor rows must cover every card")
        }
        guard editor.verifyDragForPreview() else { return fail("drag threshold, drop, cancellation or undo") }
        // 真实复选框：隐藏工具明细
        guard let toolsToggle = editorButton(in: editor, "CardToggle.tools"),
              toolsToggle.toolTip == (usesMoon ? nil : "显示工具明细"),
              descendants(editor).contains(where: { $0.toolTip == "拖动排序" }) == !usesMoon else {
            return fail("tools toggle missing")
        }
        toolsToggle.performClick(nil)
        guard editor.layout.isVisible(.tools) == false
              && editor.layout.visibleOrder(moon: usesMoon) == expected.filter({ $0 != .tools }) else {
            return fail("tools toggle changed other cards")
        }
        // 真实上移：月度额度回顾上移一格
        guard let historyUp = editorButton(in: editor, "CardMoveUp.history") else {
            return fail("history move-up button missing")
        }
        historyUp.performClick(nil)
        var moved = expected
        moved.swapAt(2, 3)
        guard editor.layout.order(moon: usesMoon) == moved else {
            return fail("history move-up changed order unexpectedly")
        }
        // 真实「完成」：退出设置页并应用布局
        guard let doneButton = descendants(editor).compactMap({ $0 as? NSButton })
            .first(where: { $0.title == "完成" }) else {
            return fail("done button missing")
        }
        doneButton.performClick(nil)
        guard !showingCardSettings else { return fail("settings did not close") }
        guard cardTitleSequence() == moved.filter({ $0 != .tools }).map(\.title) else {
            return fail("finished layout not applied: \(cardTitleSequence())")
        }
        // 重开：编辑器重建但布局与开关状态保留
        showCardSettings()
        guard let reopened = cardSettingsEditorForTest, reopened !== editor else {
            return fail("settings editor did not rebuild on reopen")
        }
        guard reopened.layout == editor.layout else { return fail("layout lost on reopen") }
        guard let reopenedToolsToggle = editorButton(in: reopened, "CardToggle.tools"),
              reopenedToolsToggle.state == .off else {
            return fail("toggle state lost on rebuild")
        }
        // 逐个隐藏剩余卡（每次点击后行视图重建，按钮现取现用）
        for id in KimiPanelCardID.allCases where id != .tools {
            guard let toggle = editorButton(in: reopened, "CardToggle.\(id.rawValue)") else {
                return fail("toggle missing for \(id.rawValue)")
            }
            toggle.performClick(nil)
        }
        guard reopened.layout.visibleOrder.isEmpty else { return fail("all-off toggles failed") }
        guard let done = descendants(reopened).compactMap({ $0 as? NSButton })
            .first(where: { $0.title == "完成" }) else {
            return fail("done button missing on reopened editor")
        }
        done.performClick(nil)
        // 全隐藏空态：说明 + 恢复入口，且不留任何内容卡
        guard descendants(contentController.view).compactMap({ ($0 as? NSTextField)?.stringValue })
            .contains(where: { $0.contains("所有卡片已隐藏") }) else {
            return fail("all-hidden state did not explain itself")
        }
        guard let restoreButton = descendants(contentController.view).compactMap({ $0 as? NSButton })
            .first(where: { $0.title == "恢复默认卡片布局" }) else {
            return fail("all-hidden restore button missing")
        }
        restoreButton.performClick(nil)
        guard panelLayout == .default, cardTitleSequence() == expected.map(\.title) else {
            return fail("restore default did not reinstall every card")
        }
        guard showingCardSettings == false else { return fail("settings page leaked after restore") }
        let storedAfter = UserDefaults.standard.data(forKey: defaultsKey)
        guard storedAfter == storedBefore else { return fail("preview wrote real UserDefaults") }
        return true
    }

    /// 月度额度回顾几何守门（--visual-preview-test / --visual-preview-quota-geometry）：
    /// 卡片位于每日趋势 · 本机之后、工具明细之前；六组单槽不重叠且不越出画布；详情固定高度。
    /// 直接读已布局的真实 Popover 内容，不用文字存在冒充几何通过。
    func verifyQuotaHistoryGeometryForPreview() -> Bool {
        func fail(_ message: String) -> Bool {
            fputs("KimiUsage quota history geometry test: FAIL: \(message)\n", stderr)
            return false
        }
        contentController.view.layoutSubtreeIfNeeded()
        stack.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        let rows = stack.arrangedSubviews
        func rowTitle(_ row: NSView) -> String? {
            if row is MoonDetailSection, descendants(row).contains(where: {
                $0.identifier?.rawValue == "kimi-heading-\(KimiPanelCardID.brief.title)"
            }) { return KimiPanelCardID.brief.title }
            return descendants(row).compactMap { ($0 as? NSTextField)?.stringValue }
                .first { ["本机用量", "每日趋势 · 本机", "月度额度回顾", "工具明细"].contains($0) }
        }
        // 注意保持原行索引：无标题行（更新按钮等）不参与 compact，索引必须落在 rows 上。
        let titled = rows.enumerated().compactMap { index, row in rowTitle(row).map { (index, $0) } }
        guard let brief = titled.first(where: { $0.1 == "每日趋势 · 本机" })?.0,
              let history = titled.first(where: { $0.1 == "月度额度回顾" })?.0,
              let tools = titled.first(where: { $0.1 == "工具明细" })?.0,
              brief < history, history < tools else {
            return fail("card order wrong: \(titled.map(\.1))")
        }
        let card = rows[history]
        let cardFrame = card.convert(card.bounds, to: contentController.view)
        guard abs(cardFrame.width - (panelWidth - 32)) < 0.5 else {
            return fail("history card width \(cardFrame.width) != panelWidth-32 \(panelWidth - 32)")
        }
        guard cardFrame.maxX <= panelWidth - 16 + 0.5, cardFrame.minX >= 16 - 0.5 else {
            return fail("history card overflows panel: \(cardFrame) in \(panelWidth)")
        }
        guard let canvas = descendants(card).compactMap({ $0 as? QuotaCycleChartCanvas }).first else {
            return fail("history chart canvas missing")
        }
        canvas.layoutSubtreeIfNeeded()
        let groups = canvas.groupFramesForTest
        let expectedItems = QuotaCyclePresentation.items(from: model?.history ?? .inactive,
            resetElapsed: model?.historyResetElapsed ?? false, lastRecordOnly: model?.historyLastRecordOnly ?? false)
        guard !expectedItems.isEmpty else { return fail("history fixture has no records") }
        guard groups.count == min(QuotaCyclePresentation.pageSize, expectedItems.count) else {
            return fail("expected \(min(QuotaCyclePresentation.pageSize, expectedItems.count)) groups, got \(groups.count)")
        }
        for (index, group) in groups.enumerated() {
            guard group.slot.minX >= -0.5, group.slot.maxX <= canvas.bounds.width + 0.5,
                  group.track.maxY <= canvas.bounds.height + 0.5, group.track.minY >= -0.5 else {
                return fail("group \(index) out of canvas bounds: \(group) in \(canvas.bounds)")
            }
            let trackWidth = continuousDetails ? QuotaCycleVisualMetrics.moonTrackWidth : KimiPanelVisuals.slotWidth
            guard abs(group.track.width - trackWidth) < 0.01,
                  abs(group.track.midX - group.slot.midX) < 0.01 else {
                return fail("group \(index) slot must be centered \(trackWidth)pt track: \(group)")
            }
            if let fill = group.fill {
                guard fill.width == group.track.width,
                      abs(fill.maxY - group.track.maxY) < 0.0001,
                      fill.minY >= group.track.minY - 0.0001,
                      fill.height <= group.track.height + 0.0001 else {
                    return fail("group \(index) fill must share baseline and stay inside track: \(group)")
                }
                let item = canvas.items[index]
                guard abs(fill.height / group.track.height - CGFloat(item.usedPercent / 100)) < 0.002 else {
                    return fail("group \(index) fill fraction drifted from observed percent: \(group)")
                }
            }
            if index > 0, groups[index - 1].slot.maxX > group.slot.minX + 0.5 {
                return fail("group \(index) overlaps previous group: \(group.slot) vs \(groups[index - 1].slot)")
            }
        }
        guard abs(canvas.frame.height - QuotaCycleVisualMetrics.canvasHeight) < 1 else {
            return fail("chart row height changed: canvas=\(canvas.frame.height)")
        }
        // 图下状态行跟随「悬停 ?? 固定 ?? 本屏最新」；无大主数值行（对齐兄弟 App）
        let statusTexts = descendants(card).compactMap { ($0 as? NSTextField)?.stringValue }
        guard let expectedStatus = expectedItems.last?.detailTitle,
              statusTexts.contains(expectedStatus) else {
            return fail("quota status line missing or not following selection")
        }
        let visibleTexts = descendants(card).compactMap { ($0 as? NSTextField)?.stringValue }
        guard !visibleTexts.contains(where: { $0 == "进行中" || $0.contains("当前剩余") }) else {
            return fail("bottom status/remaining strip must be removed")
        }
        if let latest = expectedItems.last {
            // 两种样式都不把整段详情重复铺在图下。
            guard !visibleTexts.contains(latest.detailValue) else {
                return fail("remaining detail text must stay in tooltip/VoiceOver only")
            }
            if continuousDetails {
                guard let section = descendants(card).compactMap({ $0 as? QuotaCycleHistorySectionView }).first,
                      section.showsInlineDetailsForPreview(latest) else {
                    return fail("moon cycle details must stay inline and accessible without tooltips")
                }
            } else {
                guard canvas.toolTipForPreview?.contains(latest.detailTitle) == true,
                      canvas.toolTipForPreview?.contains(latest.detailValue) == true else {
                    return fail("canvas tooltip must carry the selected cycle details")
                }
            }
        }
        guard canvas.canvasSubviewCountForPreview == 0 else {
            return fail("in-canvas hover overlay view must be removed")
        }
        guard canvas.focusRingTypeForPreview == .none else {
            return fail("canvas must not draw a full-canvas focus ring outline")
        }
        return true
    }

    /// 双窗口匀速参考原生几何守门。只读当前固定预览模型和真实 Popover 视图树，
    /// 不访问真实凭据、额度接口、扫描状态或 UserDefaults。
    func verifyQuotaPaceGeometryForPreview() -> Bool {
        func fail(_ message: String) -> Bool {
            fputs("KimiUsage quota pace geometry test: FAIL: \(message)\n", stderr)
            return false
        }
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        guard isOpen, let model, model.quotas.map(\.title) == ["5 小时", "月度"] else { return fail("dual-window fixture missing") }
        contentController.view.layoutSubtreeIfNeeded()
        stack.layoutSubtreeIfNeeded()
        guard let card = descendants(stack).compactMap({ $0 as? QuotaSectionView }).first else {
            return fail("quota card missing")
        }
        let cardFrame = card.convert(card.bounds, to: contentController.view)
        guard abs(cardFrame.width - (panelWidth - 32)) < 0.5,
              cardFrame.minX >= 15.5, cardFrame.maxX <= panelWidth - 15.5 else {
            return fail("quota card overflows panel: \(cardFrame) in \(panelWidth)")
        }
        let fields = descendants(card).compactMap { $0 as? NSTextField }
        let legend = fields.first { $0.identifier?.rawValue == "QuotaHeader.paceLegend" }
        let hasLegend = legend != nil
        guard hasLegend == model.quotas.contains(where: { $0.pace != nil }) else {
            return fail("legend must hide only when every row has no marker")
        }
        guard !fields.contains(where: { $0.stringValue == "重置时间" }),
              legend == nil || legend?.toolTip == "参考线表示按剩余时间匀速使用时的剩余额度" else {
            return fail("obsolete reset column header or missing pace legend tooltip")
        }
        let protectedTexts = Set(model.quotas.flatMap {
            [$0.title.replacingOccurrences(of: "窗口", with: ""), Fmt.quotaPct($0.remainingRatio), $0.resetDisplayText]
        })
        for field in fields where field.identifier?.rawValue == "QuotaHeader.paceLegend"
            || protectedTexts.contains(field.stringValue) {
            guard field.frame.width + 0.5 >= field.intrinsicContentSize.width else {
                return fail("truncated text at \(panelWidth)pt: \(field.stringValue)")
            }
            if let quota = model.quotas.first(where: { $0.resetDisplayText == field.stringValue }) {
                let expected = quota.comparison == nil ? quota.resetOriginalText : quota.allowanceHelp
                guard field.toolTip == expected else { return fail("reset original-time/help tooltip missing") }
            }
        }
        let progressViews = descendants(card).compactMap { $0 as? QuotaProgressView }
        let quotaRows = descendants(card).compactMap { $0 as? QuotaWindowView }
        guard progressViews.count == 2, quotaRows.count == 2 else { return fail("missing quota rows") }
        card.layoutSubtreeIfNeeded()
        let valueEdges = quotaRows.map { $0.remainingLabel.convert($0.remainingLabel.bounds, to: card).maxX }
        guard valueEdges.allSatisfy({ abs($0 - valueEdges[0]) < 0.5 }),
              quotaRows.allSatisfy({ $0.remainingLabel.alignment == .right }) else {
            return fail("quota percentages must align: \(valueEdges)")
        }
        for (index, progress) in progressViews.enumerated() {
            let quota = model.quotas[index]
            progress.layoutSubtreeIfNeeded()
            let frame = progress.convert(progress.bounds, to: card)
            guard abs(frame.minX - PanelCardView.contentInset) < 0.5,
                  abs(frame.width - (card.bounds.width - 2 * PanelCardView.contentInset)) < 0.5,
                  abs(progress.bounds.height - QuotaProgressView.canvasHeight) < 0.01,
                  abs(progress.trackFrameForTest.height - QuotaProgressView.trackHeight) < 0.01,
                  abs(progress.trackFrameForTest.midY - progress.bounds.midY) < 0.01 else {
                return fail("progress must be full-width with an 8pt track centered in 18pt: \(frame)")
            }
            let expectedFill = progress.trackFrameForTest.width * CGFloat(quota.remainingRatio ?? 0)
            guard abs(progress.fillFrameForTest.width - expectedFill) < 0.01 else {
                return fail("fill does not use raw remaining ratio")
            }
            guard progress.hitTest(NSPoint(x: progress.bounds.midX, y: progress.bounds.midY)) == nil else {
                return fail("decorative layer intercepted mouse")
            }
            let row = quotaRows[index]
            if let comparison = quota.comparison {
                progress.setRowHovered(true)
                contentController.view.layoutSubtreeIfNeeded()
                row.layoutSubtreeIfNeeded()
                if comparison.difference != 0, let marker = progress.markerFrameForTest {
                    guard let line = progress.gapFrameForTest, progress.bounds.contains(line),
                          abs(line.minX - min(expectedFill, marker.midX)) < 0.01,
                          abs(line.maxX - max(expectedFill, marker.midX)) < 0.01,
                          abs(line.maxY + 3 - progress.trackFrameForTest.minY) < 0.01 else {
                        return fail("missing or misplaced hover comparison line")
                    }
                } else if progress.gapFrameForTest != nil { return fail("unexpected line on equal values") }
                let reset = row.resetLabelForTest
                let warns = comparison.needsWarning(reset: quota.resetPresentation)
                if warns {
                    guard let warning = row.warningLabel, warning.stringValue == comparison.detail,
                          warning.frame.height > 0, warning.frame.width + 0.5 >= warning.intrinsicContentSize.width,
                          reset.stringValue == quota.resetDisplayText else {
                        return fail("low balance must show its comparison and retain reset time")
                    }
                } else if row.warningLabel != nil {
                    return fail("unexpected warning")
                }
                // NSTextField 的 frame 含两侧留白，Auto Layout 对齐的是 alignmentRect。
                let aligned = reset.alignmentRect(forFrame: reset.frame)
                guard let parent = reset.superview,
                      warns || [comparison.detail, comparison.compactDetail, comparison.status].contains(reset.stringValue),
                      aligned.width + 0.5 >= reset.intrinsicContentSize.width,
                      parent.convert(aligned, to: card).maxX <= card.bounds.width - PanelCardView.contentInset + 0.5,
                      reset.accessibilityLabel() == (warns ? quota.resetOriginalText : quota.allowanceHelp) else {
                    return fail("hover overflow: \(reset.stringValue), field=\(reset.convert(reset.bounds, to: card)), intrinsic=\(reset.intrinsicContentSize.width), card=\(card.bounds.width), AX=\(reset.accessibilityLabel() == quota.allowanceHelp)")
                }
                progress.setRowHovered(false)
            }
            guard progress.gapFrameForTest == nil else { return fail("line remained after hover exit") }
            if let pace = quota.pace {
                guard let marker = progress.markerFrameForTest else { return fail("marker missing") }
                guard abs(marker.width - QuotaProgressView.markerWidth) < 0.01,
                      abs(marker.height - QuotaProgressView.markerHeight) < 0.01,
                      marker.minX >= -0.01, marker.maxX <= progress.bounds.width + 0.01 else {
                    return fail("marker clipped: \(marker) in \(progress.bounds)")
                }
                let expectedX = (progress.bounds.width - marker.width) * CGFloat(pace.referenceRatio)
                let expectedHelp = quota.comparison == nil ? quota.paceDetail : quota.allowanceHelp
                let spoken = progress.accessibilityValue() as? String
                guard abs(marker.minX - expectedX) < 0.01,
                      abs(progress.markerBorderWidthForTest - 1) < 0.01,
                      progress.toolTip == expectedHelp,
                      spoken?.contains(quota.paceDetail ?? "") == true,
                      quota.comparison == nil || (spoken?.contains(quota.comparison?.detail ?? "") == true
                                                  && spoken?.contains("匀速估算") == true) else {
                    return fail("marker position, border, tooltip or VoiceOver mismatch")
                }
            } else if progress.markerFrameForTest != nil {
                return fail("degraded row unexpectedly drew marker")
            }
        }
        let args = CommandLine.arguments
        if args.contains("--visual-preview-quota-elapsed") {
            guard model.quotas[0].resetDisplayText == "等待重置确认", model.quotas[0].remainingRatio == nil,
                  model.quotas[0].pace == nil, !progressViews[0].acceptsFirstResponder,
                  model.quotas[1].resetPresentation?.phase == .approaching else { return fail("elapsed or countdown state") }
        }
        if args.contains("--visual-preview-quota-pace") {
            guard model.quotas[0].paceDetail?.contains("比参考多") == true,
                  model.quotas[1].paceDetail?.contains("比参考少") == true else {
                return fail("above/below fixture mismatch")
            }
        }
        if args.contains("--visual-preview-quota-pace-degraded") {
            guard model.quotas.allSatisfy({ $0.pace == nil }), !hasLegend else {
                return fail("missing reset/stale/error fixture did not fully degrade")
            }
        }
        if args.contains("--visual-preview-quota-pace-endpoints") {
            guard model.quotas[0].pace?.referenceRatio == 0,
                  model.quotas[1].paceDetail?.contains("剩余 <1%") == true,
                  model.quotas[1].paceDetail?.contains("49.7 个百分点") == true else {
                return fail("endpoint or raw <1% delta mismatch")
            }
        }
        return true
    }

    // MARK: 月度额度回顾原生交互守门
    //
    // --visual-preview --visual-preview-quota-history --visual-preview-test：
    // 悬停临时详情/点击固定/移出恢复/方向键逐组跨页/翻页按钮/「更早记录」每次扩展 12/
    // 折叠重开与刷新保持/作用域切换重置/VoiceOver 详情，全部用真实 AppKit 事件
    // （performClick + NSEvent 投递）驱动；不直调 handler 冒充点击。fixture 为 13 轮
    // 固定快照：首批浏览窗口 12（两页），窗口外恰好 1 条更早记录。
    func verifyQuotaHistoryInteractionsForPreview() -> Bool {
        func fail(_ message: String) -> Bool {
            fputs("KimiUsage quota history interaction test: FAIL: \(message)\n", stderr)
            return false
        }
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        func section() -> QuotaCycleHistorySectionView? {
            descendants(contentController.view).compactMap { $0 as? QuotaCycleHistorySectionView }.first
        }
        func canvas(_ section: QuotaCycleHistorySectionView) -> QuotaCycleChartCanvas? {
            descendants(section).compactMap { $0 as? QuotaCycleChartCanvas }.first
        }
        func hasLabel(_ text: String, in section: QuotaCycleHistorySectionView) -> Bool {
            descendants(section).compactMap { $0 as? NSTextField }
                .contains { $0.stringValue == text }
        }
        guard isOpen, historyExpanded, let model = model else { return fail("initial state") }
        let items = QuotaCyclePresentation.items(from: model.history)
        guard items.count == 13 else { return fail("fixture expects 13 rounds, got \(items.count)") }
        let chronologicalIDs = items.map(\.id)
        // 13 轮快照：12 个固定 UUID + 当前轮；当前轮永远排在最后（最新一屏最右）。
        let newestID = chronologicalIDs[12]
        guard let window = keyWindowForPreview() else { return fail("no key window") }
        let timestamp = ProcessInfo.processInfo.systemUptime
        func postMouse(_ type: NSEvent.EventType, at point: CGPoint, clickCount: Int = 0) -> Bool {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: timestamp, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: clickCount, pressure: clickCount > 0 ? 1 : 0) else { return false }
            NSApp.sendEvent(event)
            return true
        }
        /// 悬停进出：用窗口跟踪区表分发的 enter/exit 真实事件（trackingNumber 命中
        /// 画布跟踪区，与系统鼠标进入/退出同一派发路径；合成 mouseMoved 不被
        /// NSWindow 派发给跟踪区，AppKit 限制，故悬停断言以 enter/exit 为准）。
        func postEnterExit(_ type: NSEvent.EventType, at point: CGPoint,
                           in canvas: QuotaCycleChartCanvas) -> Bool {
            // 画布设置 toolTip 后 AppKit 会附加一条 NSToolTipManager 跟踪区，
            // 必须选画布自己的跟踪区（owner === canvas），否则合成事件会派发给 tooltip 管理器。
            guard let area = canvas.trackingAreas.first(where: { $0.owner === canvas }),
                  let event = NSEvent.enterExitEvent(with: type, location: point, modifierFlags: [],
                      timestamp: timestamp, windowNumber: window.windowNumber, context: nil,
                      eventNumber: 0, trackingNumber: area.hash,
                      userData: nil) else { return false }
            NSApp.sendEvent(event)
            return true
        }
        func postKey(_ keyCode: UInt16, _ character: String) -> Bool {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: timestamp, windowNumber: window.windowNumber, context: nil,
                characters: character, charactersIgnoringModifiers: character,
                isARepeat: false, keyCode: keyCode) else { return false }
            NSApp.sendEvent(event)
            return true
        }
        func slotCenter(_ section: QuotaCycleHistorySectionView, _ index: Int) -> CGPoint? {
            guard let canvas = canvas(section),
                  canvas.groupFramesForTest.indices.contains(index) else { return nil }
            let slot = canvas.groupFramesForTest[index].slot
            return canvas.convert(CGPoint(x: slot.midX, y: slot.midY), to: nil)
        }
        func runLoopUntil(_ what: String, _ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(3)
            while !condition() {
                if Date() >= deadline { return fail("timeout waiting for \(what)") }
                _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
            return true
        }

        // 命令行假数据窗口激活是异步的，等首击能交给画布再分发合成鼠标事件。
        guard runLoopUntil("active history window", { window.isKeyWindow }) else { return false }
        // A. 初始态：默认最新页、默认选中当前轮；VoiceOver 详情齐全。
        guard let initial = section(), let initialCanvas = canvas(initial) else { return fail("section missing") }
        guard initialCanvas.items.count == QuotaCyclePresentation.pageSize else {
            return fail("newest page must show 6 groups, got \(initialCanvas.items.count)")
        }
        guard hasLabel("最近 6 个", in: initial) else { return fail("initial page label") }
        // 初始固定选择为 nil：「默认选中最新轮」是显示层语义（悬停/点击后才落稳定 ID）。
        guard quotaBrowser.olderPage == 0, quotaBrowser.windowSize == 12,
              quotaBrowser.selectedCycleID == nil else {
            return fail("initial browser state: page=\(quotaBrowser.olderPage) "
                + "window=\(quotaBrowser.windowSize) selected=\(String(describing: quotaBrowser.selectedCycleID))")
        }
        guard initial.displayedItem?.id == newestID else { return fail("default selection must be current cycle") }
        guard let canvasValue = initialCanvas.accessibilityValue() as? String,
              canvasValue.contains("最后观测时间"), canvasValue.contains("已用") else {
            return fail("canvas VoiceOver value incomplete: \(String(describing: initialCanvas.accessibilityValue()))")
        }
        func showsCycleDetails(_ item: QuotaCycleItem) -> Bool {
            if continuousDetails { return initial.showsInlineDetailsForPreview(item) }
            return initial.statusTextForPreview == item.detailTitle
                && initialCanvas.toolTipForPreview?.contains(item.detailTitle) == true
                && initialCanvas.toolTipForPreview?.contains(item.detailValue) == true
        }
        guard showsCycleDetails(items[12]) else {
            return fail("status line does not match the default current cycle")
        }

        // B. 整列悬停临时联动：固定选择不动，详情跟随悬停项，移出后恢复。
        // 新视觉约束：无图内浮层子视图、无整幅焦点外框。
        guard initialCanvas.canvasSubviewCountForPreview == 0 else {
            return fail("chart must not render any in-canvas overlay view")
        }
        guard initialCanvas.focusRingTypeForPreview == .none else {
            return fail("chart must not draw a full-canvas focus ring")
        }
        // 小屏或长明细上，前一组折叠/滚动测试可能让图表留在可见区外。
        // 先像用户一样滚到图表，再换算窗口坐标并走原生事件派发。
        initialCanvas.scrollToVisible(initialCanvas.bounds)
        guard let hoverPoint = slotCenter(initial, 0) else { return fail("slot 0 frame") }
        guard postEnterExit(.mouseEntered, at: hoverPoint, in: initialCanvas) else {
            return fail("post hover enter event")
        }
        guard initial.displayedItem?.id == chronologicalIDs[7] else {
            return fail("hover column 0 must temporarily show item 7, got \(String(describing: initial.displayedItem?.id))")
        }
        guard quotaBrowser.selectedCycleID == nil else { return fail("hover must not pin a selection") }
        guard showsCycleDetails(items[7]) else {
            return fail("hover must link the details and status line to the hovered cycle")
        }
        // 移出点放在画布正下方（状态行区域），确保离开画布跟踪区触发 mouseExited
        let exitPoint = initialCanvas.convert(
            CGPoint(x: initialCanvas.bounds.midX, y: -8), to: nil)
        guard postEnterExit(.mouseExited, at: exitPoint, in: initialCanvas) else {
            return fail("post hover exit event")
        }
        guard initial.displayedItem?.id == newestID,
              initialCanvas.hoveredID == nil,
              showsCycleDetails(items[12]) else {
            return fail("mouse exit must restore the default display and details")
        }

        // C. 点击固定：真实 mouseDown 落在第 4 列（本屏第 4 个 = 全量下标 10）。
        guard let clickPoint = slotCenter(initial, 3) else { return fail("slot 3 frame") }
        guard initialCanvas.visibleRect.contains(initialCanvas.convert(clickPoint, from: nil)) else {
            return fail("slot 3 outside visible chart after scrolling: \(initialCanvas.visibleRect)")
        }
        guard let root = window.contentView,
              root.hitTest(root.superview?.convert(clickPoint, from: nil) ?? clickPoint) === initialCanvas else {
            return fail("monthly chart does not own the visible slot")
        }
        guard postMouse(.leftMouseDown, at: clickPoint, clickCount: 1),
              postMouse(.leftMouseUp, at: clickPoint, clickCount: 1) else { return fail("post click events") }
        guard quotaBrowser.selectedCycleID == chronologicalIDs[10] else {
            return fail("click must pin item 10, got \(String(describing: quotaBrowser.selectedCycleID))")
        }
        guard initialCanvas.hoveredID == nil, showsCycleDetails(items[10]) else {
            return fail("click must pin details to the clicked cycle without leaving a hover")
        }
        guard window.firstResponder === initialCanvas else { return fail("click must focus canvas for arrow keys") }
        // 焦点进出回归：画布可成为第一响应者，主动退出后焦点真正离开
        // （resignFirstResponder 误调 becomeFirstResponder 时焦点会卡住），
        // 焦点不在画布时方向键不得改变选择。
        window.makeFirstResponder(nil)
        guard window.firstResponder !== initialCanvas else { return fail("canvas must release first responder") }
        guard postKey(124, "\u{2192}") else { return fail("post unfocused arrow") }
        guard quotaBrowser.selectedCycleID == chronologicalIDs[10] else {
            return fail("arrow without canvas focus must not move the selection")
        }
        guard window.makeFirstResponder(initialCanvas) else { return fail("canvas must re-accept focus") }
        guard postEnterExit(.mouseExited, at: exitPoint, in: initialCanvas) else {
            return fail("post exit after click")
        }
        guard initial.displayedItem?.id == chronologicalIDs[10] else {
            return fail("mouse exit after click must keep pinned display")
        }
        // 直接移出不会触发 onHover(nil)。再经过第二列移出，防止视图回读建卡时的旧固定项。
        guard let other = slotCenter(initial, 1),
              postEnterExit(.mouseEntered, at: other, in: initialCanvas),
              initial.displayedItem?.id == chronologicalIDs[8],
              postEnterExit(.mouseExited, at: exitPoint, in: initialCanvas),
              quotaBrowser.selectedCycleID == chronologicalIDs[10],
              initialCanvas.effectiveID == chronologicalIDs[10],
              showsCycleDetails(items[10]),
              initialCanvas.accessibilityValue() as? String == items[10].accessibilityText else {
            return fail("hovering another column must not reset the pinned cycle")
        }

        if continuousDetails {
            // 下标 10 是换窗记录，只能查看。下标 9 自然结束，可与下标 7 比较。
            guard !items[10].comparable, cycleBaselineID == nil else { return fail("window change was pinned") }
            guard let natural = slotCenter(initial, 2),
                  postMouse(.leftMouseDown, at: natural, clickCount: 1),
                  postMouse(.leftMouseUp, at: natural, clickCount: 1),
                  cycleBaselineID == items[9].id, initial.comparisonForPreview.contains("已固定") else {
                return fail("pin natural cycle: \(initial.comparisonForPreview)")
            }
            guard postEnterExit(.mouseEntered, at: other, in: initialCanvas),
                  initial.comparisonForPreview.contains("记录不完整"),
                  postEnterExit(.mouseExited, at: exitPoint, in: initialCanvas) else {
                return fail("incomplete cycle: \(initial.comparisonForPreview)")
            }
            guard postEnterExit(.mouseEntered, at: hoverPoint, in: initialCanvas),
                  initial.comparisonForPreview.contains("少 56.0 个百分点"),
                  postEnterExit(.mouseExited, at: exitPoint, in: initialCanvas) else {
                return fail("compare natural cycles: \(initial.comparisonForPreview)")
            }
            guard postKey(53, "\u{1b}"), cycleBaselineID == nil, isOpen else { return fail("Esc comparison") }
            guard postKey(49, " "), cycleBaselineID == items[9].id else { return fail("space comparison") }
            guard postKey(124, "\u{2192}"), quotaBrowser.selectedCycleID == chronologicalIDs[10] else {
                return fail("arrow after comparison")
            }
        }
        // D. 方向键逐组并跨页：10 → 7 同页，再一格跨到上一页（第 2/2 页，选中该屏最右）。
        for (step, expectedID) in [(0, chronologicalIDs[9]), (1, chronologicalIDs[8]), (2, chronologicalIDs[7])] {
            _ = step
            guard postKey(123, "\u{2190}") else { return fail("post left arrow \(step)") }
            guard quotaBrowser.selectedCycleID == expectedID else { return fail("arrow step \(step) selection") }
        }
        guard postKey(123, "\u{2190}") else { return fail("post crossing arrow") }
        guard quotaBrowser.olderPage == 1, quotaBrowser.selectedCycleID == chronologicalIDs[6] else {
            return fail("left arrow must cross to the older page keeping adjacency")
        }
        guard let paged = section(), hasLabel("第 2/2 页", in: paged) else { return fail("page 2 label") }
        guard paged.displayedItem?.id == chronologicalIDs[6],
              !continuousDetails || paged.showsInlineDetailsForPreview(items[6]),
              paged.statusTextForPreview == items[6].detailTitle else {
            return fail("page 2 selection display")
        }
        guard postKey(124, "\u{2192}") else { return fail("post right arrow") }
        guard quotaBrowser.olderPage == 0, quotaBrowser.selectedCycleID == chronologicalIDs[7] else {
            return fail("right arrow must cross back to the newest page")
        }
        guard window.firstResponder === canvas(section()!) else { return fail("focus lost after stepping") }

        // E. 最旧已载页再向左：窗口按 12 扩展，直达全部 13 轮的最旧一条（第 3/3 页）。
        for expectedID in [chronologicalIDs[6], chronologicalIDs[5], chronologicalIDs[4],
                           chronologicalIDs[3], chronologicalIDs[2], chronologicalIDs[1]] {
            guard postKey(123, "\u{2190}") else { return fail("post boundary arrow") }
            guard quotaBrowser.selectedCycleID == expectedID else { return fail("boundary step to \(expectedID)") }
        }
        guard postKey(123, "\u{2190}") else { return fail("post extending arrow") }
        guard quotaBrowser.windowSize == 24, quotaBrowser.olderPage == 2,
              quotaBrowser.selectedCycleID == chronologicalIDs[0] else {
            return fail("left at the oldest loaded item must extend the window by 12 "
                + "(window=\(quotaBrowser.windowSize) page=\(quotaBrowser.olderPage) "
                + "selected=\(String(describing: quotaBrowser.selectedCycleID)))")
        }
        guard let extended = section(), hasLabel("第 3/3 页", in: extended) else { return fail("page 3 label") }
        guard extended.displayedItem?.id == chronologicalIDs[0] else { return fail("oldest item display") }
        if continuousDetails {
            guard cycleBaselineID == items[9].id, extended.comparisonForPreview.contains("持平") else {
                return fail("comparison baseline lost across pages")
            }
        }
        // 最早一轮再向左钳住不动。
        guard postKey(123, "\u{2190}") else { return fail("post clamp arrow") }
        guard quotaBrowser.selectedCycleID == chronologicalIDs[0] else { return fail("oldest clamp") }

        // F. 翻页按钮 performClick：±页 + 翻页后选中本屏最右。
        func pagerButton(_ title: String, in section: QuotaCycleHistorySectionView) -> NSButton? {
            descendants(section).compactMap { $0 as? NSButton }
                .first { $0.accessibilityLabel() == title }
        }
        func freshPager(_ title: String) -> NSButton? {
            guard let current = section() else { return nil }
            return pagerButton(title, in: current)
        }
        guard freshPager("更新 6 个周期") != nil,
              freshPager("更早 6 个周期") != nil else { return fail("pager buttons") }
        freshPager("更新 6 个周期")?.performClick(nil)
        guard quotaBrowser.olderPage == 1, quotaBrowser.selectedCycleID == chronologicalIDs[6] else {
            return fail("pager forward must land on the newer page's last item")
        }
        freshPager("更早 6 个周期")?.performClick(nil)
        guard quotaBrowser.olderPage == 2, quotaBrowser.selectedCycleID == chronologicalIDs[0] else {
            return fail("pager back must land on the older page's last item")
        }
        freshPager("更新 6 个周期")?.performClick(nil)
        guard quotaBrowser.olderPage == 1, quotaBrowser.selectedCycleID == chronologicalIDs[6],
              freshPager("更新 6 个周期")?.isEnabled == true else {
            return fail("pager back/forward round trip")
        }

        // G. 「更早记录」：重置后回到两页窗口，最旧页出现入口；点击每次扩展 12。
        resetQuotaHistoryBrowsing()
        guard quotaBrowser.olderPage == 0, quotaBrowser.selectedCycleID == nil, cycleBaselineID == nil,
              quotaBrowser.windowSize == 12 else { return fail("scope reset state") }
        guard let resetSection = section(), hasLabel("最近 6 个", in: resetSection),
              resetSection.displayedItem?.id == newestID else { return fail("reset view state") }
        guard let resetBack = pagerButton("更早 6 个周期", in: resetSection) else { return fail("reset pager") }
        resetBack.performClick(nil)
        guard quotaBrowser.olderPage == 1 else { return fail("reset back to page 2") }
        guard let windowedSection = section(),
              let earlier = descendants(windowedSection).compactMap({ $0 as? NSButton })
                  .first(where: { $0.accessibilityLabel() == "更早记录：再载入 12 个周期" }),
              !earlier.isHidden else { return fail("earlier-record entry must show on the oldest loaded page") }
        guard pagerButton("更早 6 个周期", in: windowedSection)?.isEnabled == false else {
            return fail("back must be disabled at the window edge")
        }
        earlier.performClick(nil)
        guard quotaBrowser.windowSize == 24, quotaBrowser.olderPage == 1 else {
            return fail("earlier-record click must extend the window by 12 in place")
        }
        guard let grownSection = section(), hasLabel("第 2/3 页", in: grownSection) else {
            return fail("grown window page label")
        }
        pagerButton("更早 6 个周期", in: grownSection)?.performClick(nil)
        guard quotaBrowser.olderPage == 2, quotaBrowser.selectedCycleID == chronologicalIDs[0] else {
            return fail("paging into the newly loaded records")
        }

        // H. 刷新保持：同一模型再次 update()（异步重建），页位置与固定选择不动。
        let retainedPage = quotaBrowser.olderPage
        let retainedSelection = quotaBrowser.selectedCycleID
        update(model: model)
        guard runLoopUntil("refresh rebuild", { section() != nil
            && section()!.viewState.pageOffset == retainedPage }) else { return false }
        guard let refreshed = section() else { return fail("refreshed section") }
        guard refreshed.displayedItem?.id == retainedSelection else { return fail("refresh must keep selection") }
        guard refreshed.displayedItem?.id == chronologicalIDs[0],
              hasLabel("第 3/3 页", in: refreshed) else { return fail("refresh must keep the page anchor") }

        // I. 折叠重开保留本进程状态。
        toggleHistory()
        guard !historyExpanded, let collapsed = section(), canvas(collapsed) == nil,
              let summary = items.last?.currentSummary, hasLabel(summary, in: collapsed) else {
            return fail("collapse must hide the chart and summarize the latest cycle")
        }
        toggleHistory()
        guard historyExpanded, let reopened = section(),
              reopened.displayedItem?.id == chronologicalIDs[0],
              hasLabel("第 3/3 页", in: reopened) else { return fail("reopen must retain browsing state") }

        // J. 凭据作用域切换重置：生产由 syncHistoryScope 走同一路径。
        resetQuotaHistoryBrowsing()
        guard quotaBrowser.selectedCycleID == nil, quotaBrowser.olderPage == 0,
              quotaBrowser.windowSize == 12 else { return fail("scope-switch reset") }
        guard let scopeSection = section(), hasLabel("最近 6 个", in: scopeSection),
              scopeSection.displayedItem?.id == newestID else { return fail("scope-switch view reset") }

        // K. 边界钳住：默认选择（nil）在最右继续向右不落地；退一步即固定到相邻轮，
        // 再前进回到当前轮后真正钳住。Esc 关闭与外点关闭回归由通用交互测试覆盖。
        guard let finalCanvas = canvas(scopeSection) else { return fail("final canvas") }
        window.makeFirstResponder(finalCanvas)
        for _ in 0..<3 {
            guard postKey(124, "\u{2192}") else { return fail("post clamp right arrow") }
        }
        guard quotaBrowser.selectedCycleID == nil,
              scopeSection.displayedItem?.id == newestID else { return fail("newest clamp from default") }
        guard postKey(123, "\u{2190}") else { return fail("post step-left from default") }
        guard quotaBrowser.selectedCycleID == chronologicalIDs[11] else {
            return fail("first left step from default must pin the previous cycle")
        }
        guard postKey(124, "\u{2192}") else { return fail("post step-right back") }
        guard quotaBrowser.selectedCycleID == newestID else { return fail("step back to current") }
        for _ in 0..<2 {
            guard postKey(124, "\u{2192}") else { return fail("post pinned clamp arrow") }
        }
        guard quotaBrowser.selectedCycleID == newestID else { return fail("pinned newest clamp") }
        if continuousDetails {
            // 在悬停列开始操作，不能退回之前固定的第六列。跨页后也检查辅助读数。
            func at(_ index: Int) -> Bool {
                guard let view = section(), let chart = canvas(view) else { return false }
                return chart.effectiveID == items[index].id && view.viewState.pinnedID == items[index].id
                    && quotaBrowser.selectedCycleID == items[index].id && view.showsInlineDetailsForPreview(items[index])
                    && window.firstResponder === chart
            }
            guard let view = section(), let chart = canvas(view), let first = slotCenter(view, 0),
                  postEnterExit(.mouseEntered, at: first, in: chart),
                  postKey(49, " "), at(7), cycleBaselineID == items[7].id,
                  postKey(124, "\u{2192}"), at(8),
                  let current = section(), let hovered = canvas(current), let point = slotCenter(current, 0),
                  postEnterExit(.mouseEntered, at: point, in: hovered), postKey(36, "\r"), at(7),
                  cycleBaselineID == nil, hovered.accessibilityPerformPress(), cycleBaselineID == items[7].id,
                  hovered.accessibilityPerformDecrement(), at(6), quotaBrowser.olderPage == 1,
                  let older = section(), let olderChart = canvas(older), olderChart.accessibilityPerformIncrement(),
                  at(7), quotaBrowser.olderPage == 0, postKey(53, "\u{1b}"), cycleBaselineID == nil
            else { return fail("hover, Space, Return, AX and paging must share one selection") }
            resetQuotaHistoryBrowsing()
            guard let latest = section(), let active = canvas(latest), window.makeFirstResponder(active),
                  postKey(49, " "), cycleBaselineID == newestID else { return fail("pin current cycle") }

            // 通过真实 Code 读数匹配函数构造两种到达顺序，确保中间态确实经过一次异步布局。
            let now = Date()
            guard let reset = model.history.current?.expectedResetAt else { return fail("fixture reset") }
            for quotaFirst in [true, false] {
                for settled in [false, true] {
                    var sample = model
                    let usage = quotaFirst || settled ? 0.43 : 0.42
                    sample.history.current?.lastObservedAt = now
                    sample.history.current?.lastObservedUsedPercent = !quotaFirst || settled ? 43 : 42
                    sample.quotas[sample.quotas.count - 1].remainingRatio = 1 - usage
                    var live = UsageData()
                    live.applyCodeUsage(UsageData(monthUsed: usage, monthReset: reset), at: now)
                    sample.historyLastRecordOnly = !live.matchesMonthlyRecord(sample.history.current, freshSince: now)
                    update(model: sample)
                    guard sample.historyLastRecordOnly != settled, runLoopUntil("monthly observation", {
                        self.renderedModel == sample
                    }), let updated = section(), let selected = canvas(updated),
                    cycleBaselineID == newestID, selected.baseline?.id == newestID,
                    selected.baseline?.comparable == settled,
                    updated.comparisonForPreview.contains(settled ? "已固定" : "已暂停"),
                    selected.accessibilityHelp()?.contains(updated.comparisonForPreview) == true,
                    !settled || selected.baseline?.usedPercent == 43 else { return fail("lost current baseline") }
                }
                update(model: model)
                guard runLoopUntil("restore monthly observation", { self.renderedModel == model }) else { return false }
            }
            var invalid = model
            guard var closed = invalid.history.current else { return fail("current cycle") }
            closed.end = .gap
            invalid.history.closed.append(closed)
            invalid.history.current = nil
            update(model: invalid)
            guard runLoopUntil("permanent gap", { self.renderedModel == invalid }), cycleBaselineID == nil
            else { return fail("permanently invalid baseline retained") }
            update(model: model)
            guard runLoopUntil("restore monthly fixture", { self.renderedModel == model }) else { return false }
        }
        // 跨过重置点后尚无新观测，历史快照不变也要刷新状态行、当前标识和提示。
        var expired = model
        expired.historyResetElapsed = true
        update(model: expired)
        guard runLoopUntil("history reset pending", {
            guard let view = section(), let chart = canvas(view), let item = view.displayedItem else { return false }
            return item.id == newestID && !item.isCurrent
                && view.statusTextForPreview?.contains(QuotaOverview.awaitingReset) == true
                && (continuousDetails
                    ? item.detailValue.contains("当时剩余") && view.showsInlineDetailsForPreview(item)
                    : chart.toolTipForPreview?.contains("当时剩余") == true)
                && !hasLabel("● 当前", in: view)
        }) else { return false }
        update(model: model)
        guard runLoopUntil("history reset restored", {
            guard let view = section() else { return false }
            return view.displayedItem?.isCurrent == true && hasLabel("● 当前", in: view)
        }) else { return false }
        if continuousDetails, !model.hasRefreshFailure, model.quotas.count == 2 {
            return verifyFusionUpdatesForPreview(model) { fixture in
                self.update(model: fixture)
                return runLoopUntil("fusion update") { self.renderedModel == fixture }
            }
        }
        return true
    }

    /// 逐一点击三个周期行，核对明细数量、列坐标、焦点和刷新后的展开状态。
    func verifyTokenBucketInteractionsForPreview() -> Bool {
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        func rows(_ action: Selector) -> [TokenBucketRow] {
            descendants(stack).compactMap { $0 as? TokenBucketRow }
                .filter { $0.action == action }.sorted { $0.tag < $1.tag }
        }
        func details() -> [TokenDetailRow] {
            descendants(stack).compactMap { $0 as? TokenDetailRow }.filter { $0.isModelDetail }
        }
        func detailCount() -> Int { details().count }
        func numericColumnsAligned() -> Bool {
            contentController.view.layoutSubtreeIfNeeded()
            stack.layoutSubtreeIfNeeded()
            let summary = rows(#selector(toggleUsageBucket(_:)))[0].cells
            guard let detail = details().first else { return false }
            let modelName = detail.columnLabels[0]
            guard usesMoon ? (modelName.toolTip == nil && modelName.allowsExpansionToolTips)
                : modelName.toolTip == modelName.stringValue else { return false }
            for index in 1..<4 {
                let summaryLabel = summary.columnLabels[index]
                let detailLabel = detail.columnLabels[index]
                let summaryFrame = summaryLabel.convert(summaryLabel.bounds, to: stack)
                let detailFrame = detailLabel.convert(detailLabel.bounds, to: stack)
                guard abs(summaryFrame.minX - detailFrame.minX) < 0.5,
                      abs(summaryFrame.width - detailFrame.width) < 0.5 else { return false }
            }
            return true
        }
        guard let window = keyWindowForPreview(), rows(#selector(toggleUsageBucket(_:))).count == 3,
              rows(#selector(toggleUsageBucket(_:))).allSatisfy({ $0.verifyHoverForPreview() }),
              detailCount() == 0 else { return false }
        for (index, expected) in [(0, 2), (1, 4), (2, 6)] {
            let row = rows(#selector(toggleUsageBucket(_:)))[index]
            guard window.makeFirstResponder(row) else { return false }
            row.performClick(nil)
            guard detailCount() == expected,
                  window.firstResponder === rows(#selector(toggleUsageBucket(_:)))[index] else { return false }
            if index == 0, !numericColumnsAligned() { return false }
        }
        window.makeFirstResponder(nil)
        rows(#selector(toggleUsageBucket(_:)))[1].performClick(nil)
        guard detailCount() == 4, let model = model else { return false }
        update(model: model)
        return expandedUsageBuckets == [0, 2] && detailCount() == 4
    }

    // Runs against one real popover after AppKit has settled the initial presentation.
    func runPopoverResizeTest(outputDirectory: String) {
        func fail(_ message: String) { fputs("KimiUsage popover test: FAIL: \(message)\n", stderr); exit(1) }
        let measureMoon = showingMoonSummary
        func row() -> NSButton? {
            func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { all($0) } }
            if measureMoon {
                return all(footerContainer).first { $0.identifier?.rawValue == "PanelRole.footer.details" } as? NSButton
            }
            return all(stack).compactMap { $0 as? TokenBucketRow }
                .first { $0.action == #selector(toggleUsageBucket(_:)) && $0.tag == 0 }
        }
        if !measureMoon { toggleBrief() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard self.isOpen, let window = self.contentController.view.window,
                  let button = self.anchorButton, let buttonWindow = button.window,
                  let document = self.scrollView.documentView, let first = row() else { return fail("initial state") }
            let initial = window.frame
            let controller = self.popover.contentViewController
            let anchor = self.resizePreviewAnchor?.frame ?? buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
            func stable(_ frame: NSRect) -> Bool {
                self.isOpen && self.contentController.view.window === window &&
                    self.popover.contentViewController === controller && self.scrollView.documentView === document &&
                    abs(frame.maxY - initial.maxY) < 2 &&
                    (window.screen?.frame.contains(frame) ?? true)
            }
            guard self.savePreviewImage(to: outputDirectory + "/before.png") else { return fail("before screenshot") }
            first.performClick(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let expanded = window.frame
                guard stable(expanded), expanded.height > initial.height + 1 else {
                    return fail("expand \(initial) -> \(expanded); shown=\(self.isOpen) sameWindow=\(self.contentController.view.window === window) sameController=\(self.popover.contentViewController === controller) sameDocument=\(self.scrollView.documentView === document) screen=\(String(describing: window.screen?.frame))")
                }
                guard self.savePreviewImage(to: outputDirectory + "/expanded.png"), let next = row() else { return fail("expanded screenshot or row") }
                next.performClick(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    let collapsed = window.frame
                    guard stable(collapsed), collapsed.height < expanded.height - 1 else {
                        return fail("collapse \(expanded) -> \(collapsed); shown=\(self.isOpen) sameWindow=\(self.contentController.view.window === window) sameController=\(self.popover.contentViewController === controller) sameDocument=\(self.scrollView.documentView === document) screen=\(String(describing: window.screen?.frame))")
                    }
                    guard self.savePreviewImage(to: outputDirectory + "/collapsed.png") else { return fail("collapsed screenshot") }
                    print("KimiUsage popover test: PASS heights=\(initial.height),\(expanded.height),\(collapsed.height) maxY=\(initial.maxY),\(expanded.maxY),\(collapsed.maxY) anchor=\(anchor)")
                    exit(0)
                }
            }
        }
    }

    /// 视觉回归专用：真实滚动到底部并确认 clip view 位置发生变化。
    func scrollToEndForPreview() -> Bool {
        contentController.view.layoutSubtreeIfNeeded()
        scrollView.layoutSubtreeIfNeeded()
        stack.layoutSubtreeIfNeeded()
        guard let document = scrollView.documentView else { return false }
        let clip = scrollView.contentView
        let maxY = max(0, document.frame.height - clip.bounds.height)
        guard maxY > 0 else { return false }
        let targetY = -maxY
        clip.scroll(to: NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(clip)
        return abs(clip.bounds.origin.y - targetY) < 1
    }

    /// 键盘预览直接使用 Popover 窗口，不依赖 accessory CLI 是否已产生全局 keyWindow。
    func keyWindowForPreview() -> NSWindow? {
        guard let window = contentController.view.window else { return nil }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        return window
    }

    /// 捕捉完整系统窗口，包括原生箭头和阴影。
    func savePreviewImage(to path: String) -> Bool {
        guard let window = contentController.view.window,
              let image = CGWindowListCreateImage(.null, .optionIncludingWindow,
                  CGWindowID(window.windowNumber), [.boundsIgnoreFraming, .bestResolution]) else { return false }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil
    }

    /// 预览专用：popover 窗口自身位图的不透明采样占比（0...1）。
    /// 偶发“窗口在屏但像素未合成”的时序 flake 下该值≈0，用作合成截图有效性守门。生产路径不调用。
    func windowInkCoverageForPreview() -> Double {
        guard let window = contentController.view.window,
              let image = CGWindowListCreateImage(.null, .optionIncludingWindow,
                  CGWindowID(window.windowNumber), [.boundsIgnoreFraming, .bestResolution]) else { return 0 }
        let rep = NSBitmapImageRep(cgImage: image)
        guard rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return 0 }
        let total = rep.pixelsWide * rep.pixelsHigh
        let step = max(1, total / 20_000)
        var opaque = 0, samples = 0
        for index in stride(from: 0, to: total, by: step) {
            let x = index % rep.pixelsWide
            let y = index / rep.pixelsWide
            samples += 1
            if let color = rep.colorAt(x: x, y: y), color.alphaComponent > 0.5 { opaque += 1 }
        }
        guard samples > 0 else { return 0 }
        return Double(opaque) / Double(samples)
    }

    /// 预览专用：屏幕合成截图——popover 区域内全部在屏窗口（含测试背板）按真实合成结果拍下；
    /// 用于毛玻璃/液态玻璃的透底验证。背板层级紧贴 popover 之下、高于全部普通窗口，
    /// 且完全覆盖截图区域，因此截图内容只含面板与背板，不会采到用户真实窗口。
    /// requireWindowInk：仅当 popover 窗口自身位图确有内容（墨水占比达阈）才认成功，
    /// 防止把“只有背板没有面板”的空帧当 PASS。生产路径不调用。
    func savePreviewCompositeImage(to path: String, requireWindowInk: Bool = true) -> Bool {
        guard let window = contentController.view.window else { return false }
        if requireWindowInk {
            let coverage = windowInkCoverageForPreview()
            guard coverage >= 0.2 else { return false }
        }
        // Cocoa 全局屏幕坐标（主屏左下原点）→ CG 全局坐标（主屏左上原点）：必须用主屏高度换算，
        // 用窗口所在屏高度在多屏（尤其副屏在上/竖屏）场景会算错区域。
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        var frame = window.frame
        frame.origin.y = primaryHeight - frame.maxY
        let cgFrame = NSRectToCGRect(frame)
        guard let image = CGWindowListCreateImage(cgFrame,
                [.optionOnScreenOnly], kCGNullWindowID, [.boundsIgnoreFraming, .bestResolution]) else { return false }
        let rep = NSBitmapImageRep(cgImage: image)
        // 尺寸守门：宽高比必须与 popover 窗口一致，防止坐标换算错误时静默截到别的屏幕内容。
        guard frame.width > 0, frame.height > 0, rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return false }
        let expectedRatio = frame.width / frame.height
        let actualRatio = CGFloat(rep.pixelsWide) / CGFloat(rep.pixelsHigh)
        guard abs(expectedRatio - actualRatio) / expectedRatio < 0.05 else { return false }
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil
    }

    func toggle(anchoredTo button: NSStatusBarButton) {
        if isOpen { close() } else { show(anchoredTo: button) }
    }

    /// 打开面板（internal：宿主 AppDelegate 悬停打开路径 openPanel(byHover:) 直调同一条全路径）。
    func show(anchoredTo button: NSStatusBarButton) {
        guard let buttonWindow = button.window else { return }
        anchorButton = button
        if needsRebuild || renderedModel?.accountLine != model.map(presentation)?.accountLine { rebuildContent(); needsRebuild = false }
        layoutPanel(buttonWindow: buttonWindow)
        applyBackgroundStyle()
        // 命令行预览的状态图标可能被系统收纳到屏幕外，AppKit 会把弹窗放到左下角。
        // 仅尺寸测试在这种情况下给同一个 Popover 提供可见的临时顶边锚点。
        var anchor: NSView = button
        if previewSuppressesPersistence, CommandLine.arguments.contains(where: { $0.hasPrefix("--visual-preview-popover-test=") }),
           let screen = buttonWindow.screen ?? NSScreen.main {
            let frame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
            if frame.midY < screen.visibleFrame.maxY - 8 || !screen.frame.intersects(frame) {
                let rect = NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY - 22, width: 44, height: 22)
                let host = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
                host.isOpaque = false
                host.backgroundColor = .clear
                host.ignoresMouseEvents = true
                host.orderFrontRegardless()
                resizePreviewAnchor = host
                anchor = host.contentView ?? button
                print("KimiUsage resize preview: offscreen status item \(frame); using test anchor \(rect)")
            }
        }
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        // 深色 chrome 需在 show 之后显式赋外观；生产路径 previewAppearance 为 nil，行为不变。
        popover.appearance = previewAppearance
        // 弹出时不把初始第一响应者落在首个可聚焦控件上：焦点强调会让该控件染上品牌蓝。
        // Tab / Full Keyboard Access 导航不依赖初始第一响应者，键盘可达性不受影响。
        contentController.view.window?.makeFirstResponder(nil)
        contentController.view.window?.recalculateKeyViewLoop()
        if isOpen { installMonitors() }
        if presentedByHover {
            // 悬停预览尊重卡片排序/显隐，但从剩余额度卡开始，不覆盖主动阅读锚点。
            let offset = renderedCards[.quota].map {
                KimiPanelReadingPosition.top(of: $0, in: stack) - 8
            } ?? 0
            scroll(to: -max(0, offset))
        } else {
            restore(savedPosition)
        }
    }

    /// hover 面板第一次主动点击后固定，并恢复真实账号行。延迟到当前按钮/菜单事件结束再换展示副本。
    func pinPreview(restoreReading: Bool = false) {
        guard presentedByHover else { return }
        let resumeDetails = showingMoonSummary && moonDetails && restoreReading
        if showingMoonSummary && !restoreReading { moonDetails = false }
        presentedByHover = false
        let id = presentationID
        DispatchQueue.main.async { [weak self] in
            guard let self, self.presentationID == id, self.isOpen, !self.presentedByHover,
                  let model = self.model else { return }
            defer { PanelMotion.appear(self.headerContainer, from: 0.62) }
            if resumeDetails && self.usesMoon {
                self.refreshPanelLayout()
                self.restore(self.savedPosition)
                return
            }
            let visible = self.presentation(model)
            self.installChrome(model: visible)
            self.renderedModel?.accountLine = visible.accountLine
            if restoreReading { self.restore(self.savedPosition) }
        }
    }

    private func layoutPanel(buttonWindow: NSWindow) {
        guard let screen = buttonWindow.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let desiredWidth = min(previewWidth ?? Self.maximumWidth, visible.width - 24)
        if desiredWidth != panelWidth {
            panelWidth = desiredWidth
            rebuildContent()
        }
        contentController.view.layoutSubtreeIfNeeded()
        stack.layoutSubtreeIfNeeded()
        let chromeHeight = headerContainer.fittingSize.height + footerContainer.fittingSize.height
        let fittingHeight = max(chromeHeight + stack.fittingSize.height, 240)
        // 大屏上默认六卡可能无需滚动；交互回归显式制造滚动区，不依赖当前显示器高度。
        let constrainedPreview = CommandLine.arguments.contains("--visual-preview-panel-test")
            || (CommandLine.arguments.contains("--visual-preview-test") && CommandLine.arguments.contains("--visual-preview-long"))
            || (CommandLine.arguments.contains("--visual-preview-notice-test") && CommandLine.arguments.contains("--visual-preview-scroll-end"))
        let maximumHeight = min(max(240, visible.height * 0.85), constrainedPreview ? 540 : .greatestFiniteMagnitude)
        let desiredSize = NSSize(width: panelWidth, height: min(fittingHeight, maximumHeight))
        contentController.preferredContentSize = desiredSize
        popover.contentSize = desiredSize
        contentController.view.layoutSubtreeIfNeeded()
        scrollView.layoutSubtreeIfNeeded()
        stack.layoutSubtreeIfNeeded()
    }

    private func installMonitors() {
        removeMonitors()
        let id = presentationID
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard self?.popover.behavior != .applicationDefined else { return }
            let location = NSEvent.mouseLocation
            DispatchQueue.main.async {
                guard let self, self.presentationID == id, self.activePanelMenu == nil else { return }
                if let button = self.anchorButton, let window = button.window,
                   window.convertToScreen(button.convert(button.bounds, to: nil)).contains(location) { return }
                self.close()
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self = self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    if NSApp.modalWindow != nil || self.activePanelMenu != nil { return event }
                    // Esc 只作用于眼前的界面，返回时保留主面板的比较基准。
                    if self.currentCardSettingsEditor?.cancelDragIfNeeded() == true { return nil }
                    if self.showingCardSettings { self.finishCardSettings(); return nil }
                    if self.updateConfirmation != nil { self.cancelUpdateConfirmation(); return nil }
                    if self.showingFailures && self.showingMainPage { self.toggleFailureDetails(); return nil }
                    let cycle = self.renderedCards[.history].flatMap {
                        self.allDescendants($0).compactMap { $0 as? QuotaCycleChartCanvas }.first
                    }
                    if self.contentController.view.window?.firstResponder === cycle,
                       cycle?.cancelComparison() == true { return nil }
                    if self.activeDailyChart?.cancelComparison() == true { return nil }
                    if cycle?.cancelComparison() == true { return nil }
                    if (self.renderedCards[.quota] as? MoonQuotaSection)?.cancelSelection() == true { return nil }
                    self.close()
                    return nil
                }
                return event
            }
            if event.window === self.contentController.view.window || event.window === self.anchorButton?.window {
                // 面板内点击即固定为常开（hover 呈现语义）；图标点击由宿主 togglePanel 分派
                if event.window === self.contentController.view.window {
                    self.pinPreview()
                    self.onPanelBodyClick?()
                }
                return event
            }
            self.close()
            return event
        }
    }

    // MARK: 背景样式菜单与应用

    private var selectedBackgroundStyle: PanelBackgroundStyle {
        previewBackgroundOverride ?? storedBackgroundStyle
    }

    // 旧系统的父菜单和面板使用兼容样式，子菜单仍勾选用户原来的选择。
    private var supportedBackgroundStyle: PanelBackgroundStyle {
        let style = selectedBackgroundStyle
        return style == .liquidGlass && !Self.isLiquidGlassSupported ? .classicMaterial : style
    }

    /// 统一背景应用入口：面板打开、样式切换、系统「降低透明度」通知都走这里；
    /// 只更新面板和卡片的材质层，不重建内容、不改写已保存偏好。
    func applyBackgroundStyle() {
        let reduceTransparency = previewReduceTransparencyOverride
            ?? NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        // 降低透明度只影响渲染，不改变菜单和偏好。
        let style: PanelBackgroundStyle = reduceTransparency ? .solid : supportedBackgroundStyle
        let contrast = previewIncreaseContrastOverride ?? NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let previous = material
        material = KimiPanelMaterial(style: style, increasedContrast: contrast)
        headerContainer.contrast = contrast
        for case let row as UpdateProgressRowView in stack.arrangedSubviews { row.updateMotionPreference() }
        if PanelMotion.reduced || contrast || reduceTransparency { PanelMotion.stop(in: contentController.view) }
        veil.apply(material, moon: usesMoon)
        for case let card as PanelCardView in stack.arrangedSubviews { card.surface.apply(material) }
        (renderedCards[.quota] as? MoonQuotaSection)?.applyContrast(contrast)
        switch style {
        case .solid:
            solid.isHidden = false
            effect.isHidden = true
        case .classicMaterial:
            solid.isHidden = true
            effect.isHidden = false
        case .liquidGlass:
            // macOS 26+：保留原生 Popover、低浓度遮罩和逐卡玻璃。
            solid.isHidden = true
            effect.isHidden = true
        }
        if isOpen, previous.style != style, !reduceTransparency, !contrast {
            PanelMotion.appear(style == .solid ? solid : veil, from: 0.55)
        }
    }

    /// 构建背景样式菜单（顺序固定：纯色/液态玻璃/经典毛玻璃，当前项打勾）。
    /// 离线测试直接断言本返回值，不弹出真实 NSMenu。
    func makeBackgroundStyleMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let active = selectedBackgroundStyle
        for style in PanelBackgroundStyle.allCases {
            let legacy = style == .liquidGlass && !Self.isLiquidGlassSupported
            let item = NSMenuItem(title: legacy ? "液态玻璃（需 macOS 26+）" : style.menuTitle,
                                  action: #selector(selectBackgroundStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            item.state = style == active ? .on : .off
            if legacy {
                item.isEnabled = false
                if !usesMoon { item.toolTip = "需 macOS 26+" }
            }
            menu.addItem(item)
        }
        return menu
    }

    private func makeDesignMenu() -> NSMenu {
        let choices = NSMenu()
        for choice in KimiPanelDesign.allCases {
            let option = NSMenuItem(title: choice.title, action: #selector(selectDesign(_:)), keyEquivalent: "")
            option.target = self
            option.representedObject = choice.rawValue
            option.state = choice == design ? .on : .off
            choices.addItem(option)
        }
        return choices
    }

    @objc private func selectDesign(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let next = KimiPanelDesign(rawValue: raw),
              next != design, showingMainPage else { return }
        if !usesMoon { classicPosition = readingPosition() }
        design = next
        if persistenceEnabled { UserDefaults.standard.set(next.rawValue, forKey: KimiPanelDesign.key) }
        moonDetails = false
        savedPosition = usesMoon ? nil : classicPosition
        refreshPanelLayout()
        applyBackgroundStyle()
        restore(savedPosition)
        animateContentChange()
        contentController.view.window?.recalculateKeyViewLoop()
    }

    @objc fileprivate func toggleMoonDetails() {
        guard canToggleMoonDetails else { return }
        pinPreview()
        if moonDetails { moonDetailPosition = readingPosition() }
        moonDetails.toggle()
        refreshPanelLayout(changingDetails: true)
    }

    private var hoverPanelEnabled: Bool {
        hoverPanelMenuStateProvider?() ?? PanelHoverPreference.load()
    }

    /// 用同一右对齐制表位排版两行。按最长选项留宽，切换后不挤压名称。
    /// 保留原生菜单项，由 AppKit 处理高亮文字、子菜单箭头和键盘导航。
    private func addStyleItems(to menu: NSMenu) {
        let font = NSFont.menuFont(ofSize: 0)
        let valueFont = NSFont.menuFont(ofSize: font.pointSize - 1)
        let designName = "面板样式"
        let backgroundName = "背景样式"
        let values = KimiPanelDesign.allCases.map(\.title) + PanelBackgroundStyle.allCases.map(\.menuTitle)
        func widest(_ texts: [String], _ font: NSFont) -> CGFloat {
            ceil(texts.lazy.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0)
        }
        let edge = widest([designName, backgroundName], font) + 32 + widest(values, valueFont)
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = [NSTextTab(textAlignment: .right, location: edge)]
        func row(_ name: String, _ value: String, _ submenu: NSMenu) -> NSMenuItem {
            let title = NSMutableAttributedString(string: name + "\t", attributes: [
                .font: font, .paragraphStyle: paragraph])
            title.append(NSAttributedString(string: value, attributes: [
                .font: valueFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph]))
            let item = NSMenuItem(title: title.string, action: nil, keyEquivalent: "")
            item.attributedTitle = title
            item.submenu = submenu
            return item
        }
        let designItem = row(designName, design.title, makeDesignMenu())
        designItem.isEnabled = showingMainPage
        menu.addItem(designItem)
        menu.addItem(row(backgroundName, supportedBackgroundStyle.menuTitle, makeBackgroundStyleMenu()))
    }

    func makePanelSettingsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func addGroupHeader(_ title: String) {
            let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor])
        }
        func addAction(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = self
            return item
        }

        addGroupHeader("外观与布局")
        addStyleItems(to: menu)
        addAction("卡片显示与排序…", #selector(showCardSettings)).isEnabled = showingMainPage

        menu.addItem(NSMenuItem.separator())
        addGroupHeader("通用设置")
        let hover = addAction("悬停自动展开", #selector(toggleHoverPanel))
        hover.state = hoverPanelEnabled ? .on : .off
        let privacy = addAction("悬停时隐藏账号信息", #selector(toggleHoverPrivacy))
        privacy.indentationLevel = 1
        privacy.isEnabled = hover.state == .on
        privacy.state = hideAccountOnHover ? .on : .off
        let login = addAction("开机自启", #selector(toggleLoginItem))
        login.state = (loginItemMenuStateProvider?() ?? false) ? .on : .off
        if usesMoon {
            let item = addAction("检查更新…   \(model?.version ?? "")", #selector(requestUpdateCheck))
            if !item.title.hasSuffix(BuildInfo.version) { item.toolTip = BuildInfo.version }
        }
        let repository = addAction("GitHub 仓库", #selector(openGitHubRepository))
        repository.toolTip = UpdateCheck.repositoryURL.absoluteString

        menu.addItem(NSMenuItem.separator())
        addAction("退出 KimiUsage", #selector(quitFromMenu), key: "q").keyEquivalentModifierMask = .command
        return menu
    }

    @objc fileprivate func openGitHubRepository() {
        if !NSWorkspace.shared.open(UpdateCheck.repositoryURL) {
            setUpdateMessage("无法打开 GitHub 仓库", dismissAfter: 3)
        }
    }

    /// ⚙ 菜单退出项动作：退出语义在宿主（onQuit → NSApp.terminate / preview 计数），
    /// 控制器只承接菜单事件；未注入时静默（--self-test 构造的隔离控制器不退出进程）。
    @objc fileprivate func quitFromMenu() { quitItemHandler?() }

    /// ⚙ 菜单悬停开关动作：翻转逻辑在宿主（控制器为准 + 生产落盘），控制器只承接菜单事件。
    @objc private func toggleHoverPanel() { hoverPanelToggleHandler?() }

    @objc private func toggleHoverPrivacy() {
        guard hoverPanelEnabled else { return }
        hideAccountOnHover.toggle()
        if persistenceEnabled { PanelHoverPrivacyPreference.save(hideAccountOnHover) }
        if presentedByHover { refreshPanelLayout(reusingStableCards: true) }
    }

    /// 预览覆盖初始偏好值，演示选择不写入生产偏好。
    func previewOverrideHoverPrivacy(_ enabled: Bool = true) { hideAccountOnHover = enabled }

    /// ⚙ 菜单自启开关动作：翻转逻辑在宿主（plist 真值 + opt-out 记忆 + launchctl），
    /// 控制器只承接菜单事件；面板保持打开。
    @objc private func toggleLoginItem() { loginItemToggleHandler?() }

    @objc private func showPanelSettingsMenu(_ sender: NSButton) {
        let menu = makePanelSettingsMenu()
        // NSMenu 自带事件循环：期间挂起 local/global monitor，避免面板被自己的 monitor 关闭；结束后恢复。
        let hadMonitors = localMonitor != nil || globalMonitor != nil
        if hadMonitors { removeMonitors() }
        activePanelMenu = menu
        (sender as? PanelActionButton)?.menuTracking = true
        menu.popUp(positioning: nil, at: NSPoint(x: sender.bounds.maxX, y: -6), in: sender)
        activePanelMenu = nil
        (sender as? PanelActionButton)?.menuTracking = false
        if hadMonitors && isOpen { installMonitors() }
    }

    /// 进入原位卡片设置页。internal：--self-test 直调同一条路径（与菜单动作一致）。
    @objc func showCardSettings() {
        showingCardSettings = true
        refreshPanelLayout()
        currentCardSettingsEditor?.revealRows()
        // 焦点接管（GLM 实测坑）：否则焦点残留 ⚙ 设置按钮，Space 会再弹菜单，
        // 菜单跟踪期间 transient popover 失去 key 被关闭。
        if let editor = currentCardSettingsEditor {
            contentController.view.window?.makeFirstResponder(editor.initialKeyView)
        }
    }

    /// 退出设置页并按当前布局重建内容卡。
    @objc func finishCardSettings() {
        showingCardSettings = false
        refreshPanelLayout()
        animateContentChange()
        if let gear = headerSettingsButtonForTest { gear.window?.makeFirstResponder(gear) }
    }

    /// 只重置卡片顺序与显隐；不动背景样式、折叠状态、每日选中或任何凭据。
    @objc func restoreDefaultCardLayout() {
        panelLayout.restoreDefaultArrangement()
        persistPanelLayout()
        refreshPanelLayout()
        animateContentChange()
    }

    /// 预览专用：直接覆盖卡片布局渲染（不读写生产偏好）；生产路径不经此方法。
    func previewOverridePanelLayout(_ layout: KimiPanelLayout) {
        panelLayout = layout
    }

    /// internal：--self-test 直构 NSMenuItem 驱动同一条选择路径（与菜单点击一致）。
    @objc func selectBackgroundStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let style = PanelBackgroundStyle(rawValue: raw) else { return }
        storedBackgroundStyle = style
        if persistenceEnabled { PanelBackgroundStyleStore.save(style) }
        applyBackgroundStyle()
    }

    private func removeMonitors() {
        if let monitor = localMonitor { NSEvent.removeMonitor(monitor); localMonitor = nil }
        if let monitor = globalMonitor { NSEvent.removeMonitor(monitor); globalMonitor = nil }
    }

    func setHoverLeaving(_ leaving: Bool) {
        guard let layer = contentController.view.layer else { return }
        let opacity = layer.presentation()?.opacity ?? 1
        layer.removeAnimation(forKey: "fusion.exit")
        guard presentedByHover, isOpen, activePanelMenu == nil else { return }
        if leaving || opacity < 1 {
            PanelMotion.animate(layer, "opacity", from: opacity, to: leaving ? 0.42 : 1,
                                duration: leaving ? PanelMotion.exit : PanelMotion.feedback, key: "exit")
        }
    }

    func close() { popover.performClose(nil) }

    func popoverDidClose(_ notification: Notification) {
        presentationID &+= 1
        layoutScheduled = false
        for case let row as UpdateProgressRowView in stack.arrangedSubviews { row.stop() }
        PanelMotion.stop(in: contentController.view)
        if !presentedByHover { savedPosition = positionBeforeDetails ?? returnPosition ?? readingPosition() }
        returnPosition = nil
        removeMonitors()
        updateConfirmation = nil
        showingCardSettings = false   // 关闭面板退出设置页，但保留已修改布局（GLM 同款）
        currentCardSettingsEditor = nil
        showingFailures = false
        positionBeforeDetails = nil
        invalidateRefreshFeedback()
        needsRebuild = true
        presentedByHover = false
        anchorButton = nil
        resizePreviewAnchor?.orderOut(nil)
        resizePreviewAnchor = nil
        onClose?()
    }
}

private final class TokenDetailRow: NSView {
    let isModelDetail: Bool
    private(set) var columnLabels: [NSTextField] = []

    init(values: [String], header: Bool, modelDetail: Bool = false, moonDetails: Bool = false) {
        isModelDetail = modelDetail
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 4)
        row.distribution = .fillEqually
        for (index, value) in values.enumerated() {
            let summary = !header && !modelDetail
            let classicSize: CGFloat = header ? 10 : (modelDetail ? (index == 0 ? 9 : 10) : 11)
            let size: CGFloat = moonDetails ? (summary ? (index == 1 ? 13 : 12) : 11) : classicSize
            let label = PanelUI.label(value, size: size,
                weight: summary && index == 1 ? .semibold : .regular,
                color: summary && index < 2 ? .labelColor : .secondaryLabelColor,
                wrapping: false, monospacedDigits: !header && index > 0)
            label.alignment = index == 0 ? .left : .right
            if modelDetail && index == 0 {
                label.maximumNumberOfLines = 1
                label.lineBreakMode = .byTruncatingMiddle
                label.setPanelTextHelp(value, moon: moonDetails)
            }
            row.addArrangedSubview(label)
            columnLabels.append(label)
        }
        addSubview(row)
        let inset: CGFloat = moonDetails && !header ? (modelDetail ? 3 : 4) : 2
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: inset),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class TokenBucketRow: NSButton {
    // 无模型明细的行为禁用态（isEnabled 见下），不接受键盘焦点
    override var acceptsFirstResponder: Bool { isEnabled }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 { performClick(nil) } else { super.keyDown(with: event) }
    }
    let cells: TokenDetailRow
    private let moonDetails: Bool
    private var hovered = false { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }

    init(bucket: UsagePanelModel.TokenBucket, expanded: Bool,
         tag: Int, target: AnyObject, action: Selector, moonDetails: Bool = false) {
        self.moonDetails = moonDetails
        // 无模型明细的行不显示展开箭头。
        let arrow = bucket.models.isEmpty ? "" : (expanded ? "⌄ " : "› ")
        cells = TokenDetailRow(values: [arrow + bucket.summaryLabel, bucket.total, bucket.input, bucket.output],
            header: false, moonDetails: moonDetails)
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("kimi-bucket-\(tag)")
        translatesAutoresizingMaskIntoConstraints = false
        title = ""
        isBordered = false
        isEnabled = !bucket.models.isEmpty
        wantsLayer = true
        layer?.cornerRadius = 5
        self.tag = tag
        self.target = target
        self.action = action
        addSubview(cells)
        NSLayoutConstraint.activate([
            cells.topAnchor.constraint(equalTo: topAnchor),
            cells.leadingAnchor.constraint(equalTo: leadingAnchor),
            cells.trailingAnchor.constraint(equalTo: trailingAnchor),
            cells.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        let summary = "\(bucket.detailLabel)，总量 \(bucket.total)，输入 \(bucket.input)，输出 \(bucket.output)"
        if !moonDetails {
            toolTip = bucket.models.isEmpty ? "暂无模型明细" : (expanded ? "收起模型明细" : "展开模型明细")
        }
        if !bucket.models.isEmpty { setAccessibilityExpanded(expanded) }
        setAccessibilityLabel(summary + (bucket.models.isEmpty ? "，无模型明细" : "，\(expanded ? "收起" : "展开")模型明细"))
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint = moonDetails ? PanelAccent.codex.color : NSColor.labelColor
            PanelMotion.tint(self, tint.withAlphaComponent(isEnabled && isHighlighted ? 0.18 : hovered && isEnabled ? 0.10 : 0))
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isEnabled, let parent = superview else { return super.hitTest(point) }
        return bounds.contains(convert(point, from: parent)) ? self : nil
    }

    func verifyHoverForPreview() -> Bool {
        updateTrackingAreas()
        hovered = true; updateLayer()
        let highlighted = layer?.backgroundColor?.alpha ?? 0
        hovered = false; updateLayer()
        let cleared = layer?.backgroundColor?.alpha ?? 0
        return highlighted > 0 && cleared == 0 && !trackingAreas.isEmpty
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class TokenSectionView: NSView {
    init(model: UsagePanelModel.TokenSection, expanded: Bool, expandedBuckets: Set<Int>,
         target: AnyObject, action: Selector, bucketAction: Selector, moonDetails: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: moonDetails ? 2 : 3)
        let partial = model.readFailed
        let summary = model.buckets.first.flatMap { bucket -> String? in
            guard bucket.total != "--" else { return nil }
            return (partial ? "今日已读" : bucket.summaryLabel) + " · " + bucket.total
        }
        let scope = partial && summary != nil
            ? PanelUI.label("部分记录", size: 11, color: .secondaryLabelColor, wrapping: false) : nil
        let header = KimiSectionHeading.make(title: model.title, icon: model.accent.symbol, expanded: expanded,
                                             target: target, action: action, accessory: scope,
                                             summary: moonDetails && expanded ? "Token" : summary,
                                             moonDetails: moonDetails)
        PanelUI.addFullWidth(header, to: root)
        if expanded && model.buckets.contains(where: { $0.total != "--" }) {
            let tableHeader = TokenDetailRow(values: ["周期", "总量", "输入", "输出"], header: true,
                                             moonDetails: moonDetails)
            PanelUI.addFullWidth(tableHeader, to: root)
            for (index, bucket) in model.buckets.enumerated() {
                let row = TokenBucketRow(bucket: bucket,
                    expanded: expandedBuckets.contains(index), tag: index, target: target, action: bucketAction,
                    moonDetails: moonDetails)
                PanelUI.addFullWidth(row, to: root)
                if expandedBuckets.contains(index) {
                    for (modelIndex, tokenModel) in bucket.models.enumerated() {
                        let detail = TokenDetailRow(values: [tokenModel.name, tokenModel.total,
                            tokenModel.input, tokenModel.output], header: false,
                            modelDetail: true, moonDetails: moonDetails)
                        detail.identifier = .init("kimi-row-usage-\(index)-\(modelIndex)")
                        PanelUI.addFullWidth(detail, to: root)
                        if modelIndex == bucket.models.count - 1 { root.setCustomSpacing(8, after: detail) }
                    }
                }
            }
        } else if expanded && (partial || model.notices.isEmpty) {
            PanelUI.addFullWidth(PanelUI.label("暂未读取本机用量", size: 11, color: .secondaryLabelColor), to: root)
        }
        if !partial {
            for notice in PanelUI.notices(model.notices) { PanelUI.addFullWidth(notice, to: root) }
        }
        addSubview(root)
        PanelUI.pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private extension UsagePanelModel.BriefDay {
    var displayAmount: Double? { covered && total.isFinite && total >= 0 ? total : nil }
}

/// 近 30 天每日柱状图。中性色表示其他日期，品牌蓝表示当前读数，固定的比较基准用正文色区分。
/// 经典版保留最后读数，月相把悬停视为临时查看，移出回到固定日或今天。缺失日留空，不当 0。
/// 命中覆盖整天宽度；面板重建经 configure(initialIndex:) 保留选择。
final class DailyBarChartCanvas: NSView, PanelMotionParticipant {
    private let cursor = PanelTween(0)
    private let growth = PanelTween(1)
    var revealing: Bool { growth.active }
    var growthProgress: Double { growth.value }
    var selectedPoint: CGPoint { CGPoint(x: (CGFloat(selectedIndex) + 0.5) * columnWidth, y: bounds.midY) }
    func reveal() { continueGrowth(from: 0) }
    func continueGrowth(from progress: Double) {
        guard progress < 1, days.contains(where: { ($0.displayAmount ?? 0) > 0 }), !visibleRect.isEmpty else { return }
        growth.run(in: self, from: progress, to: 1, duration: PanelMotion.light * (1 - progress), linear: true)
    }
    func finishMotion() { cursor.finish(); growth.finish(); needsDisplay = true }
    enum SelectionSource { case initial, hover, click, keyboard }

    private(set) var compact = false
    private(set) var moonDetails = false
    private(set) var hasTopReadout = false
    fileprivate var isMoon: Bool { compact || moonDetails }
    private static let mutedBar = NSColor(name: nil) { appearance in
        switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua,
                                            .accessibilityHighContrastDarkAqua]) {
        case .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua:
            return .secondaryLabelColor
        case .darkAqua:
            return NSColor(srgbRed: 0.34, green: 0.39, blue: 0.47, alpha: 1)
        default:
            return NSColor(srgbRed: 0.66, green: 0.72, blue: 0.81, alpha: 1)
        }
    }
    private var days: [UsagePanelModel.BriefDay] = []
    private(set) var selectedIndex = 0
    private(set) var selectionSource: SelectionSource = .initial
    private(set) var isFocused = false
    private(set) var baselineLabel: String?
    /// 当前读数与固定基准分别回调；控制器按日期标签跨重建保存。
    var onSelect: ((Int) -> Void)?
    var onBaselineChange: ((String?) -> Void)?
    private var trackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3).fill() }
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { isFocused = true; noteFocusRingMaskChanged() }
        return accepted
    }
    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { isFocused = false; noteFocusRingMaskChanged() }
        return accepted
    }

    var dayList: [UsagePanelModel.BriefDay] { days }

    private func comparable(_ day: UsagePanelModel.BriefDay) -> Double? {
        KimiDailyComparison.comparableAmount(day.reading)
    }

    func configure(days: [UsagePanelModel.BriefDay], initialIndex: Int, baselineLabel: String? = nil,
                   compact: Bool = false, moonDetails: Bool = false, seaLead: Bool = false) {
        self.days = days
        self.compact = compact
        self.moonDetails = moonDetails
        hasTopReadout = compact || seaLead
        selectedIndex = clamped(initialIndex)
        cursor.run(in: self, to: Double(selectedIndex), duration: 0)
        selectionSource = .initial
        if let baselineLabel, let day = days.first(where: { $0.label == baselineLabel }), comparable(day) != nil {
            self.baselineLabel = baselineLabel
        } else {
            self.baselineLabel = nil
        }
        needsDisplay = true
        updateAccessibilityValue()
    }

    private func clamped(_ index: Int) -> Int {
        guard !days.isEmpty else { return 0 }
        return max(0, min(days.count - 1, index))
    }

    private var columnWidth: CGFloat { bounds.width / CGFloat(max(1, days.count)) }
    private func dayIndex(atX x: CGFloat) -> Int { clamped(Int(x / max(1, columnWidth))) }

    private func select(_ index: Int, source: SelectionSource) {
        let next = clamped(index)
        // 指针直接进入今天这根柱子时下标未变，也需显示选中标记或当日读数。
        let inspect = isMoon && selectionSource == .initial && source != .initial
        let restore = isMoon && selectionSource != .initial && source == .initial
        selectionSource = source
        guard next != selectedIndex || restore || inspect else { return }
        selectedIndex = next
        cursor.run(in: self, to: Double(next), duration: inspect ? 0 : PanelMotion.feedback)
        needsDisplay = true
        updateAccessibilityValue()
        onSelect?(next)
    }

    var comparisonText: String? {
        guard let baselineLabel, days.indices.contains(selectedIndex),
              let baseline = days.first(where: { $0.label == baselineLabel }), comparable(baseline) != nil else { return nil }
        let current = days[selectedIndex]
        if current.label == baselineLabel { return "已固定 \(baselineLabel) · 选择另一天" }
        if let delta = KimiDailyComparison.difference(from: baseline.reading, to: current.reading) {
            let sign = delta > 0 ? "+" : (delta < 0 ? "−" : "")
            return "\(baselineLabel) → \(current.label)  \(sign)\(Fmt.tokens(abs(delta))) Token"
        }
        return "\(baselineLabel) · 今日或缺失数据不可比较"
    }

    private func toggleBaseline() {
        guard days.indices.contains(selectedIndex) else { return }
        let day = days[selectedIndex]
        if baselineLabel == day.label {
            cancelComparison()
            return
        }
        if comparable(day) != nil { baselineLabel = day.label }
        needsDisplay = true
        updateAccessibilityValue()
        onBaselineChange?(baselineLabel)
    }

    @discardableResult
    func cancelComparison() -> Bool {
        guard baselineLabel != nil else { return false }
        baselineLabel = nil
        if isMoon { restoreReading() }
        needsDisplay = true
        updateAccessibilityValue()
        onBaselineChange?(nil)
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        if !isMoon {
            NSColor.labelColor.withAlphaComponent(0.15).setFill()
            NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        }
        guard !days.isEmpty else { return }
        let peak = max(days.compactMap(\.displayAmount).max() ?? 0, 1)
        // 首行图表为固定日和临时查看的日期预留圆点，不改变柱高或坐标轴位置。
        let chartHeight = bounds.height - (hasTopReadout ? 8 : 3)
        let width = isMoon ? min(days.count == 7 ? 14 : 6.5, columnWidth * (hasTopReadout ? 0.63 : 0.66))
                           : min(6, columnWidth)
        let other: NSColor = isMoon ? Self.mutedBar : PanelMotion.contrast ? .secondaryLabelColor :
            KimiPanelMaterial.secondary.withAlphaComponent(0.46)
        let accent = PanelAccent.codex.color
        let inset = (columnWidth - width) / 2
        if selectionSource != .initial || baselineLabel != nil {
            let x = (CGFloat(cursor.value) + 0.5) * columnWidth
            let band = min(columnWidth, 22)
            accent.withAlphaComponent(PanelMotion.contrast ? 0.21 : 0.11).setFill()
            NSBezierPath(roundedRect: NSRect(x: x - band / 2, y: 1, width: band, height: chartHeight + 2),
                         xRadius: 3, yRadius: 3).fill()
            if isMoon {
                accent.withAlphaComponent(PanelMotion.contrast ? 0.72 : 0.32).setFill()
                NSRect(x: x - 0.5, y: 1, width: 1, height: chartHeight).fill()
            }
        }
        for (index, day) in days.enumerated() {
            guard let amount = day.displayAmount else { continue }
            let x = CGFloat(index) * columnWidth + inset
            let fixed = day.label == baselineLabel
            let selected = index == selectedIndex
            let fraction = CGFloat(min(1, amount / peak))
            let color: NSColor
            if fixed { color = .labelColor }
            else if selected { color = accent }
            else if hasTopReadout {
                color = other.blended(withFraction: fraction * 0.18, of: accent) ?? other
            } else { color = other }
            let progress = PanelMotion.reveal(growth.value, index: index, count: days.count)
            let height = KimiPanelVisuals.dailyBarHeight(isZero: amount == 0, fraction: fraction,
                                                         chartHeight: chartHeight, progress: progress)
            let rect = NSRect(x: x, y: 1, width: width, height: height)
            let tint = selected || fixed || amount == 0 || !growth.active ? color :
                color.blended(withFraction: sin(progress * .pi) * 0.55, of: accent) ?? color
            tint.setFill()
            if amount == 0 {
                rect.fill()
            } else {
                let path = KimiPanelVisuals.dailyBarPath(in: rect, isZero: false)
                if isMoon && selected && !fixed && !PanelMotion.contrast {
                    NSGradient(starting: accent, ending: accent.blended(withFraction: 0.27, of: .white) ?? accent)?
                        .draw(in: path, angle: 90)
                } else { path.fill() }
            }
            if isMoon && fixed {
                NSColor.labelColor.setFill()
                NSBezierPath(roundedRect: NSRect(x: x, y: bounds.maxY - 2, width: width, height: 2),
                             xRadius: 1, yRadius: 1).fill()
            } else if hasTopReadout && selected && selectionSource != .initial {
                NSBezierPath(ovalIn: NSRect(x: rect.midX - 1.5, y: rect.maxY + 3, width: 3, height: 3)).fill()
            }
        }
    }

    override func updateTrackingAreas() { installTrackingArea() }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
        if window == nil { finishMotion() }
        installTrackingArea()
    }
    override func layout() {
        super.layout()
        installTrackingArea()
    }
    private func installTrackingArea() {
        if let old = trackingArea { removeTrackingArea(old); trackingArea = nil }
        guard window != nil else { return }
        let area = NSTrackingArea(rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) {
        select(dayIndex(atX: convert(event.locationInWindow, from: nil).x), source: .hover)
    }
    override func mouseDown(with event: NSEvent) {
        select(dayIndex(atX: convert(event.locationInWindow, from: nil).x), source: .click)
        window?.makeFirstResponder(self)
        toggleBaseline()
    }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { restoreReading() }

    private func restoreReading() {
        if let baselineLabel, let index = days.firstIndex(where: { $0.label == baselineLabel }) {
            select(index, source: .initial)
        } else if isMoon, !days.isEmpty {
            select(days.firstIndex(where: { $0.isToday }) ?? days.count - 1, source: .initial)
        }
    }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: select(selectedIndex - 1, source: .keyboard)
        case 124: select(selectedIndex + 1, source: .keyboard)
        case 49: if !event.isARepeat { toggleBaseline() }
        case 53: if !cancelComparison() { super.keyDown(with: event) }
        default: super.keyDown(with: event)
        }
    }

    private func updateAccessibilityValue() {
        guard days.indices.contains(selectedIndex) else { setAccessibilityValue(""); return }
        let day = days[selectedIndex]
        let value = day.displayAmount.map { "\(Fmt.tokens($0)) Token" } ?? "数据不足"
        let comparison = comparisonText.map { "，\($0)" } ?? ""
        setAccessibilityValue("\(selectionDateText(day))，\(value)\(comparison)")
        if window != nil { NSAccessibility.post(element: self, notification: .valueChanged) }
    }

    func selectionDateText(_ day: UsagePanelModel.BriefDay) -> String {
        let parts = day.label.split(separator: "/")
        guard parts.count == 2 else { return day.label }
        let base = "\(Int(parts[0]) ?? 0)月\(Int(parts[1]) ?? 0)日"
        return day.isToday ? base + "（今日未结束）" : base
    }
}

/// 选中日用量在点击或按键时渐变，悬停即时读数。只有 30 天全部覆盖才显示折叠总量。
private final class DailyBriefSectionView: NSView {
    private let dateLabel: NSTextField
    private let valueLabel: KimiAnimatedTokenLabel
    private let unitLabel = PanelUI.label("Token", size: 10, color: .secondaryLabelColor, wrapping: false)
    private let canvas = DailyBarChartCanvas()
    private let comparisonMessage = PanelUI.label("", size: 11, color: .secondaryLabelColor)
    private var fixedComparison: ComparisonRowView?
    private var compactTicks: NSStackView?
    private var topReadoutLayout: (row: NSStackView, scope: NSView, local: NSTextField?)?
    private let rangeDays: Int

    init(model: UsagePanelModel.BriefSection, expanded: Bool, selectedIndex: Int?, baselineLabel: String?,
         target: AnyObject, action: Selector, onSelect: @escaping (Int, String) -> Void,
         onBaseline: @escaping (String?) -> Void, compact: Bool = false, moonDetails: Bool = false,
         seaLead: Bool = false, scanning: Bool = false, rangeAction: Selector? = nil) {
        rangeDays = rangeAction == nil ? 30 : model.days.count
        let amounts = model.days.map(\.displayAmount)
        let values = amounts.compactMap { $0 }
        let complete = model.days.count == rangeDays && values.count == rangeDays && model.days.allSatisfy(\.scanComplete)
        // 概览保留日期轴和缺失读数，未覆盖的日期不画零值柱。
        let showChart = expanded && (!values.isEmpty || ((compact || rangeAction != nil) && !model.days.isEmpty))
        let topReadout = (compact || seaLead) && showChart
        let rangeText = complete ? "近 \(rangeDays) 天" : values.isEmpty ? "数据不足" : (model.readFailed ? "部分记录" : "统计不完整")
        dateLabel = PanelUI.label("", size: topReadout ? 13 : 10, weight: topReadout ? .medium : .regular,
                                  color: topReadout ? .labelColor : .secondaryLabelColor, wrapping: false,
                                  monospacedDigits: true)
        valueLabel = KimiAnimatedTokenLabel(valueColor: topReadout ? .labelColor : PanelAccent.codex.color,
                                            missingText: compact ? "—" : "数据不足", format: Fmt.tokens)
        valueLabel.font = .monospacedDigitSystemFont(ofSize: topReadout ? 19 : 18, weight: .semibold)
        valueLabel.identifier = NSUserInterfaceItemIdentifier("kimi-brief-value")
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        comparisonMessage.identifier = NSUserInterfaceItemIdentifier("daily-comparison-message")
        if compact || moonDetails {
            comparisonMessage.allowsExpansionToolTips = true
            comparisonMessage.maximumNumberOfLines = 1
            comparisonMessage.cell?.lineBreakMode = .byTruncatingTail
            comparisonMessage.textColor = PanelAccent.codex.color
        }
        comparisonMessage.alignment = moonDetails || compact ? .left : .center
        comparisonMessage.heightAnchor.constraint(equalToConstant: compact ? 16 : moonDetails ? 18 : 30).isActive = true
        let root = PanelUI.stack(spacing: 6)
        let rangeButton: PanelActionButton? = rangeAction.map { selector in
            let button = PanelSymbolButton("近 \(rangeDays) 天", symbol: "arrow.left.arrow.right",
                size: 11, iconSize: 9, color: KimiPanelMaterial.secondary, inset: 5, minimumWidth: 68)
            button.identifier = .init("kimi-trend-range")
            button.layer?.cornerRadius = 5
            button.target = target
            button.action = selector
            button.setAccessibilityLabel("本机近 \(rangeDays) 天，切换为近 \(rangeDays == 30 ? 7 : 30) 天")
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: ceil(button.intrinsicContentSize.width)).isActive = true
            if !complete { button.setAccessibilityHelp(rangeText) }
            return button
        }
        if topReadout {
            // 概览和首个明细区共用读数与坐标；展开时只在行尾追加折叠控件。
            root.edgeInsets = NSEdgeInsets(top: 13, left: 0, bottom: 0, right: 0)
            let readout = makeTopReadout(showRange: complete || values.isEmpty, readFailed: model.readFailed,
                                         rangeButton: rangeButton)
            let header = compact ? readout : KimiSectionHeading.make(title: KimiPanelCardID.brief.title,
                icon: "chart.bar.fill", expanded: true, target: target, action: action,
                moonDetails: true, leadingContent: readout)
            PanelUI.addFullWidth(header, to: root)
            root.setCustomSpacing(2, after: header)
        } else if !compact {
            let summary = complete ? "\(rangeDays) 天 · \(Fmt.tokens(values.reduce(0, +)))" : "数据不足"
            var readout: NSStackView?
            if moonDetails && expanded {
                let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 4)
                row.identifier = NSUserInterfaceItemIdentifier("kimi-moon-daily-reading")
                dateLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
                dateLabel.stringValue = rangeText
                dateLabel.alignment = .right
                valueLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
                row.addArrangedSubview(dateLabel)
                row.addArrangedSubview(valueLabel)
                valueLabel.isHidden = true
                if let rangeButton { row.addArrangedSubview(rangeButton) }
                readout = row
            }
            let header = KimiSectionHeading.make(title: KimiPanelCardID.brief.title, icon: "chart.bar.fill",
                expanded: expanded, target: target, action: action, accessory: readout, summary: summary,
                moonDetails: moonDetails,
                preview: moonDetails && !expanded && complete ? .trend(Array(amounts.suffix(12))) : nil)
            PanelUI.addFullWidth(header, to: root)
        }

        if showChart, rangeButton != nil, !complete, !values.isEmpty {
            // 范围是动作，覆盖情况是状态。分行避免长数值挤掉 7/30 天，也保留切日时的异常说明。
            let status = PanelUI.label(rangeText, size: 11, color: .secondaryLabelColor, wrapping: false)
            status.identifier = .init("kimi-trend-coverage")
            PanelUI.addFullWidth(status, to: root)
            root.setCustomSpacing(2, after: status)
        }

        if showChart && !moonDetails && !compact {
            let selectionRow = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
            selectionRow.addArrangedSubview(valueLabel)
            selectionRow.addArrangedSubview(unitLabel)
            selectionRow.addArrangedSubview(PanelUI.spacer())
            selectionRow.addArrangedSubview(dateLabel)
            PanelUI.addFullWidth(selectionRow, to: root)
            root.setCustomSpacing(2, after: selectionRow)
        }

        if showChart {
            canvas.configure(days: model.days, initialIndex: selectedIndex ?? model.days.count - 1,
                             baselineLabel: baselineLabel, compact: compact, moonDetails: moonDetails,
                             seaLead: seaLead)
            canvas.focusRingType = .default
            canvas.onSelect = { [weak self] index in
                guard let self, self.canvas.dayList.indices.contains(index) else { return }
                let label = self.canvas.dayList[index].label
                let source = self.canvas.selectionSource
                self.syncSelection(index, animated: source == .keyboard || source == .click)
                // 月相移过柱子只更新当前读数，避免下次刷新误把鼠标路过的日期当作固定选择。
                if !self.canvas.isMoon || source == .initial || source == .keyboard { onSelect(index, label) }
            }
            canvas.onBaselineChange = { [weak self] label in
                guard let self else { return }
                let i = self.canvas.selectedIndex
                // 同一次点击随后会固定基准，只刷新比较文案，保留刚开始的读数过渡。
                self.syncSelection(i, updateValue: false)
                if self.canvas.isMoon, let label, self.canvas.dayList[i].label == label { onSelect(i, label) }
                onBaseline(label)
            }
            canvas.setAccessibilityElement(true)
            canvas.setAccessibilityRole(.group)
            canvas.setAccessibilityLabel("近 \(rangeDays) 天每日用量柱状图，左右方向键选日，空格固定或取消基准，Esc 取消比较")
            canvas.heightAnchor.constraint(equalToConstant: topReadout ? 49 : moonDetails ? 43 : 50).isActive = true
            PanelUI.addFullWidth(canvas, to: root)
            if values.isEmpty {
                let message = PanelUI.label(scanning ? "正在统计本机用量…" : "暂无可用的每日记录",
                                            size: 11, color: .secondaryLabelColor)
                canvas.addSubview(message)
                NSLayoutConstraint.activate([
                    message.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
                    message.centerYAnchor.constraint(equalTo: canvas.centerYAnchor)
                ])
            }

            let ticks = PanelUI.stack(orientation: .horizontal, spacing: 0)
            ticks.distribution = .fillEqually
            if let first = model.days.first,
               let mid = model.days.indices.contains(model.days.count / 2) ? model.days[model.days.count / 2] : nil,
               let last = model.days.last {
                for (tick, alignment) in [(first.label, NSTextAlignment.left),
                                          (mid.label, NSTextAlignment.center),
                                          (canvas.isMoon && last.isToday ? "今天" : last.label, NSTextAlignment.right)] {
                    let label = PanelUI.label(tick, size: canvas.isMoon ? 11 : 10, color: .secondaryLabelColor,
                        wrapping: false, monospacedDigits: true)
                    label.alignment = alignment
                    ticks.addArrangedSubview(label)
                }
            }
            PanelUI.addFullWidth(ticks, to: root)
            if topReadout { ticks.heightAnchor.constraint(equalToConstant: 16).isActive = true }
            root.setCustomSpacing(topReadout ? 8 : 6, after: ticks)

            PanelUI.addFullWidth(comparisonMessage, to: root)
            if compact {
                // 比较时占用原来的日期轴位置，固定或解除不会改变面板高度。
                compactTicks = ticks
            } else {
                let fixed = ComparisonRowView(day: model.day, week: model.week, moonDetails: moonDetails)
                fixed.identifier = NSUserInterfaceItemIdentifier("daily-comparison-baseline")
                fixedComparison = fixed
                PanelUI.addFullWidth(fixed, to: root)
            }
            syncSelection(canvas.selectedIndex)
        } else if expanded && model.notices.isEmpty {
            PanelUI.addFullWidth(PanelUI.label("暂无可用的每日记录", size: 11, color: .secondaryLabelColor), to: root)
        }
        if expanded {
            for notice in PanelUI.notices(model.notices) { PanelUI.addFullWidth(notice, to: root) }
        }
        addSubview(root)
        PanelUI.pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // 明细首行嵌在另一个 NSStackView 内，外层布局时子行宽度可能仍为 0。
    // 由读数行拿到真实可用宽度后决定是否缩写，避免首次显示和切换样式时误删字段。
    private final class ReadoutRow: NSStackView {
        var fitContents: (() -> Void)?
        override func layout() {
            fitContents?()
            super.layout()
        }
    }

    private func makeTopReadout(showRange: Bool, readFailed: Bool, rangeButton: PanelActionButton?) -> NSStackView {
        let row = ReadoutRow()
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 5
        row.translatesAutoresizingMaskIntoConstraints = false
        row.fitContents = { [weak self] in self?.fitTopReadout() }
        row.identifier = NSUserInterfaceItemIdentifier("kimi-moon-daily-reading")
        row.heightAnchor.constraint(equalToConstant: 26).isActive = true
        row.setHuggingPriority(.init(1), for: .horizontal)
        dateLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        unitLabel.font = .systemFont(ofSize: 11)
        let scope: NSView
        if let rangeButton {
            scope = rangeButton
        } else {
            // 部分记录仍保留现有提示。在缺失日上切换范围不会补零。
            let text = PanelUI.label(showRange ? "本机 · 近 30 天" : (readFailed ? "本机 · 部分记录" : "统计不完整"),
                                     size: 11.5, color: .secondaryLabelColor, wrapping: false)
            text.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            text.allowsExpansionToolTips = true
            scope = text
        }
        [dateLabel, valueLabel, unitLabel, PanelUI.spacer()].forEach { row.addArrangedSubview($0) }
        let local = rangeButton.map { _ in PanelUI.label("本机 ·", size: 11, color: KimiPanelMaterial.secondary, wrapping: false) }
        if let local {
            local.setAccessibilityElement(false)
            row.addArrangedSubview(local)
            row.setCustomSpacing(0, after: local)
        }
        row.addArrangedSubview(scope)
        row.setCustomSpacing(2, after: valueLabel)
        topReadoutLayout = (row, scope, local)
        return row
    }

    /// 只用完整字宽决定取舍，不能回读已被 NSStackView 压缩的 frame。
    private func fitTopReadout() {
        guard let (row, scope, local) = topReadoutLayout,
              canvas.dayList.indices.contains(canvas.selectedIndex), let font = dateLabel.font else { return }
        let day = canvas.dayList[canvas.selectedIndex]
        let date = day.isToday ? "今日用量" : "\(day.label) 用量"
        guard row.bounds.width > 0 else {
            dateLabel.stringValue = day.isToday ? "今日" : day.label
            unitLabel.isHidden = true
            return
        }
        let dateWidth = ceil((date as NSString).size(withAttributes: [.font: font]).width) + 4
        let available = row.bounds.width - ceil(valueLabel.intrinsicContentSize.width)
            - ceil(scope.intrinsicContentSize.width) - 3 * row.spacing - 2
        // 日期缩短后按短文案重新预算，避免窄窗切入明细时把仍放得下的“本机”一起隐藏。
        let localWidth = ceil(local?.intrinsicContentSize.width ?? 0)
        let compact = day.isToday ? "今日" : day.label
        let compactWidth = ceil((compact as NSString).size(withAttributes: [.font: font]).width) + 4
        let hideLocal = available < compactWidth + localWidth
        let text = available < dateWidth + (hideLocal ? 0 : localWidth) ? compact : date
        if dateLabel.stringValue != text { dateLabel.stringValue = text }
        if let local, local.isHidden != hideLocal { local.isHidden = hideLocal }
        let hidden = day.displayAmount == nil || hideLocal ||
            available < dateWidth + localWidth + ceil(unitLabel.intrinsicContentSize.width) + row.customSpacing(after: valueLabel)
        if unitLabel.isHidden != hidden { unitLabel.isHidden = hidden }
    }

    private func syncSelection(_ index: Int, animated: Bool = false, updateValue: Bool = true) {
        guard canvas.dayList.indices.contains(index) else { return }
        let day = canvas.dayList[index]
        if updateValue { valueLabel.setTokens(day.displayAmount, animated: animated) }
        if canvas.hasTopReadout {
            fitTopReadout()
        } else if canvas.moonDetails {
            let idle = day.isToday && canvas.selectionSource == .initial && canvas.baselineLabel == nil
            let dayText = day.isToday ? "今天" : day.label
            dateLabel.stringValue = idle ? "" : dayText + " ·"
            valueLabel.isHidden = idle
        } else {
            dateLabel.stringValue = canvas.selectionDateText(day)
            unitLabel.isHidden = day.displayAmount == nil
        }
        let comparison = canvas.comparisonText
        if comparisonMessage.stringValue != (comparison ?? "") {
            if comparison != nil { PanelMotion.appear(comparisonMessage, from: 0.7, offset: 1) }
            else if let axis = compactTicks { PanelMotion.appear(axis, from: 0.5) }
        }
        comparisonMessage.stringValue = comparison ?? ""
        if canvas.isMoon, let comparison, let baseline = canvas.baselineLabel {
            let text = NSMutableAttributedString(string: comparison, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                .foregroundColor: PanelAccent.codex.color])
            text.addAttribute(.foregroundColor, value: NSColor.labelColor, range: (comparison as NSString).range(of: baseline))
            comparisonMessage.attributedStringValue = text
        }
        comparisonMessage.setAccessibilityValue(comparison)
        comparisonMessage.isHidden = comparison == nil
        compactTicks?.isHidden = comparison != nil
        fixedComparison?.isHidden = comparison != nil
    }
}

/// 固定环比行：不加底色。窄面板说明和数值放不下时，每半边转两行。
private final class ComparisonRowView: NSView {
    private struct Entry {
        let caption: NSTextField
        let chip: NSView
        let content: NSStackView
    }
    private var entries: [Entry] = []
    private var stripHeight: NSLayoutConstraint!
    private var isTwoRows = false
    private let rowHeight: CGFloat

    init(day: UsagePanelModel.BriefComparison, week: UsagePanelModel.BriefComparison,
         moonDetails: Bool = false) {
        rowHeight = moonDetails ? 18 : 30
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        stripHeight = heightAnchor.constraint(equalToConstant: rowHeight)
        stripHeight.isActive = true
        let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 0)
        row.distribution = .fillEqually
        addSubview(row)
        PanelUI.pin(row, to: self)
        let items = [(day, "今日（未结束）与前一日比较"), (week, "最近 7 日（含今日）与此前 7 日比较")]
        for (index, item) in items.enumerated() {
            let half = NSView()
            half.translatesAutoresizingMaskIntoConstraints = false
            half.setAccessibilityLabel("\(item.0.label) \(item.0.text)，\(item.0.detail)")
            let content = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 5)
            content.translatesAutoresizingMaskIntoConstraints = false
            let caption = PanelUI.label(item.0.label, size: moonDetails ? 11.5 : 11, color: .secondaryLabelColor, wrapping: false)
            if moonDetails { caption.toolTip = item.0.detail }
            else { half.toolTip = "\(item.1) · \(item.0.detail)" }
            let chip: NSView
            let alignment: NSLayoutConstraint
            if moonDetails {
                let number = PanelUI.label(item.0.text, size: 12, weight: .medium, wrapping: false,
                                           monospacedDigits: true)
                number.setContentCompressionResistancePriority(.required, for: .horizontal)
                number.setAccessibilityElement(false)
                chip = number
                alignment = index == 0 ? content.leadingAnchor.constraint(equalTo: half.leadingAnchor)
                    : content.trailingAnchor.constraint(equalTo: half.trailingAnchor)
            } else {
                let chipFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
                chip = KimiDeltaChip(text: item.0.text, font: chipFont, foreground: .labelColor)
                alignment = content.centerXAnchor.constraint(equalTo: half.centerXAnchor)
            }
            content.addArrangedSubview(caption)
            content.addArrangedSubview(chip)
            half.addSubview(content)
            NSLayoutConstraint.activate([
                alignment,
                content.centerYAnchor.constraint(equalTo: half.centerYAnchor),
                content.widthAnchor.constraint(lessThanOrEqualTo: half.widthAnchor)
            ])
            row.addArrangedSubview(half)
            half.heightAnchor.constraint(equalTo: row.heightAnchor).isActive = true
            entries.append(Entry(caption: caption, chip: chip, content: content))
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 用固有文本宽度（不是被压缩后的 frame）判定；只在状态变化时改约束，避免布局抖动。
    override func layout() {
        super.layout()
        guard bounds.width > 0, !entries.isEmpty else { return }
        let halfWidth = bounds.width / CGFloat(entries.count)
        let next = entries.contains { entry in
            KimiDeltaChip.requiresTwoRows(halfWidth: halfWidth,
                captionWidth: entry.caption.intrinsicContentSize.width,
                chipWidth: entry.chip.intrinsicContentSize.width)
        }
        guard next != isTwoRows else { return }
        isTwoRows = next
        for entry in entries {
            entry.content.orientation = next ? .vertical : .horizontal
            entry.content.alignment = next ? .centerX : .centerY
            entry.content.spacing = next ? 2 : 5
        }
        stripHeight.constant = next ? 44 : rowHeight
    }
}

/// 工具明细：收起时显示所选周期占比最高的工具，展开后显示分段控件和明细。
private final class ToolBreakdownView: NSView {
    init(model: UsagePanelModel.ToolsSection, periodIndex: Int, expanded: Bool,
         target: AnyObject, periodAction: Selector, toggleAction: Selector, moonDetails: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 5)
        let rows = model.periods.indices.contains(periodIndex) ? model.periods[periodIndex] : []
        let summary = model.scanComplete
            ? rows.first.map { "\($0.name) \($0.shareText)" } ?? "暂无用量" : (model.readFailed ? "" : "统计不完整")
        // share 与同一周期的用量成正比。只在数据完整时画摘要，不解析已舍入的总量字符串。
        let preview: MoonSectionPreview? = moonDetails && !expanded && model.scanComplete && !rows.isEmpty
            && rows.allSatisfy { $0.share > 0 && $0.share <= 1 }
            ? .tools(rows.map(\.share)) : nil
        let header = KimiPeriodSelector.heading(.tools, icon: "list.bullet", periodIndex: periodIndex,
            expanded: expanded, summary: summary, target: target, periodAction: periodAction, toggleAction: toggleAction,
            moonDetails: moonDetails, preview: preview)
        PanelUI.addFullWidth(header, to: root)
        if expanded {
            if rows.isEmpty && (model.scanComplete || model.readFailed) {
                let text = model.scanComplete ? "本周期暂无用量" : "暂无可核对的用量"
                PanelUI.addFullWidth(PanelUI.label(text, size: 11, color: .secondaryLabelColor), to: root)
            } else if model.readFailed {
                PanelUI.addFullWidth(PanelUI.label("占比仅按已读记录计算", size: 11, color: .secondaryLabelColor), to: root)
            }
            for (index, row) in rows.enumerated() {
                let view = ToolRowView(row: row, moonDetails: moonDetails)
                view.identifier = .init("kimi-row-tool-\(row.id.rawValue)")
                PanelUI.addFullWidth(view, to: root)
                if index == rows.count - 1 { root.setCustomSpacing(4, after: view) }
            }
            for notice in PanelUI.notices(model.notices) { PanelUI.addFullWidth(notice, to: root) }
        }
        addSubview(root)
        PanelUI.pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 工具和缓存共用同一组周期。隐藏卡体时不构建分段按钮，摘要读取当前周期，切换不触发折叠。
final class KimiPeriodSelector: NSStackView, PanelMotionParticipant {
    func finishMotion() { chip.removeAnimation(forKey: "fusion.select") }
    private static let names = ["今日", "7 天", "30 天"]

    static func heading(_ card: KimiPanelCardID, icon: String, periodIndex: Int, expanded: Bool, summary: String,
                        target: AnyObject, periodAction: Selector, toggleAction: Selector,
                        moonDetails: Bool, preview: MoonSectionPreview?) -> NSStackView {
        let selector = expanded ? KimiPeriodSelector(card: card, periodIndex: periodIndex,
            target: target, action: periodAction, moonDetails: moonDetails) : nil
        let text = names.indices.contains(periodIndex)
            ? names[periodIndex] + (summary.isEmpty ? "" : " · " + summary) : nil
        return KimiSectionHeading.make(title: card.title, icon: icon, expanded: expanded,
            target: target, action: toggleAction, accessory: selector, summary: text,
            moonDetails: moonDetails, preview: preview)
    }

    private let moonDetails: Bool

    private let chip = CALayer()
    private let periodIndex: Int
    var selectionX: CGFloat { chip.position.x }
    var displayedX: CGFloat {
        guard let slide = chip.animation(forKey: "fusion.select") as? CAKeyframeAnimation else { return selectionX }
        if slide.beginTime != 0, let shown = chip.presentation() { return shown.position.x }
        return (slide.values?.first as? NSNumber).map { CGFloat($0.doubleValue) } ?? selectionX
    }

    private init(card: KimiPanelCardID, periodIndex: Int, target: AnyObject, action: Selector, moonDetails: Bool) {
        self.periodIndex = periodIndex
        self.moonDetails = moonDetails
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        orientation = .horizontal
        alignment = .centerY
        spacing = 1
        edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        chip.cornerRadius = 5
        chip.cornerCurve = .continuous
        layer?.insertSublayer(chip, at: 0)
        heightAnchor.constraint(equalToConstant: 24).isActive = true
        for (index, name) in Self.names.enumerated() {
            let button = ToolPeriodButton(name: name, selected: index == periodIndex, moonDetails: moonDetails)
            button.tag = index
            button.target = target
            button.action = action
            button.identifier = NSUserInterfaceItemIdentifier("kimi-period-\(card.rawValue)-\(index)")
            button.setAccessibilityLabel("\(card.title)周期：\(name)")
            addArrangedSubview(button)
        }
    }
    required init?(coder: NSCoder) { nil }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint = moonDetails ? PanelAccent.codex.color : NSColor.labelColor
            layer?.backgroundColor = tint.withAlphaComponent(moonDetails ? 0.085 : 0.065).cgColor
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let selectedDark = moonDetails ? MoonPalette.rgb(0x364761) : NSColor(white: 0.32, alpha: 1)
            chip.backgroundColor = (dark ? selectedDark : .white).cgColor
            chip.borderColor = NSColor.labelColor.withAlphaComponent(PanelMotion.contrast ? 0.65 : 0.13).cgColor
            chip.borderWidth = PanelMotion.contrast ? 1 : 0.5
        }
    }
    override func layout() {
        super.layout()
        guard arrangedSubviews.indices.contains(periodIndex) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chip.frame = arrangedSubviews[periodIndex].frame
        CATransaction.commit()
    }
    func slide(from x: CGFloat) {
        PanelMotion.settle(chip, from: x, to: selectionX)
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

private final class ToolPeriodButton: NSButton {
    private let selectedPeriod: Bool
    private let moonDetails: Bool
    private var hovered = false { didSet { refreshBackground() } }
    private var tracking: NSTrackingArea?

    init(name: String, selected: Bool, moonDetails: Bool) {
        selectedPeriod = selected
        self.moonDetails = moonDetails
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.cornerCurve = .continuous
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        attributedTitle = NSAttributedString(string: name, attributes: [
            .paragraphStyle: paragraph,
            .font: NSFont.systemFont(ofSize: moonDetails ? 11 : 10, weight: selected ? .semibold : .regular),
            .foregroundColor: selected ? PanelAccent.codex.color : KimiPanelMaterial.secondary
        ])
        heightAnchor.constraint(equalToConstant: 20).isActive = true
        widthAnchor.constraint(equalToConstant: moonDetails ? 41 : 38).isActive = true
        setAccessibilityRole(.radioButton)
        setAccessibilityValue(selected ? 1 : 0)
        refreshBackground()
    }
    required init?(coder: NSCoder) { nil }

    // 只刷新底色，标题与按下反馈仍由 NSButton 绘制。
    private func refreshBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            PanelMotion.tint(self, NSColor.labelColor.withAlphaComponent(!selectedPeriod && hovered ? 0.08 : 0))
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshBackground()
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 { performClick(nil) } else { super.keyDown(with: event) }
    }
}

/// 缓存命中卡：收起时显示整体命中率，展开后显示周期按钮。无缓存证据的来源不假造 0%。
/// 板块默认收起；折叠只隐藏明细，保留来源行展开态。v2 行结构：「整体」汇总行置顶不可展开
/// → 来源行（chevron 点击展开/收起该源模型行，交互对齐「本机用量」周期行）
/// → 展开的嵌套模型行（缩进次要样式）；零用量源不显示行；
/// 无独立刷新按钮（跟随面板全局刷新）；无独立读取失败态（失败来源无贡献即无行，
/// 见装配层同退语义）。
private final class CacheSectionView: NSView {
    init(model: UsagePanelModel.CacheSection, periodIndex: Int, expanded: Bool,
         expandedSources: Set<String>, target: AnyObject, periodAction: Selector,
         sourceAction: Selector, toggleAction: Selector, toggleAllAction: Selector, moonDetails: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 5)
        let period = model.periods.indices.contains(periodIndex) ? model.periods[periodIndex] : nil
        let summary = model.scanComplete
            ? period?.overall?.hitText.replacingOccurrences(of: " 命中", with: "") ?? "暂无数据" : (model.readFailed ? "" : "统计不完整")
        let preview: MoonSectionPreview? = moonDetails && !expanded && model.scanComplete
            ? period?.overall?.hitRatio.map { .cache($0) } : nil
        let header = KimiPeriodSelector.heading(.cache, icon: "arrow.triangle.2.circlepath", periodIndex: periodIndex,
            expanded: expanded, summary: summary, target: target, periodAction: periodAction, toggleAction: toggleAction,
            moonDetails: moonDetails, preview: preview)
        PanelUI.addFullWidth(header, to: root)
        if expanded {
            if let overall = period?.overall {
                // 全量折叠按钮（v2.2.1）：仅当前周期存在来源行时显示，紧随「整体」标题
                let sources = period?.sources ?? []
                let allExpanded = !sources.isEmpty && sources.allSatisfy { expandedSources.contains($0.id) }
                let overallRow = CacheRowView(row: overall, allExpanded: allExpanded, hasSources: !sources.isEmpty,
                                              target: target, toggleAllAction: toggleAllAction, moonDetails: moonDetails)
                PanelUI.addFullWidth(overallRow, to: root)
                // 层级呼吸感（v2.1）：整体行与来源组之间 4pt（对齐工具明细末行 4pt 节奏，
                // 与来源行间默认 5pt 区分开）；展开组尾行与下一来源行之间 2pt（嵌套行属于
                // 上一来源的视觉分组）；其余行距走 stack 默认 5。
                root.setCustomSpacing(4, after: overallRow)
                var lastRow: NSView = overallRow
                for source in period?.sources ?? [] {
                    let expanded = expandedSources.contains(source.id)
                    let row = CacheSourceRowView(row: source, expanded: expanded, target: target, action: sourceAction,
                                                 moonDetails: moonDetails)
                    PanelUI.addFullWidth(row, to: root)
                    lastRow = row
                    if expanded {
                        for modelRow in source.models {
                            let detail = CacheModelRowView(row: modelRow, moonDetails: moonDetails)
                            detail.motionKey = "kimi-row-cache-\(source.id)-\(modelRow.name)"
                            PanelUI.addFullWidth(detail, to: root)
                            lastRow = detail
                        }
                        root.setCustomSpacing(2, after: lastRow)
                    }
                }
                root.setCustomSpacing(4, after: lastRow)
                if model.readFailed {
                    PanelUI.addFullWidth(PanelUI.label("命中率仅含可核对的记录", size: 11, color: .secondaryLabelColor), to: root)
                }
            } else if model.scanComplete || model.readFailed {
                let text = model.scanComplete ? "本周期暂无缓存数据" : "暂无可核对的缓存记录"
                PanelUI.addFullWidth(PanelUI.label(text, size: 11, color: .secondaryLabelColor), to: root)
            }
            if !model.scanComplete && !model.readFailed {
                PanelUI.addFullWidth(PanelUI.label("本机统计不完整，命中率仅含可核对的记录。", size: 11,
                    color: RemainingColorTier.orange.color()), to: root)
            }
        }
        addSubview(root)
        PanelUI.pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 缓存卡数值两列（v2.1）：三行类型（整体/来源/嵌套模型）共用同一套列宽常量，
/// 跨行「命中」「输入」列缘垂直对齐。
/// hit 列宽 = 「100% 命中」11pt monospacedDigits 自然宽度 57pt + 余量（嵌套行 10pt 在
/// 同列内右对齐，列缘不变）；input 列宽 = 「输入999.99M」11pt 自然宽度 72pt + 余量；
/// 两列间 8pt gap 由行内 stack spacing 提供（与名称列间距同值）。
/// 注意：wrapping label 自带 ±2pt 对齐内缩（frame = 对齐矩形 ±4），Auto Layout 以
/// alignmentRect 求解——列缘语义一律按 alignmentRect 度量（preview 守门 B 同此口径）。
private enum CacheDetailColumns {
    static let hitWidth: CGFloat = 62
    static let inputWidth: CGFloat = 78
    static let columnGap: CGFloat = 8   // 行内 stack spacing，不另设约束

    /// 月相在名称与数值之间的原留白绘制命中率，右侧两列仍共用原列缘。
    /// 未知值不画空轨道，真实 0% 有轨道而没有填充。
    static func addMeterSpace(to stack: NSStackView, moonDetails: Bool, ratio: Double?) {
        let spacer = PanelUI.spacer()
        stack.addArrangedSubview(spacer)
        guard moonDetails, let ratio else { return }
        let bar = ShareBarView(ratio: CGFloat(ratio), color: PanelAccent.codex.color, moonDetails: true)
        stack.setCustomSpacing(0, after: spacer)
        stack.addArrangedSubview(bar)
        stack.setCustomSpacing(4, after: bar)
        // 预留名称（含展开箭头）和列间距，在窄屏先收缩标尺。
        let reserve = hitWidth + inputWidth + columnGap + 88
        let width = bar.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -reserve)
        width.priority = .defaultHigh
        width.isActive = true
    }

    /// 两列数值 label：hit 右对齐固定列、input 右对齐固定列（trailing 贴行尾）。
    /// identifier 供 preview 守门断言列缘对齐（kimi-cache-hit / kimi-cache-input）。
    static func labels(hit: String, input: String, size: CGFloat) -> (NSTextField, NSTextField) {
        let hitLabel = PanelUI.label(hit, size: size, color: .secondaryLabelColor,
                                     wrapping: false, monospacedDigits: true)
        hitLabel.alignment = .right
        hitLabel.identifier = NSUserInterfaceItemIdentifier("kimi-cache-hit")
        hitLabel.setContentHuggingPriority(.required, for: .horizontal)
        hitLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        hitLabel.widthAnchor.constraint(equalToConstant: hitWidth).isActive = true
        let inputLabel = PanelUI.label(input, size: size, color: .secondaryLabelColor,
                                       wrapping: false, monospacedDigits: true)
        inputLabel.alignment = .right
        inputLabel.identifier = NSUserInterfaceItemIdentifier("kimi-cache-input")
        inputLabel.setContentHuggingPriority(.required, for: .horizontal)
        inputLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        inputLabel.widthAnchor.constraint(equalToConstant: inputWidth).isActive = true
        return (hitLabel, inputLabel)
    }
    /// 「整体」行内跟随标题的全量折叠按钮（v2.2.1，用户指定双 chevron icon 跟随形态）：
    /// 一键展开/收起当前周期全部来源行。icon 固定双 chevron（chevron.up.chevron.down，
    /// chevron.down.chevron.up 不存在于 macOS SF Symbols），开合语义由 AX/tooltip 表达；
    /// 由面板重建刷新。按钮在名称列内，不占数值列——hit/input 列缘跨行仍按 v2.1 对齐。
    static func toggleAllButton(allExpanded: Bool, target: AnyObject, action: Selector) -> NSButton {
        let symbol = NSImage(systemSymbolName: "chevron.up.chevron.down",
                             accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
        let button = KimiDisclosureButton()
        button.image = symbol
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.contentTintColor = .secondaryLabelColor
        button.identifier = NSUserInterfaceItemIdentifier("kimi-cache-toggle-all")
        button.setAccessibilityExpanded(allExpanded)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 20).isActive = true
        button.heightAnchor.constraint(equalToConstant: 18).isActive = true
        button.toolTip = allExpanded ? "全部收起来源" : "全部展开来源"
        button.setAccessibilityLabel(allExpanded ? "全部收起来源" : "全部展开来源")
        button.target = target
        button.action = action
        return button
    }
}

/// 缓存命中行：模型名（主文字）｜「97% 命中」｜「输入196M」两列右对齐（v2.1 列化）。
/// v2 中仅承载「整体」置顶行；v2.2.1 起全量折叠按钮紧随「整体」标题（名称列内，
/// 不占数值列，列缘跨行对齐不受影响）。
private final class CacheRowView: NSView {
    /// allExpanded/hasSources/target/toggleAllAction 仅整体行传入；来源行不用本类。
    init(row: UsagePanelModel.CacheRow, allExpanded: Bool? = nil, hasSources: Bool = false,
         target: AnyObject? = nil, toggleAllAction: Selector? = nil, moonDetails: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        identifier = NSUserInterfaceItemIdentifier("kimi-cache-overall-row")
        let main = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 8)
        let name = PanelUI.label(row.name, size: moonDetails ? 12 : 11,
                                 weight: row.isOverall ? .semibold : .medium, wrapping: false)
        name.lineBreakMode = .byTruncatingTail
        name.setPanelTextHelp(row.name, moon: moonDetails)
        main.addArrangedSubview(name)
        if let allExpanded, hasSources, let target, let toggleAllAction {
            // 全量折叠按钮紧随「整体」（4pt 贴合，用户指定跟随形态）
            main.setCustomSpacing(4, after: name)
            main.addArrangedSubview(CacheDetailColumns.toggleAllButton(allExpanded: allExpanded,
                                                                       target: target,
                                                                       action: toggleAllAction))
        }
        CacheDetailColumns.addMeterSpace(to: main, moonDetails: moonDetails, ratio: row.hitRatio)
        let (hit, input) = CacheDetailColumns.labels(hit: row.hitText, input: row.inputText, size: 11)
        hit.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        hit.textColor = moonDetails ? PanelAccent.codex.color : .labelColor
        main.addArrangedSubview(hit)
        main.addArrangedSubview(input)
        addSubview(main)
        PanelUI.pin(main, to: self)
        setAccessibilityLabel("\(row.name)，\(row.hitText)，\(row.inputText)")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 缓存命中来源行（v2）：NSButton 承载整行点击区域，交互与悬停样式对齐「本机用量」
/// bucket 行（TokenBucketRow）：labelColor 0.08 悬停高亮、圆角 5、空格/回车触发、
/// hitTest 整行命中；折叠箭头「› / ⌄」沿用 bucket 行同款字形前缀（面板重建切换，无旋转动画）。
private final class CacheSourceRowView: NSButton {
    let sourceID: String   // ToolID.rawValue：控制器 expandedCacheSources 的展开键
    override var acceptsFirstResponder: Bool { isEnabled }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 { performClick(nil) } else { super.keyDown(with: event) }
    }
    private var hovered = false { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }

    init(row: UsagePanelModel.CacheSourceRow, expanded: Bool,
         target: AnyObject, action: Selector, moonDetails: Bool = false) {
        sourceID = row.id
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        identifier = NSUserInterfaceItemIdentifier("kimi-cache-source-\(sourceID)")
        setAccessibilityExpanded(expanded)
        // 折叠箭头 ›/⌄ 嵌入行首文字（与 TokenBucketRow 同款），展开态由重建切换
        let content = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 8)
        let name = PanelUI.label((expanded ? "⌄ " : "› ") + row.name, size: moonDetails ? 11.5 : 11,
                                 weight: .medium, wrapping: false)
        name.lineBreakMode = .byTruncatingTail
        name.setPanelTextHelp(row.name, moon: moonDetails)
        content.addArrangedSubview(name)
        CacheDetailColumns.addMeterSpace(to: content, moonDetails: moonDetails, ratio: row.hitRatio)
        let (hit, input) = CacheDetailColumns.labels(hit: row.hitText, input: row.inputText, size: 11)
        if moonDetails, row.hitRatio != nil {
            hit.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            hit.textColor = .labelColor
        }
        content.addArrangedSubview(hit)
        content.addArrangedSubview(input)
        title = ""
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 5
        self.target = target
        self.action = action
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)
        ])
        if !moonDetails { toolTip = expanded ? "收起模型明细" : "展开模型明细" }
        setAccessibilityLabel("\(row.name)，\(row.hitText)，\(row.inputText)，\(expanded ? "收起" : "展开")模型明细")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            PanelMotion.tint(self, NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.18 : hovered ? 0.10 : 0))
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let parent = superview else { return super.hitTest(point) }
        return bounds.contains(convert(point, from: parent)) ? self : nil
    }

    func verifyHoverForPreview() -> Bool {
        updateTrackingAreas()
        hovered = true; updateLayer()
        let highlighted = layer?.backgroundColor?.alpha ?? 0
        hovered = false; updateLayer()
        let cleared = layer?.backgroundColor?.alpha ?? 0
        return highlighted > 0 && cleared == 0 && !trackingAreas.isEmpty
    }
}

/// 展开的嵌套模型行（v2）：次要样式，字体层级对齐本机用量展开明细行
///（TokenDetailRow modelDetail：名称 9pt / 数字 10pt secondary regular、上下 2pt 内边距），
/// 数字 monospacedDigits 右对齐；同模型跨源各自显示该源数字。
/// 缩进只作用名称列（10pt ≈「› 」字形前缀宽度）；数值两列与整体/来源行共用同一列缘
///（CacheDetailColumns 常量），不随缩进平移（v2.1 三行类型列缘对齐）。
private final class CacheModelRowView: NSView {
    var motionKey: String?
    init(row: UsagePanelModel.CacheRow, moonDetails: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        identifier = NSUserInterfaceItemIdentifier("kimi-cache-model-row")
        let content = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 8)
        let indent = NSView()
        indent.translatesAutoresizingMaskIntoConstraints = false
        indent.widthAnchor.constraint(equalToConstant: 10).isActive = true
        content.addArrangedSubview(indent)
        content.setCustomSpacing(0, after: indent)
        let name = PanelUI.label(row.name, size: moonDetails ? 10.5 : 9, color: .secondaryLabelColor, wrapping: false)
        name.lineBreakMode = .byTruncatingMiddle
        name.setPanelTextHelp(row.name, moon: moonDetails)
        content.addArrangedSubview(name)
        content.addArrangedSubview(PanelUI.spacer())
        let (hit, input) = CacheDetailColumns.labels(hit: row.hitText, input: row.inputText, size: 10)
        content.addArrangedSubview(hit)
        content.addArrangedSubview(input)
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)
        ])
        setAccessibilityLabel("\(row.name)，\(row.hitText)，\(row.inputText)")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 细占比条：分母为同周期同一快照的合并总量。
private final class ShareBarView: NSView, PanelMotionParticipant {
    private let fill = CALayer()
    func reveal(delay: TimeInterval) {
        guard window != nil, !visibleRect.isEmpty, ratio > 0 else { return }
        PanelMotion.animate(fill, "transform.scale.x", from: 0.12, to: 1,
                            duration: PanelMotion.move, key: "fill", delay: delay)
    }
    func finishMotion() { fill.removeAnimation(forKey: "fusion.fill") }
    private let color: NSColor
    private let moonDetails: Bool
    var ratio: CGFloat = 0 { didSet { needsLayout = true } }

    init(ratio: CGFloat, color: NSColor, moonDetails: Bool = false) {
        self.ratio = ratio
        self.color = color
        self.moonDetails = moonDetails
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        fill.anchorPoint = CGPoint(x: 0, y: 0.5)
        layer?.cornerRadius = moonDetails ? 2.5 : 3
        layer?.masksToBounds = true
        layer?.addSublayer(fill)
        heightAnchor.constraint(equalToConstant: moonDetails ? 5 : 6).isActive = true
        if moonDetails {
            setAccessibilityElement(false)
            fill.cornerRadius = 2.5
            fill.masksToBounds = true
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let track = moonDetails ? color : NSColor.labelColor
            self.layer?.backgroundColor = track.withAlphaComponent(moonDetails ? 0.14 : 0.12).cgColor
            self.fill.backgroundColor = self.color.withAlphaComponent(0.8).cgColor
        }
    }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.frame = NSRect(x: 0, y: 0, width: bounds.width * max(0, min(1, ratio)), height: bounds.height)
        CATransaction.commit()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// 占比条随行宽缩放，各行数字列对齐，窄面板也为 Power Tools 等名称留足空间。
/// 状态/输入/输出/占比入悬停与 VoiceOver（v0.4 规格）。
private final class ToolRowView: NSView {
    init(row: UsagePanelModel.ToolRow, moonDetails: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let main = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 4)
        let name = PanelUI.label(row.name, size: moonDetails ? 11.5 : 11, weight: .medium, wrapping: false)
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // 月相仅在工具名称上补充精确用量、读写状态和输入输出，不覆盖整行。
        name.toolTip = moonDetails ? row.supplementalDetail : row.name + "\n" + row.detail
        main.addArrangedSubview(name)
        main.addArrangedSubview(PanelUI.spacer())
        let bar = ShareBarView(ratio: CGFloat(row.share), color: moonDetails ? PanelAccent.codex.color : row.id.shareColor,
                               moonDetails: moonDetails)
        main.addArrangedSubview(bar)
        if moonDetails {
            // 工具行保留 90pt 名称区，剩余宽度分给标尺，长名称仍可悬停查看全名。
            bar.widthAnchor.constraint(equalTo: main.widthAnchor, constant: -204).isActive = true
            main.heightAnchor.constraint(greaterThanOrEqualToConstant: 21).isActive = true
        } else {
            bar.widthAnchor.constraint(equalTo: main.widthAnchor, multiplier: 0.16).isActive = true
        }
        let shareLabel = PanelUI.label(row.shareText, size: moonDetails ? 11 : 10,
            weight: moonDetails ? .semibold : .regular, color: moonDetails ? .labelColor : .secondaryLabelColor,
            wrapping: false, monospacedDigits: true)
        shareLabel.alignment = .right
        shareLabel.setContentHuggingPriority(.required, for: .horizontal)
        shareLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        shareLabel.widthAnchor.constraint(equalToConstant: 34).isActive = true
        if !moonDetails { main.addArrangedSubview(shareLabel) }
        let total = PanelUI.label(row.total, size: 11, weight: moonDetails ? .regular : .semibold,
                                  color: moonDetails ? .secondaryLabelColor : .labelColor,
                                  wrapping: false, monospacedDigits: true)
        total.alignment = .right
        total.setContentHuggingPriority(.required, for: .horizontal)
        total.setContentCompressionResistancePriority(.required, for: .horizontal)
        total.widthAnchor.constraint(equalToConstant: 64).isActive = true
        main.addArrangedSubview(total)
        if moonDetails { main.addArrangedSubview(shareLabel) }
        addSubview(main)
        PanelUI.pin(main, to: self)
        if !moonDetails { toolTip = row.detail }
        setAccessibilityLabel("\(row.name)，\(row.detail)")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
/// 文字与符号作为一组排版。按钮仍持有原生标题、焦点、快捷键和整块命中区，
/// 只有装饰符号可以单独旋转。避免 NSButtonCell 将尾图推到最右边。
private final class PanelSymbolButton: PanelActionButton {
    private let glyph = NSImageView()
    private let leading: Bool
    private let gap: CGFloat
    private let inset: CGFloat
    private let ink: CGRect
    private let symbolBounds: CGRect
    private let minimumWidth: CGFloat

    init(_ text: String, symbol: String, size: CGFloat, iconSize: CGFloat,
         color: NSColor, inset: CGFloat, leading: Bool = false, minimumWidth: CGFloat = 0) {
        self.minimumWidth = minimumWidth
        self.leading = leading
        self.inset = inset
        gap = text.isEmpty ? 0 : 5
        let caption = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: color])
        ink = text.isEmpty ? .zero : CTLineGetBoundsWithOptions(
            CTLineCreateWithAttributedString(caption), .useGlyphPathBounds)
        let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: iconSize, weight: .medium))
        symbolBounds = icon?.alignmentRect ?? .zero
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryChange)
        (cell as? NSButtonCell)?.highlightsBy = []
        cell?.wraps = false
        wantsLayer = true
        alignment = .center
        attributedTitle = caption
        glyph.image = icon
        glyph.contentTintColor = color
        glyph.setAccessibilityElement(false)
        glyph.wantsLayer = true
        addSubview(glyph)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    required init?(coder: NSCoder) { nil }

    private var span: CGFloat { ink.width + gap + symbolBounds.width }
    // 小号尾图的 alignmentRect 比可见墨迹向右多出约 2pt。整组补偿一半，保持字图间距。
    private var contentX: CGFloat { bounds.midX - span / 2 + (leading ? 0 : 1) }
    override var intrinsicContentSize: NSSize {
        NSSize(width: max(minimumWidth, ceil(span + 2 * inset)), height: 22)
    }
    override var firstBaselineOffsetFromTop: CGFloat { bounds.height / 2 + ink.midY }

    override func layout() {
        super.layout()
        let x = contentX + (leading ? 0 : ink.width + gap)
        let origin = NSPoint(x: x - symbolBounds.minX, y: bounds.midY - (glyph.image?.size.height ?? 0) / 2)
        glyph.frame = NSRect(origin: origin, size: glyph.image?.size ?? .zero)
    }

    override var acceptsFirstResponder: Bool { isEnabled }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 49 {
            if !event.isARepeat { performClick(nil) }
        } else { super.keyDown(with: event) }
    }

    override var wantsUpdateLayer: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        updateLayer()
        guard !ink.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: contentX + (leading ? symbolBounds.width + gap : 0),
                            y: bounds.midY)
        if isFlipped { context.scaleBy(x: 1, y: -1) }
        context.textMatrix = .identity
        context.textPosition = NSPoint(x: -ink.minX, y: -ink.midY)
        CTLineDraw(CTLineCreateWithAttributedString(attributedTitle), context)
    }

    private var turnOrigin = 0.0
    var activeTurn: (angle: Double, animation: CAAnimation)? {
        PanelMotion.activeTurn(of: glyph, origin: turnOrigin)
    }

    func resumeTurn(_ turn: (angle: Double, animation: CAAnimation)) {
        turnOrigin = turn.angle
        glyph.layer?.add(turn.animation, forKey: "fusion.turn")
    }

    func turnSymbol(from angle: Double, duration: TimeInterval) {
        turnOrigin = angle
        layoutSubtreeIfNeeded()
        PanelMotion.turn(glyph, from: angle, duration: duration)
    }
}

private final class PanelFooterView: NSView {
    init(model: UsagePanelModel, updateMessage: String?, refreshReceipt: String?, target: UsagePanelController) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 8)
        let meta = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 8)

        if target.canToggleMoonDetails {
            let more = PanelSymbolButton(target.showingMoonSummary ? "查看明细" : "收起明细",
                symbol: target.showingMoonSummary ? "chevron.down" : "chevron.up",
                size: 12.5, iconSize: 10, color: MoonDetailSection.ink, inset: 10, minimumWidth: 86)
            more.identifier = .init("PanelRole.footer.details")
            more.setAccessibilityExpanded(!target.showingMoonSummary)
            more.target = target
            more.action = #selector(UsagePanelController.toggleMoonDetails)
            more.widthAnchor.constraint(equalToConstant: more.intrinsicContentSize.width).isActive = true
            more.heightAnchor.constraint(equalToConstant: 28).isActive = true
            meta.addArrangedSubview(more)
        } else if !target.usesMoon {
            meta.addArrangedSubview(PanelActionButton.versionButton(model: model, target: target, moon: false))
        }
        meta.addArrangedSubview(PanelUI.spacer())

        // 仅显示 5 小时成功时间。月度可能走会员备援，成功时间独立。
        let details = target.showingMainPage ? model.readingDetails : []
        let updatedAt: NSTextField
        if model.loginRequired {
            updatedAt = PanelUI.label("未登录", size: 11, color: .secondaryLabelColor, wrapping: false)
        } else if let errorLine = model.fiveHourErrorLine, details.isEmpty || model.quotas.first?.usesReadingDetails != true {
            updatedAt = PanelUI.label("5 小时未更新", size: 11, color: RemainingColorTier.orange.color(), wrapping: false)
            if !target.showsMoonFailureDetails { updatedAt.toolTip = errorLine }
            else { updatedAt.setAccessibilityHelp(errorLine) }
        } else if let refreshReceipt, details.isEmpty {
            updatedAt = PanelUI.label(refreshReceipt, size: 11, color: .secondaryLabelColor, wrapping: false)
            updatedAt.setAccessibilityLabel(refreshReceipt)
            updatedAt.setPanelTextHelp(refreshReceipt, moon: target.usesMoon)
            updatedAt.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        } else if !model.quotaLastOKText.isEmpty {
            let text: String
            if model.refreshBusyVisible { text = "5H \(model.quotaLastOKText)" }
            else if details.isEmpty { text = "5 小时额度 \(model.quotaLastOKText) 更新" }
            else if model.quotas.first?.usesReadingDetails == true { text = "5H 上次 \(model.quotaLastOKText)" }
            else { text = "5H \(model.quotaLastOKText) 更新" }
            updatedAt = PanelUI.label(text, size: 11, color: .secondaryLabelColor, wrapping: false)
            let lastUpdate = "5 小时额度最后成功更新于 \(model.quotaLastOKText)"
            updatedAt.setPanelTextHelp(lastUpdate, moon: target.usesMoon)
            updatedAt.setAccessibilityLabel(lastUpdate)
        } else {
            updatedAt = PanelUI.label(details.isEmpty ? "—" : "", size: 11, color: .secondaryLabelColor, wrapping: false)
        }
        updatedAt.identifier = NSUserInterfaceItemIdentifier("PanelRole.footer.updatedAt")
        meta.addArrangedSubview(updatedAt)

        if !details.isEmpty {
            let expanded = target.showingFailures
            let button = PanelActionButton()
            button.identifier = .init("failureDetails")
            button.target = target
            button.action = #selector(UsagePanelController.toggleFailureDetails)
            button.isBordered = false
            button.title = ""
            button.image = NSImage(systemSymbolName: expanded ? "xmark.circle" : "exclamationmark.circle",
                                   accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
            button.imagePosition = .imageOnly
            button.contentTintColor = target.usesMoon && !expanded ? RemainingColorTier.orange.color() : KimiPanelMaterial.secondary
            button.setAccessibilityExpanded(expanded)
            button.setAccessibilityLabel(expanded ? "收起读取详情" : "查看读取详情")
            let help = details.joined(separator: "\n")
            button.setAccessibilityHelp(help)
            button.toolTip = expanded ? "收起读取详情" : help.count <= 100 ? help : "部分数据未更新，点按查看读取详情"
            button.wantsLayer = true
            button.layer?.cornerRadius = 10
            button.widthAnchor.constraint(equalToConstant: 22).isActive = true
            button.heightAnchor.constraint(equalToConstant: 24).isActive = true
            meta.setCustomSpacing(1, after: updatedAt)
            meta.addArrangedSubview(button)
            meta.setCustomSpacing(3, after: button)
        }

        // 数据刷新胶囊（右一，accentSubtle 13%/hover 22%）：⌘R 快捷键从 item 带过来；
        // 手动刷新立即禁点，超过延迟才显示「刷新中…」；自动轮询不置位。
        let iconOnly = target.usesMoon && !model.refreshBusyVisible
        let success = iconOnly && refreshReceipt != nil && details.isEmpty && !model.hasRefreshFailure
        let color = iconOnly ? (success ? NSColor.systemGreen :
            model.hasRefreshFailure ? RemainingColorTier.orange.color() : KimiPanelMaterial.secondary)
            : PanelAccent.codex.color
        let refresh = PanelSymbolButton(iconOnly ? "" : model.refreshBusyVisible ? "刷新中…" : "刷新",
            symbol: success ? "checkmark" : "arrow.clockwise", size: 12, iconSize: iconOnly ? 13 : 11,
            color: color, inset: iconOnly ? 4 : 11, leading: true)
        refresh.style = iconOnly ? .plain : .accentSubtle
        refresh.target = model.refreshItem.target
        refresh.action = model.refreshItem.action
        refresh.layer?.cornerRadius = iconOnly ? 10 : 14
        // 点击当帧即禁用；文案则由延迟 busy 位控制，快速完成不显示“刷新中…”。
        refresh.setAccessibilityLabel(model.refreshBusyVisible ? "刷新中" : "刷新额度和本机用量")
        refresh.toolTip = "刷新额度和本机用量（⌘R）"
        refresh.isEnabled = !model.refreshInFlight
        refresh.keyEquivalent = model.refreshItem.keyEquivalent
        refresh.keyEquivalentModifierMask = model.refreshItem.keyEquivalentModifierMask
        refresh.identifier = NSUserInterfaceItemIdentifier("PanelRole.footer.refresh")
        refresh.heightAnchor.constraint(equalToConstant: 28).isActive = true
        let refreshWidth = iconOnly ? 28 : refresh.intrinsicContentSize.width
        refresh.widthAnchor.constraint(equalToConstant: refreshWidth).isActive = true
        meta.addArrangedSubview(refresh)

        root.addArrangedSubview(meta)
        if let message = updateMessage {
            root.addArrangedSubview(PanelUI.label(message, size: 11, color: .secondaryLabelColor))
        }
        addSubview(root)
        PanelUI.pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}



// MARK: - App

/// 统一测试背板（仅 --visual-preview-backdrop / --visual-preview-background-test 创建）：
/// 固定 sRGB 高饱和斜条纹，不随系统强调色/外观变化，保证截图跨机器可比较；
/// solid 档完全不透，毛玻璃/液态玻璃会透出可辨底色。
final class PreviewBackdropView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        NSColor(srgbRed: 0.96, green: 0.95, blue: 0.93, alpha: 1).setFill()
        context.fill(bounds)
        let stripes: [NSColor] = [
            NSColor(srgbRed: 0.13, green: 0.62, blue: 0.59, alpha: 1),
            NSColor(srgbRed: 0.55, green: 0.36, blue: 0.90, alpha: 1),
            NSColor(srgbRed: 0.98, green: 0.62, blue: 0.18, alpha: 1),
            NSColor(srgbRed: 0.94, green: 0.35, blue: 0.55, alpha: 1),
            NSColor(srgbRed: 0.20, green: 0.47, blue: 0.95, alpha: 1),
            NSColor(srgbRed: 0.25, green: 0.72, blue: 0.40, alpha: 1)
        ]
        context.saveGState()
        context.translateBy(x: bounds.midX, y: bounds.midY)
        context.rotate(by: .pi / 6)
        let band: CGFloat = 34
        let diagonal = hypot(bounds.width, bounds.height)
        for (index, x) in stride(from: -diagonal, to: diagonal, by: band * 2).enumerated() {
            stripes[index % stripes.count].setFill()
            context.fill(NSRect(x: x, y: -diagonal, width: band, height: diagonal * 2))
        }
        context.restoreGState()
    }
}

/// 开机自启默认开决策（纯函数，--self-test 覆盖三态与托管签名表）。
/// plist 始终是真值（update.sh AGENT_PREF 语义同源，脚本不改）：存在 → 永不动；
/// 缺失且用户从未显式关闭 → 自动安装（默认开）；显式关闭过 → 尊重用户不重装。
enum LoginItemDecision {
    static let optedOutDefaultsKey = "login.item.optedOut"

    static func autoInstallNeeded(plistExists: Bool, optedOut: Bool) -> Bool {
        if plistExists { return false }
        return !optedOut
    }

    /// 当前进程是否由本 LaunchAgent job 拉起（launchd 托管判定，纯函数便于 --self-test）。
    /// 判定依据（2026-11-22 真机实测，部署实例与 `open -n` 探针进程对照）：
    /// - LaunchAgent job 拉起（登录 RunAtLoad / bootstrap）：ppid=1 且
    ///   XPC_SERVICE_NAME = job label 本名（"com.local.kimi-usage"）；
    /// - Finder/open 经 LaunchServices 拉起：ppid 同样为 1（getppid()==1 两条路径
    ///   无法区分，弃用），但 XPC_SERVICE_NAME = "application.<bundleid>.<实例号>"，
    ///   与本 label 不同；
    /// - 终端直启：无 XPC_SERVICE_NAME。
    /// 故按 XPC_SERVICE_NAME == label 精确判定；键缺失或值不同一律视为非托管，
    /// 调用方对非托管实例跳过 bootstrap——RunAtLoad 会让 bootstrap 立即 spawn 第二实例
    /// （双定时器/双扫描/CredStore 并发写回），仅写 plist 留待下次登录生效。
    static func isLaunchdManaged(xpcServiceName: String?, label: String) -> Bool {
        xpcServiceName == label
    }
}

/// LaunchAgent plist 写入辅助（可离线测试父目录自动创建，不触碰真实 ~/Library/LaunchAgents）。
enum LaunchAgentFiles {
    static func ensureParentDirectory(forFilePath path: String) throws {
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    static func writePlist(_ plist: [String: Any], to path: String) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try ensureParentDirectory(forFilePath: path)
        // 原子写：中断不留半截 XML（半截 plist 会让开机自启静默失效）
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let panelController = UsagePanelController()
    private let visualPreview = CommandLine.arguments.contains { $0.hasPrefix("--visual-preview") }
    private var previewRefreshCount = 0
    private var previewQuitCount = 0
    // 预览专用测试背板：--visual-preview-backdrop 时垫在面板后面，让透明/混合材质在截图中可辨；生产路径不创建。
    private var previewBackdropWindow: NSWindow?
    // 悬停显示状态面板（Sources/PanelHover.swift）：panelPresentedByHover 仅在 hover 打开
    // 且未 pin 时为真；点击图标、面板内点击、面板关闭任一者即复位
    private var panelHoverController: PanelHoverController?
    private var panelPresentedByHover = false
    /// --self-test 用：悬停接线契约（面板回调与控制器实例），生产路径不读。
    var panelHoverWiringForTest: (panel: UsagePanelController, hover: PanelHoverController?) {
        (panelController, panelHoverController)
    }
    /// --self-test 用：自启接线契约（勾选态与 plist 真值同源），生产路径不读。
    var loginItemWiringForTest: (menuState: Bool, plistExists: Bool) {
        (panelController.loginItemMenuStateProvider?() ?? false, isLoginItemEnabled())
    }
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var updateTimer: Timer?
    private var usage = UsageData()
    private let refreshGate = RefreshGate()
    private let launchAgentLabel = "com.local.kimi-usage"
    private let loginItemQueue = DispatchQueue(label: "KimiUsage.LoginItem", qos: .utility)
    private let loginItemSeqLock = NSLock()
    private var loginItemOpSeq = 0
    // 状态栏底色随全屏进出/深浅模式翻转时，KVO 触发按新外观重画（否则浅色栏上残留白色余量文字）；
    // setImage 也会再次触发 KVO 通知，用明暗主题快照去重防止 renderBar↔KVO 反馈循环。
    // 菜单栏可因深色壁纸、双屏或全屏而与 App 外观合法地不同，不能用 App 外观覆盖菜单栏。
    // 每 5s 对账，不一致时仅重建不缓存的动态颜色图片，不切换 isVisible、不钉死绘制外观。
    private var statusItemAppearanceObs: NSKeyValueObservation?
    private var barThemeDark: Bool?
    private struct BarRenderKey: Equatable {
        let line1: StackImage.Line
        let line2: StackImage.Line
        let dark: Bool
    }
    private var lastBarRenderKey: BarRenderKey?
    private var appearancePollTimer: Timer?
    private var updateProgressObserver: NSObjectProtocol?
    private var updateProgressWasActive = false
    // 慢轮本地扫描产物派生缓存：10s 快轮不重扫 token，若快照代际、日历日键与覆盖状态均未变，
    // 两个来源过期状态也未变时复用四张统计卡，避免每 10s 重复遍历日历与模型明细。
    private struct TokenSectionsCacheKey: Equatable {
        let version: Int
        let dayKey: String
        let coverageOK: Bool
        let workStale: Bool
        let cliStale: Bool
    }
    private var tokenSnapshotVersion = 0
    private var cachedTokenSections: (key: TokenSectionsCacheKey,
                                      usage: UsagePanelModel.TokenSection,
                                      brief: UsagePanelModel.BriefSection,
                                      tools: UsagePanelModel.ToolsSection,
                                      cache: UsagePanelModel.CacheSection)?
    // status.json 内容指纹（剔除心跳时间）与心跳写盘策略：内容未变时跳过磁盘写与日志，
    // 仅按 60s 心跳降频写一次（渲染每 10s 一次，稳定状态多为重复内容）
    private var lastStatusContentPayload: Data?
    private var statusWritePolicy = StatusWritePolicy(heartbeatInterval: 60)
    // 月度额度回顾：非预览路径创建生产协调器（root 为 Application Support/KimiUsage/quota-history，
    // writer 复用 AtomicJSONFile）；预览只注入固定内存快照，绝不创建真实历史仓库。
    // 账号变化时清空旧 UI、递增代际并按 Code key 重新激活历史。同账号快轮不重复加载。
    private var historyCoordinator: QuotaCycleCoordinator?
    private var historySnapshot = QuotaCycleSnapshot(loaded: true, closed: [], current: nil,
                                                     pendingTransition: nil, persistenceFailed: false)
    private var accountScope = AccountScope()
    private var lastMonthSuccessAt: Date? {
        get { usage.monthObservedAt }
        set { usage.monthObservedAt = newValue }
    }
    private var lastFiveHourSuccessAt: Date?
    private var lastSevenDaySuccessAt: Date?
    private var workTokensLastSuccessAt: Date?
    private var cliTokensLastSuccessAt: Date?
    private var lastAttemptAt = Date()
    private var lastSlowAttemptAt: Date?
    private var retryAccountOnRead = false
    // 只有首次自动查询短暂失败且旧余额可信时延后一轮标记，原始异常仍可查看。
    private var deferFiveHourBadge = false
    private var deferMonthBadge = false
    private var scanStatistics: () -> TokenAggregator.BothStats = { TokenAggregator.aggregateBothDetailed() }
    // 手动刷新在飞位（底栏「刷新中…」状态源）：手动触发可能先排队等待在飞自动轮询
    // 完成（RefreshGate.queuedManual），在飞窗口跨多个闸门周期，无法从闸门 busy 位直接
    // 派生（自动轮询同样持有闸门，会误伤「自动不置位」约束），故显式跟踪；
    // manualRefreshReset 为 20s 兜底，网络悬挂时强制清位，按钮不永久卡死。
    private var manualRefreshState = KimiManualRefreshState()
    private var manualRefreshInFlight: Bool { manualRefreshState.isActive }
    private var manualRefreshBusyVisible: Bool { manualRefreshState.showsBusy }
    private var manualRefreshReset: DispatchWorkItem?
    private var manualRefreshBusyDelay: DispatchWorkItem?
    // 数据过期阈值：额度 10 分钟、token 统计 30 分钟——超过该时长未成功刷新即在 UI 标 ⚠️
    private let quotaStaleAfter: TimeInterval = 600
    private let tokensStaleAfter: TimeInterval = 1800

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSLog("[KimiUsage] launched, creating status item")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.isVisible = true
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        installPanelHover()
        panelController.onCheckUpdate = { [weak self] in self?.manualUpdateCheck() }
        panelController.onConfirmUpdate = { [weak self] tag, notes in self?.startConfirmedUpdate(tag: tag, notes: notes) }
        // ⚙ 菜单退出项（⌘Q）与面板窗口 ⌘Q 兜底：语义在宿主，preview 计数路径共用（onQuit 内分流）
        panelController.quitItemHandler = { [weak self] in self?.onQuit() }
        panelController.onQuitRequest = { [weak self] in self?.onQuit() }
        if visualPreview { configureVisualPreview(); return }
        panelController.loadDesign(.load())
        AnonymousStats.activeAtLaunch()
        autoInstallLoginItemIfNeeded()
        setupQuotaHistory()
        rebuildMenu()
        renderBar()
        // 面板内更新进度：状态翻转时重建内容（按钮↔进度行），进度百分比由进度行自刷；
        // 菜单栏 toolTip 同步更新状态，面板关闭时更新也在后台继续
        updateProgressObserver = NotificationCenter.default.addObserver(
            forName: UpdateProgressController.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.updateProgressDidChange() }
        refresh(manual: true)
        attachBarAppearanceObserver()
        appearancePollTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.reconcileBarAppearance()
        }
        appearancePollTimer?.tolerance = 1
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        timer?.tolerance = 3
        // 更新检查：启动 20 秒后首查（避开启动网络高峰），此后每 30 分钟；
        // 打开菜单也会触发一次（同一 interval 节流，不增加请求频率）
        updateTimer = Timer.scheduledTimer(withTimeInterval: UpdateCheck.interval, repeats: true) { [weak self] _ in
            self?.checkForUpdate()
        }
        updateTimer?.tolerance = 60
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.checkForUpdate() }
    }

    /// 生产历史协调器：凭据作用域分区持久化订阅月额度周期。历史回调切主线程，
    /// 只更新 typed 快照并 rebuildMenu()——不 renderBar()/writeStatus()，避免无关诊断写入。
    private func setupQuotaHistory() {
        let root = URL(fileURLWithPath: NSHomeDirectory()
            + "/Library/Application Support/KimiUsage/quota-history", isDirectory: true)
        let coordinator = QuotaCycleCoordinator(root: root, writer: { data, url in
            try AtomicJSONFile.replace(data, at: url.path, mode: 0o600)
        }, deliver: { [weak self] snapshot in
            DispatchQueue.main.async {
                guard let self else { return }
                // 竞态防护：协调器交付时本轮可能已切到新凭据作用域（generation 已递增、
                // UI 已清空），这个迟到闭包不得用旧作用域快照覆盖新 UI——按代际丢弃。
                guard snapshot.generation == self.accountScope.generation else { return }
                self.historySnapshot = snapshot
                self.rebuildMenu()
            }
        })
        historyCoordinator = coordinator
    }

    /// Reconcile on the main thread before starting a round and before accepting callbacks.
    /// An unreadable configuration is transient; retain displayed data and retry on the next tick.
    private func reconcileAccount() -> (Credentials?, Bool) {
        guard let cred = CredStore.readSnapshot(at: Fetcher.configPathOverride ?? CredStore.configPath) else {
            retryAccountOnRead = true
            deferFiveHourBadge = false
            deferMonthBadge = false
            let message = accountScope.credentials == nil
                ? "无法读取登录配置，请打开并登录 Kimi 桌面端"
                : "暂时无法读取登录配置，将自动重试"
            usage.fiveHourError = message; usage.monthError = message
            if usage.sevenDayUsed != nil { usage.sevenDayError = message }
            return (nil, false)
        }
        guard accountScope.reconcile(cred) else { return (cred, false) }
        refreshGate.reset()
        usage.clearAccountData()
        deferFiveHourBadge = false
        deferMonthBadge = false
        lastFiveHourSuccessAt = nil; lastSevenDaySuccessAt = nil; lastMonthSuccessAt = nil
        lastSlowAttemptAt = nil
        lastStatusContentPayload = nil
        historySnapshot = cred.codeApiKey == nil
            ? QuotaCycleSnapshot(loaded: true, closed: [], current: nil,
                                 pendingTransition: nil, generation: accountScope.generation, persistenceFailed: false)
            : .inactive
        panelController.resetQuotaHistoryBrowsing()
        // History is partitioned by Code key, independent of web-token rotation.
        if let key = cred.codeApiKey {
            historyCoordinator?.activate(apiKey: key, generation: accountScope.generation)
        }
        updateUI()
        return (cred, true)
    }

    private func validateAccountRound(_ generation: Int) -> Bool {
        guard generation == accountScope.generation else { return false }
        let (snapshot, changed) = reconcileAccount()
        if changed { refresh() }
        return snapshot != nil && !changed && generation == accountScope.generation
    }

    // 额度每 10s 刷新；作用域改变时立即启动完整新轮，不等待旧请求。
    private func refresh(manual: Bool = false) {
        let (cred, changed) = reconcileAccount()
        let started = refreshGate.begin(manual: manual)
        if manual { setManualRefreshInFlight(true) }
        guard started else { return }
        let now = Date()
        let includeSlow = changed || (cred != nil && retryAccountOnRead)
            || RefreshSchedule.shouldRunSlow(manual: manual, lastAttempt: lastSlowAttemptAt, now: now)
        if cred != nil && includeSlow { retryAccountOnRead = false }
        performRefresh(includeSlow: includeSlow, manual: manual, cred: cred, generation: accountScope.generation)
    }

    /// 请求受理与忙碌提示分离。自动轮询后的排队手动轮共用同一受理状态。
    private func setManualRefreshInFlight(_ active: Bool) {
        if active {
            guard manualRefreshState.begin() else { return }
            let busy = DispatchWorkItem { [weak self] in
                guard let self, self.manualRefreshState.delayElapsed() else { return }
                self.rebuildMenu()
            }
            manualRefreshBusyDelay = busy
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: busy)
            let reset = DispatchWorkItem { [weak self] in
                guard let self, self.manualRefreshInFlight else { return }
                self.panelController.invalidateRefreshFeedback()
                self.setManualRefreshInFlight(false)
            }
            manualRefreshReset = reset
            DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: reset)
        } else {
            guard manualRefreshInFlight else { return }
            manualRefreshBusyDelay?.cancel()
            manualRefreshBusyDelay = nil
            manualRefreshReset?.cancel()
            manualRefreshReset = nil
            _ = manualRefreshState.finish()
        }
        rebuildMenu()
    }

    // 本轮所有来源都汇合到一份结果；merged 的每个字段（主线程直写与网络回调）
    // 都在同一把 mergeLock 下写，group.leave 前先解锁。
    private func performRefresh(includeSlow: Bool, manual: Bool, cred: Credentials?, generation: Int) {
        lastAttemptAt = Date()
        if includeSlow { lastSlowAttemptAt = lastAttemptAt }
        updateUI()
        var merged = UsageData()
        let group = DispatchGroup()
        let quotaGroup = DispatchGroup()
        let mergeLock = NSLock()
        func mutateMerged(_ body: (inout UsageData) -> Void) {
            mergeLock.lock(); body(&merged); mergeLock.unlock()
        }

        if let key = cred?.codeApiKey, !key.isEmpty {
            // 请求前捕获本轮请求起点与凭据代际；样本只用本轮响应自身值构造，
            // 不等待慢轮、不回读 merged 旧值。
            let requestStartedAt = Date()
            group.enter()
            quotaGroup.enter()
            Fetcher.fetchCodeUsage(apiKey: key) { [weak self] r in
                let observedAt = Date()
                mutateMerged { $0.applyCodeUsage(r, at: observedAt) }
                // 只用本次 Code 的共享月度原始读数，不把 Web 备援或缓存写入此密钥的历史。
                if let sample = QuotaObservation.accepted(
                    requestStartedAt: requestStartedAt, observedAt: observedAt,
                    usedRatio: r.monthUsed, reset: r.monthReset, error: r.monthError) {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.validateAccountRound(generation) else { return }
                        self.historyCoordinator?.observe(sample, apiKey: key, generation: generation)
                    }
                }
                quotaGroup.leave()
                group.leave()
            }
        } else {
            mutateMerged {
                $0.fiveHourError = "未找到 Kimi Code API Key，请打开并登录 Kimi 桌面端"
                $0.monthError = $0.fiveHourError
            }
        }

        // 两个额度一起显示，无需等待会员接口或本地扫描。
        quotaGroup.notify(queue: .main) { [weak self] in
            guard let self, cred != nil, self.validateAccountRound(generation) else { return }
            mergeLock.lock()
            let round = merged
            mergeLock.unlock()
            let retry = round.transientCodeFailure && !manual && !self.manualRefreshInFlight
            self.deferFiveHourBadge = retry && self.usage.fiveHourError == nil
            // 慢轮若另查会员接口，月度最终可能是登录或周期不一致问题，不能用 Code 网络错误遮住。
            self.deferMonthBadge = retry && self.usage.monthError == nil && self.usage.monthSource == .code
                && (!includeSlow || cred?.webToken == nil)
            // 到达时已过期的窗口不推进成功时间，也不能挤掉尚在有效期内的新周期。
            if let five = round.fiveHourUsed, let observed = round.codeObservedAt,
               round.fiveHourError == nil || (self.usage.fiveHourReset ?? .distantPast) <= observed {
                self.usage.fiveHourUsed = five
                self.usage.fiveHourReset = round.fiveHourReset
                if round.fiveHourError == nil { self.lastFiveHourSuccessAt = observed }
            }
            self.usage.fiveHourError = round.fiveHourError
            if let seven = round.sevenDayUsed, let observed = round.codeObservedAt,
               round.sevenDayError == nil || (self.usage.sevenDayReset ?? .distantPast) <= observed {
                self.usage.sevenDayUsed = seven
                self.usage.sevenDayReset = round.sevenDayReset
                self.usage.sevenDayError = round.sevenDayError
                if round.sevenDayError == nil { self.lastSevenDaySuccessAt = observed }
            } else if round.sevenDayError == nil && (round.fiveHourUsed != nil || round.monthSource == .code) {
                // 明确返回新套餐时，旧周窗口连同成功时间一起退场。整次请求失败则保留上次读数。
                self.usage.sevenDayUsed = nil
                self.usage.sevenDayReset = nil
                self.usage.sevenDayError = nil
                self.lastSevenDaySuccessAt = nil
            } else if self.usage.sevenDayUsed != nil {
                self.usage.sevenDayError = round.sevenDayError ?? round.fiveHourError
            }
            if round.monthSource == .code || !includeSlow {
                self.usage.acceptMonth(round, includeWeb: false)
            }
            self.updateUI()
        }

        // 月度与账号共用本轮凭据快照；401 续期在 refreshWebToken 内部重新读取最新配置，安全逻辑不变
        let webToken = cred?.webToken
        if includeSlow, let token = webToken {
            group.enter()
            Fetcher.fetchMonthUsageWithRetry(webToken: token) { r in
                // 套餐信息始终读取，会员月度仅在本轮 Code 缺值时补位。
                mutateMerged { $0.applyMonthUsage(r) }
                group.leave()
            }

            group.enter()
            Fetcher.fetchKimiAccountWithRetry(webToken: token) { name, phone, error in
                if error == nil {
                    mutateMerged {
                        $0.accountRead = true
                        $0.accountName = name
                        $0.accountPhone = phone
                    }
                }
                group.leave()
            }
        } else if includeSlow {
            mutateMerged {
                $0.applyMonthUsage(UsageData(monthError: "未检测到 Kimi 网页登录态，请打开并登录 Kimi 桌面端"))
            }
        }

        var statistics: TokenAggregator.BothStats?
        if includeSlow {
            group.enter()
            let scan = scanStatistics
            DispatchQueue.global(qos: .utility).async {
                let result = scan()
                mergeLock.lock(); statistics = result; mergeLock.unlock()
                group.leave()
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            let accepted = self.validateAccountRound(generation) && cred != nil
            // 核对配置本身可能触发换号。旧回调绝不能结束新一轮的闸门。
            guard generation == self.accountScope.generation else { return }
            defer {
                self.updateUI()
                if self.refreshGate.finish() {
                    self.refreshGate.reset()
                    self.refresh(manual: true)
                } else { self.setManualRefreshInFlight(false) }
            }
            let completedAt = Date()
            mergeLock.lock()
            let merged = merged
            let deviceStats = statistics
            mergeLock.unlock()
            // 本地扫描不依赖登录态。配置瞬时不可读时只接收设备数据，
            // 保留旧账号值，下一次可读轮立即补查月度和账号。
            if let deviceStats {
                self.workTokensLastSuccessAt = DataFreshness.updated(self.workTokensLastSuccessAt,
                    succeeded: deviceStats.workError == nil, at: completedAt)
                self.cliTokensLastSuccessAt = DataFreshness.updated(self.cliTokensLastSuccessAt,
                    succeeded: deviceStats.cliError == nil, at: completedAt)
                self.tokenSnapshotVersion += 1
                self.usage.applyStatistics(deviceStats)
            }
            guard accepted, includeSlow else { return }
            // 快轮的值与时间戳原样保留。Web 备援成功时间同样取自网络回调。
            if merged.monthSource != .code { self.usage.acceptMonth(merged, includeWeb: true) }
            self.usage.acceptSubscription(merged, signedIn: webToken != nil)
            // 失败才保留旧资料。登出或成功缺少字段时清空，避免新昵称搭配旧手机号。
            if webToken == nil || merged.accountRead {
                self.usage.accountName = merged.accountName
                self.usage.accountPhone = merged.accountPhone
            }
        }
    }

    private func updateUI() {
        guard statusItem != nil else { return } // 离线测试驱动刷新时不创建菜单栏或写状态文件。
        renderBar()
        rebuildMenu()
    }

    // MARK: 悬停显示状态面板（Sources/PanelHover.swift）

    /// 悬停控制器安装：闭包注入 + 按环境决定初始开关。
    /// preview 进程仅在 --visual-preview-hover-test 启用，其余 GUI 回归不受真实鼠标驻留干扰。
    /// internal：--self-test 直调同一条装配路径断言接线契约（与 showCardSettings 同款约定）；
    /// 自检环境无状态栏按钮，控制器降级安装（真实图标 tracking 只在 GUI 进程生效）。
    func installPanelHover() {
        panelHoverController = PanelHoverController(iconView: statusItem?.button)
        guard let hover = panelHoverController else { return }
        hover.isPanelShown = { [weak self] in self?.panelController.isOpen ?? false }
        hover.presentedByHover = { [weak self] in self?.panelPresentedByHover ?? false }
        hover.statusItemFrame = { [weak self] in self?.statusItemButtonScreenFrame() }
        hover.panelFrame = { [weak self] in self?.panelController.panelWindowFrameForHover }
        hover.panelView = { [weak self] in self?.panelController.hoverPanelView }
        hover.performShow = { [weak self] in self?.openPanel(byHover: true) }
        hover.performHide = { [weak self] in self?.panelController.close() }
        hover.onLeaving = { [weak self] in self?.panelController.setHoverLeaving($0) }
        // 面板内点击即固定为常开（hover 呈现语义）；图标点击由 togglePanel 分派
        panelController.onPanelBodyClick = { [weak self] in
            self?.panelPresentedByHover = false
            self?.panelHoverController?.cancelPending()
        }
        // 面板关闭复位呈现标记并丢弃未决转换（popoverDidClose → onClose）
        panelController.onClose = { [weak self] in
            self?.panelPresentedByHover = false
            self?.panelHoverController?.panelDidClose()
        }
        // 菜单与翻转动作读取同一运行态，预览也能验证父子联动而不改真实偏好。
        panelController.hoverPanelMenuStateProvider = { [weak hover] in hover?.isEnabled ?? PanelHoverPreference.load() }
        panelController.hoverPanelToggleHandler = { [weak self] in self?.toggleHoverPanel() }
        // ⚙ 菜单自启项：勾选态与 plist 真值同源（preview 一律未勾选），
        // 翻转走 onToggleLogin（plist 真值 + opt-out 记忆）；launchctl 操作绝不进测试进程
        panelController.loginItemMenuStateProvider = { [weak self] in
            guard let self else { return false }
            return !self.visualPreview && self.isLoginItemEnabled()
        }
        panelController.loginItemToggleHandler = { [weak self] in self?.onToggleLogin() }
        let enabled = visualPreview
            ? CommandLine.arguments.contains("--visual-preview-hover-test")
            : PanelHoverPreference.load()
        if enabled { hover.setEnabled(true) }
    }

    /// 状态栏图标的屏幕矩形（悬停几何与点击判定的共用基准）；两行堆叠图宽度可变，必须实时取。
    private func statusItemButtonScreenFrame() -> NSRect? {
        guard let item = statusItem, let button = item.button, let window = button.window else { return nil }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        return frame.width > 0 && frame.height > 0 ? frame : nil
    }

    @objc private func togglePanel() {
        if panelController.isOpen {
            // hover 打开且未固定：首次点击转常开（pin，Status Trio 语义，防误关），不关闭
            if panelPresentedByHover {
                panelPresentedByHover = false
                panelController.pinPreview(restoreReading: true)
                panelHoverController?.cancelPending()
                return
            }
            panelController.close()
            return
        }
        openPanel(byHover: false)
    }

    /// 打开面板。hover 打开与点击打开共用全路径（打开即最新、门控去重的刷新与更新检查），
    /// 仅来源标记与 panelPresentedByHover 语义不同。
    private func openPanel(byHover: Bool) {
        guard let button = statusItem.button else { return }
        panelPresentedByHover = byHover
        panelController.presentedByHover = byHover
        if !visualPreview {
            refresh()
            checkForUpdate()
        }
        panelController.show(anchoredTo: button)
        panelHoverController?.installPanelTrackingIfNeeded()
    }

    /// ⚙ 菜单悬停开关翻转：运行时状态以控制器为准；生产同步落盘偏好，
    /// 所有 --visual-preview* 进程不写真实 UserDefaults（previewSuppressesPersistence 已统一置位）。
    private func toggleHoverPanel() {
        let next = !(panelHoverController?.isEnabled ?? PanelHoverPreference.load())
        if !panelController.previewSuppressesPersistence { PanelHoverPreference.save(next) }
        panelHoverController?.setEnabled(next)
    }

    // 过期判定：距最后成功超过阈值即过期；有数据但 lastOK 为 nil（异常情况）也视为过期。
    // 无数据不算过期——菜单里本就显示"暂无数据"，无需再标注。
    private func isStale(_ lastOK: Date?, hasData: Bool, after: TimeInterval) -> Bool {
        DataFreshness.isStale(lastSuccess: lastOK, hasData: hasData, now: Date(), after: after)
    }
    private var fiveHourStale: Bool { isStale(lastFiveHourSuccessAt, hasData: usage.fiveHourUsed != nil, after: quotaStaleAfter) }
    private var sevenDayStale: Bool { isStale(lastSevenDaySuccessAt, hasData: usage.sevenDayUsed != nil, after: quotaStaleAfter) }
    private var monthStale: Bool { isStale(lastMonthSuccessAt, hasData: usage.monthUsed != nil, after: quotaStaleAfter) }
    private var tokensStale: Bool {
        isStale(workTokensLastSuccessAt, hasData: usage.scanCompleted, after: tokensStaleAfter)
    }
    private var cliTokensStale: Bool {
        isStale(cliTokensLastSuccessAt, hasData: usage.scanCompleted, after: tokensStaleAfter)
    }

    // 菜单栏显示：5H / 1M 两行堆叠（显示余额）；数据过期或 reset 已到时加统一 ⚠ 前缀。
    // reset 已到的窗口显示 --，不沿用旧百分比；token 组无菜单栏行，仅在下拉菜单标注。
    private func attachBarAppearanceObserver() {
        statusItemAppearanceObs = statusItem.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.renderBarIfThemeChanged() }
        }
    }

    private func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// 外观不一致既可能是按钮粘滞，也可能是深色壁纸或双屏的正常状态（合法常态）。
    /// 一律走快照去重：主题真变了才重画；无变化时不重建图片、不写 status.json，
    /// 否则外观长期不一致的机器上会每 5s 重画一次形成死循环。
    private func reconcileBarAppearance() {
        renderBarIfThemeChanged()
    }

    /// 仅当按钮解析出的明暗主题与上次渲染快照不同时才重画（防止 setImage↔KVO 循环）
    private func renderBarIfThemeChanged() {
        guard let button = statusItem.button else { return }
        let dark = isDark(button.effectiveAppearance)
        guard dark != barThemeDark else { return }
        renderBar()
    }

    /// 进度行自己刷新文本与百分比；这里只在「进行中」状态翻转时重建面板内容（按钮↔进度行），
    /// 并刷新菜单栏 toolTip。失败时面板若开着，额外给一条可重试的提示。
    private func updateProgressDidChange() {
        let active = UpdateProgressController.shared.isActive
        if active != updateProgressWasActive {
            updateProgressWasActive = active
            rebuildMenu()
            if !active, UpdateProgressController.shared.phase == .failed {
                panelController.setUpdateMessage("更新失败，详见弹窗提示", dismissAfter: 8)
            }
        }
        renderBar()
    }

    private func renderBar() {
        let now = Date()
        let fiveHourResetElapsed = StackImage.resetElapsed(usage.fiveHourReset, now: now)
        let monthResetElapsed = StackImage.resetElapsed(usage.monthReset, now: now)
        let line1 = StackImage.Line.quota(label: "5H", used: usage.fiveHourUsed,
            stale: fiveHourStale, reset: usage.fiveHourReset, now: now, error: usage.fiveHourError,
            quietRetry: deferFiveHourBadge, paceDuration: QuotaPace.fiveHourDuration,
            monthlyHistory: historySnapshot, lastOK: lastFiveHourSuccessAt)
        let line2 = StackImage.Line.quota(label: "1M", used: usage.monthUsed,
            stale: monthStale, reset: usage.monthReset, now: now, error: usage.monthError,
            quietRetry: deferMonthBadge, paceDuration: QuotaPace.monthDuration,
            monthlyHistory: historySnapshot, lastOK: lastMonthSuccessAt)
        let appearance = statusItem.button?.effectiveAppearance ?? NSApp.effectiveAppearance
        let dark = isDark(appearance)
        barThemeDark = dark
        let renderKey = BarRenderKey(line1: line1, line2: line2, dark: dark)
        if renderKey != lastBarRenderKey || statusItem.button?.image == nil {
            statusItem.button?.image = StackImage.make(line1: line1, line2: line2)
            statusItem.button?.title = ""
            lastBarRenderKey = renderKey
        }
        // toolTip 显示最后成功时间而非渲染时间：断网时能直接看出数据有多旧
        statusItem.button?.toolTip = "Kimi 余额 · 5H成功 \(Fmt.lastOK(lastFiveHourSuccessAt))"
            + " · 月度成功 \(Fmt.lastOK(lastMonthSuccessAt)) · Work扫描成功 \(Fmt.lastOK(workTokensLastSuccessAt))"
            + " · API扫描成功 \(Fmt.lastOK(cliTokensLastSuccessAt))"
        if UpdateProgressController.shared.isActive {
            statusItem.button?.toolTip = (statusItem.button?.toolTip ?? "")
                + " · \(UpdateProgressController.shared.statusLine)"
        }
        // VoiceOver 读出两组额度剩余与过期状态；toolTip 不是 accessibility label，必须显式设置。
        // 已到 reset 的窗口明确播报旧比例失效，不把 "--" 误读成新的零额度。
        var spokenParts = ["Kimi 用量",
            fiveHourResetElapsed ? "5 小时已到重置时间，旧剩余比例已失效" : "5 小时剩余 \(line1.value)",
            monthResetElapsed ? "月度已到重置时间，旧剩余比例已失效" : "月度剩余 \(line2.value)"]
        let failedWindows = [(usage.fiveHourError, "5 小时"), (usage.monthError, "月度")]
            .compactMap { $0.0 == nil ? nil : $0.1 }
        if !failedWindows.isEmpty {
            let warning = failedWindows.joined(separator: "、") + "未更新"
            spokenParts.append(warning)
            statusItem.button?.toolTip = warning + " · " + (statusItem.button?.toolTip ?? "")
        }
        if fiveHourStale { spokenParts.append("5 小时额度数据已过期") }
        if monthStale { spokenParts.append("月度额度数据已过期") }
        if UpdateProgressController.shared.isActive { spokenParts.append(UpdateProgressController.shared.statusLine) }
        statusItem.button?.setAccessibilityLabel(spokenParts.joined(separator: "，"))
        if !visualPreview { writeStatus(line1: "\(line1.label) \(line1.value)", line2: "\(line2.label) \(line2.value)", now: now) }
    }

    // 自诊断：把渲染内容和状态项可见性写到本地，便于排查
    private func writeStatus(line1: String, line2: String, now: Date) {
        let monthStatus: [String: Any] = [
            "remaining": UsageNumber.remaining(usage.monthUsed, reset: usage.monthReset, now: now) ?? -1.0,
            "source": usage.monthSource?.rawValue ?? "",
            "resetAt": usage.monthReset.map { Fmt.iso8601.string(from: $0) } ?? "",
            "error": usage.monthError ?? "",
            "lastSuccessAt": lastMonthSuccessAt.map { Fmt.iso8601.string(from: $0) } ?? ""
        ]
        // 先构造不含 lastAttemptAt 的内容字典并比对指纹；内容未变且心跳未到期时直接跳过全量序列化与写盘。
        var contentInfo: [String: Any] = [
            "line1": line1,
            "line2": line2,
            "version": BuildInfo.version,
            "planName": usage.planName ?? "",
            "accountName": usage.accountName ?? "",
            "accountPhone": usage.accountPhone ?? "",
            "updateAvailable": UpdateChecker.shared.available,
            "lastSuccessAt": [
                "fiveHour": lastFiveHourSuccessAt.map { Fmt.iso8601.string(from: $0) } ?? "",
                "month": lastMonthSuccessAt.map { Fmt.iso8601.string(from: $0) } ?? "",
                "workTokens": workTokensLastSuccessAt.map { Fmt.iso8601.string(from: $0) } ?? "",
                "cliTokens": cliTokensLastSuccessAt.map { Fmt.iso8601.string(from: $0) } ?? ""
            ],
            "errors": [
                "fiveHour": usage.fiveHourError ?? "",
                "month": usage.monthError ?? "",
                "workTokens": usage.workTokensError ?? "",
                "cliTokens": usage.cliTokensError ?? ""
            ],
            "failedFiles": [
                "workTokens": usage.workTokensFailedFiles,
                "cliTokens": usage.cliTokensFailedFiles
            ],
            "fiveHourStale": fiveHourStale,
            "monthStale": monthStale,
            "tokensStale": tokensStale,
            "cliTokensStale": cliTokensStale,
            "month": monthStatus,
            "imageSize": [
                "w": statusItem.button?.image?.size.width ?? -1,
                "h": statusItem.button?.image?.size.height ?? -1
            ]
        ]
        if let weekly = usage.sevenDayUsed {
            contentInfo["sevenDay"] = [
                "remaining": UsageNumber.remaining(weekly, reset: usage.sevenDayReset, now: now) ?? -1.0,
                "stale": sevenDayStale,
                "error": usage.sevenDayError ?? "",
                "lastSuccessAt": lastSevenDaySuccessAt.map { Fmt.iso8601.string(from: $0) } ?? ""
            ] as [String: Any]
        }
        if let button = statusItem.button, let win = button.window {
            let f = button.convert(button.bounds, to: nil)
            let sf = win.convertToScreen(f)
            contentInfo["buttonScreenFrame"] = ["x": sf.origin.x, "y": sf.origin.y,
                                                "w": sf.size.width, "h": sf.size.height]
            contentInfo["windowVisible"] = win.isVisible
            contentInfo["windowOnActiveSpace"] = win.isOnActiveSpace
            var screens: [[String: Double]] = []
            for s in NSScreen.screens {
                screens.append(["x": s.frame.origin.x, "y": s.frame.origin.y,
                                "w": s.frame.size.width, "h": s.frame.size.height])
            }
            contentInfo["screens"] = screens
        } else {
            contentInfo["windowVisible"] = false
        }
        guard let contentPayload = try? StatusWritePolicy.fingerprint(contentInfo) else { return }
        let contentChanged = contentPayload != lastStatusContentPayload
        guard statusWritePolicy.shouldWrite(contentChanged: contentChanged, now: now) else { return }
        var info = contentInfo
        info["lastAttemptAt"] = Fmt.iso8601.string(from: lastAttemptAt)
        guard let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) else { return }
        let dir = NSHomeDirectory() + "/Library/Application Support/KimiUsage"
        do {
            // 0600 原子写：status.json 含账号昵称/打码手机号等 PII，避免 0644 可被其他本地用户读取与半写状态
            try AtomicJSONFile.replace(data, at: dir + "/status.json", mode: 0o600)
            // 只有写盘成功才推进心跳与内容指纹；失败时下轮仍会补写。
            statusWritePolicy.didWrite(at: now)
            if contentChanged {
                NSLog("[KimiUsage] rendered %@ / %@", line1, line2)
                lastStatusContentPayload = contentPayload
            } else {
                NSLog("[KimiUsage] status heartbeat written")
            }
        } catch {
            NSLog("[KimiUsage] status write failed: %@", error.localizedDescription)
        }
    }

    private func rebuildMenu() {
        // 本帧统一时间快照：额度匀速参考与 brief / tools / cache 共用，避免跨窗口或跨午夜错位。
        let now = Date()
        func notice(_ text: String, _ level: UsagePanelModel.NoticeLevel = .info) -> UsagePanelModel.Notice {
            UsagePanelModel.Notice(text: text, level: level)
        }
        func quota(_ title: String, _ used: Double?, _ reset: Date?, _ error: String?, _ last: Date?,
                   _ stale: Bool, duration: TimeInterval, combine: Bool, quietRetry: Bool = false) -> UsagePanelModel.Quota {
            var notices: [UsagePanelModel.Notice] = []
            let remaining = UsageNumber.remaining(used, reset: reset, now: now)
            let elapsed = StackImage.resetElapsed(reset, now: now)
            let transient = quietRetry && !stale && reset != nil && remaining != nil
            let compact = error != nil && error != QuotaOverview.awaitingReset && (combine || transient)
            if compact, let error {
                var parts = stale ? ["已过期", error] : [error]
                if let last { parts.append("上次成功 " + Fmt.dayTime(last)) }
                let short = last.map { date in
                    "上次成功 " + (Calendar.current.isDate(date, inSameDayAs: now) ? Fmt.time(date) : Fmt.dayTime(date))
                }
                notices.append(.init(text: parts.joined(separator: " · "), level: .error,
                    shortText: short ?? "暂未读取"))
            } else {
                if stale { notices.append(notice("⚠ 已过期 · 最后成功 \(last.map { Fmt.dayTime($0) } ?? "--")", .warning)) }
                if let error {
                    let shortText = last.map { "上次成功 \(Fmt.dayTime($0))" } ?? "暂未读取"
                    notices.append(.init(text: "刷新失败：\(error) · 最后成功 \(last.map { Fmt.dayTime($0) } ?? "--")",
                                         level: .error, shortText: elapsed ? nil : shortText))
                }
            }
            // 展示层保留既有钳制语义；匀速参考必须严格拒绝非法 used，不能借钳制伪造 0%/100%。
            let paceRemaining = used.flatMap { value in
                value.isFinite && (0...1).contains(value) ? 1 - value : nil
            }
            let pace = QuotaPace.make(remainingRatio: paceRemaining, reset: reset, now: now,
                                      duration: duration, error: error, stale: stale,
                                      monthlyHistory: historySnapshot)
            return .init(title: title, resetText: reset.map { Fmt.resetDateTime($0) } ?? "时间未知",
                         remainingRatio: remaining, pace: pace, windowDuration: duration,
                         resetPresentation: QuotaOverview.resetPresentation(reset, now: now,
                                                                            fresh: !stale && error == nil),
                         notices: notices, readingIssue: compact ? (stale ? .stale : .failed) : nil,
                         generation: accountScope.generation, resetAt: reset)
        }
        func section(_ values: [TokenStat?], readFailed: Bool, notices: [UsagePanelModel.Notice]) -> UsagePanelModel.TokenSection {
            let names = ["今日", "近 7 天", "近 30 天"]
            let rows = zip(names, values).map { name, stat in
                UsagePanelModel.TokenBucket(summaryLabel: name, detailLabel: name,
                    total: stat.map { Fmt.tokens($0.total) } ?? "--", input: stat.map { Fmt.tokens($0.input) } ?? "--",
                    output: stat.map { Fmt.tokens($0.output) } ?? "--",
                    models: (stat?.models ?? [:]).filter { $0.value.total > 0 }
                        .sorted { $0.value.total != $1.value.total ? $0.value.total > $1.value.total : $0.key < $1.key }
                        .map { UsagePanelModel.TokenModel(name: TokenAggregator.modelDisplayName($0.key), total: Fmt.tokens($0.value.total),
                            input: Fmt.tokens($0.value.input), output: Fmt.tokens($0.value.output)) })
            }
            return .init(readFailed: readFailed, title: "本机用量", accent: .codex, buckets: rows, notices: notices)
        }
        func item(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: key); item.target = self; return item
        }
        let available = visualPreview ? CommandLine.arguments.contains("--visual-preview-update-available")
                                      : UpdateChecker.shared.available
        let update = available ? item("⬆ 新版本可用，点击更新", #selector(onUpdateApp)) : nil
        // v1.5 用量洞察：本机用量（合并 Work + API 客户端）+ 每日趋势 · 本机 + 工具明细，同一扫描快照
        // 覆盖口径：首轮扫描未完成时一切缺失日都不可证实，日图显示缺口、比较显示数据不足
        let coverageOK = DailyCoverage.missingDayCovered(scanCompleted: usage.scanCompleted,
                                                         workError: usage.workTokensError,
                                                         cliError: usage.cliTokensError,
                                                         workFailedFiles: usage.workTokensFailedFiles,
                                                         cliFailedFiles: usage.cliTokensFailedFiles)
        let todayKey = TokenAggregator.dayString(from: now)
        let tokenSectionsKey = TokenSectionsCacheKey(version: tokenSnapshotVersion, dayKey: todayKey,
            coverageOK: coverageOK, workStale: tokensStale, cliStale: cliTokensStale)
        let usageSection: UsagePanelModel.TokenSection
        let brief: UsagePanelModel.BriefSection
        let toolsSection: UsagePanelModel.ToolsSection
        let cacheSection: UsagePanelModel.CacheSection
        if let cached = cachedTokenSections, cached.key == tokenSectionsKey {
            usageSection = cached.usage
            brief = cached.brief
            toolsSection = cached.tools
            cacheSection = cached.cache
        } else {
            // 跨午夜时，按新日键同时滚动总量、模型、工具占比分母和日图，无需重扫磁盘。
            let windows = usage.scanCompleted ? TokenAggregator.statWindows(usage.mergedDays, now: now) : nil
            // 初次扫描未完成或只有过期标记时，沿用原来的空态和时效提示。
            let readFailed = usage.scanCompleted && !coverageOK
            usageSection = section([windows?.today, windows?.week, windows?.month], readFailed: readFailed,
                notices: UsagePanelModel.scanNotices(
                    work: (usage.workTokensError, workTokensLastSuccessAt, tokenSectionsKey.workStale, usage.workTokensFailedFiles),
                    cli: (usage.cliTokensError, cliTokensLastSuccessAt, tokenSectionsKey.cliStale, usage.cliTokensFailedFiles)))
            let comparison = TokenAggregator.comparisons(daily: usage.daily,
                staleTokensInWindow: TokenAggregator.staleTokensInWindow(tools: usage.tools, now: now),
                now: now, coverageProven: coverageOK, scanCompleted: usage.scanCompleted)
            let scanComplete = coverageOK && !tokenSectionsKey.workStale && !tokenSectionsKey.cliStale
            func briefDay(_ offset: Int) -> UsagePanelModel.BriefDay {
                let key = TokenAggregator.dayKey(offset, from: now)
                let label = TokenAggregator.dayLabel(key)
                if let value = usage.daily[key] {
                    return UsagePanelModel.BriefDay(label: label, total: value[0] + value[1], input: value[0],
                                                    output: value[1], covered: true, isToday: offset == 0, scanComplete: scanComplete)
                }
                // 覆盖可证实时缺键 = 真实 0；否则缺失占位，不补零伪装趋势
                return UsagePanelModel.BriefDay(label: label, total: 0, input: 0, output: 0, covered: coverageOK, isToday: offset == 0, scanComplete: scanComplete)
            }
            // 比较条架构与文案对齐 GLMUsage：日环比/7日环比、%+.1f%% 中性数值、新增带数值
            func comparisonItem(_ label: String, _ value: TokenAggregator.Comparison.Value,
                                _ detail: String) -> UsagePanelModel.BriefComparison {
                switch value {
                case .percent(let pct):
                    return UsagePanelModel.BriefComparison(label: label,
                        text: String(format: "%+.1f%%", pct),
                        direction: pct < 0 ? .down : .up, detail: detail)
                case .flat:
                    return UsagePanelModel.BriefComparison(label: label, text: "持平", direction: .flat, detail: detail)
                case .added(let total):
                    return UsagePanelModel.BriefComparison(label: label, text: "新增 \(Fmt.tokens(total))",
                        direction: .up, detail: detail)
                case .insufficient:
                    return UsagePanelModel.BriefComparison(label: label, text: readFailed ? "—" : "数据不足",
                        direction: .flat, detail: readFailed ? "数据不足，" + detail : detail)
                }
            }
            brief = UsagePanelModel.BriefSection(readFailed: readFailed, days: (-29...0).map(briefDay),
                day: comparisonItem("日环比", comparison.day, comparison.dayDetail),
                week: comparisonItem("7日环比", comparison.week, comparison.weekDetail),
                notices: [])
            func fixedOrder(_ id: TokenAggregator.ToolID) -> Int {
                TokenAggregator.ToolID.allCases.firstIndex(of: id) ?? .max
            }
            let mergedTotals = [windows?.today.total ?? 0,
                                windows?.week.total ?? 0,
                                windows?.month.total ?? 0]
            // 预计算各工具三窗口一次：toolRows 三个周期共用，排序比较器内不再反复重建 statWindows
            let toolWindows = usage.tools.map { (tool: $0, windows: $0.windows(now: now)) }
            func toolRows(_ index: Int) -> [UsagePanelModel.ToolRow] {
                // 该周期使用量为 0 的来源直接隐藏（用户 2026-11-07 要求）；
                // 失败来源若有历史贡献（>0）仍保留行并标缓存，全部为零时显示「本周期暂无用量」空态
                let active = toolWindows.filter { entry in
                    [entry.windows.today, entry.windows.week, entry.windows.month][index].total > 0
                }
                let sorted = active.sorted { lhs, rhs in
                    let lhsTotal = [lhs.windows.today.total, lhs.windows.week.total, lhs.windows.month.total][index]
                    let rhsTotal = [rhs.windows.today.total, rhs.windows.week.total, rhs.windows.month.total][index]
                    if lhsTotal != rhsTotal { return lhsTotal > rhsTotal }
                    return fixedOrder(lhs.tool.id) < fixedOrder(rhs.tool.id)
                }
                return sorted.compactMap { entry in
                    let tool = entry.tool
                    let stat = [entry.windows.today, entry.windows.week, entry.windows.month][index]
                    let denominator = mergedTotals[index]
                    let share = denominator > 0 ? stat.total / denominator : 0
                    let shareText = share.isFinite ? Fmt.pct(share) : "—"
                    let status: String
                    switch tool.id {
                    case .hermes:
                        if !tool.installed { status = "标准路径未发现" }
                        else if !tool.ok { status = "部分记录 · 缓存" }
                        else { status = tool.modelDays.isEmpty ? "可读取 · 无记录" : "可读取 · 近似归日" }
                    case .work, .cli, .proma, .claude, .zcode, .godwit, .powerTools, .nowledge:
                        if !tool.installed { status = "标准路径未发现" }
                        else if !tool.ok { status = "部分记录 · 缓存" }
                        else if tool.modelDays.isEmpty { status = "可读取 · 无记录" }
                        else { status = "可读取" }
                    }
                    let exactTotal = stat.total.formatted(.number.precision(.fractionLength(0)))
                    var breakdown = "输入 \(stat.input.formatted(.number.precision(.fractionLength(0)))) · 输出 \(stat.output.formatted(.number.precision(.fractionLength(0))))"
                    if tool.id == .nowledge {
                        let missing = tool.unreportedCalls(now: now)[index]
                        if missing > 0 { breakdown += "\n内置任务有 \(missing) 次调用缺少模型或用量，未计入 Token。" }
                    }
                    return UsagePanelModel.ToolRow(id: tool.id, name: tool.id.displayName, total: Fmt.tokens(stat.total),
                        share: share.isFinite ? share : 0, shareText: shareText, status: status,
                        exactTotal: exactTotal, breakdown: breakdown)
                }
            }
            var toolNotices: [UsagePanelModel.Notice] = []
            for tool in usage.tools where tool.installed {
                if !readFailed && !tool.ok && (tool.id == .godwit || tool.id == .powerTools || tool.id == .nowledge) {
                    toolNotices.append(notice("\(tool.id.displayName) 读取失败，统计可能不完整", .warning))
                }
                if tool.id == .powerTools {
                    toolNotices.append(notice("Power Tools 仅统计直连 API 的外部代理。翻译、预测和提示词增强未计入。"))
                }
            }
            let toolsComplete = scanComplete && !usage.tools.contains { $0.installed && !$0.ok }
            if !readFailed && !toolsComplete && !toolNotices.contains(where: { $0.level == .warning }) {
                toolNotices.insert(notice("本机统计不完整，占比按已读取的用量计算。", .warning), at: 0)
            }
            toolsSection = UsagePanelModel.ToolsSection(readFailed: readFailed, scanComplete: toolsComplete, periods: [toolRows(0), toolRows(1), toolRows(2)], notices: toolNotices)
            // 缓存命中卡：分母复用现有聚合的各模型窗口 input（与「本机用量」同源），分子为平行缓存明细；
            // 各源分别配对（v2 来源行结构），zcode 缓存读取失败 → 该源 (input, cache) 已在装配层
            // 同退，此处不再感知来源失败面。
            var cache = UsagePanelModel.CacheSection.building(sources: usage.cache?.sources ?? [], now: now)
            cache.readFailed = readFailed
            cache.scanComplete = scanComplete
            cacheSection = cache
            cachedTokenSections = (tokenSectionsKey, usageSection, brief, toolsSection, cacheSection)
        }
        // 头部账号行：昵称（打码手机号）；账号无手机号时回退昵称，两者皆缺则隐藏该行
        let accountLine: String? = {
            func clean(_ value: String?) -> String? {
                guard let value = value,
                      !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return value
            }
            switch (clean(usage.accountName), clean(usage.accountPhone)) {
            case let (name?, phone?): return "\(name)（\(phone)）"
            case let (nil, phone?): return phone
            case let (name?, nil): return name
            default: return nil
            }
        }()
        // 配置暂不可读不能推断用户退出。仅明确缺少两种凭据时显示登录引导。
        let signedOut = visualPreview ? CommandLine.arguments.contains("--visual-preview-login")
            : !retryAccountOnRead && accountScope.credentials.map { $0.codeApiKey == nil && $0.webToken == nil } == true
        // 本机读取失败单独收进详情；额度只有出现多项异常或本轮可静默重试才合并。
        // 登录引导和正常的重置等待状态不计作另一项读取失败。
        let quotaFailures = [usage.fiveHourError, usage.sevenDayUsed == nil ? nil : usage.sevenDayError, usage.monthError]
            .compactMap { $0 }.filter { $0 != QuotaOverview.awaitingReset }
        let combine = !signedOut && (quotaFailures.count > 1 || usageSection.readFailed)
        var quotas = [quota("5 小时", usage.fiveHourUsed, usage.fiveHourReset, usage.fiveHourError,
                            lastFiveHourSuccessAt, fiveHourStale, duration: QuotaPace.fiveHourDuration,
                            combine: combine, quietRetry: deferFiveHourBadge)]
        if let weekly = usage.sevenDayUsed {
            quotas.append(quota("7 天", weekly, usage.sevenDayReset, usage.sevenDayError,
                                lastSevenDaySuccessAt, sevenDayStale, duration: QuotaPace.sevenDayDuration, combine: combine))
        }
        quotas.append(quota("月度", usage.monthUsed, usage.monthReset, usage.monthError,
                            lastMonthSuccessAt, monthStale, duration: QuotaPace.monthDuration,
                            combine: combine, quietRetry: deferMonthBadge))
        panelController.update(model: UsagePanelModel(updateItem: update,
            title: "Kimi 用量", planName: usage.planName, accountLine: accountLine,
            quotas: quotas,
            usage: usageSection,
            brief: brief,
            tools: toolsSection,
            cache: cacheSection,
            history: historySnapshot,
            historyLastRecordOnly: historySnapshot.current != nil && (visualPreview
                ? usage.monthSource == .web || usage.monthError != nil
                : !usage.matchesMonthlyRecord(historySnapshot.current,
                                               freshSince: now.addingTimeInterval(-quotaStaleAfter))),
            // 预览的历史快照日期固定，只有额度行使用当前时钟。真实历史在接口未更新时也必须停止显示旧余额。
            historyResetElapsed: StackImage.resetElapsed(usage.monthReset, now: now)
                || (!panelController.previewSuppressesPersistence
                    && StackImage.resetElapsed(historySnapshot.current?.expectedResetAt, now: now)),
            notices: [], version: "版本 \(BuildInfo.version.split(separator: "-").first.map(String.init) ?? BuildInfo.version)",
            refreshItem: item("立即刷新", #selector(onRefresh), key: "r"),
            // 底栏单行化：成功时间（HH:mm，空串=无数据）、手动刷新在飞位、5 小时额度失败行
            // （格式与上方 quota notice 完全同源：失败原因 + 最后成功时间，口径不跳变）
            quotaLastOKText: lastFiveHourSuccessAt.map { Fmt.time($0) } ?? "",
            refreshInFlight: manualRefreshInFlight,
            refreshBusyVisible: manualRefreshBusyVisible,
            fiveHourErrorLine: usage.fiveHourError.map {
                "刷新失败：\($0) · 最后成功 \(lastFiveHourSuccessAt.map { Fmt.dayTime($0) } ?? "--")"
            }, loginRequired: signedOut, scanningLocalUsage: !usage.scanCompleted))
    }

    private func configureVisualPreview() {
        let args = CommandLine.arguments
        // 所有 --visual-preview* 路径统一禁止持久化：预览运行真实二进制，样式选择只影响本次渲染。
        panelController.previewSuppressesPersistence = true
        if args.contains("--visual-preview-moon") || args.contains("--visual-preview-moon-test") {
            panelController.loadDesign(.moon, details: args.contains("--visual-preview-details"))
        }
        panelController.previewOverrideHoverPrivacy()
        // 卡片布局预览基线一律默认布局：忽略生产 UserDefaults 里可能存在的自定义顺序/显隐（GLM 同款），
        // 保证预览矩阵确定性；下述专用旗标再在其上覆盖状态。
        var layout = KimiPanelLayout.default
        if args.contains("--visual-preview-moon") && args.contains(where: { $0.hasPrefix("--visual-preview-quota-") }) {
            layout.setExpanded(true, for: .history)
        }
        if args.contains("--visual-preview-folded") {
            for card in KimiPanelLayout.collapsible { layout.setExpanded(false, for: card) }
        }
        if args.contains("--visual-preview-cache") { layout.setExpanded(true, for: .cache) }
        panelController.previewOverridePanelLayout(layout)
        if args.contains("--visual-preview-card-settings") {
            // 渲染原位卡片设置页（显隐/排序编辑器）
            panelController.showCardSettings()
        }
        if args.contains("--visual-preview-cards-hidden") {
            // 渲染全部卡片隐藏后的空态（说明 + 恢复入口）
            var hidden = KimiPanelLayout.default
            for id in KimiPanelCardID.allCases { hidden.setVisible(false, for: id) }
            panelController.previewOverridePanelLayout(hidden)
        }
        // 月度额度回顾预览只注入固定内存快照：不创建协调器、不创建真实历史目录、不读凭据。
        historySnapshot = .previewFixture
        // 固定历史形态覆盖（均内存快照，互不创建真实仓库）：短历史/空态/待确认/写失败。
        // 交互测试旗标：13 轮固定快照（首批窗口 12 + 窗口外 1 条），覆盖翻页/扩展/跨页键。
        if args.contains("--visual-preview-quota-history") { historySnapshot = .previewFixture }
        if args.contains("--visual-preview-quota-one") { historySnapshot = .previewOneFixture }
        if args.contains("--visual-preview-quota-six") { historySnapshot = .previewSixFixture }
        if args.contains("--visual-preview-quota-long") { historySnapshot = .previewLongFixture }
        if args.contains("--visual-preview-quota-short") { historySnapshot = .previewShortFixture }
        if args.contains("--visual-preview-quota-cross-year") { historySnapshot = .previewCrossYearFixture }
        if args.contains("--visual-preview-quota-load-failed") { historySnapshot = .previewLoadFailedFixture }
        if args.contains("--visual-preview-quota-empty") { historySnapshot = .previewEmptyFixture }
        if args.contains("--visual-preview-quota-pending") { historySnapshot = .previewPendingFixture }
        if args.contains("--visual-preview-quota-correction") { historySnapshot = .previewCorrectionFixture }
        if args.contains("--visual-preview-quota-save-failed") {
            historySnapshot.persistenceFailed = true
        }
        if args.contains("--visual-preview-dark") {
            NSApp.appearance = NSAppearance(named: .darkAqua)
            panelController.previewAppearance = NSAppearance(named: .darkAqua)
        }
        if args.contains("--visual-preview-narrow") { panelController.previewWidth = 300 }
        // 背景样式预览覆盖：只影响本次渲染，不读也不写真实 UserDefaults；非法值直接拒绝启动。
        let backgroundPrefix = "--visual-preview-background="
        if let arg = args.first(where: { $0.hasPrefix(backgroundPrefix) }) {
            let raw = String(arg.dropFirst(backgroundPrefix.count))
            guard let style = PanelBackgroundStyle(rawValue: raw) else {
                fputs("KimiUsage: 未知背景样式 \(raw)（支持 solid/liquidGlass/classicMaterial）\n", stderr)
                exit(2)
            }
            panelController.previewBackgroundOverride = style
        }
        // 预览始终显式给定 reduce 语义（未传旗标即 false），绝不读取真实无障碍状态——
        // 否则开启「降低透明度」的机器会让矩阵 classic/liquid 静默变 solid。
        panelController.previewIncreaseContrastOverride = args.contains("--visual-preview-increase-contrast")
        panelController.previewReduceTransparencyOverride = args.contains("--visual-preview-reduce-transparency")
        // 健康预览使用当前时间，避免固定历史时间被现有过期规则标成 stale；异常分支仍由 states 显式注入。
        let now = Date()
        lastAttemptAt = now
        lastFiveHourSuccessAt = now; lastMonthSuccessAt = now
        workTokensLastSuccessAt = now; cliTokensLastSuccessAt = now
        usage.fiveHourUsed = 0.23
        usage.monthUsed = 0.42
        usage.monthSource = .code
        if args.contains("--visual-preview-low") {
            usage.fiveHourUsed = 0.997; usage.monthUsed = 1
        } else if args.contains("--visual-preview-full") {
            usage.fiveHourUsed = 0; usage.monthUsed = 0
        }
        usage.planName = "Allegretto"
        usage.accountName = "示例用户"; usage.accountPhone = "100****0000"
        usage.fiveHourReset = now.addingTimeInterval(0.65 * QuotaPace.fiveHourDuration)
        usage.monthReset = now.addingTimeInterval(0.50 * QuotaPace.monthDuration)
        if args.contains("--visual-preview-moon"), args.contains("--visual-preview-moon-weekly") {
            usage.sevenDayUsed = 0.90
            usage.sevenDayReset = now.addingTimeInterval(0.64 * QuotaPace.sevenDayDuration)
            lastSevenDaySuccessAt = now
        }
        if args.contains("--visual-preview-moon-sample") {
            usage.fiveHourUsed = 0.36
            usage.fiveHourReset = now.addingTimeInterval(0.38 * QuotaPace.fiveHourDuration)
        }
        if args.contains("--visual-preview-tight") {
            usage.fiveHourUsed = 0.21; usage.monthUsed = 0.90
            usage.fiveHourReset = now.addingTimeInterval(0.94 * QuotaPace.fiveHourDuration)
            usage.monthReset = now.addingTimeInterval(0.38 * QuotaPace.monthDuration)
        }
        if args.contains("--visual-preview-quota-pace") {
            usage.fiveHourUsed = 0.25; usage.fiveHourReset = now.addingTimeInterval(4_500)
            usage.monthUsed = 0.75; usage.monthReset = now.addingTimeInterval(1_944_000)
        }
        if args.contains("--visual-preview-quota-pace-endpoints") {
            usage.fiveHourUsed = 0; usage.fiveHourReset = now.addingTimeInterval(1)
            usage.monthUsed = 0.997; usage.monthReset = now.addingTimeInterval(QuotaPace.monthDuration / 2)
        }
        if args.contains("--visual-preview-quota-pace-degraded") {
            usage.fiveHourReset = nil
            lastMonthSuccessAt = now.addingTimeInterval(-3_600)
            usage.monthError = "fixture monthly offline"
        }
        if args.contains("--visual-preview-quota-gap") {
            usage.fiveHourUsed = 0.21; usage.fiveHourReset = now.addingTimeInterval(0.94 * QuotaPace.fiveHourDuration)
            usage.monthUsed = 0.31; usage.monthReset = now.addingTimeInterval(0.62 * QuotaPace.monthDuration)
        }
        if args.contains("--visual-preview-quota-compact") {
            usage.fiveHourUsed = 0.55
            usage.fiveHourReset = now.addingTimeInterval(17_982)
            usage.monthUsed = 0.533
        }
        if args.contains("--visual-preview-quota-elapsed") {
            usage.fiveHourReset = now.addingTimeInterval(-1)
            usage.monthReset = now.addingTimeInterval(2_400)
        }
        if args.contains("--visual-preview-empty") {
            lastFiveHourSuccessAt = nil; lastSevenDaySuccessAt = nil; lastMonthSuccessAt = nil
            workTokensLastSuccessAt = nil; cliTokensLastSuccessAt = nil
            usage = UsageData()   // scanCompleted 保持 false：首轮扫描未知态（缺口 + 数据不足）
        } else {
            // 健康预览的合成扫描快照视为首轮已完成：缺键日按真实零显示，比较条出百分比
            usage.scanCompleted = true
            if args.contains("--visual-preview-partial") { usage.workTokensFailedFiles = 1 }
            if args.contains("--visual-preview-quota-correction") { usage.monthUsed = 0.70 }
            // v1.5 用量洞察预览：合并窗口 + 近 30 天日序列 + 逐工具贡献（与评审原型演示数据同款）
            let workPattern: [Double] = [0.9, 1.1, 1.2, 1.0, 1.4, 1.3, 1.1, 1.5, 1.2, 1.4, 1.0, 1.6, 1.2,
                                         1.3, 1.5, 1.1, 1.2, 1.4, 1.3, 1.6, 1.1, 1.2, 1.4, 1.1, 1.6, 1.0,
                                         1.35, 1.4, 1.4, 1.55]
            let apiPattern: [Double] = [7, 9, 8, 8.5, 9, 9.26, 11]
            // 日序列与额度共用当前时间：图表、比较条和健康状态使用同一预览快照。
            let chartNow = now
            func previewWorkDays() -> TokenAggregator.ModelDays {
                var days: TokenAggregator.ModelDays = [:]
                for (index, value) in workPattern.enumerated() {
                    days[TokenAggregator.dayKey(index - 29, from: chartNow)] =
                        ["k3.1-pro": [value * 0.88e6 * 0.8, value * 0.12e6 * 0.8],
                         "k3-256k": [value * 0.88e6 * 0.2, value * 0.12e6 * 0.2]]
                }
                return days
            }
            func previewAPIDays(_ share: Double) -> TokenAggregator.ModelDays {
                var days: TokenAggregator.ModelDays = [:]
                for (index, value) in workPattern.enumerated() {
                    let api = (index >= 23 ? apiPattern[index - 23] : value * 7) * 1e6 * share
                    days[TokenAggregator.dayKey(index - 29, from: chartNow)] =
                        ["k3.1-pro": [api * 0.9 * 0.7, api * 0.1 * 0.7],
                         "k3-256k": [api * 0.9 * 0.3, api * 0.1 * 0.3]]
                }
                return days
            }
            usage.tools = [
                TokenAggregator.ToolStats(id: .work, modelDays: previewWorkDays(), installed: true, ok: true),
                TokenAggregator.ToolStats(id: .cli, modelDays: previewAPIDays(0.36), installed: true, ok: true),
                TokenAggregator.ToolStats(id: .proma, modelDays: previewAPIDays(0.24), installed: true, ok: true),
                TokenAggregator.ToolStats(id: .claude, modelDays: previewAPIDays(0.18), installed: true, ok: true),
                TokenAggregator.ToolStats(id: .zcode, modelDays: previewAPIDays(0.1), installed: true,
                                          ok: !args.contains("--visual-preview-zcode-failure")),
                TokenAggregator.ToolStats(id: .hermes, modelDays: previewAPIDays(0.08), installed: true, ok: true),
                TokenAggregator.ToolStats(id: .godwit, modelDays: previewAPIDays(0.02), installed: true, ok: true),
                TokenAggregator.ToolStats(id: .nowledge, modelDays: previewAPIDays(0.01), installed: true, ok: true),
                TokenAggregator.ToolStats(id: .powerTools, modelDays: previewAPIDays(0.01), installed: true, ok: true)
            ]
            if args.contains("--visual-preview-zcode-failure") {
                usage.cliTokensError = TokenAggregator.sourceError(installed: 1, enumerated: 1, hermesOK: true,
                                                                    zcodeOK: false, apiTools: usage.tools)
            }
            var allDays: TokenAggregator.ModelDays = [:]
            for tool in usage.tools {
                TokenAggregator.mergeModelDays(into: &allDays, from: tool.modelDays)
            }
            usage.daily = TokenAggregator.dailyTotals(allDays)
            usage.mergedDays = allDays
            // 缓存命中卡固定 fixture（模式对齐上方 preview*Days，不读真实库/会话）：
            // v2 各源分别配对、整体数学与 v1 一致——k3.1-pro 恒 98% 命中（Kimi Work 40M/日 +
            // Kimi CLI 24M/日），kimi-for-coding 无缓存证据显示「—」（Hermes）；
            // Proma / Claude / ZCode 零用量不出行。样本日跨今日 / 近 7 天 / 近 30 天三窗口，
            // 默认「近 7 天」= day 0 与 day -3 两天：来源行 input 降序 Work(80M) > CLI(48M) > Hermes(1.4M)。
            var cacheFixture = TokenAggregator.CacheSnapshot()
            var workDays: TokenAggregator.ModelDays = [:]
            var workCache: TokenAggregator.CacheDays = [:]
            var cliDays: TokenAggregator.ModelDays = [:]
            var cliCache: TokenAggregator.CacheDays = [:]
            var hermesDays: TokenAggregator.ModelDays = [:]
            for offset in [0, -3, -12] {
                let key = TokenAggregator.dayKey(offset, from: chartNow)
                workDays[key] = ["k3.1-pro": [40_000_000, 2_000_000]]
                workCache[key] = ["k3.1-pro": [39_200_000, 400_000]]   // 98% 命中 + 写入证据
                cliDays[key] = ["k3.1-pro": [24_000_000, 1_200_000]]
                cliCache[key] = ["k3.1-pro": [23_520_000, 240_000]]    // 98% 命中 + 写入证据
                hermesDays[key] = ["kimi-for-coding": [700_000, 90_000]]
            }
            cacheFixture.sources = [
                .init(id: .work, modelDays: workDays, cacheDays: workCache),
                .init(id: .cli, modelDays: cliDays, cacheDays: cliCache),
                .init(id: .hermes, modelDays: hermesDays)
            ]
            for offset in [0, -3, -12] {
                let key = TokenAggregator.dayKey(offset, from: chartNow)
                cacheFixture.modelDays[key] = ["k3.1-pro": [64_000_000, 3_200_000],
                                               "kimi-for-coding": [700_000, 90_000]]
                cacheFixture.cacheDays[key] = ["k3.1-pro": [62_720_000, 640_000]]
            }
            usage.cache = cacheFixture
            // 守门需要默认展开一个来源行：嵌套模型行文案在展开后才可见
            panelController.expandCacheSourceForPreview("work")
        }
        // 更新进度行预览：updating 为下载中 62%；updating-install 为安装重启阶段（含重启预告）
        if args.contains("--visual-preview-updating-install") {
            UpdateProgressController.shared.simulateForPreview(phase: .installing, fraction: 100)
        } else if args.contains("--visual-preview-updating") {
            UpdateProgressController.shared.simulateForPreview(phase: .downloading, fraction: 62)
        }
        if args.contains("--visual-preview-states") || args.contains("--visual-preview-long") {
            let message = args.contains("--visual-preview-long") ? String(repeating: "网络连接失败，请稍后重试。", count: 80) : "网络连接失败"
            usage.fiveHourError = message; usage.monthError = "月度接口不可用"
            usage.workTokensError = message; usage.cliTokensError = "会话目录不可读"
        }
        if args.contains("--visual-preview-transient") || args.contains("--visual-preview-single-error") {
            usage.fiveHourError = "HTTP 503"
            deferFiveHourBadge = args.contains("--visual-preview-transient")
        }
        if args.contains("--visual-preview-local-stale") {
            workTokensLastSuccessAt = now.addingTimeInterval(-3_600)
        }
        if args.contains("--visual-preview-login") || args.contains("--visual-preview-unavailable") {
            usage.clearAccountData()
            lastFiveHourSuccessAt = nil; lastSevenDaySuccessAt = nil; lastMonthSuccessAt = nil
            historySnapshot = .previewEmptyFixture
            let reason = args.contains("--visual-preview-login") ? "请登录 Kimi 桌面端" : "网络连接失败"
            usage.fiveHourError = reason; usage.monthError = reason
        }
        if !args.contains("--visual-preview-quota-cross-year") {
            historySnapshot = historySnapshot.alignedToMonthlyReset(usage.monthReset, used: usage.monthUsed)
        }
        if args.contains("--visual-preview-month-backup") {
            usage.monthUsed = 0.68
            usage.monthSource = .web
        }
        tokenSnapshotVersion += 1
        rebuildMenu(); renderBar()
        if args.contains("--visual-preview-update-notes") || args.contains("--visual-preview-update-notes-long") {
            let sample = "新增\n• 支持切换面板背景样式\n\n优化\n• 改善深色模式下的文字显示\n\n修复\n• 修复部分情况下的面板闪烁"
            panelController.showUpdateConfirmation(tag: "v1.7.8", notes: args.contains("--visual-preview-update-notes-long") ? Array(repeating: sample, count: 8).joined(separator: "\n") : sample)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self = self, let button = self.statusItem.button else { return }
            // 背景矩阵回归以子进程单拍方式运行（每个组合独立进程，避免中途改外观后
            // 系统胶囊窗口内容失效），父进程不需要弹出自己的面板。
            if let arg = args.first(where: { $0.hasPrefix("--visual-preview-background-test=") }) {
                self.runBackgroundStyleMatrixTest(outputDirectory: String(arg.dropFirst("--visual-preview-background-test=".count)))
                return
            }
            if args.contains("--visual-preview-motion-test") {
                // 在同一个事件内打开并采样，避免把开窗后的第一段动画漏掉。
                let tick = Timer(timeInterval: 0, repeats: false) { _ in
                    let passed = self.panelController.verifyMotionForPreview { byHover in
                        if byHover { self.openPanel(byHover: true) } else { self.togglePanel() }
                    }
                    exit(passed ? 0 : 1)
                }
                RunLoop.main.add(tick, forMode: .common)
                return
            }
            self.panelController.toggle(anchoredTo: button)
            if args.contains("--visual-preview-failure-details") { self.panelController.toggleFailureDetails() }
            if args.contains("--visual-preview-notice-test") {
                guard self.panelController.verifyNoticesForPreview() else { exit(1) }
                print("KimiUsage notice test: PASS")
                exit(0)
            }
            if args.contains("--visual-preview-moon-test") {
                guard self.panelController.verifyMoonForPreview() else { exit(1) }
                print("KimiUsage moon test: PASS")
                exit(0)
            }
            if args.contains("--visual-preview-hover-test") {
                // 必须用 Timer 而非 dispatch 调度：本块处于 didFinishLaunching 的主队列 drain
                // 链中，测试内的 RunLoop.run(until:) 嵌套运行不会服务被外层 dispatch 块占住
                // （latch）的主队列，asyncAfter 的 show/hide 定时会饿死；Timer 是 run loop
                // callout，嵌套 run 期间主队列空闲、定时可正常触发。.common 模式对齐菜单跟踪测试先例。
                let hoverTimer = Timer(timeInterval: 0.8, repeats: false) { [weak self] _ in
                    self?.testHoverPresentation()
                }
                RunLoop.main.add(hoverTimer, forMode: .common)
                return
            }
            if args.contains("--visual-preview-background-menu-test") {
                self.runPreviewBackgroundMenuTest()
                return
            }
            if args.contains("--visual-preview-panel-test") {
                guard self.panelController.verifyReadingForPreview() else { exit(1) }
                print("KimiUsage panel test: PASS")
                exit(0)
            }
            if args.contains("--visual-preview-card-settings-test") {
                guard self.panelController.runCardSettingsTestForPreview() else { exit(1) }
                print("KimiUsage card settings test: PASS")
                exit(0)
            }
            if args.contains("--visual-preview-backdrop"), let info = self.panelController.previewWindowInfoForTest {
                self.placePreviewBackdrop(around: info.frame, popoverLevel: info.level)
            }
            if args.contains("--visual-preview-models") { self.panelController.expandAllTokenBucketsForPreview() }
            if args.contains("--visual-preview-tools") { self.panelController.expandToolsForPreview() }
            if args.contains("--visual-preview-test") {
                // 周期跨重置回归会等待主队列的真实异步布局。和 hover 回归一样，脱离外层 dispatch。
                let testTimer = Timer(timeInterval: 0.05, repeats: false) { _ in
                    guard self.panelController.verifyPreviewInteractions(expectScroll: args.contains("--visual-preview-long")) else {
                        fputs("KimiUsage visual interaction test: FAIL\n", stderr); exit(1)
                    }
                    if args.contains("--visual-preview-quota-history") {
                        // 月度额度回顾交互：必须在通用交互（折叠/滚动/外点）之后、关开往返之前跑。
                        guard self.panelController.verifyQuotaHistoryInteractionsForPreview() else {
                            fputs("KimiUsage quota history interaction test: FAIL\n", stderr); exit(1)
                        }
                        print("KimiUsage quota history interaction test: PASS")
                    }
                    button.performClick(nil)
                    guard !self.panelController.isOpen else { fputs("toggle close failed\n", stderr); exit(1) }
                    button.performClick(nil)
                    guard self.panelController.isOpen else { fputs("toggle open failed\n", stderr); exit(1) }
                    print("KimiUsage visual interaction test: PASS")
                    exit(0)
                }
                RunLoop.main.add(testTimer, forMode: .common)
                return
            }
            if args.contains("--visual-preview-quota-geometry") {
                guard self.panelController.verifyQuotaHistoryGeometryForPreview() else { exit(1) }
                print("KimiUsage quota history geometry test: PASS")
                exit(0)
            }
            if args.contains("--visual-preview-quota-pace-geometry") {
                // 连续子进程回归时，transient Popover 偶发被真实桌面焦点变化提前收起；
                // 仅在预览守门里经同一 toggle 路径补开一次，生产路径不受影响。
                if !self.panelController.isOpen { self.panelController.toggle(anchoredTo: button) }
                guard self.panelController.verifyQuotaPaceGeometryForPreview() else { exit(1) }
                print("KimiUsage quota pace geometry test: PASS width=\(self.panelController.previewWindowInfoForTest?.frame.width ?? 0)")
                exit(0)
            }
            if let arg = args.first(where: { $0.hasPrefix("--visual-preview-popover-test=") }) {
                self.panelController.runPopoverResizeTest(outputDirectory: String(arg.dropFirst("--visual-preview-popover-test=".count)))
                return
            }
            if args.contains("--visual-preview-confirm-test") {
                guard self.panelController.verifyUpdateConfirmationForPreview() else {
                    fputs("KimiUsage update confirmation test: FAIL\n", stderr); exit(1)
                }
                print("KimiUsage update confirmation test: PASS"); exit(0)
            }
            if args.contains("--visual-preview-update-test") {
                self.runPreviewUpdateTest()
                return
            }
            if args.contains("--visual-preview-key-test") {
                self.runPreviewKeyTest(button: button)
                return
            }
            let prefix = "--visual-preview-output="
            if let arg = args.first(where: { $0.hasPrefix(prefix) }) {
                let path = String(arg.dropFirst(prefix.count))
                if args.contains("--visual-preview-quota-gap") {
                    self.panelController.previewQuotaGap(surplus: args.contains("--visual-preview-quota-gap-surplus"))
                }
                // 先滚动再等窗口合成；同一轮滚动并截图会截到上一帧的顶部内容。
                if args.contains("--visual-preview-scroll-end") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        _ = self.panelController.scrollToEndForPreview()
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + PanelMotion.light + 0.18) {
                    if self.previewBackdropWindow == nil {
                        exit(self.panelController.savePreviewImage(to: path) ? 0 : 1)
                    }
                    // 背板合成截图带有效性守门（面板窗口位图必须有墨水）；
                    // 偶发“窗口在屏但像素未合成”时强制激活/显示后重试，重试耗尽以非零退出，不静默假 PASS。
                    var attempt = 0
                    func capture() {
                        attempt += 1
                        if self.panelController.savePreviewCompositeImage(to: path) { exit(0) }
                        guard attempt < 3, self.panelController.isOpen else { exit(1) }
                        _ = self.panelController.keyWindowForPreview()
                        self.panelController.applyBackgroundStyle()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { capture() }
                    }
                    capture()
                }
            }
        }
    }

    // MARK: 背景样式预览回归（--visual-preview-background-test=<目录>）

    /// 统一测试背板：高饱和固定色斜条纹，垫在面板下方；毛玻璃/液态玻璃会透出可辨底色，solid 则完全遮住。
    /// 层级取 popover-1（高于所有普通窗口）：截图区域被背板完全覆盖，不会采到用户真实窗口内容。
    /// 生产路径（常驻应用、--once、--tokens-once、--self-test）永远不会创建该窗口。
    private func placePreviewBackdrop(around popoverFrame: NSRect, popoverLevel: NSWindow.Level) {
        let pad: CGFloat = 48
        let frame = popoverFrame.insetBy(dx: -pad, dy: -pad)
        if let window = previewBackdropWindow {
            window.setFrame(frame, display: true)
            return
        }
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.level = NSWindow.Level(rawValue: popoverLevel.rawValue - 1)
        window.isOpaque = false
        window.ignoresMouseEvents = true   // 预览自动化不拦截任何输入
        window.contentView = PreviewBackdropView(frame: NSRect(origin: .zero, size: frame.size))
        window.orderFrontRegardless()
        previewBackdropWindow = window
    }

    /// 背景样式矩阵回归：每档样式 × 明暗外观各出一张屏幕合成截图，另加「降低透明度强制 solid」三张。
    /// 每个组合以独立子进程单拍（--visual-preview-background/--visual-preview-dark/
    /// --visual-preview-reduce-transparency/--visual-preview-backdrop/--visual-preview-output），
    /// 中途不改运行中进程的外观——改动已显示的系统胶囊窗口内容会得到空帧；
    /// 也不弹真实 NSMenu、不写真实 UserDefaults（子进程均为覆盖模式）。任一截图失败即非零退出。
    /// 解析当前可执行文件绝对路径：Bundle.main 优先；退化用 argv[0]（文档的
    /// `./KimiUsage.app/Contents/MacOS/KimiUsage ...` 相对写法按 cwd 补全）。
    private func resolvedExecutablePathForPreview() -> String? {
        if let url = Bundle.main.executableURL,
           FileManager.default.fileExists(atPath: url.path) { return url.path }
        let argv0 = CommandLine.arguments.first ?? ""
        guard !argv0.isEmpty, argv0.hasPrefix("-") == false else { return nil }
        if argv0.hasPrefix("/") { return FileManager.default.fileExists(atPath: argv0) ? argv0 : nil }
        let candidate = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(argv0).standardizedFileURL.path
        return FileManager.default.fileExists(atPath: candidate) ? candidate : nil
    }

    private func runBackgroundStyleMatrixTest(outputDirectory: String) {
        func fail(_ message: String) -> Never {
            fputs("KimiUsage background style test: FAIL: \(message)\n", stderr)
            exit(1)
        }
        guard let executable = resolvedExecutablePathForPreview() else {
            fail("cannot resolve executable path (argv0=\(CommandLine.arguments.first ?? "-"))")
        }
        let styles: [PanelBackgroundStyle] = [.solid, .liquidGlass, .classicMaterial]
        var combos: [(file: String, args: [String])] = []
        for style in styles {
            combos.append(("background-\(style.rawValue)-light", ["--visual-preview-background=\(style.rawValue)"]))
            combos.append(("background-\(style.rawValue)-dark", ["--visual-preview-background=\(style.rawValue)", "--visual-preview-dark"]))
            combos.append(("background-\(style.rawValue)-reduce", ["--visual-preview-background=\(style.rawValue)", "--visual-preview-reduce-transparency"]))
        }
        try? FileManager.default.createDirectory(atPath: outputDirectory, withIntermediateDirectories: true)
        var failures: [String] = []
        for combo in combos {
            let path = outputDirectory + "/" + combo.file + ".png"
            try? FileManager.default.removeItem(atPath: path)
            let arguments = ["--visual-preview"] + combo.args
                + ["--visual-preview-backdrop", "--visual-preview-output=\(path)"]
            let child = Process()
            child.executableURL = URL(fileURLWithPath: executable)
            child.arguments = arguments
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            do { try child.run() } catch { fail("spawn \(combo.file): \(error)") }
            // 子进程超时保护：单拍正常 ~3s，90s 未退出即 terminate 并判失败，避免回归造成无限等待。
            let exited = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { child.waitUntilExit(); exited.signal() }
            guard exited.wait(timeout: .now() + 90) == .success else {
                child.terminate()
                fail("\(combo.file) timed out after 90s")
            }
            if child.terminationStatus != 0 {
                failures.append("\(combo.file) exit \(child.terminationStatus)")
                continue
            }
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  (attributes[.size] as? NSNumber)?.intValue ?? 0 > 1024 else {
                failures.append("\(combo.file) missing/empty screenshot")
                continue
            }
        }
        guard failures.isEmpty else { fail(failures.joined(separator: "; ")) }
        print("KimiUsage background style test: PASS \(combos.count) shots -> \(outputDirectory)")
        exit(0)
    }

    /// 真实 NSMenu 事件烟测（--visual-preview-background-menu-test，preview-only）：
    /// 经头部真实 ⚙ 按钮弹出面板设置菜单，收到该菜单开始跟踪通知时，
    /// 经「背景样式」子菜单 `performActionForItem(at:)`
    /// 选择并 `cancelTracking` 结束；断言选择已应用、主 transient popover 全程 isOpen、菜单返回后
    /// local/global monitor 已恢复、真实 UserDefaults 未被写入。不用只构造 NSMenuItem 直调 action 的假路径。
    private func runPreviewBackgroundMenuTest() {
        func fail(_ message: String) -> Never {
            fputs("KimiUsage background menu test: FAIL: \(message)\n", stderr)
            exit(1)
        }
        guard panelController.keyWindowForPreview() != nil else {
            fail("header panel settings button not found")
        }
        let defaultsKey = PanelBackgroundStyle.defaultsKey
        let storedBefore = UserDefaults.standard.string(forKey: defaultsKey)
        let originalDesign = UserDefaults.standard.string(forKey: KimiPanelDesign.key)
        // 每次从当前页眉重新打开原生菜单，验证切换后新按钮仍接线、背景选择不丢。
        var plan: [(design: KimiPanelDesign, style: PanelBackgroundStyle)] = [
            (.classic, .liquidGlass), (.moon, .liquidGlass), (.moon, .classicMaterial), (.classic, .classicMaterial)
        ]
        // 一次只选择一个菜单项。从月相启动时，先在当前主题下明确设置玻璃材质。
        if panelController.usesMoon { plan.insert((.moon, .liquidGlass), at: 0) }
        var step = 0
        func scheduleSelection() -> NSObjectProtocol {
            // 只在真实菜单开始跟踪时派发动作，避免合成点击比固定延迟更早结束。
            NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification,
                                                   object: nil, queue: nil) { [weak self] notification in
                guard let self, let menu = self.panelController.activePanelMenu,
                      notification.object as? NSMenu === menu else { return }
                let current = self.panelController.design
                guard menu.items.count == (current == .moon ? 13 : 12),
                      menu.items[0].title == "外观与布局", !menu.items[0].isEnabled,
                      menu.items[1].title == "面板样式\t\(current.title)", let designs = menu.items[1].submenu,
                      designs.items.filter({ $0.state == .on }).map(\.title) == [current.title],
                      menu.items[2].title.hasPrefix("背景样式\t"), let submenu = menu.items[2].submenu,
                      submenu.items.filter({ $0.state == .on }).count == 1,
                      menu.items[3].title == "卡片显示与排序…",
                      menu.items[5].title == "通用设置", !menu.items[5].isEnabled,
                      menu.items[6].title == "悬停自动展开", menu.items[7].title == "悬停时隐藏账号信息",
                      menu.items[8].title == "开机自启",
                      current != .moon || menu.items[9].title.hasPrefix("检查更新"),
                      menu.items.suffix(3).map(\.title) == ["GitHub 仓库", "", "退出 KimiUsage"] else {
                    fail("panel menu structure changed")
                }
                let goal = plan[step]
                let choices = goal.design == current ? submenu : designs
                let desired = goal.design == current ? goal.style.rawValue : goal.design.rawValue
                guard let index = choices.items.firstIndex(where: { $0.representedObject as? String == desired }) else {
                    fail("missing submenu item")
                }
                choices.performActionForItem(at: index)
                let cancel = Timer(timeInterval: 0.05, repeats: false) { _ in menu.cancelTracking() }
                RunLoop.main.add(cancel, forMode: .common)
            }
        }
        func verify(_ style: PanelBackgroundStyle) {
            guard panelController.storedBackgroundStyle == style, panelController.design == plan[step].design else {
                fail("menu selection was not applied (\(style.rawValue))")
            }
            guard panelController.isOpen else {
                fail("transient popover closed during menu tracking (\(style.rawValue))")
            }
            guard panelController.backgroundMonitorsActiveForTest else {
                fail("local/global monitors not restored after menu (\(style.rawValue))")
            }
        }
        func next() {
            guard step < plan.count else {
                let storedAfter = UserDefaults.standard.string(forKey: defaultsKey)
                guard storedAfter == storedBefore, UserDefaults.standard.string(forKey: KimiPanelDesign.key) == originalDesign
                    else { fail("preview wrote real UserDefaults") }
                print("KimiUsage background menu test: PASS classic → moon → classic, liquidGlass + classicMaterial, monitors restored, real defaults untouched")
                exit(0)
            }
            guard let headerButton = panelController.headerSettingsButtonForTest else { fail("settings button missing") }
            let observer = scheduleSelection()
            let watchdog = Timer(timeInterval: 10, repeats: false) { [weak self] _ in
                self?.panelController.activePanelMenu?.cancelTracking()
                fail("menu tracking did not finish")
            }
            RunLoop.main.add(watchdog, forMode: .common)
            headerButton.performClick(nil)   // 真实按钮动作：popUp 阻塞至 cancelTracking
            watchdog.invalidate()
            NotificationCenter.default.removeObserver(observer)
            verify(plan[step].style)
            step += 1
            // 上次菜单跟踪退出后再弹下一次，避免复用同一轮事件。
            DispatchQueue.main.async { next() }
        }
        DispatchQueue.main.async { next() }
    }

    /// 悬停开合时序回归（--visual-preview-hover-test）：几何与指针位置全部注入固定值，
    /// 不依赖真实鼠标/屏幕。真实 tracking 事件（鼠标划过图标/面板）仍可能扰动，
    /// 测试须逐个运行、勿在菜单栏上移动鼠标。第 8 步 toggleHoverPanel 的 setEnabled(true)
    /// 会把真实图标 tracking 装回，步末已再次 detachTrackingForTesting 隔离第 9 步合成时序；
    /// 面板 tracking 仍会在每次 openPanel 重装（真实光标压在面板上时可能扰动，同 GlmUsage 取舍）。
    private func testHoverPresentation() {
        func fail(_ message: String) -> Never { fputs("KimiUsage hover test: FAIL \(message)\n", stderr); exit(1) }
        guard let hover = panelHoverController, hover.isEnabled else {
            fail("hover controller missing or disabled")
        }
        // 断开真实 tracking：预览图标会真的出现在菜单栏，真实光标的 enter/exit 会取消合成时序
        hover.detachTrackingForTesting()
        let iconRect = NSRect(x: 1200, y: 1055, width: 40, height: 24)
        let panelRect = NSRect(x: 1180, y: 640, width: 340, height: 400)
        hover.statusItemFrame = { iconRect }
        hover.panelFrame = { panelRect }
        func wait(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
        func expectShown(_ shown: Bool, _ step: String) {
            guard panelController.isOpen == shown else {
                fail("\(step): expected shown=\(shown), actual=\(panelController.isOpen), hoverMarked=\(panelPresentedByHover), controllerEnabled=\(hover.isEnabled)")
            }
            print("KIMI_HOVER_TEST \(step): ok")
        }
        // 固定指针位置的便捷写法
        func pointAt(_ x: CGFloat, _ y: CGFloat) { hover.pointerLocation = { NSPoint(x: x, y: y) } }

        // 起始态：自动开面板（点击语义）先关掉，从关闭态起跑
        if panelController.isOpen { togglePanel() }
        wait(0.3)
        expectShown(false, "initial-close")

        // 1. 图标驻留 0.2s 才打开；0.1s 不开
        pointAt(iconRect.midX, iconRect.midY)
        hover.iconEntered()
        wait(0.1)
        guard !panelController.isOpen else { fail("dwell 0.1s must not open") }
        wait(0.5)
        expectShown(true, "dwell-opens")
        guard panelPresentedByHover, panelController.displayedAccountLineForTest == "当前账号" else {
            fail("hover-open must hide the account")
        }

        // 2. 图标→面板跨桥区：先排 hide 后被面板 enter 取消，保持打开
        pointAt(panelRect.midX, panelRect.midY)
        hover.iconExited()
        wait(0.05)
        hover.panelEntered()
        wait(0.6)
        expectShown(true, "icon-to-panel-keeps-open")

        // 3. 离开面板（远离）→ 0.3s 收起
        pointAt(200, 300)
        hover.panelExited()
        wait(0.15)
        guard panelController.isOpen else { fail("0.15s after leave must still be open") }
        wait(0.45)
        expectShown(false, "leave-closes")
        guard !panelPresentedByHover else { fail("close must reset presentedByHover") }

        // 4. 驻留未满即离开 → 取消打开（控制器层 iconExited 对未决 .show 的 cancelPending；
        //    幽灵自开最典型事故点：纯逻辑 token 取消之外的真实时序覆盖）
        pointAt(iconRect.midX, iconRect.midY)
        hover.iconEntered()
        wait(0.05)
        hover.iconExited()
        wait(0.5)
        expectShown(false, "dwell-cancel-on-early-exit")

        // 5. 重新悬停打开 → 首次点击=pin（不关闭）；pin 后离开图标不收
        pointAt(iconRect.midX, iconRect.midY)
        hover.iconEntered()
        wait(0.6)
        expectShown(true, "reopens-by-dwell")
        togglePanel()
        guard panelController.isOpen, !panelPresentedByHover else { fail("first click on hover-open panel must pin") }
        print("KIMI_HOVER_TEST click-pins: ok")
        hover.iconExited()
        wait(0.6)
        expectShown(true, "pinned-survives-icon-exit")
        guard panelController.displayedAccountLineForTest == "示例用户（100****0000）" else { fail("pin did not restore account") }

        // 6. pin 后再点 → 关闭
        togglePanel()
        expectShown(false, "second-click-closes")

        // 7. 面板内点击=pin：走真实链路——合成 mouseDown 的 window 为面板窗口，经面板
        //    local monitor 命中 onPanelBodyClick 由宿主复位（与 key-test 的 NSApp.sendEvent
        //    合成先例同款，同步派发、确定性通过）。落点取窗口左缘背景区（x=2pt，在卡片
        //    16pt 边距之外的空槽），无控件接管、无关闭副作用。断言同时区分两条失败路径：
        //    monitor 误判外点关面板（isOpen=false）与宿主接线断裂（flag 未复位）。
        pointAt(iconRect.midX, iconRect.midY)
        hover.iconEntered()
        wait(0.6)
        guard panelController.isOpen, panelPresentedByHover else { fail("reopens-by-dwell again") }
        guard let panelWindow = panelController.keyWindowForPreview(),
              let panelDown = NSEvent.mouseEvent(with: .leftMouseDown,
                  location: NSPoint(x: 2, y: panelWindow.frame.height / 2), modifierFlags: [],
                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panelWindow.windowNumber,
                  context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
              let panelUp = NSEvent.mouseEvent(with: .leftMouseUp,
                  location: NSPoint(x: 2, y: panelWindow.frame.height / 2), modifierFlags: [],
                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panelWindow.windowNumber,
                  context: nil, eventNumber: 0, clickCount: 1, pressure: 0) else {
            fail("panel window or synthetic mouse event missing")
        }
        NSApp.sendEvent(panelDown)
        NSApp.sendEvent(panelUp)
        guard panelController.isOpen, !panelPresentedByHover else {
            fail("panel-body click must pin via local monitor onPanelBodyClick (isOpen=\(panelController.isOpen), hoverMarked=\(panelPresentedByHover))")
        }
        print("KIMI_HOVER_TEST panel-click-pin-via-monitor: ok")
        hover.panelExited()
        wait(0.6)
        expectShown(true, "panel-click-pinned-survives-exit")
        togglePanel()
        expectShown(false, "close-after-panel-pin")

        // 8. 经菜单真实动作切换悬停，检查隐私项跟随启用，且不丢失独立勾选值。
        //    第二次翻转 setEnabled(true) 会装回真实图标 tracking：步末必须再次断离，
        //    否则第 9 步的合成驻留会被真实光标划过菜单栏触发 iconExited 取消而假 FAIL。
        func checkedMenu(_ enabled: Bool, privacy: NSControl.StateValue) -> NSMenu {
            let menu = panelController.makePanelSettingsMenu()
            guard hover.isEnabled == enabled,
                  menu.items[6].state == (enabled ? .on : .off),
                  menu.items[7].isEnabled == enabled, menu.items[7].state == privacy else {
                fail("hover/privacy states inconsistent")
            }
            return menu
        }
        for state in [NSControl.StateValue.on, .off] {
            checkedMenu(true, privacy: state).performActionForItem(at: 6)
            checkedMenu(false, privacy: state).performActionForItem(at: 7)
            checkedMenu(false, privacy: state).performActionForItem(at: 6)
            checkedMenu(true, privacy: state).performActionForItem(at: 7)
        }
        _ = checkedMenu(true, privacy: .on)
        hover.detachTrackingForTesting()
        print("KIMI_HOVER_TEST settings-toggle: ok")

        // 9. 关闭开关时仍处 hover 呈现的面板应收起（toggleHoverPanel 委托的控制器行为）；
        //    直接调控制器以隔离 preview 下「偏好值≠arg 启用态」的分叉
        hover.iconEntered()
        wait(0.6)
        guard panelController.isOpen, panelPresentedByHover else { fail("reopen for disable test") }
        hover.setEnabled(false)
        wait(0.2)
        expectShown(false, "disable-while-hover-open-closes")
        hover.setEnabled(true)

        print("KimiUsage hover test: PASS")
        exit(0)
    }

    // The fake transport lets overlapping checks complete through the normal main-queue path.
    private func runPreviewUpdateTest() {
        typealias Reply = (Data?, URLResponse?, Error?) -> Void
        var replies: [Reply] = []
        var completions = 0
        var requests: [URLRequest] = []
        let checker = UpdateChecker(localVersion: "v1.0.0") { request, reply in requests.append(request); replies.append(reply) }
        func fail(_ message: String) { fputs("KimiUsage update test: FAIL: \(message)\n", stderr); exit(1) }
        func response(_ status: Int, etag: String? = nil) -> HTTPURLResponse {
            HTTPURLResponse(url: UpdateCheck.apiURL, statusCode: status, httpVersion: nil,
                            headerFields: etag.map { ["ETag": $0] })!
        }
        checker.check { completions += 1 }
        checker.check(force: true) { completions += 1 }
        guard replies.count == 1 else { return fail("overlapping checks started extra requests") }
        replies.removeFirst()(nil, nil, NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            guard completions == 2, checker.lastError else { return fail("concurrent error callbacks") }
            checker.check(force: true) { completions += 1 }
            guard replies.count == 1 else { return fail("forced retry") }
            replies.removeFirst()(Data("{\"tag_name\":\"invalid\"}".utf8), response(200), nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                guard completions == 3, checker.lastError else { return fail("invalid release reported success") }
                checker.check(force: true) { completions += 1 }
                let release = """
                    [{"tag_name":"v999.0.0","draft":false,"prerelease":false,
                      "body":"版本说明","assets":[{"name":"KimiUsage.zip"},{"name":"KimiUsage.zip.sha256"}]}]
                    """
                replies.removeFirst()(Data(release.utf8), response(200, etag: "fixture"), nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    guard completions == 4, !checker.lastError, checker.available, checker.targetTag == "v999.0.0", checker.releaseNotes == "版本说明" else { return fail("successful release check") }
                    checker.check(force: true) { completions += 1 }
                    guard requests.last?.value(forHTTPHeaderField: "If-None-Match") == "fixture" else {
                        return fail("ETag not reused")
                    }
                    replies.removeFirst()(nil, response(304), nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        guard completions == 5, !checker.lastError, checker.available, checker.targetTag == "v999.0.0", checker.releaseNotes == "版本说明" else { return fail("cached 304") }
                        checker.check(force: true) {
                            checker.check(force: true) {
                                guard !checker.lastError, checker.targetTag == "v999.0.0" else {
                                    return fail("release check after ETag removal")
                                }
                                print("KimiUsage update check test: PASS")
                                exit(0)
                            }
                            guard requests.last?.value(forHTTPHeaderField: "If-None-Match") == nil else {
                                return fail("retained stale ETag after a 200 without one")
                            }
                            replies.removeFirst()(Data(release.utf8), response(200), nil)
                        }
                        replies.removeFirst()(Data(release.utf8), response(200), nil)
                    }
                }
            }
        }
    }

    private func runPreviewKeyTest(button: NSStatusBarButton) {
        func fail(_ message: String) { fputs("KimiUsage key event test: FAIL: \(message)\n", stderr); exit(1) }
        func send(_ character: String, _ keyCode: UInt16) {
            guard let window = panelController.keyWindowForPreview(),
                  let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                      timestamp: 0, windowNumber: window.windowNumber, context: nil,
                      characters: character, charactersIgnoringModifiers: character,
                      isARepeat: false, keyCode: keyCode) else { fail("cannot create event"); return }
            NSApp.sendEvent(event)
        }
        guard let keyWindow = panelController.keyWindowForPreview(),
              let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                  windowNumber: keyWindow.windowNumber, context: nil, characters: "\u{1b}",
                  charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else { return fail("escape event") }
        NSApp.sendEvent(escape)
        guard !panelController.isOpen else { return fail("Escape") }
        button.performClick(nil)
        guard panelController.isOpen else { return fail("reopen after Escape") }
        // AppKit 的合成快捷键会同步等待按钮反馈。以首个请求开始时刻为基准，
        // 在 200ms 忙碌门槛和 300ms 夹具回包之间取样，避免把按键耗时再算一次。
        let busyCheck = DispatchTime.now() + 0.25
        send("r", 15)
        send("r", 15)
        guard previewRefreshCount == 1, manualRefreshInFlight, !manualRefreshBusyVisible else { return fail("immediate refresh lock") }
        DispatchQueue.main.asyncAfter(deadline: busyCheck) {
            guard self.manualRefreshBusyVisible else { return fail("delayed refresh label") }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            let changed = CommandLine.arguments.contains("--visual-preview-refresh-change")
            guard !self.manualRefreshInFlight, self.panelController.footerContainerForTest.subviews.contains(where: {
                self.panelController.containsReceiptForPreview($0, changed ? "5H/1M 已变" : "额度无变化")
            }) else { return fail("refresh receipt (open=\(self.panelController.isOpen), busy=\(self.manualRefreshInFlight))") }
            if changed {
                let cards = self.panelController.arrangedContentViewsForTest
                let rows: [(title: String, value: NSTextField)]
                if self.panelController.usesMoon {
                    rows = cards.compactMap { $0 as? MoonQuotaSection }
                        .flatMap { $0.readings.map { ($0.quota.title, $0.valueLabel) } }
                } else {
                    rows = cards.compactMap { $0 as? QuotaSectionView }
                        .flatMap { $0.contentStack.arrangedSubviews.compactMap { $0 as? QuotaWindowView } }
                        .map { ($0.title, $0.remainingLabel) }
                }
                let highlights = rows.filter { $0.value.layer?.animation(forKey: "panel.refresh") != nil }
                let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                    || CommandLine.arguments.contains("--visual-preview-reduce-motion")
                guard rows.count == 2, highlights.map({ $0.title }) == (reduce ? [] : ["5 小时", "月度"])
                    else { return fail("changed quota highlights") }
            }
            // 刷新不再收起面板（与点击「立即刷新」同路径），随后手动走关闭→重开→⌘Q
            guard self.previewRefreshCount == 1, self.panelController.isOpen else { return fail("Command-R") }
            button.performClick(nil)
            guard !self.panelController.isOpen else { return fail("toggle close") }
            button.performClick(nil)
            guard self.panelController.isOpen else { return fail("toggle reopen") }
            send("q", 12)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                guard self.previewQuitCount == 1, !self.panelController.isOpen else { return fail("Command-Q") }
                print("KimiUsage key event test: PASS")
                exit(0)
            }
        }
    }

    private func manualUpdateCheck() {
        if visualPreview { panelController.setUpdateMessage("预览模式：未联网检查更新", dismissAfter: 3); return }
        panelController.setUpdateMessage("正在检查更新…")
        UpdateChecker.shared.check(force: true) { [weak self] in
            guard let self = self else { return }
            self.rebuildMenu()
            self.panelController.setUpdateMessage(UpdateChecker.shared.lastError ? "检查失败，请稍后重试" : (UpdateCheck.normalized(BuildInfo.version) == nil ? "当前版本无法比较" : (UpdateChecker.shared.available ? "发现新版本" : "已是最新版本")), dismissAfter: 3)
        }
    }

    // MARK: 开机自启（LaunchAgent）

    private var launchAgentPath: String {
        NSHomeDirectory() + "/Library/LaunchAgents/\(launchAgentLabel).plist"
    }

    private func isLoginItemEnabled() -> Bool {
        FileManager.default.fileExists(atPath: launchAgentPath)
    }

    // MARK: LaunchAgent 即时生效（偏好决定 bootstrap，加载态决定 bootout）
    // 仅 UI 开关路径调用（visualPreview 已在 onToggleLogin guard），绝不进 --self-test。
    // launchctl 不存在（try run 抛错）/非零退出/被信号终止统一按失败返回。
    private func launchctlSucceeded(_ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            NSLog("[KimiUsage] launchctl %@ spawn failed: %@", arguments.first ?? "", error.localizedDescription)
            return false
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            NSLog("[KimiUsage] launchctl %@ failed: status %d", arguments.joined(separator: " "), process.terminationStatus)
            return false
        }
        return true
    }

    /// launchctl print 的 program 值（已加载 job 的可执行路径）；job 未加载 / launchctl
    /// 失败 / 输出无法解析 → nil。解析口径与 update.sh 的 awk 一致（首个 program = 行）。
    private func launchctlLoadedProgram(_ jobSpecifier: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", jobSpecifier]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            NSLog("[KimiUsage] launchctl print spawn failed: %@", error.localizedDescription)
            return nil
        }
        // 先读完管道再等退出（print 输出远小于管道缓冲，无阻塞风险）
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if let range = trimmed.range(of: "program = ") {
                return String(trimmed[range.upperBound...])
            }
        }
        return nil
    }

    private var launchAgentDomain: String { "gui/\(getuid())" }

    /// 首次生产启动自动开启自启（默认开，用户决策）：按 LoginItemDecision 三态执行。
    /// 只在真实生产启动路径运行——--self-test 与所有 --visual-preview* 绝不触碰 LaunchAgent
    /// （沿用 onToggleLogin 既有约定）。plist 缺失且从未显式关闭时走与显式 ON 相同的
    /// installLoginItem(notifyPanel: false)：启动时面板未开，面板提示不可见，失败仅
    /// NSLog（含解析出的 exec 路径，便于瞬态排查）；plist 写失败下次启动自然重试，
    /// bootstrap 失败/非托管跳过则 plist 已写入、下次登录 launchd 加载生效。
    private func autoInstallLoginItemIfNeeded() {
        guard !visualPreview else { return }
        let optedOut = UserDefaults.standard.bool(forKey: LoginItemDecision.optedOutDefaultsKey)
        guard LoginItemDecision.autoInstallNeeded(plistExists: isLoginItemEnabled(), optedOut: optedOut) else { return }
        NSLog("[KimiUsage] plist missing without opt-out: auto-enabling login item (default on), exec=%@",
              Bundle.main.executablePath ?? "(nil)")
        installLoginItem(notifyPanel: false)
    }

    /// 显式开关自启（唯一入口：⚙ 面板设置菜单，经 loginItemToggleHandler 闭包注入）。
    /// 显式 OFF 置 login.item.optedOut（自动安装此后不再重装），ON 清除标记恢复默认开语义；
    /// plist 真值优先于标记（判定在 LoginItemDecision），标记不一致无副作用。
    @objc private func onToggleLogin() {
        guard !visualPreview else { return }
        if isLoginItemEnabled() {
            // 先置 opt-out 标记再删 plist：两步之间被杀的最坏态收敛为「plist 在 + 标记在」，
            // plist 真值胜出（LoginItemDecision 不会自动重装，最多残留一个无害标记）；
            // 反序的话被杀会留下「plist 缺失 + 无标记」，显式 OFF 被下次启动静默自动重装回滚。
            UserDefaults.standard.set(true, forKey: LoginItemDecision.optedOutDefaultsKey)
            removeLoginItem()
        } else {
            installLoginItem()
            UserDefaults.standard.removeObject(forKey: LoginItemDecision.optedOutDefaultsKey)
        }
        updateUI()
    }

    private func nextLoginItemOpSeq() -> Int {
        loginItemSeqLock.lock(); defer { loginItemSeqLock.unlock() }
        loginItemOpSeq += 1
        return loginItemOpSeq
    }

    private func isLatestLoginItemOp(_ seq: Int) -> Bool {
        loginItemSeqLock.lock(); defer { loginItemSeqLock.unlock() }
        return loginItemOpSeq == seq
    }

    /// 安装 LaunchAgent plist + 加载态校正 bootstrap：显式 ON 与自动安装共用。
    /// plist 写入保持在主线程同步完成（确保 isLoginItemEnabled 与 optedOut 落盘顺序即时一致）；
    /// launchctl 外部子进程放在私有串行队列异步执行，并按递增 opSeq 丢弃过期动作，防止快速连点乱序覆盖。
    /// 失败明确报错不静默：显式开关路径 NSLog + 面板提示（用户在面板前，提示可见）；
    /// 自动安装路径（notifyPanel=false）仅 NSLog——启动时面板未开，5s 面板提示形同虚设。
    /// plist 写失败下次启动重跑决策自然重试；bootstrap 失败/非托管跳过 → 下次登录生效。
    private func installLoginItem(notifyPanel: Bool = true) {
        let opSeq = nextLoginItemOpSeq()
        func reportSync(_ message: String, _ log: String) {
            if notifyPanel { panelController.setUpdateMessage(message, dismissAfter: 5) }
            NSLog("[KimiUsage] %@", log)
        }
        func reportAsync(_ message: String, _ log: String) {
            NSLog("[KimiUsage] %@", log)
            guard notifyPanel else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isLatestLoginItemOp(opSeq) else { return }
                self.panelController.setUpdateMessage(message, dismissAfter: 5)
            }
        }
        let exec = Bundle.main.executablePath ?? ""
        let plistPath = launchAgentPath
        let domain = launchAgentDomain
        let label = launchAgentLabel
        let xpcServiceName = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"]
        do {
            // PropertyListSerialization 生成 XML：可执行路径含 & < > 等字符时字符串插值会产生非法 plist，
            // launchd 静默忽略，开机自启失效且用户无感知
            // KeepAlive 仅在非正常退出（崩溃/被 kill）时重启：菜单「退出」走 exit 0，launchd 不再复活进程
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": [exec],
                "RunAtLoad": true,
                "KeepAlive": ["SuccessfulExit": false]
            ]
            try LaunchAgentFiles.writePlist(plist, to: plistPath)
        } catch {
            reportSync("开机自启设置失败：\(error.localizedDescription)",
                       "LaunchAgent install failed: \(error.localizedDescription)")
            return
        }
        // 先探测加载态再动作（后台串行队列，不阻塞主线程）。job 已加载且指向当前副本 = 已生效
        // （上次 OFF 时 bootout 失败遗留的「plist 缺失 + job 在跑」中间态恢复）——对已加载 label
        // 重复 bootstrap 必失败，报「服务加载失败」会与事实相反；job 指向旧路径（app 被移动）
        // → bootout + bootstrap 校正，否则 KeepAlive 持续拉旧副本；job 未加载时 bootstrap 带
        // RunAtLoad 会立即 spawn 第二实例，仅当当前进程确为本 job 的 launchd 托管实例才允许尝试，
        // 否则跳过、留待下次登录生效。失败明确报错不静默，plist 保留。
        let jobSpecifier = "\(domain)/\(label)"
        loginItemQueue.async { [weak self] in
            guard let self, self.isLatestLoginItemOp(opSeq) else { return }
            if let loadedProgram = self.launchctlLoadedProgram(jobSpecifier) {
                guard self.isLatestLoginItemOp(opSeq) else { return }
                if loadedProgram != exec {
                    let bootedOut = self.launchctlSucceeded(["bootout", jobSpecifier])
                    guard self.isLatestLoginItemOp(opSeq) else { return }
                    if !(bootedOut && self.launchctlSucceeded(["bootstrap", domain, plistPath])) {
                        reportAsync("开机自启已写入，但已加载的旧服务未能校正（下次登录仍会生效）",
                                    "LaunchAgent reload correction failed")
                    }
                }
            } else if !LoginItemDecision.isLaunchdManaged(xpcServiceName: xpcServiceName, label: label) {
                // 手动启动（Finder/open/update.sh open -n/终端直启）：launchd 不认识当前
                // 进程，bootstrap 会经 RunAtLoad 立即再 spawn 一个全新实例造成双开；
                // 仅写 plist 留待下次登录 launchd 加载生效（与自动安装同语义）。
                guard self.isLatestLoginItemOp(opSeq) else { return }
                reportAsync("开机自启已写入，下次登录生效",
                            "LaunchAgent bootstrap skipped: current process not launchd-managed, plist effective at next login")
            } else {
                guard self.isLatestLoginItemOp(opSeq) else { return }
                if !self.launchctlSucceeded(["bootstrap", domain, plistPath]) {
                    reportAsync("开机自启已写入，但服务加载失败（下次登录仍会生效）",
                                "LaunchAgent bootstrap failed")
                }
            }
        }
    }

    /// 移除 LaunchAgent：显式 OFF 共用。plist 同步在主线程删除（承接 optedOut 先写再删的崩溃安全不变量，
    /// 并让 isLoginItemEnabled 即刻生效）；加载态 bootout 在私有串行队列异步执行，job 未加载属幂等正常态，
    /// bootout 失败明确报错（KeepAlive 会在重启前继续复活进程），plist 仍保持已删除。
    private func removeLoginItem() {
        let opSeq = nextLoginItemOpSeq()
        let plistPath = launchAgentPath
        let domain = launchAgentDomain
        let label = launchAgentLabel
        do {
            try FileManager.default.removeItem(atPath: plistPath)
        } catch {
            panelController.setUpdateMessage("开机自启设置失败：\(error.localizedDescription)", dismissAfter: 5)
            NSLog("[KimiUsage] LaunchAgent remove failed: %@", error.localizedDescription)
            return
        }
        let jobSpecifier = "\(domain)/\(label)"
        loginItemQueue.async { [weak self] in
            guard let self, self.isLatestLoginItemOp(opSeq) else { return }
            guard self.launchctlSucceeded(["print", jobSpecifier]) else { return }
            guard self.isLatestLoginItemOp(opSeq) else { return }
            if !self.launchctlSucceeded(["bootout", jobSpecifier]) {
                NSLog("[KimiUsage] LaunchAgent bootout failed")
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isLatestLoginItemOp(opSeq) else { return }
                    self.panelController.setUpdateMessage("开机自启已关闭，但已加载的服务未能退出（重启前可能继续驻留）", dismissAfter: 5)
                }
            }
        }
    }

    @objc private func onRefresh() {
        guard !manualRefreshInFlight else { return }
        if visualPreview {
            previewRefreshCount += 1
            // 离线预览「刷新中…」按钮态：仅内存置位 0.3s（不触网、不写盘），自愈恢复
            setManualRefreshInFlight(true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                if CommandLine.arguments.contains("--visual-preview-refresh-change") {
                    self?.usage.fiveHourUsed = 0.32
                    self?.usage.monthUsed = 0.421 // 58% before and after; must still highlight the month
                }
                self?.setManualRefreshInFlight(false)
            }
        } else { refresh(manual: true) }
    }

    // 更新检查完成后无条件重建菜单：横幅出现/消失都靠它自愈（刷新周期 ≤10s 也会兜底重建）
    private func checkForUpdate() {
        UpdateChecker.shared.check { [weak self] in self?.updateUI() }
    }

    @objc private func onUpdateApp() {
        guard !visualPreview, !UpdateProgressController.shared.isActive,
              let tag = UpdateChecker.shared.targetTag else { return }
        panelController.showUpdateConfirmation(tag: tag, notes: UpdateChecker.shared.releaseNotes)
    }

    private func startConfirmedUpdate(tag: String, notes: String) {
        guard !visualPreview, !UpdateProgressController.shared.isActive,
              UpdateChecker.shared.targetTag == tag, UpdateChecker.shared.releaseNotes == notes else {
            panelController.setUpdateMessage("版本信息已变更，请重新查看更新", dismissAfter: 5)
            return
        }
        // App Translocation：从下载目录直接运行的应用被挂载到只读位置，原地更新必然失败，
        // 在发起更新前拦截并给出安装指引，而不是让脚本在暂存阶段报错。
        if Bundle.main.bundleURL.path.contains("/AppTranslocation/") {
            let alert = NSAlert()
            alert.messageText = "无法原地更新"
            alert.informativeText = "KimiUsage 正在从临时位置运行（App Translocation），无法原地替换。\n请退出应用，把 KimiUsage.app 拖入「应用程序」文件夹后从那里打开。"
            alert.addButton(withTitle: "好")
            alert.runModal()
            return
        }
        guard let script = Bundle.main.path(forResource: "update", ofType: "sh") else {
            NSWorkspace.shared.open(UpdateCheck.releasesPage); return
        }
        UpdateProgressController.shared.start(script: script, targetTag: tag, appPath: Bundle.main.bundleURL.path)
    }

    @objc func onQuit() { if visualPreview && CommandLine.arguments.contains("--visual-preview-key-test") { previewQuitCount += 1 } else { NSApp.terminate(nil) } }
}

// 驱动真实刷新调度及回调，配置、网络和本地扫描全部替换为临时数据。
// 不启动应用、不注册状态栏，也不建立历史仓库。
private extension AppDelegate {
    func verifyAccountRefresh(at file: URL) throws {
        guard Fetcher.configPathOverride == file.path, statusItem == nil else {
            throw KimiOfflineRegression.Failure(description: "account fixture was not isolated")
        }
        func check(_ ok: Bool, _ message: String) throws {
            if !ok { throw KimiOfflineRegression.Failure(description: message) }
        }
        func awaitState(_ condition: () -> Bool, _ message: String) throws {
            let deadline = Date().addingTimeInterval(5)
            while !condition() && deadline > Date() {
                _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
            try check(condition(), message)
        }
        func login(_ id: String) throws {
            let doc = ["credentials": ["kimiWeb": ["accessToken": id], "kimiCode": ["apiKey": id]]]
            try JSONSerialization.data(withJSONObject: doc).write(to: file)
        }
        scanStatistics = {
            let days: TokenAggregator.ModelDays = ["2026-01-01": ["fixture": [12, 3]]]
            return TokenAggregator.BothStats(asOf: Date(), workDays: days, cliDays: [:],
                workError: nil, cliError: nil, workFailedFiles: 0, cliFailedFiles: 0,
                mergedDays: days, daily: TokenAggregator.dailyTotals(days), tools: [], cache: .init())
        }
        var codePayload = #"{"usages":{"limit_5h":{"used_ratio":0.2},"limit_7d":{"used_ratio":0.4},"limit_month_total":{"used_ratio":0.35}}}"#
        var profile = #"{"name":"fixture","phone":"100****0000"}"#
        var profileStatus = 200
        var codeStatus = 200
        var codeError: URLError?
        var replies: [() -> Void] = []
        Fetcher.transport = { request, completion in
            let url = request.url!
            let body: String
            switch url.lastPathComponent {
            case "usages": body = codePayload
            case "GetSubscription": body = #"{"balances":[{"feature":"FEATURE_OMNI","amountUsedRatio":0.6}]}"#
            default: body = profile
            }
            let status = url.lastPathComponent == "user" ? profileStatus : url.lastPathComponent == "usages" ? codeStatus : 200
            let error = url.lastPathComponent == "usages" ? codeError : nil
            replies.append {
                if let error { completion(nil, nil, error); return }
                completion(Data(body.utf8), HTTPURLResponse(url: url, statusCode: status,
                           httpVersion: nil, headerFields: nil), nil)
            }
        }
        func deliver() {
            let current = replies
            replies.removeAll()
            current.forEach { $0() }
        }

        try Data("{bad".utf8).write(to: file)
        refresh(manual: true)
        try awaitState({ !self.manualRefreshInFlight }, "offline refresh did not finish")
        try check(replies.isEmpty && usage.scanCompleted && usage.daily["2026-01-01"] == [12, 3] &&
                  usage.fiveHourError?.contains("登录") == true && historySnapshot.loaded,
                  "missing configuration hid login guidance or prevented local statistics")

        try login("fixture-a")
        refresh()
        try check(replies.count == 3, "first login did not start a full refresh")
        try Data("{bad".utf8).write(to: file)
        deliver()
        try awaitState({ self.tokenSnapshotVersion == 2 }, "unreadable configuration lost local scan")
        try check(usage.accountName == nil && usage.monthUsed == nil, "unverified account data was accepted")
        try login("fixture-a")
        refresh()
        try check(replies.count == 3, "configuration recovery waited for the five-minute refresh")
        deliver()
        try awaitState({ self.usage.hasCompleteQuota && self.usage.accountPhone == "100****0000" }, "account retry did not recover")
        try check(usage.monthUsed == 0.35 && usage.monthSource == .code && usage.sevenDayUsed == 0.4,
                  "explicit weekly window or Code monthly precedence lost")
        func fastAttempt(status: Int = 200, error: URLError? = nil) throws {
            codeStatus = status
            codeError = error
            refresh()
            try check(replies.count == 1, "unexpected extra request while testing automatic retries")
            deliver()
            var drained = false
            DispatchQueue.main.async { drained = true }
            try awaitState({ drained }, "automatic retry did not finish")
        }
        let originalFive = lastFiveHourSuccessAt
        let originalMonth = lastMonthSuccessAt
        try fastAttempt(status: 503)
        try check(deferFiveHourBadge && deferMonthBadge && usage.fiveHourError == "HTTP 503"
                  && usage.monthError == "HTTP 503" && lastFiveHourSuccessAt == originalFive
                  && lastMonthSuccessAt == originalMonth, "first failure hid diagnostics or advanced the success time")
        try fastAttempt(error: URLError(.timedOut))
        try check(!deferFiveHourBadge && !deferMonthBadge, "a repeated network failure was masked")
        try fastAttempt()
        try fastAttempt(error: URLError(.networkConnectionLost))
        try check(deferFiveHourBadge && deferMonthBadge, "temporary connectivity failure should allow one retry")
        try fastAttempt()
        try fastAttempt(status: 401)
        try check(!deferFiveHourBadge && !deferMonthBadge, "an authentication error was masked")
        try fastAttempt()
        try check(usage.hasCompleteQuota && !deferFiveHourBadge && !deferMonthBadge, "successful retry left an error")
        let previousFive = lastFiveHourSuccessAt
        let previousWeek = lastSevenDaySuccessAt
        codePayload = #"{"usages":{"limit_5h":{"used_ratio":0.9,"reset_time":"2020-01-01T00:00:00Z"},"limit_7d":{"used_ratio":0.8,"reset_time":"2020-01-01T00:00:00Z"},"limit_month_total":{"used_ratio":0.36}}}"#
        refresh()
        deliver()
        try awaitState({ self.usage.monthUsed == 0.36 }, "valid month lost when other windows expired")
        try check(lastFiveHourSuccessAt == previousFive && lastSevenDaySuccessAt == previousWeek &&
                  usage.fiveHourError == QuotaOverview.awaitingReset && usage.sevenDayError == QuotaOverview.awaitingReset,
                  "expired 5H or weekly response advanced success timestamps")
        codePayload = #"{"usage":{"limit":100,"remaining":100},"usages":{"limit_5h":{"used_ratio":0.21},"limit_month_total":{"used_ratio":0.39}}}"#
        try check(usage.accountPhone == "100****0000" && lastMonthSuccessAt != nil, "account retry lost profile")

        let lastMonth = lastMonthSuccessAt
        let scanVersion = tokenSnapshotVersion
        refresh()
        try check(replies.count == 1, "fast refresh unexpectedly requested account details")
        deliver()
        var fastFinished = false
        DispatchQueue.main.async { fastFinished = true }
        try awaitState({ fastFinished }, "fast refresh did not drain")
        try check(usage.monthUsed == 0.39 && lastMonthSuccessAt != lastMonth &&
                  usage.sevenDayUsed == nil && lastSevenDaySuccessAt == nil && usage.sevenDayError == nil &&
                  usage.accountPhone == "100****0000" && tokenSnapshotVersion == scanVersion &&
                  usage.scanCompleted && usage.daily["2026-01-01"] == [12, 3],
                  "fast refresh did not update both windows independently of profile and device statistics")

        func refreshProfile(_ body: String, status: Int = 200) throws {
            profile = body
            profileStatus = status
            let next = tokenSnapshotVersion + 1
            refresh(manual: true)
            try check(replies.count == 3, "profile refresh did not start")
            deliver()
            try awaitState({ self.tokenSnapshotVersion == next }, "profile refresh did not finish")
        }
        codeStatus = 503
        try refreshProfile(profile)
        try check(!deferFiveHourBadge && !deferMonthBadge && usage.fiveHourError != nil,
                  "manual failure must surface immediately")
        codeStatus = 200
        try refreshProfile("{}", status: 503)
        try check(usage.accountName == "fixture" && usage.accountPhone == "100****0000",
                  "a failed account request erased the last good profile")
        try refreshProfile(#"{"name":"renamed"}"#)
        try check(usage.accountName == "renamed" && usage.accountPhone == nil,
                  "a successful profile response kept an obsolete phone")
        try refreshProfile("{}")
        try check(usage.accountName == nil && usage.accountPhone == nil, "empty profile kept the previous name")
        let nextScanVersion = tokenSnapshotVersion + 1
        refresh(manual: true)
        try check(replies.count == 3, "manual account refresh did not start")
        let late = replies
        replies.removeAll()
        try login("fixture-b")
        refresh()
        try check(replies.count == 3 && usage.accountName == nil && usage.accountPhone == nil &&
                  usage.fiveHourUsed == nil && usage.sevenDayUsed == nil && usage.monthUsed == nil &&
                  lastFiveHourSuccessAt == nil && lastSevenDaySuccessAt == nil && lastMonthSuccessAt == nil &&
                  usage.scanCompleted && usage.daily["2026-01-01"] == [12, 3], "switch retained old data or dropped device statistics")
        late.forEach { $0() }
        var drained = false
        DispatchQueue.main.async { drained = true }
        try awaitState({ drained }, "old quota callback did not drain")
        refresh()
        try check(replies.count == 3 && usage.fiveHourUsed == nil && usage.accountPhone == nil,
                  "old callback released the new gate or published an old response")
        try Data(#"{"credentials":{}}"#.utf8).write(to: file)
        deliver()
        try awaitState({ self.usage.monthError?.contains("登录") == true && self.usage.scanCompleted &&
                         self.tokenSnapshotVersion == nextScanVersion }, "logout during refresh was not observed")
        try check(usage.monthUsed == nil && usage.accountPhone?.isEmpty != false && historySnapshot.loaded &&
                  historySnapshot.current == nil && replies.isEmpty, "logout exposed old data")
    }
}

enum KimiOfflineRegression {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static func expect(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw Failure(description: message) }
    }

    /// Coordinator delivery recorder with an explicit completion signal —
    /// the offline regression waits on semaphores, never on sleep guesses.
    private final class HistorySnapshotRecorder {
        private let lock = NSLock()
        private var values: [QuotaCycleSnapshot] = []
        var count: Int { lock.lock(); defer { lock.unlock() }; return values.count }
        var last: QuotaCycleSnapshot? { lock.lock(); defer { lock.unlock() }; return values.last }
        func append(_ snapshot: QuotaCycleSnapshot) {
            lock.lock(); values.append(snapshot); lock.unlock()
        }
    }

    private static func awaitHistoryDelivery(_ semaphore: DispatchSemaphore, _ message: String) throws {
        if semaphore.wait(timeout: .now() + 5) == .timedOut {
            throw Failure(description: "quota history delivery timed out: \(message)")
        }
    }

    private static func verifyJSONLLineEndings(in root: URL) throws {
        let now = Date()
        let day = TokenAggregator.dayString(from: now)
        let ms = Int64(now.timeIntervalSince1970 * 1000)
        let usage = #"{"inputOther":8,"inputCacheRead":2,"output":1}"#
        let record = #"{"type":"usage.record","time":\#(ms),"model":"k3","usage":\#(usage),"text":"a\#u{2028}b"}"#
        let mirror = #"{"type":"context.append_loop_event","time":\#(ms),"event":{"usage":\#(usage)}}"#
        for cli in [false, true] {
            let dir = root.appendingPathComponent(cli ? "cli-crlf" : "work-crlf")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("wire.jsonl")
            let complete = record + "\r\n" + mirror + "\r\n" + record + "\n"
            try (complete + record + "\r").write(to: file, atomically: true, encoding: .utf8)
            var files: [String: TokenAggregator.FileScanState] = [:]
            _ = TokenAggregator.scan(roots: [dir.path], kimiOnly: cli, into: &files)
            try expect(files.values.first?.offset == UInt64(complete.utf8.count)
                       && files.values.first?.modelDays[day]?["k3"] == [20, 2]
                       && files.values.first?.cacheDays[day]?["k3"] == [4, 0],
                       "mixed CRLF/LF records lost, duplicated or read past the last LF (cli=\(cli))")

            // 末尾的 CR 与下一批的 LF 拼成完整换行；重复扫描不能再计一次。
            let append = try FileHandle(forWritingTo: file)
            try append.seekToEnd()
            try append.write(contentsOf: Data([0x0a]))
            try append.close()
            for _ in 0..<2 { _ = TokenAggregator.scan(roots: [dir.path], kimiOnly: cli, into: &files) }
            try expect(files.values.first?.days[day] == [30, 3]
                       && files.values.first?.cacheDays[day]?["k3"] == [6, 0],
                       "split CRLF was not consumed exactly once (cli=\(cli))")
        }
    }

    private static func verifyJSONLIntegrity(in root: URL) throws {
        typealias A = TokenAggregator
        let folder = root.appendingPathComponent("scan-integrity")
        let nested = folder.appendingPathComponent("nested")
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: nested)
        let file = nested.appendingPathComponent("session.jsonl")
        let now = Date()
        let day = A.dayString(from: now)
        let ms = Int64(now.timeIntervalSince1970 * 1000)
        func line(_ input: String, _ cached: String = "5") -> String {
            #"{"type":"usage.record","model":"k3","time":\#(ms),"usage":{"input_tokens":\#(input),"cache_read_input_tokens":\#(cached),"output_tokens":1}}"# + "\n"
        }
        var files: [String: A.FileScanState] = [:]
        func scan() -> Int {
            A.scan(roots: [folder.path, alias.path, nested.path], kimiOnly: true, into: &files).failedFiles
        }
        let good = line("10")
        let padding = String(repeating: "{}\n", count: 3500)
        let initial = good + padding + good
        try Data(initial.utf8).write(to: file)
        try expect(scan() == 0 && files.count == 1, "nested roots duplicated a file")
        let partition = A.partitionFileDays(files, partitions: [
            (.cli, [folder.path]), (.proma, [alias.path]), (.claude, [nested.path])
        ])
        try expect(partition.toolModelDays[.claude] == partition.allModelDays
                   && partition.toolModelDays.values.filter { !$0.isEmpty }.count == 1
                   && partition.toolCacheDays.values.filter { !$0.isEmpty }.count == 1
                   && partition.toolCacheDays[.claude]?[day]?["k3"] == [10, 0],
                   "overlapping roots duplicated totals or cache reads")
        files = try JSONDecoder().decode([String: A.FileScanState].self, from: ScanStateFile.encoded(files))
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data((good + padding + line("20") + good).utf8))
        try expect(scan() == 0 && files.values.first?.days[day] == [55, 3],
                   "changed end of consumed prefix was treated as append")
        try handle.write(contentsOf: Data((line("-10") + line("10", "true") + line("1e200") + good).utf8))
        for _ in 0..<2 {
            try expect(scan() == 1 && files.values.first?.days[day] == [70, 4]
                       && files.values.first?.cacheDays[day]?["k3"] == [20, 0],
                       "invalid token counts polluted totals, lost good rows or hid incomplete coverage")
        }
        try Data(good.utf8).write(to: file, options: .atomic)
        try expect(scan() == 0 && files.values.first?.days[day] == [15, 1], "repaired log stayed incomplete")
        // 升级不重读被初扫跳过的旧文件。后续真实追加须仍从头读取，不信任旧偏移。
        let old = folder.appendingPathComponent("archive.jsonl")
        try Data(good.utf8).write(to: old)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-40 * 86400)],
                                              ofItemAtPath: old.path)
        let oldKey = A.realPath(old.path)
        try expect(scan() == 0 && files[oldKey]?.days.isEmpty == true, "cold scan read an expired file")
        files[oldKey]?.scanRevision = 4
        try expect(scan() == 0 && files[oldKey]?.days.isEmpty == true && files[oldKey]?.scanRevision == 5,
                   "upgrading an unchanged expired file incurred a full read")
        let append = try FileHandle(forWritingTo: old)
        try append.seekToEnd()
        try append.write(contentsOf: Data(good.utf8))
        try append.close()
        try expect(scan() == 0 && files[oldKey]?.days[day] == [30, 2], "expired file did not recover when changed")
        let pipe = folder.appendingPathComponent("pipe.jsonl")
        try expect(mkfifo(pipe.path, 0o600) == 0 && scan() == 1 && files.count == 2,
                   "a named pipe must not stall the scan or enter the cache")
    }

    private static func verifyJSONLTimeZones(in root: URL) throws {
        var east = Calendar(identifier: .gregorian)
        east.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        var west = east
        west.timeZone = TimeZone(secondsFromGMT: -8 * 3600)!
        let event = east.startOfDay(for: Date())
        let eastDay = TokenAggregator.dayString(from: event, calendar: east)
        let westDay = TokenAggregator.dayString(from: event, calendar: west)
        let ms = Int64(event.timeIntervalSince1970 * 1000)
        let row = #"{"type":"usage.record","time":\#(ms),"model":"k3","usage":{"inputCacheRead":5,"output":1}}"# + "\n"
        for cli in [false, true] {
            let dir = root.appendingPathComponent(cli ? "cli-zone" : "work-zone")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("wire.jsonl")
            try row.write(to: file, atomically: true, encoding: .utf8)
            var files: [String: TokenAggregator.FileScanState] = [:]
            _ = TokenAggregator.scan(roots: [dir.path], kimiOnly: cli, calendar: east, into: &files)
            let encoded = try ScanStateFile.encoded(files)
            files = try JSONDecoder().decode([String: TokenAggregator.FileScanState].self, from: encoded)
            try expect(files.values.first?.days == [eastDay: [5, 1]]
                       && files.values.first?.dayTimeZoneID == east.timeZone.identifier,
                       "scan lost the original time zone (cli=\(cli))")

            _ = TokenAggregator.scan(roots: [dir.path], kimiOnly: cli, calendar: west, into: &files)
            try expect(files.values.first?.days == [westDay: [5, 1]]
                       && files.values.first?.modelDays == [westDay: ["k3": [5, 1]]]
                       && files.values.first?.cacheDays == [westDay: ["k3": [5, 0]]],
                       "unchanged JSONL kept the old day after a time zone change (cli=\(cli))")

            // 切回原时区时文件已有追加，旧前缀和新尾部仍应归入同一天。
            let append = try FileHandle(forWritingTo: file)
            try append.seekToEnd()
            try append.write(contentsOf: Data(row.utf8))
            try append.close()
            _ = TokenAggregator.scan(roots: [dir.path], kimiOnly: cli, calendar: east, into: &files)
            try expect(files.values.first?.days == [eastDay: [10, 2]]
                       && files.values.first?.cacheDays == [eastDay: ["k3": [10, 0]]],
                       "appended JSONL mixed two time zones (cli=\(cli))")
        }
    }

    private static func verifyMonthlyRefresh() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let next = now.addingTimeInterval(30 * 86_400)
        let expired = UsageData(fiveHourUsed: 0.2, monthUsed: 0.95, monthReset: now)
        let backup = UsageData(monthUsed: 0.05, monthReset: next)
        let prior = UsageData(monthUsed: 0.4, monthReset: now.addingTimeInterval(8 * 86_400))
        let invalid = Fetcher.parseCodeUsagePayload(["usages": ["limit_month_total":
            ["used_ratio": 1.2, "reset_time": Fmt.iso8601.string(from: prior.monthReset!)]]])
        for codeFirst in [true, false] {
            func round(_ code: UsageData, _ web: UsageData) -> UsageData {
                var result = UsageData()
                if codeFirst { result.applyCodeUsage(code, at: now) }
                result.applyMonthUsage(web, at: now)
                if !codeFirst { result.applyCodeUsage(code, at: now) }
                return result
            }
            let recovered = round(expired, backup)
            try expect(recovered.hasCompleteQuota && recovered.monthSource == .web
                       && recovered.monthUsed == 0.05 && recovered.monthReset == next
                       && recovered.monthObservedAt == now, "elapsed Code masked the new subscription")
            let waiting = round(expired, expired)
            try expect(waiting.monthError == QuotaOverview.awaitingReset && waiting.monthSource == nil
                       && waiting.monthUsed == nil && waiting.monthObservedAt == nil
                       && waiting.monthReset == now && !waiting.hasCompleteQuota,
                       "elapsed readings must not count as a successful refresh")
            let mismatch = round(invalid, backup)
            try expect(mismatch.monthUsed == nil && mismatch.monthError == "月度重置时间不一致",
                       "invalid Code ratio allowed an unrelated Web period")
            let loggedOut = round(UsageData(monthError: "未返回月度总额"), UsageData(monthError: "HTTP 401"))
            try expect(loggedOut.monthError == "HTTP 401", "sign-in guidance depends on response order")
            var currentWeb = UsageData()
            currentWeb.acceptMonth(recovered, includeWeb: true)
            var brokenCode = UsageData()
            brokenCode.applyCodeUsage(invalid, at: now.addingTimeInterval(10))
            currentWeb.acceptMonth(brokenCode, includeWeb: false)
            try expect(currentWeb.monthError == "月度重置时间不一致" && currentWeb.monthUsed == 0.05
                       && currentWeb.monthObservedAt == now && currentWeb.lastCodeMonthReset == nil,
                       "conflicting Code date silently allowed a cached Web balance")
            let noDate = round(UsageData(monthUsed: 0.3), backup)
            try expect(noDate.monthSource == .code && noDate.monthReset == nil,
                       "missing reset must not borrow a Web date")
            var live = UsageData()
            var good = UsageData()
            let before = now.addingTimeInterval(-10)
            good.applyCodeUsage(prior, at: before)
            live.acceptMonth(good, includeWeb: false)
            live.acceptMonth(waiting, includeWeb: true)
            live.acceptMonth(round(UsageData(monthError: "offline"), backup), includeWeb: true)
            try expect(live.monthError == "月度重置时间不一致" && live.monthUsed == 0.4
                       && live.lastCodeMonthReset == prior.monthReset && live.monthObservedAt == before,
                       "late expired response erased the last confirmed Code period")
            let warning = StackImage.Line.quota(label: "1M", used: live.monthUsed, stale: false,
                reset: live.monthReset, now: now, error: live.monthError)
            try expect(warning.label == "⚠ 1M" && warning.value == "60%",
                       "failed monthly refresh appeared current before the stale deadline")
            live.acceptMonth(good, includeWeb: false)
            try expect(live.monthError == nil, "successful recovery left a warning")

            let titled = Fetcher.parseMonthUsagePayload(["subscription": ["goods": ["title": "Plus"]]])
            for missing in [backup, Fetcher.parseMonthUsagePayload(["balances": [],
                                 "subscription": ["goods": ["title": "   "]]])] {
                live.acceptSubscription(round(prior, titled), signedIn: true)
                live.acceptSubscription(round(prior, UsageData(monthError: "offline")), signedIn: true)
                try expect(live.planName == "Plus", "Web failure erased the last subscription")
                live.acceptSubscription(round(prior, missing), signedIn: true)
                try expect(live.planName == nil, "successful Web response left a stale subscription")
            }
        }

        var state = QuotaCycleState()
        QuotaCycleReducer().ingest(.init(requestStartedAt: now, observedAt: now, usedPercent: 5, resetAt: next),
                                   into: &state)
        var live = UsageData()
        live.applyCodeUsage(backup, at: now)
        try expect(live.matchesMonthlyRecord(state.current, freshSince: now), "matching Code observation hidden")
        try expect(!live.matchesMonthlyRecord(state.current, freshSince: now.addingTimeInterval(1)),
                   "old Code observation still current")
        live.monthSource = .web
        try expect(!live.matchesMonthlyRecord(state.current, freshSince: now), "Web backup presented as Code")
        live.monthSource = .code
        live.monthReset = nil
        try expect(!live.matchesMonthlyRecord(state.current, freshSince: now), "undated Code presented as current")
        live.monthReset = next
        live.monthError = "offline"
        try expect(!live.matchesMonthlyRecord(state.current, freshSince: now), "failed observation still current")
        try expect(Fmt.quotaPct(0.9985) == ">99%" && Fmt.quotaPct(1) == "100%"
                   && Fmt.quotaPct(1 - 0.805) == "<20%" && Fmt.quotaPct(0.195) == "<20%"
                   && Fmt.quotaPct(1 - 0.8) == "20%" && Fmt.quotaPct(0.0001) == "<1%",
                   "quota formatting near full, warning, or empty boundary")
    }

    private static func verifyRefreshReceipts(_ model: UsagePanelModel) throws {
        // 缺失月度重置时间时只比较同一 5H 窗口，不把已知跨窗或旧账号当作刷新成功。
        var feedback = model
        let receiptNow = Date(timeIntervalSince1970: 1_800_000_000)
        let before = [
            UsagePanelModel.Quota(title: "5 小时", resetText: "", remainingRatio: 0.64,
                windowDuration: QuotaPace.fiveHourDuration, notices: [], generation: 7,
                resetAt: receiptNow.addingTimeInterval(9000)),
            UsagePanelModel.Quota(title: "月度", resetText: "", remainingRatio: 0.58,
                windowDuration: QuotaPace.monthDuration, notices: [], generation: 7)
        ]
        feedback.quotas = before
        feedback.quotas[1].remainingRatio = 0.48
        func receipt() -> KimiPanelRefreshResult? { feedback.refreshResult(from: before, now: receiptNow) }
        try expect(receipt() == .init(text: "刷新成功", changedWindows: []), "unconfirmed delta or false unchanged")
        feedback.quotas[0].remainingRatio = 0.58
        try expect(receipt() == .init(text: "5 小时 64% → 58%", changedWindows: ["5 小时"]),
                   "valid 5H change hidden by undated month")
        let success = feedback
        feedback.quotas[0].resetAt = receiptNow.addingTimeInterval(9001)
        try expect(receipt() == nil && !feedback.keepsRefreshReceipt(from: success), "receipt crossed reset")
        feedback = success
        feedback.quotas[1].generation = 8
        try expect(receipt() == nil && !feedback.keepsRefreshReceipt(from: success), "receipt crossed accounts")
        feedback = success
        feedback.quotas[1].readingIssue = .stale
        try expect(receipt() == nil && !feedback.keepsRefreshReceipt(from: success), "receipt on stale window")
        feedback = success
        feedback.quotas[1].remainingRatio = nil
        try expect(receipt() == nil && !feedback.keepsRefreshReceipt(from: success), "receipt on missing quota")
        feedback = success
        feedback.quotas[1].remainingRatio = 0.4799
        try expect(!feedback.keepsRefreshReceipt(from: success), "rounded reads kept stale receipt")
    }

    private static func verifyFusionPresentation() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for duration in [QuotaPace.fiveHourDuration, QuotaPace.sevenDayDuration, QuotaPace.monthDuration] {
            let end = now.addingTimeInterval(duration / 2)
            let first = UsagePanelModel.Quota(title: "额度", resetText: "相同分钟", remainingRatio: 0.34,
                windowDuration: duration, resetPresentation: QuotaOverview.resetPresentation(end, now: now),
                notices: [], generation: 1, resetAt: end)
            var next = first
            try expect(next.change(from: first, now: now) == .unchanged, "identical quota must stay quiet")
            next.remainingRatio = 0.003
            try expect(next.change(from: first, now: now) == .interpolate, "same cycle sub-percent change")
            next.generation = 2
            try expect(next.change(from: first, now: now) == .direct, "cross-account interpolation")
            next.generation = 1
            next.resetAt = end.addingTimeInterval(1)
            try expect(next.change(from: first, now: now) == .direct, "same minute is not the same reset")
            try expect(next.change(from: first, now: end) == .direct, "expired edge plus one second is still clock jitter")
            next.resetAt = end.addingTimeInterval(QuotaCyclePolicy().resetJitter)
            try expect(next.change(from: first, now: end) == .direct, "clock tolerance includes the boundary")
            next.resetAt = nil
            try expect(next.change(from: first, now: now) == .direct, "unknown reset boundary")
            next.resetAt = end.addingTimeInterval(duration)
            try expect(next.change(from: first, now: end) == .reset &&
                       next.change(from: next, now: end) == .unchanged, "one-time rollover")
            next = first
            next.readingIssue = .stale
            try expect(next.change(from: first, now: now) == .expired && next.freshRatio == nil &&
                       first.change(from: next, now: now) == .direct, "stale and recovered values")
            next = first
            next.remainingRatio = nil
            try expect(next.freshRatio == nil && first.change(from: next, now: now) == .direct,
                       "missing value became zero")
            next.remainingRatio = 0
            try expect(next.freshRatio == 0 && next.change(from: first, now: now) == .interpolate,
                       "actual exhaustion lost")
        }
        var history = QuotaCycleSnapshot.previewFixture
        let calendar = Calendar(identifier: .gregorian)
        history.closed[0].startedAt = calendar.date(from: DateComponents(year: 2025, month: 12, day: 13))
        history.current?.startedAt = calendar.date(from: DateComponents(year: 2026, month: 12, day: 13))
        history.closed[0].lastObservedUsedPercent = 42.02
        history.current?.lastObservedUsedPercent = 42.04
        let cycles = QuotaCyclePresentation.items(from: history)
        guard let prior = cycles.first, let current = cycles.last else { throw Failure(description: "cycle fixture") }
        try expect(prior.startLabel == current.startLabel && current.startLabel == "12/13" &&
                   prior.detailTitle.contains("2025/12/13") && current.detailTitle.contains("2026/12/13") &&
                   current.comparison(to: prior) == "已用比 2025/12/13 多 <0.1 个百分点" &&
                   prior.comparison(to: current) == "已用比 2026/12/13 少 <0.1 个百分点",
                   "same month/day in different years or sub-percent precision lost")
        let a = StackImage.Line.quota(label: "5H", used: 0.36, stale: false, reset: nil, now: now)
        let b = StackImage.Line.quota(label: "1M", used: 0.42, stale: false, reset: nil, now: now)
        try expect([a.label, a.value, b.label, b.value] == ["5H", "64%", "1M", "58%"],
                   "fusion content must not decorate the menu bar")
    }

    private static func verifyQuotaAndScanBoundaries() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let notices = UsagePanelModel.scanNotices(work: (nil, now, false, 0), cli: ("不可读", nil, true, 0))
        try expect(notices.count == 1 && notices[0].text.contains("API 客户端")
                   && notices[0].text.contains("已过期") && !notices[0].text.contains("上次成功"),
                   "API-only failure showed a healthy Work timestamp")
        let combined = UsagePanelModel.scanNotices(work: ("目录不可读", now, true, 3), cli: (nil, nil, false, 0))
        try expect(combined.count == 1 && combined[0].text.contains("目录不可读")
                   && combined[0].text.contains("3 个文件") && combined[0].text.contains("上次成功"),
                   "coalescing scan details must retain failures and timestamps")
        let justStale = UsagePanelModel.scanNotices(work: (nil, now, true, 0), cli: (nil, nil, false, 0))
        try expect(justStale.count == 1 && justStale[0].text.contains("⚠ 已过期 · 最后成功"),
                   "staleness alone must keep its original warning")
        let tight = StackImage.Line.quota(label: "1M", used: 0.802, stale: false, reset: nil, now: now)
        try expect(tight.value == "20%" && RemainingColorTier(remaining: tight.remaining) == .red
                   && Fmt.quotaPct(1 - 0.805) == "<20%" && Fmt.quotaPct(1 - 0.8) == "20%"
                   && Fmt.pct(0.198) == "20%", "20% menu bar rounding or red warning tier regressed")
        try expect(Fmt.barPct(0.9985) == "100%" && Fmt.barPct(0.995) == "100%"
                   && Fmt.barPct(0.994) == "99%" && Fmt.barPct(1) == "100%"
                   && Fmt.barPct(0.0001) == "0%" && Fmt.barPct(0.006) == "1%" && Fmt.barPct(nil) == "--"
                   && Fmt.quotaPct(0.9985) == ">99%" && Fmt.quotaPct(0.0001) == "<1%",
                   "menu bar barPct must round to integer without </> while panel quotaPct keeps boundary signs")
        for ratio in [0.0, 0.003, 0.007, 0.01, 0.198, 1.0] {
            let view = QuotaWindowView(model: .init(title: "5 小时", resetText: "--", remainingRatio: ratio, notices: []))
            func texts(_ node: NSView) -> [String] {
                if let label = node as? NSTextField { return [label.stringValue] }
                return node.subviews.flatMap(texts)
            }
            try expect(texts(view).contains(Fmt.quotaPct(ratio)), "panel quota label does not match Fmt.quotaPct")
        }
        try expect(Fmt.pct(0.003) == "<1%" && Fmt.pct(0) == "0%", "low and exhausted quotas indistinguishable")

        // 首次观测月度起点未知，30 天估算、0.001 量化、异常无线与原始 <1% 差值。
        let paceNow = Date(timeIntervalSince1970: 1_800_000_000)
        try expect(QuotaPace.make(remainingRatio: 0.75, reset: paceNow.addingTimeInterval(4_500),
                                  now: paceNow, duration: QuotaPace.fiveHourDuration)?.referenceRatio == 0.25,
                   "5h pace must use the fixed five-hour duration")
        try expect(QuotaPace.make(remainingRatio: 0.5, reset: paceNow.addingTimeInterval(302_400),
                                  now: paceNow, duration: QuotaPace.sevenDayDuration)?.referenceRatio == 0.5,
                   "7d pace must use the fixed seven-day duration")
        try expect(QuotaPace.make(remainingRatio: 0.25, reset: paceNow.addingTimeInterval(1_944_000),
                                  now: paceNow, duration: QuotaPace.monthDuration)?.referenceRatio == 0.75,
                   "unknown month start must fall back to 30 days")
        try expect(QuotaPace.make(remainingRatio: 0.5, reset: paceNow.addingTimeInterval(0.1),
                                  now: paceNow, duration: QuotaPace.fiveHourDuration)?.referenceRatio == 0
                   && QuotaPace.make(remainingRatio: 0.5, reset: paceNow.addingTimeInterval(18_000),
                                     now: paceNow, duration: QuotaPace.fiveHourDuration)?.referenceRatio == 1,
                   "legal pace endpoints were lost")
        for invalid in [Double.nan, .infinity, -0.1, 1.1] {
            try expect(QuotaPace.make(remainingRatio: invalid, reset: paceNow.addingTimeInterval(100),
                                      now: paceNow, duration: 1_000) == nil,
                       "invalid remaining ratio must not be clamped into a pace")
        }
        try expect(QuotaPace.make(remainingRatio: nil, reset: paceNow.addingTimeInterval(100),
                                  now: paceNow, duration: 1_000) == nil
                   && QuotaPace.make(remainingRatio: 0.5, reset: nil,
                                     now: paceNow, duration: 1_000) == nil
                   && QuotaPace.make(remainingRatio: 0.5, reset: paceNow,
                                     now: paceNow, duration: 1_000) == nil
                   && QuotaPace.make(remainingRatio: 0.5, reset: paceNow.addingTimeInterval(1_001),
                                     now: paceNow, duration: 1_000) == nil
                   && QuotaPace.make(remainingRatio: 0.5, reset: paceNow.addingTimeInterval(100),
                                     now: paceNow, duration: 1_000, error: "offline") == nil
                   && QuotaPace.make(remainingRatio: 0.5, reset: paceNow.addingTimeInterval(100),
                                     now: paceNow, duration: 1_000, stale: true) == nil,
                   "missing/expired/error/stale pace inputs must degrade to no marker")
        let lowPaceDetail = QuotaPace(referenceRatio: 0).detail(
            remainingRatio: 0.003, remainingText: Fmt.pct(0.003), referenceText: Fmt.pct(0))
        try expect(lowPaceDetail == "剩余 <1%，匀速参考 0%，比参考多 0.3 个百分点",
                   "<1% display must not turn the raw remaining ratio into zero")

        let day = TokenAggregator.dayString(from: now)
        let inconsistent = TokenAggregator.CacheSnapshot.SourcePair(id: .cli,
            modelDays: [day: ["k3": [100, 5]]], cacheDays: [day: ["k3": [120, 0]]])
        let badRate = UsagePanelModel.CacheSection.building(sources: [inconsistent], now: now).periods[0]
        try expect(badRate.overall?.hitText == "— 命中" && badRate.sources.first?.hitText == "— 命中"
                   && badRate.sources.first?.models.first?.hitText == "— 命中", "impossible hit rate shown")

        let corrupt = Data(#"""
        {"work":{"bad":{"modelDays":{"day":{"model":[1]}}},"good":{"days":{"day":[7,2]}}},
         "cli":{"bad":{"cacheDays":{"day":{"model":[]}}}},
         "hermes":{"rows":{"bad":[1,2],"ok":[2,3]},"rowDays":{"bad":{"day":[1]},"ok":{"day":[2,3]}},
                   "rowCache":{"bad":[1,0]},"rowCacheDays":{"bad":{"day":[1,0]}}},
         "zcodeDays":{"day":[2,3]},"zcodeModelDays":{"day":{"model":[]}}}
        """#.utf8)
        let recovered = try TokenAggregator.decodedState(corrupt)
        try expect(recovered.work.count == 1 && recovered.work["good"]?.days["day"] == [7,2]
                   && recovered.cli.isEmpty && recovered.hermes?.rows == ["ok":[2,3]]
                   && recovered.hermes?.rowDays["bad"] == nil && recovered.hermes?.rowCache.isEmpty == true
                   && recovered.hermes?.rowCacheDays.isEmpty == true
                   && recovered.zcodeModelDays == nil && recovered.zcodeDays?["day"] == [2,3],
                   "incomplete scan pairs not isolated")
        let code = Fetcher.parseCodeUsagePayload(["usages": ["limit_5h": ["used_ratio": 0.5],
                                                            "limit_month_total": ["used_ratio": 0.4,
                                "reset_time": Fmt.iso8601.string(from: now.addingTimeInterval(1_944_000))]]])
        for codeFirst in [true, false] {
            for success in [true, false] {
                var merged = UsageData()
                if codeFirst { merged.applyCodeUsage(code, at: now) }
                merged.applyMonthUsage(success ? UsageData(monthUsed: 0.6) : UsageData(monthError: "offline"), at: now)
                if !codeFirst { merged.applyCodeUsage(code, at: now) }
                try expect(merged.sevenDayError == nil && merged.sevenDayUsed == nil && merged.hasCompleteQuota
                           && merged.monthUsed == 0.4 && merged.monthError == nil && merged.monthSource == .code,
                           "personal quota or Code monthly precedence depends on response order")
                let monthlyPace = QuotaPace.make(remainingRatio: UsageNumber.remaining(merged.monthUsed),
                    reset: merged.monthReset, now: now, duration: QuotaPace.monthDuration,
                    error: merged.monthError, stale: false)
                try expect(monthlyPace?.referenceRatio == 0.75, "Code monthly reset did not feed the pace marker")
            }
        }
    }

    /// Codex 第一阶段 parity：结构圆点、Double allowance/差值、原位交互、reset 与菜单栏失效。
    /// 全部使用显式假数据和离屏 AppKit 视图，不读取真实时钟、凭据、网络或扫描缓存。
    private static func verifyCodexParity() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func model(_ title: String = "5 小时", remaining: Double,
                   duration: TimeInterval = QuotaPace.fiveHourDuration,
                   reference: Double? = nil, reset: Date? = nil,
                   muted: Bool = false) -> UsagePanelModel.Quota {
            UsagePanelModel.Quota(title: title,
                resetText: reset.map { Fmt.resetDateTime($0) } ?? "时间未知",
                remainingRatio: remaining,
                pace: reference.map { QuotaPace(referenceRatio: $0) },
                windowDuration: duration,
                resetPresentation: QuotaOverview.resetPresentation(reset, now: now),
                notices: muted ? [.init(text: "数据已过期", level: .warning)] : [])
        }

        // Use the same window snapshots as the manual-refresh footer; both pairs share a label.
        func receipt(_ old: Double, _ new: Double) -> KimiPanelRefreshResult? {
            KimiPanelRefreshResult.comparing(UsagePanelModel.refreshWindows([model(remaining: old)]),
                                             UsagePanelModel.refreshWindows([model(remaining: new)]), format: Fmt.quotaPct)
        }
        let falling = receipt(0.008, 0.002)
        try expect(falling?.text == "5 小时余量减少" && falling?.changedWindows == ["5 小时"],
                   "0.8% → 0.2% must not say unchanged: \(falling?.text ?? "nil")")
        try expect(receipt(0.751, 0.752)?.text == "5 小时余量增加", "fractional gain within 75%")
        try expect(receipt(0.7, 0.7.nextUp)?.text == "额度无变化", "equivalent floating-point values")
        try expect(receipt(0.008, 0)?.text == "5 小时 <1% → 0%", "preserve visible transition to zero")

        func hasContrast(_ color: CGColor?, white: Bool) -> Bool {
            guard let color, let rgb = NSColor(cgColor: color)?.usingColorSpace(.sRGB) else { return false }
            return rgb.alphaComponent > 0 && rgb.alphaComponent < 1
                && (rgb.redComponent > 0.5) == white
        }

        func checkDots(duration: TimeInterval, count: Int, remaining: Double = 0.4,
                       pace: Double? = nil, width: CGFloat = 300,
                       collision: Int? = nil, muted: Bool = false) throws {
            let quota = model(remaining: remaining, duration: duration, reference: pace, muted: muted)
            let bar = QuotaProgressView(remainingRatio: quota.remainingRatio, pace: quota.pace,
                divisions: quota.divisions, muted: muted, comparison: quota.comparison)
            bar.frame = NSRect(x: 0, y: 0, width: width, height: QuotaProgressView.canvasHeight)
            bar.layout()
            try expect(bar.gapFrameForTest == nil, "idle comparison line must be hidden")
            bar.setRowHovered(true)
            if let marker = bar.markerFrameForTest, let diff = quota.comparison?.difference, diff != 0, !muted {
                guard let line = bar.gapFrameForTest else { throw Failure(description: "missing comparison line") }
                let end = bar.fillFrameForTest.maxX
                try expect(abs(line.minX - min(end, marker.midX)) < 0.001
                           && abs(line.maxX - max(end, marker.midX)) < 0.001
                           && line.height == 2 && bar.trackFrameForTest.minY - line.maxY == 3
                           && bar.bounds.contains(line), "comparison line must span fill edge to marker center below the track")
            } else {
                try expect(bar.gapFrameForTest == nil, "equal or degraded row drew a comparison line")
            }
            bar.setRowHovered(false)
            try expect(bar.gapFrameForTest == nil, "comparison line remained after exit")
            let dots = bar.dotLayersForTest
            try expect(dots.count == count && (bar.markerFrameForTest != nil) == (pace != nil),
                       "structural dots wrongly depend on pace or have wrong count")
            try expect(abs(bar.fillFrameForTest.width - width * CGFloat(remaining)) < 0.001,
                       "dot fixture lost the raw Double fill")
            for (index, dot) in dots.enumerated() {
                let expectedX = width * CGFloat(index + 1) / CGFloat(count + 1)
                let expectedOverlay = max(0, min(QuotaProgressView.dotDiameter,
                                                 bar.fillFrameForTest.maxX - dot.base.frame.minX))
                try expect(abs(dot.base.frame.midX - expectedX) < 0.001
                           && abs(dot.base.frame.width - QuotaProgressView.dotDiameter) < 0.001
                           && abs(dot.base.frame.midY - QuotaProgressView.trackHeight / 2) < 0.001
                           && abs(dot.overlay.frame.width - expectedOverlay) < 0.001
                           && dot.base.isHidden == (collision == index),
                           "dot position/fill overlay/marker collision wrong at index \(index)")
            }
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                bar.appearance = NSAppearance(named: name)
                bar.updateLayer()
                guard let first = dots.first else { continue }
                let dark = name == .darkAqua
                try expect(hasContrast(first.base.backgroundColor, white: dark)
                           && hasContrast(first.overlay.backgroundColor, white: !dark),
                           "dot contrast failed for \(name.rawValue), muted=\(muted)")
                if muted {
                    guard let fillCG = bar.fillColorForTest,
                          let fill = NSColor(cgColor: fillCG)?.usingColorSpace(.sRGB) else {
                        throw Failure(description: "muted fill did not resolve")
                    }
                    try expect(abs(fill.redComponent - fill.greenComponent) < 0.02
                               && abs(fill.greenComponent - fill.blueComponent) < 0.02,
                               "stale/error fill is not gray")
                }
            }
        }

        // 5h/7d/30d 为 5/7/4 等分；无 pace 时结构刻度仍在，碰撞时参考线优先。
        try checkDots(duration: QuotaPace.fiveHourDuration, count: 4, remaining: 0.2)
        try checkDots(duration: QuotaPace.sevenDayDuration, count: 6)
        try checkDots(duration: QuotaPace.monthDuration, count: 3, remaining: 0.25)
        try checkDots(duration: QuotaPace.fiveHourDuration, count: 4, pace: 0.2, collision: 0)
        try checkDots(duration: QuotaPace.fiveHourDuration, count: 4, pace: 0.25)
        try checkDots(duration: QuotaPace.monthDuration, count: 3, remaining: 0.25,
                      pace: 0.25, collision: 0)
        try checkDots(duration: QuotaPace.fiveHourDuration, count: 4, remaining: 0)
        try checkDots(duration: QuotaPace.fiveHourDuration, count: 4, remaining: 1)
        try checkDots(duration: QuotaPace.fiveHourDuration, count: 4, remaining: 0.79, pace: 0.94, width: 248)
        try checkDots(duration: QuotaPace.sevenDayDuration, count: 6, remaining: 1, pace: 0)
        try checkDots(duration: QuotaPace.monthDuration, count: 3, remaining: 0, pace: 1)
        try checkDots(duration: QuotaPace.fiveHourDuration, count: 4, remaining: 0.003, pace: 0.5)
        try checkDots(duration: QuotaPace.fiveHourDuration, count: 4, remaining: 0.79, pace: 0.94, muted: true)
        try checkDots(duration: QuotaPace.fiveHourDuration, count: 4, remaining: 0.003)
        try checkDots(duration: QuotaPace.fiveHourDuration, count: 4, remaining: 0.2, muted: true)
        try expect(Fmt.pct(0.003) == "<1%", "raw <1% quota display regressed")

        let invalidBar = QuotaProgressView(remainingRatio: .nan, pace: nil,
                                           divisions: 5, muted: true, comparison: nil)
        invalidBar.frame = NSRect(x: 0, y: 0, width: 300, height: QuotaProgressView.canvasHeight)
        invalidBar.layout()
        try expect(invalidBar.fillFrameForTest.width == 0 && invalidBar.dotLayersForTest.count == 4
                   && !invalidBar.acceptsFirstResponder,
                   "abnormal quota did not keep structural dots while degrading fill/interaction")

        // 三窗口 allowance 与原始 Double 差值，包括 <1% 和微小非零方向。
        let five = model(remaining: 0.94, reference: 0.55,
                         reset: now.addingTimeInterval(9_900))
        let seven = model("7 天", remaining: 0.96,
                          duration: QuotaPace.sevenDayDuration, reference: 0.96)
        let month = model("月度", remaining: 0.5,
                          duration: QuotaPace.monthDuration, reference: 0.65)
        try expect(five.comparison?.detail == "匀速折合 4 小时 42 分 · 比参考多 39 个百分点"
                   && seven.comparison?.detail == "匀速折合 6 天 17 小时 · 与参考持平"
                   && month.comparison?.detail == "匀速折合 15 天 · 比参考少 15 个百分点",
                   "three-window allowance or comparison used the wrong duration")
        let low = model(remaining: 0.003, reference: 0)
        let tiny = model(remaining: 0.0001, reference: 0)
        try expect(low.comparison?.detail == "匀速折合 不足 1 分钟 · 比参考多 0.3 个百分点"
                   && tiny.comparison?.detail == "匀速折合 不足 1 分钟 · 比参考多 <0.1 个百分点"
                   && low.comparison.map({ abs($0.difference - 0.3) < 0.000_001 }) == true,
                   "comparison degraded the original Double/<1% semantics")

        // 默认 reset 与原位 hover/Tab 说明；hover+focus 叠加时只有两者都退出才恢复。
        let row = QuotaWindowView(model: five)
        let reset = row.resetLabelForTest
        try expect(reset.stringValue == five.resetDisplayText
                   && reset.toolTip == five.allowanceHelp
                   && reset.accessibilityLabel() == five.resetOriginalText
                   && reset.toolTip?.contains(five.resetOriginalText) == true
                   && row.progress.acceptsFirstResponder,
                   "default reset/tooltip/VoiceOver or focus eligibility missing")
        row.progress.setRowHovered(true)
        try expect(row.progress.showsComparison && reset.stringValue == five.comparison?.detail
                   && reset.accessibilityLabel() == five.allowanceHelp,
                   "hover did not replace reset in place")
        row.progress.setRowHovered(false)
        try expect(!row.progress.showsComparison && row.progress.gapFrameForTest == nil && reset.stringValue == five.resetDisplayText,
                   "mouse exit did not restore reset")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 44),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 44))
        window.contentView = container
        container.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            row.topAnchor.constraint(equalTo: container.topAnchor),
            row.heightAnchor.constraint(equalToConstant: 44)
        ])
        container.layoutSubtreeIfNeeded()
        try expect(window.makeFirstResponder(row.progress)
                   && row.progress.gapFrameForTest != nil && row.progress.showsComparison
                   && [five.comparison?.detail, five.comparison?.compactDetail].contains(reset.stringValue),
                   "Tab focus did not expose the comparison")
        row.progress.setRowHovered(true)
        _ = window.makeFirstResponder(nil)
        try expect(row.progress.showsComparison,
                   "losing focus must not clear the still-hovered comparison")
        row.progress.setRowHovered(false)
        try expect(!row.progress.showsComparison && row.progress.gapFrameForTest == nil && reset.stringValue == five.resetDisplayText,
                   "hover/focus exit did not restore reset")
        row.progress.setRowHovered(true)
        container.layoutSubtreeIfNeeded()
        try expect(reset.frame.width + 0.5 >= reset.intrinsicContentSize.width,
                   "300pt in-place comparison is truncated: \(reset.stringValue)")
        row.progress.setRowHovered(false)
        _ = window.makeFirstResponder(nil)
        window.close()

        var degraded = five
        degraded.notices = [.init(text: "数据已过期", level: .warning)]
        let degradedRow = QuotaWindowView(model: degraded)
        degradedRow.progress.setRowHovered(true)
        try expect(degraded.comparison == nil && !degradedRow.progress.acceptsFirstResponder
                   && !degradedRow.progress.showsComparison
                   && degradedRow.resetLabelForTest.stringValue == degraded.resetDisplayText
                   && degradedRow.progress.dotLayersForTest.count == 4,
                   "degraded row fabricated comparison or lost structural dots")

        let tight = model("7 天", remaining: 0.10, duration: QuotaPace.sevenDayDuration,
                          reference: 0.38, reset: now.addingTimeInterval(229_824))
        let tightRow = QuotaWindowView(model: tight)
        tightRow.progress.setRowHovered(true)
        try expect(tightRow.warningLabel?.stringValue == tight.comparison?.detail
                   && tightRow.warningLabel?.stringValue.contains("少 28 个百分点") == true
                   && tightRow.resetLabelForTest.stringValue == tight.resetDisplayText
                   && tightRow.progress.showsComparison,
                   "tight quota must show a warning without replacing the reset time")

        var elapsed = five
        elapsed.pace = nil
        elapsed.resetPresentation = QuotaOverview.resetPresentation(now, now: now)
        let elapsedRow = QuotaWindowView(model: elapsed)
        try expect(elapsed.comparison == nil && elapsedRow.resetLabelForTest.stringValue == "等待重置确认"
                   && elapsedRow.resetLabelForTest.accessibilityLabel() == "等待重置确认，原定 \(elapsed.resetOriginalText)"
                   && elapsedRow.resetLabelForTest.toolTip == elapsed.resetOriginalText,
                   "elapsed reset lost its explicit state or original time")

        // 菜单栏：到期使旧百分比失效，文本警告不带 emoji variation selector，宽度仍随实际内容计算。
        let normal = StackImage.Line.quota(label: "5H", used: 0.25, stale: false,
                                           reset: now.addingTimeInterval(1), now: now)
        let lowLine = StackImage.Line.quota(label: "5H", used: 0.997, stale: false,
                                            reset: now.addingTimeInterval(1), now: now)
        let expired5 = StackImage.Line.quota(label: "5H", used: 0.25, stale: false,
                                             reset: now, now: now)
        let expiredMonth = StackImage.Line.quota(label: "1M", used: 0.5, stale: true,
                                             reset: now.addingTimeInterval(-1), now: now)
        try expect(normal == StackImage.Line(label: "5H", value: "75%", remaining: 75)
                   && lowLine.value == "0%"
                   && expired5 == StackImage.Line(label: "⚠ 5H", value: "--", remaining: nil)
                   && expiredMonth == StackImage.Line(label: "⚠ 1M", value: "--", remaining: nil)
                   && !expired5.label.contains("⚠️"),
                   "menu bar elapsed/stale/low-ratio presentation mismatch")

        func retry(_ used: Double?, _ reset: Date?, stale: Bool = false) -> StackImage.Line {
            StackImage.Line.quota(label: "5H", used: used, stale: stale, reset: reset, now: now,
                                  error: "offline", quietRetry: true)
        }
        let future = now.addingTimeInterval(600)
        try expect(retry(0.25, future) == normal && retry(0.25, now) == expired5
                   && retry(nil, future).label == "⚠ 5H" && retry(0.25, nil).label == "⚠ 5H"
                   && retry(0.25, future, stale: true).label == "⚠ 5H",
                   "quiet retry requires a valid, current, unexpired reading")

        // 单独量出标记列。两个窗口失效时，图标只画一个标记，正文两行仍要各自有字。
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = NSAppearance(named: name)
            let five = StackImage.Line(label: "5H", value: "--", remaining: nil)
            let month = StackImage.Line(label: "1M", value: "--", remaining: nil)
            let plain = StackImage.make(line1: five, line2: month, appearance: appearance)
            func profile(_ a: StackImage.Line, _ b: StackImage.Line) throws -> (ink: Int, center: Double) {
                let image = StackImage.make(line1: a, line2: b, appearance: appearance)
                guard let data = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data) else {
                    throw Failure(description: "expired menu bar image missing")
                }
                let scale = CGFloat(bitmap.pixelsWide) / image.size.width
                let split = Int(((image.size.width - plain.size.width) * scale).rounded())
                var ink = 0, top = 0, bottom = 0, sumY = 0
                for y in 0..<bitmap.pixelsHigh {
                    for x in 0..<bitmap.pixelsWide {
                        guard let pixel = bitmap.colorAt(x: x, y: y), pixel.alphaComponent > 0.4 else { continue }
                        if x < split { ink += 1; sumY += y }
                        else if y < bitmap.pixelsHigh / 2 { top += 1 }
                        else { bottom += 1 }
                    }
                }
                try expect(image.size.height == 21 && top > 20 && bottom > 20 && ink > 0,
                           "menu bar label, value or badge missing for \(name.rawValue)")
                return (ink, Double(sumY) / Double(ink))
            }
            let top = try profile(expired5, month)
            let bottom = try profile(five, expiredMonth)
            let both = try profile(expired5, expiredMonth)
            try expect(top.ink == bottom.ink && both.ink == top.ink
                       && both.center == top.center && top.center < bottom.center,
                       "dual warning must reuse the original 5H badge and keep the monthly badge separate for \(name.rawValue)")
        }

        // 菜单栏六档速度差配色：边界、sRGB 色值、采样时刻对齐、2A 去抖、真实订阅时长、回退与像素级取色。
        let tierCases: [(Int?, Bool, MenuBarPaceTier)] = [
            (16, false, .cyan), (15, false, .green), (6, false, .green), (5, false, .normal),
            (1, false, .normal), (0, false, .normal), (-1, false, .yellow), (-5, false, .yellow),
            (-6, false, .orange), (-15, false, .orange), (-16, false, .red), (1_000, false, .cyan),
            (-1_000, false, .red), (nil, true, .red), (10, true, .red), (-30, true, .red),
            (nil, false, .normal)
        ]
        for (difference, exhausted, expected) in tierCases {
            try expect(MenuBarPaceTier.tier(difference: difference, exhausted: exhausted) == expected,
                       "menu bar pace tier boundary wrong for \(difference.map(String.init) ?? "nil"), exhausted=\(exhausted)")
        }
        func resolvedInk(_ color: NSColor, _ appearance: NSAppearance) -> (Double, Double, Double)? {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) }
            return resolved.map { ($0.redComponent, $0.greenComponent, $0.blueComponent) }
        }
        func closeInk(_ a: (Double, Double, Double)?, _ b: (Double, Double, Double)?,
                      _ tolerance: Double = 0.01) -> Bool {
            guard let a, let b else { return false }
            return abs(a.0 - b.0) <= tolerance && abs(a.1 - b.1) <= tolerance && abs(a.2 - b.2) <= tolerance
        }
        let hexCases: [(MenuBarPaceTier, UInt32, UInt32)] = [
            (.cyan, 0x0F7D95, 0x4FD2E8), (.green, 0x3E8660, 0x96CDA7), (.yellow, 0x7D6C00, 0xF5D833),
            (.orange, 0xB85A14, 0xF59B45), (.red, 0xBC1E2D, 0xFF6B6B)
        ]
        var normalInk: [NSAppearance.Name: (Double, Double, Double)?] = [:]
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = NSAppearance(named: name)!
            for (tier, lightHex, darkHex) in hexCases {
                let hex = name == .darkAqua ? darkHex : lightHex
                let expected = (Double((hex >> 16) & 0xff) / 255, Double((hex >> 8) & 0xff) / 255,
                                Double(hex & 0xff) / 255)
                try expect(closeInk(resolvedInk(tier.color(for: appearance), appearance), expected)
                           && closeInk(resolvedInk(tier.color(), appearance), expected),
                           "menu bar pace tier \(tier) did not resolve to its \(name.rawValue) hex color")
            }
            normalInk[name] = resolvedInk(MenuBarPaceTier.normal.color(for: appearance), appearance)
            try expect(closeInk(normalInk[name] ?? nil, resolvedInk(.labelColor, appearance)),
                       "menu bar normal pace tier must follow labelColor for \(name.rawValue)")
        }
        if let lightInk = normalInk[.aqua] ?? nil, let darkInk = normalInk[.darkAqua] ?? nil {
            try expect(lightInk.0 < 0.5 && darkInk.0 > 0.5,
                       "menu bar normal pace tier lost the dynamic light/dark label color")
        } else {
            try expect(false, "menu bar normal pace tier did not resolve for both appearances")
        }

        // 参考线对齐采样时刻 lastOK：余额在两次请求之间不变，用当前时钟会让参考持续前进、档位在轮询间隙漂移。
        let anchoredReset = now.addingTimeInterval(9_000)
        func pacedLine(_ offset: TimeInterval, lastOK: Date?) -> StackImage.Line {
            StackImage.Line.quota(label: "5H", used: 0.45, stale: false, reset: anchoredReset,
                                  now: now.addingTimeInterval(offset), paceDuration: QuotaPace.fiveHourDuration,
                                  lastOK: lastOK)
        }
        let anchored = [pacedLine(0, lastOK: now), pacedLine(60, lastOK: now), pacedLine(240, lastOK: now)]
        try expect(anchored.allSatisfy { $0.paceTier == .normal && !$0.label.hasPrefix("⚠ ") && $0.value == "55%" },
                   "lastOK-aligned pace tier drifted between polls: \(anchored.map { String(describing: $0.paceTier) })")
        try expect(pacedLine(60, lastOK: nil).paceTier == .normal && pacedLine(240, lastOK: nil).paceTier == .green,
                   "current-clock reference must drift across the 5→6 boundary at 240s (control group)")

        // 2A 去抖：首次短暂失败保留旧值不加 ⚠，档位按采样时刻；不去抖或已过期时加 ⚠ 但档位不变。
        let debounced = StackImage.Line.quota(label: "5H", used: 0.45, stale: false, reset: anchoredReset,
            now: now.addingTimeInterval(240), error: "timeout", quietRetry: true,
            paceDuration: QuotaPace.fiveHourDuration, lastOK: now)
        let marked = StackImage.Line.quota(label: "5H", used: 0.45, stale: false, reset: anchoredReset,
            now: now.addingTimeInterval(240), error: "timeout", quietRetry: false,
            paceDuration: QuotaPace.fiveHourDuration, lastOK: now)
        let staleKept = StackImage.Line.quota(label: "5H", used: 0.45, stale: true, reset: anchoredReset,
            now: now.addingTimeInterval(240), paceDuration: QuotaPace.fiveHourDuration, lastOK: now)
        try expect(debounced.label == "5H" && debounced.value == "55%" && debounced.paceTier == .normal,
                   "quiet retry lost the retained reading or its sampling-time pace tier")
        try expect(marked.label == "⚠ 5H" && marked.paceTier == debounced.paceTier && staleKept.label == "⚠ 5H"
                   && staleKept.paceTier == .normal && staleKept.paceTier != pacedLine(240, lastOK: nil).paceTier,
                   "marked/stale retained readings must keep the sampling-time pace tier")

        // 1M 用历史确认的真实订阅时长，不套 30 天估算：31 天订阅在第 3 天两者落在不同档位。
        let day: TimeInterval = 86_400
        var monthState = QuotaCycleState()
        let monthReducer = QuotaCycleReducer()
        func monthSample(_ offset: TimeInterval, _ reset: TimeInterval) {
            monthReducer.ingest(.init(requestStartedAt: now.addingTimeInterval(offset - 1),
                                      observedAt: now.addingTimeInterval(offset),
                                      usedPercent: offset < 0 ? 80 : 0,
                                      resetAt: now.addingTimeInterval(reset)), into: &monthState)
        }
        monthSample(-60, 0)
        monthSample(1, 31 * day)
        monthSample(12, 31 * day)
        let monthHistory = QuotaCycleSnapshot(loaded: true, closed: monthState.closed, current: monthState.current,
                                               pendingTransition: monthState.pendingTransition, persistenceFailed: false)
        func monthLine(_ history: QuotaCycleSnapshot?) -> StackImage.Line {
            StackImage.Line.quota(label: "1M", used: 0.03, stale: false, reset: now.addingTimeInterval(31 * day),
                                  now: now.addingTimeInterval(3 * day), paceDuration: QuotaPace.monthDuration,
                                  monthlyHistory: history, lastOK: now.addingTimeInterval(3 * day))
        }
        let subscribed = monthLine(monthHistory), estimated = monthLine(nil)
        try expect(monthHistory.current?.startKind == .observedTransition && subscribed.paceTier == .green
                   && estimated.paceTier == .normal,
                   "monthly pace tier must use the confirmed 31-day subscription, not the 30-day estimate")

        // 参考不可用一律回退原剩余配色：缺 reset、已过 reset（显示 "--"）、超出窗口时长、未请求 pace。
        let noReset = StackImage.Line.quota(label: "5H", used: 0.45, stale: false, reset: nil, now: now,
                                            paceDuration: QuotaPace.fiveHourDuration, lastOK: now)
        let pastReset = StackImage.Line.quota(label: "5H", used: 0.45, stale: false, reset: now.addingTimeInterval(-1),
                                              now: now, paceDuration: QuotaPace.fiveHourDuration, lastOK: now)
        let beyondWindow = StackImage.Line.quota(label: "5H", used: 0.45, stale: false,
                                                 reset: now.addingTimeInterval(18_001), now: now,
                                                 paceDuration: QuotaPace.fiveHourDuration, lastOK: now)
        let noPace = StackImage.Line.quota(label: "5H", used: 0.45, stale: false, reset: anchoredReset, now: now)
        try expect(noReset.paceTier == nil && noReset.label == "5H" && noReset.value == "55%" && noReset.remaining == 55,
                   "missing reset must keep the remaining ratio without a pace tier")
        try expect(pastReset.label == "⚠ 5H" && pastReset.value == "--" && pastReset.paceTier == nil,
                   "elapsed reset must drop the pace tier with the old percentage")
        try expect(beyondWindow.paceTier == nil && beyondWindow.value == "55%",
                   "reset beyond the window must not fabricate a pace tier")
        try expect(noPace.paceTier == nil && noPace == StackImage.Line(label: "5H", value: "55%", remaining: 55),
                   "menu bar line without a pace request changed its previous shape")

        // 像素级：带档位的数值实心像素与该档 sRGB 色一致（容差 0.05）且不同于旧剩余比例配色；.normal 仍是中性标签墨色。
        func valueInk(_ line: StackImage.Line, _ appearance: NSAppearance,
                      solid: Double = 0.98) throws -> (pace: Double, legacy: Double, chroma: Double, bright: Double, count: Int) {
            let image = StackImage.make(line1: line, line2: line, appearance: appearance)
            // tiffRepresentation 的 colorAt 把位图当通用 RGB 再转 sRGB（约 0.07 色偏），显式 deviceRGB 画布才能逐像素对照源色。
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(image.size.width) * 2,
                                             pixelsHigh: Int(image.size.height) * 2, bitsPerSample: 8,
                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
                throw Failure(description: "menu bar pace bitmap missing")
            }
            // 先把位图点尺寸定为图像尺寸（2x）再建上下文；顺序反了上下文会按 1:1 像素映射，只画出左下角。
            rep.size = image.size
            guard let context = NSGraphicsContext(bitmapImageRep: rep) else {
                throw Failure(description: "menu bar pace bitmap context missing")
            }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.cgContext.clear(CGRect(origin: .zero, size: image.size))
            image.draw(in: NSRect(origin: .zero, size: image.size), from: .zero, operation: .copy, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            let scale = CGFloat(rep.pixelsWide) / image.size.width
            let valueX = Int((17 * scale).rounded())   // 1pt 边距 + 16pt 标签槽之后即数值列
            let pace = resolvedInk(line.paceTier!.color(for: appearance), appearance)!
            let legacy = resolvedInk(RemainingColorTier(remaining: line.remaining).color(for: appearance), appearance)!
            var paceDev = 0.0, legacyDev = 1.0, chroma = 0.0, bright = 0.0, count = 0
            for y in 0..<rep.pixelsHigh {
                for x in valueX..<rep.pixelsWide {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > solid else { continue }
                    paceDev = max(paceDev, abs(c.redComponent - pace.0), abs(c.greenComponent - pace.1),
                                  abs(c.blueComponent - pace.2))
                    legacyDev = min(legacyDev, max(abs(c.redComponent - legacy.0), abs(c.greenComponent - legacy.1),
                                                    abs(c.blueComponent - legacy.2)))
                    chroma = max(chroma, abs(c.redComponent - c.greenComponent), abs(c.greenComponent - c.blueComponent),
                                 abs(c.redComponent - c.blueComponent))
                    bright = max(bright, (c.redComponent + c.greenComponent + c.blueComponent) / 3)
                    count += 1
                }
            }
            return (paceDev, legacyDev, chroma, bright, count)
        }
        let inkSamples: [(Int, MenuBarPaceTier)] = [(58, .cyan), (58, .green), (95, .yellow), (95, .orange), (95, .red)]
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = NSAppearance(named: name)!
            for (remaining, tier) in inkSamples {
                let line = StackImage.Line(label: "5H", value: "\(remaining)%", remaining: remaining, paceTier: tier)
                let pixels = try valueInk(line, appearance)
                try expect(pixels.count > 10 && pixels.pace < 0.05 && pixels.legacy > 0.05,
                           "menu bar \(tier) value ink mismatch for \(name.rawValue): count=\(pixels.count) pace=\(pixels.pace) legacy=\(pixels.legacy)")
            }
            // .normal 沿用半透明 labelColor：剩余 95 的旧配色是绿色，档位色必须是中性墨色（浅色栏深字、深色栏浅字）。
            let neutral = StackImage.Line(label: "5H", value: "95%", remaining: 95, paceTier: .normal)
            let pixels = try valueInk(neutral, appearance, solid: 0.5)
            try expect(pixels.count > 10 && pixels.chroma < 0.02 && pixels.legacy > 0.05
                       && (name == .aqua ? pixels.bright < 0.2 : pixels.bright > 0.8),
                       "menu bar normal pace tier must stay neutral label ink for \(name.rawValue)")
        }
    }

    private static func testClosedWAL(root: URL, now: Date) throws {
        typealias A = TokenAggregator
        let live = root.appendingPathComponent("active.sqlite").path
        let closed = root.appendingPathComponent("closed #1?.sqlite").path
        let fm = FileManager.default
        let day = A.dayString(from: now)
        let ms = Int64(now.timeIntervalSince1970 * 1000)
        var writer: OpaquePointer?
        defer { sqlite3_close(writer) }
        try expect(sqlite3_open(live, &writer) == SQLITE_OK, "WAL fixture open failed")
        func exec(_ sql: String) throws {
            try expect(sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK, "WAL fixture SQL failed")
        }
        try exec("""
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE model_usage (model_id TEXT, input_tokens INTEGER, output_tokens INTEGER,
                cache_read_input_tokens INTEGER, cache_creation_input_tokens INTEGER, started_at INTEGER);
            INSERT INTO model_usage VALUES ('k3', 100, 5, 80, 2, \(ms));
            PRAGMA wal_checkpoint(TRUNCATE);
            """)
        // 只复制已完整 checkpoint 的主库，模拟客户端退出后辅助文件消失。
        try fm.copyItem(atPath: live, toPath: closed)
        let original = try Data(contentsOf: URL(fileURLWithPath: closed))
        let readOnly = UsageDatabase.readClosedWAL(at: closed) { sqlite3_db_readonly($0, "main") }
        try expect(readOnly == 1, "closed WAL fallback must open read-only")
        var state = A.ScanState()
        let idle = A.readZCodeSnapshot(into: &state, at: closed, now: now)
        try expect(idle.ok && state.zcodeDays?[day] == [100, 5] && idle.cache?[day]?["k3"] == [80, 2],
                   "closed WAL lost token or cache data")
        let after = try Data(contentsOf: URL(fileURLWithPath: closed))
        try expect(original == after, "read-only WAL scan changed the main database")

        try exec("INSERT INTO model_usage VALUES ('k3', 10, 3, 7, 1, \(ms))")
        let active = A.readZCodeSnapshot(into: &state, at: live, now: now)
        try expect(active.ok && state.zcodeDays?[day] == [110, 8] && active.cache?[day]?["k3"] == [87, 3],
                   "live WAL missed a committed row or double counted the previous snapshot")
        try expect(UsageDatabase.readClosedWAL(at: live) { _ in 1 } == nil,
                   "immutable read bypassed an active WAL")

        // 读中重新打开、换库都不能提交。另验变更真的发生，避免闭包未执行而误过。
        for suffix in ["-wal", "-shm", "-journal", ""] {
            let path = closed + ".race" + suffix + ".sqlite"
            try fm.copyItem(atPath: closed, toPath: path)
            var changed = false
            let result = UsageDatabase.readClosedWAL(at: path) { _ -> Int? in
                if suffix.isEmpty {
                    do {
                        try fm.moveItem(atPath: path, toPath: path + ".previous")
                        try fm.copyItem(atPath: closed, toPath: path)
                        changed = true
                    } catch { return nil }
                } else {
                    changed = fm.createFile(atPath: path + suffix, contents: Data())
                }
                return 1
            }
            try expect(changed, "WAL fixture did not simulate a file change: \(suffix)")
            try expect(result == nil, "accepted a changed WAL snapshot: \(suffix)")
        }
    }

    private static func testClientUsage(root: URL, path: String, now: Date,
                                        exec: (String) throws -> Void) throws {
        typealias A = TokenAggregator
        let today = A.dayString(from: now)
        let cutoff = now.addingTimeInterval(-31 * 86400)
        let seconds = Int64(now.timeIntervalSince1970)
        try exec("CREATE TABLE runs (model TEXT, created_at INTEGER, input_tokens INTEGER, output_tokens INTEGER, cached_tokens INTEGER)")
        try exec("""
            INSERT INTO runs VALUES
            ('kimi/kimi-for-coding', \(seconds), 100, 5, 80),
            ('kimi/k3.1-pro', \(seconds), 20, 2, 9),
            ('kimi/gpt-5', \(seconds), 500, 1, 0),
            (NULL, \(seconds), 1000, 1, 0),
            ('kimi/k3', \(seconds - 40 * 86400), 1000, 1, 0),
            ('kimi/k3', \(seconds + 86400), 1000, 1, 0)
            """)
        var state = A.ScanState()
        func mail() -> A.ClientRead? {
            A.clientRead(id: .godwit, installed: true, cutoffKey: A.dayString(from: cutoff),
                         saved: &state.godwitModelDays) {
                A.scanGodwit(path: path, cutoff: cutoff, now: now)
            }
        }
        let first = mail()
        try expect(first?.tool.modelDays[today]?["kimi-for-coding"] == [100, 5]
            && first?.cache?[today]?["kimi-for-coding"] == [80, 0]
            && first?.tool.windows(now: now).today.total == 127
            && first?.tool.modelDays.count == 1, "Godwit filtering, normalization or cache double count")
        try exec("UPDATE runs SET input_tokens = 110 WHERE model = 'kimi/kimi-for-coding'")
        try expect(mail()?.tool.windows(now: now).today.total == 137
            && mail()?.tool.windows(now: now).today.total == 137, "Godwit snapshots must replace, not append")
        try exec("ALTER TABLE runs RENAME TO unavailable_runs")
        let stale = mail()
        try expect(stale?.tool.ok == false && stale?.cache == nil && stale?.tool.modelDays == state.godwitModelDays
            && stale?.tool.windows(now: now).today.total == 137, "Godwit read failure lost snapshot or reused cache")

        let power = root.appendingPathComponent(".gemini/antigravity/plugin_data/agy-powertools")
        try FileManager.default.createDirectory(at: power, withIntermediateDirectories: true)
        func plugin() -> A.ClientRead? {
            A.readClients(home: root.path, state: &state, cutoff: cutoff, now: now).first { $0.tool.id == .powerTools }
        }
        let empty = plugin()
        try expect(empty?.tool.ok == true && empty?.tool.modelDays.isEmpty == true,
                   "Power Tools without workers must not cause scan failure")
        let sessions = power.appendingPathComponent("external-workers/sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let turn = """
            {"id":"turn_1","startedAt":\(seconds * 1000),"usage":{"inputTokens":100,"cachedInputTokens":75,"outputTokens":5},
             "compactionUsage":{"inputTokens":8,"cachedInputTokens":3,"outputTokens":2}}
            """
        let worker = """
            {"backend":"api","sessionId":"ext_1","model":"k3.1-pro","usage":{"inputTokens":100,"outputTokens":5},
             "turns":[\(turn),\(turn)],"prompt":"not-for-scan-state"}
            """
        let file = sessions.appendingPathComponent("ext_1.json")
        try Data(worker.utf8).write(to: file)
        try Data(worker.utf8).write(to: sessions.appendingPathComponent("copy.json"))
        let mirror = worker.replacingOccurrences(of: "ext_1", with: "ext_2").replacingOccurrences(of: "api", with: "claude")
        try Data(mirror.utf8).write(to: sessions.appendingPathComponent("ext_2.json"))
        // 非直连后端、其他模型和会话副本的 turns 不一定有 Kimi 用量；不能拖垮有效会话。
        let unrelated = [
            ("bridge", "claude", "bridge", "k3.1-pro"),
            ("other", "api", "other", "kimi/gpt-5"),
            ("backup", "api", "ext_1", "k3.1-pro")
        ]
        for (name, backend, id, model) in unrelated {
            let row = """
                {"backend":"\(backend)","sessionId":"\(id)","model":"\(model)",
                 "turns":[{"id":"incomplete","startedAt":\(seconds * 1000)}]}
                """
            try Data(row.utf8).write(to: sessions.appendingPathComponent(name + ".json"))
        }
        let current = plugin()
        try expect(current?.tool.ok == true && current?.tool.modelDays[today]?["k3.1-pro"] == [108, 7]
            && current?.cache?[today]?["k3.1-pro"] == [78, 0]
            && plugin()?.tool.windows(now: now).today.total == 115, "Power Tools session/turn dedup or cache error")
        let encoded = try ScanStateFile.encoded(state)
        let decoded = try A.decodedState(encoded)
        try expect(!String(decoding: encoded, as: UTF8.self).contains("not-for-scan-state")
            && decoded.powerToolsModelDays == state.powerToolsModelDays
            && decoded.godwitModelDays == state.godwitModelDays, "client snapshot round trip or privacy failure")
        // 属于 Kimi 的直连会话缺用量仍须报错、保留历史且不拼接过期缓存。
        let missingUsage = """
            {"backend":"api","sessionId":"ext_1","model":"k3.1-pro",
             "turns":[{"id":"turn_1","startedAt":\(seconds * 1000)}]}
            """
        try Data(missingUsage.utf8).write(to: file)
        let incomplete = plugin()
        try expect(incomplete?.tool.ok == false && incomplete?.cache == nil
            && incomplete?.tool.windows(now: now).today.total == 115,
            "Power Tools missing Kimi usage must not be treated as an unrelated session")
        try Data("{".utf8).write(to: file)
        let failed = plugin()
        try expect(failed?.tool.ok == false && failed?.cache == nil && failed?.tool.windows(now: now).today.total == 115,
                   "Power Tools bad snapshot must preserve prior usage")
    }

    static func run() -> Int32 {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KimiUsage-self-test-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let resetDate = calendar.date(from: DateComponents(year: 2026, month: 11, day: 10, hour: 6, minute: 15))!
            try testNowledgeUsage(root: root)
            try verifyQuotaAndScanBoundaries()
            try verifyFusionPresentation()
            try verifyMonthlyRefresh()
            try verifyJSONLLineEndings(in: root)
            try verifyJSONLTimeZones(in: root)
            try verifyJSONLIntegrity(in: root)
            try verifyCodexParity()
            try expect(Fmt.resetDateTime(resetDate) == "11-10 周二 06:15", "reset weekday formatting changed")
            try expect(Fmt.dayTime(resetDate) == "11-10 06:15", "existing date formatting changed")
            try expect(Fmt.resetDateTime(nil).isEmpty, "missing reset date formatting changed")

            try expect(UsageNumber.finite(Double.nan) == nil, "NaN accepted")
            try expect(UsageNumber.finite("Infinity") == nil, "Infinity accepted")
            try expect(UsageNumber.unitRatio("1.2") == nil, "out-of-range month ratio accepted")

            let tiers: [(Int?, RemainingColorTier)] = [
                (nil, .normal), (0, .red), (19, .red), (20, .orange), (39, .orange),
                (40, .normal), (79, .normal), (80, .green), (100, .green)
            ]
            for (remaining, expected) in tiers {
                try expect(RemainingColorTier(remaining: remaining) == expected,
                           "wrong menu bar color tier for \(remaining.map(String.init) ?? "nil")")
            }
            let previewLine = StackImage.Line(label: "1M", value: "39%", remaining: 39)
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                let appearance = NSAppearance(named: name)!
                // 菜单栏图片已全面动态取色；此处分外观验证解析结果与渲染仍然成立
                let green = RemainingColorTier.green.color(for: appearance).usingColorSpace(.sRGB)
                try expect(green.map { $0.greenComponent > $0.redComponent
                                      && $0.greenComponent > $0.blueComponent } == true,
                           "green tier did not resolve to green for \(name.rawValue)")
                let image = StackImage.make(line1: previewLine, line2: previewLine, appearance: appearance)
                try expect(!image.isTemplate && image.cacheMode == .never
                           && image.size.width > 0 && image.tiffRepresentation != nil,
                           "menu bar uncached color image did not render for \(name.rawValue)")
            }

            // 外观重绘必须真正改变文字颜色：浅色外观画深字，深色外观画浅字。
            func neutralInkCount(_ image: NSImage, white: Bool) -> Int {
                guard let data = image.tiffRepresentation,
                      let bitmap = NSBitmapImageRep(data: data) else { return 0 }
                var count = 0
                for y in 0..<bitmap.pixelsHigh {
                    for x in 0..<bitmap.pixelsWide {
                        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                              color.alphaComponent > 0.8 else { continue }
                        let channels = [color.redComponent, color.greenComponent, color.blueComponent]
                        let brightness = (channels[0] + channels[1] + channels[2]) / 3
                        let grayscale = channels.allSatisfy { abs($0 - brightness) < 0.02 }
                        if grayscale && (white ? brightness > 0.8 : brightness < 0.2) { count += 1 }
                    }
                }
                return count
            }
            let neutralLine = StackImage.Line(label: "5H", value: "50%", remaining: 50)
            let lightImage = StackImage.make(line1: neutralLine, line2: neutralLine,
                                             appearance: NSAppearance(named: .aqua)!)
            let darkImage = StackImage.make(line1: neutralLine, line2: neutralLine,
                                            appearance: NSAppearance(named: .darkAqua)!)
            try expect(neutralInkCount(lightImage, white: false) > 0,
                       "light appearance override did not draw dark menu bar text")
            try expect(neutralInkCount(darkImage, white: true) > 0,
                       "dark appearance override did not draw light menu bar text")

            // 菜单栏几何与 GlmUsage 一致：无 badge 时正文贴左缘；有 badge 时两行正文仍同一 x，badge 向左突出
            let plainGeo = StackImage.geometry(badge1Width: 0, badge2Width: 0, text1Width: 30, text2Width: 30)
            try expect(plainGeo.textX == 1 && plainGeo.badge1X == nil && plainGeo.badge2X == nil
                       && abs(plainGeo.width - 32) < 0.01,
                       "badge-free menubar layout drifted from GlmUsage flush-left baseline")
            let warnFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
            let warnMarkW = NSAttributedString(string: "⚠", attributes: [.font: warnFont]).size().width
            let markedGeo = StackImage.geometry(badge1Width: warnMarkW, badge2Width: warnMarkW,
                                                text1Width: 30, text2Width: 26)
            try expect(markedGeo.badge1X != nil && markedGeo.badge2X != nil && markedGeo.textX > 1
                       && abs((markedGeo.badge1X! + ceil(warnMarkW)) - (markedGeo.badge2X! + ceil(warnMarkW))) < 0.5
                       && markedGeo.badge1X! + ceil(warnMarkW) <= markedGeo.textX,
                       "badge did not hang left of the aligned menubar text column")
            let line2OnlyGeo = StackImage.geometry(badge1Width: 0, badge2Width: warnMarkW,
                                                   text1Width: 30, text2Width: 26)
            try expect(line2OnlyGeo.badge1X == nil && line2OnlyGeo.badge2X != nil
                       && line2OnlyGeo.badge2X! + ceil(warnMarkW) <= line2OnlyGeo.textX,
                       "line-2-only badge shifted the shared text column without hanging left")

            // 10pt semibold 两行渲染：固定标签槽 + 数值右对齐共同右边缘；两位百分比 42pt，⚠ badge 仅在警示时占左列
            func inkProfile(_ image: NSImage) -> (count: Int, top: Int, bottom: Int,
                                                   dark: Int, light: Int, labelDark: Int, labelLight: Int)? {
                guard let data = image.tiffRepresentation,
                      let bitmap = NSBitmapImageRep(data: data) else { return nil }
                let scale = CGFloat(bitmap.pixelsWide) / image.size.width
                var count = 0, top = 0, bottom = 0, dark = 0, light = 0, labelDark = 0, labelLight = 0
                for y in 0..<bitmap.pixelsHigh {
                    for x in 0..<bitmap.pixelsWide {
                        guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                              c.alphaComponent > 0.8 else { continue }
                        count += 1
                        if y <= 2 { top += 1 }                        // 上行（含 ⚠️）渲染到画布顶部
                        if y >= bitmap.pixelsHigh - 6 { bottom += 1 } // 下行落在画布下三分之一，未缺失
                        let brightness = (c.redComponent + c.greenComponent + c.blueComponent) / 3
                        if brightness < 0.25 { dark += 1 }
                        if brightness > 0.85 { light += 1 }
                        // 左下标签区（x<28pt 且不含数值）独立于右侧绿色数字，避免彩色数值掩盖标签墨色回归。
                        if CGFloat(x) / scale < 28 && y >= bitmap.pixelsHigh / 2 {
                            if brightness < 0.25 { labelDark += 1 }
                            if brightness > 0.85 { labelLight += 1 }
                        }
                    }
                }
                return (count, top, bottom, dark, light, labelDark, labelLight)
            }
            let warnLine = StackImage.Line(label: "⚠ 5H", value: "100%", remaining: 100)
            let plainLine = StackImage.Line(label: "1M", value: "100%", remaining: 100)
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                let appearance = NSAppearance(named: name)!
                let warnImage = StackImage.make(line1: warnLine, line2: plainLine, appearance: appearance)
                let narrowImage = StackImage.make(line1: plainLine, line2: plainLine, appearance: appearance)
                try expect(abs(warnImage.size.height - 21) < 0.01,
                           "menu bar canvas height changed from 21pt for \(name.rawValue)")
                try expect(warnImage.size.width >= 48 && warnImage.size.width <= 120,
                           "⚠ 5H + 100% menu bar width unreasonable: \(warnImage.size.width)")
                try expect(narrowImage.size.width < warnImage.size.width,
                           "⚠️ badge did not widen the menu bar image for \(name.rawValue)")
                guard let profile = inkProfile(warnImage) else {
                    try expect(false, "menu bar render produced no bitmap for \(name.rawValue)"); continue
                }
                try expect(profile.count > 100, "menu bar text did not render ink for \(name.rawValue)")
                try expect(profile.top > 0, "top line (⚠️) was clipped away for \(name.rawValue)")
                try expect(profile.bottom > 0, "bottom line was bottom-clipped for \(name.rawValue)")
                if name == .aqua {
                    try expect(profile.dark > 20 && profile.labelDark > 0,
                               "light appearance did not draw dark menu bar labels")
                } else {
                    try expect(profile.light > 20 && profile.labelLight > 0,
                               "dark appearance did not draw light menu bar labels")
                }

                // remaining 统一给 95（绿色档）只按彩色墨迹提取数值列，验证数值右边缘对齐与画布紧凑宽度。
                func greenBands(_ image: NSImage) -> [(minX: Int, maxX: Int)] {
                    guard let data = image.tiffRepresentation,
                          let bitmap = NSBitmapImageRep(data: data) else { return [] }
                    var rowHas = [Bool](repeating: false, count: bitmap.pixelsHigh)
                    var cols = [Int](repeating: Int.max, count: bitmap.pixelsHigh)
                    var rightCols = [Int](repeating: -1, count: bitmap.pixelsHigh)
                    for y in 0..<bitmap.pixelsHigh {
                        for x in 0..<bitmap.pixelsWide {
                            guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                                  c.alphaComponent > 0.8 else { continue }
                            if c.greenComponent - c.redComponent > 0.1 && c.greenComponent - c.blueComponent > 0.05 {
                                rowHas[y] = true
                                cols[y] = min(cols[y], x)
                                rightCols[y] = max(rightCols[y], x)
                            }
                        }
                    }
                    var bands: [(minX: Int, maxX: Int)] = []
                    for y in 0..<bitmap.pixelsHigh where rowHas[y] {
                        if bands.isEmpty || (y > 0 && !rowHas[y - 1]) {
                            bands.append((cols[y], rightCols[y]))
                        } else {
                            bands[bands.count - 1].minX = min(bands[bands.count - 1].minX, cols[y])
                            bands[bands.count - 1].maxX = max(bands[bands.count - 1].maxX, rightCols[y])
                        }
                    }
                    return bands
                }
                func renderPair(_ p1: (String, String), _ p2: (String, String)) -> NSImage {
                    StackImage.make(line1: .init(label: p1.0, value: p1.1, remaining: 95),
                                    line2: .init(label: p2.0, value: p2.1, remaining: 95),
                                    appearance: appearance)
                }
                let labelSlot = ceil(NSAttributedString(
                    string: "1M", attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)]).size().width)
                for (pair1, pair2, expectBothEdges) in [
                    (("5H", "99%"), ("1M", "99%"), true),
                    (("5H", "95%"), ("1M", "99%"), true),
                    (("5H", "5%"), ("1M", "99%"), false),
                    (("5H", "100%"), ("1M", "99%"), false),
                    (("⚠ 5H", "99%"), ("1M", "99%"), true)
                ] as [((String, String), (String, String), Bool)] {
                    let rendered = renderPair(pair1, pair2)
                    let bands = greenBands(rendered)
                    guard bands.count == 2, let data = rendered.tiffRepresentation,
                          let bitmap = NSBitmapImageRep(data: data) else {
                        try expect(false, "expected two green value bands for \(pair1)/\(pair2)"); continue
                    }
                    let scale = CGFloat(bitmap.pixelsWide) / rendered.size.width
                    let hasBadge = pair1.0.hasPrefix("⚠ ") || pair2.0.hasPrefix("⚠ ")
                    let textX: CGFloat = hasBadge ? 13 : 1
                    let rightEdge = textX + labelSlot + max(
                        NSAttributedString(string: pair1.1, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)]).size().width,
                        NSAttributedString(string: pair2.1, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)]).size().width)
                    let expectedW = ceil(rightEdge + 1)
                    try expect(abs(rendered.size.width - expectedW) < 0.01 && (hasBadge || rendered.size.width <= 49),
                               "menu bar canvas width mismatch for \(pair1)/\(pair2): got \(rendered.size.width), expected \(expectedW)")
                    // 共同右边缘右对齐：% 右墨迹边缘两行差不超过 1pt（同字符串时 <=1px）。
                    try expect(abs(CGFloat(bands[0].maxX - bands[1].maxX)) / scale <= 1.0,
                               "value right edges (%) not aligned: \(pair1) vs \(pair2) maxXpt=\(bands.map { CGFloat($0.maxX) / scale })")
                    if expectBothEdges {
                        try expect(abs(CGFloat(bands[0].minX - bands[1].minX)) / scale <= 1.0,
                                   "equal-width values left edges not aligned: \(pair1) vs \(pair2)")
                    }
                    for i in 0..<2 {
                        let labelPlain = i == 0 ? (hasBadge && pair1.0.hasPrefix("⚠ ") ? String(pair1.0.dropFirst(2)) : pair1.0)
                                               : (hasBadge && pair2.0.hasPrefix("⚠ ") ? String(pair2.0.dropFirst(2)) : pair2.0)
                        let labelRightPt = textX + NSAttributedString(
                            string: labelPlain, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)]).size().width
                        try expect(CGFloat(bands[i].minX) / scale >= labelRightPt - 0.5,
                                   "value overlaps label \(i): \(pair1)/\(pair2) minXpt=\(CGFloat(bands[i].minX) / scale) labelRight=\(labelRightPt)")
                        try expect(bands[i].maxX < bitmap.pixelsWide - 1,
                                   "value right-clipped on canvas: \(pair1)/\(pair2) maxX=\(bands[i].maxX)/\(bitmap.pixelsWide)")
                    }
                }
                // 显式锚定方案一的常态与 100% 宽度契约（42pt / 49pt），不依赖上方公式自证。
                try expect(abs(renderPair(("5H", "99%"), ("1M", "99%")).size.width - 42) < 0.01
                           && abs(renderPair(("5H", "100%"), ("1M", "99%")).size.width - 49) < 0.01,
                           "menu bar compact width contract (42pt two-digit, 49pt with 100%) regressed")
            }

            for (name, hex) in [("Free", 0x949BA6), ("Go", 0x16A6A1), ("Andante", 0x16A6A1),
                                ("Plus", 0x2887E8), ("Moderato", 0x2887E8),
                                ("Pro", 0x8B5CF6), ("Allegretto", 0x8B5CF6),
                                ("Max", 0xE2A23A), ("Allegro", 0xE2A23A),
                                ("Ultra", 0xE46B45), ("Vivace", 0xE46B45),
                                ("Provisional", 0x949BA6)] {
                let result = PlanTagView.presentation(for: " \(name.lowercased()) ")
                let legacyNames = ["Andante", "Moderato", "Allegretto", "Allegro", "Vivace"]
                let expectedName = name == "Provisional" ? "UNKNOWN" : (legacyNames.contains(name) ? name : name.uppercased())
                try expect(result.name == expectedName,
                           "incorrect plan name for \(name)")
                guard let color = result.color.usingColorSpace(.sRGB) else {
                    try expect(false, "missing plan color for \(name)"); continue
                }
                try expect(abs(color.redComponent - CGFloat((hex >> 16) & 0xff) / 255) < 0.001 &&
                           abs(color.greenComponent - CGFloat((hex >> 8) & 0xff) / 255) < 0.001 &&
                           abs(color.blueComponent - CGFloat(hex & 0xff) / 255) < 0.001,
                           "incorrect plan color for \(name)")
            }
            // MARK: 面板背景样式（解析/持久化/菜单结构/旧系统降级/reduce 强制/切换不重建）
            // 内存 backend：绝不读写真实用户偏好；结束恢复生产存取与系统判定。
            let endPrivacy = PanelHoverPrivacyPreference.beginMemoryOverride()
            defer { endPrivacy() }
            let endHoverBackend = PanelHoverPreference.beginMemoryOverride()
            defer { endHoverBackend() }
            let endMemoryBackend = PanelBackgroundStyleStore.beginMemoryOverride()
            // 卡片布局同款内存 backend：self-test 从干净默认布局开始，
            // 不读真实用户已保存的 panelCardLayout（否则后续卡片顺序/几何断言会变成机器相关）。
            let endLayoutBackend = KimiPanelLayoutStore.beginMemoryOverride()
            UsagePanelController.liquidGlassSupportOverride = false
            let styleController = UsagePanelController()
            // 注入最小模型并补一次内容重建：让「切换不重建」断言有真实内容可对照（面板保持关闭）。
            styleController.update(model: UsagePanelModel(
                updateItem: nil, title: "Kimi 用量", planName: nil, accountLine: nil, quotas: [],
                usage: UsagePanelModel.TokenSection(title: "本机用量", accent: .codex, buckets: [], notices: []),
                brief: UsagePanelModel.BriefSection(days: [],
                    day: UsagePanelModel.BriefComparison(label: "较昨日", text: "数据不足",
                        direction: .flat, detail: ""),
                    week: UsagePanelModel.BriefComparison(label: "较前 7 天", text: "数据不足",
                        direction: .flat, detail: ""),
                    notices: []),
                tools: UsagePanelModel.ToolsSection(periods: [], notices: []),
                cache: UsagePanelModel.CacheSection(periods: []),
                history: QuotaCycleSnapshot.inactive,
                notices: [], version: "版本 --",
                refreshItem: NSMenuItem(title: "刷新", action: nil, keyEquivalent: "")))
            // 隔离真实无障碍状态：显式给定 reduce=false，机器开启「降低透明度」也不影响判定。
            styleController.previewReduceTransparencyOverride = false
            defer {
                endMemoryBackend()
                endLayoutBackend()
                UsagePanelController.liquidGlassSupportOverride = nil
            }
            try expect(PanelBackgroundStyle.defaultsKey == "panelBackgroundStyle", "background style defaults key changed")
            try expect(PanelBackgroundStyle.parse(nil) == .solid, "missing background style did not fall back to solid")
            try expect(PanelBackgroundStyle.parse("") == .solid, "empty background style did not fall back to solid")
            try expect(PanelBackgroundStyle.parse("bogus") == .solid, "invalid background style did not fall back to solid")
            try expect(PanelBackgroundStyle.parse("solid") == .solid
                       && PanelBackgroundStyle.parse("liquidGlass") == .liquidGlass
                       && PanelBackgroundStyle.parse("classicMaterial") == .classicMaterial,
                       "background style raw values changed")
            try expect(PanelBackgroundStyleStore.load() == .solid, "fresh defaults did not fall back to solid")
            PanelBackgroundStyleStore.save(.classicMaterial)
            try expect(PanelBackgroundStyleStore.load() == .classicMaterial, "background style did not persist")
            PanelBackgroundStyleStore.setRawForTest("glassy")
            try expect(PanelBackgroundStyleStore.load() == .solid, "invalid stored style did not fall back to solid")

            // 菜单结构离线断言（不弹真实 NSMenu）：顺序固定，当前项打勾，目标/动作齐全
            func menuProfile(_ menu: NSMenu, stored: PanelBackgroundStyle, liquidTitle: String) throws {
                let titles = menu.items.map(\.title)
                try expect(titles == ["纯色", liquidTitle, "经典毛玻璃"], "background menu order changed: \(titles)")
                for (item, style) in zip(menu.items, PanelBackgroundStyle.allCases) {
                    try expect(item.representedObject as? String == style.rawValue, "background menu payload changed")
                    try expect((item.state == .on) == (style == stored), "background menu checkmark wrong for \(style.rawValue)")
                    try expect(item.action != nil && item.target != nil, "background menu item missing target/action")
                }
            }
            // 纯色卡片和底板都不透色，且明暗下都保持层次。玻璃在增强对比度时改回实色卡片。
            func usesOpaqueCanvas() -> Bool {
                styleController.solid.updateLayer()
                return !styleController.solid.isHidden && styleController.solid.layer?.backgroundColor?.alpha == 1
                    && styleController.effect.isHidden
            }
            for dark in [false, true] {
                let colors = KimiPanelMaterial.solid.cardColors(dark: dark)
                let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
                var canvas: CGColor?
                appearance.performAsCurrentDrawingAppearance { canvas = KimiPanelMaterial.canvas.cgColor }
                try expect(colors.count == 2 && colors.allSatisfy { $0.alpha == 1 && $0 != canvas }
                           && colors.first == colors.last, "solid cards require a distinct opaque fill")
                for style in [PanelBackgroundStyle.classicMaterial, .liquidGlass] {
                    let glass = KimiPanelMaterial(style: style, increasedContrast: false).cardColors(dark: dark)
                    let contrast = KimiPanelMaterial(style: style, increasedContrast: true).cardColors(dark: dark)
                    try expect(glass.first != glass.last && glass.allSatisfy { $0.alpha > 0 && $0.alpha < 1 }
                               && contrast.allSatisfy { $0.alpha == 1 }, "glass or high-contrast fill changed")
                }
            }
            try expect(usesOpaqueCanvas(),
                       "solid style did not show opaque solid layer and hide effect")

            // 头部几何：面板设置按钮贴 header trailing（外层 row 弹性间隔撑开），
            // 24×24 尺寸固定，位置不随套餐标签宽度漂移。
            let geometryTarget = ProcessInfo.processInfo   // 仅充当 target，测试内不点击
            let geometryAction = Selector(("panelSettingsMenuDummy:"))
            func makeHeader(plan: String?, account: String? = nil) -> PanelHeaderView {
                PanelHeaderView(model: UsagePanelModel(
                    updateItem: nil, title: "Kimi 用量", planName: plan, accountLine: account, quotas: [],
                    usage: UsagePanelModel.TokenSection(title: "本机用量", accent: .codex, buckets: [], notices: []),
                    brief: UsagePanelModel.BriefSection(days: [],
                        day: UsagePanelModel.BriefComparison(label: "较昨日", text: "数据不足",
                            direction: .flat, detail: ""),
                        week: UsagePanelModel.BriefComparison(label: "较前 7 天", text: "数据不足",
                            direction: .flat, detail: ""),
                        notices: []),
                    tools: UsagePanelModel.ToolsSection(periods: [], notices: []),
                    cache: UsagePanelModel.CacheSection(periods: []),
                    history: QuotaCycleSnapshot.inactive,
                    notices: [], version: "版本 --",
                    refreshItem: NSMenuItem(title: "刷新", action: nil, keyEquivalent: "")),
                    settingsTarget: geometryTarget, settingsAction: geometryAction)
            }
            func headerButtonFrame(plan: String) -> NSRect {
                let header = makeHeader(plan: plan)
                header.frame = NSRect(x: 0, y: 0, width: 330, height: 60)
                header.layoutSubtreeIfNeeded()
                guard let button = header.panelSettingsButton else { return .zero }
                return button.convert(button.bounds, to: header)
            }
            let shortPlanFrame = headerButtonFrame(plan: "GO")
            let longPlanFrame = headerButtonFrame(plan: "ALLEGRETTO")
            try expect(!shortPlanFrame.isEmpty, "header panel settings button missing")
            // 名义 24×24；NSButton 内部内容约束会随符号高度微调实际 frame（paintpalette ~24.5×30.5，
            // gearshape ~24×23）——点击热区视觉等价，断言用容差守住下限，避免对引擎消解细节过拟合。
            try expect(abs(NSMaxX(shortPlanFrame) - 330) < 1,
                       "settings button not pinned to header trailing: \(shortPlanFrame)")
            try expect(shortPlanFrame.width >= 22 && shortPlanFrame.width <= 25.5
                       && shortPlanFrame.height >= 18 && shortPlanFrame.height <= 32,
                       "panel settings button is far from nominal 24×24: \(shortPlanFrame)")
            try expect(abs(NSMaxX(longPlanFrame) - NSMaxX(shortPlanFrame)) < 0.5,
                       "background button drifts with plan tag width: \(shortPlanFrame) vs \(longPlanFrame)")
            func descendants(_ view: NSView) -> [NSView] {
                [view] + view.subviews.flatMap { descendants($0) }
            }
            for width: CGFloat in [300, 330] {
                let header = makeHeader(plan: "Allegretto", account: "Test User (138****0000)")
                header.frame = NSRect(x: 0, y: 0, width: width, height: 60)
                header.layoutSubtreeIfNeeded()
                let labels = descendants(header).compactMap { $0 as? NSTextField }
                guard let titleLabel = labels.first(where: { $0.stringValue == "Kimi 用量" }),
                      let planLabel = labels.first(where: { $0.stringValue == "Allegretto" }) else {
                    throw Failure(description: "header title or plan label missing")
                }
                try expect(titleLabel.frame.width + 0.5 >= titleLabel.intrinsicContentSize.width,
                           "title truncated at header width \(width): \(titleLabel.frame.width) < \(titleLabel.intrinsicContentSize.width)")
                try expect(planLabel.frame.width + 0.5 >= planLabel.intrinsicContentSize.width,
                           "plan label truncated at header width \(width): \(planLabel.frame.width) < \(planLabel.intrinsicContentSize.width)")
            }
            let legacyMenu = styleController.makeBackgroundStyleMenu()
            try menuProfile(legacyMenu, stored: .solid, liquidTitle: "液态玻璃（需 macOS 26+）")
            try expect(legacyMenu.items[0].isEnabled && legacyMenu.items[2].isEnabled,
                       "legacy system wrongly disabled non-liquid background items")
            try expect(!legacyMenu.items[1].isEnabled && legacyMenu.items[1].toolTip == "需 macOS 26+",
                       "legacy system did not disable liquid glass item with macOS 26 note")

            // 旧系统 + 存储 liquidGlass：渲染降级 classicMaterial，存储值不改写，菜单仍打勾但禁用
            PanelBackgroundStyleStore.setRawForTest(PanelBackgroundStyle.liquidGlass.rawValue)
            let legacyLiquidController = UsagePanelController()
            legacyLiquidController.previewReduceTransparencyOverride = false
            try expect(legacyLiquidController.storedBackgroundStyle == .liquidGlass, "stored liquid style lost on reload")
            legacyLiquidController.applyBackgroundStyle()
            try expect(legacyLiquidController.solid.isHidden && !legacyLiquidController.effect.isHidden,
                       "legacy system did not degrade stored liquid style to classic material")
            try expect(PanelBackgroundStyleStore.load() == .liquidGlass, "legacy degradation rewrote stored preference")
            let legacyBackground = legacyLiquidController.makePanelSettingsMenu().items[2]
            try expect(legacyBackground.title == "背景样式\t经典毛玻璃", "legacy background label did not match rendering")
            guard let legacyLiquidMenu = legacyBackground.submenu else { throw Failure(description: "missing background submenu") }
            try expect(legacyLiquidMenu.items[1].state == .on && !legacyLiquidMenu.items[1].isEnabled,
                       "legacy menu did not reflect stored liquid style as checked but disabled")

            // 新系统：经菜单动作真实选中 liquidGlass → 双自绘层隐藏 + 持久化；切换不重建内容
            UsagePanelController.liquidGlassSupportOverride = true
            func select(_ controller: UsagePanelController, _ style: PanelBackgroundStyle) {
                let item = NSMenuItem(title: style.menuTitle, action: nil, keyEquivalent: "")
                item.representedObject = style.rawValue
                controller.selectBackgroundStyle(item)
            }
            select(styleController, .liquidGlass)
            try expect(styleController.storedBackgroundStyle == .liquidGlass, "menu selection did not update stored style")
            try expect(PanelBackgroundStyleStore.load() == .liquidGlass, "menu selection did not persist style")
            try expect(styleController.solid.isHidden && styleController.effect.isHidden,
                       "liquid glass on modern system did not hide both painted layers")
            try expect(!styleController.arrangedContentViewsForTest.isEmpty, "no content rows available for identity check")
            // 底栏胶囊标题居中（原「退出」按钮居中锁定的延续：版本/刷新胶囊在 hover 底色内居中）
            let footerPills = descendants(styleController.footerContainerForTest).compactMap { $0 as? PanelActionButton }
            try expect(footerPills.contains { $0.identifier?.rawValue == "PanelRole.footer.version" }
                       && footerPills.contains { $0.identifier?.rawValue == "PanelRole.footer.refresh" }
                       && footerPills.allSatisfy { $0.alignment == .center },
                       "footer pills missing or title not centered inside hover background")
            let faces = styleController.arrangedContentViewsForTest.compactMap { ($0 as? PanelCardView)?.surface }
            try expect(faces.count == 6 && faces.allSatisfy { $0.material.style == .liquidGlass }, "material missed a card")
            if #available(macOS 26.0, *) {
                try expect(faces.allSatisfy { $0.subviews.contains { $0 is NSGlassEffectView } }, "native glass missing")
            }
            styleController.previewIncreaseContrastOverride = true
            styleController.applyBackgroundStyle()
            try expect(faces.allSatisfy { $0.material.increasedContrast }, "card contrast not updated")
            styleController.previewIncreaseContrastOverride = false
            let contentBefore = styleController.arrangedContentViewsForTest.map(ObjectIdentifier.init)
            select(styleController, .classicMaterial)
            select(styleController, .solid)
            try expect(faces.allSatisfy { $0.material == .solid && $0.subviews.isEmpty }, "solid fallback retained glass")
            let contentAfter = styleController.arrangedContentViewsForTest.map(ObjectIdentifier.init)
            try expect(contentBefore == contentAfter, "background style switch rebuilt panel content")
            try expect(usesOpaqueCanvas(),
                       "solid style re-apply did not restore opaque layer")
            let modernMenu = styleController.makeBackgroundStyleMenu()
            try menuProfile(modernMenu, stored: .solid, liquidTitle: "液态玻璃")
            try expect(modernMenu.items[1].isEnabled, "modern system disabled liquid glass menu item")
            let modernLiquidTip = modernMenu.items[1].toolTip
            try expect(modernLiquidTip == nil || modernLiquidTip!.isEmpty, "modern liquid item carried legacy macOS 26 note")

            // 降低透明度：临时强制 solid（opacity=1、effect 隐藏），偏好不被改写；解除后恢复
            // （解除即回到显式 false，与预览一致：非 nil 就绝不读真实无障碍状态）
            select(styleController, .classicMaterial)
            try expect(!styleController.effect.isHidden, "classic style did not show effect layer")
            styleController.previewReduceTransparencyOverride = true
            styleController.applyBackgroundStyle()
            try expect(usesOpaqueCanvas(),
                       "reduce transparency did not force solid rendering")
            try expect(styleController.storedBackgroundStyle == .classicMaterial
                       && PanelBackgroundStyleStore.load() == .classicMaterial,
                       "reduce transparency rewrote stored preference")
            styleController.previewReduceTransparencyOverride = false
            styleController.applyBackgroundStyle()
            try expect(!styleController.effect.isHidden,
                       "explicit reduce=false must ignore real accessibility state")

            // 预览覆盖：渲染跟随覆盖值且绝不落盘（模拟 --visual-preview-background=）
            _ = PanelBackgroundStyleStore.beginMemoryOverride()   // 存储重置回缺省 solid
            try expect(PanelBackgroundStyleStore.load() == .solid, "storage reset did not fall back to solid")
            try expect(styleController.storedBackgroundStyle == .classicMaterial,
                       "in-memory style should not follow defaults removal")
            styleController.previewBackgroundOverride = .liquidGlass
            styleController.previewSuppressesPersistence = true
            styleController.applyBackgroundStyle()
            try expect(styleController.solid.isHidden && styleController.effect.isHidden,
                       "preview background override did not render liquid glass")
            select(styleController, .classicMaterial)
            try expect(!PanelBackgroundStyleStore.hasValueForTest,
                       "preview mode wrote real stored preference")
            try expect(styleController.storedBackgroundStyle == .classicMaterial,
                       "preview suppression cleared in-memory style")
            let overrideMenu = styleController.makeBackgroundStyleMenu()
            try menuProfile(overrideMenu, stored: .liquidGlass, liquidTitle: "液态玻璃")
            styleController.previewBackgroundOverride = nil
            styleController.previewSuppressesPersistence = false
            styleController.applyBackgroundStyle()
            try expect(!styleController.effect.isHidden, "classic rendering lost after preview override release")

            // MARK: 面板等值跳过（L1 半项）：展开期间模型无变化只换存不重建，数值变化才重建
            func skipFixtureModel(total: String) -> UsagePanelModel {
                UsagePanelModel(
                    updateItem: nil, title: "Kimi 用量", planName: nil, accountLine: nil, quotas: [],
                    usage: UsagePanelModel.TokenSection(title: "本机用量", accent: .codex,
                        buckets: [UsagePanelModel.TokenBucket(summaryLabel: "今日", detailLabel: "今日",
                            total: total, input: total, output: "0", models: [])],
                        notices: []),
                    brief: UsagePanelModel.BriefSection(days: [],
                        day: UsagePanelModel.BriefComparison(label: "较昨日", text: "数据不足",
                            direction: .flat, detail: ""),
                        week: UsagePanelModel.BriefComparison(label: "较前 7 天", text: "数据不足",
                            direction: .flat, detail: ""),
                        notices: []),
                    tools: UsagePanelModel.ToolsSection(periods: [], notices: []),
                    cache: UsagePanelModel.CacheSection(periods: []),
                    history: QuotaCycleSnapshot.inactive,
                    notices: [], version: "版本 --",
                    refreshItem: NSMenuItem(title: "刷新", action: nil, keyEquivalent: ""))
            }
            try verifyRefreshReceipts(skipFixtureModel(total: "1K"))
            let skipController = UsagePanelController()
            func pumpPanelQueue() {
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            }
            skipController.update(model: skipFixtureModel(total: "1K"), panelIsOpen: true)
            pumpPanelQueue()
            let skipBaseline = skipController.arrangedContentViewsForTest.map(ObjectIdentifier.init)
            try expect(!skipBaseline.isEmpty, "panel skip fixture failed to build content")
            // (a) 相同数据两次 update（展开态）：内容栈逐元素身份不变（等值跳过，不重建）
            skipController.update(model: skipFixtureModel(total: "1K"), panelIsOpen: true)
            pumpPanelQueue()
            try expect(skipController.arrangedContentViewsForTest.map(ObjectIdentifier.init) == skipBaseline,
                       "equal model update must not rebuild panel content")
            // (b) 任一数值变化 → 重建发生（比较不得过宽）
            skipController.update(model: skipFixtureModel(total: "2K"), panelIsOpen: true)
            pumpPanelQueue()
            try expect(skipController.arrangedContentViewsForTest.map(ObjectIdentifier.init) != skipBaseline,
                       "changed model must rebuild panel content")
            // (c) 底栏单行化字段进等值比较：任一新字段变化都必须触发重建（比较不得过宽）
            var okTextVariant = skipFixtureModel(total: "1K")
            okTextVariant.quotaLastOKText = "14:32"
            try expect(okTextVariant != skipFixtureModel(total: "1K"),
                       "footer quota last-OK text must be captured by equality")
            var inFlightVariant = skipFixtureModel(total: "1K")
            inFlightVariant.refreshInFlight = true
            try expect(inFlightVariant != skipFixtureModel(total: "1K"),
                       "footer refresh-in-flight must be captured by equality")
            var errorLineVariant = skipFixtureModel(total: "1K")
            errorLineVariant.fiveHourErrorLine = "刷新失败：x · 最后成功 --"
            try expect(errorLineVariant != skipFixtureModel(total: "1K"),
                       "footer five-hour error line must be captured by equality")

            skipController.update(model: errorLineVariant, panelIsOpen: false)
            _ = skipController.rebuildContentForTest(width: 300)
            try expect(descendants(skipController.footerContainerForTest).compactMap { $0 as? NSTextField }
                       .contains { $0.stringValue == "5 小时未更新" },
                       "offline footer must refer to the rolling five-hour quota")
            // (d) 底栏单行化：版本胶囊/更新时间/刷新胶囊标识齐备、退出按钮不残留；
            //     在飞态模型重建后刷新胶囊禁点且标题「刷新中…」
            func footerButtons(_ controller: UsagePanelController) -> [PanelActionButton] {
                descendants(controller.footerContainerForTest).compactMap { $0 as? PanelActionButton }
            }
            skipController.update(model: skipFixtureModel(total: "1K"), panelIsOpen: false)
            _ = skipController.rebuildContentForTest(width: 330)
            let idleFooter = footerButtons(skipController)
            guard let idleVersion = idleFooter.first(where: { $0.identifier?.rawValue == "PanelRole.footer.version" }),
                  let idleRefresh = idleFooter.first(where: { $0.identifier?.rawValue == "PanelRole.footer.refresh" }) else {
                throw Failure(description: "footer version/refresh pill missing: \(idleFooter.map { $0.identifier?.rawValue ?? "?" })")
            }
            try expect(idleVersion.isEnabled && idleRefresh.isEnabled,
                       "footer pills must be enabled when idle")
            try expect(descendants(skipController.footerContainerForTest).compactMap { $0 as? NSTextField }
                           .contains { $0.identifier?.rawValue == "PanelRole.footer.updatedAt" },
                       "footer updatedAt label missing")
            try expect(!idleFooter.contains { $0.identifier?.rawValue == "PanelRole.footer.quit" },
                       "footer quit button must be removed (quit lives in ⚙ menu only)")
            skipController.update(model: inFlightVariant, panelIsOpen: false)
            _ = skipController.rebuildContentForTest(width: 330)
            try expect(footerButtons(skipController).contains {
                !$0.isEnabled && $0.attributedTitle.string.hasSuffix("刷新")
            }, "refresh must lock before showing busy")
            inFlightVariant.refreshBusyVisible = true
            skipController.update(model: inFlightVariant, panelIsOpen: false)
            _ = skipController.rebuildContentForTest(width: 330)
            let inFlightFooter = footerButtons(skipController)
            guard let inFlightRefresh = inFlightFooter.first(where: { $0.identifier?.rawValue == "PanelRole.footer.refresh" }) else {
                throw Failure(description: "footer refresh pill missing in in-flight rebuild")
            }
            try expect(!inFlightRefresh.isEnabled
                       && inFlightRefresh.attributedTitle.string.contains("刷新中"),
                       "in-flight refresh pill must be disabled and titled 刷新中…")

            // MARK: 月度额度回顾卡片（固定 fixture：顺序 / 单槽几何 / 固定详情 / 短历史等高 / 空态与状态文案）
            try expect(QuotaCycleSnapshot.previewFixture.recordCount >= 13,
                       "preview fixture must offer at least 13 cycles for paging geometry checks")
            try expect(QuotaCycleSnapshot.previewShortFixture.recordCount == 4,
                       "short fixture must hold fewer than six cycles")
            try expect(QuotaCycleSnapshot.previewOneFixture.recordCount == 1
                       && QuotaCycleSnapshot.previewSixFixture.recordCount == 6
                       && QuotaCycleSnapshot.previewLongFixture.recordCount == 25,
                       "preview count matrix must cover 1/6/25 cycles")
            let crossYearLabels = QuotaCyclePresentation.items(from: .previewCrossYearFixture).map(\.startLabel)
            try expect(crossYearLabels.contains { $0.hasPrefix("12/") }
                       && crossYearLabels.contains { $0.hasPrefix("01/") },
                       "cross-year fixture must cover December and January")
            try expect(!QuotaCycleSnapshot.previewLoadFailedFixture.loaded
                       && QuotaCycleSnapshot.previewLoadFailedFixture.persistenceFailed,
                       "load-failure fixture must be neutral and preserve the original file")
            try expect(QuotaCycleSnapshot.previewPendingFixture.pendingTransition != nil,
                       "pending fixture must carry an unconfirmed transition")
            try expect(QuotaCycleSnapshot.previewEmptyFixture.loaded
                       && QuotaCycleSnapshot.previewEmptyFixture.recordCount == 0,
                       "empty fixture must be loaded with zero cycles")
            let previewItems = QuotaCyclePresentation.items(from: .previewFixture)
            guard let currentItem = previewItems.last else {
                throw Failure(description: "preview fixture must include a current cycle")
            }
            try expect(currentItem.usedText == "42%", "current primary value must use observed percent")
            try expect(currentItem.detailTitle.contains("本期")
                       && currentItem.detailValue.contains("观测剩余 58%"),
                       "current status and remaining must remain in hover details")
            let expired = QuotaCyclePresentation.items(from: .previewFixture, resetElapsed: true).last
            try expect(currentItem.currentSummary == "本期已用 42%" && currentItem.isCurrent
                       && expired?.id == currentItem.id && expired?.isCurrent == false
                       && expired?.currentSummary == "等待重置确认"
                       && expired?.detailTitle.contains("等待重置确认") == true
                       && expired?.detailValue.contains("当时剩余 58%") == true
                       && expired?.accessibilityText.contains("观测剩余") == false,
                       "elapsed cycles must keep the last observation without claiming current balance")
            try expect(QuotaCycleVisualMetrics.canvasHeight == 96
                       && QuotaCycleVisualMetrics.barAreaHeight == 66
                       && KimiPanelVisuals.slotWidth == 12
                       && KimiPanelVisuals.slotCornerRadius == 2
                       && QuotaCycleVisualMetrics.trackFillAlpha == 0.25,
                       "quota chart must use GLM v1.5.3 slot metrics")
            // 额度备援/失效后历史仅表示最后一次 Code 记录。读数和菜单栏按相同的边界格式化。
            let shortModel = QuotaCycleSnapshot.previewShortFixture
            let offlineItems = QuotaCyclePresentation.items(from: shortModel, lastRecordOnly: true)
            guard let lastCodeItem = offlineItems.last, let stamp = lastCodeItem.lastObservedAt else {
                throw Failure(description: "last Code record missing")
            }
            try expect(!lastCodeItem.isCurrent && lastCodeItem.currentSummary?.contains("上次记录") == true
                       && lastCodeItem.detailTitle.contains(Fmt.time(stamp)) && lastCodeItem.detailValue.contains("当时剩余")
                       && !lastCodeItem.accessibilityText.contains("本期进行中"),
                       "stale history must show the last Code timestamp instead of a current balance")
            let resetAndStale = QuotaCyclePresentation.items(from: shortModel, resetElapsed: true, lastRecordOnly: true)
            try expect(resetAndStale.last?.currentSummary == QuotaOverview.awaitingReset,
                       "fallback must not hide pending reset confirmation")
            for ratio in [0.0015, 0.803, 0.805, 0.9999, 1.0] {
                var sample = shortModel
                sample.current?.lastObservedUsedPercent = ratio * 100
                let expected = Fmt.quotaPct(UsageNumber.remaining(ratio))
                try expect(QuotaCyclePresentation.items(from: sample).last?.remainderSummary == "记录剩余 " + expected,
                           "month history and overview disagree at \(ratio)")
            }
            // 仅模拟 AppKit 离屏窗口，不显示窗口、不读取真实账号。
            for moon in [false, true] {
                let state = QuotaCycleViewState(visibleItems: offlineItems, pageOffset: 0, pageCount: 1,
                    hasMoreBeyondWindow: false, pinnedID: lastCodeItem.id, currentSummary: lastCodeItem.currentSummary)
                var steps: [Int] = []
                let section = QuotaCycleHistorySectionView(model: shortModel, state: state, expanded: true,
                    target: NSApp!, action: #selector(NSApplication.hide(_:)), onPin: { _ in }, onPage: { _ in },
                    onExtendWindow: {}, onStep: { steps.append($0) }, moonDetails: moon)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 258, height: 224),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.contentView = section
                section.layoutSubtreeIfNeeded()
                guard let chart = descendants(section).compactMap({ $0 as? QuotaCycleChartCanvas }).first else {
                    throw Failure(description: "missing chart for last recorded month")
                }
                try expect(chart.isAccessibilityElement() && chart.accessibilityRole() == .group
                           && !NSAccessibility.unignoredChildren(from: [chart]).isEmpty
                           && chart.accessibilityPerformDecrement() && chart.accessibilityPerformIncrement()
                           && steps == [-1, 1], "history must expose accessible month navigation")
                func move(to x: CGFloat) throws {
                    let point = chart.convert(CGPoint(x: x, y: chart.bounds.midY), to: nil)
                    guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                        timestamp: 0, windowNumber: window.windowNumber, context: nil,
                        eventNumber: 0, clickCount: 0, pressure: 0) else {
                        throw Failure(description: "could not create history hover event")
                    }
                    chart.mouseMoved(with: event)
                }
                func shows(_ item: QuotaCycleItem) -> Bool {
                    chart.effectiveID == item.id && section.displayedItem == item
                        && chart.accessibilityValue() as? String == item.accessibilityText
                        && (moon ? section.showsInlineDetailsForPreview(item)
                            : chart.toolTip?.contains(item.detailValue) == true)
                }
                let x = chart.groupFramesForTest[0].slot.midX
                try move(to: x)
                try expect(shows(offlineItems[0]), "short chart hover did not show the first month")
                try move(to: 1)
                try expect(shows(lastCodeItem), "moving into chart padding did not restore the pinned month")
                try move(to: x)
                window.contentView = nil
                window.contentView = section
                section.layoutSubtreeIfNeeded()
                try expect(shows(lastCodeItem), "detaching a hovered chart left stale month details")
                if !moon {
                    // 在槽旁采样列底。用指定起点冻结移动首帧，避免依赖测试机器的帧率。
                    chart.items = QuotaCyclePresentation.items(from: shortModel)
                    chart.setFallback(nil)
                    chart.finishMotion()
                    let slots = chart.groupFramesForTest.map(\.slot)
                    func checkBands(_ first: CGFloat, _ last: CGFloat) throws {
                        guard let image = chart.bitmapImageRepForCachingDisplay(in: chart.bounds) else {
                            throw Failure(description: "cannot render classic history")
                        }
                        chart.cacheDisplay(in: chart.bounds, to: image)
                        let scale = CGFloat(image.pixelsWide) / chart.bounds.width
                        for (slot, alpha) in [(slots[0], first), (slots[slots.count - 1], last)] {
                            let pixel = image.colorAt(x: Int((slot.minX + 7) * scale), y: image.pixelsHigh / 2)
                            try expect(abs((pixel?.alphaComponent ?? -1) - alpha) < 0.01,
                                       "classic history doubled or lost column tint at \(chart.displayedIndex)")
                        }
                    }
                    try checkBands(0, QuotaCycleVisualMetrics.selectedTintAlpha)
                    try move(to: x)
                    if !PanelMotion.reduced {
                        try checkBands(0, QuotaCycleVisualMetrics.hoverTintAlpha)
                        chart.moveSelection(from: 0.04)
                        try checkBands(QuotaCycleVisualMetrics.hoverTintAlpha, QuotaCycleVisualMetrics.currentTintAlpha)
                    }
                    chart.finishMotion()
                    try checkBands(QuotaCycleVisualMetrics.hoverTintAlpha, QuotaCycleVisualMetrics.currentTintAlpha)
                }
                if moon {
                    var cleared = false
                    chart.baseline = lastCodeItem
                    chart.onBaseline = { cleared = $0 == nil }
                    try expect(chart.accessibilityPerformPress() && cleared && chart.baseline == nil,
                               "a paused monthly comparison must be dismissible")
                    try expect(chart.accessibilityPerformPress() && chart.baseline == nil,
                               "a paused month cannot become a new comparison baseline")
                    for used in [43.0, 0.1] {
                        var first = shortModel
                        first.closed[0].startedAt = nil
                        first.closed[0].lastObservedUsedPercent = used
                        chart.items = QuotaCyclePresentation.items(from: first)
                        let item = chart.items[0]
                        chart.setFallback(item.id)
                        section.layoutSubtreeIfNeeded()
                        let labels = descendants(section).compactMap { $0 as? NSTextField }.filter {
                            $0.stringValue == item.detailTitle || $0.stringValue == " · " + (item.remainderSummary ?? "")
                        }
                        try expect(item.detailTitle.contains("正常到期") && labels.count == 2 &&
                                   labels.allSatisfy { $0.bounds.width + 1 >= $0.intrinsicContentSize.width },
                                   "narrow first month must keep dates, expiry status and unused balance visible")
                    }
                }
            }

            let pendingItems = QuotaCyclePresentation.items(from: .previewPendingFixture)
            try expect(pendingItems.last?.detailTitle.contains("窗口变化待确认") == true,
                       "pending status must remain explicit")
            let correctionItems = QuotaCyclePresentation.items(from: .previewCorrectionFixture)
            try expect(correctionItems.count == pendingItems.count &&
                       correctionItems.last?.detailTitle.contains("用量下调待确认") == true &&
                       correctionItems.last?.accessibilityText.contains("用量下调待确认") == true &&
                       correctionItems.last?.detailValue.contains("上次确认已用 72%") == true,
                       "same-window correction was presented as a new window or confirmed too soon")
            try expect(previewItems.contains { $0.detailTitle.contains("正常到期") },
                       "natural cycle status must remain in hover details")
            try expect(previewItems.contains { $0.detailTitle.contains("窗口变化") },
                       "changed cycle status must remain in hover details")
            let gapItem = previewItems.first { $0.detailTitle.contains("观测缺口") }
            try expect(gapItem?.detailValue.contains("剩余无法判定") == true,
                       "gap must not present a determinate remaining percentage")
            func makeHistoryPanelModel(history: QuotaCycleSnapshot,
                                       quotas: [UsagePanelModel.Quota] = []) -> UsagePanelModel {
                UsagePanelModel(
                    updateItem: nil, title: "Kimi 用量", planName: nil, accountLine: nil, quotas: quotas,
                    usage: UsagePanelModel.TokenSection(title: "本机用量", accent: .codex, buckets: [], notices: []),
                    brief: UsagePanelModel.BriefSection(days: [],
                        day: UsagePanelModel.BriefComparison(label: "较昨日", text: "数据不足",
                            direction: .flat, detail: ""),
                        week: UsagePanelModel.BriefComparison(label: "较前 7 天", text: "数据不足",
                            direction: .flat, detail: ""),
                        notices: []),
                    tools: UsagePanelModel.ToolsSection(periods: [], notices: []),
                    cache: UsagePanelModel.CacheSection(periods: []),
                    history: history,
                    notices: [], version: "版本 --",
                    refreshItem: NSMenuItem(title: "刷新", action: nil, keyEquivalent: ""))
            }

            // MARK: 三窗口匀速参考（真实 AppKit 几何 / tooltip / VoiceOver / 330/300 / 深浅外观）
            let paceGeometryNow = Date(timeIntervalSince1970: 1_800_000_000)
            func paceQuota(_ title: String, remaining: Double, reset: Date?, duration: TimeInterval,
                           error: String? = nil, stale: Bool = false) -> UsagePanelModel.Quota {
                let pace = QuotaPace.make(remainingRatio: remaining, reset: reset, now: paceGeometryNow,
                                          duration: duration, error: error, stale: stale)
                return UsagePanelModel.Quota(title: title,
                    resetText: reset.map { Fmt.resetDateTime($0) } ?? "时间未知",
                    remainingRatio: remaining, pace: pace, windowDuration: duration,
                    resetPresentation: QuotaOverview.resetPresentation(reset, now: paceGeometryNow,
                                                                       fresh: !stale && error == nil),
                    notices: error.map { [UsagePanelModel.Notice(text: $0, level: .error)] } ?? [])
            }
            let paceRelations = [
                paceQuota("5 小时", remaining: 0.75, reset: paceGeometryNow.addingTimeInterval(4_500),
                          duration: QuotaPace.fiveHourDuration),
                paceQuota("7 天", remaining: 0.5, reset: paceGeometryNow.addingTimeInterval(302_400),
                          duration: QuotaPace.sevenDayDuration),
                paceQuota("月度", remaining: 0.25, reset: paceGeometryNow.addingTimeInterval(1_944_000),
                          duration: QuotaPace.monthDuration)
            ]
            let paceDegraded = [
                paceQuota("5 小时", remaining: 0.75, reset: nil, duration: QuotaPace.fiveHourDuration),
                paceQuota("7 天", remaining: 0.5, reset: paceGeometryNow.addingTimeInterval(302_400),
                          duration: QuotaPace.sevenDayDuration, stale: true),
                paceQuota("月度", remaining: 0.25, reset: paceGeometryNow.addingTimeInterval(1_944_000),
                          duration: QuotaPace.monthDuration, error: "offline")
            ]
            let paceEndpoints = [
                paceQuota("5 小时", remaining: 1, reset: paceGeometryNow.addingTimeInterval(0.1),
                          duration: QuotaPace.fiveHourDuration),
                paceQuota("7 天", remaining: 0, reset: paceGeometryNow.addingTimeInterval(604_800),
                          duration: QuotaPace.sevenDayDuration),
                paceQuota("月度", remaining: 0.003, reset: paceGeometryNow.addingTimeInterval(1_296_000),
                          duration: QuotaPace.monthDuration)
            ]
            try expect(paceRelations[0].paceDetail?.contains("比参考多 50.0 个百分点") == true
                       && paceRelations[1].paceDetail?.hasSuffix("持平") == true
                       && paceRelations[2].paceDetail?.contains("比参考少 50.0 个百分点") == true,
                       "three-window above/equal/below fixture details changed")
            try expect(paceDegraded.allSatisfy { $0.pace == nil }, "degraded fixture unexpectedly drew a marker")
            try expect(paceEndpoints[0].pace?.referenceRatio == 0
                       && paceEndpoints[1].pace?.referenceRatio == 1
                       && paceEndpoints[2].paceDetail?.contains("剩余 <1%") == true,
                       "endpoint/<1% fixture did not preserve its intended values")

            let paceController = UsagePanelController()
            paceController.previewReduceTransparencyOverride = false
            for (fixtureName, quotas) in [("relations", paceRelations), ("degraded", paceDegraded),
                                           ("endpoints", paceEndpoints)] {
                for width in [CGFloat(330), CGFloat(300)] {
                    paceController.update(model: makeHistoryPanelModel(history: .inactive, quotas: quotas))
                    let rows = paceController.rebuildContentForTest(width: width)
                    guard let card = rows.compactMap({ $0 as? QuotaSectionView }).first else {
                        throw Failure(description: "quota pace card missing at \(width)pt")
                    }
                    let fields = descendants(card).compactMap { $0 as? NSTextField }
                    let legend = fields.first { $0.identifier?.rawValue == "QuotaHeader.paceLegend" }
                    let hasLegend = legend != nil
                    try expect(hasLegend == quotas.contains(where: { $0.pace != nil }),
                               "pace legend visibility wrong for \(fixtureName) at \(width)pt")
                    try expect(!fields.contains(where: { $0.stringValue == "重置时间" })
                               && (legend == nil || legend?.toolTip == "参考线表示按剩余时间匀速使用时的剩余额度"),
                               "obsolete reset column header or missing pace legend tooltip")
                    let protectedTexts = Set(quotas.flatMap {
                        [$0.title.replacingOccurrences(of: "窗口", with: ""), Fmt.quotaPct($0.remainingRatio), $0.resetDisplayText]
                    })
                    for field in fields where field.identifier?.rawValue == "QuotaHeader.paceLegend"
                        || protectedTexts.contains(field.stringValue) {
                        try expect(field.frame.width + 0.5 >= field.intrinsicContentSize.width,
                                   "quota text truncated for \(fixtureName) at \(width)pt: \(field.stringValue)")
                        if let quota = quotas.first(where: { $0.resetDisplayText == field.stringValue }) {
                            let expected = quota.comparison == nil ? quota.resetOriginalText : quota.allowanceHelp
                            try expect(field.toolTip == expected, "reset original-time/help tooltip missing")
                        }
                    }
                    let progressViews = descendants(card).compactMap { $0 as? QuotaProgressView }
                    try expect(progressViews.count == 3,
                               "quota pace must keep three two-line rows at \(width)pt")
                    card.layoutSubtreeIfNeeded()
                    for (index, progress) in progressViews.enumerated() {
                        let quota = quotas[index]
                        progress.layoutSubtreeIfNeeded()
                        let frame = progress.convert(progress.bounds, to: card)
                        try expect(abs(frame.minX - PanelCardView.contentInset) < 0.5
                                   && abs(frame.width - (card.bounds.width - 2 * PanelCardView.contentInset)) < 0.5
                                   && abs(progress.bounds.height - QuotaProgressView.canvasHeight) < 0.01
                                   && abs(progress.trackFrameForTest.height - QuotaProgressView.trackHeight) < 0.01
                                   && abs(progress.trackFrameForTest.midY - progress.bounds.midY) < 0.01,
                                   "progress must be full-width with an 8pt track centered in 18pt: \(frame)")
                        let expectedFill = progress.trackFrameForTest.width * CGFloat(quota.remainingRatio ?? 0)
                        try expect(abs(progress.fillFrameForTest.width - expectedFill) < 0.01,
                                   "fill must use the raw remaining ratio for \(fixtureName)")
                        try expect(progress.hitTest(NSPoint(x: progress.bounds.midX,
                                                            y: progress.bounds.midY)) == nil,
                                   "decorative progress view intercepted mouse hit testing")
                        if let pace = quota.pace {
                            guard let marker = progress.markerFrameForTest else {
                                throw Failure(description: "pace marker missing for \(fixtureName) row \(index)")
                            }
                            try expect(abs(marker.width - QuotaProgressView.markerWidth) < 0.01
                                       && abs(marker.height - QuotaProgressView.markerHeight) < 0.01
                                       && marker.minX >= -0.01 && marker.maxX <= progress.bounds.width + 0.01,
                                       "marker clipped at \(fixtureName) row \(index), \(width)pt: \(marker)")
                            let expectedX = (progress.bounds.width - marker.width) * CGFloat(pace.referenceRatio)
                            try expect(abs(marker.minX - expectedX) < 0.01,
                                       "marker position mismatch at \(fixtureName) row \(index)")
                            let expectedHelp = quota.comparison == nil ? quota.paceDetail : quota.allowanceHelp
                            let spoken = progress.accessibilityValue() as? String
                            try expect(abs(progress.markerBorderWidthForTest - 1) < 0.01
                                       && progress.toolTip == expectedHelp
                                       && spoken?.contains(quota.paceDetail ?? "") == true
                                       && (quota.comparison == nil
                                           || (spoken?.contains(quota.comparison?.detail ?? "") == true
                                               && spoken?.contains("匀速估算") == true)),
                                       "marker border, tooltip or VoiceOver missing")
                        } else {
                            try expect(progress.markerFrameForTest == nil,
                                       "invalid/degraded row must not draw a marker")
                        }
                    }
                    // 强制两种外观解析动态色，验证 label 实芯与 windowBackground 1pt 边框的对比。
                    for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
                        guard let appearance = NSAppearance(named: appearanceName),
                              let progress = progressViews.first(where: { $0.markerFrameForTest != nil }) else { continue }
                        progress.appearance = appearance
                        progress.updateLayer()
                        let colors = progress.markerColorsForTest
                        guard let borderCG = colors.border, let backgroundCG = colors.background,
                              let border = NSColor(cgColor: borderCG)?.usingColorSpace(.sRGB),
                              let background = NSColor(cgColor: backgroundCG)?.usingColorSpace(.sRGB) else {
                            throw Failure(description: "pace marker colors did not resolve")
                        }
                        func brightness(_ color: NSColor) -> CGFloat {
                            (color.redComponent + color.greenComponent + color.blueComponent) / 3
                        }
                        try expect(abs(brightness(border) - brightness(background)) > 0.5,
                                   "pace marker lacks contrast for \(appearanceName.rawValue)")
                        if appearanceName == .aqua {
                            try expect(brightness(background) < 0.5 && brightness(border) > 0.5,
                                       "light appearance marker core/border colors are reversed")
                        } else {
                            try expect(brightness(background) > 0.5 && brightness(border) < 0.5,
                                       "dark appearance marker core/border colors are reversed")
                        }
                    }
                }
            }

            let historyController = UsagePanelController()
            historyController.previewReduceTransparencyOverride = false
            /// 各行 → 卡片标题（剩余额度 / 本机用量 / 每日趋势 · 本机 / 月度额度回顾 / 工具明细 / 缓存命中）
            func cardTitles(_ rows: [NSView]) -> [String] {
                rows.map { row in
                    descendants(row).compactMap { ($0 as? NSTextField)?.stringValue }
                        .first { ["剩余额度", "本机用量", "每日趋势 · 本机", "月度额度回顾", "工具明细", "缓存命中"].contains($0) }
                }.compactMap { $0 }
            }
            func historyCard(in rows: [NSView]) throws -> NSView {
                guard let card = rows.first(where: { row in
                    descendants(row).contains { ($0 as? NSTextField)?.stringValue == "月度额度回顾" }
                }) else { throw Failure(description: "quota history card missing") }
                return card
            }
            historyController.update(model: makeHistoryPanelModel(history: .previewFixture))
            var fullHeight: CGFloat = 0
            var fullSlotWidth: CGFloat = 0
            for width in [CGFloat(330), CGFloat(300)] {
                let rows = historyController.rebuildContentForTest(width: width)
                let order = cardTitles(rows)
                try expect(order == ["剩余额度", "本机用量", "每日趋势 · 本机", "月度额度回顾", "工具明细", "缓存命中"],
                           "card order wrong at \(width)pt: \(order)")
                let card = try historyCard(in: rows)
                try expect(abs(card.frame.width - (width - 32)) < 0.5,
                           "history card width \(card.frame.width) != \(width - 32)")
                guard let canvas = descendants(card).compactMap({ $0 as? QuotaCycleChartCanvas }).first else {
                    throw Failure(description: "quota chart canvas missing at \(width)pt")
                }
                let groups = canvas.groupFramesForTest
                try expect(groups.count == 6,
                           "13-cycle fixture must render exactly 6 groups per page at \(width)pt, got \(groups.count)")
                for (index, group) in groups.enumerated() {
                    try expect(group.slot.minX >= -0.5 && group.slot.maxX <= canvas.bounds.width + 0.5
                               && group.track.maxY <= canvas.bounds.height + 0.5,
                               "group \(index) out of bounds at \(width)pt: \(group.slot)")
                    try expect(abs(group.track.width - KimiPanelVisuals.slotWidth) < 0.01,
                               "slot must stay 12pt at every panel width: \(group.track)")
                    try expect(abs(group.track.height - QuotaCycleVisualMetrics.barAreaHeight) < 0.01,
                               "track must represent the full 66pt 100% range at \(width)pt")
                    try expect(abs(group.track.midX - group.slot.midX) < 0.01,
                               "single slot must be centered in its hit column at \(width)pt")
                    // 填充按该轮自身上限归一化：高度比例 = 观测已用比例；0% 无填充（不伪造面积）
                    let item = canvas.items[index]
                    if let fill = group.fill {
                        try expect(fill.width == group.track.width
                                   && abs(fill.maxY - group.track.maxY) < 0.0001,
                                   "fill must share the slot baseline and width at \(width)pt")
                        try expect(fill.minY >= group.track.minY - 0.0001
                                   && fill.height <= group.track.height + 0.0001,
                                   "fill must stay inside its track at \(width)pt")
                        try expect(abs(fill.height / group.track.height
                                       - CGFloat(item.usedPercent / 100)) < 0.002,
                                   "fill fraction must match observed percent at \(width)pt")
                    } else {
                        try expect(item.usedPercent == 0,
                                   "missing fill only allowed for 0% cycles at \(width)pt")
                    }
                    if index > 0 {
                        try expect(groups[index - 1].slot.maxX <= group.slot.minX + 0.5,
                                   "group \(index) overlaps previous at \(width)pt")
                    }
                }
                try expect(abs(canvas.frame.height - QuotaCycleVisualMetrics.canvasHeight) < 1,
                           "chart row height changed at \(width)pt")
                let bottomTexts = descendants(card).compactMap { ($0 as? NSTextField)?.stringValue }
                try expect(!bottomTexts.contains { $0 == "进行中" || $0.contains("当前剩余") },
                           "bottom status/remaining strip must be absent at \(width)pt")
                let labelFrames = canvas.labelFramesForTest
                try expect(labelFrames.count == groups.count,
                           "every cycle must have its own date and percentage label")
                for label in labelFrames {
                    try expect(label.percent.minY >= label.date.maxY + 1,
                               "percentage must sit directly below its date")
                    try expect(abs(label.date.midX - label.percent.midX) < 0.01,
                               "date and percentage must share the cycle center")
                    try expect(canvas.bounds.contains(label.date)
                               && canvas.bounds.contains(label.percent),
                               "date/percentage label exceeds the canvas")
                }
                let visibleTexts = descendants(card).compactMap { ($0 as? NSTextField)?.stringValue }
                if let latest = previewItems.last {
                    try expect(!visibleTexts.contains(latest.detailValue),
                               "remaining detail text must stay in tooltip/VoiceOver only at \(width)pt")
                    // 完整详情只经画布原生延迟 tooltip：内容正确且随默认选中项联动
                    try expect((canvas.toolTip ?? "").contains(latest.detailTitle)
                               && (canvas.toolTip ?? "").contains(latest.detailValue),
                               "canvas tooltip must carry the selected cycle details at \(width)pt")
                }
                // 选中视觉：无图内浮层子视图、无整幅焦点外框（仅列级品牌蓝日期/百分比）
                try expect(canvas.subviews.isEmpty,
                           "in-canvas hover overlay must be removed at \(width)pt")
                try expect(canvas.focusRingTypeForPreview == .none,
                           "canvas must not draw a full-canvas focus ring outline at \(width)pt")
                fullHeight = card.frame.height
                if width == 330 { fullSlotWidth = groups[0].slot.width }
            }
            // 短历史（4 轮 < 6 轮）保持同一卡片高度：不伪造历史、不塌缩图区
            historyController.update(model: makeHistoryPanelModel(history: .previewShortFixture))
            let shortRows = historyController.rebuildContentForTest(width: 330)
            let shortCard = try historyCard(in: shortRows)
            try expect(abs(shortCard.frame.height - fullHeight) < 0.5,
                       "short history must keep full card height: \(shortCard.frame.height) vs \(fullHeight)")
            guard let shortCanvas = descendants(shortCard).compactMap({ $0 as? QuotaCycleChartCanvas }).first else {
                throw Failure(description: "short quota chart canvas missing")
            }
            let shortGroups = shortCanvas.groupFramesForTest
            try expect(shortGroups.count == 4, "short history must render only four actual records")
            try expect(abs(shortGroups[0].slot.width - fullSlotWidth) < 0.01,
                       "short history must keep the six-column slot width")
            try expect(abs(shortGroups[3].slot.maxX - shortCanvas.bounds.maxX) < 0.5,
                       "short history must stay right-aligned with the current cycle")
            historyController.update(model: makeHistoryPanelModel(history: .previewOneFixture))
            let oneCard = try historyCard(in: historyController.rebuildContentForTest(width: 330))
            guard let oneCanvas = descendants(oneCard).compactMap({ $0 as? QuotaCycleChartCanvas }).first else {
                throw Failure(description: "single quota chart canvas missing")
            }
            let archive = descendants(oneCard).compactMap { $0 as? NSPopUpButton }.first
            try expect(archive?.numberOfItems == 3 && archive?.item(at: 1)?.title.contains("规则调整，记录不完整") == true
                       && archive?.item(at: 2)?.title.contains("85%") == true,
                       "weekly summary or incomplete last week missing from the read-only archive")
            let oneGroups = oneCanvas.groupFramesForTest
            try expect(oneGroups.count == 1,
                       "single history must render one actual record")
            try expect(abs(oneGroups[0].slot.maxX - oneCanvas.bounds.maxX) < 0.5,
                       "single current cycle must be right-aligned")
            let onePagerButtons = descendants(oneCard).compactMap { $0 as? NSButton }
                .filter { ["更早 6 个周期", "更新 6 个周期"].contains($0.accessibilityLabel()) }
            try expect(onePagerButtons.isEmpty,
                       "single-page history must not render disabled pager buttons")
            // 状态文案：pending 详情、空态、写失败提示
            historyController.update(model: makeHistoryPanelModel(history: .previewPendingFixture))
            let pendingRows = historyController.rebuildContentForTest(width: 330)
            let pendingCard = try historyCard(in: pendingRows)
            let pendingStatus = descendants(pendingCard)
                .compactMap { ($0 as? NSTextField)?.stringValue }
                .contains { $0.contains("窗口变化待确认") }
            try expect(pendingStatus,
                       "pending status line must preserve 窗口变化待确认")
            historyController.update(model: makeHistoryPanelModel(history: .previewEmptyFixture))
            let emptyRows = historyController.rebuildContentForTest(width: 330)
            let emptyCard = try historyCard(in: emptyRows)
            try expect(!descendants(emptyCard).contains { $0 is QuotaCycleChartCanvas },
                       "empty history must not render a chart")
            let emptyTexts = descendants(emptyCard).compactMap { ($0 as? NSTextField)?.stringValue }
            try expect(emptyTexts.contains { $0.contains("从首次成功读取") },
                       "empty history must show the start-recording placeholder")
            var failedSnapshot = QuotaCycleSnapshot.previewShortFixture
            failedSnapshot.persistenceFailed = true
            historyController.update(model: makeHistoryPanelModel(history: failedSnapshot))
            let failedRows = historyController.rebuildContentForTest(width: 330)
            let failedTexts = descendants(try historyCard(in: failedRows))
                .compactMap { ($0 as? NSTextField)?.stringValue }
            try expect(failedTexts.contains { $0.contains("历史未保存") },
                       "persistence failure must surface 历史未保存")

            historyController.update(model: makeHistoryPanelModel(history: .previewLoadFailedFixture))
            let failedLoadCard = try historyCard(in: historyController.rebuildContentForTest(width: 330))
            let loadTexts = descendants(failedLoadCard).compactMap { ($0 as? NSTextField)?.stringValue }
            try expect(loadTexts.contains("历史记录读取失败") && !loadTexts.contains("读取历史…"),
                       "failed history load must not look like an ongoing read")

            // ===== 卡片布局与 ⚙ 统一面板设置（PanelCustomization.swift）=====
            // 布局模型：默认序、显隐、排序、JSON 往返、损坏回退、旧配置迁移（新卡按默认相对位置插入）。
            // 内存 backend 已在面板区段起点启用（self-test 全程不读真实用户布局）。
            try expect(KimiPanelLayout.default.order == KimiPanelCardID.allCases
                       && KimiPanelLayout.default.hidden.isEmpty,
                       "panel layout default order changed")
            var seaLayout = KimiPanelLayout.default
            seaLayout.setVisible(false, for: .tools)
            seaLayout.setExpanded(false, for: .usage)
            let savedSea = try seaLayout.encoded()
            seaLayout = .decode(savedSea)
            try expect(seaLayout.visibleOrder(moon: true) == [.quota, .brief, .usage, .history, .cache]
                && seaLayout.visibleOrder == [.quota, .usage, .brief, .history, .cache],
                "hide or fold should not change either design's initial order")
            seaLayout.move(.usage, direction: .up, moon: true)
            let manualOrder = try seaLayout.encoded()
            seaLayout = .decode(manualOrder)
            try expect(seaLayout.order(moon: true) == KimiPanelCardID.allCases && !seaLayout.isExpanded(.usage),
                "manual order matching classic should survive reload in moon")
            seaLayout.restoreDefaultArrangement()
            try expect(seaLayout.visibleOrder(moon: true) == KimiPanelLayout.moonOrder
                && seaLayout.order == KimiPanelCardID.allCases && !seaLayout.isExpanded(.usage),
                "reset should recover both defaults without clearing disclosure states")
            var customLayout = KimiPanelLayout.default
            customLayout.setVisible(false, for: .tools)
            customLayout.move(.brief, direction: .up)
            try expect(customLayout.order == [.quota, .brief, .usage, .history, .tools, .cache]
                       && customLayout.visibleOrder == [.quota, .brief, .usage, .history, .cache]
                       && customLayout.order.count == 6,
                       "panel layout hide-or-move changed: \(customLayout)")
            let customLayoutJSON = try customLayout.encoded()
            try expect(KimiPanelLayout.decode(customLayoutJSON) == customLayout,
                       "panel layout JSON round trip changed")
            var firstMoonLayout = KimiPanelLayout.decode(customLayoutJSON)
            firstMoonLayout.setExpanded(true, for: .tools)
            let afterTools = try firstMoonLayout.encoded()
            try expect(KimiPanelLayout.decode(afterTools).useMoonHistoryDefault && firstMoonLayout.isExpanded(.history),
                       "sorting and other disclosures must keep both designs' initial history state")
            firstMoonLayout.setExpanded(true, for: .history)
            let explicitlyOpened = try firstMoonLayout.encoded()
            try expect(!KimiPanelLayout.decode(explicitlyOpened).useMoonHistoryDefault,
                       "explicit history expansion should survive restart")
            try expect(KimiPanelLayout.decode(Data("bad".utf8)) == .default,
                       "invalid layout JSON did not fall back to default")
            let legacyLayoutJSON = #"{"order":["usage","quota","brief","usage","futureCard"],"hidden":["tools","futureCard"]}"#
                .data(using: .utf8)!
            let migratedLayout = KimiPanelLayout.decode(legacyLayoutJSON)
            try expect(!migratedLayout.useMoonHistoryDefault, "legacy history visibility must be preserved")
            // GLM 同款：缺失卡插在默认序中「紧随其后的第一张已知卡」之前；无后继则追加末尾
            try expect(migratedLayout.order == [.usage, .quota, .brief, .history, .tools, .cache],
                       "legacy layout migration must insert new cards by default-relative position: \(migratedLayout.order)")
            try expect(migratedLayout.hidden == [.tools],
                       "unknown hidden IDs must be dropped, known ones kept")
            var allHiddenLayout = KimiPanelLayout.default
            for id in KimiPanelCardID.allCases { allHiddenLayout.setVisible(false, for: id) }
            try expect(allHiddenLayout.visibleOrder.isEmpty
                       && allHiddenLayout.order == KimiPanelCardID.allCases,
                       "all-hidden layout must keep full order for editor restore")
            KimiPanelLayoutStore.save(customLayout)
            try expect(KimiPanelLayoutStore.load() == customLayout,
                       "panel layout store round trip failed")
            try expect(KimiPanelLayoutStore.hasValueForTest, "panel layout store did not persist value")

            // 统一 ⚙ 菜单：两个样式子菜单先于卡片设置，悬停隐私是自动展开的子项。
            _ = KimiPanelLayoutStore.beginMemoryOverride()   // 重置 backend：设置页会话从干净状态开始
            let settingsController = UsagePanelController()
            try expect(KimiPanelDesign.parse(nil) == .moon && KimiPanelDesign.parse("future") == .classic &&
                       KimiPanelDesign.parse("moon") == .moon && KimiPanelDesign.parse("classic") == .classic,
                       "面板选择的缺省值或存储值有误")
            // 旧版隐藏额度、折叠用量简析。概览始终显示日图，缺失日不能伪装成 0。
            let legacyMoon = KimiPanelLayout.decode(Data(#"{"order":["usage","quota","brief"],"hidden":["quota"],"collapsed":["brief"]}"#.utf8))
            let moonController = UsagePanelController()
            moonController.previewSuppressesPersistence = true
            moonController.previewOverridePanelLayout(legacyMoon)
            moonController.loadDesign(.parse(nil))
            var pending = makeHistoryPanelModel(history: .inactive)
            pending.brief.days = (1...30).map { day in
                UsagePanelModel.BriefDay(label: String(day), total: 0, input: 0, output: 0,
                                         covered: false, isToday: day == 30, scanComplete: false)
            }
            for scanning in [true, false] {
                pending.scanningLocalUsage = scanning
                moonController.update(model: pending)
                let summary = moonController.rebuildContentForTest(width: 300)
                let fields = summary.flatMap(descendants).compactMap { $0 as? NSTextField }
                let chart = summary.flatMap(descendants).compactMap { $0 as? DailyBarChartCanvas }.first
                try expect(summary.count == 2 && chart?.compact == true && chart?.dayList.count == 30
                           && fields.contains { $0.identifier?.rawValue == "kimi-brief-value" && $0.stringValue == "—" }
                           && fields.contains { $0.stringValue == (scanning ? "正在统计本机用量…" : "暂无可用的每日记录") }
                           && moonController.panelLayout == legacyMoon, "月相缺少趋势图、错误补零或覆盖旧布局")
            }
            settingsController.previewReduceTransparencyOverride = false
            settingsController.previewSuppressesPersistence = true
            let panelMenu = settingsController.makePanelSettingsMenu()
            try expect(panelMenu.items.first(where: { $0.title.hasPrefix("面板样式") })?.submenu?.items.map(\.title)
                       == ["经典", "月相 · 探索版"], "面板样式菜单缺少可选样式")
            try expect(panelMenu.items.map(\.title) == ["外观与布局", "面板样式\t经典", "背景样式\t纯色", "卡片显示与排序…", "",
                                                        "通用设置", "悬停自动展开", "悬停时隐藏账号信息", "开机自启", "GitHub 仓库", "", "退出 KimiUsage"],
                       "panel settings menu structure changed: \(panelMenu.items.map(\.title))")
            try expect(!panelMenu.items[0].isEnabled && panelMenu.items[0].action == nil
                       && !panelMenu.items[5].isEnabled && panelMenu.items[5].action == nil,
                       "group headers must be disabled with no action")
            try expect(panelMenu.items[3].target != nil && panelMenu.items[3].action != nil
                       && panelMenu.items[3].isEnabled,
                       "card settings entry missing target/action or wrongly disabled")
            try expect(panelMenu.items[2].submenu?.items.count == PanelBackgroundStyle.allCases.count,
                       "background submenu lost styles")
            let columns = panelMenu.items[1...2].compactMap { item -> NSTextTab? in
                guard let text = item.attributedTitle, item.view == nil,
                      let style = text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
                      let tab = style.tabStops.first, tab.alignment == .right else { return nil }
                return tab
            }
            try expect(columns.count == 2 && columns[0].location == columns[1].location,
                       "style menu values are not right-aligned")
            try expect(panelMenu.items[6].target != nil && panelMenu.items[6].action != nil,
                       "hover toggle missing target/action")
            try expect(panelMenu.items[6].state == .on,
                       "hover toggle must default to on (no stored value)")
            try expect(panelMenu.items[7].indentationLevel == 1 && panelMenu.items[7].isEnabled
                       && panelMenu.items[7].state == .on && !PanelHoverPrivacyPreference.hasValueForTest,
                       "hover privacy must default to on")
            panelMenu.performActionForItem(at: 7)
            try expect(settingsController.makePanelSettingsMenu().items[7].state == .off && !PanelHoverPrivacyPreference.hasValueForTest,
                       "preview privacy toggle must not persist")
            try expect(panelMenu.items[8].target != nil && panelMenu.items[8].action != nil,
                       "login toggle missing target/action")
            try expect(panelMenu.items[8].state == .off,
                       "login toggle must default to off (no provider on isolated controller)")
            let repository = panelMenu.item(withTitle: "GitHub 仓库")
            try expect(repository?.isEnabled == true && repository?.target === settingsController
                       && repository?.action == #selector(UsagePanelController.openGitHubRepository)
                       && repository?.toolTip == "https://github.com/JUNX7764/kimi-usage-menubar"
                       && panelMenu.items.dropLast().last?.isSeparatorItem == true, "repository menu")
            let quit = panelMenu.items.last
            try expect(quit?.target === settingsController
                       && quit?.action == #selector(UsagePanelController.quitFromMenu)
                       && quit?.keyEquivalent == "q"
                       && quit?.keyEquivalentModifierMask == .command,
                       "menu quit item wiring/keyEquivalent changed")

            // 原位设置页（离线可断言部分）：编辑器结构、排序按钮、进出与布局应用。
            // 复选框显隐与完成按钮的真实点击在 --visual-preview-card-settings-test（真实窗口）覆盖；
            // 无窗口环境下 NSButton 复选框的状态翻转不可靠，不在此冒充点击。
            settingsController.update(model: makeHistoryPanelModel(history: .previewEmptyFixture))
            settingsController.showCardSettings()
            try expect(settingsController.showingCardSettings, "card settings did not open")
            guard let editor = settingsController.cardSettingsEditorForTest else {
                throw Failure(description: "card settings editor missing")
            }
            try expect(editor.layout.order == KimiPanelCardID.allCases, "editor rows must cover every card")
            func editorButton(in view: NSView, _ identifier: String) -> NSButton? {
                descendants(view).first { $0.identifier?.rawValue == identifier } as? NSButton
            }
            let editorButtons = descendants(editor).compactMap { $0 as? NSButton }
            try expect(!editorButtons.contains { $0.title == "返回" }
                       && editorButtons.filter { $0.title == "完成" }.count == 1,
                       "settings should have just one finish action")
            for id in KimiPanelCardID.allCases {
                let toggle = editorButton(in: editor, "CardToggle.\(id.rawValue)")
                try expect(toggle?.title.isEmpty == true && toggle?.accessibilityLabel() == "显示\(id.title)",
                           "visibility toggle must omit duplicate text but retain its spoken label")
            }
            // 首行上移、末行下移必须禁用
            guard let quotaUp = editorButton(in: editor, "CardMoveUp.quota") else {
                throw Failure(description: "first row move-up button missing")
            }
            guard let cacheDown = editorButton(in: editor, "CardMoveDown.cache") else {
                throw Failure(description: "last row move-down button missing")
            }
            try expect(!quotaUp.isEnabled && !cacheDown.isEnabled,
                       "edge rows must disable their out-of-range move button")
            // 真实上移按钮事件（普通按钮无状态翻转，无窗口环境可靠）：月度额度回顾上移一格
            guard let historyUp = editorButton(in: editor, "CardMoveUp.history") else {
                throw Failure(description: "history move-up button missing")
            }
            historyUp.performClick(nil)
            try expect(editor.layout.order == [.quota, .usage, .history, .brief, .tools, .cache],
                       "history move-up changed order unexpectedly: \(editor.layout.order)")
            try expect(settingsController.panelLayout == editor.layout,
                       "editor change did not sync controller layout")
            try expect(!KimiPanelLayoutStore.hasValueForTest,
                       "preview-suppressed session must not persist layout")
            // 重开编辑器（重建视图）必须保留内存布局
            settingsController.finishCardSettings()
            try expect(!settingsController.showingCardSettings, "card settings did not close")
            let appliedOrder = cardTitles(settingsController.rebuildContentForTest(width: 330))
            try expect(appliedOrder == ["剩余额度", "本机用量", "月度额度回顾", "每日趋势 · 本机", "工具明细", "缓存命中"],
                       "finished layout must apply to content cards: \(appliedOrder)")
            settingsController.showCardSettings()
            guard let reopenedEditor = settingsController.cardSettingsEditorForTest else {
                throw Failure(description: "reopened card settings editor missing")
            }
            try expect(reopenedEditor !== editor, "settings editor must rebuild on reopen")
            try expect(reopenedEditor.layout == editor.layout,
                       "layout must survive settings page rebuild")
            settingsController.finishCardSettings()
            // 全隐藏空态：经预览覆盖 API 注入全隐布局（与 --visual-preview-cards-hidden 同源状态），
            // 内容卡替换为说明 + 恢复入口；恢复默认走控制器真实动作。
            var allHiddenInjection = KimiPanelLayout.default
            for id in KimiPanelCardID.allCases { allHiddenInjection.setVisible(false, for: id) }
            settingsController.previewOverridePanelLayout(allHiddenInjection)
            let hiddenRows = settingsController.rebuildContentForTest(width: 330)
            let hiddenTexts = hiddenRows.flatMap { descendants($0).compactMap { ($0 as? NSTextField)?.stringValue } }
            let hiddenButtons = hiddenRows.flatMap { descendants($0).compactMap { $0 as? NSButton } }
            try expect(hiddenTexts.contains { $0.contains("所有卡片已隐藏") },
                       "all-hidden state must explain itself")
            try expect(hiddenButtons.contains { $0.title == "恢复默认卡片布局" },
                       "all-hidden state must offer restore button")
            try expect(cardTitles(hiddenRows).isEmpty, "all-hidden state must not render content cards")
            settingsController.restoreDefaultCardLayout()
            try expect(settingsController.panelLayout == .default, "restore default changed other prefs")
            let restoredOrder = cardTitles(settingsController.rebuildContentForTest(width: 330))
            try expect(restoredOrder == ["剩余额度", "本机用量", "每日趋势 · 本机", "月度额度回顾", "工具明细", "缓存命中"],
                       "restore default must reinstall every card in default order: \(restoredOrder)")
            settingsController.finishCardSettings()

            // ===== 缓存命中卡注册（断言 14-15）=====
            // 断言 14：旧 5 卡配置经 normalized() 后 .cache 追加末尾（无后继卡 → append），
            // 其余顺序与显隐原样保留。
            let legacyFiveCards = #"{"order":["quota","usage","brief","history","tools"],"hidden":["tools"]}"#
                .data(using: .utf8)!
            let migratedFive = KimiPanelLayout.decode(legacyFiveCards)
            try expect(migratedFive.order == [.quota, .usage, .brief, .history, .tools, .cache]
                       && migratedFive.order.last == .cache && migratedFive.hidden == [.tools],
                       "legacy five-card config must append .cache via normalized(): \(migratedFive)")
            // 断言 15：设置列表 6 行完整——枚举序即默认序，「缓存命中」命名与末位默认可见。
            try expect(KimiPanelCardID.allCases == [.quota, .usage, .brief, .history, .tools, .cache]
                       && KimiPanelCardID.cache.title == "缓存命中"
                       && KimiPanelLayout.default.visibleOrder == KimiPanelCardID.allCases
                       && editor.layout.order.count == 6,
                       "card settings must list all six cards with 缓存命中 last")
            // 补充（缓存卡 v2 行装配）：整体置顶、来源行 input 降序与 ToolID tie 序、嵌套模型行
            // 跨源归属、零用量源隐藏、input ≤ 0 不进任何行、— 规则；「整体」= 保留源合并（数学与 v1 一致）。
            let cardNow = Date(timeIntervalSince1970: 1_800_000_000)
            // v1 parity fixture（单源 Work 承载原数字，zero-model 带缓存证据验证 input≤0 连分子一并过滤）：
            // 整体 60%→45%，K3.1 Pro 90%→60%，kimi-for-coding 恒「—」。
            var cardWorkDays: TokenAggregator.ModelDays = [:]
            cardWorkDays[TokenAggregator.dayKey(0, from: cardNow)] =
                ["k3.1-pro": [1_000, 0], "kimi-for-coding": [500, 0], "zero-model": [0, 0]]
            cardWorkDays[TokenAggregator.dayKey(-2, from: cardNow)] = ["k3.1-pro": [500, 0]]
            var cardWorkCache: TokenAggregator.CacheDays = [:]
            cardWorkCache[TokenAggregator.dayKey(0, from: cardNow)] = ["k3.1-pro": [900, 50], "zero-model": [30, 5]]
            let cardWork = TokenAggregator.CacheSnapshot.SourcePair(
                id: .work, modelDays: cardWorkDays, cacheDays: cardWorkCache)
            let cardSection = UsagePanelModel.CacheSection.building(sources: [cardWork], now: cardNow)
            try expect(cardSection.periods.count == 3, "cache section must precompute three periods")
            try expect(cardSection.periods[0].overall?.name == "整体"
                       && cardSection.periods[0].overall?.hitText == "60% 命中"
                       && cardSection.periods[0].overall?.inputText == "输入\(Fmt.tokens(1_500))",
                       "cache card today overall drifted: \(String(describing: cardSection.periods[0].overall))")
            try expect(cardSection.periods[0].sources.map(\.id) == ["work"]
                       && cardSection.periods[0].sources.map(\.name) == ["Kimi Work"]
                       && cardSection.periods[0].sources[0].hitText == "60% 命中"
                       && cardSection.periods[0].sources[0].models.map(\.name) == ["K3.1 Pro", "Kimi for Coding"]
                       && cardSection.periods[0].sources[0].models.map(\.hitText) == ["90% 命中", "— 命中"]
                       && cardSection.periods[0].sources[0].models.map(\.inputText) == ["输入\(Fmt.tokens(1_000))", "输入\(Fmt.tokens(500))"],
                       "cache card today source/model rows drifted (input≤0 must not enter any row): \(cardSection.periods[0].sources)")
            try expect(cardSection.periods[1].overall?.hitText == "45% 命中"
                       && cardSection.periods[1].sources.map(\.hitText) == ["45% 命中"]
                       && cardSection.periods[1].sources[0].models.map(\.hitText) == ["60% 命中", "— 命中"]
                       && cardSection.periods[2].overall?.hitText == cardSection.periods[1].overall?.hitText,
                       "cache card week/month rows drifted")
            // 断言 4（零用量源隐藏 + input≤0 不进任何行）：仅剩 input≤0 模型的来源整行缺席
            //（模型取 k3-256k，避免与 work 的正用量模型跨源合并后转正），其缓存证据也不进
            // 整体分子；work 内 input=0 的 zero-model 连同缓存证据不进任何行；其余来源与整体不受影响。
            var zeroInputDays: TokenAggregator.ModelDays = [:]
            zeroInputDays[TokenAggregator.dayKey(0, from: cardNow)] = ["k3-256k": [-5, 0]]
            var zeroInputCache: TokenAggregator.CacheDays = [:]
            zeroInputCache[TokenAggregator.dayKey(0, from: cardNow)] = ["k3-256k": [10, 2]]
            let zeroSource = TokenAggregator.CacheSnapshot.SourcePair(
                id: .hermes, modelDays: zeroInputDays, cacheDays: zeroInputCache)
            let zeroSection = UsagePanelModel.CacheSection.building(sources: [cardWork, zeroSource], now: cardNow)
            try expect(zeroSection.periods[0].sources.map(\.id) == ["work"]
                       && zeroSection.periods[0].overall?.inputText == cardSection.periods[0].overall?.inputText
                       && zeroSection.periods[0].overall?.hitText == cardSection.periods[0].overall?.hitText,
                       "zero-usage source must hide and non-positive input must not enter any row: \(zeroSection.periods[0].sources)")
            // 断言 1/5（多源不同率 + 嵌套模型行跨源归属）：来源行各自命中精确，
            // 同模型跨源嵌套行互不串数字；input 并列时 tie 按 ToolID 固定序。
            var rateWorkDays: TokenAggregator.ModelDays = [:]
            rateWorkDays[TokenAggregator.dayKey(0, from: cardNow)] = ["k3.1-pro": [1_000, 0]]
            var rateWorkCache: TokenAggregator.CacheDays = [:]
            rateWorkCache[TokenAggregator.dayKey(0, from: cardNow)] = ["k3.1-pro": [900, 50]]
            var rateCLIDays: TokenAggregator.ModelDays = [:]
            rateCLIDays[TokenAggregator.dayKey(0, from: cardNow)] = ["k3.1-pro": [2_000, 0]]
            var rateCLICache: TokenAggregator.CacheDays = [:]
            rateCLICache[TokenAggregator.dayKey(0, from: cardNow)] = ["k3.1-pro": [600, 0]]
            var ratePromaDays: TokenAggregator.ModelDays = [:]
            ratePromaDays[TokenAggregator.dayKey(0, from: cardNow)] = ["k3.1-pro": [1_000, 0]]
            var ratePromaCache: TokenAggregator.CacheDays = [:]
            ratePromaCache[TokenAggregator.dayKey(0, from: cardNow)] = ["k3.1-pro": [500, 0]]
            let rateSection = UsagePanelModel.CacheSection.building(sources: [
                .init(id: .work, modelDays: rateWorkDays, cacheDays: rateWorkCache),
                .init(id: .cli, modelDays: rateCLIDays, cacheDays: rateCLICache),
                .init(id: .proma, modelDays: ratePromaDays, cacheDays: ratePromaCache)], now: cardNow)
            try expect(rateSection.periods[0].overall?.hitText == "50% 命中"
                       && rateSection.periods[0].overall?.inputText == "输入\(Fmt.tokens(4_000))",
                       "cache card overall must merge retained sources: \(String(describing: rateSection.periods[0].overall))")
            try expect(rateSection.periods[0].sources.map(\.name) == ["Kimi CLI", "Kimi Work", "Proma"]
                       && rateSection.periods[0].sources.map(\.hitText) == ["30% 命中", "90% 命中", "50% 命中"]
                       && rateSection.periods[0].sources.map(\.inputText) == ["输入\(Fmt.tokens(2_000))", "输入\(Fmt.tokens(1_000))", "输入\(Fmt.tokens(1_000))"],
                       "cache source rows must sort by window input desc with ToolID tie order: \(rateSection.periods[0].sources.map { "\($0.name)|\($0.hitText)|\($0.inputText)" })")
            let nestedBySource = rateSection.periods[0].sources.map { $0.models.map { "\($0.name)|\($0.hitText)|\($0.inputText)" } }
            try expect(nestedBySource == [["K3.1 Pro|30% 命中|输入2.00K"],
                                          ["K3.1 Pro|90% 命中|输入1.00K"],
                                          ["K3.1 Pro|50% 命中|输入1.00K"]],
                       "nested model rows must show per-source numbers: \(nestedBySource)")
            // 断言 2（root 分区）：cli/proma/claude 共用 st.cli，按 apiSessionsRoots 分区与
            // fileToolStats 同款前缀规则，cacheDays 与 modelDays 同区拆、不跨源泄漏；
            // 三分区合并 == 全量合并（整体数学不变的直接证据）。
            let partitionDay = TokenAggregator.dayKey(0, from: cardNow)
            func pairState(_ model: [Double], _ cache: [Double]) -> TokenAggregator.FileScanState {
                var st = TokenAggregator.FileScanState()
                st.modelDays = [partitionDay: ["k3.1-pro": model]]
                st.cacheDays = [partitionDay: ["k3.1-pro": cache]]
                return st
            }
            var partitionFiles: [String: TokenAggregator.FileScanState] = [:]
            partitionFiles[TokenAggregator.realPath(TokenAggregator.apiSessionsRoots[0]) + "/cli.jsonl"] = pairState([100, 0], [90, 5])
            partitionFiles[TokenAggregator.realPath(TokenAggregator.apiSessionsRoots[1]) + "/proma-a.jsonl"] = pairState([200, 0], [80, 3])
            partitionFiles[TokenAggregator.realPath(TokenAggregator.apiSessionsRoots[2]) + "/proma-b.jsonl"] = pairState([300, 0], [70, 2])
            partitionFiles[TokenAggregator.realPath(TokenAggregator.apiSessionsRoots[3]) + "/claude.jsonl"] = pairState([400, 0], [10, 1])
            func partition(_ roots: [String]) -> (TokenAggregator.ModelDays, TokenAggregator.CacheDays) {
                (TokenAggregator.toolModelDays(partitionFiles, under: roots),
                 TokenAggregator.toolCacheDays(partitionFiles, under: roots))
            }
            let cliPartition = partition([TokenAggregator.apiSessionsRoots[0]])
            let promaPartition = partition(Array(TokenAggregator.apiSessionsRoots[1...2]))
            let claudePartition = partition([TokenAggregator.apiSessionsRoots[3]])
            try expect(cliPartition.0[partitionDay]?["k3.1-pro"] == [100, 0]
                       && cliPartition.1[partitionDay]?["k3.1-pro"] == [90, 5]
                       && promaPartition.0[partitionDay]?["k3.1-pro"] == [500, 0]
                       && promaPartition.1[partitionDay]?["k3.1-pro"] == [150, 5]
                       && claudePartition.0[partitionDay]?["k3.1-pro"] == [400, 0]
                       && claudePartition.1[partitionDay]?["k3.1-pro"] == [10, 1],
                       "cli/proma/claude root partition must keep numerator and denominator in the same partition")
            let partitionModelMerge = TokenAggregator.mergeSourceModelDays(
                TokenAggregator.mergeSourceModelDays(cliPartition.0, promaPartition.0), claudePartition.0)
            let partitionCacheMerge = TokenAggregator.mergeSourceCacheDays(
                TokenAggregator.mergeSourceCacheDays(cliPartition.1, promaPartition.1), claudePartition.1)
            try expect(partitionModelMerge == TokenAggregator.modelDays(from: partitionFiles)
                       && partitionCacheMerge == TokenAggregator.cacheDays(from: partitionFiles),
                       "per-source partition merge must equal the whole-state merge (overall math unchanged)")
            let emptySection = UsagePanelModel.CacheSection.building(sources: [], now: cardNow)
            try expect(emptySection.periods.allSatisfy { $0.overall == nil && $0.sources.isEmpty },
                       "empty cache fixture must yield the 本周期暂无用量 empty state")

            let absent = Fetcher.parseCodeUsagePayload([:])
            try expect(absent.fiveHourUsed == nil && absent.fiveHourError != nil, "missing 5H was not rejected")
            try expect(absent.sevenDayUsed == nil && absent.sevenDayError == nil && absent.monthError != nil, "absent quota created a weekly window")

            let partial = Fetcher.parseCodeUsagePayload([
                "usage": ["limit": "100", "remaining": "25"],
                "limits": [["window": ["duration": 300, "timeUnit": "TIME_UNIT_MINUTE"],
                            "detail": ["limit": "100", "used": "NaN", "remaining": "80"]]]
            ])
            try expect(partial.sevenDayUsed == nil, "unlabelled legacy quota became a weekly window")
            try expect(partial.fiveHourUsed == nil && partial.fiveHourError != nil,
                       "invalid 5H fields were treated as zero or accepted")

            let partialReverse = Fetcher.parseCodeUsagePayload([
                "usage": ["limit": "NaN", "remaining": "0"],
                "limits": [["window": ["duration": 5, "timeUnit": "TIME_UNIT_HOUR"],
                            "detail": ["limit": "100", "used": "0"]]]
            ])
            try expect(partialReverse.fiveHourUsed == 0, "valid zero-use 5H value rejected")
            try expect(partialReverse.sevenDayUsed == nil && partialReverse.sevenDayError == nil,
                       "invalid 7D fields were treated as zero")

            // 新格式（2026-11 服务端迁移）：usages 字典 + used_ratio（数字或数字字符串）+ 可选 reset_time
            let newFull = Fetcher.parseCodeUsagePayload([
                "usages": [
                    "limit_5h": ["used_ratio": 0.25, "reset_time": "2026-11-19T21:15:00Z"],
                    "limit_7d": ["used_ratio": "0.75", "reset_time": "2026-11-26T16:00:00Z"],
                    "limit_month_total": ["used_ratio": "0.4", "reset_time": "2026-12-01T00:00:00Z"]
                ],
                "boosterWallet": ["credits": 100]
            ])
            try expect(newFull.fiveHourUsed == 0.25 && newFull.sevenDayUsed == 0.75,
                       "new-schema numeric/string used_ratio lost")
            try expect(newFull.fiveHourError == nil && newFull.sevenDayError == nil,
                       "new-schema full payload reported errors")
            try expect(newFull.fiveHourReset == ISO.parse("2026-11-19T21:15:00Z")
                       && newFull.sevenDayReset == ISO.parse("2026-11-26T16:00:00Z"),
                       "new-schema reset_time lost")
            try expect(newFull.monthUsed == 0.4
                       && newFull.monthReset == ISO.parse("2026-12-01T00:00:00Z"),
                       "new-schema month_total fallback lost")

            // 迁移期实测形态：只有 5h/7d 且 used_ratio 为 0、无 reset_time、无 month 键——任意键缺省必须健壮
            let newMigrated = Fetcher.parseCodeUsagePayload([
                "usages": ["limit_5h": ["used_ratio": 0], "limit_7d": ["used_ratio": 0]]
            ])
            try expect(newMigrated.fiveHourUsed == 0 && newMigrated.sevenDayUsed == 0,
                       "new-schema zero ratios rejected")
            try expect(newMigrated.fiveHourReset == nil && newMigrated.sevenDayReset == nil,
                       "absent new-schema reset_time fabricated")
            try expect(newMigrated.fiveHourError == nil && newMigrated.sevenDayError == nil,
                       "new-schema migration payload reported errors")
            try expect(newMigrated.monthUsed == nil && !newMigrated.hasCompleteQuota,
                       "absent month_total fabricated a fallback")
            let newBadMonth = Fetcher.parseCodeUsagePayload([
                "usages": ["limit_5h": ["used_ratio": 0], "limit_7d": ["used_ratio": 0],
                           "limit_month_total": ["used_ratio": 2]]
            ])
            try expect(newBadMonth.monthUsed == nil && newBadMonth.monthError != nil,
                       "out-of-range month_total fallback accepted")

            // 键缺省报缺失、值非法报无效（周窗可选，不使用无标识的旧字段），越界/NaN/非字典一律拒绝
            let newPartial = Fetcher.parseCodeUsagePayload(["usages": ["limit_5h": ["used_ratio": 0.1]]])
            try expect(newPartial.fiveHourUsed == 0.1 && newPartial.sevenDayUsed == nil
                       && newPartial.sevenDayError == nil && !newPartial.hasCompleteQuota, "missing weekly window must be optional")
            let newEmpty = Fetcher.parseCodeUsagePayload(["usages": [:]])
            try expect(newEmpty.fiveHourError != nil && newEmpty.monthError != nil,
                       "new-schema empty usages accepted")
            let newInvalid = Fetcher.parseCodeUsagePayload([
                "usages": ["limit_5h": ["used_ratio": 1.5], "limit_7d": ["used_ratio": "NaN"]]
            ])
            try expect(newInvalid.fiveHourUsed == nil && newInvalid.fiveHourError != nil,
                       "out-of-range new-schema 5H ratio accepted")
            try expect(newInvalid.sevenDayUsed == nil && newInvalid.sevenDayError == "invalid 7D used_ratio",
                       "NaN new-schema 7D ratio not reported as invalid")
            let newMalformed = Fetcher.parseCodeUsagePayload(["usages": ["limit_5h": "broken"]])
            try expect(newMalformed.fiveHourUsed == nil && newMalformed.fiveHourError != nil,
                       "non-dict new-schema 5H entry accepted")

            // 新格式优先：limit_5h 始终只走新分支；limit_7d 合法时新格式优先、不读旧 usage；无 usages 时整体走旧格式
            let bothFormats = Fetcher.parseCodeUsagePayload([
                "usage": ["limit": 100, "remaining": 50],
                "limits": [["window": ["duration": 300, "timeUnit": "TIME_UNIT_MINUTE"],
                            "detail": ["limit": 100, "remaining": 20]]],
                "usages": ["limit_5h": ["used_ratio": 0.9], "limit_7d": ["used_ratio": 0.1]]
            ])
            try expect(bothFormats.fiveHourUsed == 0.9 && bothFormats.sevenDayUsed == 0.1,
                       "new-schema branch must win when usages present")

            // 2026-12-23 线上实测形状——usages 只剩 limit_5h 与月度键、limit_7d 缺失，
            // 同响应无周期的旧 usage 只能忽略（字符串 limit/remaining + 小数秒 resetTime），且旧 limits 只含 5H。
            let personal = Fetcher.parseCodeUsagePayload([
                "usage": ["limit": "100", "remaining": "100", "resetTime": "2026-12-25T10:47:25.484869Z"],
                "limits": [["window": ["duration": 300, "timeUnit": "TIME_UNIT_MINUTE"],
                            "detail": ["limit": "100", "used": "2", "remaining": "98",
                                       "resetTime": "2026-12-23T14:47:25.484869Z"]]],
                "usages": [
                    "limit_5h": ["used_ratio": 0.0218, "reset_time": "2026-12-23T14:47:25Z"],
                    "limit_month_total": ["used_ratio": 0.0015, "reset_time": "2027-01-17T10:47:51Z"],
                    "limit_month_code": ["used_ratio": 0.0015, "reset_time": "2027-01-17T10:47:51Z"]
                ]
            ])
            try expect(personal.fiveHourUsed == 0.0218 && personal.fiveHourError == nil
                       && personal.sevenDayUsed == nil && personal.sevenDayError == nil
                       && personal.sevenDayReset == nil && personal.monthUsed == 0.0015
                       && personal.hasCompleteQuota,
                       "unlabelled 100/100 was interpreted as a weekly window")
            let observed = Date(timeIntervalSince1970: 1_798_000_000)
            try expect(QuotaObservation.accepted(requestStartedAt: observed, observedAt: observed,
                                                 usedRatio: personal.monthUsed, reset: personal.monthReset,
                                                 error: personal.monthError)?.usedPercent == 0.15,
                       "monthly observation must use the shared quota")
            let codeOnly = Fetcher.parseCodeUsagePayload(["usages": [
                "limit_5h": ["used_ratio": 0], "limit_month_code": ["used_ratio": 0.5]]])
            try expect(codeOnly.monthUsed == nil && codeOnly.monthError != nil && !codeOnly.hasCompleteQuota,
                       "Code-specific consumption must never replace the shared monthly quota")
            let brokenSevenCases: [Any] = [["used_ratio": 1.2], ["used_ratio": true], ["used_ratio": NSNull()],
                                           ["used_ratio": "abc"], "broken", NSNull()]
            for brokenSeven in brokenSevenCases {
                let invalidWithLegacy = Fetcher.parseCodeUsagePayload([
                    "usage": ["limit": "100", "remaining": "40", "resetTime": "2026-12-25T10:47:25Z"],
                    "limits": [["window": ["duration": 300, "timeUnit": "TIME_UNIT_MINUTE"],
                                "detail": ["limit": "100", "remaining": "10"]]],
                    "usages": ["limit_5h": "broken", "limit_7d": brokenSeven,
                               "limit_month_total": ["used_ratio": 0.8]]
                ])
                try expect(invalidWithLegacy.sevenDayUsed == nil && invalidWithLegacy.sevenDayReset == nil
                           && invalidWithLegacy.sevenDayError != nil && invalidWithLegacy.monthUsed == 0.8
                           && invalidWithLegacy.fiveHourUsed == nil && invalidWithLegacy.fiveHourError != nil,
                           "malformed quota was repaired from an unlabelled legacy field")
            }
            try expect(Fetcher.parseMonthUsagePayload(["balances": [
                ["feature": "FEATURE_OMNI", "amountUsedRatio": 0.5]
            ]]).monthUsed == 0.5, "valid monthly ratio rejected")
            try expect(Fetcher.parseMonthUsagePayload(["balances": [
                ["feature": "FEATURE_OMNI", "amountUsedRatio": "NaN"]
            ]]).monthUsed == nil, "invalid monthly ratio accepted")
            // 套餐名：取 subscription.goods.title；缺失/空串一律视为无套餐，不得报错
            try expect(Fetcher.parseMonthUsagePayload([
                "subscription": ["goods": ["title": "Allegretto"]],
                "balances": [["feature": "FEATURE_OMNI", "amountUsedRatio": 0.5]]
            ]).planName == "Allegretto", "valid plan title rejected")
            try expect(Fetcher.parseMonthUsagePayload([
                "balances": [["feature": "FEATURE_OMNI", "amountUsedRatio": 0.5]]
            ]).planName == nil, "missing subscription was treated as a plan")
            try expect(Fetcher.parseMonthUsagePayload([
                "subscription": ["goods": ["title": ""]],
                "balances": [["feature": "FEATURE_OMNI", "amountUsedRatio": 0.5]]
            ]).planName == nil, "empty plan title was accepted")

            // 头部账号行解析：昵称回退 shared_user_name、打码手机号原样保留、空串视为缺失
            let account = Fetcher.parseKimiAccountPayload(["name": "Junxiao", "phone": "185****5369"])
            try expect(account.name == "Junxiao" && account.phone == "185****5369",
                       "kimi account name/phone lost")
            try expect(Fetcher.parseKimiAccountPayload(["phone": "+86 100 0000 1234"]).phone == "****1234"
                       && Fetcher.parseKimiAccountPayload(["phone": "12345"]).phone == nil,
                       "unmasked phone escaped the account parser")
            let accountFallback = Fetcher.parseKimiAccountPayload(["shared_user_name": "昵称", "phone": "   "])
            try expect(accountFallback.name == "昵称" && accountFallback.phone == nil,
                       "kimi account fallback or blank-phone guard wrong")
            try expect(Fetcher.parseKimiAccountPayload([:]).name == nil
                       && Fetcher.parseKimiAccountPayload([:]).phone == nil,
                       "missing kimi account fields were fabricated")

            // Fetcher 网络层 transport 注入 + refresh 单飞 + 401 只续期重试一次（全部假 token + 临时目录）
            let fetchAuthPath = root.appendingPathComponent("fetch-config.json").path
            func fetchDocument(_ access: String, _ refresh: String) throws {
                let doc: [String: Any] = [
                    "credentials": ["kimiWeb": ["accessToken": access, "refreshToken": refresh],
                                    "kimiCode": ["apiKey": "fake-api-key"]]]
                try JSONSerialization.data(withJSONObject: doc)
                    .write(to: URL(fileURLWithPath: fetchAuthPath))
            }
            try fetchDocument("fake-access", "fake-refresh")
            let originalTransport = Fetcher.transport
            let originalConfigPath = Fetcher.configPathOverride
            defer {
                Fetcher.transport = originalTransport
                Fetcher.configPathOverride = originalConfigPath
            }
            Fetcher.configPathOverride = fetchAuthPath
            let refreshURL = URL(string: "https://www.kimi.com/api/auth/token/refresh")!
            func httpResponse(_ url: URL, _ status: Int) -> HTTPURLResponse {
                HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            }
            let rotatedBody = Data("{\"access_token\":\"rotated-access\",\"refresh_token\":\"rotated-refresh\"}".utf8)

            // Exercise the same HTTP/JSON-to-quota path used by the panel and --once, without network.
            do {
                let code = Data(#"{"limits":[null,{"window":{"timeUnit":"TIME_UNIT_HOUR","duration":5},"detail":{"limit":100,"used":25}}],"usage":{"limit":100,"remaining":40}}"#.utf8)
                let month = Data(#"{"balances":["unknown",{"feature":"FEATURE_OMNI","amountUsedRatio":"0.2"}]}"#.utf8)
                Fetcher.transport = { request, completion in
                    let url = request.url!
                    completion(url.path.hasSuffix("/usages") ? code : month, httpResponse(url, 200), nil)
                }
                var quota = UsageData()
                Fetcher.fetchCodeUsage(apiKey: "fixture") { quota.applyCodeUsage($0, at: observed) }
                Fetcher.fetchMonthUsageWithRetry(webToken: "fixture") { quota.applyMonthUsage($0, at: observed) }
                try expect(quota.hasCompleteQuota && quota.fiveHourUsed == 0.25 &&
                           quota.sevenDayUsed == nil && quota.monthUsed == 0.2 && quota.monthSource == .web,
                           "unrelated malformed quota rows lost valid windows: 5H=\(String(describing: quota.fiveHourUsed)), 7D=\(String(describing: quota.sevenDayUsed)), month=\(String(describing: quota.monthUsed))")
            }

            // 经完整 HTTP/JSON 解析与 applyCodeUsage 校验新个人双窗，不读取无周期的旧 usage
            do {
                let body = Data(#"{"usage":{"limit":"100","remaining":"75","resetTime":"2026-12-25T10:47:25.484869Z"},"limits":[{"window":{"duration":300,"timeUnit":"TIME_UNIT_MINUTE"},"detail":{"limit":"100","used":"25","remaining":"75"}}],"usages":{"limit_5h":{"used_ratio":0.25,"reset_time":"2026-12-23T14:47:25Z"},"limit_month_total":{"used_ratio":0.1,"reset_time":"2027-01-17T10:47:51Z"}}}"#.utf8)
                let month = Data(#"{"balances":[{"feature":"FEATURE_OMNI","amountUsedRatio":"0.1"}]}"#.utf8)
                Fetcher.transport = { request, completion in
                    let url = request.url!
                    completion(url.path.hasSuffix("/usages") ? body : month, httpResponse(url, 200), nil)
                }
                var quota = UsageData()
                Fetcher.fetchCodeUsage(apiKey: "fixture") { quota.applyCodeUsage($0, at: observed) }
                Fetcher.fetchMonthUsageWithRetry(webToken: "fixture") { quota.applyMonthUsage($0, at: observed) }
                try expect(quota.hasCompleteQuota && quota.fiveHourUsed == 0.25 && quota.sevenDayUsed == nil
                           && quota.monthSource == .code && quota.monthUsed == 0.1
                           && quota.monthReset == ISO.parse("2027-01-17T10:47:51Z"),
                           "personal monthly quota lost or spurious weekly window")
            }

            // A) 并发 refreshWebToken 单飞：只发一次真实（模拟）请求，所有 waiter 拿到同一 token
            var refreshRequests = 0
            var refreshReplies: [(Data?, URLResponse?, Error?) -> Void] = []
            Fetcher.transport = { request, completion in
                if request.url == refreshURL {
                    refreshRequests += 1
                    refreshReplies.append(completion)
                } else {
                    completion(nil, nil, NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
                }
            }
            let refreshGroup = DispatchGroup()
            var waiterTokens: [String?] = []
            for _ in 0..<3 {
                refreshGroup.enter()
                Fetcher.refreshWebToken { token in
                    waiterTokens.append(token)
                    refreshGroup.leave()
                }
            }
            try expect(refreshRequests == 1 && refreshReplies.count == 1,
                       "concurrent refreshWebToken started extra requests")
            refreshReplies.removeFirst()(rotatedBody, httpResponse(refreshURL, 200), nil)
            try expect(refreshGroup.wait(timeout: .now() + 5) == .success, "refresh waiters were not all fulfilled")
            try expect(waiterTokens.count == 3 && waiterTokens.allSatisfy { $0 == "rotated-access" },
                       "refresh waiters did not all receive the same token")
            var reusedRotation: String?
            Fetcher.refreshWebToken(expectedAccess: "fake-access") { reusedRotation = $0 }
            try expect(reusedRotation == "rotated-access" && refreshRequests == 1,
                       "late 401 failed to reuse completed renewal")
            let rotatedDoc = try JSONSerialization.jsonObject(
                with: Data(contentsOf: URL(fileURLWithPath: fetchAuthPath))) as! [String: Any]
            let rotatedWeb = (rotatedDoc["credentials"] as! [String: Any])["kimiWeb"] as! [String: Any]
            try expect(rotatedWeb["accessToken"] as? String == "rotated-access"
                       && rotatedWeb["refreshToken"] as? String == "rotated-refresh",
                       "refresh did not persist the rotated token pair")
            let rotatedFile = try Data(contentsOf: URL(fileURLWithPath: fetchAuthPath))

            // B) refresh 返回 200 但缺 access_token：回调 nil 且配置文件不被改写
            Fetcher.transport = { request, completion in
                completion(Data("{}".utf8), httpResponse(request.url!, 200), nil)
            }
            var missingCalled = false
            var missingToken: String? = "sentinel"
            Fetcher.refreshWebToken { token in
                missingCalled = true
                missingToken = token
            }
            try expect(missingCalled && missingToken == nil,
                       "200 without access_token produced a token or never completed")
            let afterMissing = try Data(contentsOf: URL(fileURLWithPath: fetchAuthPath))
            try expect(afterMissing == rotatedFile, "refresh without access_token modified the config")

            // C) 月度/账号 401：只续期一次、只重试一次，绝不第三次请求（不会无限循环）
            try fetchDocument("fake-web-token", "fake-refresh")
            var unexpectedRenewals = 0
            var reportedNetworkErrors: [String] = []
            Fetcher.transport = { request, completion in
                if request.url == refreshURL { unexpectedRenewals += 1 }
                completion(nil, nil, NSError(domain: "offline", code: 4010,
                    userInfo: [NSLocalizedDescriptionKey: "network 4010"]))
            }
            Fetcher.fetchMonthUsageWithRetry(webToken: "fake-web-token") {
                reportedNetworkErrors.append($0.monthError ?? "")
            }
            Fetcher.fetchKimiAccountWithRetry(webToken: "fake-web-token") { _, _, error in
                reportedNetworkErrors.append(error ?? "")
            }
            try expect(unexpectedRenewals == 0 && reportedNetworkErrors == ["network 4010", "network 4010"],
                       "a transport error containing 401 triggered token renewal")

            var monthRequests = 0
            Fetcher.transport = { request, completion in
                let url = request.url!
                if url.absoluteString.contains("GetSubscription") {
                    monthRequests += 1
                    completion(Data("{}".utf8), httpResponse(url, 401), nil)
                } else if url == refreshURL {
                    completion(rotatedBody, httpResponse(url, 200), nil)
                } else {
                    completion(nil, nil, NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
                }
            }
            var monthCompleted: UsageData?
            Fetcher.fetchMonthUsageWithRetry(webToken: "fake-web-token") { monthCompleted = $0 }
            try expect(monthCompleted != nil, "month 401 retry chain did not complete")
            try expect(monthRequests == 2, "month 401 did not retry exactly once (possible infinite loop)")
            try expect(monthCompleted?.monthError?.contains("401") == true,
                       "month retry 401 outcome was lost")
            var accountRequests = 0
            try fetchDocument("fake-web-token", "fake-refresh")
            Fetcher.transport = { request, completion in
                let url = request.url!
                if url.absoluteString.hasPrefix("https://www.kimi.com/api/user") {
                    accountRequests += 1
                    completion(nil, httpResponse(url, 401), nil)
                } else if url == refreshURL {
                    completion(rotatedBody, httpResponse(url, 200), nil)
                } else {
                    completion(nil, nil, NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
                }
            }
            var accountCompleted = false
            Fetcher.fetchKimiAccountWithRetry(webToken: "fake-web-token") { _, _, _ in accountCompleted = true }
            try expect(accountCompleted && accountRequests == 2,
                       "account 401 did not renew-and-retry exactly once")

            // An old 401 arriving after another account logs in must never renew using that account.
            try fetchDocument("scope-a-web", "scope-a-refresh")
            var delayedMonth: ((Data?, URLResponse?, Error?) -> Void)?
            var crossAccountRefreshes = 0
            Fetcher.transport = { request, completion in
                if request.url!.absoluteString.contains("GetSubscription") {
                    delayedMonth = completion
                } else if request.url == refreshURL {
                    crossAccountRefreshes += 1
                    completion(rotatedBody, httpResponse(refreshURL, 200), nil)
                }
            }
            var oldRequestFinished = false
            Fetcher.fetchMonthUsageWithRetry(webToken: "scope-a-web") { _ in oldRequestFinished = true }
            try fetchDocument("scope-b-web", "scope-b-refresh")
            let monthURL = URL(string: "https://example.test/GetSubscription")!
            delayedMonth?(Data("{}".utf8), httpResponse(monthURL, 401), nil)
            try expect(oldRequestFinished && crossAccountRefreshes == 0,
                       "old 401 renewed using the new account")

            // An in-flight refresh response must neither overwrite nor retry a newly logged-in account.
            try fetchDocument("scope-a-web", "scope-a-refresh")
            var delayedRefresh: ((Data?, URLResponse?, Error?) -> Void)?
            Fetcher.transport = { request, completion in
                if request.url == refreshURL { delayedRefresh = completion }
            }
            var staleRefreshResult: String? = "sentinel"
            Fetcher.refreshWebToken(expectedAccess: "scope-a-web") { staleRefreshResult = $0 }
            try fetchDocument("scope-b-web", "scope-b-refresh")
            delayedRefresh?(rotatedBody, httpResponse(refreshURL, 200), nil)
            try expect(staleRefreshResult == nil && CredStore.webTokens(at: fetchAuthPath)?.access == "scope-b-web",
                       "stale refresh adopted or overwrote another account")

            // Scope changes clear only account data; transient unreadability and our own token rotation
            // preserve the scope and do not repeatedly schedule a new round.
            try fetchDocument("scope-a-web", "scope-a-refresh")
            var scope = AccountScope()
            let accountA = CredStore.readSnapshot(at: fetchAuthPath)!
            try expect(scope.reconcile(accountA), "initial account scope not activated")
            let generationA = scope.generation
            try expect(!scope.reconcile(nil) && scope.generation == generationA,
                       "transient config read failure was treated as logout")
            try expect(!scope.reconcile(accountA), "same account unexpectedly changed scope")
            let ownExpected = CredStore.WebTokens(access: "scope-a-web", refresh: "scope-a-refresh")
            _ = try CredStore.mergeOwnRotation(at: fetchAuthPath, expected: ownExpected,
                                                access: "scope-a-rotated", refresh: "scope-a-rotated-refresh")
            let rotatedA = CredStore.readSnapshot(at: fetchAuthPath)!
            try expect(!scope.reconcile(rotatedA) && scope.generation == generationA && !scope.reconcile(rotatedA),
                       "own token rotation caused a scope change or refresh loop")
            try fetchDocument("scope-b-web", "scope-b-refresh")
            try expect(scope.reconcile(CredStore.readSnapshot(at: fetchAuthPath)) && scope.generation != generationA,
                       "account switch did not invalidate old generation")
            var oldUsage = UsageData()
            oldUsage.fiveHourUsed = 0.1; oldUsage.sevenDayUsed = 0.2; oldUsage.monthUsed = 0.3
            oldUsage.planName = "old-plan"; oldUsage.accountName = "old-name"; oldUsage.accountPhone = "old-phone"
            oldUsage.fiveHourError = "old-error"; oldUsage.monthSource = .code; oldUsage.monthObservedAt = Date()
            oldUsage.scanCompleted = true; oldUsage.daily = ["day": [10, 5]]
            oldUsage.clearAccountData()
            try expect(oldUsage.fiveHourUsed == nil && oldUsage.sevenDayUsed == nil && oldUsage.monthUsed == nil
                       && oldUsage.planName == nil && oldUsage.accountName == nil && oldUsage.accountPhone == nil
                       && oldUsage.fiveHourError == nil && oldUsage.monthSource == nil && oldUsage.monthObservedAt == nil
                       && oldUsage.scanCompleted && oldUsage.daily["day"] == [10, 5],
                       "scope reset leaked account values or cleared device statistics")
            try Data("{bad".utf8).write(to: URL(fileURLWithPath: fetchAuthPath))
            try expect(CredStore.readSnapshot(at: fetchAuthPath) == nil, "invalid document treated as logout")
            try Data("{\"credentials\":{\"kimiWeb\":\"invalid\"}}".utf8)
                .write(to: URL(fileURLWithPath: fetchAuthPath))
            try expect(CredStore.readSnapshot(at: fetchAuthPath) == nil,
                       "invalid credential subtree treated as logout")
            try Data("{\"credentials\":{}}".utf8).write(to: URL(fileURLWithPath: fetchAuthPath))
            let logout = CredStore.readSnapshot(at: fetchAuthPath)
            try expect(logout != nil && scope.reconcile(logout) && logout?.webToken == nil && logout?.codeApiKey == nil,
                       "confirmed logout did not change scope")
            let switchGate = RefreshGate()
            try expect(switchGate.begin(manual: false), "old round did not start")
            switchGate.reset()
            try expect(switchGate.begin(manual: false), "new scope waited for old round")
            // Production checks generation before finish; simulate a late old callback.
            if generationA == scope.generation { _ = switchGate.finish() }
            try expect(!switchGate.begin(manual: false), "old callback released new scope gate")
            try expect(!switchGate.finish(), "new scope gate failed to finish")
            try AppDelegate().verifyAccountRefresh(at: URL(fileURLWithPath: fetchAuthPath))
            Fetcher.transport = originalTransport
            Fetcher.configPathOverride = originalConfigPath

            // 失败提示只列出本轮未读到的 API 工具，不把 Work、未安装工具或可读来源算进去。
            let apiFailure = TokenAggregator.sourceError(installed: 1, enumerated: 1, hermesOK: true,
                zcodeOK: false, apiTools: [
                    .init(id: .work, modelDays: [:], installed: true, ok: false),
                    .init(id: .hermes, modelDays: [:], installed: true, ok: true),
                    .init(id: .godwit, modelDays: [:], installed: false, ok: false),
                    .init(id: .zcode, modelDays: [:], installed: true, ok: false)
                ])
            try expect(apiFailure == "ZCode 暂不可读", "API failure must identify the correct tool even with no history")
            try expect(TokenAggregator.sourceError(installed: 1, enumerated: 0, hermesOK: nil) != nil,
                       "unreadable installed root was reported as success")
            try expect(TokenAggregator.sourceError(installed: 0, enumerated: 0, hermesOK: nil) == nil,
                       "not-installed source was reported as failure")
            try expect(TokenAggregator.sourceError(installed: 2, enumerated: 1, hermesOK: nil) != nil,
                       "partially readable sources were reported as total failure")
            try expect(TokenAggregator.sourceError(installed: 0, enumerated: 0, hermesOK: false) != nil,
                       "corrupt hermes db was reported as success")
            try expect(TokenAggregator.sourceError(installed: 1, enumerated: 0, hermesOK: true) != nil,
                       "healthy hermes source did not clear the failure")
            try expect(TokenAggregator.sourceError(installed: 0, enumerated: 0, hermesOK: nil, zcodeOK: false) != nil,
                       "corrupt ZCode db was reported as success")
            try expect(TokenAggregator.sourceError(installed: 0, enumerated: 0, hermesOK: false, zcodeOK: true) != nil,
                       "partial failure was not reported")
            try expect(TokenAggregator.sourceError(installed: 0, enumerated: 0, hermesOK: nil, zcodeOK: nil) == nil,
                       "not-installed sqlite sources were reported as failure")
            // 覆盖口径（计数语义）：个别文件失败时覆盖不完全——缺键日不证零、比较数据不足；
            // 干净扫描才可证零。真实损坏文件的 scan 级证据见下方「partial-scan」用例。
            try expect(!DailyCoverage.missingDayCovered(scanCompleted: true, workError: nil, cliError: nil,
                                                      workFailedFiles: 2),
                       "partial file failure still proved missing days as real zero")
            try expect(DailyCoverage.missingDayCovered(scanCompleted: true, workError: nil, cliError: nil),
                       "clean scan did not prove missing days as real zero")
            let partialMark = Date(timeIntervalSince1970: 1_000)
            try expect(DataFreshness.updated(partialMark, succeeded: false,
                                             at: partialMark.addingTimeInterval(60)) == partialMark,
                       "real source failure must not advance the tokens success timestamp")
            // 窗口口径：含今天共 7/30 个日历日（Calendar 运算；固定 86400 秒在 DST 日界会漂移一天）
            let cutNow = Date(timeIntervalSince1970: 1_800_000_000)
            let cuts = TokenAggregator.windowCutoffs(now: cutNow)
            try expect(cuts.d7 == TokenAggregator.dayKey(-6, from: cutNow)
                       && cuts.d30 == TokenAggregator.dayKey(-29, from: cutNow),
                       "7/30 calendar-day window cutoffs drifted")
            // DST 回归：America/New_York 2026-03-09 00:30（EDT）前推 6 个日历日应为 03-03；
            // 固定 86400 秒会落到 03-02 23:30（EST）导致日界漂移一天。
            var dstCalendar = Calendar(identifier: .gregorian)
            dstCalendar.timeZone = TimeZone(identifier: "America/New_York")!
            var dstComponents = DateComponents()
            dstComponents.year = 2026; dstComponents.month = 3; dstComponents.day = 9
            dstComponents.hour = 0; dstComponents.minute = 30
            let dstNow = dstCalendar.date(from: dstComponents)!
            let dstCuts = TokenAggregator.windowCutoffs(now: dstNow, calendar: dstCalendar)
            try expect(dstCuts.d7 == "2026-03-03" && dstCuts.d30 == "2026-02-08",
                       "calendar-day window drifted across DST boundary")

            // v1.5 用量洞察：statWindows 边界与模型闭合
            var windowDays: TokenAggregator.ModelDays = [:]
            windowDays[TokenAggregator.dayKey(0, from: cutNow)] = ["k3": [10, 2]]
            windowDays[TokenAggregator.dayKey(-5, from: cutNow)] = ["k3": [1, 1]]
            windowDays[TokenAggregator.dayKey(-7, from: cutNow)] = ["k3": [5, 5]]
            windowDays[TokenAggregator.dayKey(-29, from: cutNow)] = ["k3": [7, 1]]
            windowDays[TokenAggregator.dayKey(-31, from: cutNow)] = ["k3": [100, 100]]
            let tomorrow = TokenAggregator.dayKey(1, from: cutNow)
            windowDays[tomorrow] = ["k3": [999, 1]]
            let cacheCut = TokenAggregator.cacheWindows(windowDays, now: cutNow)
            try expect(cacheCut.today["k3"] == [10, 2] && cacheCut.week["k3"] == [11, 3]
                       && cacheCut.month["k3"] == [23, 9], "future cache records leaked into usage windows")
            let nextDay = Calendar.current.date(byAdding: .day, value: 1, to: cutNow)!
            let rolled = TokenAggregator.statWindows(windowDays, now: nextDay)
            try expect(rolled.today.total == 1000 && rolled.week.total == 1014 && rolled.month.total == 1024,
                       "midnight did not roll all usage windows")
            let windowStats = TokenAggregator.statWindows(windowDays, now: cutNow)
            try expect(windowStats.today.total == 12 && windowStats.week.total == 14 && windowStats.month.total == 32,
                       "statWindows day-window boundaries drifted")
            try expect(windowStats.month.models["k3"]?.total == 32, "statWindows model sum drifted")

            // 逐工具窗口之和 = 合并总量（原始精度）
            let toolA = TokenAggregator.ToolStats(id: .work, modelDays: windowDays, installed: true, ok: true)
            let toolB = TokenAggregator.ToolStats(id: .hermes, modelDays: windowDays, installed: true, ok: true)
            var mergedDays: TokenAggregator.ModelDays = [:]
            for tool in [toolA, toolB] {
                mergedDays = TokenAggregator.mergeSourceModelDays(mergedDays, tool.modelDays)
            }
            let mergedWindows = TokenAggregator.statWindows(mergedDays, now: cutNow)
            try expect(mergedWindows.month.total == toolA.windows(now: cutNow).month.total + toolB.windows(now: cutNow).month.total,
                       "tool windows did not sum to merged total")
            let dailyFold = TokenAggregator.dailyTotals(windowDays)
            try expect(dailyFold[TokenAggregator.dayKey(0, from: cutNow)] == [10, 2], "dailyTotals fold drifted")

            // 比较条：百分比 / 持平 / 新增 / 数据不足
            var daily: [String: [Double]] = [:]
            daily[TokenAggregator.dayKey(0, from: cutNow)] = [12, 0]
            daily[TokenAggregator.dayKey(-1, from: cutNow)] = [10, 0]
            daily[TokenAggregator.dayKey(-2, from: cutNow)] = [0, 0]
            daily[TokenAggregator.dayKey(-6, from: cutNow)] = [4, 0]
            daily[TokenAggregator.dayKey(-13, from: cutNow)] = [20, 0]
            let comp = TokenAggregator.comparisons(daily: daily, staleTokensInWindow: 0, now: cutNow)
            if case .percent(let dayPct) = comp.day {
                try expect(abs(dayPct - 20) < 0.001, "较昨日 percent drifted")
            } else { try expect(false, "较昨日 should be percent") }
            if case .percent(let weekPct) = comp.week {
                try expect(abs(weekPct - 30) < 0.001, "较前7天 percent drifted")
            } else { try expect(false, "较前7天 should be percent") }
            let zeroComp = TokenAggregator.comparisons(daily: [:], staleTokensInWindow: 0, now: cutNow)
            if case .flat = zeroComp.day {} else { try expect(false, "empty coverage day should be flat") }
            if case .flat = zeroComp.week {} else { try expect(false, "empty coverage week should be flat") }
            var addedDaily: [String: [Double]] = [:]
            addedDaily[TokenAggregator.dayKey(0, from: cutNow)] = [5, 5]
            let addedComp = TokenAggregator.comparisons(daily: addedDaily, staleTokensInWindow: 0, now: cutNow)
            if case .added = addedComp.day {} else { try expect(false, "base-zero day should be added") }
            // GLM 同款持平阈值：|pct| < 0.05 归持平（防 ±0.0%）
            let flatThresholdDaily: [String: [Double]] = [
                TokenAggregator.dayKey(0, from: cutNow): [1_000_000, 0],
                TokenAggregator.dayKey(-1, from: cutNow): [1_000_001, 0]
            ]
            let flatThresholdComp = TokenAggregator.comparisons(daily: flatThresholdDaily, staleTokensInWindow: 0, now: cutNow)
            if case .flat = flatThresholdComp.day {} else { try expect(false, "|pct|<0.05 should be flat") }
            let staleComp = TokenAggregator.comparisons(daily: daily, staleTokensInWindow: 0.5, now: cutNow)
            if case .insufficient = staleComp.day {} else { try expect(false, "stale day must be insufficient") }
            if case .insufficient = staleComp.week {} else { try expect(false, "stale week must be insufficient") }

            // 首轮扫描完成前：缺键日覆盖未证实、比较一律数据不足；扫描完成后空结果才是真实零
            try expect(!DailyCoverage.missingDayCovered(scanCompleted: false, workError: nil, cliError: nil),
                       "pre-scan missing day treated as covered")
            try expect(DailyCoverage.missingDayCovered(scanCompleted: true, workError: nil, cliError: nil),
                       "post-scan missing day not treated as real zero")
            try expect(!DailyCoverage.missingDayCovered(scanCompleted: true, workError: "部分来源读取失败", cliError: nil),
                       "failed-source missing day treated as covered")
            let preScanComp = TokenAggregator.comparisons(daily: daily, staleTokensInWindow: 0, now: cutNow,
                                                          coverageProven: false, scanCompleted: false)
            let partialComp = TokenAggregator.comparisons(daily: daily, staleTokensInWindow: 0, now: cutNow,
                                                          coverageProven: false)
            try expect(preScanComp.dayDetail.contains("首次") && partialComp.dayDetail.contains("读取失败"),
                       "partial coverage mislabeled as a pending initial scan")
            if case .insufficient = preScanComp.day {} else { try expect(false, "pre-scan day comparison must be insufficient") }
            if case .insufficient = preScanComp.week {} else { try expect(false, "pre-scan week comparison must be insufficient") }

            // 陈旧贡献只在失败来源上统计，且只看 [D-13, D]
            let staleTool = TokenAggregator.ToolStats(id: .proma, modelDays: windowDays, installed: true, ok: false)
            try expect(TokenAggregator.staleTokensInWindow(tools: [staleTool], now: cutNow) == 24,
                       "stale contribution window mismatch")
            let okTool = TokenAggregator.ToolStats(id: .proma, modelDays: windowDays, installed: true, ok: true)
            try expect(TokenAggregator.staleTokensInWindow(tools: [okTool], now: cutNow) == 0,
                       "ok tool counted as stale contribution")
            // 卸载的 sqlite 来源：库消失但历史快照仍在 → 保留缓存行（不算失败、不阻断比较），空快照无行
            if let uninstalled = TokenAggregator.uninstalledCacheTool(id: .zcode, modelDays: windowDays) {
                try expect(!uninstalled.installed && uninstalled.ok
                           && uninstalled.windows(now: cutNow).month.total == 32,
                           "uninstalled sqlite source lost its cached history")
                try expect(TokenAggregator.staleTokensInWindow(tools: [uninstalled], now: cutNow) == 0,
                           "uninstalled cached history was counted as stale coverage")
            } else {
                try expect(false, "uninstalled sqlite source dropped its cached history")
            }
            try expect(TokenAggregator.uninstalledCacheTool(id: .hermes, modelDays: [:]) == nil,
                       "empty snapshot still produced an uninstalled tool row")

            // 逐工具归属：realpath 前缀匹配（临时目录模拟 CLI 根；toolModelDays 是工具明细的真实归属路径）
            let cliRoot = root.appendingPathComponent("cli-roots/cli")
            let promaRoot = root.appendingPathComponent("cli-roots/proma")
            let claudeRoot = root.appendingPathComponent("cli-roots/claude")
            let otherRoot = root.appendingPathComponent("cli-roots/other")
            for dir in [cliRoot, promaRoot, claudeRoot, otherRoot] {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            var attributionFiles: [String: TokenAggregator.FileScanState] = [:]
            for (dir, name) in [(cliRoot, "a.jsonl"), (promaRoot, "b.jsonl"),
                                (claudeRoot, "c.jsonl"), (otherRoot, "d.jsonl")] {
                try Data().write(to: dir.appendingPathComponent(name))
                var state = TokenAggregator.FileScanState()
                state.modelDays = ["2026-01-01": ["k3.1-pro": [10, 1]]]
                // 键与扫描同口径：枚举器产出的路径是 realpath 形式（/var → /private/var）
                attributionFiles[TokenAggregator.realPath(dir.appendingPathComponent(name).path)] = state
            }
            let attributionRoots = [cliRoot.path, promaRoot.path, promaRoot.path, claudeRoot.path]
            func attributionTotal(_ roots: [String]) -> [Double] {
                TokenAggregator.toolModelDays(attributionFiles, under: roots)
                    .values.flatMap { $0.values }.reduce([0, 0]) { [$0[0] + $1[0], $0[1] + $1[1]] }
            }
            try expect(attributionTotal([attributionRoots[0]]) == [10, 1], "cli attribution drifted")
            try expect(attributionTotal(Array(attributionRoots[1...2])) == [10, 1], "proma attribution drifted")
            try expect(attributionTotal([attributionRoots[3]]) == [10, 1], "claude attribution drifted")
            // otherRoot 下的文件不属于任何已知根：泄漏进任一分组都会把 [10,1] 翻成 [20,2]

            let gate = RefreshGate()
            try expect(gate.begin(manual: false), "initial refresh gate did not open")
            try expect(!gate.begin(manual: false), "overlapping timer refresh started")
            try expect(!gate.begin(manual: true) && !gate.begin(manual: true), "manual overlap started immediately")
            try expect(gate.finish(), "manual refresh was not coalesced into one follow-up")
            try expect(!gate.begin(manual: false), "gate dropped active follow-up state")
            try expect(!gate.finish() && gate.begin(manual: false), "gate was not released after follow-up")
            let now = Date(timeIntervalSince1970: 1_000)
            try expect(RefreshSchedule.shouldRunSlow(manual: false, lastAttempt: nil, now: now),
                       "initial slow refresh was not due")
            try expect(!RefreshSchedule.shouldRunSlow(manual: false, lastAttempt: now, now: now.addingTimeInterval(299)),
                       "slow refresh ran before five minutes")
            try expect(RefreshSchedule.shouldRunSlow(manual: false, lastAttempt: now, now: now.addingTimeInterval(300)),
                       "slow refresh was not due after five minutes")
            try expect(RefreshSchedule.shouldRunSlow(manual: true, lastAttempt: now, now: now),
                       "manual refresh did not force slow items")
            let successTime = Date(timeIntervalSince1970: 900)
            try expect(DataFreshness.updated(successTime, succeeded: false, at: now) == successTime,
                       "failed window advanced its last-success time")
            try expect(DataFreshness.updated(successTime, succeeded: true, at: now) == now,
                       "successful window did not advance independently")
            try expect(DataFreshness.isStale(lastSuccess: successTime, hasData: true,
                                             now: now, after: 50), "old retained value was not marked stale")

            // status.json 写盘去重策略：内容不变不重复写；心跳到期（60s）可写一次，内容变化立即写。
            // didWrite 模拟原子写成功；未确认成功的到期心跳不得吞掉下一轮补写。
            var statusPolicy = StatusWritePolicy(heartbeatInterval: 60)
            let policyT0 = Date(timeIntervalSince1970: 1_000)
            func fingerprint(_ stamp: String, error: String = "", monthly: Double = 0.4) throws -> Data {
                try StatusWritePolicy.fingerprint([
                    "lastAttemptAt": stamp, "lastSuccessAt": ["fiveHour": stamp, "month": stamp],
                    "month": ["lastSuccessAt": stamp, "remaining": monthly] as [String: Any],
                    "sevenDay": ["lastSuccessAt": stamp, "error": error]
                ])
            }
            let acceptedFingerprint = try fingerprint("t1")
            try expect((try? fingerprint("t2")) == acceptedFingerprint && (try? fingerprint("")) != acceptedFingerprint
                       && (try? fingerprint("t2", error: "offline")) != acceptedFingerprint
                       && (try? fingerprint("t2", monthly: 0.401)) != acceptedFingerprint,
                       "status heartbeat ignored a real change or rewrote a timestamp-only update")
            try expect(statusPolicy.shouldWrite(contentChanged: true, now: policyT0), "initial status write skipped")
            statusPolicy.didWrite(at: policyT0)
            let earlier = policyT0.addingTimeInterval(-3600)
            try expect(statusPolicy.shouldWrite(contentChanged: false, now: earlier)
                       && RefreshSchedule.shouldRunSlow(manual: false, lastAttempt: policyT0, now: earlier),
                       "clock rollback stalled polling or status writes")
            try expect(!statusPolicy.shouldWrite(contentChanged: false, now: policyT0.addingTimeInterval(10)),
                       "unchanged content rewrote within heartbeat interval")
            try expect(!statusPolicy.shouldWrite(contentChanged: false, now: policyT0.addingTimeInterval(59)),
                       "heartbeat wrote before its interval")
            try expect(statusPolicy.shouldWrite(contentChanged: false, now: policyT0.addingTimeInterval(61)),
                       "due heartbeat write was skipped")
            try expect(statusPolicy.shouldWrite(contentChanged: false, now: policyT0.addingTimeInterval(61.5)),
                       "failed heartbeat write advanced the dedup clock")
            statusPolicy.didWrite(at: policyT0.addingTimeInterval(61.5))
            try expect(statusPolicy.shouldWrite(contentChanged: true, now: policyT0.addingTimeInterval(62)),
                       "content change write was skipped")
            statusPolicy.didWrite(at: policyT0.addingTimeInterval(62))
            try expect(!statusPolicy.shouldWrite(contentChanged: false, now: policyT0.addingTimeInterval(90)),
                       "content change did not reset the heartbeat timer")

            let authPath = root.appendingPathComponent("config.json").path
            func document(_ access: String, _ refresh: String, _ extra: String, _ updatedAt: String) -> [String: Any] {
                ["untouched": extra,
                 "credentials": ["kimiWeb": ["accessToken": access, "refreshToken": refresh,
                                               "updatedAt": updatedAt, "other": "keep"],
                                 "kimiCode": ["apiKey": "fake-api-key"]]]
            }
            let initial = try JSONSerialization.data(withJSONObject: document("old-access", "old-refresh", "before", "before-time"))
            try initial.write(to: URL(fileURLWithPath: authPath))
            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: authPath)
            let expected = CredStore.WebTokens(access: "old-access", refresh: "old-refresh")

            // Simulate Kimi changing both tokens while our HTTP request is in flight.
            let clientUpdate = try JSONSerialization.data(withJSONObject: document("client-access", "client-refresh", "client-change", "client-time"))
            try clientUpdate.write(to: URL(fileURLWithPath: authPath), options: .atomic)
            let beforeConflict = try Data(contentsOf: URL(fileURLWithPath: authPath))
            let conflict = try CredStore.mergeWebTokens(at: authPath, expected: expected,
                                                        access: "stale-response", refresh: "stale-refresh")
            try expect(!conflict.wrote && conflict.access == "client-access", "client token rotation was overwritten")
            let afterConflict = try Data(contentsOf: URL(fileURLWithPath: authPath))
            try expect(afterConflict == beforeConflict,
                       "conflict path modified the latest client document")
            let conflictDocument = try JSONSerialization.jsonObject(with: afterConflict) as! [String: Any]
            let conflictWeb = ((conflictDocument["credentials"] as! [String: Any])["kimiWeb"] as! [String: Any])
            try expect(conflictWeb["updatedAt"] as? String == "client-time",
                       "conflict path changed the official client updatedAt")

            let latest = CredStore.WebTokens(access: "client-access", refresh: "client-refresh")
            let rotationTime = Date(timeIntervalSince1970: 1_800_000_000)
            let success = try CredStore.mergeWebTokens(at: authPath, expected: latest,
                                                       access: "rotated-access", refresh: "rotated-refresh",
                                                       now: rotationTime)
            try expect(success.wrote && success.access == "rotated-access", "credential rotation did not write")
            let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: authPath))) as! [String: Any]
            let savedCredentials = saved["credentials"] as! [String: Any]
            let savedWeb = savedCredentials["kimiWeb"] as! [String: Any]
            try expect(saved["untouched"] as? String == "client-change", "latest unrelated field was lost")
            try expect(savedWeb["other"] as? String == "keep", "unrelated Kimi web field was lost")
            try expect(savedWeb["accessToken"] as? String == "rotated-access"
                       && savedWeb["refreshToken"] as? String == "rotated-refresh", "rotated auth values not saved")
            try expect(savedWeb["updatedAt"] as? String == ISO8601DateFormatter().string(from: rotationTime),
                       "successful rotation did not update credentials.kimiWeb.updatedAt")
            let permissions = try FileManager.default.attributesOfItem(atPath: authPath)[.posixPermissions] as! NSNumber
            try expect(permissions.intValue & 0o077 == 0, "credential file gained group/other access")

            let failedTarget = root.appendingPathComponent("directory-target").path
            try FileManager.default.createDirectory(atPath: failedTarget, withIntermediateDirectories: false)
            try Data("marker".utf8).write(to: URL(fileURLWithPath: failedTarget).appendingPathComponent("marker"))
            var writeFailed = false
            do { try AtomicJSONFile.replace(Data("new".utf8), at: failedTarget) }
            catch { writeFailed = true }
            try expect(writeFailed, "atomic write failure was swallowed")

            let cachePath = root.appendingPathComponent("scan-state.json").path
            let cache = Data("{\"a\":1}".utf8)
            let initialWrite = try ScanStateFile.writeIfChanged(cache, to: cachePath)
            try expect(initialWrite, "initial cache write skipped")
            let cacheDate = try FileManager.default.attributesOfItem(atPath: cachePath)[.modificationDate] as! Date
            let secondWrite = try ScanStateFile.writeIfChanged(cache, to: cachePath)
            try expect(!secondWrite, "unchanged cache was rewritten")
            let cacheDateAfter = try FileManager.default.attributesOfItem(atPath: cachePath)[.modificationDate] as! Date
            try expect(cacheDateAfter == cacheDate, "unchanged cache modification time changed")

            // API 逐调用行回归：Kimi Code 双写只计 usage.record；Proma result 汇总整行跳过。
            func jsonLine(_ object: [String: Any]) throws -> String {
                let data = try JSONSerialization.data(withJSONObject: object)
                return String(data: data, encoding: .utf8)!
            }
            func totals(_ state: TokenAggregator.FileScanState) -> [Double] {
                state.days.values.reduce([0, 0]) { [$0[0] + $1[0], $0[1] + $1[1]] }
            }
            let eventMS = Date().timeIntervalSince1970 * 1000
            let kimiUsage: [String: Any] = ["inputOther": 10, "inputCacheRead": 20,
                                            "inputCacheCreation": 5, "output": 2]
            let usageRecord: [String: Any] = ["type": "usage.record", "time": eventMS,
                                              "model": "k3.1-pro", "usage": kimiUsage]
            let loopMirror: [String: Any] = ["type": "context.append_loop_event", "time": eventMS,
                                             "event": ["usage": kimiUsage]]
            let otherRecord: [String: Any] = ["type": "usage.record", "time": eventMS,
                                              "model": "glm-5.3", "usage": kimiUsage]
            var apiFile = TokenAggregator.FileScanState()
            try TokenAggregator.parseLines([jsonLine(usageRecord), jsonLine(loopMirror),
                                            jsonLine(otherRecord)].joined(separator: "\n"),
                                           kimiOnly: true, cutoffKey: "0000-00-00", into: &apiFile)
            try expect(totals(apiFile) == [35, 2], "Kimi Code mirror row or other model was counted")
            var workFile = TokenAggregator.FileScanState()
            try TokenAggregator.parseLines(jsonLine(loopMirror), kimiOnly: false,
                                           cutoffKey: "0000-00-00", into: &workFile)
            try expect(totals(workFile) == [35, 2], "legacy Kimi Work loop event was lost")
            var workMixed = TokenAggregator.FileScanState()
            try TokenAggregator.parseLines([jsonLine(usageRecord), jsonLine(loopMirror)].joined(separator: "\n"),
                                           kimiOnly: false, cutoffKey: "0000-00-00",
                                           preferUsageRecord: true, into: &workMixed)
            try expect(totals(workMixed) == [35, 2], "Kimi Work record + loop mirror was double-counted")
            let modelDayKey = TokenAggregator.dayString(from: Date())
            try expect(apiFile.modelDays[modelDayKey]?["k3.1-pro"] == [35, 2]
                       && workMixed.modelDays[modelDayKey]?["k3.1-pro"] == [35, 2]
                       && workFile.modelDays[modelDayKey]?["未知模型"] == [35, 2],
                       "model attribution or legacy unknown-model fallback is wrong")
            let switchedRecord = try jsonLine(["type": "usage.record", "time": eventMS + 1,
                                               "model": "k3-256k", "usage": kimiUsage])
            TokenAggregator.parseLines(switchedRecord, kimiOnly: true, cutoffKey: "0000-00-00", into: &apiFile)
            try expect(totals(apiFile) == [70, 4]
                       && apiFile.modelDays[modelDayKey]?["k3.1-pro"] == [35, 2]
                       && apiFile.modelDays[modelDayKey]?["k3-256k"] == [35, 2],
                       "model switching mixed or dropped token contributions")
            // 断言 2（CLI wire）：usage.record 的 inputCacheRead/inputCacheCreation 平行累加精确；
            // context.append_loop_event 双写沿 preferUsageRecord/kimiOnly 同一选择分支跳过，缓存不双计；
            // 非 Kimi 模型（glm-5.3）不产生缓存贡献。
            try expect(apiFile.cacheDays[modelDayKey]?["k3.1-pro"] == [20, 5]
                       && apiFile.cacheDays[modelDayKey]?["k3-256k"] == [20, 5]
                       && apiFile.cacheDays[modelDayKey]?["glm-5.3"] == nil,
                       "CLI wire cache read/creation accumulation is wrong")

            // 增量格式升级：先只有 loop，追加 record 后同轮重扫，只留一份镜像。
            let workRoot = root.appendingPathComponent("work-scan").path
            try FileManager.default.createDirectory(atPath: workRoot, withIntermediateDirectories: true)
            let workPath = workRoot + "/wire.jsonl"
            try (try jsonLine(loopMirror) + "\n").write(toFile: workPath, atomically: true, encoding: .utf8)
            var workFiles: [String: TokenAggregator.FileScanState] = [:]
            _ = TokenAggregator.scan(roots: [workRoot], kimiOnly: false, into: &workFiles)
            try expect(workFiles.values.first.map(totals) == [35, 2], "initial loop-only work scan is wrong")
            let append = try FileHandle(forWritingTo: URL(fileURLWithPath: workPath))
            append.seekToEndOfFile()
            append.write(Data((try jsonLine(usageRecord) + "\n").utf8))
            try append.close()
            _ = TokenAggregator.scan(roots: [workRoot], kimiOnly: false, into: &workFiles)
            try expect(workFiles.values.first?.preferUsageRecord == true && workFiles.values.first.map(totals) == [35, 2],
                       "work format upgrade lost or doubled contributions")
            _ = TokenAggregator.scan(roots: [workRoot], kimiOnly: false, into: &workFiles)
            try expect(workFiles.values.first.map(totals) == [35, 2], "work record-only rescan is wrong")

            // 个别文件失败（真实损坏文件）：目录里一个健康 jsonl + 一个含换行的非法 UTF-8
            // jsonl（字节可读、String 解码失败，不依赖权限位）。scan 必须 installed/enumerated
            // 成功且 failedFiles==1；该来源不置错误、成功时间照常推进，但覆盖不完全。
            let partialRoot = root.appendingPathComponent("partial-scan").path
            try FileManager.default.createDirectory(atPath: partialRoot, withIntermediateDirectories: true)
            try (try jsonLine(loopMirror) + "\n")
                .write(toFile: partialRoot + "/ok.jsonl", atomically: true, encoding: .utf8)
            var broken = Data([0xFF, 0xFE, 0x0A, 0x41])   // 非法 UTF-8 序列 + 换行
            broken.append(Data("\n".utf8))
            try broken.write(to: URL(fileURLWithPath: partialRoot + "/broken.jsonl"))
            try FileManager.default.createDirectory(atPath: partialRoot + "/folder.jsonl", withIntermediateDirectories: true)
            var partialFiles: [String: TokenAggregator.FileScanState] = [:]
            let partialScan = TokenAggregator.scan(roots: [partialRoot], kimiOnly: false, into: &partialFiles)
            try expect(partialScan.installed == 1 && partialScan.enumerated == 1
                       && partialScan.failedFiles == 1,
                       "single corrupt file was not reported exactly once as a partial failure")
            try expect(partialFiles.count == 1 && partialFiles.values.first.map(totals) == [35, 2],
                       "healthy file contribution lost next to a corrupt file")
            let partialError = TokenAggregator.sourceError(installed: partialScan.installed,
                                                          enumerated: partialScan.enumerated,
                                                          hermesOK: nil)
            try expect(partialError == nil,
                       "partial file failure surfaced as a source error")
            let warnings = UsagePanelModel.scanNotices(work: (partialError, now, false, partialScan.failedFiles),
                                                       cli: (nil, now, false, 0))
            try expect(warnings.count == 1 && warnings[0].level == .warning &&
                       warnings[0].text.contains("Kimi Work · 1 个文件") && warnings[0].text.contains("统计不完整"),
                       "partial file coverage must warn on the affected card only")
            let diagnostics = DailyCoverage.scanDiagnostics(workError: partialError, cliError: nil,
                workFailedFiles: partialScan.failedFiles, cliFailedFiles: 0)
            try expect(diagnostics.count == 1 && diagnostics[0].contains("work tokens incomplete: failedFiles=1"),
                       "CLI silently reported a partial scan as complete")
            try expect(DailyCoverage.scanDiagnostics(workError: nil, cliError: nil,
                workFailedFiles: 0, cliFailedFiles: 0).isEmpty, "healthy scan generated a CLI warning")
            try expect(!DailyCoverage.missingDayCovered(scanCompleted: true, workError: partialError,
                                                      cliError: nil, workFailedFiles: partialScan.failedFiles),
                       "partial scan proved missing days as real zero")
            let partialBefore = Date(timeIntervalSince1970: 1_000)
            try expect(DataFreshness.updated(partialBefore, succeeded: partialError == nil,
                                             at: partialBefore.addingTimeInterval(60)) != partialBefore,
                       "partial file failure must advance the tokens success timestamp")
            // 对照：同目录整来源不可读时仍置错误、不推进成功时间（提示保留）
            let deadError = TokenAggregator.sourceError(installed: 1, enumerated: 0, hermesOK: nil)
            try expect(deadError != nil && DataFreshness.updated(partialBefore, succeeded: deadError == nil,
                                                                 at: partialBefore.addingTimeInterval(60)) == partialBefore,
                       "unreadable source lost its error or advanced the success timestamp")
            // 损坏文件持续失败但不再重复膨胀计数（offset 未推进，每轮只计一次）
            let rescan = TokenAggregator.scan(roots: [partialRoot], kimiOnly: false, into: &partialFiles)
            try expect(rescan.failedFiles == 1, "corrupt file failure count changed on rescan")

            // 同一文件中的历史独有 loop 保留，镜像只计一次。
            let uniqueLoop: [String: Any] = ["type": "context.append_loop_event", "time": eventMS,
                                              "event": ["usage": ["inputOther": 7, "output": 1]]]
            var mixedHistory = TokenAggregator.FileScanState()
            try TokenAggregator.parseWorkLines([jsonLine(uniqueLoop), jsonLine(loopMirror), jsonLine(usageRecord)].joined(separator: "\n"), cutoffKey: "0000-00-00", into: &mixedHistory)
            try expect(totals(mixedHistory) == [42, 3], "unmirrored work history lost or mirror duplicated")
            var missingMixed = TokenAggregator.FileScanState()
            var missingTrusted = TokenAggregator.FileScanState()
            let missing = try jsonLine(["type": "usage.record", "time": eventMS, "usage": kimiUsage])
            TokenAggregator.parseLines(missing, kimiOnly: true, cutoffKey: "0000-00-00", into: &missingMixed)
            TokenAggregator.parseLines(missing, kimiOnly: true, cutoffKey: "0000-00-00", allowMissingModel: true, into: &missingTrusted)
            try expect(totals(missingMixed) == [0, 0] && totals(missingTrusted) == [35, 2]
                       && missingTrusted.modelDays[modelDayKey]?["未知模型"] == [35, 2],
                       "missing model source attribution wrong")
            try expect(mixedHistory.modelDays[modelDayKey]?["k3.1-pro"] == [35, 2]
                       && mixedHistory.modelDays[modelDayKey]?["未知模型"] == [7, 1],
                       "mirrored and legacy Work models were not reconciled")

            // 真实 Work 格式：请求带模型，step.end 不带模型，工具执行可让镜像延迟数分钟。
            func requestRow(_ model: String, _ step: String, _ ms: Double, kind: String = "loop") -> [String: Any] {
                ["type": "llm.request", "agentId": "main", "model": model,
                 "kind": kind, "turnStep": step, "time": ms]
            }
            func stepRow(_ step: Int, _ ms: Double) -> [String: Any] {
                ["type": "context.append_loop_event", "agentId": "main", "time": ms,
                 "event": ["type": "step.end", "turnId": "0", "step": step, "usage": kimiUsage]]
            }
            func parseWork(_ rows: [[String: Any]]) throws -> TokenAggregator.FileScanState {
                var result = TokenAggregator.FileScanState()
                try TokenAggregator.parseWorkLines(rows.map(jsonLine).joined(separator: "\n"), cutoffKey: "0000-00-00", into: &result)
                return result
            }
            let scopedRecord: [String: Any] = ["type": "usage.record", "agentId": "main",
                                               "time": eventMS, "usage": kimiUsage]
            let delayedRows = [requestRow("k3d1-agent", "0.1", eventMS - 1000), scopedRecord]
                + Array(repeating: ["type": "tool.finished", "agentId": "main"], count: 30)
                + [stepRow(1, eventMS + 480_000)]
            let delayedWork = try parseWork(delayedRows)
            try expect(totals(delayedWork) == [35, 2]
                       && delayedWork.modelDays[modelDayKey]?["k3d1-agent"] == [35, 2]
                       && delayedWork.modelDays[modelDayKey]?["未知模型"] == nil,
                       "request-scoped delayed mirror lost its model or was double-counted")
            // 断言 3（Work 配对）：llm.request/usage.record 经 requestID/请求上下文配对后，
            // 缓存随归属模型/日精确累加，且与 input 落同一选择分支（镜像 loop 不双计）。
            try expect(delayedWork.cacheDays[modelDayKey]?["k3d1-agent"] == [20, 5]
                       && delayedWork.cacheDays[modelDayKey]?["未知模型"] == nil,
                       "Work request-scoped cache attribution is wrong")
            let switchedCacheWork = try parseWork([
                requestRow("k2d8-preview", "0.1", eventMS - 1000), stepRow(1, eventMS),
                requestRow("k3d1-agent", "0.2", eventMS + 1000), stepRow(2, eventMS + 2000)])
            try expect(switchedCacheWork.cacheDays[modelDayKey]?["k2d8-preview"] == [20, 5]
                       && switchedCacheWork.cacheDays[modelDayKey]?["k3d1-agent"] == [20, 5],
                       "Work per-request cache switching is wrong")
            let switchedWork = try parseWork([
                requestRow("k2d8-preview", "0.1", eventMS - 1000), stepRow(1, eventMS),
                requestRow("k3d1-agent", "0.2", eventMS + 1000), stepRow(2, eventMS + 2000)])
            try expect(totals(switchedWork) == [70, 4]
                       && switchedWork.modelDays[modelDayKey]?["k2d8-preview"] == [35, 2]
                       && switchedWork.modelDays[modelDayKey]?["k3d1-agent"] == [35, 2],
                       "loop-only model switching used a session-wide model")
            let subagentSummary: [String: Any] = ["type": "subagent.completed", "time": eventMS,
                                                  "usage": ["inputOther": 9999, "output": 999]]
            let summaryWork = try parseWork(delayedRows + [subagentSummary])
            try expect(totals(summaryWork) == [35, 2], "subagent summary was added to per-call Work usage")
            let differentStepWork = try parseWork([
                requestRow("k3d1-agent", "0.2", eventMS - 1000), scopedRecord, stepRow(1, eventMS + 480_000)])
            try expect(totals(differentStepWork) == [70, 4]
                       && differentStepWork.modelDays[modelDayKey]?["未知模型"] == [35, 2],
                       "different turn/step was attributed to the active request")
            let closeDifferentStep = try parseWork([
                requestRow("k3d1-agent", "0.2", eventMS - 1000), scopedRecord, stepRow(1, eventMS + 1)])
            try expect(totals(closeDifferentStep) == [70, 4], "nearby different steps were merged by legacy fallback")
            var otherAgentLoop = stepRow(1, eventMS + 1)
            otherAgentLoop["agentId"] = "agent-0"
            let otherAgentWork = try parseWork([
                requestRow("k3d1-agent", "0.1", eventMS - 1000), scopedRecord, otherAgentLoop])
            try expect(totals(otherAgentWork) == [70, 4]
                       && otherAgentWork.modelDays[modelDayKey]?["未知模型"] == [35, 2],
                       "different agents shared a model or mirror pairing")
            let compactionWork = try parseWork([
                requestRow("k3d1-agent", "", eventMS - 1000, kind: "compaction"), scopedRecord])
            try expect(totals(compactionWork) == [35, 2]
                       && compactionWork.modelDays[modelDayKey]?["k3d1-agent"] == [35, 2],
                       "unmirrored compaction usage was lost")
            // loop-only 文件的请求上下文跨两次刷新仍能用于归属，并替换旧模型缓存。
            let loopOnlyPath = workRoot + "/loop-only.jsonl"
            try (try jsonLine(requestRow("k2d8-preview", "0.1", eventMS - 1000)) + "\n")
                .write(toFile: loopOnlyPath, atomically: true, encoding: .utf8)
            _ = TokenAggregator.scan(roots: [workRoot], kimiOnly: false, into: &workFiles)
            let loopAppend = try FileHandle(forWritingTo: URL(fileURLWithPath: loopOnlyPath))
            loopAppend.seekToEndOfFile()
            loopAppend.write(Data((try jsonLine(stepRow(1, eventMS)) + "\n").utf8))
            try loopAppend.close()
            _ = TokenAggregator.scan(roots: [workRoot], kimiOnly: false, into: &workFiles)
            // 枚举器会将 /var 规范化为 /private/var。
            let loopOnlyKey = workFiles.keys.first { $0.hasSuffix("/loop-only.jsonl") }
            try expect(loopOnlyKey.flatMap { workFiles[$0]?.modelDays[modelDayKey]?["k2d8-preview"] } == [35, 2],
                       "request model context was lost across loop-only refreshes")
            try FileManager.default.removeItem(atPath: loopOnlyPath)
            if let loopOnlyKey { workFiles.removeValue(forKey: loopOnlyKey) }
            let oldJSON = Data("{\"work\":{},\"cli\":{}}".utf8)
            try expect((try? JSONDecoder().decode(TokenAggregator.ScanState.self, from: oldJSON)) != nil, "old cache cannot decode")

            // 三个窗口与模型明细共用数据源：今日 < 7 天 < 30 天，模型之和严格等于汇总。
            func offsetDay(_ days: Int) -> String {
                TokenAggregator.dayString(from: Date().addingTimeInterval(TimeInterval(days * 86400)))
            }
            var windowFile = TokenAggregator.FileScanState()
            windowFile.modelDays = [
                offsetDay(0): ["k3.1-pro": [60, 6], "未知模型": [40, 4]],
                offsetDay(-2): ["k3-256k": [20, 2]],
                offsetDay(-8): ["k3.1-pro": [30, 3]],
            ]
            let windows = TokenAggregator.buckets(["fixture": windowFile])
            try expect(windows.0.input == 100 && windows.0.output == 10
                       && windows.0.models["k3.1-pro"]?.total == 66 && windows.0.models["未知模型"]?.total == 44,
                       "today model breakdown does not reconcile")
            try expect(windows.1.input == 120 && windows.1.output == 12
                       && windows.1.models["k3-256k"]?.total == 22,
                       "seven-day model breakdown does not reconcile")
            try expect(windows.2.input == 150 && windows.2.output == 15
                       && windows.2.models["k3.1-pro"]?.input == 90 && windows.2.models["k3.1-pro"]?.output == 9,
                       "thirty-day model breakdown does not reconcile")

            // API 别名跨来源/旧缓存合并为四类，各窗口输入输出保持一致。
            var aliasFile = TokenAggregator.FileScanState()
            aliasFile.modelDays = [
                offsetDay(0): ["kimi-code/k3.1-pro": [10, 1], "k3.1-pro": [20, 2],
                               "kimi-code/k3-256k": [30, 3], "k3-256k": [40, 4],
                               "k3": [50, 5], "kimi-code/kimi-for-coding": [60, 6]],
                offsetDay(-2): ["kimi-code/k3.1-pro": [7, 1]],
                offsetDay(-8): ["kimi-code/kimi-for-coding": [3, 1]]
            ]
            let aliasWindows = TokenAggregator.buckets(["legacy-cache": aliasFile],
                extraModelDays: [offsetDay(0): ["kimi-code/k3.1-pro": [1, 1]]])
            try expect(aliasWindows.0.input == 211 && aliasWindows.0.output == 22
                       && aliasWindows.1.input == 218 && aliasWindows.1.output == 23
                       && aliasWindows.2.input == 221 && aliasWindows.2.output == 24,
                       "model alias merging changed window totals")
            for stat in [aliasWindows.0, aliasWindows.1, aliasWindows.2] {
                try expect(Set(stat.models.keys) == Set(["k3.1-pro", "k3-256k", "k3", "kimi-for-coding"])
                           && stat.models.values.reduce(0, { $0 + $1.input }) == stat.input
                           && stat.models.values.reduce(0, { $0 + $1.output }) == stat.output,
                           "model alias tree does not reconcile or distinct model IDs were merged")
            }
            try expect(aliasWindows.0.models["k3.1-pro"]?.input == 31
                       && aliasWindows.0.models["k3-256k"]?.input == 70
                       && TokenAggregator.normalizedModel(" KIMI-CODE/K3.1-PRO ") == "k3.1-pro"
                       && TokenAggregator.normalizedModel("kimi-code/k3.1-pro-highspeed") == "k3.1-pro-highspeed"
                       && TokenAggregator.modelDisplayName("kimi-code/k3.1-pro") == "K3.1 Pro"
                       && TokenAggregator.modelDisplayName("k3-256k") == "K3-256k"
                       && TokenAggregator.modelDisplayName("k3") == "K3"
                       && TokenAggregator.modelDisplayName("kimi-for-coding") == "Kimi for Coding",
                       "canonical model names or display names are wrong")

            // 断言 8（缓存合并）：多来源同模型同日 cache 求和、模型名边界归一；窗口外行不进。
            let mergedCacheDays = TokenAggregator.mergeSourceCacheDays(
                [offsetDay(0): ["k3.1-pro": [10, 1]]],
                [offsetDay(0): ["k3.1-pro": [20, 2], "kimi-code/k3-256k": [5, 0]],
                 offsetDay(-40): ["k3.1-pro": [999, 999]]])
            try expect(mergedCacheDays[offsetDay(0)]?["k3.1-pro"] == [30, 3]
                       && mergedCacheDays[offsetDay(0)]?["k3-256k"] == [5, 0],
                       "multi-source cache merging or model normalization is wrong")
            var outOfWindowFile = TokenAggregator.FileScanState()
            let staleMS = Date().addingTimeInterval(-40 * 86400).timeIntervalSince1970 * 1000
            try TokenAggregator.parseLines(
                jsonLine(["type": "usage.record", "time": staleMS, "model": "k3.1-pro", "usage": kimiUsage]),
                kimiOnly: true, cutoffKey: modelDayKey, into: &outOfWindowFile)
            try expect(outOfWindowFile.cacheDays.isEmpty && totals(outOfWindowFile) == [0, 0],
                       "out-of-window cache rows must not enter cacheDays")

            // 相同用量隔数小时是两次调用；午夜附近的镜像仍能配对。
            func workRow(_ kind: String, _ ms: Double, _ id: String? = nil) -> [String: Any] {
                var row: [String: Any] = ["type": kind, "time": ms]
                if kind == "usage.record" { row["usage"] = kimiUsage }
                else { row["event"] = ["usage": kimiUsage] }
                if let id { row["request_id"] = id }
                return row
            }
            func workTotals(_ rows: [[String: Any]]) throws -> [Double] {
                var state = TokenAggregator.FileScanState()
                try TokenAggregator.parseWorkLines(rows.map(jsonLine).joined(separator: "\n"), cutoffKey: "0000-00-00", into: &state)
                return totals(state)
            }
            try expect((try? workTotals([workRow("context.append_loop_event", eventMS), workRow("usage.record", eventMS + 3 * 3600_000)])) == [70, 4], "distant independent calls were merged")
            let midnight = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 * 1000
            try expect((try? workTotals([workRow("context.append_loop_event", midnight - 1000), workRow("usage.record", midnight + 1000)])) == [35, 2], "cross-midnight mirror was not paired")
            try expect((try? workTotals([workRow("context.append_loop_event", eventMS, "request-1"), workRow("usage.record", eventMS + 3 * 3600_000, "request-1")])) == [35, 2], "matching request ID did not pair")
            try expect((try? workTotals([workRow("context.append_loop_event", eventMS, "request-1"), workRow("usage.record", eventMS + 1, "request-2")])) == [70, 4], "conflicting request IDs were paired")
            try expect((try? workTotals([workRow("context.append_loop_event", eventMS), workRow("usage.record", eventMS), workRow("usage.record", eventMS)])) == [70, 4], "one loop matched multiple records")
            // v6 旧修订的错误结果在文件未改变时也要重建，保留其他来源快照。
            var legacyWork = workFiles
            for key in legacyWork.keys {
                legacyWork[key]?.scanRevision = 2
                legacyWork[key]?.days = [TokenAggregator.dayString(from: Date()): [999, 999]]
                legacyWork[key]?.modelDays = [TokenAggregator.dayString(from: Date()): ["旧模型": [999, 999]]]
            }
            _ = TokenAggregator.scan(roots: [workRoot], kimiOnly: false, into: &legacyWork)
            try expect(legacyWork.values.first?.scanRevision == 7 && legacyWork.values.first.map(totals) == [35, 2]
                       && legacyWork.values.first?.modelDays.values.first?["旧模型"] == nil,
                       "v6 old revision was not rebuilt")

            // 断言 6（scanRevision bump）：旧修订持久化状态（文件字节未变、offset == size）也必须
            // 全量重建，cacheDays 无空洞；>31 天未修改的新见文件仍走老文件跳过路径。
            var bumpWork = workFiles
            for key in bumpWork.keys {
                bumpWork[key]?.scanRevision = 6
                bumpWork[key]?.cacheDays = [TokenAggregator.dayString(from: Date()): ["旧缓存": [999, 999]]]
            }
            _ = TokenAggregator.scan(roots: [workRoot], kimiOnly: false, into: &bumpWork)
            try expect(bumpWork.values.allSatisfy { $0.scanRevision == 7 && $0.cacheDays[modelDayKey]?["旧缓存"] == nil }
                       && bumpWork.values.contains { $0.cacheDays[modelDayKey]?["k3.1-pro"] == [20, 5] },
                       "revision bump must rebuild unchanged files and rebuild cacheDays without holes")
            var bumpCLI: [String: TokenAggregator.FileScanState] = [:]
            let cliBumpRoot = root.appendingPathComponent("cli-bump-scan").path
            try FileManager.default.createDirectory(atPath: cliBumpRoot, withIntermediateDirectories: true)
            let cliBumpPath = cliBumpRoot + "/session.jsonl"
            try (try jsonLine(usageRecord) + "\n").write(toFile: cliBumpPath, atomically: true, encoding: .utf8)
            _ = TokenAggregator.scan(roots: [cliBumpRoot], kimiOnly: true, into: &bumpCLI)
            for key in bumpCLI.keys {
                bumpCLI[key]?.scanRevision = 4
                bumpCLI[key]?.cacheDays = [:]
            }
            _ = TokenAggregator.scan(roots: [cliBumpRoot], kimiOnly: true, into: &bumpCLI)
            try expect(bumpCLI.values.first?.scanRevision == 5
                       && bumpCLI.values.first?.cacheDays[modelDayKey]?["k3.1-pro"] == [20, 5],
                       "CLI revision bump did not rebuild cacheDays")
            var staleFiles: [String: TokenAggregator.FileScanState] = [:]
            let staleRoot = root.appendingPathComponent("stale-scan").path
            try FileManager.default.createDirectory(atPath: staleRoot, withIntermediateDirectories: true)
            let stalePath = staleRoot + "/old.jsonl"
            try (try jsonLine(usageRecord) + "\n").write(toFile: stalePath, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86400)],
                                                  ofItemAtPath: stalePath)
            let staleSize = UInt64((try jsonLine(usageRecord) + "\n").utf8.count)
            _ = TokenAggregator.scan(roots: [staleRoot], kimiOnly: false, into: &staleFiles)
            _ = TokenAggregator.scan(roots: [staleRoot], kimiOnly: false, into: &staleFiles)
            try expect(staleFiles.values.first?.cacheDays.isEmpty == true
                       && staleFiles.values.first?.days.isEmpty == true
                       && staleFiles.values.first?.offset == staleSize,
                       ">31-day-old untouched files must stay skipped after revision bump")
            // 断言 7（截断/轮换）：size < offset → cacheDays 随文件状态清零重扫，不残留旧模型缓存。
            var truncateFiles: [String: TokenAggregator.FileScanState] = [:]
            let truncateRoot = root.appendingPathComponent("truncate-scan").path
            try FileManager.default.createDirectory(atPath: truncateRoot, withIntermediateDirectories: true)
            let truncatePath = truncateRoot + "/wire.jsonl"
            try (try jsonLine(loopMirror) + "\n").write(toFile: truncatePath, atomically: true, encoding: .utf8)
            _ = TokenAggregator.scan(roots: [truncateRoot], kimiOnly: false, into: &truncateFiles)
            try expect(truncateFiles.values.first?.cacheDays[modelDayKey]?["未知模型"] == [20, 5],
                       "truncate fixture baseline missing cache contribution")
            try (try jsonLine(usageRecord) + "\n").write(toFile: truncatePath, atomically: true, encoding: .utf8)
            _ = TokenAggregator.scan(roots: [truncateRoot], kimiOnly: false, into: &truncateFiles)
            try expect(truncateFiles.values.first?.cacheDays[modelDayKey]?["k3.1-pro"] == [20, 5]
                       && truncateFiles.values.first?.cacheDays[modelDayKey]?["未知模型"] == nil
                       && truncateFiles.values.first.map(totals) == [35, 2],
                       "truncated file must reset cacheDays with the rescan")

            // ===== 断言 14（文件身份指纹 mtime/inode）：同路径整文件替换必须重扫，聚合反映替换后内容 =====
            // (a) 替换为更长文件：删旧写新（rename 语义，inode 变化）代表真实替换场景；
            // 旧逻辑 offset < size 只读追加字节（漏算替换前缀），必失败。
            // 原地改写并加长时，通过边界摘要识别前缀变化，见 (f)。
            let replaceRoot = root.appendingPathComponent("replace-scan").path
            try FileManager.default.createDirectory(atPath: replaceRoot, withIntermediateDirectories: true)
            let replacePath = replaceRoot + "/session.jsonl"
            try (try jsonLine(loopMirror) + "\n").write(toFile: replacePath, atomically: true, encoding: .utf8)
            var replaceFiles: [String: TokenAggregator.FileScanState] = [:]
            _ = TokenAggregator.scan(roots: [replaceRoot], kimiOnly: true, into: &replaceFiles)
            try FileManager.default.removeItem(atPath: replacePath)
            try (try jsonLine(usageRecord) + "\n" + jsonLine(loopMirror) + "\n")
                .write(toFile: replacePath, atomically: true, encoding: .utf8)
            _ = TokenAggregator.scan(roots: [replaceRoot], kimiOnly: true, into: &replaceFiles)
            try expect(replaceFiles.values.first.map(totals) == [35, 2],
                       "same-path replacement with a longer file must rescan and reflect the new content")
            // (b) 等长替换：大小相同、内容不同（仅 mtime 变化）也必须重扫，旧逻辑直接 skip 必失败
            // 时间取当前毫秒（13 位数字 +1 不变长），保证行在 31 天窗口内且两行字节数相同
            let equalBaseMS = Int(Date().timeIntervalSince1970 * 1000)
            let equalSizeV1 = "{\"type\":\"usage.record\",\"time\":\(equalBaseMS),\"model\":\"k3.1-pro\",\"usage\":{\"inputOther\":10,\"inputCacheRead\":20,\"inputCacheCreation\":5,\"output\":2}}"
            let equalSizeV2 = "{\"type\":\"usage.record\",\"time\":\(equalBaseMS + 1),\"model\":\"k3.1-pro\",\"usage\":{\"inputOther\":30,\"inputCacheRead\":20,\"inputCacheCreation\":5,\"output\":6}}"
            try expect(equalSizeV1.utf8.count == equalSizeV2.utf8.count, "equal-size replacement fixture drifted")
            let equalRoot = root.appendingPathComponent("equal-size-scan").path
            try FileManager.default.createDirectory(atPath: equalRoot, withIntermediateDirectories: true)
            let equalPath = equalRoot + "/session.jsonl"
            try (equalSizeV1 + "\n").write(toFile: equalPath, atomically: true, encoding: .utf8)
            var equalFiles: [String: TokenAggregator.FileScanState] = [:]
            _ = TokenAggregator.scan(roots: [equalRoot], kimiOnly: true, into: &equalFiles)
            try expect(equalFiles.values.first.map(totals) == [35, 2], "equal-size fixture baseline scan is wrong")
            // 删旧写新（rename 语义，inode 变化）
            try FileManager.default.removeItem(atPath: equalPath)
            try (equalSizeV2 + "\n").write(toFile: equalPath, atomically: true, encoding: .utf8)
            _ = TokenAggregator.scan(roots: [equalRoot], kimiOnly: true, into: &equalFiles)
            try expect(equalFiles.values.first.map(totals) == [55, 6],
                       "same-size content replacement must rescan via the mtime fingerprint")
            // (b2) 等长原地改写（同 inode、同大小、仅 mtime 变）：mtime+等长分支抓替换
            let equalRewriteFh = try FileHandle(forWritingTo: URL(fileURLWithPath: equalPath))
            try equalRewriteFh.truncate(atOffset: 0)
            try equalRewriteFh.write(contentsOf: Data((equalSizeV1 + "\n").utf8))
            try equalRewriteFh.close()
            _ = TokenAggregator.scan(roots: [equalRoot], kimiOnly: true, into: &equalFiles)
            try expect(equalFiles.values.first.map(totals) == [35, 2],
                       "same-size in-place rewrite must rescan via the mtime branch")
            // (c) root 本身是符号链接：enumerator 对根级符号链接 ENOTDIR 失败，旧代码静默跳过整个 root
            let linkTarget = root.appendingPathComponent("link-target")
            try FileManager.default.createDirectory(at: linkTarget, withIntermediateDirectories: true)
            try (try jsonLine(usageRecord) + "\n")
                .write(to: linkTarget.appendingPathComponent("session.jsonl"), atomically: true, encoding: .utf8)
            let linkRoot = root.appendingPathComponent("link-root").path
            try FileManager.default.createSymbolicLink(atPath: linkRoot, withDestinationPath: linkTarget.path)
            var linkFiles: [String: TokenAggregator.FileScanState] = [:]
            let linkScan = TokenAggregator.scan(roots: [linkRoot], kimiOnly: true, into: &linkFiles)
            try expect(linkScan.installed == 1 && linkScan.enumerated == 1
                       && linkFiles.values.first.map(totals) == [35, 2],
                       "symlinked root must be enumerated and counted")
            // 重扫不重复计入（状态键在两轮扫描间保持解析后的稳定形式）
            _ = TokenAggregator.scan(roots: [linkRoot], kimiOnly: true, into: &linkFiles)
            try expect(linkFiles.count == 1 && linkFiles.values.first.map(totals) == [35, 2],
                       "symlinked root rescan must not double count")
            // (d) 链接目标删除：fileExists 遵循链接 = 未安装语义，不枚举不计入
            let danglingTarget = root.appendingPathComponent("dangling-target")
            try FileManager.default.createDirectory(at: danglingTarget, withIntermediateDirectories: true)
            let danglingRoot = root.appendingPathComponent("dangling-root").path
            try FileManager.default.createSymbolicLink(atPath: danglingRoot, withDestinationPath: danglingTarget.path)
            try FileManager.default.removeItem(at: danglingTarget)
            var danglingFiles: [String: TokenAggregator.FileScanState] = [:]
            let danglingScan = TokenAggregator.scan(roots: [danglingRoot], kimiOnly: true, into: &danglingFiles)
            try expect(danglingScan.installed == 0 && danglingScan.enumerated == 0 && danglingScan.okRoots.isEmpty,
                       "dangling symlink root must count as not installed")
            // (e) 同 inode 追加：13.3+ 必须保持增量快路（mtime 变化不触发全量重读，能耗语义），
            // 哨兵日键存活 = 未发生清零重建；13.0-13.2 回退走 mtime 复位全量重建（哨兵清除），
            // 数字仍正确——两分支各自锁定。未追加再扫 skip 命中：哨兵仍在且 offset 不变。
            let appendRoot = root.appendingPathComponent("append-scan").path
            try FileManager.default.createDirectory(atPath: appendRoot, withIntermediateDirectories: true)
            let appendPath = appendRoot + "/session.jsonl"
            try (try jsonLine(usageRecord) + "\n").write(toFile: appendPath, atomically: true, encoding: .utf8)
            var appendFiles: [String: TokenAggregator.FileScanState] = [:]
            _ = TokenAggregator.scan(roots: [appendRoot], kimiOnly: true, into: &appendFiles)
            try expect(appendFiles.values.first.map(totals) == [35, 2], "append fixture baseline scan is wrong")
            // 状态键是 realPath 形式（/var → /private/var），用字典实际键注入哨兵
            let appendKey = appendFiles.keys.first ?? appendPath
            appendFiles[appendKey]?.days["zz-sentinel-1"] = [7, 7]   // 哨兵：重建即清除，skip/增量保留
            let appendFh = try FileHandle(forWritingTo: URL(fileURLWithPath: appendPath))
            try appendFh.seekToEnd()
            try appendFh.write(contentsOf: Data((try jsonLine(usageRecord) + "\n").utf8))
            try appendFh.close()
            _ = TokenAggregator.scan(roots: [appendRoot], kimiOnly: true, into: &appendFiles)
            if TokenAggregator.inodeGateAvailable {
                try expect(appendFiles[appendKey]?.modelDays[modelDayKey]?["k3.1-pro"] == [70, 4]
                           && appendFiles[appendKey]?.days["zz-sentinel-1"] == [7, 7],
                           "same-inode append must stay incremental without a full rescan")
            } else {
                // 13.0-13.2 回退：mtime 复位全量重建（哨兵清除，能耗代价被接受），数字仍正确
                try expect(appendFiles[appendKey]?.modelDays[modelDayKey]?["k3.1-pro"] == [70, 4]
                           && appendFiles[appendKey]?.days["zz-sentinel-1"] == nil,
                           "append without inode fingerprint must fully rescan and stay correct")
            }
            appendFiles[appendKey]?.days["zz-sentinel-1"] = [7, 7]   // 两分支统一重新注入
            let appendedOffset = appendFiles[appendKey]?.offset
            _ = TokenAggregator.scan(roots: [appendRoot], kimiOnly: true, into: &appendFiles)
            try expect(appendFiles[appendKey]?.offset == appendedOffset
                       && appendFiles[appendKey]?.days["zz-sentinel-1"] == [7, 7],
                       "unchanged appended file must hit the skip path on the next round")
            // (f) 同 inode 原地改写后加长，应重建旧前缀，不能只加上新尾部。
            let inplaceRoot = root.appendingPathComponent("inplace-scan").path
            try FileManager.default.createDirectory(atPath: inplaceRoot, withIntermediateDirectories: true)
            let inplacePath = inplaceRoot + "/session.jsonl"
            let inplaceV1 = try jsonLine(usageRecord)
            // 前缀仅改 inputOther 数字（10→30，等字节数），保证等长替换语义且与 v1 同布局
            let inplacePrefix = inplaceV1.replacingOccurrences(of: "\"inputOther\":10", with: "\"inputOther\":30")
            let inplaceTail = try jsonLine(["type": "usage.record", "time": eventMS + 2,
                                            "model": "k3.1-pro", "usage": kimiUsage])
            try expect(inplacePrefix != inplaceV1 && inplacePrefix.utf8.count == inplaceV1.utf8.count,
                       "in-place residual fixture must keep the prefix byte length")
            try (inplaceV1 + "\n").write(toFile: inplacePath, atomically: true, encoding: .utf8)
            var inplaceFiles: [String: TokenAggregator.FileScanState] = [:]
            _ = TokenAggregator.scan(roots: [inplaceRoot], kimiOnly: true, into: &inplaceFiles)
            try expect(inplaceFiles.values.first.map(totals) == [35, 2], "in-place fixture baseline scan is wrong")
            let inplaceKey = inplaceFiles.keys.first ?? inplacePath
            inplaceFiles[inplaceKey]?.days["zz-sentinel-2"] = [7, 7]   // 哨兵
            let inplaceFh = try FileHandle(forWritingTo: URL(fileURLWithPath: inplacePath))
            try inplaceFh.truncate(atOffset: 0)
            try inplaceFh.write(contentsOf: Data((inplacePrefix + "\n" + inplaceTail + "\n").utf8))
            try inplaceFh.close()
            _ = TokenAggregator.scan(roots: [inplaceRoot], kimiOnly: true, into: &inplaceFiles)
            try expect(inplaceFiles[inplaceKey]?.days["zz-sentinel-2"] == nil
                       && inplaceFiles[inplaceKey]?.modelDays[modelDayKey]?["k3.1-pro"] == [90, 4]
                       && inplaceFiles[inplaceKey]?.cacheDays[modelDayKey]?["k3.1-pro"] == [40, 10],
                       "in-place rewrite followed by growth must replace the previous counts")
            // (g) 缓存往返 skip 命中：scan → encoded → decode 回读 → 再 scan。
            // 身份指纹跨 JSON 往返 bit 级相等是增量扫描命门；哨兵存活 + offset 不变 = 未重建。
            let persistRoot = root.appendingPathComponent("roundtrip-scan").path
            try FileManager.default.createDirectory(atPath: persistRoot, withIntermediateDirectories: true)
            let persistPath = persistRoot + "/session.jsonl"
            try (try jsonLine(usageRecord) + "\n").write(toFile: persistPath, atomically: true, encoding: .utf8)
            var roundTripFiles: [String: TokenAggregator.FileScanState] = [:]
            _ = TokenAggregator.scan(roots: [persistRoot], kimiOnly: true, into: &roundTripFiles)
            var roundTripState = TokenAggregator.ScanState()
            roundTripState.cli = roundTripFiles
            let decodedState = try JSONDecoder().decode(TokenAggregator.ScanState.self,
                                                        from: ScanStateFile.encoded(roundTripState))
            try expect(decodedState.cli.values.first?.mtime != nil
                       && (decodedState.cli.values.first?.inode != nil) == TokenAggregator.inodeGateAvailable,
                       "scan identity fingerprint did not survive cache round trip")
            var reloadedFiles = decodedState.cli
            let reloadedKey = reloadedFiles.keys.first ?? persistPath
            reloadedFiles[reloadedKey]?.days["zz-sentinel-3"] = [7, 7]   // 哨兵
            let reloadedOffset = reloadedFiles[reloadedKey]?.offset
            _ = TokenAggregator.scan(roots: [persistRoot], kimiOnly: true, into: &reloadedFiles)
            try expect(reloadedFiles[reloadedKey]?.offset == reloadedOffset
                       && reloadedFiles[reloadedKey]?.days["zz-sentinel-3"] == [7, 7],
                       "reloaded cache must hit the skip path on rescan")

            // ===== 断言 16（SIM-13.0 回退语义锁定）===== inode 不可得（macOS 13.0-13.2，
            // 经 override 模拟）→ mtime 整体复位（3023285 语义）：替换必重扫、数字正确；
            // 接受追加/原地改写全量重建的能耗代价。override 使双分支语义在任意系统段都有
            // 真实执行，解除回退分支「更长替换漏检 → 自检必败 → update.sh:263 更新死锁」。
            do {
                TokenAggregator.fileIdentifierGateOverride = false
                defer { TokenAggregator.fileIdentifierGateOverride = nil }
                // SIM-a 更长替换（删旧写新）：mtime 支复位 → 重扫反映替换后内容。
                // 本断言即翻案直接证据：回退若丢失 mtime 复位，此处置为 [0,0]（尾部错位
                // 解析 + loop 行被跳过，数据整体丢失）。
                let simReplaceRoot = root.appendingPathComponent("sim-replace-scan").path
                try FileManager.default.createDirectory(atPath: simReplaceRoot, withIntermediateDirectories: true)
                let simReplacePath = simReplaceRoot + "/session.jsonl"
                try (try jsonLine(loopMirror) + "\n").write(toFile: simReplacePath, atomically: true, encoding: .utf8)
                var simReplaceFiles: [String: TokenAggregator.FileScanState] = [:]
                _ = TokenAggregator.scan(roots: [simReplaceRoot], kimiOnly: true, into: &simReplaceFiles)
                try FileManager.default.removeItem(atPath: simReplacePath)
                try (try jsonLine(usageRecord) + "\n" + jsonLine(loopMirror) + "\n")
                    .write(toFile: simReplacePath, atomically: true, encoding: .utf8)
                _ = TokenAggregator.scan(roots: [simReplaceRoot], kimiOnly: true, into: &simReplaceFiles)
                try expect(simReplaceFiles.values.first.map(totals) == [35, 2],
                           "SIM-13.0: longer same-path replacement must rescan via the mtime branch")
                // SIM-b2 等长原地改写：mtime 支复位
                let simEqualRoot = root.appendingPathComponent("sim-equal-scan").path
                try FileManager.default.createDirectory(atPath: simEqualRoot, withIntermediateDirectories: true)
                let simEqualPath = simEqualRoot + "/session.jsonl"
                try (equalSizeV1 + "\n").write(toFile: simEqualPath, atomically: true, encoding: .utf8)
                var simEqualFiles: [String: TokenAggregator.FileScanState] = [:]
                _ = TokenAggregator.scan(roots: [simEqualRoot], kimiOnly: true, into: &simEqualFiles)
                let simEqualFh = try FileHandle(forWritingTo: URL(fileURLWithPath: simEqualPath))
                try simEqualFh.truncate(atOffset: 0)
                try simEqualFh.write(contentsOf: Data((equalSizeV2 + "\n").utf8))
                try simEqualFh.close()
                _ = TokenAggregator.scan(roots: [simEqualRoot], kimiOnly: true, into: &simEqualFiles)
                try expect(simEqualFiles.values.first.map(totals) == [55, 6],
                           "SIM-13.0: same-size in-place rewrite must rescan via the mtime branch")
                // SIM-e 追加：mtime 支复位 → 全量重建（哨兵清除，能耗代价被接受），数字正确；
                // 未追加再扫 skip 命中（哨兵存活 + offset 不变）
                let simAppendRoot = root.appendingPathComponent("sim-append-scan").path
                try FileManager.default.createDirectory(atPath: simAppendRoot, withIntermediateDirectories: true)
                let simAppendPath = simAppendRoot + "/session.jsonl"
                try (try jsonLine(usageRecord) + "\n").write(toFile: simAppendPath, atomically: true, encoding: .utf8)
                var simAppendFiles: [String: TokenAggregator.FileScanState] = [:]
                _ = TokenAggregator.scan(roots: [simAppendRoot], kimiOnly: true, into: &simAppendFiles)
                try expect(simAppendFiles.values.first.map(totals) == [35, 2], "SIM-13.0 append baseline is wrong")
                let simAppendKey = simAppendFiles.keys.first ?? simAppendPath
                // 哨兵在追加前注入：下方 == nil 断言才构成「全量重建已发生」的真实观测
                simAppendFiles[simAppendKey]?.days["zz-sentinel-4"] = [7, 7]
                let simAppendFh = try FileHandle(forWritingTo: URL(fileURLWithPath: simAppendPath))
                try simAppendFh.seekToEnd()
                try simAppendFh.write(contentsOf: Data((try jsonLine(usageRecord) + "\n").utf8))
                try simAppendFh.close()
                _ = TokenAggregator.scan(roots: [simAppendRoot], kimiOnly: true, into: &simAppendFiles)
                try expect(simAppendFiles[simAppendKey]?.modelDays[modelDayKey]?["k3.1-pro"] == [70, 4]
                           && simAppendFiles[simAppendKey]?.days["zz-sentinel-4"] == nil,
                           "SIM-13.0: append must fully rescan and stay correct")
                simAppendFiles[simAppendKey]?.days["zz-sentinel-4"] = [7, 7]   // 哨兵
                let simAppendedOffset = simAppendFiles[simAppendKey]?.offset
                _ = TokenAggregator.scan(roots: [simAppendRoot], kimiOnly: true, into: &simAppendFiles)
                try expect(simAppendFiles[simAppendKey]?.offset == simAppendedOffset
                           && simAppendFiles[simAppendKey]?.days["zz-sentinel-4"] == [7, 7],
                           "SIM-13.0: unchanged appended file must hit the skip path")
                // SIM-f 原地加长：回退分支靠 mtime 整体重扫，结果应与摘要核对分支一致。
                let simInplaceRoot = root.appendingPathComponent("sim-inplace-scan").path
                try FileManager.default.createDirectory(atPath: simInplaceRoot, withIntermediateDirectories: true)
                let simInplacePath = simInplaceRoot + "/session.jsonl"
                try (inplaceV1 + "\n").write(toFile: simInplacePath, atomically: true, encoding: .utf8)
                var simInplaceFiles: [String: TokenAggregator.FileScanState] = [:]
                _ = TokenAggregator.scan(roots: [simInplaceRoot], kimiOnly: true, into: &simInplaceFiles)
                let simInplaceFh = try FileHandle(forWritingTo: URL(fileURLWithPath: simInplacePath))
                try simInplaceFh.truncate(atOffset: 0)
                try simInplaceFh.write(contentsOf: Data((inplacePrefix + "\n" + inplaceTail + "\n").utf8))
                try simInplaceFh.close()
                _ = TokenAggregator.scan(roots: [simInplaceRoot], kimiOnly: true, into: &simInplaceFiles)
                let simInplaceKey = simInplaceFiles.keys.first ?? simInplacePath
                try expect(simInplaceFiles[simInplaceKey]?.modelDays[modelDayKey]?["k3.1-pro"] == [90, 4],
                           "SIM-13.0: in-place grow must fully rescan the replaced content")
                // SIM-g 缓存往返：mtime 存活 + skip 命中（inode 恒 nil）
                let simPersistRoot = root.appendingPathComponent("sim-roundtrip-scan").path
                try FileManager.default.createDirectory(atPath: simPersistRoot, withIntermediateDirectories: true)
                let simPersistPath = simPersistRoot + "/session.jsonl"
                try (try jsonLine(usageRecord) + "\n").write(toFile: simPersistPath, atomically: true, encoding: .utf8)
                var simRoundTripFiles: [String: TokenAggregator.FileScanState] = [:]
                _ = TokenAggregator.scan(roots: [simPersistRoot], kimiOnly: true, into: &simRoundTripFiles)
                var simRoundTripState = TokenAggregator.ScanState()
                simRoundTripState.cli = simRoundTripFiles
                let simDecoded = try JSONDecoder().decode(TokenAggregator.ScanState.self,
                                                          from: ScanStateFile.encoded(simRoundTripState))
                try expect(simDecoded.cli.values.first?.mtime != nil
                           && simDecoded.cli.values.first?.inode == nil,
                           "SIM-13.0: mtime must survive cache round trip without inode")
                var simReloaded = simDecoded.cli
                let simReloadedKey = simReloaded.keys.first ?? simPersistPath
                simReloaded[simReloadedKey]?.days["zz-sentinel-5"] = [7, 7]   // 哨兵
                let simReloadedOffset = simReloaded[simReloadedKey]?.offset
                _ = TokenAggregator.scan(roots: [simPersistRoot], kimiOnly: true, into: &simReloaded)
                try expect(simReloaded[simReloadedKey]?.offset == simReloadedOffset
                           && simReloaded[simReloadedKey]?.days["zz-sentinel-5"] == [7, 7],
                           "SIM-13.0: reloaded cache must hit the skip path on rescan")
            }

            let promaUsage: [String: Any] = ["input_tokens": 10, "cache_read_input_tokens": 20,
                                             "cache_creation_input_tokens": 5, "output_tokens": 3]
            let promaAssistant: [String: Any] = ["type": "assistant", "_createdAt": eventMS,
                                                 "message": ["model": "k3-256k", "usage": promaUsage]]
            let promaResult: [String: Any] = ["type": "result", "_createdAt": eventMS,
                                              "usage": ["input_tokens": 1000, "cache_read_input_tokens": 2000,
                                                        "cache_creation_input_tokens": 3000, "output_tokens": 400]]
            var promaFile = TokenAggregator.FileScanState()
            try TokenAggregator.parseLines([jsonLine(promaAssistant), jsonLine(promaResult)].joined(separator: "\n"),
                                           kimiOnly: true, cutoffKey: "0000-00-00", into: &promaFile)
            try expect(totals(promaFile) == [35, 3], "Proma result summary was counted as per-call usage")
            // 断言 1（Proma/Claude）：assistant 行 cache_read/creation 平行累加精确；
            // result 累计汇总行不产生任何缓存贡献；Claude JSONL（timestamp + message.usage）同路径。
            let claudeAssistant: [String: Any] = ["type": "assistant",
                                                  "timestamp": ISO8601DateFormatter().string(from: Date()),
                                                  "message": ["model": "k3.1-pro", "usage": promaUsage]]
            var claudeFile = TokenAggregator.FileScanState()
            try TokenAggregator.parseLines(jsonLine(claudeAssistant), kimiOnly: true,
                                           cutoffKey: "0000-00-00", into: &claudeFile)
            try expect(promaFile.cacheDays[modelDayKey]?["k3-256k"] == [20, 5]
                       && promaFile.cacheDays.count == 1
                       && claudeFile.cacheDays[modelDayKey]?["k3.1-pro"] == [20, 5],
                       "Proma/Claude cache read/creation accumulation or result-row exclusion is wrong")
            // 断言 5（红线）：缓存累加只增不改——各 fixture 的 days/modelDays 与升级前口径完全一致。
            try expect(totals(promaFile) == [35, 3] && promaFile.modelDays[modelDayKey]?["k3-256k"] == [35, 3]
                       && claudeFile.modelDays[modelDayKey]?["k3.1-pro"] == [35, 3]
                       && apiFile.modelDays[modelDayKey]?["k3.1-pro"] == [35, 2]
                       && workMixed.modelDays[modelDayKey]?["k3.1-pro"] == [35, 2]
                       && delayedWork.modelDays[modelDayKey]?["k3d1-agent"] == [35, 2],
                       "cache accumulation must not change existing days/modelDays numbers")

            // SQLite 假库：ZCode 输入已含 cache，不能重复加；Hermes 换 key 不得重复回填。
            let sqlitePath = root.appendingPathComponent("client-usage.sqlite").path
            var testDB: OpaquePointer?
            try expect(sqlite3_open(sqlitePath, &testDB) == SQLITE_OK, "failed to create temporary usage db")
            defer { sqlite3_close(testDB) }
            func exec(_ sql: String) throws {
                try expect(sqlite3_exec(testDB, sql, nil, nil, nil) == SQLITE_OK, "temporary db SQL failed: \(sql)")
            }
            try exec("CREATE TABLE model_usage (model_id TEXT, input_tokens INTEGER, output_tokens INTEGER, started_at INTEGER)")
            let usageNow = Date()
            try testClosedWAL(root: root, now: usageNow)
            try testClientUsage(root: root, path: sqlitePath, now: usageNow, exec: exec)
            let nowSeconds = usageNow.timeIntervalSince1970
            let nowMS = Int64(nowSeconds * 1000)
            let oldMS = nowMS - Int64(40 * 86400 * 1000)
            try exec("INSERT INTO model_usage VALUES ('k3.1-pro', 100, 5, \(nowMS)), ('glm-5.3', 1000, 50, \(nowMS)), (NULL, 500, 50, \(nowMS)), ('k3-256k', 7, 1, \(oldMS))")
            let zcodeDays = TokenAggregator.scanZCodeModelDays(at: sqlitePath, now: usageNow)
                .map { TokenAggregator.days(from: $0) }
            let todayKey = TokenAggregator.dayString(from: usageNow)
            try expect(zcodeDays != nil && zcodeDays?[todayKey] == [100, 5],
                       "ZCode model filtering, cache accounting, or retention is wrong")
            var zState = TokenAggregator.ScanState()
            try expect(TokenAggregator.readZCodeSnapshot(into: &zState, at: sqlitePath, now: usageNow).ok, "initial ZCode read failed")
            try expect(!TokenAggregator.readZCodeSnapshot(into: &zState, at: sqlitePath + ".missing", now: usageNow).ok, "missing ZCode read succeeded")
            try expect(zState.zcodeDays?[todayKey] == [100, 5], "failed ZCode read lost snapshot")
            try exec("INSERT INTO model_usage VALUES ('k3.1-pro', -10, 0, \(nowMS))")
            try expect(!TokenAggregator.readZCodeSnapshot(into: &zState, at: sqlitePath, now: usageNow).ok
                       && zState.zcodeDays?[todayKey] == [100, 5], "negative ZCode row reduced the last good snapshot")
            try exec("DELETE FROM model_usage WHERE input_tokens < 0")
            let beforeOther: TokenAggregator.ModelDays = [todayKey: ["k3.1-pro": [20, 0]]]
            let afterOther: TokenAggregator.ModelDays = [todayKey: ["k3.1-pro": [30, 0]]]
            try expect(TokenAggregator.mergeSourceModelDays(beforeOther, zState.zcodeModelDays ?? [:])[todayKey]?["k3.1-pro"] == [120, 5] &&
                       TokenAggregator.mergeSourceModelDays(afterOther, zState.zcodeModelDays ?? [:])[todayKey]?["k3.1-pro"] == [130, 5], "healthy source increment lost during ZCode failure")
            try exec("INSERT INTO model_usage VALUES ('k3.1-pro', 8, 2, \(nowMS))")
            try expect(TokenAggregator.readZCodeSnapshot(into: &zState, at: sqlitePath, now: usageNow).ok, "ZCode recovery failed")
            try expect(zState.zcodeDays?[todayKey] == [108, 7], "ZCode recovery double counted")
            try exec("INSERT INTO model_usage VALUES ('k3-256k', 7, 1, \(nowMS))")
            try expect(TokenAggregator.readZCodeSnapshot(into: &zState, at: sqlitePath, now: usageNow).ok, "ZCode model refresh failed")
            try expect(zState.zcodeDays?[todayKey] == [115, 8]
                       && zState.zcodeModelDays?[todayKey]?["k3.1-pro"] == [108, 7]
                       && zState.zcodeModelDays?[todayKey]?["k3-256k"] == [7, 1],
                       "ZCode model breakdown does not reconcile")
            let encodedZState = try ScanStateFile.encoded(zState)
            let decodedZState = try JSONDecoder().decode(TokenAggregator.ScanState.self, from: encodedZState)
            try expect(decodedZState.zcodeModelDays == zState.zcodeModelDays,
                       "model scan cache did not survive persistence")

            // ===== 缓存命中卡 ZCode sibling reader（断言 9-13）=====
            let sqliteCachePath = root.appendingPathComponent("client-usage-cache.sqlite").path
            var cacheDB: OpaquePointer?
            try expect(sqlite3_open(sqliteCachePath, &cacheDB) == SQLITE_OK, "failed to create cache fixture db")
            defer { sqlite3_close(cacheDB) }
            func execCache(_ sql: String) throws {
                try expect(sqlite3_exec(cacheDB, sql, nil, nil, nil) == SQLITE_OK, "cache fixture db SQL failed: \(sql)")
            }
            try execCache("""
                CREATE TABLE model_usage (model_id TEXT, input_tokens INTEGER, output_tokens INTEGER,
                    cache_read_input_tokens INTEGER, cache_creation_input_tokens INTEGER, started_at INTEGER)
                """)
            let yesterdayKey = TokenAggregator.dayString(from: usageNow.addingTimeInterval(-86400))
            try execCache("""
                INSERT INTO model_usage VALUES ('k3.1-pro', 1000, 50, 900, 80, \(nowMS)),
                    ('kimi-for-coding', 100, 5, 0, 0, \(nowMS)),
                    ('glm-5.3', 5000, 50, 4000, 0, \(nowMS)),
                    ('claude-sonnet-5-5', 3000, 30, 2000, 0, \(nowMS)),
                    (NULL, 500, 50, 400, 0, \(nowMS)),
                    ('k3.1-pro', 200, 10, 150, 20, \(nowMS - Int64(86400 * 1000))),
                    ('k3-256k', 7, 1, 3, 2, \(oldMS))
                """)
            let zcodeCacheDays = TokenAggregator.scanZCodeCacheDays(at: sqliteCachePath, now: usageNow)
            let zcodeCacheModelDays = TokenAggregator.scanZCodeModelDays(at: sqliteCachePath, now: usageNow)
            // 断言 9（精确累加）：按日 × 模型 cache_read/cache_creation 等于手算值。
            try expect(zcodeCacheDays?[todayKey]?["k3.1-pro"] == [900, 80]
                       && zcodeCacheDays?[yesterdayKey]?["k3.1-pro"] == [150, 20]
                       && zcodeCacheDays?[todayKey]?["kimi-for-coding"] == [0, 0],
                       "ZCode cache reader accumulation is wrong")
            // 断言 10（行集一致）：同一 fixture 两条 reader 的行集（日 × 模型）必须相同。
            let cacheRowKeys = zcodeCacheDays?.map(\.key).sorted() ?? []
            let tokenRowKeys = zcodeCacheModelDays?.map(\.key).sorted() ?? []
            var rowSetsMatch = cacheRowKeys == tokenRowKeys
            for (day, models) in zcodeCacheDays ?? [:] {
                rowSetsMatch = rowSetsMatch
                    && Set(models.keys) == Set((zcodeCacheModelDays?[day] ?? [:]).keys)
            }
            try expect(rowSetsMatch, "ZCode cache reader row set must match the token reader")
            // 断言 11（Kimi 过滤）：glm-5.3 / claude-sonnet-5-5 / NULL 模型行不进结果。
            try expect(zcodeCacheDays?.values.allSatisfy { models in
                models.keys.allSatisfy { TokenAggregator.isKimiModel($0) } } == true,
                       "ZCode cache reader must filter non-Kimi models")
            // 断言 12（毫秒时间戳与日界）：昨天行独立成日桶；40 天前行（31 天余量外）不进。
            try expect(zcodeCacheDays?.keys.sorted() == [yesterdayKey, todayKey].sorted(),
                       "ZCode cache reader day bucketing or retention is wrong")
            try execCache("INSERT INTO model_usage VALUES ('k3.1-pro', 10, NULL, 'bad', NULL, \(nowMS))")
            var partialZ = TokenAggregator.ScanState()
            let partialRead = TokenAggregator.readZCodeSnapshot(into: &partialZ, at: sqliteCachePath, now: usageNow)
            try expect(partialRead.ok && partialRead.cache == nil && partialZ.zcodeDays?[todayKey] == [1110, 55],
                       "invalid ZCode cache must suppress only the cache pair")
            try execCache("DELETE FROM model_usage WHERE cache_read_input_tokens = 'bad'")
            // 断言 13（失败面）：缺 cache 列 / 缺表 / 库不存在 → nil；装配层该源 (input, cache) 同退。
            let sqliteNoCacheColumnPath = root.appendingPathComponent("client-usage-nocache.sqlite").path
            var noCacheDB: OpaquePointer?
            _ = sqlite3_open(sqliteNoCacheColumnPath, &noCacheDB)
            _ = sqlite3_exec(noCacheDB, "CREATE TABLE model_usage (unrecognized TEXT)", nil, nil, nil)
            sqlite3_close(noCacheDB)
            let sqliteNoTablePath = root.appendingPathComponent("client-usage-notable.sqlite").path
            var noTableDB: OpaquePointer?
            _ = sqlite3_open(sqliteNoTablePath, &noTableDB)
            _ = sqlite3_exec(noTableDB, "CREATE TABLE other_table (x TEXT)", nil, nil, nil)
            sqlite3_close(noTableDB)
            try expect(TokenAggregator.scanZCodeCacheDays(at: sqliteNoCacheColumnPath, now: usageNow) == nil,
                       "missing cache columns must fail the ZCode cache reader")
            try expect(TokenAggregator.scanZCodeCacheDays(at: sqliteNoTablePath, now: usageNow) == nil,
                       "missing model_usage table must fail the ZCode cache reader")
            try expect(TokenAggregator.scanZCodeCacheDays(at: sqliteCachePath + ".missing", now: usageNow) == nil,
                       "missing ZCode db must fail the cache reader")
            // 断言 15（zcode 连接合一）：同一只读连接上 token 扫描与缓存 sibling reader 的
            // 行集与路径版直调完全一致；聚合侧单连接（aggregateBothDetailed）复用同款内核。
            var sharedDB: OpaquePointer?
            try expect(sqlite3_open_v2(sqliteCachePath, &sharedDB, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
                       "shared zcode connection failed to open")
            let shared = TokenAggregator.readZCodeSnapshot(db: sharedDB!, now: usageNow)
            try expect(sqlite3_get_autocommit(sharedDB) != 0, "read snapshot left database in a transaction")
            sqlite3_close(sharedDB)
            try expect(shared != nil && shared?.cache == zcodeCacheDays
                       && shared?.models == zcodeCacheModelDays,
                       "shared zcode connection must reproduce both readers' path-based results")
            let cacheFileDays: TokenAggregator.ModelDays = [todayKey: ["k3.1-pro": [100, 0]]]
            let cacheFileCache: TokenAggregator.CacheDays = [todayKey: ["k3.1-pro": [60, 5]]]
            let cacheWorkPair = TokenAggregator.CacheSnapshot.SourcePair(
                id: .work, modelDays: cacheFileDays, cacheDays: cacheFileCache)
            // 故意只缺 output_tokens：缓存 SQL 单独可读，但本轮输入分母读取失败。
            try execCache("ALTER TABLE model_usage RENAME COLUMN output_tokens TO missing_output")
            var sharedState = TokenAggregator.ScanState()
            sharedState.zcodeModelDays = zcodeCacheModelDays
            let brokenSource = TokenAggregator.readZCodeSnapshot(into: &sharedState, at: sqliteCachePath, now: usageNow)
            try expect(!brokenSource.ok && brokenSource.cache == nil && sharedState.zcodeModelDays == zcodeCacheModelDays
                       && TokenAggregator.readZCodeSnapshot(db: cacheDB!, now: usageNow) == nil
                       && sqlite3_get_autocommit(cacheDB) != 0,
                       "failed token read paired old input with new cache data")

            // 断言 3（ZCode 失败同退，v2）：reader 失败 → 该源整体缺席（来源行与整体均不含其
            // 贡献），其余来源照常；成功路径保留源合并与 v1 全源合并同数学（parity 断言）。
            let failedAssembly = TokenAggregator.assembleCacheSnapshot(sources: [cacheWorkPair])
            try expect(failedAssembly.sources.map(\.id) == [.work]
                       && failedAssembly.modelDays[todayKey]?["k3.1-pro"] == [100, 0]
                       && failedAssembly.cacheDays[todayKey]?["k3.1-pro"] == [60, 5],
                       "ZCode reader failure must drop the whole source (input, cache) from the cache card")
            let okAssembly = TokenAggregator.assembleCacheSnapshot(sources: [
                cacheWorkPair,
                TokenAggregator.CacheSnapshot.SourcePair(id: .hermes, modelDays: [todayKey: ["k3-256k": [10, 1]]],
                                                         cacheDays: [todayKey: ["k3-256k": [4, 2]]]),
                TokenAggregator.CacheSnapshot.SourcePair(id: .zcode, modelDays: [todayKey: ["k3.1-pro": [10, 0]]],
                                                         cacheDays: [todayKey: ["k3.1-pro": [7, 1]]])])
            try expect(okAssembly.sources.map(\.id) == [.work, .hermes, .zcode]
                       && okAssembly.modelDays[todayKey]?["k3.1-pro"] == [110, 0]
                       && okAssembly.modelDays[todayKey]?["k3-256k"] == [10, 1]
                       && okAssembly.cacheDays[todayKey]?["k3.1-pro"] == [67, 6]
                       && okAssembly.cacheDays[todayKey]?["k3-256k"] == [4, 2],
                       "cache card assembly must merge all retained sources when the ZCode reader succeeds")
            let v1ModelMerge = TokenAggregator.mergeSourceModelDays(
                TokenAggregator.mergeSourceModelDays([todayKey: ["k3.1-pro": [100, 0]]],
                                                     [todayKey: ["k3-256k": [10, 1]]]),
                [todayKey: ["k3.1-pro": [10, 0]]])
            let v1CacheMerge = TokenAggregator.mergeSourceCacheDays(
                TokenAggregator.mergeSourceCacheDays([todayKey: ["k3.1-pro": [60, 5]]],
                                                     [todayKey: ["k3-256k": [4, 2]]]),
                [todayKey: ["k3.1-pro": [7, 1]]])
            try expect(okAssembly.modelDays == v1ModelMerge && okAssembly.cacheDays == v1CacheMerge,
                       "per-source assembly must keep the v1 overall merge math unchanged")

            try exec("""
                CREATE TABLE session_model_usage (
                    session_id TEXT, model TEXT, billing_provider TEXT, billing_base_url TEXT,
                    billing_mode TEXT, task TEXT, input_tokens INTEGER, output_tokens INTEGER,
                    cache_read_tokens INTEGER, cache_write_tokens INTEGER, last_seen REAL
                )
                """)
            try exec("INSERT INTO session_model_usage VALUES ('s1', 'k3.1-pro', 'old', 'https://api.kimi.com/coding', '', 'main', 10, 1, 20, 0, \(nowSeconds))")
            var hermesScan = TokenAggregator.ScanState()
            try expect(TokenAggregator.scanHermes(into: &hermesScan, at: sqlitePath), "temporary hermes db was rejected")
            try expect(hermesScan.hermes?.days[todayKey] == [30, 1], "Hermes initial backfill is wrong")
            try exec("UPDATE session_model_usage SET input_tokens = 'bad' WHERE session_id = 's1'")
            try expect(!TokenAggregator.scanHermes(into: &hermesScan, at: sqlitePath)
                       && hermesScan.hermes?.days[todayKey] == [30, 1], "invalid Hermes counters replaced the baseline")
            try exec("UPDATE session_model_usage SET input_tokens = 10 WHERE session_id = 's1'")
            try expect(TokenAggregator.scanHermes(into: &hermesScan, at: sqlitePath)
                       && hermesScan.hermes?.days[todayKey] == [30, 1], "Hermes recovery recounted previous usage")
            try exec("UPDATE session_model_usage SET billing_provider = 'new' WHERE session_id = 's1'")
            try expect(TokenAggregator.scanHermes(into: &hermesScan, at: sqlitePath), "Hermes rekey scan failed")
            try expect(hermesScan.hermes?.days[todayKey] == [30, 1], "Hermes rekey double-counted old contributions")
            try exec("UPDATE session_model_usage SET input_tokens = 15, output_tokens = 2 WHERE session_id = 's1'")
            try expect(TokenAggregator.scanHermes(into: &hermesScan, at: sqlitePath), "Hermes delta scan failed")
            try expect(hermesScan.hermes?.days[todayKey] == [35, 2], "Hermes cumulative delta is wrong")
            try exec("DELETE FROM session_model_usage WHERE session_id = 's1'")
            try expect(TokenAggregator.scanHermes(into: &hermesScan, at: sqlitePath), "Hermes delete scan failed")
            try expect(hermesScan.hermes?.days[todayKey] == nil, "deleted Hermes row left stale contributions")
            try exec("INSERT INTO session_model_usage VALUES ('s1', 'k3.1-pro', 'p', 'https://api.kimi.com/coding', '', 'main', 10, 1, 20, 0, \(nowSeconds))")
            try exec("INSERT INTO session_model_usage VALUES ('s2', 'k3-256k', 'p', 'https://api.kimi.com/coding', '', 'main', 5, 2, 5, 0, \(nowSeconds))")
            var hermesModels = TokenAggregator.ScanState()
            try expect(TokenAggregator.scanHermes(into: &hermesModels, at: sqlitePath), "Hermes model scan failed")
            try expect(hermesModels.hermes?.days[todayKey] == [40, 3]
                       && hermesModels.hermes?.modelDays[todayKey]?["k3.1-pro"] == [30, 1]
                       && hermesModels.hermes?.modelDays[todayKey]?["k3-256k"] == [10, 2],
                       "Hermes model breakdown does not reconcile")
            try exec("UPDATE session_model_usage SET model = 'k3.1-pro' WHERE session_id = 's2'")
            try expect(TokenAggregator.scanHermes(into: &hermesModels, at: sqlitePath), "Hermes model switch scan failed")
            try expect(hermesModels.hermes?.days[todayKey] == [40, 3]
                       && hermesModels.hermes?.modelDays[todayKey]?["k3.1-pro"] == [40, 3]
                       && hermesModels.hermes?.modelDays[todayKey]?["k3-256k"] == nil,
                       "Hermes model switch double-counted or retained stale model usage")
            // 断言 4（Hermes 差分）：行快照携带缓存列，新增/续写/删除 diff 语义下 cache 累加正确；
            // input（含缓存）与 output 既有口径零改动（红线）。
            try exec("DELETE FROM session_model_usage WHERE session_id IN ('s1', 's2')")
            try exec("INSERT INTO session_model_usage VALUES ('c1', 'k3.1-pro', 'p', 'https://api.kimi.com/coding', '', 'main', 10, 1, 20, 0, \(nowSeconds))")
            try exec("INSERT INTO session_model_usage VALUES ('c2', 'k3-256k', 'p', 'https://api.kimi.com/coding', '', 'main', 5, 2, 5, 0, \(nowSeconds))")
            var hermesCacheState = TokenAggregator.ScanState()
            try expect(TokenAggregator.scanHermes(into: &hermesCacheState, at: sqlitePath), "Hermes cache initial scan failed")
            try expect(hermesCacheState.hermes?.days[todayKey] == [40, 3]
                       && hermesCacheState.hermes?.modelDays[todayKey]?["k3.1-pro"] == [30, 1],
                       "Hermes cache backfill changed existing input accounting")
            try expect(hermesCacheState.hermes?.cacheModelDays[todayKey]?["k3.1-pro"] == [20, 0]
                       && hermesCacheState.hermes?.cacheModelDays[todayKey]?["k3-256k"] == [5, 0],
                       "Hermes cache columns did not reach the parallel snapshot")
            try exec("UPDATE session_model_usage SET cache_read_tokens = 25, cache_write_tokens = 4 WHERE session_id = 'c1'")
            try expect(TokenAggregator.scanHermes(into: &hermesCacheState, at: sqlitePath), "Hermes cache delta scan failed")
            try expect(hermesCacheState.hermes?.cacheModelDays[todayKey]?["k3.1-pro"] == [25, 4]
                       && hermesCacheState.hermes?.days[todayKey] == [49, 3],
                       "Hermes cache diff (extend) is wrong")
            try exec("DELETE FROM session_model_usage WHERE session_id = 'c1'")
            try expect(TokenAggregator.scanHermes(into: &hermesCacheState, at: sqlitePath), "Hermes cache delete scan failed")
            try expect(hermesCacheState.hermes?.cacheModelDays[todayKey]?["k3.1-pro"] == nil
                       && hermesCacheState.hermes?.cacheModelDays[todayKey]?["k3-256k"] == [5, 0],
                       "deleted Hermes row left stale cache contributions")

            // 更新检查：Release 版本号比较（v 前缀与 describe/dirty 尾巴剥离、逐段数值、短侧补 0、无法解析不提示）
            for invalid in ["v1..3", "v1.3.", "v1.3-", "v+1.3", "1", "v.1.3", "V1.3", " 1.3"] {
                try expect(UpdateCheck.normalized(invalid) == nil, "updater cannot install from malformed version")
            }
            try expect(!UpdateCheck.isOutdated(local: "v1.0.1", remote: "v1.0.1"), "same release flagged outdated")
            try expect(UpdateCheck.isOutdated(local: "v1.0.0-1-g95952a1", remote: "v1.0.1"), "newer release not detected")
            try expect(!UpdateCheck.isOutdated(local: "v1.0.1", remote: "v1.0.0"), "older release flagged outdated")
            try expect(UpdateCheck.isOutdated(local: "v1.9", remote: "v1.10"), "segments compared as numbers, not strings")
            try expect(!UpdateCheck.isOutdated(local: "v1.10", remote: "v1.9"), "segments compared as numbers, not strings")
            try expect(!UpdateCheck.isOutdated(local: "v1.2", remote: "v1.2.0"), "shorter version not zero-padded")
            try expect(!UpdateCheck.isOutdated(local: "v1.0.0-dirty", remote: "v1.0.0"), "dirty suffix not stripped")
            try expect(UpdateCheck.isOutdated(local: "v1.0.0", remote: "v1.0.1-beta"), "prerelease suffix not stripped")
            try expect(!UpdateCheck.isOutdated(local: "unknown", remote: "v9.9.9"), "unknown local version flagged outdated")
            try expect(!UpdateCheck.isOutdated(local: "v1.0.0", remote: "unknown"), "unknown remote version flagged outdated")
            try expect(!UpdateCheck.isOutdated(local: "", remote: "v1.0.0"), "empty local version flagged outdated")
            try expect(!UpdateCheck.isOutdated(local: "abc", remote: "1.2"), "non-numeric local version flagged outdated")

            // 更新检查与脚本都只认附件完整的 Release；最新空 Release 不遮挡最近可安装版本
            let completeRelease: [String: Any] = [
                "tag_name": "v1.4.0", "draft": false, "prerelease": false,
                "assets": [["name": "KimiUsage.zip"], ["name": "KimiUsage.zip.sha256"]],
            ]
            let emptyRelease: [String: Any] = [
                "tag_name": "v1.4.1", "draft": false, "prerelease": false, "assets": [],
            ]
            let zipOnlyRelease: [String: Any] = [
                "tag_name": "v1.4.2", "draft": false, "prerelease": false,
                "assets": [["name": "KimiUsage.zip"]],
            ]
            try expect(UpdateCheck.latestDownloadableTag(in: [emptyRelease, completeRelease]) == "v1.4.0",
                       "empty latest release hid downloadable release")
            try expect(UpdateCheck.latestDownloadableTag(in: [zipOnlyRelease]) == nil,
                       "release without SHA256 accepted")
            try expect(UpdateCheck.latestDownloadableTag(in: [emptyRelease]) == nil,
                       "release without assets accepted")
            for malformedTag in ["v9..1", "v9.1-beta", "9", "v9.1.", "v9.1\n"] {
                var invalid = completeRelease
                invalid["tag_name"] = malformedTag
                try expect(UpdateCheck.latestDownloadableTag(in: [invalid, completeRelease]) == "v1.4.0",
                           "app offered a tag rejected by the updater")
            }
            var prerelease = completeRelease
            prerelease["prerelease"] = true
            try expect(UpdateCheck.latestDownloadableTag(in: [prerelease, completeRelease]) == "v1.4.0",
                       "prerelease not skipped")

            try expect(UpdateCheck.displayNotes("   ") == "本版本暂未提供详细更新说明", "empty update notes")
            try expect(UpdateCheck.displayNotes("## 新增\n- **新功能**") == "新增\n• 新功能", "update notes formatting")

            // 月度额度回顾接入回归：临时 root、假 API Key、注入 writer 与 recorder，
            // 不读真实凭据、不联网、不触碰真实 Application Support。
            let historyRoot = root.appendingPathComponent("quota-history", isDirectory: true)
            let atomicHistoryWriter: QuotaCycleStore.Writer = { data, url in
                try AtomicJSONFile.replace(data, at: url.path, mode: 0o600)
            }
            // 生产样本 gate：只用本轮响应自身的合法值构造样本——失败轮、缺字段轮绝不
            // 入账，更不能回读 merged 旧值补样本。
            let requestStartedAt = Date(timeIntervalSince1970: 1_800_000_000)
            let requestReset = requestStartedAt.addingTimeInterval(QuotaPace.monthDuration)
            let observedAt = requestStartedAt.addingTimeInterval(1)
            try expect(QuotaObservation.accepted(requestStartedAt: requestStartedAt, observedAt: observedAt,
                        usedRatio: 0.43, reset: requestReset, error: nil)?.usedPercent == 43,
                       "valid monthly response must yield a 43% sample")
            try expect(QuotaObservation.accepted(requestStartedAt: requestStartedAt, observedAt: observedAt,
                        usedRatio: nil, reset: requestReset, error: nil) == nil,
                       "nil ratio this round must not fall back to old usage values")
            try expect(QuotaObservation.accepted(requestStartedAt: requestStartedAt, observedAt: observedAt,
                        usedRatio: 0.43, reset: nil, error: nil) == nil,
                       "missing reset must not be recorded")
            try expect(QuotaObservation.accepted(requestStartedAt: requestStartedAt, observedAt: observedAt,
                        usedRatio: 0.43, reset: requestReset, error: "401") == nil,
                       "errored round must not be recorded")
            try expect(QuotaObservation.accepted(requestStartedAt: requestStartedAt, observedAt: observedAt,
                        usedRatio: 1.2, reset: requestReset, error: nil) == nil,
                       "out-of-range ratio rejected by the gate")
            try expect(QuotaObservation.accepted(requestStartedAt: requestStartedAt, observedAt: observedAt,
                        usedRatio: .nan, reset: requestReset, error: nil) == nil,
                       "non-finite ratio rejected by the gate")
            func historySample(_ requestOffset: Double, _ observedOffset: Double, _ used: Double) -> QuotaObservation {
                QuotaObservation(requestStartedAt: requestStartedAt.addingTimeInterval(requestOffset),
                                 observedAt: requestStartedAt.addingTimeInterval(observedOffset),
                                 usedPercent: used, resetAt: requestReset)
            }
            let recorder = HistorySnapshotRecorder()
            let historySem = DispatchSemaphore(value: 0)
            let coordinator = QuotaCycleCoordinator(root: historyRoot, writer: atomicHistoryWriter,
                deliver: { snapshot in recorder.append(snapshot); historySem.signal() })
            coordinator.activate(apiKey: "fake-history-key-A", generation: 1)
            try awaitHistoryDelivery(historySem, "activate scope A")
            try expect(recorder.last?.loaded == true, "history scope activation must deliver a loaded snapshot")
            try expect(recorder.last?.current == nil, "a fresh scope starts empty, never fabricated history")
            coordinator.observe(historySample(0, 1, 43), apiKey: "fake-history-key-A", generation: 1)
            try awaitHistoryDelivery(historySem, "first accepted observation")
            try expect(recorder.last?.current?.lastObservedUsedPercent == 43,
                       "accepted 43% sample must reach the UI snapshot")
            // 旧代际拒绝：同 key、上一代的迟到样本被协调器整体拒绝（不 reduce、不交付）。
            let deliveredBeforeStale = recorder.count
            coordinator.observe(historySample(600, 601, 99), apiKey: "fake-history-key-A", generation: 0)
            // FIFO：这次同代际观测的交付证明前面的旧代际样本已被处理且无交付。
            coordinator.observe(historySample(700, 701, 44), apiKey: "fake-history-key-A", generation: 1)
            try awaitHistoryDelivery(historySem, "same-generation observation after stale one")
            try expect(recorder.count == deliveredBeforeStale + 1,
                       "stale-generation sample must be rejected without any delivery")
            try expect(recorder.last?.current?.lastObservedUsedPercent == 44,
                       "stale sample must not pollute the re-activated scope's current cycle")
            // A/B key 不串历史：切到 B 是空分区；同 root 重启后加载 A 仍只见 A 的数据。
            coordinator.activate(apiKey: "fake-history-key-B", generation: 2)
            try awaitHistoryDelivery(historySem, "switch to scope B")
            try expect(recorder.last?.current == nil && recorder.last?.loaded == true,
                       "scope B must start from its own empty partition")
            let restartedRecorder = HistorySnapshotRecorder()
            let restartedSem = DispatchSemaphore(value: 0)
            let restarted = QuotaCycleCoordinator(root: historyRoot, writer: atomicHistoryWriter,
                deliver: { snapshot in restartedRecorder.append(snapshot); restartedSem.signal() })
            restarted.activate(apiKey: "fake-history-key-A", generation: 3)
            try awaitHistoryDelivery(restartedSem, "restart reloads scope A")
            try expect(restartedRecorder.last?.current?.lastObservedUsedPercent == 44,
                       "scope A history survives a coordinator restart without scope B data")
            // 预览快照是纯内存固定数据：预览不创建协调器、不读凭据、不依赖真实时钟。
            try expect(QuotaCycleSnapshot.previewFixture.recordCount >= 6,
                       "preview fixture must offer at least six cycles from a fixed snapshot")
            try expect(QuotaCycleSnapshot.inactive.loaded == false,
                       "inactive snapshot must render the neutral placeholder state")

            // 竞态回归：旧代际快照在「AppDelegate 已同步切到新作用域」之后才执行时，
            // 生产 guard 必须丢弃它，不得覆盖新 UI。用被闸门卡住的模拟主队列确定性复现
            // 乱序窗口（不靠 sleep）：A(gen1) 快照已入队未执行 → 同步切到 gen2 → 放行。
            let raceRoot = root.appendingPathComponent("quota-history-race", isDirectory: true)
            let mainSim = DispatchQueue(label: "KimiUsage-self-test.main-sim")
            let raceGate = DispatchSemaphore(value: 0)
            mainSim.async { raceGate.wait() }   // 卡住模拟主队列，制造「入队后、执行前」窗口
            let genLock = NSLock()
            var currentGen = 1
            var applied = 0
            var uiSnapshot = QuotaCycleSnapshot.inactive
            let appliedSem = DispatchSemaphore(value: 0)
            let raceRecorder = HistorySnapshotRecorder()
            let raceSem = DispatchSemaphore(value: 0)
            let raceCoordinator = QuotaCycleCoordinator(root: raceRoot, writer: atomicHistoryWriter,
                deliver: { snapshot in
                    raceRecorder.append(snapshot); raceSem.signal()
                    // 复刻 AppDelegate 交付路径：异步 hop 到主队列 + 代际 guard
                    mainSim.async {
                        genLock.lock(); let generation = currentGen; genLock.unlock()
                        if snapshot.generation == generation {
                            uiSnapshot = snapshot
                            applied += 1
                        }
                        appliedSem.signal()
                    }
                })
            raceCoordinator.activate(apiKey: "fake-race-key-A", generation: 1)
            try awaitHistoryDelivery(raceSem, "race: scope A snapshot delivered to the hop queue")
            try expect(raceRecorder.last?.generation == 1, "production snapshots must carry their generation")
            // A 的闭包仍在模拟主队列里等待；此刻 AppDelegate 同步切到新作用域（gen 递增、UI 清空）。
            genLock.lock(); currentGen = 2; genLock.unlock()
            raceGate.signal()
            try awaitHistoryDelivery(appliedSem, "race: stale A closure executed")
            try expect(applied == 0 && uiSnapshot.loaded == false,
                       "stale-generation snapshot delivered after the scope switch must be dropped, not overwrite the UI")
            // 新代际快照正常通过 guard。
            raceCoordinator.activate(apiKey: "fake-race-key-B", generation: 2)
            try awaitHistoryDelivery(raceSem, "race: scope B delivered")
            try awaitHistoryDelivery(appliedSem, "race: scope B applied")
            try expect(applied == 1 && uiSnapshot.loaded == true && uiSnapshot.current == nil,
                       "the current generation's snapshot must apply normally after the stale one is dropped")

            // 悬停面板纯逻辑（Sources/PanelHover.swift）：几何判定（含边缘 inclusive 与桥区）、
            // 转换 token、点击决策、偏好默认值；偏好走内存 backend，绝不读写真实用户偏好
            let hoverIcon = NSRect(x: 100, y: 760, width: 40, height: 24)
            let hoverPanel = NSRect(x: 100, y: 400, width: 320, height: 340)
            let hoverGeo = PanelHoverGeometry(statusItemFrame: hoverIcon, panelFrames: [hoverPanel])
            try expect(!hoverIcon.contains(NSPoint(x: hoverIcon.maxX, y: hoverIcon.maxY)),
                       "对照：NSRect.contains 为半开（右/上边缘不在内）")
            try expect(PanelHoverGeometry.containsInclusive(hoverIcon, NSPoint(x: hoverIcon.maxX, y: hoverIcon.maxY)),
                       "inclusive 判定必须含右/上边缘像素（菜单栏图标常在边缘悬停/点击）")
            try expect(hoverGeo.containsStatusItem(NSPoint(x: hoverIcon.minX, y: hoverIcon.minY)),
                       "图标判定含左/下边缘")
            try expect(!hoverGeo.containsStatusItem(NSPoint(x: hoverIcon.maxX + 1, y: hoverIcon.midY)),
                       "图标判定不外扩")
            try expect(hoverGeo.containsPanel(NSPoint(x: hoverPanel.maxX, y: hoverPanel.maxY)),
                       "面板判定含右/上边缘")
            try expect(hoverGeo.isWithinHoverArea(NSPoint(x: hoverIcon.midX, y: hoverPanel.maxY + 4)),
                       "图标-面板桥区计入保持区")
            try expect(!hoverGeo.isWithinHoverArea(NSPoint(x: hoverIcon.midX, y: hoverPanel.maxY + 10)),
                       "桥区外不保持（面板桥 8pt 与图标桥 8pt 之间的死区）")
            try expect(!hoverGeo.isWithinHoverArea(NSPoint(x: 0, y: 0)), "远离区域不保持")
            let hoverGeoNoPanel = PanelHoverGeometry(statusItemFrame: hoverIcon, panelFrames: [])
            try expect(hoverGeoNoPanel.isWithinHoverArea(NSPoint(x: hoverIcon.minX - 5, y: hoverIcon.midY)),
                       "无面板时图标周围桥区仍保持")
            try expect(!hoverGeoNoPanel.isWithinHoverArea(NSPoint(x: hoverIcon.minX - 20, y: hoverIcon.midY)),
                       "无面板时远离图标不保持")
            try expect(PanelHoverGeometry(statusItemFrame: nil, panelFrames: []).isWithinHoverArea(NSPoint(x: 0, y: 0)) == false,
                       "无图标无面板时处处不保持")

            var hoverIntent = PanelHoverIntent()
            let hoverToken1 = hoverIntent.begin(.show)
            try expect(hoverIntent.consume(hoverToken1), "首次触发应生效")
            try expect(!hoverIntent.consume(hoverToken1), "同 token 二次触发须被丢弃")
            let hoverToken2 = hoverIntent.begin(.hide)
            hoverIntent.cancel()
            try expect(!hoverIntent.consume(hoverToken2), "取消后的触发须被丢弃")
            let hoverToken3 = hoverIntent.begin(.show)
            _ = hoverIntent.begin(.hide)
            try expect(!hoverIntent.consume(hoverToken3), "被新转换顶替的旧 token 须失效")

            try expect(panelHoverClickOutcome(isShown: false, presentedByHover: false) == .present, "未打开点击=打开")
            try expect(panelHoverClickOutcome(isShown: true, presentedByHover: false) == .close, "普通常开点击=关闭")
            try expect(panelHoverClickOutcome(isShown: true, presentedByHover: true) == .pin, "hover 打开首次点击=固定常开")

            // 菜单段已启用内存 backend；此处重置为干净内存态后验证缺省/落盘语义
            _ = PanelHoverPreference.beginMemoryOverride()
            try expect(PanelHoverPreference.load(), "悬停偏好缺省必须为开")
            try expect(!PanelHoverPreference.hasValueForTest, "悬停偏好缺省态不应有存储值")
            PanelHoverPreference.save(false)
            try expect(!PanelHoverPreference.load(), "悬停偏好写入后须如实读取")
            try expect(PanelHoverPreference.hasValueForTest, "悬停偏好保存后应有存储值")

            // 悬停接线契约：与生产 applicationDidFinishLaunching 直调同一 installPanelHover，
            // 离线断言装配齐全与翻转落盘——误删任一闭包赋值（面板内点击 pin / 关闭复位 /
            // 菜单勾选态 / 菜单翻转）在此失败。重新置干净内存态保证「缺省开 → 生产缺省启用」。
            // 真实 monitor → onPanelBodyClick 链路由 --visual-preview-hover-test 第 7 步
            // （合成面板内 mouseDown 走 NSApp.sendEvent）端到端覆盖。
            _ = PanelHoverPreference.beginMemoryOverride()
            let hoverDelegate = AppDelegate()
            hoverDelegate.installPanelHover()
            try expect(hoverDelegate.panelHoverWiringForTest.hover != nil
                       && hoverDelegate.panelHoverWiringForTest.hover?.isEnabled == true,
                       "悬停控制器装配缺失或缺省（无存储值）未启用")
            try expect(hoverDelegate.panelHoverWiringForTest.panel.onPanelBodyClick != nil,
                       "面板内点击 pin 接线缺失")
            try expect(hoverDelegate.panelHoverWiringForTest.panel.onClose != nil,
                       "面板关闭复位接线缺失")
            try expect(hoverDelegate.panelHoverWiringForTest.panel.hoverPanelMenuStateProvider?() == true,
                       "菜单勾选态接线缺失或缺省非开")
            try expect(hoverDelegate.panelHoverWiringForTest.panel.hoverPanelToggleHandler != nil,
                       "菜单翻转接线缺失")
            // 翻转契约：走生产 toggleHoverPanel（控制器为准 + 内存 backend 落盘），二次翻转恢复
            hoverDelegate.panelHoverWiringForTest.panel.hoverPanelToggleHandler?()
            try expect(hoverDelegate.panelHoverWiringForTest.hover?.isEnabled == false
                       && !PanelHoverPreference.load(),
                       "开关翻转未生效或未落盘")
            hoverDelegate.panelHoverWiringForTest.panel.hoverPanelToggleHandler?()
            try expect(hoverDelegate.panelHoverWiringForTest.hover?.isEnabled == true
                       && PanelHoverPreference.load(),
                       "二次翻转未恢复")

            // 开机自启默认开（plist 真值 + 显式关闭记忆）：纯决策三态，不触碰真实 LaunchAgent
            try expect(LoginItemDecision.optedOutDefaultsKey == "login.item.optedOut", "自启 opt-out 键名锁定")
            try expect(!LoginItemDecision.autoInstallNeeded(plistExists: true, optedOut: false),
                       "plist 已存在不得重装")
            try expect(!LoginItemDecision.autoInstallNeeded(plistExists: true, optedOut: true),
                       "plist 存在时 opt-out 不参与判定")
            try expect(LoginItemDecision.autoInstallNeeded(plistExists: false, optedOut: false),
                       "缺失且从未显式关闭 → 自动安装（默认开）")
            try expect(!LoginItemDecision.autoInstallNeeded(plistExists: false, optedOut: true),
                       "显式关闭过 → 尊重用户不重装")

            // launchd 托管判定签名表（2026-11-22 真机实测：部署 agent 实例与 open -n 探针
            // 进程对照；ppid 两条路径同为 1 不可区分，故按 XPC_SERVICE_NAME 精确判定）
            try expect(LoginItemDecision.isLaunchdManaged(
                   xpcServiceName: "com.local.kimi-usage", label: "com.local.kimi-usage"),
                   "agent job 拉起签名（XPC_SERVICE_NAME=label）必须判为托管")
            try expect(!LoginItemDecision.isLaunchdManaged(
                   xpcServiceName: "application.com.local.kimi-usage.232905464.232905469.8319514A-0EC2-446B-B2C3-34116E9E36C7",
                   label: "com.local.kimi-usage"),
                   "LaunchServices（open/Finder）拉起签名不得判为托管（防 bootstrap 双开）")
            try expect(!LoginItemDecision.isLaunchdManaged(
                   xpcServiceName: nil, label: "com.local.kimi-usage"),
                   "终端直启（无 XPC_SERVICE_NAME）不得判为托管")
            try expect(!LoginItemDecision.isLaunchdManaged(
                   xpcServiceName: "application.com.local.other.1", label: "com.local.kimi-usage"),
                   "其他应用的 LaunchServices 签名不得判为托管")

            // 自启接线契约：··· 菜单勾选态与 plist 真值同源（只锁同源不锁开合，测试不依赖
            // 机器自启状态）；翻转闭包接生产 onToggleLogin——launchctl/plist 操作绝不进
            // 测试，翻转行为正确性留人工验收，这里只断言装配存在。
            try expect(hoverDelegate.panelHoverWiringForTest.panel.loginItemMenuStateProvider != nil,
                       "面板设置菜单自启勾选态接线缺失")
            try expect(hoverDelegate.panelHoverWiringForTest.panel.loginItemToggleHandler != nil,
                       "面板设置菜单自启翻转接线缺失")
            let loginWiring = hoverDelegate.loginItemWiringForTest
            try expect(loginWiring.menuState == loginWiring.plistExists,
                       "自启菜单勾选态必须与 plist 真值同源")

            // ===== 稳定性与性能优化回归（日期/并发/月度备援新鲜度/扫描裁剪/单趟分区/LaunchAgents目录）=====
            // 1) dayString 非公历日历与时区感知 + 并发 dayString / ISO.parse 线程安全
            let utcTZ = TimeZone(secondsFromGMT: 0)!
            let shanghaiTZ = TimeZone(identifier: "Asia/Shanghai")!
            var buddhistShanghai = Calendar(identifier: .buddhist)
            buddhistShanghai.timeZone = shanghaiTZ
            var japaneseUTC = Calendar(identifier: .japanese)
            japaneseUTC.timeZone = utcTZ
            // 2026-11-24T17:30:00Z = UTC 2026-11-24 / Asia/Shanghai 2026-11-25
            let tzProbeDate = ISO.parse("2026-11-24T17:30:00Z")!
            try expect(TokenAggregator.dayString(from: tzProbeDate, calendar: buddhistShanghai) == "2026-11-25",
                       "Buddhist calendar must still emit canonical Gregorian yyyy-MM-dd in Shanghai timezone")
            try expect(TokenAggregator.dayString(from: tzProbeDate, calendar: japaneseUTC) == "2026-11-24",
                       "Japanese calendar must still emit canonical Gregorian yyyy-MM-dd in UTC timezone")
            try expect(TokenAggregator.dayKey(0, from: tzProbeDate, calendar: buddhistShanghai) == "2026-11-25"
                       && TokenAggregator.dayKey(-1, from: tzProbeDate, calendar: buddhistShanghai) == "2026-11-24",
                       "dayKey must emit canonical Gregorian yyyy-MM-dd under non-Gregorian calendars")
            let concLock = NSLock()
            var concFailures = 0
            DispatchQueue.concurrentPerform(iterations: 64) { i in
                let parsedFrac = ISO.parse("2026-11-25T02:40:46.123Z")
                let parsedPlain = ISO.parse("2026-11-24T17:30:00Z")
                var calA = Calendar(identifier: .buddhist); calA.timeZone = shanghaiTZ
                var calB = Calendar(identifier: .gregorian); calB.timeZone = utcTZ
                let ok = parsedFrac != nil && parsedPlain != nil
                    && TokenAggregator.dayString(from: parsedPlain!, calendar: calA) == "2026-11-25"
                    && TokenAggregator.dayString(from: parsedPlain!, calendar: calB) == "2026-11-24"
                    && (i % 2 == 0
                        ? TokenAggregator.dayString(from: parsedFrac!, calendar: calB) == "2026-11-25"
                        : TokenAggregator.dayKey(-1, from: parsedFrac!, calendar: calB) == "2026-11-24")
                if !ok {
                    concLock.lock(); concFailures += 1; concLock.unlock()
                }
            }
            try expect(concFailures == 0, "concurrent ISO.parse / TokenAggregator.dayString failed \(concFailures) times")

            // 月度备援与上次观测时间。一次请求的 Code 响应决定余额与到期时间，Web 不覆盖它。
            let fbPrev = Date(timeIntervalSince1970: 1_800_000_000)
            let fbNow = fbPrev.addingTimeInterval(900)
            let fbReset = fbNow.addingTimeInterval(86400)
            var monthly = UsageData()
            var direct = UsageData()
            direct.applyCodeUsage(UsageData(monthUsed: 0.4, monthReset: fbReset), at: fbPrev)
            direct.applyMonthUsage(UsageData(monthError: "未登录"))
            monthly.acceptMonth(direct, includeWeb: true)
            try expect(monthly.monthSource == .code && monthly.monthObservedAt == fbPrev
                       && monthly.monthError == nil, "Code month lost without a Web login")
            var failed = UsageData()
            failed.applyCodeUsage(UsageData(monthError: "HTTP 500"))
            monthly.acceptMonth(failed, includeWeb: false)
            try expect(monthly.monthError == "HTTP 500" && monthly.monthUsed == 0.4
                       && monthly.monthObservedAt == fbPrev, "offline quota advanced last success or lost display")
            var differentCycle = failed
            differentCycle.applyMonthUsage(UsageData(monthUsed: 0.8, monthReset: fbReset.addingTimeInterval(60)), at: fbNow)
            monthly.acceptMonth(differentCycle, includeWeb: true)
            try expect(monthly.monthError != nil && monthly.monthSource == .code && monthly.monthObservedAt == fbPrev,
                       "unmatched subscription period was merged")
            var backup = failed
            backup.applyMonthUsage(UsageData(monthUsed: 0.42, monthReset: fbReset.addingTimeInterval(0.91)), at: fbNow)
            monthly.acceptMonth(backup, includeWeb: true)
            monthly.acceptMonth(failed, includeWeb: false)
            try expect(monthly.monthUsed == 0.42 && monthly.monthSource == .web && monthly.monthError == nil
                       && monthly.monthObservedAt == fbNow, "Web fallback rejected or timestamp advanced on a fast tick")

            monthly.acceptMonth(differentCycle, includeWeb: true)
            try expect(monthly.monthError != nil && monthly.monthUsed == 0.42 && monthly.lastCodeMonthReset == fbReset,
                       "a second Web fallback dropped the original Code period")
            monthly.clearAccountData()
            try expect(monthly.lastCodeMonthReset == nil, "Code period leaked across accounts")
            try expect(UsageNumber.remaining(0.5, reset: fbNow, now: fbNow) == nil &&
                       UsageNumber.remaining(0.5, reset: nil, now: fbNow) == 0.5, "elapsed quota reused by diagnostics")

            // 3) 未变文件过期日键裁剪（含二次扫描零写盘）、Hermes 卸载后 rowCacheDays 裁剪与单趟分区等价性
            let pruneRoot = root.appendingPathComponent("unchanged-prune").path
            try FileManager.default.createDirectory(atPath: pruneRoot, withIntermediateDirectories: true)
            let pruneFile = pruneRoot + "/session.jsonl"
            try (try jsonLine(usageRecord) + "\n").write(toFile: pruneFile, atomically: true, encoding: .utf8)
            var pruneScanState = TokenAggregator.ScanState()
            _ = TokenAggregator.scan(roots: [pruneRoot], kimiOnly: true, into: &pruneScanState.cli)
            let pruneKey = try {
                guard let k = pruneScanState.cli.keys.first else {
                    throw Failure(description: "prune fixture file was not scanned")
                }
                return k
            }()
            pruneScanState.cli[pruneKey]?.days["2020-01-01"] = [50, 5]
            pruneScanState.cli[pruneKey]?.modelDays["2020-01-01"] = ["k3.1-pro": [50, 5]]
            pruneScanState.cli[pruneKey]?.cacheDays["2020-01-01"] = ["k3.1-pro": [20, 1]]
            _ = TokenAggregator.scan(roots: [pruneRoot], kimiOnly: true, into: &pruneScanState.cli)
            try expect(pruneScanState.cli[pruneKey]?.days["2020-01-01"] == nil
                       && pruneScanState.cli[pruneKey]?.modelDays["2020-01-01"] == nil
                       && pruneScanState.cli[pruneKey]?.cacheDays["2020-01-01"] == nil
                       && pruneScanState.cli[pruneKey]?.modelDays[modelDayKey]?["k3.1-pro"] == [35, 2],
                       "unchanged-file fast path must prune stale days/modelDays/cacheDays while retaining live day")
            let pruneCachePath = root.appendingPathComponent("prune-scan-state.json").path
            let pruneWrite1 = try ScanStateFile.writeIfChanged(try ScanStateFile.encoded(pruneScanState), to: pruneCachePath)
            try expect(pruneWrite1 == true, "initial prune scan state write should persist")
            _ = TokenAggregator.scan(roots: [pruneRoot], kimiOnly: true, into: &pruneScanState.cli)
            let pruneWrite2 = try ScanStateFile.writeIfChanged(try ScanStateFile.encoded(pruneScanState), to: pruneCachePath)
            try expect(pruneWrite2 == false,
                       "subsequent unchanged scan with no stale keys must keep writeIfChanged a zero-write no-op")

            var uninstalledHermes = TokenAggregator.HermesState()
            let hRowKey = "sess-1|kimi-code/k3.1-pro|kimi|https://api.kimi.com|coding|task"
            uninstalledHermes.rows[hRowKey] = [100, 10]
            uninstalledHermes.rowCache[hRowKey] = [60, 5]
            uninstalledHermes.rowDays[hRowKey] = ["2020-01-01": [40, 4], modelDayKey: [60, 6]]
            uninstalledHermes.rowCacheDays[hRowKey] = ["2020-01-01": [20, 2], modelDayKey: [40, 3]]
            uninstalledHermes.pruneDays(cutoffKey: modelDayKey)
            try expect(uninstalledHermes.rowDays[hRowKey]?["2020-01-01"] == nil
                       && uninstalledHermes.rowCacheDays[hRowKey]?["2020-01-01"] == nil
                       && uninstalledHermes.rowDays[hRowKey]?[modelDayKey] == [60, 6]
                       && uninstalledHermes.rowCacheDays[hRowKey]?[modelDayKey] == [40, 3]
                       && uninstalledHermes.cacheModelDays["2020-01-01"] == nil
                       && uninstalledHermes.cacheModelDays[modelDayKey]?["k3.1-pro"] == [40, 3]
                       && uninstalledHermes.rows[hRowKey] == [100, 10]
                       && uninstalledHermes.rowCache[hRowKey] == [60, 5],
                       "uninstalled Hermes pruning must drop expired rowDays and rowCacheDays while preserving cumulative rows")

            let partRootA = root.appendingPathComponent("part-cli").path
            let partRootB = root.appendingPathComponent("part-proma").path
            try FileManager.default.createDirectory(atPath: partRootA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: partRootB, withIntermediateDirectories: true)
            let realPartA = TokenAggregator.realPath(partRootA)
            let realPartB = TokenAggregator.realPath(partRootB)
            var partFileA = TokenAggregator.FileScanState()
            partFileA.modelDays = [modelDayKey: ["kimi-code/k3.1-pro": [100, 10], "k3-256k": [20, 2]]]
            partFileA.cacheDays = [modelDayKey: ["kimi-code/k3.1-pro": [80, 5]]]
            var partFileB = TokenAggregator.FileScanState()
            partFileB.modelDays = [modelDayKey: ["k3.1-pro": [50, 5]]]
            partFileB.cacheDays = [modelDayKey: ["k3.1-pro": [30, 3]]]
            let partFiles: [String: TokenAggregator.FileScanState] = [
                realPartA + "/a.jsonl": partFileA,
                realPartB + "/b.jsonl": partFileB
            ]
            let partitioned = TokenAggregator.partitionFileDays(partFiles, partitions: [
                (id: .cli, roots: [partRootA]),
                (id: .proma, roots: [partRootB])
            ])
            try expect(partitioned.allModelDays == TokenAggregator.modelDays(from: partFiles)
                       && partitioned.toolModelDays[.cli] == TokenAggregator.toolModelDays(partFiles, under: [partRootA])
                       && partitioned.toolCacheDays[.cli] == TokenAggregator.toolCacheDays(partFiles, under: [partRootA])
                       && partitioned.toolModelDays[.proma] == TokenAggregator.toolModelDays(partFiles, under: [partRootB])
                       && partitioned.toolCacheDays[.proma] == TokenAggregator.toolCacheDays(partFiles, under: [partRootB]),
                       "single-pass partitionFileDays must match toolModelDays / toolCacheDays / modelDays exactly")

            // 4) LaunchAgents 父目录缺失时自动创建并原子写入有效 XML plist（仅使用临时路径）
            let missingAgentDir = root.appendingPathComponent("missing-home/Library/LaunchAgents", isDirectory: true)
            let tempAgentPlist = missingAgentDir.appendingPathComponent("com.local.kimi-usage.plist").path
            try expect(!FileManager.default.fileExists(atPath: missingAgentDir.path),
                       "temp LaunchAgents parent directory must not exist before test")
            try LaunchAgentFiles.writePlist([
                "Label": "com.local.kimi-usage",
                "ProgramArguments": ["/tmp/fake-kimi-usage"],
                "RunAtLoad": true,
                "KeepAlive": ["SuccessfulExit": false]
            ], to: tempAgentPlist)
            try expect(FileManager.default.fileExists(atPath: tempAgentPlist),
                       "LaunchAgentFiles.writePlist must create missing parent directory and write plist")
            let writtenPlistData = try Data(contentsOf: URL(fileURLWithPath: tempAgentPlist))
            let decodedPlist = try PropertyListSerialization.propertyList(from: writtenPlistData, format: nil) as? [String: Any]
            try expect(decodedPlist?["Label"] as? String == "com.local.kimi-usage"
                       && (decodedPlist?["ProgramArguments"] as? [String]) == ["/tmp/fake-kimi-usage"],
                       "LaunchAgentFiles.writePlist output must decode as a valid property list")

            print("KimiUsage --self-test: PASS (strict quota parsing, per-window partial success, Kimi Work/Kimi Code/Proma dedup, Godwit/Power Tools/Nowledge Mem snapshot accounting, ZCode/Hermes sqlite accounting with uninstall cache retention, parallel cache-days aggregation for the cache hit card across Work/CLI/Proma/Claude/Hermes/ZCode with failure fallback, refresh gate/schedule, account scope switching/logout/read failure/own rotation/in-flight isolation, credential merge/permissions/failure, kimi account line parsing, cache no-op, update check release version compare/assets, status write dedup/heartbeat, first-scan daily coverage, menu bar 10pt pixel render/reset-elapsed invalidation/six-tier pace color with lastOK-aligned reference, quota structural dots/allowance/hover-focus/reset presentation, fetcher transport single-flight/401-retry-once, panel background style parse/persist/menu/degradation/reduce-force/no-rebuild, six-card layout registration/legacy migration/cache row building, quota history sample gate/coordinator scope/generation isolation/preview fixture, panel hover geometry/intent/click-outcome/preference/wiring, login item default-on decision/wiring, thread-safe dayString/ISO.parse, month fallback freshness, unchanged-file stale-day pruning, single-pass file partitioning, LaunchAgent parent-dir creation)")
            return 0
        } catch {
            fputs("KimiUsage --self-test: FAIL: \(error)\n", stderr)
            return 1
        }
    }
}
