import Foundation
import SQLite3

extension TokenAggregator {
    // 两端都是可被改写的累计值。每轮按最新快照替换，不在旧总数上追加。
    struct ClientUsage {
        var models: ModelDays = [:]
        var cache: CacheDays = [:]

        mutating func record(model: String, day: String, input: Int64, output: Int64, cached: Int64) {
            guard input >= 0, output >= 0, input > 0 || output > 0 else { return }
            var counts = models[day]?[model] ?? [0, 0]
            counts[0] += Double(input)
            counts[1] += Double(output)
            models[day, default: [:]][model] = counts
            // 两个来源的 input 已含缓存。异常缓存不应抬高总量。
            if cached > 0 && cached <= input {
                var hits = cache[day]?[model] ?? [0, 0]
                hits[0] += Double(cached)
                cache[day, default: [:]][model] = hits
            }
        }
    }

    struct ClientRead {
        let tool: ToolStats
        let cache: CacheDays?
    }

    static func clientRead(id: ToolID, installed: Bool, cutoffKey: String,
                           saved: inout ModelDays?, read: () -> ClientUsage?) -> ClientRead? {
        let current = installed ? read() : nil
        saved = current?.models ?? saved?.filter { $0.key >= cutoffKey }
        let models = saved ?? [:]
        guard installed || !models.isEmpty else { return nil }
        return ClientRead(tool: ToolStats(id: id, modelDays: models, installed: installed,
                                          ok: !installed || current != nil), cache: current?.cache)
    }

    static func readClients(home: String, state: inout ScanState, cutoff: Date, now: Date) -> [ClientRead] {
        let godwit = home + "/Library/Application Support/Godwit/godwit.db"
        let power = home + "/.gemini/antigravity/plugin_data/agy-powertools"
        let cutoffKey = dayString(from: cutoff)
        let fm = FileManager.default
        let mail = clientRead(id: .godwit, installed: fm.fileExists(atPath: godwit),
                              cutoffKey: cutoffKey, saved: &state.godwitModelDays) {
            scanGodwit(path: godwit, cutoff: cutoff, now: now)
        }
        let plugin = clientRead(id: .powerTools, installed: fm.fileExists(atPath: power),
                                cutoffKey: cutoffKey, saved: &state.powerToolsModelDays) {
            scanPowerTools(directory: URL(fileURLWithPath: power), cutoff: cutoff, now: now)
        }
        let nowledge = NowledgeUsageReader.read(home: home, saved: &state.nowledge, now: now)
        return [mail, plugin, nowledge].compactMap { $0 }
    }

    // 只看模型标识的最后一段。提供商别名或项目名中含有 kimi 不能证明模型归属。
    static func clientModel(_ raw: String) -> String? {
        let name = normalizedModel(raw.components(separatedBy: "/").last)
        return isKimiModel(name) ? name : nil
    }

    static func scanGodwit(path: String, cutoff: Date, now: Date) -> ClientUsage? {
        var handle: OpaquePointer?
        defer { if let handle { sqlite3_close(handle) } }
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let db = handle else { return nil }
        sqlite3_busy_timeout(db, 250)
        // 每次运行一行。只取模型、时间和计数，不查询邮件、对话或连接配置。
        let sql = """
            SELECT model, created_at, input_tokens, output_tokens, cached_tokens
            FROM runs WHERE created_at BETWEEN ? AND ?
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let stmt = statement else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(cutoff.timeIntervalSince1970))
        sqlite3_bind_int64(stmt, 2, Int64(now.timeIntervalSince1970))
        var result = ClientUsage()
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return result }
            guard rc == SQLITE_ROW else { return nil }
            guard let raw = sqlite3_column_text(stmt, 0),
                  let model = clientModel(String(cString: raw)) else { continue }
            guard (1...4).allSatisfy({ sqlite3_column_type(stmt, Int32($0)) == SQLITE_INTEGER }) else { return nil }
            let time = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
            result.record(model: model, day: dayString(from: time), input: sqlite3_column_int64(stmt, 2),
                          output: sqlite3_column_int64(stmt, 3), cached: sqlite3_column_int64(stmt, 4))
        }
    }

    // Power Tools 2.20 的 external-agent.mjs 直接 API 会话。仅解码归属、时间及计数。
    // usage-history-cache.json 是宿主的活动记录，含其他客户端镜像，不能归给插件。
    private enum WorkerSession: Decodable {
        case excluded
        case matched(model: String, turns: [Turn])

        // 先核对归属，再要求每轮有直连 API 的计数字段。桥接后端可能只有活动记录。
        static let expectedID = CodingUserInfoKey(rawValue: "expectedSessionID")!
        private enum CodingKeys: String, CodingKey { case backend, sessionId, model, turns }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            guard try fields.decode(String.self, forKey: .backend) == "api",
                  try fields.decode(String.self, forKey: .sessionId) == decoder.userInfo[Self.expectedID] as? String,
                  let raw = try fields.decodeIfPresent(String.self, forKey: .model),
                  let model = TokenAggregator.clientModel(raw) else {
                self = .excluded
                return
            }
            self = .matched(model: model, turns: try fields.decode([Turn].self, forKey: .turns))
        }

        struct Counts: Decodable {
            let inputTokens, outputTokens: Int64
            let cachedInputTokens: Int64?
        }
        struct Turn: Decodable {
            let id: String
            let startedAt: Int64
            let usage: Counts
            let compactionUsage: Counts?
        }
    }

    static func scanPowerTools(directory: URL, cutoff: Date, now: Date) -> ClientUsage? {
        let sessions = directory.appendingPathComponent("external-workers/sessions")
        let fm = FileManager.default
        var result = ClientUsage()
        let urls: [URL]
        do {
            urls = try fm.contentsOfDirectory(at: sessions, includingPropertiesForKeys: [.isRegularFileKey,
                .isSymbolicLinkKey, .contentModificationDateKey], options: [.skipsHiddenFiles])
        } catch CocoaError.fileReadNoSuchFile {
            return result // 从未运行过外部代理时无此目录
        } catch { return nil }
        let decoder = JSONDecoder()
        for url in urls where url.pathExtension == "json" {
            guard let meta = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey,
                                                                .contentModificationDateKey]) else { return nil }
            guard meta.isRegularFile == true, meta.isSymbolicLink != true,
                  (meta.contentModificationDate ?? now) >= cutoff else { continue }
            decoder.userInfo[WorkerSession.expectedID] = url.deletingPathExtension().lastPathComponent
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let session = try? decoder.decode(WorkerSession.self, from: data) else { return nil }
            guard case let .matched(model, turns) = session else { continue }
            var seen = Set<String>()
            for turn in turns {
                let time = Date(timeIntervalSince1970: Double(turn.startedAt) / 1000)
                guard cutoff <= time, time <= now, seen.insert(turn.id).inserted else { continue }
                let day = dayString(from: time)
                // 每轮压缩单列，顶层 usage 是各轮累计，不能再加一次。
                for counts in [turn.usage, turn.compactionUsage].compactMap({ $0 }) {
                    result.record(model: model, day: day, input: counts.inputTokens,
                                  output: counts.outputTokens, cached: counts.cachedInputTokens ?? 0)
                }
            }
        }
        return result
    }
}
