import Foundation
import CryptoKit
import UserNotifications

// MARK: - Anonymous Stable Hashing

func anonKey(_ raw: String, prefix: String = "") -> String {
    let digest = SHA256.hash(data: Data(raw.utf8))
    let hex = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    return prefix.isEmpty ? hex : "\(prefix)-\(hex)"
}

// MARK: - Quota Window & Pool Models

enum QuotaStatus: String, Codable, Equatable {
    case normal
    case low
    case critical
    case exhausted
    case restricted
    case waitingReset
    case unknown
}

struct QuotaWindowSnapshot: Codable, Equatable {
    var kindKey: String           // "5h", "7d", "custom_<min>", "unknown"
    var label: String             // "5 小时", "周限额", "<X> 分钟", "未知窗口"
    var windowMinutes: Int?       // e.g. 300, 10080
    var usedPercent: Double       // 0...100
    var remainingPercent: Double  // 100 - usedPercent, preserves decimals
    var resetsAt: Double?         // Unix seconds (validated); nil if missing or anomalous
    var resetTimeAnomaly: Bool    // true if resets_at was present but had invalid unit/value
    var sampledAt: Double         // Event timestamp (Unix seconds)
    var source: String            // e.g. "Codex 日志"
    var slot: String              // "primary" / "secondary"

    // Preserve the old boundary if the first sample of a new cycle is still blocked.
    var pendingReset: Double? = nil

    var accessBlocked: Bool? = nil

    func needsCheck(at now: Double) -> Bool {
        status(at: now) == .waitingReset || (pendingReset != nil && source == "Codex 额度查询")
    }

    func summary(at now: Double) -> String {
        switch status(at: now) {
        case .waitingReset: return "等待新快照"
        case .restricted: return "受限"
        case .unknown: return "待确认"
        default: return "剩 " + formatPercent(remainingPercent)
        }
    }

    func confirmsRecovery(after previous: Self, now: Double) -> Bool {
        guard let boundary = previous.pendingReset ?? previous.resetsAt, let end = resetsAt else { return false }
        return accessBlocked != true && sampledAt > previous.sampledAt && sampledAt >= boundary && sampledAt <= now &&
            now < end && remainingPercent > 0.0001 && !resetTimeAnomaly
    }

    static func classify(windowMinutes: Int?) -> (kindKey: String, label: String) {
        guard let m = windowMinutes, m > 0 else { return ("unknown", "未知窗口") }
        if (295...305).contains(m) { return ("5h", "5 小时") }
        if (10070...10090).contains(m) { return ("7d", "周限额") }
        if m % 1440 == 0 { return ("custom_\(m)", "\(m / 1440) 天") }
        if m % 60 == 0 { return ("custom_\(m)", "\(m / 60) 小时") }
        return ("custom_\(m)", "\(m) 分钟")
    }

    static func parse(_ dict: [String: Any], slot: String, sampledAt: Double, source: String) -> QuotaWindowSnapshot? {
        guard let rawUsed = numberValue(dict["used_percent"]),
              rawUsed.isFinite, rawUsed >= 0, rawUsed <= 100 else {
            return nil
        }
        let wm: Int? = {
            if let v = numberValue(dict["window_minutes"]), v.isFinite, v > 0, v <= 525_600 {
                return Int(v.rounded())
            }
            return nil
        }()
        let (kindKey, label) = classify(windowMinutes: wm)
        var resetsAt: Double? = nil
        var anomaly = false
        if let rawReset = dict["resets_at"], !(rawReset is NSNull) {
            if let v = numberValue(rawReset), v.isFinite, v >= 1_000_000_000, v <= 4_102_444_800 {
                resetsAt = v
            } else {
                anomaly = true
            }
        }
        let remaining = max(0.0, min(100.0, ((100.0 - rawUsed) * 1000.0).rounded() / 1000.0))
        return QuotaWindowSnapshot(
            kindKey: kindKey,
            label: label,
            windowMinutes: wm,
            usedPercent: rawUsed,
            remainingPercent: remaining,
            resetsAt: resetsAt,
            resetTimeAnomaly: anomaly,
            sampledAt: sampledAt,
            source: source,
            slot: slot
        )
    }

    func status(at now: Double) -> QuotaStatus {
        if let r = resetsAt, now >= r {
            return .waitingReset
        }
        if remainingPercent <= 0.0001 { return .exhausted }
        if accessBlocked == true { return .restricted }
        if pendingReset != nil { return .unknown }
        if remainingPercent <= 5.0 { return .critical }
        if remainingPercent <= 20.0 { return .low }
        return .normal
    }

    func countdownSeconds(at now: Double) -> Double? {
        guard let r = resetsAt else { return nil }
        return max(0, r - now)
    }

    /// Cycle start estimated as resetsAt - windowMinutes * 60. Only when both are reliable.
    var estimatedCycleStart: Double? {
        guard let r = resetsAt, let m = windowMinutes, m > 0 else { return nil }
        return r - Double(m) * 60.0
    }

    /// Weekly pace comparison: returns (timeProgressPercent, paceDeltaPoints) where positive means faster than uniform.
    /// Only computed when fixed weekly cycle is confirmed and not expired.
    func weeklyPace(at now: Double) -> (timeProgress: Double, delta: Double)? {
        guard kindKey == "7d", let m = windowMinutes, (10070...10090).contains(m),
              let r = resetsAt, now < r else { return nil }
        let dur = Double(m) * 60.0
        let start = r - dur
        guard now >= start else { return nil }
        let timePct = max(0, min(100, ((now - start) / dur) * 100.0))
        let delta = usedPercent - timePct
        return (timePct, delta)
    }
}

struct QuotaLimitNotice: Codable, Equatable {
    var kindKey: String? = nil
    var reason: String
    var sampledAt: Double
    var source: String
}

// Compute at the window's sample time, independent of the dashboard's model filter.
// Entries are in descending time order, as supplied by Ledger.snapshot.
struct QuotaCapacity {
    var tokens:Int = 0
    var amount:Double = 0
    var priced=0, count=0
    var reason:String?
    var totalTokens:Int?
    var totalAmount:Double?
    var priceFallback=false, rateFallback=false
    var fallbackNote:String {
        guard totalAmount != nil else {return ""}
        return [priceFallback ? "当前价格" : nil,rateFallback ? "当前汇率" : nil].compactMap{$0}.joined(separator:"、")
    }

