import Foundation
import SQLite3
import CryptoKit

struct Usage: Codable, Equatable {
    var input = 0, cached = 0, writes = 0, output = 0, reasoning = 0, missing = 0
    var usd = 0.0
    struct Conversion: Codable, Equatable {
        var coveredUSD = 0.0
        var local = 0.0
    }
    var conversions: [String: Conversion]? = nil
    func amount(_ currency: CurrencyCode, fallback: Double) -> Double {
        if currency == .USD { return usd }
        let c = conversions?[currency.rawValue] ?? Conversion()
        return c.local + (usd - c.coveredUSD) * fallback
    }
    var total: Int { input + output }
    var hit: Double { input == 0 ? 0 : Double(cached) / Double(input) }
    static func += (a: inout Self, b: Self) {
        if let conversions = b.conversions {
            if a.conversions == nil { a.conversions = [:] }
            for (code, value) in conversions {
                a.conversions![code, default: Conversion()].coveredUSD += value.coveredUSD
                a.conversions![code, default: Conversion()].local += value.local
            }
        }
        a.input += b.input; a.cached += b.cached; a.writes += b.writes
        a.output += b.output; a.reasoning += b.reasoning; a.usd += b.usd; a.missing += b.missing
    }
    static let prices: [String: (Double, Double, Double)] = [
        "gpt-6.3-astra": (8, 0.4, 40), "gpt-6.1-terra": (1, 0.05, 5),
        "gpt-6.2-sol": (2, 0.1, 10), "gpt-6.1-sol": (2, 0.1, 10), "gpt-6-luna": (0.1, 0.01, 0.5)
    ]
    init() {}
    init(_ row: [String: Int], _ model: String, _ tier: String) {
        input = max(0, row["input_tokens"] ?? 0)
        cached = min(input, max(0, row["cached_input_tokens"] ?? 0))
        writes = min(input - cached, max(0, row["cache_write_input_tokens"] ?? 0))
        output = max(0, row["output_tokens"] ?? 0)
        reasoning = min(output, max(0, row["reasoning_output_tokens"] ?? 0))
        apply(Catalog.builtIn, model, tier)
    }
    mutating func apply(_ c: Catalog, _ m: String, _ t: String) {
        conversions = nil
        let cost = c.price(self, model: m, tier: t)
        usd = cost ?? 0; missing = cost == nil ? total : 0
    }
}

struct Sample {
    let end: Double, start: Double, tokens: Int
}

struct CompactionEvent: Codable, Equatable {
    var t: Double
    var sessionKey: String
    var project: String
    var model: String
    var beforeInput: Int
    var afterInput: Int
    var explicit: Bool // true = explicit compacted/ContextCompaction event; false = "疑似变化"
}

// Lifecycle events are kept separately so starting a task never creates a billable step.
struct TurnTrace: Codable, Equatable {
    var sid: String, tid: String, parent: String, root: String
    var project: String, projectKey: String, source: String, model: String
    var start: Double?, end: Double?, last: Double
    var state: String
    var tier = "", effort = ""
    var tools = 0
    var ttft: Double? = nil
    var key: String { sid + "|" + tid }
}

struct Record {
    let when: Date
    let model: String
    let tier: String
    let effort: String
    let duration: Double
    let result: String // "usage", "error", "rate_limit", "retry", "stop", "unknown"
    var amount: Usage
    var ttft: Double? = nil
    // P1 structured metadata
    var sessionKey: String = ""
    var parentSessionKey: String = ""
    var project: String = ""
    var source: String = "未知" // "桌面", "CLI", "其他", "未知"
    var product: String = "codex"
    var turnId: String = ""
    var rootTurnId: String = ""
    var toolCalls: Int = 0
    var contextWindow: Int = 0
    var compaction: String = "" // "", "explicit", "suspected"
    var requestModel: String = ""
    var responseModel: String = ""
    var requestId: String = ""
    var projectKey = ""
    var evidence: String? = nil
    var streamSeconds: Double? = nil
    var quotaPool: String? = nil
    var savedQuote: SavedQuoteInfo? = nil
    var deviceKey: String = "local"
    var burst:Bool?, peers:[String]?
    var ridEvidence: String?, status: String?, retries: Int?, step: Int?, eventID: String?
}

struct Entry: Codable, Equatable {
    let t: Double, m: String, s: String, e: String, d: Double, r: String
    let i: Int, c: Int, w: Int, o: Int, a: Int
    let fee: Double?, tt: Double?
    // P1/P2 fields (short keys for compact WKWebView bridge)
    let sid: String       // anonymous session key
    let psid: String      // parent session key (empty if root)
    let proj: String      // project basename (no absolute path)
    let src: String       // "桌面" / "CLI" / "其他" / "未知"
    let prod: String      // "codex" / "claude" / "custom" / "import"
    let tid: String       // anonymous turn key
    let tc: Int           // tool calls in this turn/step
    let cw: Int           // context window size (0 if unknown)
    let cmp: String       // "", "explicit", "suspected"
    let rm: String        // response model (empty if unavailable)
    let rid: String       // anonymous request ID hash (empty if unavailable)
    let streamSeconds: Double?
    let pk: String?, dev: String?, root: String?, evidence: String?
    let pool: String?
    let ridEvidence: String?, status: String?, retries: Int?, step: Int?
    let burst:Bool?, peers:[String]?
    let fxLabels: [String:String]?
    let fxs: [String: Double]?
    let sfee: Double?     // saved historical USD quote
    let sfb: Bool         // saved quote is fallback
    let sver: String      // saved rate version label
    let savedCacheSpread:Double?
    let ufee: Double?     // hypothetical uncached USD cost (for cache savings estimate)

