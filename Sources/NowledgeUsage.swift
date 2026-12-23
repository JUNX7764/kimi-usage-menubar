import Foundation
import Darwin

/// Nowledge Mem 只读内置任务账本。导入的会话仍归原工具，不能再计一次。
enum NowledgeUsageReader {
    private typealias A = TokenAggregator
    static let relativePath = "/Library/Application Support/co.nowledge.mem.desktop/builtin_agents/state/token_usage.jsonl"
    private static let sources: Set<String> = [
        "identity_extraction", "knowledge_agent", "decision", "ai_now", "ai_now_history_checkpoint"
    ]

    struct Fingerprint: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let modifiedSeconds, modifiedNanoseconds, changedSeconds, changedNanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    struct Snapshot: Codable, Equatable {
        let fingerprint: Fingerprint
        let timeZone: String
        let sampleDay: String
        var models: TokenAggregator.ModelDays = [:]
        var unreported: [String: Int64] = [:]
    }

    private struct Entry: Decodable {
        let ts: String
        let src, model, kind: String?
        let input, output, count: Int64?

        // 先按来源和模型过滤。明确无关的导入行不需要满足本地任务的时间、用量格式。
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            src = try values.decodeIfPresent(String.self, forKey: .src)
            if let src, !sources.contains(src) {
                throw Excluded.unrelated
            }
            kind = try values.decodeIfPresent(String.self, forKey: .kind)
            var raw = try values.decodeIfPresent(String.self, forKey: .model)?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            if raw.hasPrefix("subscription:") { raw = String(raw.dropFirst("subscription:".count)) }
            model = A.clientModel(raw)
            if model == nil && !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw Excluded.unrelated
            }
            ts = try values.decode(String.self, forKey: .ts)
            input = try values.decodeIfPresent(Int64.self, forKey: .input)
            output = try values.decodeIfPresent(Int64.self, forKey: .output)
            count = try values.decodeIfPresent(Int64.self, forKey: .count)
        }

        enum Excluded: Error { case unrelated }

        enum CodingKeys: String, CodingKey {
            case ts, src, model, kind, count
            case input = "in"
            case output = "out"
        }
    }

    static func read(home: String, saved: inout Snapshot?, now: Date) -> TokenAggregator.ClientRead? {
        let path = home + relativePath
        let calendar = Calendar.current
        let today = A.dayString(from: now, calendar: calendar)
        let oldest = A.windowCutoffs(now: now, calendar: calendar).d30
        let zone = calendar.timeZone.identifier
        if let previous = saved, previous.timeZone != zone || previous.sampleDay < oldest {
            saved = nil // 不将不同时区的旧日桶当作当前本地日，也不永久保留消失的来源。
        }
        func result(_ snapshot: Snapshot?, ok: Bool, installed: Bool = true) -> A.ClientRead {
            let tool = A.ToolStats(id: .nowledge, modelDays: snapshot?.models ?? [:], installed: installed,
                                   ok: ok, unreportedByDay: snapshot?.unreported ?? [:])
            // 账本没有缓存字段：输入也不能进入命中率分母。
            return A.ClientRead(tool: tool, cache: nil)
        }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        let absent = fd < 0 && errno == ENOENT
        if let previous = saved, previous.sampleDay != today {
            saved?.models = previous.models.filter { $0.key >= oldest && $0.key <= today }
            saved?.unreported = previous.unreported.filter { $0.key >= oldest && $0.key <= today }
        }
        if absent {
            guard let saved, !saved.models.isEmpty || !saved.unreported.isEmpty else { return nil }
            // 目录仍在时账本可能正轮换；客户端整个状态目录消失才按卸载处理。
            var directory = stat()
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
            if lstat(parent, &directory) < 0 && errno == ENOENT { return result(saved, ok: true, installed: false) }
        }
        guard fd >= 0 else { return result(saved, ok: false) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0, info.st_size <= 256 * 1024 * 1024 else { return result(saved, ok: false) }
        let fingerprint = Fingerprint(info)
        if saved?.fingerprint == fingerprint && saved?.sampleDay == today { return result(saved, ok: true) }

        // 文件可能被轮换或原位重写。只在完整读完且路径仍指向同一版本时替换快照。
        var next = Snapshot(fingerprint: fingerprint, timeZone: zone, sampleDay: today)
        guard readLines(file, oldest: oldest, calendar: calendar, into: &next),
              fstat(fd, &info) == 0, Fingerprint(info) == fingerprint,
              lstat(path, &info) == 0, Fingerprint(info) == fingerprint else { return result(saved, ok: false) }
        saved = next
        return result(next, ok: true)
    }

    private static func readLines(_ file: FileHandle, oldest: String, calendar: Calendar,
                                  into snapshot: inout Snapshot) -> Bool {
        let decoder = JSONDecoder()
        let maxLine = 32 * 1024
        var remaining = Int(snapshot.fingerprint.size)
        var pending = Data()
        var complete = false
        while remaining > 0 {
            guard let chunk = try? file.read(upToCount: min(256 * 1024, remaining)), !chunk.isEmpty else { return false }
            remaining -= chunk.count
            pending.append(chunk)
            var start = pending.startIndex
            while start < pending.endIndex, let end = pending[start...].firstIndex(of: 0x0A) {
                guard end - start <= maxLine else { return false }
                let line = pending[start..<end]
                start = pending.index(after: end)
                if line.isEmpty { continue }
                do {
                    let entry = try decoder.decode(Entry.self, from: line)
                    guard add(entry, oldest: oldest, calendar: calendar, into: &snapshot) else { return false }
                } catch Entry.Excluded.unrelated {
                    // 已识别的外部来源和其他模型不贡献 Token 或缺报次数。
                } catch { return false }
                complete = true
            }
            pending = Data(pending[start...])
            guard pending.count <= maxLine else { return false }
        }
        // 只有换行才算提交；如果第一行都没写完，保留上次快照。
        return pending.isEmpty || complete
    }

    private static func add(_ entry: Entry, oldest: String, calendar: Calendar,
                            into snapshot: inout Snapshot) -> Bool {
        // missing_usage 是账本自身的汇总事件，可没有 src；显式的外部来源一律排除。
        let missing = entry.kind == "missing_usage"
        guard entry.src.map(sources.contains) ?? missing else { return true }
        guard entry.kind == nil || missing, let time = ISO.parse(entry.ts) else { return false }
        let day = A.dayString(from: time, calendar: calendar)
        guard day >= oldest && day <= snapshot.sampleDay else { return true }
        let model = entry.model
        guard (entry.input ?? 0) >= 0, (entry.output ?? 0) >= 0 else { return false }
        guard !missing, let model, let input = entry.input, let output = entry.output else {
            // 普通调用缺字段记一次；汇总行必须有明确的正数，坏行不能覆盖上次快照。
            guard let count = missing ? entry.count : 1, count > 0 else { return false }
            let (sum, overflow) = snapshot.unreported[day, default: 0].addingReportingOverflow(count)
            guard !overflow else { return false }
            snapshot.unreported[day] = sum
            return true
        }
        guard input > 0 || output > 0 else { return true }
        snapshot.models[day, default: [:]][model, default: [0, 0]][0] += Double(input)
        snapshot.models[day, default: [:]][model, default: [0, 0]][1] += Double(output)
        return true
    }
}