    static func estimate(_ window:QuotaWindowSnapshot, pool:String, entries:[Entry], now:Double,
                         currency:CurrencyCode, rate:Double, saved:Bool=false) -> Self {
        guard let start=window.estimatedCycleStart,let end=window.resetsAt,!window.resetTimeAnomaly else {
            return Self(reason:"周期边界未知")
        }
        guard now<end else {return Self(reason:"等待新快照")}
        guard window.sampledAt>=start,window.sampledAt<=now else {return Self(reason:"等待本轮采样")}
        guard (1...100).contains(window.usedPercent) else {return Self(reason:"已用不足 1%")}
        var q=Self()
        for e in entries {
            if e.t<start {break}
            guard e.t<=window.sampledAt,e.prod=="codex",e.dev==nil,e.pool==pool,e.r=="usage" else {continue}
            q.tokens+=e.i+e.o
            q.count+=1
            if let fee=e.fee {
                if saved {
                    if e.sfb {q.priceFallback=true}
                    if currency != .USD && e.fxs?[currency.rawValue] == nil {q.rateFallback=true}
                }
                q.amount+=fee*(e.fxs?[currency.rawValue] ?? rate)
                q.priced+=1
            }
        }
        guard q.tokens>0 else {return Self(reason:"暂无本机用量")}
        q.totalTokens=Int(exactly:(Double(q.tokens)*100/window.usedPercent).rounded())
        if q.priced==q.count {q.totalAmount=q.amount*100/window.usedPercent}
        return q
    }
}

struct QuotaPoolSnapshot: Codable, Equatable {
    var poolKey: String           // isolated by accountScope + limitId + product
    var product: String           // "codex" (different products NEVER merge!)
    var limitId: String
    var limitName: String?
    var accountConfirmed: Bool
    var accountLabel: String      // "本机最近快照，账号未确认" or "账号 #xxxx"
    var windows: [String: QuotaWindowSnapshot]
    var lastUpdated: Double
    var limitNotice: QuotaLimitNotice?

    var fiveHour: QuotaWindowSnapshot? { windows["5h"] }
    var weekly: QuotaWindowSnapshot? { windows["7d"] }
    var otherWindows: [QuotaWindowSnapshot] {
        windows.values.filter { $0.kindKey != "5h" && $0.kindKey != "7d" }.sorted { ($0.windowMinutes ?? 0) < ($1.windowMinutes ?? 0) }
    }
}

struct QuotaHistoryPoint: Codable, Equatable {
    var t: Double
    var poolKey: String
    var kindKey: String
    var usedPercent: Double
    var remainingPercent: Double
    var resetsAt: Double?
    var windowMinutes: Int?
}

struct QuotaEventSample {
    var product: String
    var accountKey: String?       // nil unless trustworthy account/workspace ID present
    var limitId: String
    var limitName: String?
    var sampledAt: Double
    var source: String
    var windows: [QuotaWindowSnapshot]
    var limitNotice: QuotaLimitNotice?
}

struct QuotaState: Codable, Equatable {
    var pools: [String: QuotaPoolSnapshot] = [:]
    var history: [QuotaHistoryPoint] = []
    var revision: Int = 0
    var activePoolKey: String = ""
    var historyClearedThrough: Double? = nil

    var orderedPools: [QuotaPoolSnapshot] {
        pools.values.sorted {
            if $0.lastUpdated != $1.lastUpdated { return $0.lastUpdated > $1.lastUpdated }
            return $0.poolKey < $1.poolKey
        }
    }

    var primaryPool: QuotaPoolSnapshot? {
        if !activePoolKey.isEmpty, let p = pools[activePoolKey] { return p }
        return orderedPools.first
    }
}

// MARK: - Helper for numeric JSON extraction

func numberValue(_ any: Any?) -> Double? {
    // Check the original object before Swift bridges a JSON boolean to 0 or 1.
    guard let n=any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
          n.doubleValue.isFinite else {return nil}
    return n.doubleValue
}

func integerValue(_ any: Any?) -> Int? {
    numberValue(any).flatMap { Int(exactly:$0) }
}

// MARK: - Quota Parsing & State Aggregation