    init(_ v: Record, currentCatalog: Catalog? = nil, savedInfo: SavedQuoteInfo? = nil, useSaved: Bool = false) {
        t = v.when.timeIntervalSince1970
        m = v.model.isEmpty ? "未知模型" : v.model
        s = Catalog.tier(v.tier)
        e = v.effort
        d = v.duration
        r = v.result
        let u = v.amount
        i = u.input; c = u.cached; w = u.writes; o = u.output; a = u.reasoning
        let activeFee: Double?
        if useSaved, let si = savedInfo {
            activeFee = u.total > 0 ? si.usd : nil
        } else {
            activeFee = u.missing == 0 && u.total > 0 ? u.usd : nil
        }
        fee = activeFee
        tt = v.ttft
        sid = v.sessionKey
        psid = v.parentSessionKey
        proj = v.project
        src = v.source
        prod = v.product
        tid = v.turnId
        tc = v.toolCalls
        cw = v.contextWindow
        cmp = v.compaction
        rm = v.responseModel
        rid = v.requestId
        pk = v.projectKey.isEmpty ? nil : v.projectKey
        dev = v.deviceKey == "local" ? nil : v.deviceKey
        root = v.rootTurnId.isEmpty ? nil : v.rootTurnId
        evidence = v.evidence
        ridEvidence = v.ridEvidence; status = v.status; retries = v.retries; step = v.step
        fxLabels = savedInfo?.labels; burst=v.burst;peers=v.peers
        streamSeconds = v.streamSeconds
        pool = v.quotaPool
        fxs = useSaved ? savedInfo?.fxRates : nil
        savedCacheSpread = useSaved ? savedInfo?.cacheSpread : nil
        sfee = savedInfo?.usd
        sfb = useSaved && (savedInfo?.isFallback ?? true)
        let custom=currentCatalog?.overrides.customTables[s]?[m] != nil
        sver = savedInfo?.rateVersion ?? (custom ? "手动价格":currentCatalog?.versionLabel ?? "")
        if useSaved, let savedInfo, !savedInfo.isFallback {
            ufee = savedInfo.uncachedUSD
        } else if let cat = currentCatalog, u.total > 0, u.missing == 0 {
            ufee = cat.uncachedEquivalentPrice(u, model: v.model, tier: v.tier)
        } else {
            ufee = nil
        }
    }
}

typealias Fields = [String: Any]

private let stamp: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()
private let secondsStamp = ISO8601DateFormatter()

// Rollouts normally use UTC seconds or milliseconds. Keep the original parser for
// offsets and other precisions so old timestamps retain their exact grouping keys.
private let utcSeconds = Date.ISO8601FormatStyle()
private let utcMillis = Date.ISO8601FormatStyle(includingFractionalSeconds:true)

private let utcShape = #/[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]{3})?Z/#

func parseISO8601(_ ts: String) -> Date? {
    if ts.hasSuffix("Z"), ts.utf8.count == 20 || ts.utf8.count == 24,
       ts.wholeMatch(of: utcShape) != nil {
        if ts.utf8.count == 20, let date = try? utcSeconds.parse(ts) { return date }
        if let date = try? utcMillis.parse(ts) {
            // Match ISO8601DateFormatter's rounding from integer Unix milliseconds.
            return Date(timeIntervalSince1970:(date.timeIntervalSince1970 * 1000).rounded() / 1000)
        }
    }
    return stamp.date(from: ts) ?? secondsStamp.date(from: ts)
}

func classifySource(originator: String?, sourceAny: Any?, threadSource: String?) -> String {
    let orig = (originator ?? "").lowercased()
    let ts = (threadSource ?? "").lowercased()
    var srcStr = ""
    if let s = sourceAny as? String {
        srcStr = s.lowercased()
    } else if let dict = sourceAny as? Fields {
        if dict["subagent"] != nil { return "其他" }
        srcStr = dict.keys.joined(separator: ",").lowercased()
    }
    let combined = [orig, srcStr, ts].joined(separator: " ")
    if combined.contains("desktop") || srcStr == "vscode" || srcStr == "app" || orig.contains("codex desktop") {
        return "桌面"
    }
    if orig.contains("cli") || srcStr == "cli" || srcStr == "exec" || orig.contains("terminal") {
        return "CLI"
    }
    if !orig.isEmpty || !srcStr.isEmpty || !ts.isEmpty {
        return "其他"
    }
    return "未知"
}

func extractIntDict(_ any: Any?) -> [String: Int]? {
    guard let dict = any as? Fields else { return nil }
    var res = [String: Int]()
    for (k, v) in dict {
        if let n=numberValue(v), let i=Int(exactly:n.rounded()) {res[k]=i}
    }
    return !dict.isEmpty && res.isEmpty ? nil : res
}

final class Rollout {
    var fileKey = ""
    var offset: UInt64 = 0, inode: UInt64 = 0
    // observedSize includes an incomplete tail. offset only advances past complete records.
    var observedSize: UInt64 = 0
    var anchor: SHA256.Digest?
    var pendingQuota = [QuotaEventSample]()
    private var failedTurns = Set<String>()
    private var seenFailures = Set<SHA256.Digest>()
    var changed = Date.distantPast

