import Foundation

// MARK: - P1-07 Cache Anomaly Diagnosis

struct CacheAnomalyConfig: Codable, Equatable {
    var windowSeconds: Double = 300       // 5 minutes
    var highHitThreshold: Double = 0.80   // >= 80%
    var lowHitThreshold: Double = 0.40    // < 40%
    var minInputTokens: Int = 4000        // >= 4K
}

enum CacheAnomalyCategory: String, Codable, Equatable {
    case unexplainedDrop = "缓存异常掉落"
    case compaction = "上下文压缩"
    case smallSample = "样本过小"
}

struct CacheAnomalyEvent: Codable, Equatable {
    var t: Double
    var sessionKey: String
    var project: String
    var model: String
    var previousModel: String
    var prevHit: Double
    var currHit: Double
    var inputTokens: Int
    var intervalSeconds: Double
    var category: CacheAnomalyCategory
    var estimatedExtraUsd: Double?
    var assumption: String
    var entryIndex: Int? = nil
}

enum CacheAnalyzer {
    static func analyze(entries: [Entry], config: CacheAnomalyConfig, catalog: Catalog) -> [CacheAnomalyEvent] {
        // Group usage entries by session (oldest first)
        let usageOnly = entries.indices.filter { entries[$0].r == "usage" && entries[$0].i > 0 }.sorted { entries[$0].t < entries[$1].t }
        var bySession = [String: [Int]]()
        for i in usageOnly {
            let e = entries[i]
            guard !e.sid.isEmpty else { continue }
            let key = [e.dev ?? "local",e.prod,e.sid,e.m,e.s].joined(separator: "|")
            bySession[key, default: []].append(i)
        }

        var results = [CacheAnomalyEvent]()
        for list in bySession.values {
            guard list.count >= 2 else { continue }
            for idx in 1..<list.count {
                let prev = entries[list[idx - 1]]
                let curr = entries[list[idx]]
                let dt = curr.t - prev.t
                guard dt >= 0 && dt <= config.windowSeconds else { continue }
                let prevHit = prev.i > 0 ? Double(prev.c) / Double(prev.i) : 0
                let currHit = curr.i > 0 ? Double(curr.c) / Double(curr.i) : 0
                guard prevHit >= config.highHitThreshold && currHit < config.lowHitThreshold else { continue }

                let category: CacheAnomalyCategory
                if curr.cmp == "explicit" || curr.cmp == "suspected" {
                    category = .compaction
                } else if curr.i < config.minInputTokens || prev.i < config.minInputTokens {
                    category = .smallSample
                } else {
                    category = .unexplainedDrop
                }

                // Transparent extra cost estimate: compare actual vs if curr had maintained prevHit (or highHitThreshold)
                var extraUsd: Double? = nil
                if let spread = curr.savedCacheSpread {
                    let lost = max(0, Int(Double(curr.i) * prevHit) - curr.c)
                    extraUsd = Double(lost) * spread / 1_000_000
                } else if let actual = curr.fee, let uncached = curr.ufee, !curr.sfb, curr.c > 0 {
                    let lost = max(0, Int(Double(curr.i) * prevHit) - curr.c)
                    extraUsd = Double(lost) * max(0, uncached - actual) / Double(curr.c)
                } else if curr.fxs == nil, !curr.sfb, let prices = catalog.lookupPrices(model: curr.m, tier: curr.s) {
                    let off = prices.count == 10 && curr.i > 272_000 ? 5 : 0
                    if prices.count >= off + 3 && prices[off] >= 0 && prices[off + 2] >= 0 {
                        let expectedCached = Int(Double(curr.i) * prevHit)
                        let lostCached = max(0, expectedCached - curr.c)
                        let diffPerM = max(0, prices[off] - prices[off + 2])
                        extraUsd = Double(lostCached) * diffPerM / 1_000_000.0
                    }
                }
                let assumption = String(
                    format: "假设维持前次 %.0f%% 命中率，未命中差额按 %@ 档位未缓存输入与缓存读取价差估算",
                    prevHit * 100, curr.s
                )
                results.append(CacheAnomalyEvent(
                    t: curr.t, sessionKey: curr.sid, project: curr.proj,
                    model: curr.m, previousModel: prev.m,
                    prevHit: prevHit, currHit: currHit,
                    inputTokens: curr.i, intervalSeconds: dt,
                    category: category, estimatedExtraUsd: extraUsd,
                    assumption: assumption, entryIndex: list[idx]
                ))
            }
        }
        return results.sorted { $0.t > $1.t }
    }
}

// MARK: - P1-08 Speed & Latency Percentiles