enum QuotaParser {
    static func parseRateLimits(
        _ rl: [String: Any],
        sampledAt: Double,
        accountKey: String?,
        product: String = "codex",
        source: String = "Codex 日志"
    ) -> QuotaEventSample? {
        let rawId = (rl["limit_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let limitId = rawId.isEmpty ? "default" : rawId
        // Exclude legacy workspace-credits-only "premium" pool (no 5h/weekly windows)
        if limitId.lowercased() == "premium" { return nil }
        let rawName = (rl["limit_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let limitName = (rawName?.isEmpty == false) ? rawName : nil

        var parsedWindows = [QuotaWindowSnapshot]()
        for slot in ["primary", "secondary"] {
            if let wDict = rl[slot] as? [String: Any],
               let w = QuotaWindowSnapshot.parse(wDict, slot: slot, sampledAt: sampledAt, source: source) {
                parsedWindows.append(w)
            }
        }
        // Also support any additional windows array if future versions add one
        if let extra = rl["windows"] as? [[String: Any]] {
            for (idx, wDict) in extra.enumerated() {
                if let w = QuotaWindowSnapshot.parse(wDict, slot: "window_\(idx)", sampledAt: sampledAt, source: source) {
                    parsedWindows.append(w)
                }
            }
        }

        var notice: QuotaLimitNotice? = nil
        if let reached = rl["rate_limit_reached_type"] as? String, !reached.isEmpty {
            notice = QuotaLimitNotice(reason: reached, sampledAt: sampledAt, source: source)
        } else if let spend = rl["spend_control_reached"] as? Bool, spend {
            notice = QuotaLimitNotice(reason: "spend_control_reached", sampledAt: sampledAt, source: source)
        }

        guard !parsedWindows.isEmpty || notice != nil else { return nil }
        return QuotaEventSample(
            product: product,
            accountKey: accountKey,
            limitId: limitId,
            limitName: limitName,
            sampledAt: sampledAt,
            source: source,
            windows: parsedWindows,
            limitNotice: notice
        )
    }
}

final class QuotaStore {
    private(set) var state = QuotaState()
    private let defaults: UserDefaults
    private let storageKey = "tokenpulse_quota_state_v1"
    private let maxHistoryPoints = 4000

    // Share capacity among active pools and windows. Keep recent points in full.
    static func bounded(_ sorted: [QuotaHistoryPoint], limit: Int) -> [QuotaHistoryPoint] {
        guard sorted.count > limit else { return sorted }
        let groups = Dictionary(grouping: sorted) { $0.poolKey + "|" + $0.kindKey }
        var result = [QuotaHistoryPoint](), free = limit
        let lists = groups.sorted { $0.value.count == $1.value.count ? $0.key < $1.key : $0.value.count < $1.value.count }
        for (i, pair) in lists.enumerated() {
            let points = pair.value
            let count = min(free / (lists.count - i), points.count)
            free -= count
            guard count > 3, points.count > count else { result += points.suffix(count); continue }
            let tail = count / 2
            let past = Array(points.dropLast(tail))
            var edges = Set([0, past.count - 1])
            for j in 1..<past.count {
                let x = past[j-1], y = past[j]
                if x.resetsAt != y.resetsAt || (x.remainingPercent == 0) != (y.remainingPercent == 0)
                    || abs(x.usedPercent - y.usedPercent) >= 5 {
                    edges.insert(j-1); edges.insert(j)
                }
            }
            let keep = count - tail
            // Remove non-adjacent points in dense intervals first. Recompute spans after
            // each pass so repeated single appends cannot hollow out the same interval.
            if edges.count >= keep {
                result += edges.sorted().suffix(keep).map { past[$0] }
            } else {
                var ids=Array(past.indices)
                while ids.count > keep {
                    let excess=ids.count-keep
                    var candidates=[(index:Int,span:Double)]()
                    for j in 1..<(ids.count-1) where !edges.contains(ids[j]) {
                        let span=past[ids[j+1]].t-past[ids[j-1]].t
                        candidates.append((j,span))
                    }
                    let earlier:((index:Int,span:Double),(index:Int,span:Double))->Bool = {
                        $0.span == $1.span ? $0.index < $1.index : $0.span < $1.span
                    }
                    if excess==1, let best=candidates.min(by:earlier) {
                        ids.remove(at:best.index)
                        break
                    }
                    var drop=Set<Int>()
                    for item in candidates.sorted(by:earlier) {
                        let j=item.index
                        if drop.contains(j-1) || drop.contains(j+1) {continue}
                        drop.insert(j)
                        if drop.count==excess {break}
                    }
                    ids=ids.indices.compactMap {drop.contains($0) ? nil : ids[$0]}
                }
                result += ids.map {past[$0]}
            }
            result += points.suffix(tail)
        }
        return result.sorted { $0.t < $1.t }
    }

    init(defaults: UserDefaults = .standard, loadPersisted: Bool = true) {
        self.defaults = defaults
        if loadPersisted, let data = defaults.data(forKey: storageKey),
           var decoded = try? JSONDecoder().decode(QuotaState.self, from: data) {
            // Purge any previously persisted "premium" pool automatically
            let hadPremium = decoded.pools.values.contains { $0.limitId.lowercased() == "premium" }
            if hadPremium {
                decoded.pools = decoded.pools.filter { $0.value.limitId.lowercased() != "premium" }
                decoded.history = decoded.history.filter { !$0.poolKey.lowercased().hasSuffix("::premium") }
                if decoded.pools[decoded.activePoolKey] == nil {
                    decoded.activePoolKey = decoded.orderedPools.first?.poolKey ?? ""
                }
                decoded.revision += 1
            }
            // Legacy notices lacked a window key. Migrate only unambiguous same-sample evidence.
            var migrated = false
            for (key, pool) in decoded.pools {
                guard var n = pool.limitNotice, n.kindKey == nil, n.reason != "spend_control_reached" else { continue }
                let matches = decoded.history.filter {
                    $0.poolKey == key && $0.t == n.sampledAt && $0.remainingPercent <= 0.0001
                }
                guard matches.count == 1, let point = matches.first, let w = pool.windows[point.kindKey] else { continue }
                n.kindKey = point.kindKey
                if let old = point.resetsAt, w.sampledAt > n.sampledAt, w.sampledAt >= old,
                   (w.resetsAt ?? 0) > w.sampledAt, w.remainingPercent > 0.0001 {
                    decoded.pools[key]?.limitNotice = nil
                } else {
                    decoded.pools[key]?.limitNotice = n
                }
                migrated = true
            }
            if migrated { decoded.revision += 1 }
            self.state = decoded
            if hadPremium || migrated { save() }
        }
    }

    func projecting(_ samples: [QuotaEventSample]) -> QuotaState {
        let copy = QuotaStore(defaults: defaults, loadPersisted: false)
        copy.state = state
        copy.ingest(samples, persist: false)
        return copy.state
    }

    static func poolKey(product: String, accountKey: String?, limitId: String) -> String {
        let acct = accountKey.map { "acct-\(anonKey($0))" } ?? "unconfirmed"
        return "\(product)::\(acct)::\(limitId)"
    }

    /// Merge samples sorted by event time. Returns newly updated (poolKey, window) pairs.
    @discardableResult
    func ingest(_ samples: [QuotaEventSample], persist: Bool = true) -> [(pool: QuotaPoolSnapshot, window: QuotaWindowSnapshot, previous: QuotaWindowSnapshot?)] {
        guard !samples.isEmpty else { return [] }
        // At capacity a replay may reinsert points discarded by the same downsampling pass.
        let original = state.history.count + samples.reduce(0, { $0 + $1.windows.count }) > maxHistoryPoints ? state : nil
        let sorted = samples.sorted { $0.sampledAt < $1.sampledAt }
        var updates = [(QuotaPoolSnapshot, QuotaWindowSnapshot, QuotaWindowSnapshot?)]()
        var mutated = false
        // Seek by time for batch replays instead of scanning the entire history for every point.
        let indexed = sorted.count > 16
        var bySecond: [Double: [QuotaHistoryPoint]] = indexed
            ? Dictionary(grouping: state.history, by: { floor($0.t) }) : [:]
        func duplicate(_ pt: QuotaHistoryPoint) -> Bool {
            func same(_ other: QuotaHistoryPoint) -> Bool {
                other.poolKey == pt.poolKey && other.kindKey == pt.kindKey &&
                    abs(other.t - pt.t) < 0.5 && abs(other.usedPercent - pt.usedPercent) < 0.001 &&
                    other.resetsAt == pt.resetsAt
            }
            if !indexed { return state.history.contains(where: same) }
            let sec = floor(pt.t)
            for key in [sec-1, sec, sec+1] where bySecond[key]?.contains(where: same) == true { return true }
            bySecond[sec, default: []].append(pt)
            return false
        }

        for sample in sorted {
            let pKey = Self.poolKey(product: sample.product, accountKey: sample.accountKey, limitId: sample.limitId)
            let confirmed = sample.accountKey != nil
            let acctLabel = sample.accountKey.map { "账号 #\(anonKey($0))" } ?? "本机最近快照，账号未确认"

            var pool = state.pools[pKey] ?? QuotaPoolSnapshot(
                poolKey: pKey,
                product: sample.product,
                limitId: sample.limitId,
                limitName: sample.limitName,
                accountConfirmed: confirmed,
                accountLabel: acctLabel,
                windows: [:],
                lastUpdated: sample.sampledAt,
                limitNotice: nil
            )
            if sample.sampledAt >= pool.lastUpdated, let ln = sample.limitName, !ln.isEmpty { pool.limitName = ln }
            if sample.sampledAt > pool.lastUpdated { pool.lastUpdated = sample.sampledAt }

            var restriction = sample.limitNotice
            if var n = restriction {
                let exhausted = sample.windows.filter { $0.remainingPercent <= 0.0001 }
                if n.reason != "spend_control_reached", exhausted.count == 1, n.kindKey == nil {
                    n.kindKey = exhausted[0].kindKey
                }
                restriction = n
                let latest = n.kindKey.flatMap { pool.windows[$0]?.sampledAt } ?? pool.lastUpdated
                if n.sampledAt >= latest, n.sampledAt >= (pool.limitNotice?.sampledAt ?? 0), pool.limitNotice != n {
                    pool.limitNotice = n
                    mutated = true
                }
            }

            for var w in sample.windows {
                if let restriction, restriction.kindKey == nil || restriction.kindKey == w.kindKey {
                    w.accessBlocked = true
                }
                // Record bounded deduplicated history point
                let pt = QuotaHistoryPoint(
                    t: w.sampledAt,
                    poolKey: pKey,
                    kindKey: w.kindKey,
                    usedPercent: w.usedPercent,
                    remainingPercent: w.remainingPercent,
                    resetsAt: w.resetsAt,
                    windowMinutes: w.windowMinutes
                )
                if pt.t > (state.historyClearedThrough ?? 0), !duplicate(pt) {
                    state.history.append(pt)
                    mutated = true
                }

                // Event-time freshness check: older events MUST NOT overwrite newer snapshots!
                if let existing = pool.windows[w.kindKey] {
                    if w.sampledAt < existing.sampledAt {
                        continue
                    }
                    if w.sampledAt == existing.sampledAt &&
                       abs(w.usedPercent - existing.usedPercent) < 0.0001 &&
                       w.resetsAt == existing.resetsAt,
                       w.accessBlocked == existing.accessBlocked {
                        continue
                    }
                    if let boundary = existing.pendingReset ?? existing.resetsAt,
                       w.sampledAt >= boundary, (w.resetsAt ?? 0) > boundary {
                        let blocked = restriction != nil &&
                            (restriction?.kindKey == nil || restriction?.kindKey == w.kindKey)
                        if w.pendingReset == nil && !blocked && w.confirmsRecovery(after: existing, now: w.sampledAt) {
                            if let n = pool.limitNotice, n.kindKey == w.kindKey, n.sampledAt < w.sampledAt {
                                pool.limitNotice = nil
                            }
                        } else {
                            w.pendingReset = boundary
                        }
                    }
                    pool.windows[w.kindKey] = w
                    mutated = true
                    updates.append((pool, w, existing))
                } else {
                    pool.windows[w.kindKey] = w
                    mutated = true
                    updates.append((pool, w, nil))
                }
            }

            state.pools[pKey] = pool
        }

        if mutated {
            state.history.sort { $0.t < $1.t }
            if state.history.count > maxHistoryPoints {
                state.history = Self.bounded(state.history, limit: maxHistoryPoints)
            }
            if state.activePoolKey.isEmpty || state.pools[state.activePoolKey] == nil {
                state.activePoolKey = state.orderedPools.first?.poolKey ?? ""
            }
            if let original, state == original { return [] }
            state.revision += 1
            if persist { save() }
        }
        return updates
    }

    func selectPool(_ key: String) {
        if state.pools[key] != nil {
            state.activePoolKey = key
            state.revision += 1
            save()
        }
    }

    func clearHistory() {
        state.historyClearedThrough = max(Date().timeIntervalSince1970, state.history.map(\.t).max() ?? 0,
                                          state.historyClearedThrough ?? 0)
        state.history.removeAll()
        state.revision += 1
        save()
    }

    func clearAll() {
        state = QuotaState(revision: state.revision + 1)
        defaults.removeObject(forKey: storageKey)
    }

    func save() {
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: storageKey)
        }
    }

    func estimatedExhaustion(poolKey: String, kindKey: String, at now: Double) -> Double? {
        state.estimatedExhaustion(poolKey: poolKey, kindKey: kindKey, at: now)
    }
}

extension QuotaState {
    /// Conservative exhaustion ETA (Unix seconds). Hidden unless same cycle, >=3 fresh monotonically rising usage samples,
    /// and predicted exhaustion falls strictly between `now` and `resetsAt`.
    func estimatedExhaustion(poolKey: String, kindKey: String, at now: Double) -> Double? {
        guard let pool = pools[poolKey],
              let w = pool.windows[kindKey],
              let resetsAt = w.resetsAt,
              now < resetsAt,
              w.pendingReset == nil, w.accessBlocked != true, w.remainingPercent > 0 else { return nil }

        guard now >= w.sampledAt, now - w.sampledAt <= (kindKey == "5h" ? 900 : 3600) else { return nil }
        let freshnessLimit: Double = kindKey == "5h" ? 3600 : 24 * 3600
        let pts = history.filter {
            $0.poolKey == poolKey &&
            $0.kindKey == kindKey &&
            $0.resetsAt == resetsAt &&
            $0.t <= now &&
            (now - $0.t) <= freshnessLimit
        }.sorted { $0.t < $1.t }

        guard pts.count >= 3, let first = pts.first, let last = pts.last else { return nil }
        let dt = last.t - first.t
        guard dt >= 120 else { return nil } // need at least 2 minutes of span

        // Must be monotonically non-decreasing usage (decreasing remaining), with strictly positive net consumption
        for i in 1..<pts.count {
            if pts[i].usedPercent < pts[i - 1].usedPercent { return nil }
        }
        let dUsed = last.usedPercent - first.usedPercent
        guard dUsed >= 1.0 else { return nil }

        let ratePerSec = dUsed / dt
        guard ratePerSec > 0 else { return nil }
        let secsLeft = w.remainingPercent / ratePerSec
        let eta = last.t + secsLeft
        guard eta > now && eta < resetsAt else { return nil }
        return eta
    }
}

// MARK: - Notification & Alert Engine (P0-03)

struct QuotaAlertConfig: Codable, Equatable {
    var enabled: Bool = false              // Default OFF per P0-03
    var thresholds: [Double] = [20, 10, 5, 0]
    var notify5h: Bool = true
    var notifyWeekly: Bool = true
    var notifyReset: Bool = true
    var quietHoursEnabled: Bool = false
    var quietStartHour: Int = 23
    var quietEndHour: Int = 8
    var leadMinutes: Int? = nil
    var completedTasks: Bool? = nil
    var budgetWarnings: Bool? = nil
    var rapid: Bool? = nil

    func isQuiet(at date: Date, calendar: Calendar = .current) -> Bool {
        guard quietHoursEnabled else { return false }
        let h = calendar.component(.hour, from: date)
        if quietStartHour == quietEndHour { return false }
        if quietStartHour < quietEndHour {
            return h >= quietStartHour && h < quietEndHour
        }
        return h >= quietStartHour || h < quietEndHour
    }
}

enum QuotaAlertKind: String, Codable, Equatable {
    case threshold
    case resetDue
    case resetRecovered
    case forecast, budget, completed
    case simulated
}

struct QuotaAlert: Codable, Equatable, Identifiable {
    var id: String
    var kind: QuotaAlertKind
    var poolKey: String
    var kindKey: String
    var threshold: Double?
    var title: String
    var body: String
    var timestamp: Double
}

protocol NotificationSink: AnyObject {
    var permissionDenied: Bool { get }
    func requestPermissionIfNeeded(completion: ((Bool) -> Void)?)
    func deliver(_ alert: QuotaAlert)
}

final class MockNotificationSink: NotificationSink {
    var permissionDenied: Bool = false
    var delivered: [QuotaAlert] = []
    var permissionRequests: Int = 0
    func requestPermissionIfNeeded(completion: ((Bool) -> Void)?) {
        permissionRequests += 1
        completion?(!permissionDenied)
    }
    func deliver(_ alert: QuotaAlert) {
        if !permissionDenied {
            delivered.append(alert)
        }
    }
}

final class SystemNotificationSink: NotificationSink {
    private(set) var permissionDenied = false
    private var requestedOnce = false

    func requestPermissionIfNeeded(completion: ((Bool) -> Void)? = nil) {
        // Avoid crashing when invoked from a raw CLI executable without a bundle
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            completion?(false)
            return
        }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                self?.permissionDenied = false
                completion?(true)
            case .denied:
                self?.permissionDenied = true
                completion?(false)
            case .notDetermined:
                guard self?.requestedOnce == false else { completion?(false); return }
                self?.requestedOnce = true
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    self?.permissionDenied = !granted
                    completion?(granted)
                }
            @unknown default:
                completion?(false)
            }
        }
    }

    func deliver(_ alert: QuotaAlert) {
        guard Bundle.main.bundleURL.pathExtension == "app", !permissionDenied else { return }
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        content.sound = .default
        let req = UNNotificationRequest(identifier: alert.id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }
}