    func fingerprint(_ url: URL) throws -> SHA256.Digest? {
        guard offset > 0 else { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let length = Int(min(offset, 1024))
        try handle.seek(toOffset: offset - UInt64(length))
        guard let bytes = try handle.read(upToCount: length), bytes.count == length else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var hash=SHA256()
        if offset>UInt64(length) {
            try handle.seek(toOffset:0)
            guard let head=try handle.read(upToCount:length),head.count==length else {
                throw CocoaError(.fileReadCorruptFile)
            }
            hash.update(data:head)
        }
        hash.update(data:bytes)
        return hash.finalize()
    }
    var effort = "", first: Int? = nil, taskStart = 0.0
    var model = "", tier = "", previous = [String: Int]()
    var events = [Record](), samples = [Sample]()
    var quotaSamples = [QuotaEventSample]()
    var compactions = [CompactionEvent]()
    var total = Usage(), boundary = 0.0, finalTime = 0.0

    // P1 session & turn state
    var sessionKey = ""
    var parentSessionKey = ""
    var project = ""
    var source = "未知"
    var accountKey: String? = nil
    var contextWindow = 0
    var lastInputTokens = 0
    var lastModel = ""
    var pendingCompaction = false
    var stepCounts = [String:Int]()
    var currentTurnId = ""
    var currentRootTurnId = ""
    var currentTurnTools = 0
    var projectKey = ""
    var turns: [String: TurnTrace] = [:]
    private var ownerThread: String?
    private var ownedSince: Double?
    var pendingResponses: [(time: Double, id: String, model: String)] = []
    // Only explicit millisecond timings can supply per-step latency or stream duration.
    private func timing(_ keys: [String], in fields: [Fields]) -> Double? {
        for item in fields {
            for source in [item, item["timing"] as? Fields, item["timings"] as? Fields].compactMap({$0}) {
                for key in keys {
                    if let ms = numberValue(source[key]), ms >= 0 { return ms }
                }
            }
        }
        return nil
    }

    private func latencySeconds(_ fields: [Fields]) -> Double? {
        timing(["time_to_first_token_ms", "ttft_ms", "ttftMs", "timeToFirstTokenMs"], in: fields).map { $0 / 1000 }
    }

    private func touch(_ at: Double, start: Bool = false, end: String? = nil, latency: Double? = nil) {
        guard !currentTurnId.isEmpty else { return }
        var t = turns[currentTurnId] ?? TurnTrace(sid: sessionKey, tid: currentTurnId,
            parent: parentSessionKey, root: currentRootTurnId, project: project, projectKey: projectKey,
            source: source, model: model, start: nil, end: nil, last: at, state: "unknown")
        if start { t.start = at; t.state = "running" }
        if let end { t.end = at; t.state = end; t.ttft = latency }
        t.last = max(t.last, at)
        if !model.isEmpty { t.model = model }
        t.tier = tier; t.effort = effort
        if !currentRootTurnId.isEmpty { t.root = currentRootTurnId }
        turns[currentTurnId] = t
    }
    private func tool(at time: Double) {
        currentTurnTools += 1
        touch(time)
        turns[currentTurnId]?.tools += 1
    }

    init(fileKey: String = "") {
        self.fileKey = fileKey
        if !fileKey.isEmpty {
            self.sessionKey = anonKey(fileKey, prefix: "s")
        }
    }

    func ingest(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? Fields,
              let ts = json["timestamp"] as? String,
              let date = parseISO8601(ts) else { return }
        let time = date.timeIntervalSince1970
        let topType = json["type"] as? String ?? ""

        // Fast synthetic metadata emitted by Reader.c for large compacted / tool lines
        if topType == "_tp_meta" {
            let kind = json["kind"] as? String ?? ""
            if kind == "compacted" {
                pendingCompaction = true
            } else if kind == "tool" {
                tool(at: time)
            }
            return
        }

        if topType == "compacted" {
            pendingCompaction = true
            return
        }

        guard let p = json["payload"] as? Fields else { return }

        if let ownedSince, time < ownedSince - 1, topType != "session_meta" {
            // Ignore historical control events embedded in a fork; preserve actual usage records.
            if topType == "event_msg" && (p["type"] as? String) != "token_count" { return }
        }
        if topType == "session_meta" {
            // A child rollout may include its parent's session_meta. The first thread owns the file.
            if let rawSid = (p["id"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) ?? (p["session_id"] as? String), !rawSid.isEmpty {
                let candidate = anonKey(rawSid, prefix: "s")
                if let ownerThread, ownerThread != candidate { return }
                if ownerThread == nil, p["parent_thread_id"] != nil, let ts = p["timestamp"] as? String {
                    ownedSince = parseISO8601(ts)?.timeIntervalSince1970
                }
                ownerThread = candidate
                sessionKey = candidate
            }
            if let parentRaw = (p["parent_thread_id"] as? String) ?? (p["forked_from_id"] as? String), !parentRaw.isEmpty {
                parentSessionKey = anonKey(parentRaw, prefix: "s")
            } else if let srcDict = p["source"] as? Fields,
                      let sub = srcDict["subagent"] as? Fields,
                      let spawn = sub["thread_spawn"] as? Fields,
                      let parentRaw = spawn["parent_thread_id"] as? String, !parentRaw.isEmpty {
                parentSessionKey = anonKey(parentRaw, prefix: "s")
            }
            if let cwd = p["cwd"] as? String, !cwd.isEmpty {
                projectKey = anonKey(URL(fileURLWithPath: cwd).standardizedFileURL.path, prefix: "p")
                let base = URL(fileURLWithPath: cwd).lastPathComponent
                if !base.isEmpty && base != "/" { project = base }
            }
            // Only trustworthy account/workspace IDs — NEVER fabricate from plan_type, cwd, or model!
            if let acct = (p["creator_account_id"] as? String) ?? (p["account_id"] as? String) ?? (p["workspace_id"] as? String),
               !acct.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                accountKey = acct
            }
            if let cw = numberValue(p["context_window"]), cw > 0 {
                contextWindow = Int(cw)
            }
            let detected = classifySource(
                originator: p["originator"] as? String,
                sourceAny: p["source"],
                threadSource: p["thread_source"] as? String
            )
            if detected != "未知" || source == "未知" { source = detected }
            return
        }

        if topType == "turn_context" {
            if let raw = p["turn_id"] as? String, anonKey(raw, prefix: "t") != currentTurnId {
                currentRootTurnId = ""
                pendingResponses.removeAll()
            }
            effort = p["effort"] as? String ?? effort
            if let m = p["model"] as? String, !m.isEmpty { model = m }
            if let s = p["service_tier"] as? String { tier = s }
            if let tid = p["turn_id"] as? String, !tid.isEmpty { currentTurnId = anonKey(tid, prefix: "t") }
            if let rtid = p["root_turn_id"] as? String, !rtid.isEmpty { currentRootTurnId = anonKey(rtid, prefix: "t") }
            if project.isEmpty, let cwd = p["cwd"] as? String, !cwd.isEmpty {
                projectKey = anonKey(URL(fileURLWithPath: cwd).standardizedFileURL.path, prefix: "p")
                let base = URL(fileURLWithPath: cwd).lastPathComponent
                if !base.isEmpty && base != "/" { project = base }
            }
            return
        }

        if topType == "token_usage_record" {
            // Capture returned model & response_id as routing evidence only; NEVER double count usage!
            let rm = p["model"] as? String ?? ""
            let rid = (p["response_id"] as? String) ?? (p["request_id"] as? String) ?? ""
            pendingResponses.removeAll { time - $0.time > 120 }
            if pendingResponses.count >= 64 { pendingResponses.removeFirst() }
            pendingResponses.append((time, rid.isEmpty ? "" : anonKey(rid, prefix: "r"), rm))
            return
        }

        guard topType == "event_msg" else { return }
        switch p["type"] as? String {
        case "thread_settings_applied":
            if let t = p["thread_settings"] as? Fields {
                effort = t["reasoning_effort"] as? String ?? ""
                model = t["model"] as? String ?? model
                tier = t["service_tier"] as? String ?? ""
            }
        case "task_started":
            if let prev = turns[currentTurnId], prev.state == "running",
               let raw = p["turn_id"] as? String, anonKey(raw, prefix: "t") != currentTurnId {
                turns[currentTurnId]?.state = "unknown"
            }
            pendingResponses.removeAll()
            if let id = p["turn_id"] as? String, anonKey(id, prefix: "t") != currentTurnId { currentRootTurnId = "" }
            boundary = time; finalTime = 0; first = nil; taskStart = time
            currentTurnTools = 0
            if let tid = p["turn_id"] as? String, !tid.isEmpty { currentTurnId = anonKey(tid, prefix: "t") }
            if let rtid = p["root_turn_id"] as? String, !rtid.isEmpty { currentRootTurnId = anonKey(rtid, prefix: "t") }
            if let cw = numberValue(p["model_context_window"]), cw > 0 { contextWindow = Int(cw) }
            touch(time, start: true)
        case "task_complete":
            let latency = latencySeconds([p])
            let failed = p["error"] != nil && !(p["error"] is NSNull) && (p["error"] as? String) != ""
            let outcome = failed ? classifyOutcome(rawType: "error", detail: p["error"] as? String ?? "") : "done"
            if let id = p["turn_id"] as? String, !id.isEmpty {
                let completing = anonKey(id, prefix: "t")
                if currentTurnId != completing {
                    guard var turn = turns[completing], turn.end == nil else { return }
                    turn.end = time
                    turn.state = failed ? "error" : "done"
                    turn.last = max(turn.last, time)
                    turn.ttft = latency
                    if let latency, let i = events.firstIndex(where: { $0.turnId == completing && $0.result == "usage" }),
                       events[i].ttft == nil { events[i].ttft = latency }
                    turns[completing] = turn
                    if failed && failedTurns.insert(completing).inserted {
                        var rec = Record(when:date, model:turn.model, tier:turn.tier, effort:turn.effort,
                                         duration:max(0,time - (turn.start ?? time)), result:outcome, amount:Usage())
                        rec.sessionKey = turn.sid; rec.parentSessionKey = turn.parent
                        rec.project = turn.project; rec.projectKey = turn.projectKey
                        rec.source = turn.source; rec.product = "codex"
                        rec.turnId = completing; rec.rootTurnId = turn.root; rec.requestModel = turn.model
                        events.append(rec)
                    }
                    return
                }
            }
            touch(time, end: failed ? "error" : "done", latency: latency)
            if let i = first, events.indices.contains(i), events[i].turnId == currentTurnId, events[i].ttft == nil {
                events[i].ttft = latency
            }
            if failed && (currentTurnId.isEmpty || failedTurns.insert(currentTurnId).inserted) {
                events.append(makeNonUsageRecord(date: date, time: time, result: outcome))
            }
            first = nil; taskStart = 0; boundary = 0; currentTurnTools = 0
            currentTurnId = ""; currentRootTurnId = ""; pendingResponses.removeAll()
        case "turn_aborted", "error", "rate_limit_exceeded", "retry":
            let rawType = p["type"] as? String ?? "unknown"
            let detail = (p["reason"] as? String) ?? (p["message"] as? String) ?? (p["error"] as? String) ?? ""
            let state = classifyOutcome(rawType: rawType, detail: detail)
            let target=(p["turn_id"] as? String).flatMap { $0.isEmpty ? nil : anonKey($0,prefix:"t") } ?? currentTurnId
            // Hash the canonical payload, including request and retry step, without retaining text.
            if let payload=try? JSONSerialization.data(withJSONObject:p,options:.sortedKeys) {
                var digest=SHA256()
                digest.update(data:Data("\(target)|\(ts)|".utf8))
                digest.update(data:payload)
                guard seenFailures.insert(digest.finalize()).inserted else {return}
            }
            if !target.isEmpty && (state == "error" || state == "rate_limit") {
                failedTurns.insert(target)
            }
            let rid=(p["request_id"] as? String) ?? (p["response_id"] as? String) ?? ""
            if target != currentTurnId {
                // A late event must not borrow metadata or reset the active turn's clocks.
                let turn=turns[target]
                var rec=Record(when:date,model:turn?.model ?? "",tier:turn?.tier ?? "",effort:turn?.effort ?? "",
                               duration:max(0,time-(turn?.start ?? time)),result:state,amount:Usage())
                rec.turnId=target;rec.rootTurnId=turn?.root ?? ""
                rec.sessionKey=turn?.sid ?? sessionKey;rec.parentSessionKey=turn?.parent ?? parentSessionKey
                rec.project=turn?.project ?? project;rec.projectKey=turn?.projectKey ?? projectKey
                rec.source=turn?.source ?? source;rec.product="codex";rec.requestModel=rec.model
                if !rid.isEmpty {rec.requestId=anonKey(rid,prefix:"r")}
                events.append(rec)
                if var t=turn, t.end==nil {
                    t.last=max(t.last,time)
                    if rawType=="turn_aborted" {t.end=time;t.state="stop"}
                    else if state=="error" || state=="rate_limit" {t.state="error"}
                    turns[target]=t
                }
                return
            }
            var rec = makeNonUsageRecord(date: date, time: time, result: state)
            if !rid.isEmpty {rec.requestId=anonKey(rid,prefix:"r")}
            events.append(rec)
            if rawType == "turn_aborted" {
                touch(time, end: "stop")
                first = nil; taskStart = 0; currentTurnId = ""; currentRootTurnId = ""; boundary = 0
            } else {
                touch(time)
            }
            currentTurnTools = 0; pendingResponses.removeAll()
        case "item_completed":
            if let item = p["item"] as? Fields, let itype = item["type"] as? String {
                if itype == "AgentMessage", item["phase"] as? String == "final_answer" {
                    finalTime = time
                } else if itype == "ContextCompaction" {
                    pendingCompaction = true
                } else if itype != "UserMessage" && itype != "Reasoning" && itype != "AgentMessage" {
                    tool(at: time)
                }
            }
        case "token_count":
            // P0-01: ALWAYS parse rate_limits FIRST before token deduplication!
            // Even when info == nil or total_token_usage hasn't changed, rate_limits may update.
            let eventAccount = (p["account_id"] as? String) ?? (p["workspace_id"] as? String) ?? accountKey
            touch(time)
            var eventPool: String?
            if let rl = p["rate_limits"] as? Fields,
               let qSample = QuotaParser.parseRateLimits(rl, sampledAt: time, accountKey: eventAccount, product: "codex", source: "Codex 日志") {
                quotaSamples.append(qSample)
                eventPool = QuotaStore.poolKey(product: qSample.product, accountKey: qSample.accountKey, limitId: qSample.limitId)
            }

            // Original Token deduplication
            guard let info = p["info"] as? Fields,
                  let cum = extractIntDict(info["total_token_usage"]),
                  cum != previous,
                  let last = extractIntDict(info["last_token_usage"]) else { return }

            if let cw = numberValue(info["model_context_window"]), cw > 0 {
                contextWindow = Int(cw)
            }
            let u = Usage(last, model, tier)
            if finalTime > boundary, time - finalTime < 2, u.output - u.reasoning >= 80 {
                samples.append(Sample(end: finalTime, start: boundary, tokens: u.output - u.reasoning))
            }
            if first == nil { first = events.count }

            // Compaction tracking (P1-06)
            var compFlag = ""
            if pendingCompaction {
                compFlag = "explicit"
                compactions.append(CompactionEvent(
                    t: time, sessionKey: sessionKey, project: project,
                    model: model, beforeInput: lastInputTokens, afterInput: u.input, explicit: true
                ))
                pendingCompaction = false
            } else if lastInputTokens >= 16_000 && u.input > 0 && lastModel == model &&
                      Double(u.input) <= Double(lastInputTokens) * 0.6 {
                compFlag = "suspected"
                compactions.append(CompactionEvent(
                    t: time, sessionKey: sessionKey, project: project,
                    model: model, beforeInput: lastInputTokens, afterInput: u.input, explicit: false
                ))
            }

            // Routing & request ID evidence (P1-09)
            let directRespModel = (info["response_model"] as? String) ?? (p["response_model"] as? String) ?? ""
            let directId = (info["request_id"] as? String) ?? (p["request_id"] as? String)
                ?? (info["response_id"] as? String) ?? (p["response_id"] as? String) ?? ""
            var reqId = directId.isEmpty ? "" : anonKey(directId, prefix: "r")
            var respModel = directRespModel
            var evidence: String? = directRespModel.isEmpty ? nil : "direct"
            let nearby = pendingResponses.indices.filter { abs(time - pendingResponses[$0].time) <= 2 }
            let match = reqId.isEmpty ? nil : pendingResponses.lastIndex { $0.id == reqId }
            if let index = match ?? (nearby.count == 1 ? nearby.first : nil) {
                let other = pendingResponses[index]
                if reqId.isEmpty || other.id.isEmpty || other.id == reqId {
                    pendingResponses.remove(at: index)
                    if reqId.isEmpty { reqId = other.id }
                    if respModel.isEmpty, !other.model.isEmpty {
                        respModel = other.model
                        evidence = match == nil ? "nearby" : "id"
                    }
                }
            }
            // Ambiguous evidence must not leak into a later step.
            if match == nil { pendingResponses.removeAll { abs(time - $0.time) <= 2 } }

            var rec = Record(
                when: date,
                model: model,
                tier: tier,
                effort: effort,
                duration: boundary > 0 ? max(0, time - boundary) : 0,
                result: "usage",
                amount: u
            )
            rec.quotaPool = eventPool
            rec.evidence = evidence
            rec.ridEvidence = reqId.isEmpty ? nil : (directId.isEmpty ? "nearby" : "direct")
            if !currentTurnId.isEmpty {
                rec.step = stepCounts[currentTurnId, default:0]
                stepCounts[currentTurnId, default:0] += 1
            }
            rec.ttft = latencySeconds([info, p])
            if let ms = timing(["streaming_duration_ms", "streamingDurationMs", "streamingMs", "streaming_ms"], in: [info, p]) {
                rec.streamSeconds = Stream.validDuration(ms: ms, elapsed: rec.duration, visibleTokens: u.output - u.reasoning)
                if rec.streamSeconds==nil {rec.burst=true}
            }
            rec.sessionKey = sessionKey.isEmpty ? anonKey(fileKey, prefix: "s") : sessionKey
            rec.parentSessionKey = parentSessionKey
            rec.project = project
            rec.projectKey = projectKey
            rec.source = source
            rec.product = "codex"
            rec.turnId = currentTurnId
            rec.rootTurnId = currentRootTurnId
            rec.toolCalls = currentTurnTools
            rec.contextWindow = contextWindow
            rec.compaction = compFlag
            rec.requestModel = model
            rec.responseModel = respModel
            rec.requestId = reqId

            events.append(rec)
            previous = cum; boundary = time; finalTime = 0; total += u
            lastInputTokens = u.input; lastModel = model; currentTurnTools = 0
        default: break
        }
    }

    private func makeNonUsageRecord(date: Date, time: Double, result: String) -> Record {
        var rec = Record(
            when: date,
            model: model,
            tier: tier,
            effort: effort,
            duration: taskStart > 0 ? max(0, time - taskStart) : 0,
            result: result,
            amount: Usage()
        )
        rec.sessionKey = sessionKey.isEmpty ? anonKey(fileKey, prefix: "s") : sessionKey
        rec.parentSessionKey = parentSessionKey
        rec.project = project
        rec.projectKey = projectKey
        rec.source = source
        rec.product = "codex"
        rec.turnId = currentTurnId
        rec.rootTurnId = currentRootTurnId
        rec.toolCalls = currentTurnTools
        rec.contextWindow = contextWindow
        rec.requestModel = model
        return rec
    }

    private func classifyOutcome(rawType: String, detail: String) -> String {
        let lower = detail.lowercased()
        if rawType == "rate_limit_exceeded" || lower.contains("rate_limit") || lower.contains("rate limit") || lower.contains("429") || lower.contains("quota") {
            return "rate_limit"
        }
        if rawType == "retry" || lower.contains("retry") {
            return "retry"
        }
        if rawType == "error" { return "error" }
        if rawType == "turn_aborted" { return "stop" }
        return "unknown"
    }

    // Read complete JSONL records only. Avoid decoding prompts, tool output and message bodies.
    func read(_ url: URL) throws -> Int {
        let prevQuotaCount = quotaSamples.count
        let result = scanUsage(url.path, Int64(offset), url.pathExtension == "zst" ? 1 : 0, Unmanaged.passUnretained(self).toOpaque()) { obj, raw, length in
            autoreleasepool {
                Unmanaged<Rollout>.fromOpaque(obj!).takeUnretainedValue().ingest(Data(bytes: raw!, count: length))
            }
        }
        guard result >= 0 else { throw CocoaError(.fileReadCorruptFile) }
        offset = UInt64(result)
        return quotaSamples.count - prevQuotaCount
    }
}

struct MonitorRow {
    let turn: TurnTrace
    var usage = Usage(), input = 0, window = 0
    var last = 0.0
}

struct Snapshot {
    // Day used to compute day/month totals. Synthetic snapshots may have no clock.
    var accountingDay: Date?
    var recent = [MonitorRow]()
    var entries = [Entry]()
    var turns = [TurnTrace]()
    var revision = 0
    var quotaRevision = 0
    var quota = QuotaState()
    var compactions = [CompactionEvent]()
    var day = Usage(), month = Usage(), session = Usage()
    var bars = [Int](repeating: 0, count: 7)
    var model = "", tier = "", updated = Date.distantPast, errors = 0
    var days = [String](), recentRate = 0.0
    var readableFiles = 0
    var addedRecords=0, skippedFiles=0
    var lastScanAt = Date.distantPast
    var latestContextTokens = 0
    var latestContextWindow = 0
    var uncachedDayUsd = 0.0
    var uncachedMonthUsd = 0.0
}

final class Ledger {
    let root: URL
    let quotaStore: QuotaStore
    var pricingHistory: PricingHistoryStore?
    var pricingMode: PricingMode = .current { didSet { if oldValue != pricingMode { revision += 1 } } }
    var fallbackFX: Double = 7.0
    var currentQuote = Quote()
    private var historyRevision = -1
    var externalRecords: [Record] = [] { didSet { revision += 1 } }
    var importedRecords: [Record] = [] { didSet { revision += 1 } }