struct LatencySummary: Codable, Equatable {
    var ttftSamples: Int
    var ttftP50: Double?
    var ttftP95: Double?
    var durationSamples: Int
    var durationP50: Double?
    var durationP95: Double?
    var speedSamples: Int
    var speedP50: Double?
    var speedP95: Double?

    static func percentile(_ sorted: [Double], _ p: Double) -> Double? {
        guard !sorted.isEmpty else { return nil }
        let idx = min(sorted.count - 1, max(0, Int(ceil(Double(sorted.count) * p)) - 1))
        return sorted[idx]
    }

    static func compute(from entries: [Entry]) -> LatencySummary {
        let usage = entries.filter { $0.r == "usage" }
        let ttfts = usage.compactMap(\.tt).filter { $0 >= 0 && $0.isFinite }.sorted()
        let durs = usage.map(\.d).filter { $0 > 0 && $0.isFinite }.sorted()
        let speeds = usage.compactMap { $0.d >= 0.25 ? Double($0.o) / $0.d : nil }.filter { $0.isFinite && $0 >= 0 }.sorted()
        return LatencySummary(
            ttftSamples: ttfts.count,
            ttftP50: percentile(ttfts, 0.50),
            ttftP95: percentile(ttfts, 0.95),
            durationSamples: durs.count,
            durationP50: percentile(durs, 0.50),
            durationP95: percentile(durs, 0.95),
            speedSamples: speeds.count,
            speedP50: percentile(speeds, 0.50),
            speedP95: percentile(speeds, 0.95)
        )
    }
}

// MARK: - P1-05 & P1-12 Session/Project Aggregation (No Parent-Child Double Counting)

struct SessionRollup: Codable, Equatable {
    var sessionKey: String
    var parentSessionKey: String
    var project: String
    var source: String
    var requests: Int
    var input: Int
    var output: Int
    var cached: Int
    var usd: Double
    var duration: Double
    var toolCalls: Int
    var lastTime: Double
    var childCount: Int
    var childrenUsd: Double
    var childrenOutput: Int
}

enum SessionAggregator {
    /// Aggregates sessions while preventing parent+child double counting:
    /// Each session's own metrics are strictly its own records; `childrenUsd` is shown separately as attribution info,
    /// and total sums across all sessions equal the exact sum of individual records!
    static func aggregate(_ entries: [Entry]) -> [SessionRollup] {
        var map = [String: SessionRollup]()
        for e in entries {
            let sid = e.sid.isEmpty ? "unknown" : e.sid
            var s = map[sid] ?? SessionRollup(
                sessionKey: sid, parentSessionKey: e.psid, project: e.proj,
                source: e.src, requests: 0, input: 0, output: 0, cached: 0,
                usd: 0, duration: 0, toolCalls: 0, lastTime: e.t,
                childCount: 0, childrenUsd: 0, childrenOutput: 0
            )
            if s.project.isEmpty && !e.proj.isEmpty { s.project = e.proj }
            if s.parentSessionKey.isEmpty && !e.psid.isEmpty { s.parentSessionKey = e.psid }
            if e.r == "usage" {
                s.requests += 1
                s.input += e.i
                s.output += e.o
                s.cached += e.c
                s.usd += e.fee ?? 0
            }
            s.duration += e.d
            s.toolCalls += e.tc
            if e.t > s.lastTime { s.lastTime = e.t }
            map[sid] = s
        }
        // Attach child totals as metadata only (NEVER added into parent's own usd/output!)
        let all = Array(map.values)
        for child in all where !child.parentSessionKey.isEmpty {
            if var parent = map[child.parentSessionKey] {
                parent.childCount += 1
                parent.childrenUsd += child.usd
                parent.childrenOutput += child.output
                map[child.parentSessionKey] = parent
            }
        }
        return map.values.sorted { $0.usd > $1.usd }
    }
}

// MARK: - P1-11 Sanitized Exporter (CSV / JSON / Markdown with Formula Injection Protection)

enum ExportFormat: String, Codable {
    case csv, json, markdown
}

struct ExportColumn: Equatable {
    let key: String
    let title: String
}

struct ExportSnapshot {
    let generation: Int
    let entries: [Entry]

    func selection(generation: Int, indices: [Int]) -> [Entry]? {
        guard self.generation == generation, !indices.isEmpty, indices.count <= entries.count,
              indices.allSatisfy(entries.indices.contains), Set(indices).count == indices.count else { return nil }
        return indices.map { entries[$0] }
    }
}