final class QuotaAlertEngine {
    var config: QuotaAlertConfig {
        didSet { saveConfig() }
    }
    private let defaults: UserDefaults
    private let sink: NotificationSink
    private let configKey = "tokenpulse_quota_alert_cfg_v1"
    private let dedupeKey = "tokenpulse_quota_alert_dedupe_v1"
    private(set) var firedKeys: Set<String>
    private(set) var panelAlerts: [QuotaAlert] = []

    init(defaults: UserDefaults = .standard, sink: NotificationSink) {
        self.defaults = defaults
        self.sink = sink
        if let d = defaults.data(forKey: configKey),
           let cfg = try? JSONDecoder().decode(QuotaAlertConfig.self, from: d) {
            self.config = cfg
        } else {
            self.config = QuotaAlertConfig()
        }
        let arr = defaults.stringArray(forKey: dedupeKey) ?? []
        self.firedKeys = Set(arr)
    }

    private func saveConfig() {
        if let d = try? JSONEncoder().encode(config) {
            defaults.set(d, forKey: configKey)
        }
    }

    private func saveDedupe() {
        // Keep bounded to last 500 keys
        let arr = Array(firedKeys.suffix(500))
        defaults.set(arr, forKey: dedupeKey)
    }

    func enableAlerts(_ on: Bool, completion: ((Bool) -> Void)? = nil) {
        config.enabled = on
        if on {
            sink.requestPermissionIfNeeded(completion: completion)
        } else {
            completion?(false)
        }
    }