    init(_ root: URL, quotaStore: QuotaStore = QuotaStore(loadPersisted: false), pricingHistory: PricingHistoryStore? = nil) {
        self.root = root
        self.quotaStore = quotaStore
        self.pricingHistory = pricingHistory
    }

    var files = [String: Rollout]()
    var errors = 0, revision = 0
    var pricing = Catalog.builtIn { didSet { revision += 1 } }
    var cached: Snapshot?
    private var lastSnapshotTime = Date.distantPast
    private var nextEventTime = Date.distantFuture
    private struct Candidate {
        let url: URL
        let isZst: Bool
        let bytes: UInt64
        let inode: UInt64
        let mtime: Date
    }
    private var archived: [Candidate] = []
    private var archiveStamp: Date?
    private var archiveScan = Date.distantPast
    private var activeKeys = Set<String>()
    var readableFiles = 0
    var addedRecords=0, skippedFiles=0
    var lastScanAt = Date.distantPast
    var hasCompletedInitialScan = false

    /// Scans sessions & archived_sessions. Returns newly ingested quota updates for live alert evaluation.
    @discardableResult
    func scan(persistQuota: Bool = true, background: Bool = false, force: Bool = false, now: Double = Date().timeIntervalSince1970) -> [(pool: QuotaPoolSnapshot, window: QuotaWindowSnapshot, previous: QuotaWindowSnapshot?)] {
        let priorRecords=files.values.reduce(0){$0+$1.events.count}
        errors = 0
        skippedFiles=0
        readableFiles = 0
        let fm = FileManager.default
        // Collect candidates per canonical key so duplicates across sessions & archived_sessions are deduplicated cleanly
        var candidates = [String: Candidate]()
        func consider(_ cand: Candidate) {
            let url = cand.url
            let key = cand.isZst ? url.deletingPathExtension().lastPathComponent : url.lastPathComponent
            if let old = candidates[key] {
                skippedFiles += 1
                guard (!cand.isZst && old.isZst && cand.mtime >= old.mtime) ||
                      (cand.isZst == old.isZst && cand.bytes > old.bytes) else { return }
            }
            candidates[key] = cand
        }
        func enumerate(_ dir: URL, visit: (Candidate) -> Void) {
            // A single stat supplies size, replacement identity and modification time.
            guard let it = fm.enumerator(at: dir, includingPropertiesForKeys: [], options: .skipsHiddenFiles,
                    errorHandler: { _,_ in self.errors += 1; return true }) else { errors += 1; return }
            for case let url as URL in it {
                let name = url.lastPathComponent
                let zipped = name.hasSuffix(".jsonl.zst")
                guard name.hasPrefix("rollout-"), zipped || name.hasSuffix(".jsonl") else { continue }
                var info = stat()
                guard url.withUnsafeFileSystemRepresentation({ path in
                    guard let path else { return false }
                    return stat(path, &info) == 0
                }), info.st_size >= 0 else { errors += 1; continue }
                let stamp = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
                visit(Candidate(url:url, isZst:zipped, bytes:UInt64(info.st_size),
                                inode:UInt64(info.st_ino), mtime:Date(timeIntervalSince1970:stamp)))
            }
        }
        let live = root.appendingPathComponent("sessions")
        enumerate(live, visit:consider)
        let keys = Set(candidates.keys)
        let moved = !activeKeys.isSubset(of:keys)
        activeKeys = keys
        let dir = root.appendingPathComponent("archived_sessions")
        let stamp = try? dir.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate
        // Explicit scans, wake, an archive move or a changed directory bypass the idle cache.
        if !background || moved || stamp != archiveStamp || abs(archiveScan.timeIntervalSinceNow) >= 30 {
            let priorErrors = errors
            var next = [Candidate]()
            if fm.fileExists(atPath:dir.path) { enumerate(dir) { next.append($0) } }
            if priorErrors == errors {
                archived = next; archiveStamp = stamp; archiveScan = Date()
            } else { archiveScan = .distantPast }
        }
        for candidate in archived { consider(candidate) }

        var newQuotaSamples = [QuotaEventSample]()
        let seen = Set(candidates.keys)

        for (key, cand) in candidates {
            do {
                var f = files[key] ?? Rollout(fileKey: key)
                let missingAnchor = f.offset > 0 && f.anchor == nil
                let changed = force || missingAnchor || f.inode != cand.inode || f.observedSize != cand.bytes || f.changed != cand.mtime
                if changed {
                    var reset = force || missingAnchor || f.inode != cand.inode || cand.bytes <= f.observedSize || cand.isZst
                    if !reset && f.offset > 0 {
                        reset = try f.fingerprint(cand.url) != f.anchor
                    }
                    if reset { f = Rollout(fileKey: key) }
                    let start = f.quotaSamples.count
                    let oldOffset = f.offset
                    if cand.bytes > 0 {
                        _ = try f.read(cand.url)
                        // A concurrent truncation may invalidate the anchor after the read.
                        // In that case force revalidation rather than dropping already decoded updates.
                        if f.offset != oldOffset { f.anchor = try? f.fingerprint(cand.url) }
                    }
                    for sample in f.quotaSamples[start...] {
                        if sample.sampledAt <= now { newQuotaSamples.append(sample) }
                        else { f.pendingQuota.append(sample) }
                    }
                    f.observedSize = max(cand.bytes, f.offset)
                    if reset || f.offset != oldOffset { revision += 1 }
                }
                if !f.pendingQuota.isEmpty {
                    f.pendingQuota.removeAll { sample in
                        guard sample.sampledAt <= now else { return false }
                        newQuotaSamples.append(sample)
                        return true
                    }
                }
                f.inode = cand.inode
                f.changed = cand.mtime
                files[key] = f
                readableFiles += 1
            } catch {
                errors += 1
            }
        }

        if errors == 0 && files.count != seen.count {
            revision += 1
            files = files.filter { seen.contains($0.key) }
        }

        addedRecords=max(0,files.values.reduce(0){$0+$1.events.count}-priorRecords)
        if errors==0 { lastScanAt = Date() }
        let updates = quotaStore.ingest(newQuotaSamples, persist: persistQuota)
        if !updates.isEmpty {
            // Invalidate cached snapshot whenever quota updates even if token counts did not change!
            cached = nil
        }
        hasCompletedInitialScan = true
        return updates
    }