enum SanitizedExporter {
    static let allColumns: [ExportColumn] = [
        ExportColumn(key: "time", title: "时间"),
        ExportColumn(key: "model", title: "模型"),
        ExportColumn(key: "tier", title: "档位"),
        ExportColumn(key: "result", title: "结果"),
        ExportColumn(key: "source", title: "来源"),
        ExportColumn(key: "project", title: "项目"),
        ExportColumn(key: "session", title: "匿名会话"),
        ExportColumn(key: "device", title: "匿名设备"),
        ExportColumn(key: "product", title: "来源产品"),
        ExportColumn(key: "turn", title: "匿名轮次"),
        ExportColumn(key: "request", title: "匿名请求"),
        ExportColumn(key: "request_evidence", title: "请求 ID 依据"),
        ExportColumn(key: "response", title: "返回模型"),
        ExportColumn(key: "response_evidence", title: "返回模型依据"),
        ExportColumn(key: "stream", title: "流式时长(秒)"),
        ExportColumn(key: "status", title: "原始状态"),
        ExportColumn(key: "retries", title: "重试次数"),
        ExportColumn(key: "price_source", title: "价格版本"),
        ExportColumn(key: "fx_source", title: "汇率来源"),
        ExportColumn(key: "fx_rate", title: "换算率"),
        ExportColumn(key: "input", title: "输入"),
        ExportColumn(key: "cached", title: "缓存读取"),
        ExportColumn(key: "writes", title: "缓存写入"),
        ExportColumn(key: "output", title: "输出"),
        ExportColumn(key: "reasoning", title: "推理"),
        ExportColumn(key: "duration", title: "耗时(秒)"),
        ExportColumn(key: "ttft", title: "首字延迟(秒)"),
        ExportColumn(key: "tools", title: "工具调用"),
        ExportColumn(key: "fee_usd", title: "费用(USD)"),
        ExportColumn(key: "fee_local", title: "费用(本地币种)")
    ]

    /// Neutralizes spreadsheet formula injection (`=`, `+`, `-`, `@`, `\t`, `\r`) and escapes CSV quotes.
    static func safeCSVCell(_ raw: String) -> String {
        var s = raw
        if let first = s.first, ["=", "+", "-", "@", "\t", "\r"].contains(first) {
            // Do not prefix valid negative numbers like -12.34; prefix everything else starting with formula chars
            if !(first == "-" && Double(s) != nil) {
                s = "'" + s
            }
        }
        if s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r") {
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return s
    }