    private func windowAllowed(_ kindKey: String) -> Bool {
        if kindKey == "5h" { return config.notify5h }
        if kindKey == "7d" { return config.notifyWeekly }
        return config.notify5h || config.notifyWeekly
    }

    private func cycleToken(_ resetsAt: Double?) -> String {
        if let r = resetsAt { return String(Int(r.rounded())) }
        return "none"
    }

    /// Seed baseline state during initial startup replay so historical snapshots NEVER fire alerts.
    func seedBaseline(from state: QuotaState, now: Double) {
        for pool in state.pools.values {
            for w in pool.windows.values {
                // Mark already-crossed thresholds in the current cycle as seen
                let sorted = config.thresholds.sorted(by: >)
                let cTok = cycleToken(w.resetsAt)
                for th in sorted where w.remainingPercent <= th + 0.0001 {
                    firedKeys.insert("\(pool.poolKey)|\(w.kindKey)|\(cTok)|t\(th)")
                }
                if let r = w.resetsAt, now >= r {
                    firedKeys.insert("\(pool.poolKey)|\(w.kindKey)|\(cTok)|reset_due")
                }
            }
        }
        saveDedupe()
    }

    /// Evaluate live updates (NOT startup replay!).
    @discardableResult
    func processUpdates(
        _ updates: [(pool: QuotaPoolSnapshot, window: QuotaWindowSnapshot, previous: QuotaWindowSnapshot?)],
        now: Double,
        history: [QuotaHistoryPoint] = [],
        calendar: Calendar = .current
    ) -> [QuotaAlert] {
        var emitted = [QuotaAlert]()
        let quiet = config.isQuiet(at: Date(timeIntervalSince1970: now), calendar: calendar)

        for (pool, w, prev) in updates {
            let wk = "\(pool.poolKey)|\(w.kindKey)"
            let cTok = cycleToken(w.resetsAt)

            guard w.sampledAt <= now, (w.resetsAt ?? .infinity) > now else { continue }
            if let prev {
                guard w.sampledAt >= prev.sampledAt else { continue }
                // A corrected reset timestamp is still the same threshold cycle.
                if let old = prev.resetsAt, w.sampledAt < old, prev.resetsAt != w.resetsAt {
                    for th in config.thresholds where firedKeys.contains("\(wk)|\(cycleToken(old))|t\(th)") {
                        firedKeys.insert("\(wk)|\(cTok)|t\(th)")
                    }
                }
            }
            if let prev, w.pendingReset == nil, w.confirmsRecovery(after: prev, now: now) {
                if config.enabled && config.notifyReset && windowAllowed(w.kindKey) {
                    let recKey = "\(pool.poolKey)|\(w.kindKey)|\(cTok)|recovered"
                    if firedKeys.insert(recKey).inserted {
                        let poolTag = pool.limitName ?? pool.limitId
                        let alert = QuotaAlert(
                            id: recKey,
                            kind: .resetRecovered,
                            poolKey: pool.poolKey,
                            kindKey: w.kindKey,
                            threshold: nil,
                            title: "TokenPulse · \(w.label)额度已恢复",
                            body: "[\(poolTag)] 已进入新周期，当前剩余 \(formatPercent(w.remainingPercent))。",
                            timestamp: now
                        )
                        emitted.append(alert)
                        dispatch(alert, quiet: quiet)
                    }
                }
            }

            guard config.enabled, windowAllowed(w.kindKey) else { continue }

            // Find all newly crossed thresholds (ascending urgency: 20 -> 10 -> 5 -> 0)
            let descending = config.thresholds.sorted(by: >)
            var crossed = [Double]()
            for th in descending {
                if w.remainingPercent <= th + 0.0001 {
                    let key = "\(pool.poolKey)|\(w.kindKey)|\(cTok)|t\(th)"
                    if !firedKeys.contains(key) {
                        crossed.append(th)
                    }
                }
            }

            let riskKey="rapid|"+wk+"|"+cTok
            var risk=false
            if config.rapid==true,w.kindKey=="5h",let reset=w.resetsAt,now-w.sampledAt<=300,
               w.remainingPercent<=20,!firedKeys.contains(riskKey) {
                let segment=history.filter{$0.poolKey==pool.poolKey && $0.resetsAt==reset && $0.t<=w.sampledAt && $0.t>=w.sampledAt-1200}
                if let p=RapidReview.replay(segment,now:w.sampledAt).first?.points.last,p.t==w.sampledAt,p.confirmed {
                    risk=true;firedKeys.insert(riskKey)
                }
            }
            if risk || !crossed.isEmpty {mergedSample[wk]=w.sampledAt}
            if risk && crossed.isEmpty {
                let alert=QuotaAlert(id:riskKey,kind:.forecast,poolKey:pool.poolKey,kindKey:w.kindKey,threshold:nil,
                    title:"TokenPulse · 5 小时低余量且消耗较快",body:"连续两次采样确认，剩余 "+formatPercent(w.remainingPercent)+"。",timestamp:now)
                emitted.append(alert);dispatch(alert,quiet:quiet)
            }
            if !crossed.isEmpty {
                // Mark ALL crossed thresholds as fired so intermediate ones don't fire later
                for th in crossed {
                    firedKeys.insert("\(pool.poolKey)|\(w.kindKey)|\(cTok)|t\(th)")
                }
                // Fire ONLY the single most urgent (lowest remaining %) threshold!
                if let urgent = crossed.min() {
                    let poolTag = pool.limitName ?? pool.limitId
                    let id = "\(pool.poolKey)|\(w.kindKey)|\(cTok)|t\(urgent)"
                    let title = urgent <= 0
                        ? "TokenPulse · \(w.label)额度已触顶"
                        : "TokenPulse · \(w.label)额度低于 \(formatThreshold(urgent))"
                    let resetHint: String
                    if let r = w.resetsAt {
                        resetHint = "，预计重置 " + formatResetShort(r)
                    } else {
                        resetHint = ""
                    }
                    let alert = QuotaAlert(
                        id: id,
                        kind: .threshold,
                        poolKey: pool.poolKey,
                        kindKey: w.kindKey,
                        threshold: urgent,
                        title: title,
                        body: "[\(poolTag)] 剩余 \(formatPercent(w.remainingPercent))（已用 \(formatPercent(w.usedPercent))）\(resetHint)。" + (risk ? "低余量且消耗较快。" : ""),
                        timestamp: now
                    )
                    emitted.append(alert)
                    dispatch(alert, quiet: quiet)
                }
            }
        }
        if !emitted.isEmpty { saveDedupe() }
        return emitted
    }