    func snapshot(_ now: Date) -> Snapshot {
        let history = pricingHistory?.read()
        if let version = history?.revision, version != historyRevision {
            historyRevision = version
            revision += 1
        }
        var s = Snapshot()
        s.quotaRevision = quotaStore.state.revision
        s.quota = quotaStore.state
        s.readableFiles = readableFiles
        s.lastScanAt = lastScanAt;s.addedRecords=addedRecords;s.skippedFiles=skippedFiles

        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        s.accountingDay = today
        if let c = cached, c.accountingDay != today || now < lastSnapshotTime || now >= nextEventTime {
            revision += 1
        }
        s.revision = revision
        lastSnapshotTime = now
        if var c = cached, c.revision == revision, c.quotaRevision == s.quotaRevision, c.errors == errors {
            c.lastScanAt = lastScanAt
            c.readableFiles = readableFiles
            c.addedRecords = addedRecords
            c.skippedFiles = skippedFiles
            return c
        }
        nextEventTime = .distantFuture
        func due(_ date: Date) -> Bool {
            if date <= now { return true }
            nextEventTime = min(nextEventTime, date)
            return false
        }
        let month = cal.dateInterval(of: .month, for: today)!.start
        let dates = (-6...0).map { cal.date(byAdding: .day, value: $0, to: today)! }
        s.days = dates.map { String(cal.component(.day, from: $0)) }
        s.errors = errors

        let useSaved = pricingMode == .saved
        var latestCtxTime = Date.distantPast

        func processRecord(_ raw: Record, isLocalCodex: Bool) -> (Entry, Usage) {
            var e = raw
            e.amount.apply(pricing, e.model, e.tier)
            let savedInfo: SavedQuoteInfo? = {
                if let existing = e.savedQuote { return existing }
                if useSaved, let history, e.amount.total > 0 {
                    return PricingHistoryStore.quoteInfo(days: history.days,
                        for: e.amount, model: e.model, tier: e.tier,
                        at: e.when.timeIntervalSince1970,
                        currentCatalog: pricing, currentQuote: currentQuote, fallbackFX: fallbackFX
                    )
                }
                return nil
            }()
            if useSaved, let si = savedInfo, e.amount.total > 0 {
                if let u = si.usd {
                    e.amount.usd = u; e.amount.missing = 0
                    e.amount.conversions = si.fxRates?.mapValues { Usage.Conversion(coveredUSD: u, local: u * $0) }
                } else {
                    e.amount.usd = 0; e.amount.missing = e.amount.total
                }
            }
            let entry = Entry(e, currentCatalog: pricing, savedInfo: savedInfo, useSaved: useSaved)
            if e.when >= month {
                s.month += e.amount
                if let uf = entry.ufee { s.uncachedMonthUsd += uf }
            }
            if e.when >= today {
                s.day += e.amount
                if let uf = entry.ufee { s.uncachedDayUsd += uf }
            }
            if let i = dates.lastIndex(where: { $0 <= e.when }) {
                s.bars[i] += e.amount.total
            }
            if isLocalCodex && e.result == "usage" && e.when > latestCtxTime {
                latestCtxTime = e.when
                s.latestContextTokens = e.amount.input
                s.latestContextWindow = e.contextWindow
            }
            return (entry, e.amount)
        }

        s.entries.reserveCapacity(files.values.reduce(0) { $0 + $1.events.count } + externalRecords.count + importedRecords.count)

        var monitor = [String: MonitorRow]()
        var dueQuota = [QuotaEventSample]()
        for f in files.values {
            var subtotal = Usage()
            var latest: Record?
            for sample in f.pendingQuota where due(Date(timeIntervalSince1970: sample.sampledAt)) {
                dueQuota.append(sample)
            }
            s.compactions.append(contentsOf: f.compactions.filter { due(Date(timeIntervalSince1970:$0.t)) })
            for turn in f.turns.values where due(Date(timeIntervalSince1970:turn.last)) {
                s.turns.append(turn)
                monitor[turn.key] = MonitorRow(turn: turn)
            }
            for e in f.events where due(e.when) {
                let (entry, u) = processRecord(e, isLocalCodex: true)
                s.entries.append(entry)
                subtotal += u
                if e.result == "usage" && e.when >= (latest?.when ?? .distantPast) { latest = e }
                if e.result == "usage", !e.turnId.isEmpty {
                    let k = e.sessionKey + "|" + e.turnId
                    if var row = monitor[k] { row.usage += u; monitor[k] = row }
                    if entry.t >= (monitor[k]?.last ?? 0) {
                        monitor[k]?.last = entry.t; monitor[k]?.input = entry.i; monitor[k]?.window = entry.cw
                    }
                }
            }
            if let latest, latest.when > s.updated {
                s.recentRate = latest.duration >= 0.25 ? Double(latest.amount.output) / latest.duration : 0
                s.updated = latest.when; s.session = subtotal; s.model = latest.model; s.tier = latest.tier
            }
        }
        // A snapshot can be requested between scans. Persistence and alerts belong to scan().
        if !dueQuota.isEmpty {
            s.quota = quotaStore.projecting(dueQuota)
            s.quotaRevision = s.quota.revision
        }

        for e in externalRecords where due(e.when) {
            s.entries.append(processRecord(e, isLocalCodex: false).0)
        }
        let localIDs = importedRecords.isEmpty ? Set<String>() : Set(s.entries.filter { $0.prod == "codex" }.map { EventID.local($0) })
        for e in importedRecords where due(e.when) && !localIDs.contains(e.eventID ?? "") {
            s.entries.append(processRecord(e, isLocalCodex: false).0)
        }

        s.turns.sort { $0.last > $1.last }
        let recent = s.turns.compactMap { monitor[$0.key] }.filter {
            $0.usage.total > 0 || $0.turn.state == "running" || $0.turn.state == "error" || $0.turn.state == "stop"
        }
        func active(_ x: MonitorRow) -> Bool { x.turn.state == "running" && now.timeIntervalSince1970-x.turn.last < 900 }
        s.recent = Array((recent.filter(active) + recent.filter { !active($0) }).prefix(24))
        s.entries.sort {
            if $0.t != $1.t {return $0.t > $1.t}
            if $0.sid != $1.sid {return $0.sid<$1.sid}
            if $0.rid != $1.rid {return $0.rid<$1.rid}
            return ($0.step ?? 0)<($1.step ?? 0)
        }
        s.compactions.sort { $0.t > $1.t }
        cached = s
        return s
    }
}