    static func safeMarkdownCell(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ")
        if let first = s.first, ["=", "+", "@"].contains(first) {
            s = "'" + s
        }
        return s
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Strips filesystem path prefixes to guarantee zero absolute paths in export, while preserving non-path strings for formula neutralization.
    static func sanitizeLabel(_ raw: String) -> String {
        if raw.hasPrefix("/") || raw.hasPrefix("~/") || raw.hasPrefix("\\") ||
           (raw.count >= 3 && raw.dropFirst().hasPrefix(":\\")) {
            return URL(fileURLWithPath: raw).lastPathComponent
        }
        return raw
    }

    static func value(for entry: Entry, key: String, fx: Double, currencyCode: String = "CNY", currentFX: String = "当前汇率", hideNames: Bool = false) -> String {
        switch key {
        case "time": return isoFormatter.string(from: Date(timeIntervalSince1970: entry.t))
        case "model": return entry.m
        case "tier": return entry.s
        case "result": return entry.r
        case "source": return entry.src
        case "project": return hideNames ? (entry.pk ?? "—") : sanitizeLabel(entry.proj)
        case "session": return entry.sid
        case "device": return entry.dev ?? "local"
        case "product": return entry.prod
        case "turn": return entry.tid
        case "request": return entry.rid
        case "request_evidence": return entry.ridEvidence ?? "unknown"
        case "response": return entry.rm
        case "response_evidence": return entry.evidence ?? "unknown"
        case "stream": return entry.streamSeconds.map { String($0) } ?? ""
        case "status": return entry.status ?? entry.r
        case "retries": return entry.retries.map { String($0) } ?? ""
        case "price_source": return (entry.sfb ? "回退 " : "") + entry.sver
        case "fx_source": return currencyCode == "USD" ? "USD" : (entry.fxLabels?[currencyCode] ?? currentFX)
        case "fx_rate": return String(entry.fxs?[currencyCode] ?? fx)
        case "input": return String(entry.i)
        case "cached": return String(entry.c)
        case "writes": return String(entry.w)
        case "output": return String(entry.o)
        case "reasoning": return String(entry.a)
        case "duration": return String(format: "%.3f", entry.d)
        case "ttft": return entry.tt.map { String(format: "%.3f", $0) } ?? ""
        case "tools": return String(entry.tc)
        case "fee_usd": return entry.fee.map { String(format: "%.12f", $0) } ?? ""
        case "fee_local": return entry.fee.map { String(format: "%.12f", $0 * (entry.fxs?[currencyCode] ?? fx)) } ?? ""
        default: return ""
        }
    }

    static func export(entries: [Entry], columns: [String], format: ExportFormat, fx: Double, currencyCode: String, currentFX: String = "当前汇率", hideNames: Bool = false) -> String {
        let cols = columns.isEmpty ? allColumns.map(\.key) : columns
        let colMeta = cols.map { k in allColumns.first { $0.key == k } ?? ExportColumn(key: k, title: k) }

        switch format {
        case .csv:
            var lines = [String]()
            lines.reserveCapacity(entries.count + 1)
            lines.append(colMeta.map { safeCSVCell($0.key == "fee_local" ? "费用(\(currencyCode))" : $0.title) }.joined(separator: ","))
            for e in entries {
                lines.append(cols.map { safeCSVCell(value(for: e, key: $0, fx: fx, currencyCode: currencyCode, currentFX: currentFX, hideNames: hideNames)) }.joined(separator: ","))
            }
            return lines.joined(separator: "\n") + "\n"

        case .markdown:
            var lines = [String]()
            lines.append("| " + colMeta.map { safeMarkdownCell($0.key == "fee_local" ? "费用(\(currencyCode))" : $0.title) }.joined(separator: " | ") + " |")
            lines.append("| " + colMeta.map { _ in "---" }.joined(separator: " | ") + " |")
            for e in entries {
                lines.append("| " + cols.map { safeMarkdownCell(value(for: e, key: $0, fx: fx, currencyCode: currencyCode, currentFX: currentFX, hideNames: hideNames)) }.joined(separator: " | ") + " |")
            }
            return lines.joined(separator: "\n") + "\n"

        case .json:
            var arr = [[String: Any]]()
            arr.reserveCapacity(entries.count)
            for e in entries {
                var obj = [String: Any]()
                for k in cols {
                    switch k {
                    case "input": obj[k] = e.i
                    case "cached": obj[k] = e.c
                    case "writes": obj[k] = e.w
                    case "output": obj[k] = e.o
                    case "reasoning": obj[k] = e.a
                    case "tools": obj[k] = e.tc
                    case "duration": obj[k] = e.d
                    case "ttft": if let tt = e.tt { obj[k] = tt }
                    case "fee_usd": if let f = e.fee { obj[k] = f }
                    case "fee_local": if let f = e.fee { obj["fee_\(currencyCode.lowercased())"] = f * (e.fxs?[currencyCode] ?? fx) }
                    case "stream": obj[k]=e.streamSeconds;case "retries": obj[k]=e.retries;case "fx_rate": obj[k]=e.fxs?[currencyCode] ?? fx;default: obj[k] = value(for: e, key: k, fx: fx, currencyCode:currencyCode,currentFX:currentFX,hideNames:hideNames)
                    }
                }
                arr.append(obj)
            }
            if let data = try? JSONSerialization.data(withJSONObject: arr, options: [.prettyPrinted, .sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                return str
            }
            return "[]"
        }
    }
}

// MARK: - P2 Budget & Cache Savings Forecast

struct BudgetConfig: Codable, Equatable {
    var validAmounts:Bool {
        [dailyBudgetUsd,monthlyBudgetUsd].allSatisfy { (0...1e10).contains($0) }
    }
    var dailyBudgetUsd: Double = 0      // 0 = disabled
    var monthlyBudgetUsd: Double = 0    // 0 = disabled
    var projectLimits: [String: Double]? = nil // per calendar month in USD
}

struct BudgetStatus: Codable, Equatable {
    var dailyIncomplete, monthlyIncomplete: Bool
    var dailyUnpriced, monthlyUnpriced: Bool
    var dailySpentUsd: Double
    var dailyBudgetUsd: Double
    var dailyProjectedUsd: Double
    var monthlySpentUsd: Double
    var monthlyBudgetUsd: Double
    var monthlyProjectedUsd: Double
    var dailyCacheSavingsEstimateUsd: Double
    var monthlyCacheSavingsEstimateUsd: Double

    static func compute(snap: Snapshot, config: BudgetConfig, now: Date) -> BudgetStatus {
        let cal = Calendar.current
        let startDay = cal.startOfDay(for: now)
        let elapsedDayFrac = max(1.0 / 24.0, now.timeIntervalSince(startDay) / (cal.dateInterval(of: .day, for: now)?.duration ?? 86400))
        let dailyProj = snap.day.usd / elapsedDayFrac

        let monthInt = cal.dateInterval(of: .month, for: now)
        let totalMonthSecs = monthInt?.duration ?? (30 * 86400)
        let elapsedMonthFrac = max(1.0 / 30.0, now.timeIntervalSince(monthInt?.start ?? startDay) / totalMonthSecs)
        let monthlyProj = snap.month.usd / elapsedMonthFrac

        return BudgetStatus(
            dailyIncomplete: snap.day.missing > 0, monthlyIncomplete: snap.month.missing > 0,
            dailyUnpriced: snap.day.missing > 0 && snap.day.missing == snap.day.total,
            monthlyUnpriced: snap.month.missing > 0 && snap.month.missing == snap.month.total,
            dailySpentUsd: snap.day.usd,
            dailyBudgetUsd: config.dailyBudgetUsd,
            dailyProjectedUsd: dailyProj,
            monthlySpentUsd: snap.month.usd,
            monthlyBudgetUsd: config.monthlyBudgetUsd,
            monthlyProjectedUsd: monthlyProj,
            dailyCacheSavingsEstimateUsd: max(0, snap.uncachedDayUsd - snap.day.usd),
            monthlyCacheSavingsEstimateUsd: max(0, snap.uncachedMonthUsd - snap.month.usd)
        )
    }
}

// MARK: - P2 Unified Event Schema & Read-Only Source Adapters

struct PulseEvent: Codable, Equatable {
    var originDevice: String? = nil
    var turn: String?, parent: String?, request: String?, ridEvidence: String?, response: String?, evidence: String?
    var status: String?, retries: Int?, step: Int?, ttft: Double?, stream: Double?, uncertain: Bool?
    var eventHash: String
    var product: String      // "codex", "claude", "custom"
    var timestamp: Double
    var model: String
    var tier: String
    var inputTokens: Int
    var cachedTokens: Int
    var cacheWriteTokens: Int
    var outputTokens: Int
    var reasoningTokens: Int
    var duration: Double
    var result: String
    var sessionKey: String
    var project: String
    var source: String
}

struct DataSourceConfig: Codable, Equatable {
    var codexEnabled: Bool = true          // Default ON
    var claudeCodeEnabled: Bool = false    // Default OFF (read-only opt-in)
    var customAdapterEnabled: Bool = false // Default OFF (read-only opt-in)
    var customAdapterPath: String = ""
}

// MARK: - P2 Maintenance & Sanitized Diagnostics Report

struct DiagnosticsReport: Codable, Equatable {
    var appVersion: String
    var generatedAt: Double
    var dataFreshnessSeconds: Double?
    var readableFiles: Int
    var parseErrors: Int
    var totalUsageRecords: Int
    var pricedRecords: Int
    var pricingCoveragePercent: Double
    var pricingStale: Bool
    var fxStale: Bool
    var quotaPoolsCount: Int
    var quotaHistoryPoints: Int
    var streamAvailable: Bool
    var streamReconnects: Int
    var notificationsEnabled: Bool
    var notificationsDenied: Bool

    static func build(
        snap: Snapshot,
        market: Market,
        rate: Rate,
        alertConfig: QuotaAlertConfig,
        alertDenied: Bool,
        now: Double = Date().timeIntervalSince1970
    ) -> DiagnosticsReport {
        let usage = snap.entries.filter { $0.r == "usage" }
        let priced = usage.filter { $0.fee != nil }.count
        let cov = usage.isEmpty ? 100.0 : (Double(priced) / Double(usage.count)) * 100.0
        let freshness: Double? = snap.updated == .distantPast ? nil : max(0, now - snap.updated.timeIntervalSince1970)
        let pricingStale = market.pricingError || (market.catalog.checked > 0 && now - market.catalog.checked > 7200)
        let fxStale = market.fxError || (market.quote.checked > 0 && now - market.quote.checked > 3600)
        let ver = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "2.3.6"
        return DiagnosticsReport(
            appVersion: ver,
            generatedAt: now,
            dataFreshnessSeconds: freshness,
            readableFiles: snap.readableFiles,
            parseErrors: snap.errors,
            totalUsageRecords: usage.count,
            pricedRecords: priced,
            pricingCoveragePercent: (cov * 10).rounded() / 10,
            pricingStale: pricingStale,
            fxStale: fxStale,
            quotaPoolsCount: snap.quota.pools.count,
            quotaHistoryPoints: snap.quota.history.count,
            streamAvailable: rate.available,
            streamReconnects: rate.reconnectCount,
            notificationsEnabled: alertConfig.enabled,
            notificationsDenied: alertDenied
        )
    }
}