    /// Evaluate clock-driven reset-due notices (when clock crosses resetsAt without new snapshot).
    @discardableResult
    func evaluateClock(_ state: QuotaState, now: Double, calendar: Calendar = .current) -> [QuotaAlert] {
        guard config.enabled && config.notifyReset else { return [] }
        var emitted = [QuotaAlert]()
        let quiet = config.isQuiet(at: Date(timeIntervalSince1970: now), calendar: calendar)

        for pool in state.pools.values {
            for w in pool.windows.values {
                guard windowAllowed(w.kindKey), let r = w.resetsAt, now >= r else { continue }
                let cTok = cycleToken(r)
                let dueKey = "\(pool.poolKey)|\(w.kindKey)|\(cTok)|reset_due"
                if firedKeys.insert(dueKey).inserted {
                    let poolTag = pool.limitName ?? pool.limitId
                    let alert = QuotaAlert(
                        id: dueKey,
                        kind: .resetDue,
                        poolKey: pool.poolKey,
                        kindKey: w.kindKey,
                        threshold: nil,
                        title: "TokenPulse · \(w.label)已到预计重置时间",
                        body: "[\(poolTag)] 已到预计重置时间，等待新快照确认，尚不能保证已解限。",
                        timestamp: now
                    )
                    emitted.append(alert)
                    dispatch(alert, quiet: quiet)
                }
            }
        }
        if !emitted.isEmpty { saveDedupe() }
        return emitted
    }