extension TokenAggregator.ToolStats {
    /// 未知模型的调用只说明账本缺报，不代表 Kimi 用量。
    func unreportedCalls(now: Date) -> [Int64] {
        let today = TokenAggregator.dayString(from: now)
        let cutoffs = TokenAggregator.windowCutoffs(now: now)
        return [today, cutoffs.d7, cutoffs.d30].map { start in
            unreportedByDay.reduce(Int64(0)) { total, pair in
                guard pair.key >= start && pair.key <= today else { return total }
                let (sum, overflow) = total.addingReportingOverflow(pair.value)
                return overflow ? Int64.max : sum
            }
        }
    }
}

extension KimiOfflineRegression {
    static func testNowledgeUsage(root: URL) throws {
        typealias A = TokenAggregator
        func check(_ condition: Bool, _ message: String) throws {
            if !condition { throw Failure(description: "Nowledge Mem: \(message)") }
        }
        let home = root.appendingPathComponent("nowledge-fixture").path
        let ledger = URL(fileURLWithPath: home + NowledgeUsageReader.relativePath)
        try FileManager.default.createDirectory(at: ledger.deletingLastPathComponent(), withIntermediateDirectories: true)
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_794_300_000))
        let now = start.addingTimeInterval(15 * 3600)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func stamp(_ offset: Int, seconds: Double = 5) -> String {
            iso.string(from: calendar.date(byAdding: .day, value: offset, to: start)!.addingTimeInterval(seconds))
        }
        func usage(_ day: Int, _ model: String, _ input: Int, _ output: Int,
                   _ source: String = "knowledge_agent", seconds: Double = 5) -> String {
            """
            {"ts":"\(stamp(day, seconds: seconds))","src":"\(source)","model":"\(model)","in":\(input),"out":\(output),"task_id":"private-task"}
            """
        }
        var state = A.ScanState()
        func read(at date: Date = now) -> A.ClientRead? {
            A.readClients(home: home, state: &state, cutoff: date.addingTimeInterval(-31 * 86400), now: date)
                .first { $0.tool.id == .nowledge }
        }
        try check(read() == nil, "absent ledger should not cause a scan error")
        let rows = [
            usage(0, "subscription:kimi-code/K3", 12, 3), usage(0, "K3", 9, 2, "identity_extraction"),
            usage(0, "subscription:moonshot-v1-8k", 6, 1, "decision", seconds: -5),
            usage(-6, "kimi-for-coding", 10, 3, "ai_now"), usage(-7, "k3.1-pro", 7, 2, "ai_now_history_checkpoint"),
            usage(-29, "k3", 3, 2), usage(-30, "k3", 500, 50), usage(1, "k3", 100, 10),
            usage(0, "subscription:kimi/gpt-5", 700, 70), usage(0, "K3", 400, 40, "kimi_cli"),
            usage(0, "", 300, 30, "imported"), usage(0, "", 200, 20),
            #"{"src":"imported","in":"non-native","model":123}"#,
            #"{"src":"ai_now","model":"other-model","out":{}}"#,
            #"{"ts":"\#(stamp(0))","src":"decision","model":"k3","in":900}"#,
            #"{"ts":"\#(stamp(0))","kind":"missing_usage","count":3}"#,
            #"{"ts":"\#(stamp(-6))","src":"ai_now","in":90,"out":9}"#,
            #"{"ts":"\#(stamp(-29))","kind":"missing_usage","count":2}"#,
            #"{"ts":"\#(stamp(0))","kind":"missing_usage","src":"imported","count":200}"#,
            usage(0, "k3", 2, 1)
        ]
        var data = Data(rows.joined(separator: "\n").utf8)
        try data.write(to: ledger, options: .atomic)
        guard let first = read() else { throw Failure(description: "Nowledge Mem: ledger not discovered") }
        let windows = first.tool.windows(now: now)
        try check(first.tool.ok && first.cache == nil && first.tool.modelDays.count == 5
                  && [windows.today.total, windows.week.total, windows.month.total] == [26, 46, 60],
                  "local day, 30-day cutoff, built-in sources or cache exclusion")
        try check(windows.today.models.count == 1 && windows.today.models["k3"]?.input == 21
                  && windows.week.models["moonshot-v1-8k"]?.output == 1
                  && first.tool.unreportedCalls(now: now) == [5, 6, 8], "model attribution or missing usage counts")
        var merged: A.ModelDays = [A.dayString(from: now): ["k3": [1, 2]]]
        A.mergeModelDays(into: &merged, from: first.tool.modelDays)
        let month = A.statWindows(merged, now: now).month
        try check(month.total == 63 && month.models.values.reduce(0) { $0 + $1.input + $1.output } == month.total,
                  "model breakdown must sum to the combined total")
        data.append(0x0A)
        try data.write(to: ledger, options: .atomic)
        try check(read()?.tool.windows(now: now).today.total == 29 && read()?.tool.windows(now: now).month.total == 63,
                  "count the completed tail exactly once")
        let encoded = try ScanStateFile.encoded(state)
        let restored = try A.decodedState(encoded)
        try check(restored.nowledge == state.nowledge && !String(decoding: encoded, as: UTF8.self).contains("private-task"),
                  "snapshot round trip or privacy")
        state = restored
        try (data + Data("invalid JSON\n".utf8)).write(to: ledger, options: .atomic)
        let failed = read()
        try check(failed?.tool.ok == false && failed?.cache == nil && state.nowledge == restored.nowledge
                  && failed?.tool.windows(now: now).month.total == 63 && failed?.tool.unreportedCalls(now: now) == [5, 6, 8],
                  "bad line must preserve the last snapshot")
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)!
        let stale = read(at: tomorrow)
        try check(stale?.tool.ok == false && stale?.tool.windows(now: tomorrow).month.total == 58
                  && stale?.tool.unreportedCalls(now: tomorrow) == [0, 5, 6], "stale snapshot did not roll over")
        let replacement = Data((usage(0, "k3", 4, 1) + "\n").utf8)
        try replacement.write(to: ledger, options: .atomic)
        let recovered = read()
        try check(recovered?.tool.ok == true && recovered?.tool.windows(now: now).month.total == 5
                  && recovered?.tool.unreportedByDay.isEmpty == true, "rotation must replace, not append")
        let invalid = #"{"ts":"\#(stamp(0))","kind":"missing_usage"}"# + "\n"
        try Data(invalid.utf8).write(to: ledger, options: .atomic)
        try check(read()?.tool.ok == false && state.nowledge?.models == recovered?.tool.modelDays,
                  "an invalid aggregate count should not replace the snapshot")
        try Data("{".utf8).write(to: ledger, options: .atomic)
        let partial = read()
        try check(partial?.tool.ok == false && partial?.tool.windows(now: now).month.total == 5,
                  "a lone partial line must not wipe previous data")
        try FileManager.default.removeItem(at: ledger)
        try check(read()?.tool.ok == false, "missing ledger inside existing directory must flag a read failure")
        try FileManager.default.removeItem(at: ledger.deletingLastPathComponent())
        let removed = read()
        try check(removed?.tool.installed == false && removed?.tool.ok == true
                  && removed?.tool.windows(now: now).month.total == 5, "uninstall must retain history without scan errors")
    }
}