    private var mergedSample=[String:Double]()
    private var confirmations = [String: Double]()
    private var previousTurnStates: [String: String]?
    private var previousSpend = [String: Double]()
    private var lastRevision = -1
    private var lastBudget: BudgetConfig?
    private var lastDay: Date?
    private var spend = [String: Double]()

    // Called on main with immutable published data. Never replay historical task completions.
    func evaluateActivity(_ snap: Snapshot, budget: BudgetConfig, now: Double, calendar: Calendar = .current) {
        let date = Date(timeIntervalSince1970: now)
        let day = calendar.startOfDay(for: date)
        let quiet = config.isQuiet(at: date, calendar: calendar)
        func emit(_ id: String, _ type: QuotaAlertKind, _ title: String, _ body: String,
                  _ pool: String = "", _ kind: String = "") {
            guard firedKeys.insert(id).inserted else { return }
            let alert = QuotaAlert(id: id, kind: type, poolKey: pool, kindKey: kind, threshold: nil,
                                   title: "TokenPulse · " + title, body: body, timestamp: now)
            dispatch(alert, quiet: quiet)
            saveDedupe()
        }
        // The clock may tick just before the scan that rolls the ledger into a new day.
        // Do not advance the budget baseline or consume a dedupe key using yesterday's totals.
        let currentDay = snap.accountingDay == nil || snap.accountingDay == day
        let revised = currentDay && (lastRevision != snap.revision || lastDay != day || lastBudget != budget)
        if revised {
            lastRevision = snap.revision; lastDay = day; lastBudget = budget
            let prior = previousTurnStates
            previousTurnStates = [:]
            for turn in snap.turns {
                previousTurnStates?[turn.key] = turn.state
                if config.enabled, config.completedTasks == true, turn.state == "done",
                   let end = turn.end, end <= now, now - end < 90, prior?[turn.key] == "running" {
                    emit("complete|" + turn.key, .completed, "任务完成", "\(turn.model) · \(turn.tid) · 工具 \(turn.tools) 次")
                }
            }
            let month = calendar.dateInterval(of: .month, for: date)!.start.timeIntervalSince1970
            let daily = "day|\(day.timeIntervalSince1970)", monthly = "month|\(month)"
            spend = [daily: snap.day.usd, monthly: snap.month.usd]
            var limits = [daily: budget.dailyBudgetUsd, monthly: budget.monthlyBudgetUsd]
            var partial = Set<String>()
            if snap.day.missing > 0 { partial.insert(daily) }
            if snap.month.missing > 0 { partial.insert(monthly) }
            var labels = [daily: "今日", monthly: "本月"]
            if let projects = budget.projectLimits, !projects.isEmpty {
                for e in snap.entries where e.t >= month && e.t <= now && e.r == "usage" {
                    guard let pk = e.pk, let limit = projects[pk] else { continue }
                    let key = monthly + "|" + pk
                    guard let fee = e.fee else { partial.insert(key); continue }
                    spend[key, default: 0] += fee
                    limits[key] = limit; labels[key] = "项目 " + pk + " 本月"
                }
            }
            if config.enabled, config.budgetWarnings == true, lastBudget != nil, prior != nil {
                for (key, limit) in limits where limit > 0 {
                    let value = spend[key] ?? 0
                    if value >= limit && (previousSpend[key] ?? 0) < limit {
                        emit("budget|\(key)|\(limit)", .budget, "达到 API 等价预算",
                             (labels[key] ?? "") + String(format: " $%.2f / $%.2f",value,limit) + (partial.contains(key) ? "（仅已计价）" : "（估算）"))
                    }
                }
            }
            previousSpend = spend
        }
        guard config.enabled, let lead = config.leadMinutes, lead > 0 else {
            confirmations.removeAll(); return
        }
        var next = [String: Double]()
        for pool in snap.quota.pools.values {
            for w in pool.windows.values where windowAllowed(w.kindKey) {
                guard let end = w.resetsAt, let eta = snap.quota.estimatedExhaustion(poolKey: pool.poolKey, kindKey: w.kindKey, at: now),
                      eta - now <= Double(lead) * 60, eta < end else { continue }
                let id = "early|\(pool.poolKey)|\(w.kindKey)|\(cycleToken(end))"
                next[id] = w.sampledAt
                guard let last = confirmations[id], w.sampledAt > last else { continue }
                if mergedSample[pool.poolKey+"|"+w.kindKey]==w.sampledAt {
                    firedKeys.insert(id);saveDedupe();continue
                }
                emit(id, .forecast, "\(w.label)额度可能提前耗尽",
                     "\(pool.limitName ?? pool.limitId) · 预计约 \(max(1,Int(ceil((eta-now)/60)))) 分钟后耗尽，比重置早约 \(max(1,Int(ceil((end-eta)/60)))) 分钟。", pool.poolKey,w.kindKey)
            }
        }
        confirmations = next
    }

    func sendSimulatedAlert(now: Double = Date().timeIntervalSince1970) -> QuotaAlert {
        let alert = QuotaAlert(
            id: "sim-\(UUID().uuidString)",
            kind: .simulated,
            poolKey: "simulated",
            kindKey: "5h",
            threshold: 10,
            title: "TokenPulse · 模拟低额度提醒",
            body: "这是一条本地模拟提醒，用于验证通知权限与面板横幅降级展示。",
            timestamp: now
        )
        recordPanelAlert(alert)
        sink.deliver(alert)
        return alert
    }

    func dismissPanelAlerts() {
        panelAlerts.removeAll()
    }

    var isPermissionDenied: Bool { sink.permissionDenied }

    private func dispatch(_ alert: QuotaAlert, quiet: Bool) {
        recordPanelAlert(alert)
        if !quiet {
            sink.deliver(alert)
        }
    }

    private func recordPanelAlert(_ alert: QuotaAlert) {
        panelAlerts.insert(alert, at: 0)
        if panelAlerts.count > 10 { panelAlerts = Array(panelAlerts.prefix(10)) }
    }
}

// MARK: - Formatting helpers

func formatPercent(_ v: Double) -> String {
    if abs(v - v.rounded()) < 0.05 { return String(format: "%.0f%%", v) }
    return String(format: "%.1f%%", v)
}

func formatThreshold(_ v: Double) -> String {
    if abs(v - v.rounded()) < 0.001 { return String(format: "%.0f%%", v) }
    return String(format: "%.1f%%", v)
}

func formatCountdown(_ seconds: Double) -> String {
    let s = max(0, Int(seconds.rounded(.down)))
    let d = s / 86400
    let h = (s % 86400) / 3600
    let m = (s % 3600) / 60
    let sec = s % 60
    if d > 0 { return String(format: "%d天 %d小时 %02d分", d, h, m) }
    if h > 0 { return String(format: "%d小时 %02d分 %02d秒", h, m, sec) }
    return String(format: "%02d:%02d", m, sec)
}

func formatResetShort(_ ts: Double) -> String {
    let d = Date(timeIntervalSince1970: ts)
    let f = DateFormatter()
    f.dateFormat = "MM/dd HH:mm"
    return f.string(from: d)
}

// The risk signal has no ETA. Each decision uses only samples available at that time.
struct RapidReview: Encodable {
    struct Decision: Encodable {
        var t:Double, remaining:Double, reason:String, confirmed:Bool=false
    }
    var pool:String, reset:Double, points:[Decision], firstHit:Double?, verified:Bool
    var outcome:String {firstHit != nil ? "首次触顶" : verified ? "观察至重置前未触顶" : "结果未知"}

    static func replay(_ history:[QuotaHistoryPoint],now:Double) -> [RapidReview] {
        let valid=history.filter { p in
            guard p.kindKey=="5h",p.t<=now,let end=p.resetsAt,p.windowMinutes==nil || p.windowMinutes==300 else{return false}
            return p.t>=end-18000 && p.t<end
        }
        var reviews=[RapidReview]()
        for (pool,series) in Dictionary(grouping:valid,by:\.poolKey) {
            for (end,group) in Dictionary(grouping:series,by:{$0.resetsAt!}) {
                let unique=Dictionary(grouping:group,by:\.t).values.compactMap{$0.min{$0.usedPercent<$1.usedPercent}}.sorted{$0.t<$1.t}
                var prev=false,left=0,lastGap = -1,lastFall = -1
                var decisions=[Decision](),hit:Double?,warned=false
                for (i,p) in unique.enumerated() {
                    while p.t-unique[left].t>900 {left+=1}
                    if i>0 {
                        if p.t-unique[i-1].t>300 {lastGap=i}
                        if unique[i-1].usedPercent-p.usedPercent>1.000001 {lastFall=i}
                    }
                    var reason="",ok=false
                    if p.remainingPercent<=0 {reason="已触顶";if hit==nil {hit=p.t}}
                    else if lastGap>left {reason="采样间隔超过 5 分钟"}
                    else if lastFall>left {reason="已用回落超过 1 个百分点"}
                    else if i-left<2 {reason="不足 3 个不同采样时刻"}
                    else if p.t-unique[left].t<300 {reason="采样跨度不足 5 分钟"}
                    else if p.remainingPercent>20 {reason="剩余高于 20%"}
                    else if p.usedPercent-unique[left].usedPercent<10 {reason="净增不足 10 个百分点"}
                    else {ok=true;reason=prev ? (warned ? "本周期已确认，去重":"连续两次确认快速消耗"):"首次满足，等待下一采样"}
                    let confirmed=ok && prev
                    if confirmed {warned=true}
                    decisions.append(Decision(t:p.t,remaining:p.remainingPercent,reason:reason,confirmed:confirmed))
                    prev=ok
                }
                // A non-zero sample far from reset cannot prove a negative outcome.
                let verified=end<=now && end-(unique.last?.t ?? 0)<=60 && lastFall<0 && lastGap<0 && (unique.first?.t ?? end)<=end-17700
                reviews.append(RapidReview(pool:pool,reset:end,points:decisions,firstHit:hit,verified:verified))
            }
        }
        return reviews.sorted{$0.reset>$1.reset}
    }
}
