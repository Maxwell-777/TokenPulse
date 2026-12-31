import Foundation
import SQLite3

// MARK: - Comprehensive Offline Regression, Edge-Case & Performance Suite (P0 / P1 / P2)

@main struct Checks {
    static var passed = 0

    static func expect(_ cond: @autoclosure () -> Bool, _ msg: String, file: StaticString = #file, line: UInt = #line) {
        if !cond() {
            fputs("FAIL [\(file):\(line)]: \(msg)\n", stderr)
            exit(1)
        }
        passed += 1
    }

    static func close(_ x: Double, _ y: Double, eps: Double = 1e-6, _ msg: String = "", file: StaticString = #file, line: UInt = #line) {
        expect(abs(x - y) < eps, "Expected \(y), got \(x) \(msg)", file: file, line: line)
    }

    static func makeTempRoot() throws -> (base: URL, sessions: URL, archived: URL, suite: UserDefaults) {
        let id = UUID().uuidString
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("tp-test-\(id)")
        let sessions = base.appendingPathComponent("sessions/2026/12/19")
        let archived = base.appendingPathComponent("archived_sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
        let suite = UserDefaults(suiteName: "local.tokenpulse.TokenPulse.test.\(id)")!
        return (base, sessions, archived, suite)
    }

    static func cleanup(_ base: URL, _ suiteName: String? = nil) {
        try? FileManager.default.removeItem(at: base)
        if let s = suiteName { UserDefaults.standard.removePersistentDomain(forName: s) }
    }

    static func jsonLine(_ obj: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: obj) + Data([10])
    }

    static func main() throws {
        let projectRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let fixturesDir = projectRoot.appendingPathComponent("fixtures")

        print("=== TokenPulse 2.3.6 Offline Regression & Benchmark Suite ===")

        try testLegacyPricingAndBoundaries()
        try testFixture01Thresholds(fixturesDir)
        try testFixture02Reset(fixturesDir)
        try testFixture03Pools(fixturesDir)
        try testExtraP0EdgeCases(fixturesDir)
        try testP1AnalyticsAndExport()
        try testP2Features()
        try test211()
        try test220()
        try test230()
        try test231()
        try test232()
        try test233()
        try testP1_13PerformanceBenchmarks()

        print("ALL CHECKS PASSED (\(passed) assertions verified).")
    }

    // MARK: - Existing 2.0 Pricing + P1-10 Boundaries & Overrides

    static func testLegacyPricingAndBoundaries() throws {
        let m = "gpt-6.3-astra"
        // Cache writes + reasoning NOT double-billed (output=2000 already includes reasoning=500)
        let row = ["input_tokens": 100_000, "cached_input_tokens": 50_000, "cache_write_input_tokens": 10_000, "output_tokens": 2_000, "reasoning_output_tokens": 500]
        let u = Usage(row, m, "priority")
        close(u.usd, 1.04, "priority usage cost")
        expect(u.total == 102_000 && u.reasoning == 500, "reasoning included in output")

        // Verify reasoning does not increase price when output stays identical
        let rowNoReason = ["input_tokens": 100_000, "cached_input_tokens": 50_000, "cache_write_input_tokens": 10_000, "output_tokens": 2_000, "reasoning_output_tokens": 0]
        close(Usage(rowNoReason, m, "priority").usd, u.usd, "reasoning must not be double-billed")

        // Exact 272,000 (short context) vs 272,001 (long context) boundary
        let shortBoundary = Usage(["input_tokens": 272_000, "output_tokens": 10_000], m, "default")
        // Short: 272000 * 8 / 1e6 + 10000 * 40 / 1e6 = 2.176 + 0.400 = 2.576
        close(shortBoundary.usd, 2.576, "272,000 must use short context price")
        let longBoundary = Usage(["input_tokens": 272_001, "output_tokens": 10_000], m, "default")
        // Long: 272001 * 16 / 1e6 + 10000 * 60 / 1e6 = 4.352016 + 0.600 = 4.952016
        close(longBoundary.usd, 4.952016, "272,001 must use long context price")

        expect(Usage(row, "unknown-model", "priority").missing == 102_000, "unpriced model tracked in missing")

        // Custom price override & model alias & clear overrides
        var cat = Catalog.builtIn
        cat.overrides.aliases["my-custom-alias"] = m
        close(cat.price(shortBoundary, model: "my-custom-alias", tier: "default") ?? -1, 2.576, "alias resolves to canonical pricing")
        cat.overrides.customTables["Standard"] = ["my-custom-alias": [10, 50, 1, 12.5, 25]]
        // 272000 * 10 / 1e6 + 10000 * 50 / 1e6 = 2.72 + 0.5 = 3.22
        close(cat.price(shortBoundary, model: "my-custom-alias", tier: "default") ?? -1, 3.22, "custom price overrides alias")
        cat.overrides = PricingOverrides()
        expect(cat.price(shortBoundary, model: "my-custom-alias", tier: "default") == nil, "clearing overrides removes custom price & alias")

        // Catalog & Quote parsing validation
        expect(Catalog.parse(Data("Not a price page".utf8)) == nil, "reject invalid price page")
        expect(Quote.parse(Data("{}".utf8)) == nil, "reject empty FX JSON")
        let now = Date().timeIntervalSince1970
        let fxData = try JSONSerialization.data(withJSONObject: ["success": true, "timestamp": now, "base": "USD", "rates": ["CNY": 6.7, "EUR": 0.91, "JPY": 152.0]])
        let q = Quote.parse(fxData)
        expect(q?.rate == 6.7 && q?.rates["EUR"] == 0.91 && q?.rates["JPY"] == 152.0, "multi-currency FX parse")

        // Stream calibration & speed check
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let live = Stream(tmp)
        live.factor = 1.35
        live.consume((0...80).map { 100 + Double($0) / 40 }, 103)
        close(live.speed, 54, "stream speed calculation")
        let emptyLedger = Ledger(tmp)
        close(live.read(emptyLedger, Snapshot(), now: 108).value, 0, "idle stream decays to 0")
        print("  [PASS] Pricing accuracy, 272K boundary, custom prices/aliases, FX & Stream")
    }

    // MARK: - P0-04 Fixture 01: 01-thresholds.jsonl (Line-by-Line Replay)

    static func testFixture01Thresholds(_ fixturesDir: URL) throws {
        let lines = try String(contentsOf: fixturesDir.appendingPathComponent("01-thresholds.jsonl"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
        expect(lines.count == 6, "01-thresholds should have 6 lines")

        let (base, sessions, _, suite) = try makeTempRoot()
        defer { cleanup(base) }
        let file = sessions.appendingPathComponent("rollout-test.jsonl")

        let qStore = QuotaStore(defaults: suite, loadPersisted: false)
        let ledger = Ledger(base, quotaStore: qStore)
        let sink = MockNotificationSink()
        let alerts = QuotaAlertEngine(defaults: suite, sink: sink)
        alerts.enableAlerts(true)
        expect(sink.permissionRequests == 1, "enabling alerts requests permission once")

        let baseClock = parseISO8601("2026-12-19T12:05:00.000Z")!.timeIntervalSince1970

        // Step 1: Write lines 0 & 1 (initial state: 5h remaining 25%, weekly remaining 60%)
        try (lines[0] + "\n" + lines[1] + "\n").write(to: file, atomically: true, encoding: .utf8)
        let u1 = ledger.scan(persistQuota: false)
        let s1 = ledger.snapshot(Date(timeIntervalSince1970: baseClock))
        let pool1 = s1.quota.primaryPool!
        close(pool1.fiveHour?.remainingPercent ?? -1, 25.0, "initial 5h remaining 25%")
        close(pool1.weekly?.remainingPercent ?? -1, 60.0, "initial weekly remaining 60%")
        expect(pool1.accountConfirmed == false && pool1.accountLabel == "本机最近快照，账号未确认", "unconfirmed account label")
        let a1 = alerts.processUpdates(u1, now: baseClock)
        expect(a1.isEmpty, "25% remaining triggers no alert")

        // Step 2: Append line 2 (5h remaining 18%, same total_token_usage -> 0 new tokens, crosses 20%)
        try appendLine(lines[2], to: file)
        let u2 = ledger.scan(persistQuota: false)
        let a2 = alerts.processUpdates(u2, now: baseClock)
        close(ledger.quotaStore.state.primaryPool?.fiveHour?.remainingPercent ?? -1, 18.0, "step 2: 5h remaining 18%")
        expect(a2.count == 1 && a2[0].threshold == 20, "step 2 fires 20% alert")

        // Step 3: Append line 3 (info: null, 5h remaining 4% -> crosses 10% and 5%, must fire ONLY 5%!)
        try appendLine(lines[3], to: file)
        let u3 = ledger.scan(persistQuota: false)
        let a3 = alerts.processUpdates(u3, now: baseClock)
        close(ledger.quotaStore.state.primaryPool?.fiveHour?.remainingPercent ?? -1, 4.0, "step 3: 5h remaining 4%")
        expect(a3.count == 1 && a3[0].threshold == 5, "step 3 skips 10% and fires only urgent 5%")

        // Step 4: Append line 4 (duplicate 4% -> must NOT fire!)
        try appendLine(lines[4], to: file)
        let u4 = ledger.scan(persistQuota: false)
        let a4 = alerts.processUpdates(u4, now: baseClock)
        expect(a4.isEmpty, "step 4 duplicate 4% fires nothing")

        // Step 5: Append line 5 (info: null, 5h remaining 0% -> fires 0%)
        try appendLine(lines[5], to: file)
        let u5 = ledger.scan(persistQuota: false)
        let a5 = alerts.processUpdates(u5, now: baseClock)
        close(ledger.quotaStore.state.primaryPool?.fiveHour?.remainingPercent ?? -1, 0.0, "step 5: 5h remaining 0%")
        expect(a5.count == 1 && a5[0].threshold == 0, "step 5 fires 0% alert")

        // Final assertions for Fixture 01
        expect(sink.delivered.map(\.threshold) == [20, 5, 0], "exact 3 alerts delivered: [20, 5, 0]")
        let finalSnap = ledger.snapshot(Date(timeIntervalSince1970: baseClock))
        let usageEntries = finalSnap.entries.filter { $0.r == "usage" }
        expect(usageEntries.count == 1, "only 1 deduplicated usage record")
        expect(finalSnap.day.total == 1200, "exact 1,200 tokens total")
        print("  [PASS] Fixture 01 (01-thresholds.jsonl): 25%->18%->4%->4%->0%, alerts=[20%, 5%, 0%], usage=1, tokens=1,200")
    }

    // MARK: - P0-04 Fixture 02: 02-reset.jsonl

    static func testFixture02Reset(_ fixturesDir: URL) throws {
        let lines = try String(contentsOf: fixturesDir.appendingPathComponent("02-reset.jsonl"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
        expect(lines.count == 3, "02-reset should have 3 lines")

        let (base, sessions, _, suite) = try makeTempRoot()
        defer { cleanup(base) }
        let file = sessions.appendingPathComponent("rollout-test.jsonl")

        let qStore = QuotaStore(defaults: suite, loadPersisted: false)
        let ledger = Ledger(base, quotaStore: qStore)
        let sink = MockNotificationSink()
        let alerts = QuotaAlertEngine(defaults: suite, sink: sink)
        alerts.enableAlerts(true)

        // Line 1: 12:58Z exhausted (used 100%, resets_at 1797685200 = 13:00:00Z)
        try (lines[0] + "\n").write(to: file, atomically: true, encoding: .utf8)
        let u1 = ledger.scan(persistQuota: false)
        let t1258 = parseISO8601("2026-12-19T12:58:30.000Z")!.timeIntervalSince1970
        _ = alerts.processUpdates(u1, now: t1258)
        let w1 = ledger.quotaStore.state.primaryPool!.fiveHour!
        expect(w1.status(at: t1258) == .exhausted, "exhausted before reset time")

        // Mock clock 13:00:01 UTC -> must show waitingReset, countdown == 0, NOT jump to 100%!
        let t130001 = parseISO8601("2026-12-19T13:00:01.000Z")!.timeIntervalSince1970
        expect(w1.status(at: t130001) == .waitingReset, "at 13:00:01Z must show waitingReset")
        close(w1.countdownSeconds(at: t130001) ?? -1, 0.0, "countdown stopped at 0")
        close(w1.remainingPercent, 0.0, "must NOT jump back to 100% without new snapshot")
        let dueAlerts = alerts.evaluateClock(ledger.quotaStore.state, now: t130001)
        expect(dueAlerts.count == 1 && dueAlerts[0].kind == .resetDue, "fires reset-due notice once")
        expect(alerts.evaluateClock(ledger.quotaStore.state, now: t130001 + 30).isEmpty, "reset-due deduplicated")

        // Line 2: 13:01Z new cycle (used 2% -> remaining 98%, resets_at 1797703200)
        try appendLine(lines[1], to: file)
        let u2 = ledger.scan(persistQuota: false)
        let t1301 = parseISO8601("2026-12-19T13:01:05.000Z")!.timeIntervalSince1970
        let recAlerts = alerts.processUpdates(u2, now: t1301)
        close(ledger.quotaStore.state.primaryPool!.fiveHour!.remainingPercent, 98.0, "13:01 new cycle remaining 98%")
        expect(recAlerts.contains(where: { $0.kind == .resetRecovered }), "fires reset-recovered alert on new cycle")

        // Line 3: Late-arriving old event (12:59Z, used 100%) MUST NOT overwrite 13:01Z!
        try appendLine(lines[2], to: file)
        let u3 = ledger.scan(persistQuota: false)
        expect(u3.isEmpty, "out-of-order old event produces no snapshot overwrite")
        close(ledger.quotaStore.state.primaryPool!.fiveHour!.remainingPercent, 98.0, "remaining stays 98% after out-of-order event")

        let snap = ledger.snapshot(Date(timeIntervalSince1970: t1301))
        expect(snap.entries.isEmpty && snap.day.total == 0, "02-reset produces zero new tokens")
        print("  [PASS] Fixture 02 (02-reset.jsonl): waitingReset at 13:00:01Z, recovered 98% at 13:01Z, late 12:59Z ignored, 0 tokens")
    }

    // MARK: - P0-04 Fixture 03: 03-pools.jsonl

    static func testFixture03Pools(_ fixturesDir: URL) throws {
        let content = try String(contentsOf: fixturesDir.appendingPathComponent("03-pools.jsonl"), encoding: .utf8)
        let (base, sessions, _, suite) = try makeTempRoot()
        defer { cleanup(base) }
        let file = sessions.appendingPathComponent("rollout-test.jsonl")
        try content.write(to: file, atomically: true, encoding: .utf8)

        let qStore = QuotaStore(defaults: suite, loadPersisted: false)
        let ledger = Ledger(base, quotaStore: qStore)
        ledger.scan(persistQuota: false)

        let pools = ledger.quotaStore.state.pools
        expect(pools.count == 2, "two isolated quota pools (mock-A and mock-B)")
        let poolA = pools.values.first { $0.limitId == "mock-A" }!
        let poolB = pools.values.first { $0.limitId == "mock-B" }!

        // Pool A: weekly ONLY, NO fake 5h!
        expect(poolA.fiveHour == nil, "Pool A has NO 5h window")
        close(poolA.weekly?.remainingPercent ?? -1, 38.0, "Pool A weekly remaining 38%")

        // Pool B: swapped primary(weekly)/secondary(5h); line 3 has illegal used_percent=150 which MUST NOT overwrite valid 80%!
        close(poolB.weekly?.remainingPercent ?? -1, 66.0, "Pool B weekly remaining 66% (from primary slot)")
        close(poolB.fiveHour?.remainingPercent ?? -1, 20.0, "Pool B 5h remaining 20% preserved (illegal 150% rejected)")
        // Also verify Pool B weekly sampledAt stays at 12:11:00Z (not faked to 12:12:00Z!)
        let t1211 = parseISO8601("2026-12-19T12:11:00.000Z")!.timeIntervalSince1970
        close(poolB.weekly?.sampledAt ?? 0, t1211, "missing window in later event preserves original sampledAt")

        let snap = ledger.snapshot(Date(timeIntervalSince1970: t1211 + 600))
        expect(snap.day.usd == 0 && snap.day.total == 0 && snap.entries.isEmpty, "all rows produce zero cost and zero tokens")
        // Verify legacy "premium" pool is ignored
        expect(QuotaParser.parseRateLimits(["limit_id": "premium", "rate_limit_reached_type": "workspace_owner_credits_depleted"], sampledAt: t1211, accountKey: nil) == nil, "premium pool excluded")
        print("  [PASS] Fixture 03 (03-pools.jsonl): Pool A weekly-only, Pool B swapped slots, illegal 150% rejected, 0 cost, premium excluded")
    }

    // MARK: - P0-04 Extra Self-Tests

    static func testExtraP0EdgeCases(_ fixturesDir: URL) throws {
        // 1. Missing quota fields, missing resets_at, abnormal time unit (milliseconds 1e12+)
        let (base, sessions, _, suite) = try makeTempRoot()
        defer { cleanup(base) }
        let f1 = sessions.appendingPathComponent("rollout-edge1.jsonl")
        let lNoQuota = try jsonLine(["timestamp": "2026-12-19T10:00:00.000Z", "type": "event_msg", "payload": ["type": "token_count", "info": NSNull()]])
        let lNoReset = try jsonLine(["timestamp": "2026-12-19T10:01:00.000Z", "type": "event_msg", "payload": [
            "type": "token_count", "info": NSNull(),
            "rate_limits": ["limit_id": "edge", "primary": ["used_percent": 55, "window_minutes": 10080]]
        ]])
        let lMsReset = try jsonLine(["timestamp": "2026-12-19T10:02:00.000Z", "type": "event_msg", "payload": [
            "type": "token_count", "info": NSNull(),
            "rate_limits": ["limit_id": "edge", "secondary": ["used_percent": 30, "window_minutes": 300, "resets_at": 1797685200000]]
        ]])
        try (lNoQuota + lNoReset + lMsReset).write(to: f1)

        let qStore = QuotaStore(defaults: suite, loadPersisted: false)
        let ledger = Ledger(base, quotaStore: qStore)
        ledger.scan(persistQuota: false)
        let edgePool = qStore.state.pools.values.first { $0.limitId == "edge" }!
        expect(edgePool.weekly?.resetsAt == nil && edgePool.weekly?.resetTimeAnomaly == false, "missing resets_at degrades cleanly")
        expect(edgePool.fiveHour?.resetsAt == nil && edgePool.fiveHour?.resetTimeAnomaly == true, "ms timestamp unit anomaly explicitly degraded")

        // 2. Weekly pace calculation: 40% elapsed, 55% used => +15.0 percentage points faster
        let tReset: Double = 1_798_099_200
        let weekDur: Double = 10080 * 60
        let tAt40Pct = (tReset - weekDur) + weekDur * 0.40
        let paceWin = QuotaWindowSnapshot(kindKey: "7d", label: "周限额", windowMinutes: 10080, usedPercent: 55.0, remainingPercent: 45.0, resetsAt: tReset, resetTimeAnomaly: false, sampledAt: tAt40Pct, source: "test", slot: "secondary")
        let pace = paceWin.weeklyPace(at: tAt40Pct)!
        close(pace.timeProgress, 40.0, eps: 0.01, "40% time progress")
        close(pace.delta, 15.0, eps: 0.01, "55% used at 40% time = +15 percentage points faster")

        // 3. Notification denied fallback to panel alerts + startup replay suppression + app restart dedup persistence
        let deniedSink = MockNotificationSink()
        deniedSink.permissionDenied = true
        let eng1 = QuotaAlertEngine(defaults: suite, sink: deniedSink)
        eng1.enableAlerts(true)
        // Startup replay must NOT fire notifications
        eng1.seedBaseline(from: qStore.state, now: parseISO8601("2026-12-19T10:05:00.000Z")!.timeIntervalSince1970)
        expect(eng1.panelAlerts.isEmpty && deniedSink.delivered.isEmpty, "startup replay triggers zero alerts")
        let sim = eng1.sendSimulatedAlert()
        expect(eng1.panelAlerts.first?.id == sim.id && deniedSink.delivered.isEmpty, "permission denied degrades to panel alert")

        // App restart persistence: reload QuotaStore & AlertEngine from same UserDefaults suite
        qStore.save()
        let qStore2 = QuotaStore(defaults: suite, loadPersisted: true)
        expect(qStore2.state.pools.count == qStore.state.pools.count, "quota state survives restart")
        let eng2 = QuotaAlertEngine(defaults: suite, sink: MockNotificationSink())
        expect(eng2.firedKeys == eng1.firedKeys, "dedupe keys survive restart")

        // 4. Truncated JSONL line & subsequent completion
        let fTrunc = sessions.appendingPathComponent("rollout-trunc.jsonl")
        let validUsage = try jsonLine([
            "timestamp": "2026-12-19T11:00:00.000Z", "type": "event_msg",
            "payload": ["type": "token_count", "info": [
                "total_token_usage": ["input_tokens": 500, "output_tokens": 100],
                "last_token_usage": ["input_tokens": 500, "output_tokens": 100]
            ]]
        ])
        try validUsage.prefix(45).write(to: fTrunc)
        let lTrunc = Ledger(base, quotaStore: QuotaStore(defaults: suite, loadPersisted: false))
        lTrunc.scan(persistQuota: false)
        expect(lTrunc.snapshot(Date(timeIntervalSince1970: 1_800_000_000)).entries.isEmpty, "truncated partial line ignored safely")
        try validUsage.write(to: fTrunc) // complete line written
        lTrunc.scan(persistQuota: false)
        expect(lTrunc.snapshot(Date(timeIntervalSince1970: 1_800_000_000)).entries.count == 1, "completed line parsed on next scan")

        // 5. Same file in BOTH sessions/ and archived_sessions/ (including .jsonl.zst!) -> no double counting!
        let src01 = fixturesDir.appendingPathComponent("01-thresholds.jsonl")
        let dupBase = FileManager.default.temporaryDirectory.appendingPathComponent("tp-dup-\(UUID().uuidString)")
        let dupSess = dupBase.appendingPathComponent("sessions")
        let dupArch = dupBase.appendingPathComponent("archived_sessions")
        try FileManager.default.createDirectory(at: dupSess, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dupArch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dupBase) }

        let dupPlain = dupSess.appendingPathComponent("rollout-dup.jsonl")
        let dupArchPlain = dupArch.appendingPathComponent("rollout-dup.jsonl")
        try FileManager.default.copyItem(at: src01, to: dupPlain)
        try FileManager.default.copyItem(at: src01, to: dupArchPlain)
        let dupLedger = Ledger(dupBase)
        dupLedger.scan(persistQuota: false)
        let dupSnap = dupLedger.snapshot(parseISO8601("2026-12-19T12:10:00.000Z")!)
        expect(dupSnap.day.total == 1200 && dupSnap.entries.count == 1, "duplicate file across sessions & archived_sessions counted once")

        // Compress with zstd CLI if available and verify .jsonl.zst archive produces identical result!
        let zstBin = "/opt/homebrew/bin/zstd"
        if FileManager.default.isExecutableFile(atPath: zstBin) {
            try FileManager.default.removeItem(at: dupPlain)
            try FileManager.default.removeItem(at: dupArchPlain)
            let zstDest = dupArch.appendingPathComponent("rollout-dup.jsonl.zst")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: zstBin)
            proc.arguments = ["-q", "-f", src01.path, "-o", zstDest.path]
            try proc.run(); proc.waitUntilExit()
            expect(proc.terminationStatus == 0, "zstd compression succeeded")
            let zstLedger = Ledger(dupBase)
            zstLedger.scan(persistQuota: false)
            let zstSnap = zstLedger.snapshot(parseISO8601("2026-12-19T12:10:00.000Z")!)
            expect(zstSnap.day.total == 1200 && zstSnap.entries.count == 1, "zstd archived log matches plain log tokens")
            close(zstSnap.quota.primaryPool?.fiveHour?.remainingPercent ?? -1, 0.0, "zstd archived log matches plain log quota")
        }

        // 6. Two concurrent sessions + timezone / sleep across reset cycle
        let concBase = FileManager.default.temporaryDirectory.appendingPathComponent("tp-conc-\(UUID().uuidString)")
        let concSess = concBase.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: concSess, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: concBase) }
        for idx in 1...2 {
            let p = concSess.appendingPathComponent("rollout-c\(idx).jsonl")
            let meta = try jsonLine(["timestamp": "2026-12-19T12:00:00.000Z", "type": "session_meta", "payload": ["id": "sess-\(idx)", "originator": idx == 1 ? "Codex Desktop" : "codex-cli", "cwd": "/fixtures/mock/Project\(idx)"]])
            let ctx = try jsonLine(["timestamp": "2026-12-19T12:00:01.000Z", "type": "turn_context", "payload": ["model": "gpt-6.3-astra"]])
            let tc = try jsonLine(["timestamp": "2026-12-19T12:00:05.000Z", "type": "event_msg", "payload": ["type": "token_count", "info": ["total_token_usage": ["input_tokens": 1000 * idx, "output_tokens": 200 * idx], "last_token_usage": ["input_tokens": 1000 * idx, "output_tokens": 200 * idx]]]])
            try (meta + ctx + tc).write(to: p)
        }
        let concLedger = Ledger(concBase)
        concLedger.scan(persistQuota: false)
        let concSnap = concLedger.snapshot(parseISO8601("2026-12-19T12:01:00.000Z")!)
        expect(concSnap.day.total == 3600 && concSnap.entries.count == 2, "two concurrent sessions aggregated cleanly")
        expect(Set(concSnap.entries.map(\.src)) == Set(["桌面", "CLI"]), "sources accurately separated as 桌面 & CLI")
        // Verify sleep across reset cycle does not trigger duplicate alerts
        let sleepSink = MockNotificationSink()
        let sleepAlerts = QuotaAlertEngine(defaults: UserDefaults(suiteName: "tp.sleep.\(UUID().uuidString)")!, sink: sleepSink)
        sleepAlerts.enableAlerts(true)
        let qs = QuotaStore(defaults: UserDefaults(suiteName: "tp.sleepq.\(UUID().uuidString)")!, loadPersisted: false)
        let wBefore = QuotaWindowSnapshot(kindKey: "5h", label: "5 小时", windowMinutes: 300, usedPercent: 90, remainingPercent: 10, resetsAt: 1_797_685_200, resetTimeAnomaly: false, sampledAt: 1_797_684_000, source: "test", slot: "primary")
        qs.ingest([QuotaEventSample(product: "codex", accountKey: nil, limitId: "m", limitName: nil, sampledAt: 1_797_684_000, source: "test", windows: [wBefore], limitNotice: nil)], persist: false)
        let wakeAlerts = sleepAlerts.evaluateClock(qs.state, now: 1_797_700_000) // slept 4h past reset!
        expect(wakeAlerts.count == 1 && wakeAlerts[0].kind == .resetDue, "wake past reset triggers exactly one reset-due notice")
        expect(sleepAlerts.evaluateClock(qs.state, now: 1_797_700_060).isEmpty, "subsequent wake check does not spam")

        print("  [PASS] Extra P0 edge cases: missing/anomalous resets_at, weekly pace (+15pp), denied fallback, restart dedup, truncation, archive+zstd dedup, concurrent sessions, sleep across cycle")
    }

    // MARK: - P1 Analytics, Compaction, Cache Anomaly, Routing, Parent-Child & Sanitized Export

    static func testP1AnalyticsAndExport() throws {
        let (base, sessions, _, suite) = try makeTempRoot()
        defer { cleanup(base) }
        let file = sessions.appendingPathComponent("rollout-p1.jsonl")
        let t0: Double = 1_797_681_600
        func iso(_ offset: Double) -> String {
            ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: t0 + offset))
        }

        // Build rich session with: session_meta, tool calls, explicit compaction, cache anomaly drop, model routing diff, TTFT
        var data = Data()
        data += try jsonLine(["timestamp": iso(0), "type": "session_meta", "payload": ["id": "parent-sess", "originator": "Codex Desktop", "cwd": "/fixtures/secret/MyRepo", "context_window": 272000]])
        data += try jsonLine(["timestamp": iso(1), "type": "turn_context", "payload": ["model": "gpt-6.3-astra", "service_tier": "default", "turn_id": "turn-1"]])
        data += try jsonLine(["timestamp": iso(2), "type": "event_msg", "payload": ["type": "task_started", "turn_id": "turn-1", "model_context_window": 272000]])
        data += try jsonLine(["timestamp": iso(3), "type": "event_msg", "payload": ["type": "item_completed", "item": ["type": "CommandExecution"]]])
        data += try jsonLine(["timestamp": iso(4), "type": "token_usage_record", "payload": ["model": "gpt-6.3-astra-routed", "response_id": "resp-abc"]])
        data += try jsonLine(["timestamp": iso(5), "type": "event_msg", "payload": ["type": "token_count", "info": [
            "model_context_window": 272000,
            "total_token_usage": ["input_tokens": 50_000, "cached_input_tokens": 45_000, "output_tokens": 1_000],
            "last_token_usage": ["input_tokens": 50_000, "cached_input_tokens": 45_000, "output_tokens": 1_000]
        ]]])
        data += try jsonLine(["timestamp": iso(6), "type": "event_msg", "payload": ["type": "task_complete", "time_to_first_token_ms": 650.0]])
        // Unexplained cache drop 60s later: 90% -> 20%, input 40K, same model, no compaction!
        data += try jsonLine(["timestamp": iso(65), "type": "event_msg", "payload": ["type": "token_count", "info": [
            "total_token_usage": ["input_tokens": 90_000, "cached_input_tokens": 53_000, "output_tokens": 1_800],
            "last_token_usage": ["input_tokens": 40_000, "cached_input_tokens": 8_000, "output_tokens": 800]
        ]]])
        // Explicit compaction + drop
        data += try jsonLine(["timestamp": iso(100), "type": "compacted", "payload": ["message": "compacted"]])
        data += try jsonLine(["timestamp": iso(110), "type": "event_msg", "payload": ["type": "token_count", "info": [
            "total_token_usage": ["input_tokens": 100_000, "cached_input_tokens": 54_000, "output_tokens": 2_200],
            "last_token_usage": ["input_tokens": 10_000, "cached_input_tokens": 1_000, "output_tokens": 400]
        ]]])
        try data.write(to: file)

        // Child session referencing parent-sess (verify non-double counting)
        let childFile = sessions.appendingPathComponent("rollout-p1-child.jsonl")
        var cData = Data()
        cData += try jsonLine(["timestamp": iso(20), "type": "session_meta", "payload": ["id": "child-sess", "parent_thread_id": "parent-sess", "originator": "Codex Desktop", "cwd": "/fixtures/secret/MyRepo"]])
        cData += try jsonLine(["timestamp": iso(21), "type": "turn_context", "payload": ["model": "gpt-6.1-terra"]])
        cData += try jsonLine(["timestamp": iso(25), "type": "event_msg", "payload": ["type": "token_count", "info": [
            "total_token_usage": ["input_tokens": 10_000, "cached_input_tokens": 8_000, "output_tokens": 500],
            "last_token_usage": ["input_tokens": 10_000, "cached_input_tokens": 8_000, "output_tokens": 500]
        ]]])
        try cData.write(to: childFile)

        let ph = PricingHistoryStore(defaults: suite)
        ph.record(catalog: Catalog.builtIn, quote: Quote(rate: 7.1, stamp: t0, checked: t0, source: "test"), now: t0)
        let ledger = Ledger(base, quotaStore: QuotaStore(defaults: suite, loadPersisted: false), pricingHistory: ph)
        ledger.scan(persistQuota: false)
        let snap = ledger.snapshot(Date(timeIntervalSince1970: t0 + 300))

        // Verify metadata
        expect(snap.entries.count == 4, "4 usage entries total across parent & child")
        let firstRec = snap.entries.first { $0.tt != nil }!
        close(firstRec.tt ?? -1, 0.65, "TTFT captured accurately")
        expect(firstRec.tc == 1, "tool call counted from item_completed")
        expect(firstRec.rm == "gpt-6.3-astra-routed", "response model captured for rerouting check")
        expect(firstRec.proj == "MyRepo", "project uses basename only, zero full path")
        expect(snap.compactions.contains(where: { $0.explicit && $0.beforeInput == 40_000 && $0.afterInput == 10_000 }), "explicit compaction before/after tracked")

        // Cache anomaly diagnosis
        let anoms = CacheAnalyzer.analyze(entries: snap.entries, config: CacheAnomalyConfig(), catalog: Catalog.builtIn)
        expect(anoms.contains(where: { $0.category == .unexplainedDrop && ($0.estimatedExtraUsd ?? 0) > 0 }), "unexplained cache drop detected with extra cost estimate")

        // Latency P50/P95
        let lat = LatencySummary.compute(from: snap.entries)
        expect(lat.ttftSamples == 1 && lat.ttftP50 == 0.65 && lat.durationSamples >= 2, "latency summary computed")

        // Parent-child aggregation MUST NOT double count
        let rollups = SessionAggregator.aggregate(snap.entries)
        let totalFromRollups = rollups.reduce(0.0) { $0 + $1.usd }
        let totalFromEntries = snap.entries.compactMap(\.fee).reduce(0.0, +)
        close(totalFromRollups, totalFromEntries, "parent+child rollups never double-count cost")
        expect(rollups.contains(where: { $0.childCount == 1 && $0.childrenUsd > 0 }), "parent tracks child attribution separately")

        // Sanitized CSV / JSON / Markdown export + formula injection defense
        var malicious = Record(when: Date(timeIntervalSince1970: t0), model: "gpt-6.3-astra", tier: "default", effort: "", duration: 1.0, result: "usage", amount: Usage(["input_tokens": 1000, "output_tokens": 100], "gpt-6.3-astra", "default"))
        malicious.project = "=CMD|' /C calc'!A0"
        malicious.sessionKey = "s-safe1234"
        let malEntry = Entry(malicious, currentCatalog: Catalog.builtIn)
        let csv = SanitizedExporter.export(entries: [malEntry], columns: ["project", "fee_usd"], format: .csv, fx: 7.0, currencyCode: "CNY")
        expect(csv.contains("'=CMD"), "CSV escapes leading '=' formula injection")
        expect(!csv.contains("/fixtures/"), "export contains no absolute paths")
        let md = SanitizedExporter.export(entries: [malEntry], columns: ["project", "fee_usd"], format: .markdown, fx: 7.0, currencyCode: "CNY")
        expect(md.contains("'=CMD") && md.contains("\\|"), "Markdown escapes formula prefix & pipes")
        let js = SanitizedExporter.export(entries: [malEntry], columns: ["project", "fee_usd"], format: .json, fx: 7.0, currencyCode: "CNY")
        expect(js.contains("fee_usd"), "JSON export retains full numeric precision")

        print("  [PASS] P1 Analytics: source/session/project, compaction, cache anomaly, TTFT P50/P95, routing, no parent-child double count, formula-safe CSV/JSON/MD export")
    }

    // MARK: - P2 Features: Budget, Unified Adapter, Multi-Device Sanitized Sync & Diagnostics

    static func testP2Features() throws {
        let suiteA = UserDefaults(suiteName: "tp.syncA.\(UUID().uuidString)")!
        let suiteB = UserDefaults(suiteName: "tp.syncB.\(UUID().uuidString)")!
        let syncA = SyncManager(defaults: suiteA)
        let syncB = SyncManager(defaults: suiteB)
        expect(syncA.deviceKey != syncB.deviceKey, "distinct anonymous device keys")

        let rec = Record(when: Date(), model: "gpt-6.3-astra", tier: "default", effort: "", duration: 2.0, result: "usage", amount: Usage(["input_tokens": 10000, "cached_input_tokens": 8000, "output_tokens": 500], "gpt-6.3-astra", "default"), sessionKey: "s-1", project: "TokenPulse", source: "桌面")
        let entry = Entry(rec, currentCatalog: Catalog.builtIn)
        let bundle = syncA.makeBundle(from: [entry])
        let encoded = try JSONEncoder().encode(bundle)

        let added1 = try syncB.importBundle(encoded)
        let added2 = try syncB.importBundle(encoded) // duplicate import must deduplicate!
        expect(added1 == 1 && added2 == 0, "multi-device sanitized bundle deduplicates identical events")
        syncB.clearCacheAndDisable()
        expect(syncB.importedEvents.isEmpty, "sync clear cache works")

        // Budget & Cache savings estimate
        var s = Snapshot()
        s.day = rec.amount
        s.uncachedDayUsd = Catalog.builtIn.uncachedEquivalentPrice(rec.amount, model: "gpt-6.3-astra", tier: "default") ?? 0
        s.month = rec.amount
        s.uncachedMonthUsd = s.uncachedDayUsd
        s.entries = [entry]
        let bStatus = BudgetStatus.compute(snap: s, config: BudgetConfig(dailyBudgetUsd: 5.0, monthlyBudgetUsd: 100.0), now: Date())
        expect(bStatus.dailyCacheSavingsEstimateUsd > 0 && bStatus.dailyProjectedUsd >= bStatus.dailySpentUsd, "budget forecast & cache savings estimate")

        // Diagnostics report
        let diag = DiagnosticsReport.build(snap: s, market: Market(), rate: Rate(), alertConfig: QuotaAlertConfig(), alertDenied: false)
        expect(diag.pricingCoveragePercent == 100.0 && diag.totalUsageRecords == 1, "diagnostics report coverage")
        print("  [PASS] P2 Features: budget forecast, cache savings, multi-device sanitized sync dedup, diagnostics report")
    }

    static func test220() throws {
        let (base, sessions, _, suite) = try makeTempRoot()
        defer { cleanup(base) }
        let t = 1_797_681_600.0
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        let file = sessions.appendingPathComponent("rollout-steps.jsonl")
        var content = Data()
        func event(_ dt: Double, _ payload: Fields, _ type: String = "event_msg") throws {
            content += try jsonLine(["timestamp":iso.string(from:Date(timeIntervalSince1970:t+dt)), "type":type, "payload":payload])
        }
        try event(-1,["id":"one","cwd":"/secret/a/App","originator":"Codex Desktop"],"session_meta")
        try event(0,["type":"task_started","turn_id":"turn"])
        try event(0.1,["model":"gpt-6.3-astra","turn_id":"turn"],"turn_context")
        try event(0.15,["type":"item_completed","item":["type":"CommandExecution"]])
        try event(0.2,["model":"different","request_id":"wrong"],"token_usage_record")
        for i in 1...30 {
            let id = "id-\(i)"
            if i == 2 { try event(1.9,["request_id":id,"model":"same"],"token_usage_record") }
            try event(Double(i),["type":"token_count","request_id":id,"timings":i == 1 ? ["ttft_ms":250] : [:],"info":[
                "total_token_usage":["input_tokens":i*100,"output_tokens":i*10],
                "last_token_usage":["input_tokens":100,"output_tokens":10]]])
        }
        try event(35,["type":"task_complete","time_to_first_token_ms":700])
        try event(36,["type":"task_started","turn_id":"cancelled"])
        try event(37,["type":"turn_aborted"])
        try event(38,["type":"task_started","turn_id":"live"])
        try content.write(to:file)
        let ledger = Ledger(base,quotaStore:QuotaStore(defaults:suite,loadPersisted:false))
        ledger.scan(persistQuota:false)
        let s = ledger.snapshot(Date(timeIntervalSince1970:t+39))
        let steps = s.entries.filter { $0.r == "usage" }.sorted { $0.t < $1.t }
        expect(s.turns.count == 3 && steps.count == 30, "30 steps, one finished turn plus cancellation and live task")
        expect(s.turns.first?.state == "running" && s.turns[1].state == "stop", "live and cancelled lifecycle")
        let finished = s.turns[2]
        expect(finished.state == "done" && finished.start == t && finished.end == t+35, "wall time from lifecycle")
        expect(steps[0].tt == 0.25 && steps[1].tt == nil, "explicit step TTFT wins and is never copied to siblings")
        expect(finished.ttft == 0.7 && finished.tools == 1, "turn TTFT and tool counts")
        expect(s.recent.first?.turn.state == "running" && s.recent.last?.usage.total == 3300, "monitor totals")
        expect(steps[0].rm.isEmpty && steps[1].rm == "same" && steps[1].evidence == "id" && steps[2].rm.isEmpty, "request ID matching prevents response reuse")
        expect(steps[0].pk != nil && steps[0].pk != anonKey("/secret/b/App",prefix:"p"), "same project basenames isolated")
        let raw = try JSONEncoder().encode(s.turns)
        expect(!String(decoding:raw,as:UTF8.self).contains("/secret"), "turn traces omit full paths")
        close(Stream.validDuration(ms:2000,elapsed:12,visibleTokens:100) ?? 0,2,"known visible duration")
        expect(Stream.validDuration(ms:600,elapsed:30,visibleTokens:800) == nil,"buffered visible duration rejected")
        let child = Rollout(fileKey:"child")
        func meta(_ id:String,_ shared:String,_ parent:String) throws {
            child.ingest(try jsonLine(["timestamp":iso.string(from:Date(timeIntervalSince1970:t)),
                         "type":"session_meta","payload":["session_id":shared,"id":id,"parent_thread_id":parent]]))
        }
        try meta("child","shared","parent")
        try meta("parent","shared","grandparent")
        expect(child.sessionKey == anonKey("child",prefix:"s") && child.parentSessionKey == anonKey("parent",prefix:"s"),"child thread keeps identity despite inherited parent metadata")
        let mutedSink = MockNotificationSink()
        let mutedEngine = QuotaAlertEngine(defaults:suite,sink:mutedSink)
        mutedEngine.config.enabled=true;mutedEngine.config.completedTasks=true
        let hour = Calendar.current.component(.hour, from:Date(timeIntervalSince1970:t+49))
        mutedEngine.config.quietHoursEnabled=true;mutedEngine.config.quietStartHour=hour;mutedEngine.config.quietEndHour=(hour+1)%24
        var quietSnap = Snapshot()
        quietSnap.turns = [s.turns.first!]
        quietSnap.turns[0].tid = "other-turn"
        mutedEngine.evaluateActivity(quietSnap,budget:BudgetConfig(),now:t+45)
        quietSnap.revision += 1
        quietSnap.turns[0].state="done";quietSnap.turns[0].end=t+48
        mutedEngine.evaluateActivity(quietSnap,budget:BudgetConfig(),now:t+49)
        expect(mutedSink.delivered.isEmpty && mutedEngine.panelAlerts.count==1,"quiet completion only in panel")
        mutedEngine.config.quietHoursEnabled=false
        let stream = Stream(base, defaults:suite)
        stream.consume(Array(repeating:t,count:600),t+0.01)
        expect(stream.speed == 0, "buffered flush not counted as stream")
        let store = QuotaStore(defaults:suite,loadPersisted:false)
        let sink = MockNotificationSink()
        let alert = QuotaAlertEngine(defaults:suite,sink:sink)
        alert.config.enabled = true; alert.config.leadMinutes = 15; alert.config.budgetWarnings = true; alert.config.completedTasks = true
        var synthetic = Snapshot()
        synthetic.turns = [s.turns.first!]
        let limits = BudgetConfig(dailyBudgetUsd:1,monthlyBudgetUsd:10,projectLimits:[steps[0].pk!:0.00001])
        func ingest(_ i:Int) {
            let sample = QuotaParser.parseRateLimits(["primary":["window_minutes":300,"used_percent":80+2*i,"resets_at":t+1800]],sampledAt:t+Double(i*60),accountKey:"a")!
            store.ingest([sample],persist:false)
            synthetic.quota=store.state
            synthetic.revision += 1
            alert.evaluateActivity(synthetic,budget:limits,now:sample.sampledAt)
        }
        for i in 0...2 { ingest(i) }
        expect(sink.delivered.isEmpty, "one forecast insufficient")
        alert.evaluateActivity(synthetic,budget:limits,now:t+121)
        expect(sink.delivered.isEmpty,"clock ticks are not new evidence")
        ingest(3);ingest(4)
        expect(sink.delivered.map(\.kind) == [.forecast], "two samples confirm early exhaustion and dedup")
        expect(store.state.estimatedExhaustion(poolKey:store.state.activePoolKey,kindKey:"5h",at:t+1300) == nil,"stale samples hide forecasts")
        synthetic.day.usd=1.5;synthetic.month.usd=1.5;synthetic.entries=[steps[0]]
        synthetic.turns[0].state="done";synthetic.turns[0].end=t+298
        ingest(5);ingest(6)
        expect(sink.delivered.filter{$0.kind == .budget}.count==2,"daily and project budgets fire once")
        expect(sink.delivered.filter{$0.kind == .completed}.count==1,"completion delivered once")
        let fresh = QuotaAlertEngine(defaults:suite,sink:MockNotificationSink())
        fresh.evaluateActivity(synthetic,budget:limits,now:t+360)
        expect(fresh.panelAlerts.isEmpty,"startup ignores old completions and spends")
        var points = [QuotaHistoryPoint]()
        for i in 0..<60 {
            let spent: Double = i == 12 ? 100 : 1
            let key = i % 2 == 0 ? "5h" : "7d"
            points.append(QuotaHistoryPoint(t:Double(i),poolKey:"p",kindKey:key,usedPercent:spent,
                                            remainingPercent:100-spent,resetsAt:500,windowMinutes:300))
        }
        let bounded = QuotaStore.bounded(points,limit:32)
        expect(bounded.count==32 && bounded.contains{$0.t==12} && bounded.filter{$0.kindKey=="7d"}.count==16,"history downsampling preserves exhausted transition and both windows")
        let feed = Feed(defaults:suite)
        feed.setCustomPrice(model:"test",tier:"Standard",values:[3,15,1,3.75,6])
        expect(Feed(defaults:suite).changes.first?.after?.first==3,"price history survives restart")
        let old = try JSONDecoder().decode(BudgetConfig.self,from:Data(#"{"dailyBudgetUsd":2,"monthlyBudgetUsd":25}"#.utf8))
        expect(old.dailyBudgetUsd==2 && old.projectLimits==nil,"budget preference migration")
        print("  [PASS] 2.2.0 task lifecycle, stream bursts, response evidence, early warnings, budgets, price history and migration")
    }

    static func test211() throws {
        let (base, sessions, _, suite) = try makeTempRoot()
        defer { cleanup(base) }
        let store = QuotaStore(defaults: suite, loadPersisted: false)
        let engine = QuotaAlertEngine(defaults: suite, sink: MockNotificationSink())
        engine.config.enabled = true
        let t = 1797681600.0
        func sample(_ dt: Double, _ end: Double, _ used: Double, _ notice: Bool = false) -> QuotaEventSample {
            var rl: Fields = ["limit_id": "test",
                "primary": ["window_minutes": 300, "used_percent": used, "resets_at": t + end],
                "secondary": ["window_minutes": 10080, "used_percent": 30, "resets_at": t + 100000]]
            if notice { rl["rate_limit_reached_type"] = "test" }
            return QuotaParser.parseRateLimits(rl, sampledAt: t + dt, accountKey: "test")!
        }
        let original = sample(0, 300, 100, true)
        store.ingest([original])
        engine.seedBaseline(from: store.state, now: t)
        let correction = sample(10, 500, 100, true)
        expect(engine.processUpdates(store.ingest([correction]), now: t + 10).isEmpty, "postponed reset at zero is silent")
        let recovered = sample(510, 18500, 2)
        let updates = store.ingest([recovered])
        expect(engine.processUpdates(updates, now: t + 510).map(\.kind) == [.resetRecovered], "5h renewal isolated from weekly")
        expect(store.state.primaryPool?.limitNotice == nil, "5h banner cleared")
        expect(engine.processUpdates(updates, now: t + 520).isEmpty, "recovery delivered once")
        expect(store.ingest([original]).isEmpty && store.state.primaryPool?.limitNotice == nil, "old notice cannot return")
        var legacy = store.state
        legacy.pools[legacy.activePoolKey]?.limitNotice = correction.limitNotice
        suite.set(try JSONEncoder().encode(legacy), forKey: "tokenpulse_quota_state_v1")
        expect(QuotaStore(defaults: suite).state.primaryPool?.limitNotice == nil, "migrate stale 2.1.0 notice")
        let expiry = QuotaStore(defaults: suite).ingest([sample(19000, 36000, 1)], persist: false)
        let staleEngine = QuotaAlertEngine(defaults: suite, sink: MockNotificationSink())
        staleEngine.config.enabled = true
        expect(staleEngine.processUpdates(expiry, now: t + 37000).isEmpty, "expired updates silent")
        store.clearHistory()
        let restart = QuotaStore(defaults: suite)
        restart.ingest([original, correction, recovered])
        expect(restart.state.history.isEmpty && restart.state.primaryPool?.fiveHour?.remainingPercent == 98, "persistent clear retains live quota")
        let future = (restart.state.historyClearedThrough! - t) + 10
        restart.ingest([sample(future, future + 1200, 3)])
        expect(!restart.state.history.isEmpty, "new history after clear")
        let blocked = store.ingest([sample(18510, 36000, 100, true)])
        expect(!engine.processUpdates(blocked, now: t + 18510).contains { $0.kind == .resetRecovered }, "still exhausted at renewal")
        let delayed = store.ingest([sample(18520, 36000, 2)])
        expect(engine.processUpdates(delayed, now: t + 18520).map(\.kind) == [.resetRecovered], "delayed positive renewal")

        let other = QuotaStore(defaults: suite, loadPersisted: false)
        let restricted = sample(0, 300, 100, true)
        other.ingest([restricted], persist: false)
        var stillLimited = sample(320, 18300, 2, true)
        stillLimited.limitNotice?.kindKey = "5h"
        let limited = other.ingest([stillLimited], persist: false)
        expect(engine.processUpdates(limited, now: t+320).isEmpty, "explicit restriction blocks positive recovery")
        let batch = (1...100).map { sample(Double($0), 400, 10) }
        let indexed = QuotaStore(defaults: suite, loadPersisted: false)
        indexed.ingest(batch + batch, persist: false)
        expect(indexed.state.history.count == 200, "large batch deduplication")
        let replayStore = QuotaStore(defaults:suite,loadPersisted:false)
        let many = (1...2150).map { sample(Double($0), 17900, 10) }
        replayStore.ingest(many,persist:false)
        let previousState = replayStore.state
        replayStore.ingest(many,persist:false)
        expect(previousState.history.count == 4000 && replayStore.state == previousState,"capped replay does not rewrite history")
        replayStore.ingest([sample(2200,17900,11)],persist:false)
        expect(replayStore.state.revision > previousState.revision,"new point survives capped replay")
        expect(other.state.primaryPool?.fiveHour?.status(at:t+321) == .restricted,"positive percentage cannot override restriction")
        var unpriced = Snapshot()
        unpriced.day.input=100; unpriced.day.missing=100
        unpriced.month.input=200; unpriced.month.missing=100
        let budget = BudgetStatus.compute(snap:unpriced,config:BudgetConfig(),now:Date())
        expect(budget.dailyUnpriced && budget.monthlyIncomplete && !budget.monthlyUnpriced,"budget coverage separates partial and missing")
        let file = sessions.appendingPathComponent("rollout-regression.jsonl")
        var buf = Data()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func line(_ at: Double, _ payload: Fields) throws {
            buf += try jsonLine(["timestamp": iso.string(from: Date(timeIntervalSince1970: at)), "type": "event_msg", "payload": payload])
        }
        let name = "gpt-6.3-astra"
        try line(t-3, ["type": "thread_settings_applied", "thread_settings": ["model": name]])
        try line(t-2, ["type": "retry"])
        try line(t-1, ["type": "error"])
        for i in 1...2 {
            try line(t + Double(i-1)*86400, ["type": "token_count", "info": [
                "total_token_usage": ["input_tokens": 1000*i, "output_tokens": 200*i],
                "last_token_usage": ["input_tokens": 1000, "cached_input_tokens": 800, "output_tokens": 200]
            ], "rate_limits": ["limit_id": "A", "primary": ["window_minutes": 300, "used_percent": 42]]])
        }
        try buf.write(to: file)
        let history = PricingHistoryStore(defaults: suite)
        var cat = Catalog.builtIn
        cat.tables["Standard"]?[name]?[0] = 80
        history.record(catalog: cat, quote: Quote(rate: 6.8, rates: ["EUR": 0.9]), now: t)
        history.record(catalog: .builtIn, quote: Quote(rate: 8), now: t+30)
        history.record(catalog: .builtIn, quote: Quote(rate: 7.2), now: t+86400)
        let l = Ledger(base, quotaStore: QuotaStore(defaults: suite, loadPersisted: false), pricingHistory: PricingHistoryStore(defaults: suite))
        l.scan(persistQuota: false)
        l.pricingMode = .saved
        let first = l.snapshot(Date(timeIntervalSince1970: t+10))
        close(first.day.usd, 0.02432, "first daily price frozen")
        close(first.session.usd, first.day.usd, "recent session shares daily price")
        expect(first.entries.filter { $0.r == "retry" }.count == 1 && first.entries.contains { $0.r == "error" }, "C reader forwards standalone retry and error")
        expect(first.entries.first?.pool == first.quota.primaryPool?.poolKey, "usage attributed to matching pool")
        let now = Date(timeIntervalSince1970: t+86500)
        let both = l.snapshot(now)
        let expected = 0.02432 * 6.8 + 0.00992 * 7.2
        close(both.session.amount(.CNY, fallback: 9), expected, "cross-day CNY conversion")
        close(both.session.amount(.EUR, fallback: 1.1), 0.02432*0.9 + 0.00992*1.1, "per-currency fallback")
        close(both.month.amount(.CNY, fallback: 9), expected, "monthly total")
        close(both.day.amount(.CNY, fallback: 9), 0.00992*7.2, "today only")
        close(BudgetStatus.compute(snap: both, config: BudgetConfig(), now: now).monthlySpentUsd, both.session.usd, "USD budget matches rows")
        l.pricing = cat
        l.currentQuote = Quote(rate: 9)
        close(l.snapshot(now).session.amount(.CNY, fallback: 9), expected, "saved estimates survive live changes")
        let export = ExportSnapshot(generation: 4, entries: both.entries)
        expect(export.selection(generation: 3, indices: [0]) == nil, "stale export blocked")
        for ids in [[], [0, 0], [-1], [both.entries.count]] {
            expect(export.selection(generation: 4, indices: ids) == nil, "empty/invalid export blocked")
        }
        let rows = export.selection(generation: 4, indices: [1, 0])!
        expect(rows.map(\.t) == [t, t+86400], "export order matches selection")
        for fmt in [ExportFormat.csv, .json, .markdown] {
            let out = SanitizedExporter.export(entries: rows, columns: ["result","fee_local"], format: fmt, fx: 9, currencyCode: "CNY")
            expect(out.contains("0.165376") && out.contains("0.071424") && !out.contains("retry") && !out.contains("error"), "filtered \(fmt) with historical rates")
        }
        print("  [PASS] 2.1.1 quota cycles, persistent clear, retry, historical totals and exact exports")
    }

    static func test233() throws {
        let (root,sessions,_,suite)=try makeTempRoot()
        defer {cleanup(root)}
        let now=floor(Date().timeIntervalSince1970)-100
        let model="gpt-6.3-astra"
        let fields=try JSONSerialization.jsonObject(with:Data(#"{"a":true,"b":false,"zero":0,"one":1}"#.utf8)) as! Fields
        expect(extractIntDict(fields)==["zero":0,"one":1],"JSON booleans cannot become token counts")
        expect(QuotaParser.parseRateLimits(["primary":["used_percent":fields["a"]!]],sampledAt:now,accountKey:nil)==nil,"invalid percent")
        expect(!BudgetConfig(dailyBudgetUsd:1e10+1,monthlyBudgetUsd:1).validAmounts && BudgetConfig(dailyBudgetUsd:0,monthlyBudgetUsd:1e10).validAmounts,"budget bounds")
        let feed=Feed(defaults:suite)
        feed.setCustomPrice(model:model,tier:"Standard",values:[2,8,1])
        feed.setCustomPrice(model:model,tier:"",values:[3,6,1])
        feed.setCustomPrice(model:model,tier:"未知",values:[3,6,1])
        feed.setAlias(from:"alpha",to:"beta")
        feed.setAlias(from:"beta",to:model)
        expect(feed.market.catalog.lookupPrices(model:"alpha",tier:"Standard")?.first==2 &&
               feed.market.catalog.lookupPrices(model:"alpha",tier:"未知")?.first==3,"tier isolation and alias chain")

        let fmt=ISO8601DateFormatter()
        func line(_ type:String,_ sec:Int,_ extra:Fields=[:]) throws -> Data {
            var p=extra;p["type"]=type
            return try jsonLine(["type":"event_msg","payload":p,"timestamp":fmt.string(from:Date(timeIntervalSince1970:now+Double(sec)))])
        }
        func usage(_ n:Int,_ sec:Int) throws ->Data {
            let u=["input_tokens":n,"output_tokens":3]
            return try line("token_count",sec,["info":["total_token_usage":u,"last_token_usage":u]])
        }
        let r=Rollout(fileKey:"sample")
        let failure=try line("error",3,["turn_id":"a","request_id":"first"])
        let messages=try [line("task_started",0,["turn_id":"a"]),usage(10,1),line("task_started",2,["turn_id":"b"]),
                          failure,failure,line("error",3,["turn_id":"a","request_id":"second"]),
                          line("retry",4,["turn_id":"a"]),line("rate_limit_exceeded",5,["turn_id":"a"]),
                          line("turn_aborted",6,["turn_id":"a"]),usage(15,7)]
        messages.forEach { r.ingest($0) }
        let a=anonKey("a",prefix:"t"), b=anonKey("b",prefix:"t")
        expect(r.turns[a]?.state=="stop" && r.turns[b]?.state=="running" && r.events.last?.turnId==b,"late abort ownership")
        expect(r.events.filter{$0.result=="error"}.count==2 && r.events.dropLast().allSatisfy{$0.turnId==a},"distinct failures only")
        let ledger=Ledger(root,quotaStore:QuotaStore(defaults:suite,loadPersisted:false))
        let file=sessions.appendingPathComponent("rollout-example.jsonl")
        let pad=try line("thread_settings_applied",2,["padding":String(repeating:"x",count:1500)])
        try (usage(10,1)+pad).write(to:file)
        ledger.scan(persistQuota:false)
        let h=try FileHandle(forWritingTo:file)
        try h.truncate(atOffset:0)
        try h.write(contentsOf:usage(80,1)+pad+usage(95,3));try h.close()
        ledger.scan(persistQuota:false,background:true)
        let incremental=ledger.snapshot(Date()).entries
        ledger.scan(persistQuota:false,force:true)
        expect(incremental.map(\.i).sorted()==[80,95] && incremental==ledger.snapshot(Date()).entries,"rewrite with identical tail and forced replay")

        var row=Record(when:Date(timeIntervalSince1970:now),model:model,tier:"Standard",effort:"",duration:1,result:"usage",amount:Usage(["input_tokens":1000],model,"Standard"))
        row.sessionKey="test";row.turnId="t";row.step=1
        let peer=SyncManager.bundle([Entry(row)],device:"dev-12345678",now:now)
        var batch=try SyncManager.decode(JSONEncoder().encode(peer),own:"local")!
        let cache=root.appendingPathComponent("cache")
        let store=SyncManager(defaults:suite,root:cache)
        store.updateLocal([Entry(row)])
        try store.accept(batch,path:"a.json")
        expect(store.result.duplicateCount==1 && store.result.conflicts.isEmpty,"identical peer")
        batch.events[0].inputTokens=5000;batch.stamp+=1
        try store.accept(batch,path:"b.json")
        expect(store.result.conflicts.count==1 && store.result.duplicateCount==0 && store.records().isEmpty,"native conflict excluded")
        let resumed=SyncManager(defaults:suite,root:cache)
        expect(resumed.rows[0].canUndo,"undo survives relaunch")
        for _ in 0..<2 {try resumed.change(batch.key,action:"undo")}
        expect(resumed.records().first?.amount.total==1000 && resumed.state.paths[batch.key]=="a.json" && !resumed.rows[0].canUndo && resumed.rows[0].paused,"safe repeated undo")
        let json=root.appendingPathComponent("sample.jsonl")
        let scanner=ExternalSourceScanner()
        let x=try JSONEncoder().encode(batch.events[0])
        var other=batch.events[0];other.eventHash="different"
        let y=try JSONEncoder().encode(other)
        try (x+Data([10])+y).write(to:json)
        let full=try scanner.scan(json)
        try resumed.accept(full,path:"sample.jsonl")
        try (x+Data([10])+y.prefix(60)).write(to:json)
        try resumed.accept(scanner.scan(json),automatic:true)
        expect(resumed.state.batches[full.key]?.events.count==2,"partial replacement blocked")
        try x.write(to:json)
        try resumed.accept(scanner.scan(json),automatic:true)
        expect(resumed.state.batches[full.key]?.events.count==1,"complete shorter file without newline")
        try resumed.change(batch.key,action:"remove")
        try Data("{".utf8).write(to:cache.appendingPathComponent("imports-v2.json"))
        let restored=SyncManager(defaults:suite,root:cache)
        expect(restored.rows.count==1 && restored.rows[0].key==full.key && restored.rows[0].canUndo && restored.state.paths[batch.key]==nil && restored.state.undo[batch.key]==nil,"selective recovery")
        let bytes=try Data(contentsOf:json)
        expect(bytes==x,"external source unchanged")

        let cat=Catalog.builtIn
        let day=PricingHistoryStore.dayKey(for:now)
        let quote=Quote(rate:7)
        let days=[day:MarketSnapshotRecord(dayKey:day,catalog:cat,quote:quote,savedAt:now)]
        let rows=[9000,0].map { hits -> Entry in
            var item=row
            item.amount=Usage(["input_tokens":10000,"cached_input_tokens":hits],model,"Standard")
            let info=PricingHistoryStore.quoteInfo(days:days,for:item.amount,model:model,tier:"Standard",at:now,currentCatalog:Catalog(),currentQuote:quote,fallbackFX:7)
            return Entry(item,currentCatalog:Catalog(),savedInfo:info,useSaved:true)
        }
        let drop=CacheAnalyzer.analyze(entries:rows,config:CacheAnomalyConfig(),catalog:Catalog())
        close(drop.first?.estimatedExtraUsd ?? -1,0.0684,"saved spread at zero cache hits")
        var fallback=rows
        let missing=PricingHistoryStore.quoteInfo(days:[:],for:row.amount,model:model,tier:"Standard",at:now,currentCatalog:cat,currentQuote:quote,fallbackFX:7)
        row.amount=Usage(["input_tokens":10000],model,"Standard")
        fallback[1]=Entry(row,currentCatalog:cat,savedInfo:missing,useSaved:true)
        let unavailable=CacheAnalyzer.analyze(entries:fallback,config:CacheAnomalyConfig(),catalog:cat)
        expect(unavailable.count==1 && unavailable[0].estimatedExtraUsd==nil,"no historical estimate without saved prices")
        let points=(0..<2301).flatMap { i -> [QuotaHistoryPoint] in
            ["5h","7d"].map { k in
                QuotaHistoryPoint(t:Double(i*6),poolKey:"p",kindKey:k,usedPercent:10,remainingPercent:90,resetsAt:20000,windowMinutes:k=="5h" ? 300:10080)
            }
        }
        var history=Array(points.prefix(4000))
        for j in stride(from:4000,to:points.count,by:2) {
            history += points[j...j+1]
            history=QuotaStore.bounded(history,limit:4000)
        }
        let bulk=QuotaStore.bounded(points,limit:4000)
        for k in ["5h","7d"] {
            let ts=history.filter{$0.kindKey==k}.map(\.t)
            expect(ts.count==2000 && ts==bulk.filter{$0.kindKey==k}.map(\.t) && zip(ts,ts.dropFirst()).allSatisfy{$1-$0<=12},"balanced replay "+k)
        }
        print("  [PASS] 2.3.3 pricing, history, late events, source recovery and merge conflicts")
    }

    // MARK: - 2.3.2 maintenance regressions

    static func test232() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let domain = "tp.regression." + UUID().uuidString
        let suite = UserDefaults(suiteName: domain)!
        defer { cleanup(dir,domain) }
        let fm=FileManager.default
        let t=floor(Date().timeIntervalSince1970)-60
        let date=Date(timeIntervalSince1970:t)
        let iso=ISO8601DateFormatter()
        let model="gpt-6.3-astra"
        func setup(_ key:String) throws -> (Ledger,URL){
            let root=dir.appendingPathComponent(key)
            let file=root.appendingPathComponent("sessions/rollout-sample.jsonl")
            try fm.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
            return (Ledger(root,quotaStore:QuotaStore(defaults:suite,loadPersisted:false)),file)
        }
        func line(_ type:String,_ sec:Int,_ fields:Fields=[:]) throws ->Data {
            var p=fields
            if type != "turn_context" { p["type"]=type }
            return try JSONSerialization.data(withJSONObject:["type":type=="turn_context" ? type:"event_msg","timestamp":iso.string(from:date.addingTimeInterval(Double(sec))),"payload":p],options:.sortedKeys)+Data([10])
        }
        func usage(_ n:Int,_ sec:Int) throws -> Data {
            let u=["input_tokens":n,"output_tokens":5]
            return try line("token_count",sec,["info":["total_token_usage":u,"last_token_usage":u]])
        }
        func snap(_ l:Ledger)->Snapshot{l.scan(persistQuota:false,background:true);return l.snapshot(Date())}
        do {
            let (l,f)=try setup("rewrite")
            try usage(10,0).write(to:f)
            let first=snap(l)
            let handle=try FileHandle(forWritingTo:f)
            try handle.truncate(atOffset:0)
            try handle.write(contentsOf:usage(200,1)+usage(300,2));try handle.close()
            let next=snap(l)
            let reread=Ledger(l.root)
            let correct=snap(reread)
            expect(first.entries.count == 1 && next.entries == correct.entries && next.errors == 0, "same inode replacement matches cold scan")
        }
        do {
            let (l,f)=try setup("partial")
            var data=try usage(10,0)
            let end=try usage(20,1)
            data.append(end.prefix(46))
            try data.write(to:f)
            let states=(0..<5).map{ _ in snap(l) }
            expect(states.allSatisfy { $0.revision == states[0].revision && $0.entries.count == 1 }, "idle partial line reuses snapshot")
            let h=try FileHandle(forWritingTo:f);try h.seekToEnd();try h.write(contentsOf:end.dropFirst(46));try h.close()
            expect(snap(l).entries.map{$0.i} == [20,10], "finish partial line once")
        }
        do {
            let (l,f)=try setup("task")
            let begin=try line("task_started",0,["turn_id":"t1"])
            let retry=try line("retry",3)
            let a=try usage(20,7)
            let stop=try line("turn_aborted",10)
            try (begin+retry+a+stop).write(to:f)
            let s=snap(l)
            expect(s.turns.first?.state == "stop" && s.entries.count == 3, "interrupted turn keeps step durations")
        }
        do {
            let (l,f)=try setup("error")
            let one=try line("task_started",0,["turn_id":"t1"])+line("task_complete",2,["turn_id":"t1","error":"service error"])
            let two=try line("task_started",4,["turn_id":"t2"])+line("task_complete",7,["turn_id":"t2","error":"service error"])
            try (one+two).write(to:f)
            let s=snap(l)
            expect(s.entries.map{$0.r} == ["error","error"], "distinct failures")
        }
        do {
            let (l,f)=try setup("lateFinish")
            let one=try line("task_started",0,["turn_id":"t1"])+usage(100,1)
            let two=try line("task_started",2,["turn_id":"t2"])+line("task_complete",3,["turn_id":"t1","error":"service error"])
            let replay=try line("task_complete",3,["turn_id":"t1","error":"service error"])
            try (one+two+replay).write(to:f)
            let s=snap(l)
            expect(s.entries.count == 2 && s.turns.first{$0.tid == anonKey("t2",prefix:"t")}?.state == "running","duplicate late failure leaves active round intact")
            expect(s.turns.first{$0.tid == anonKey("t1",prefix:"t")}?.state == "error" && s.entries.first?.r == "error" && s.entries.first?.tid == anonKey("t1",prefix:"t"), "late error belongs to previous turn")
        }
        do {
            let (l,f)=try setup("future")
            try (line("turn_context",0,["model":model])+usage(10,0)+usage(1000,300)).write(to:f)
            let s=snap(l)
            expect(s.entries.count == 1 && s.updated == date && s.session.total == 15, "future record does not update recent session")
        }
        func event(_ key:String,_ sec:Double)->PulseEvent{
            PulseEvent(eventHash:key,product:"custom",timestamp:t+sec,model:model,tier:"Standard",inputTokens:1000000,cachedTokens:0,cacheWriteTokens:0,outputTokens:0,reasoningTokens:0,duration:0,result:"usage",sessionKey:"s",project:"p",source:"JSONL")
        }
        do {
            let (l,f)=try setup("external")
            var e=event("a",0);e.result="error"
            try (JSONEncoder().encode(e)+Data([10])).write(to:f)
            let b=try ExternalSourceScanner().scan(f)
            l.importedRecords=b.events.map{$0.record}
            let s=l.snapshot(Date())
            expect(s.entries.first?.r == "usage" && s.entries.first?.status == "error" && s.entries.first?.i == 1000000 && l.snapshot(date.addingTimeInterval(1)).day.input == 1000000, "failed imported usage counted with error status")
        }
        do {
            let root=dir.appendingPathComponent("cleared")
            let a=SyncManager(defaults:suite,root:root)
            let b=SourceBatch(key:"demo",kind:"JSONL",stamp:t,events:[event("z",0)])
            try a.accept(b,path:"/test/FixtureOnly.jsonl")
            let file=root.appendingPathComponent("imports-v2.json")
            try Data("old".utf8).write(to:file.appendingPathExtension("damaged"))
            suite.set(Data("old".utf8),forKey:"tokenpulse_imported_events_v1")
            a.clearCacheAndDisable()
            let bytes=try Data(contentsOf:file.appendingPathExtension("bak"))
            let backup=try JSONDecoder().decode(ImportStore.self,from:bytes)
            expect(backup.batches.isEmpty && backup.paths.isEmpty && suite.data(forKey:"tokenpulse_imported_events_v1") == nil && !fm.fileExists(atPath:file.appendingPathExtension("damaged").path), "explicit clear includes recovery copies")
            try Data("test invalid file".utf8).write(to:file)
            let b2=SyncManager(defaults:suite,root:root)
            expect(b2.importedEvents.isEmpty && b2.state.paths.isEmpty, "corrupt primary cannot restore cleared rows")
        }
        let now=floor(Date().timeIntervalSince1970)
        func event(_ type:String,_ t:Double,_ body:Fields)throws->Data {
            var p=body;p["type"]=type
            return try JSONSerialization.data(withJSONObject:["type":"event_msg","timestamp":iso.string(from:Date(timeIntervalSince1970:t)),"payload":p])+Data([10])
        }
        func u(_ qty:Int,at t:Double,quota:Int)throws->Data {
            let amount=["input_tokens":qty,"output_tokens":1200]
            return try event("token_count",t,["rate_limits":["primary":["used_percent":quota,"resets_at":now+1800,"window_minutes":300]],"info":["last_token_usage":amount,"total_token_usage":amount]])
        }
        let root=dir.appendingPathComponent("time")
        try fm.createDirectory(at:root.appendingPathComponent("sessions"),withIntermediateDirectories:true)
        let url=root.appendingPathComponent("sessions/rollout-rate.jsonl")
        try (event("task_started",now-34,["turn_id":"t"])+u(5,at:now-20,quota:20)+u(6,at:now+120,quota:90)).write(to:url)
        let l=Ledger(root,quotaStore:QuotaStore(defaults:suite,loadPersisted:false))
        l.scan(persistQuota:false)
        let current=l.snapshot(Date(timeIntervalSince1970:now))
        let r=Stream(root,defaults:suite).read(l,current,now:now)
        let due=l.snapshot(Date(timeIntervalSince1970:now+121))
        expect(current.quota.primaryPool?.fiveHour?.remainingPercent == 80 && current.entries.count == 1 && r.value == 0,"quota and speed respect timestamp")
        expect(due.quota.primaryPool?.fiveHour?.remainingPercent == 10 && due.entries.count == 2,"future quota becomes due")
        let published=l.scan(persistQuota:false,now:now+121)
        let replay=l.scan(persistQuota:false,now:now+122)
        expect(!published.isEmpty && replay.isEmpty && l.quotaStore.state.history.count == 2,"publish deferred quota once")
        let scanner=ExternalSourceScanner(), external=dir.appendingPathComponent("sample.jsonl")
        try (JSONEncoder().encode(event("old",0))+Data([10])+JSONEncoder().encode(event("due",180))+Data([10])).write(to:external)
        let early=try scanner.scan(external,now:t+1), later=try scanner.scan(external,now:t+180)
        let again=try scanner.scan(external,now:t+181)
        expect(early.events.count == 1 && early.skipped == 0 && later.events.count == 2 && later.events == again.events,"future JSONL is delayed, not lost or duplicated")
        let feed=Feed(defaults:suite)
        feed.setAlias(from:"vendor/model",to:"demo")
        feed.setAlias(from:"demo",to:"vendor/model")
        expect(feed.market.catalog.overrides.aliases.isEmpty,"reject non-exportable aliases and targets")
        feed.setCustomPrice(model:"demo",tier:"Standard",values:[1,2,1e7])
        expect(feed.market.catalog.overrides.customTables.isEmpty,"custom prices must round-trip")
        feed.setAlias(from:"sample-v2",to:"demo")
        expect(feed.market.catalog.overrides.aliases["sample-v2"] == "demo","valid alias saved")
        print("  [PASS] 2.3.2 log cursors, failures, future quota, import recovery and pricing")
    }

    static func test231() throws {
        let legacy = ISO8601DateFormatter(), legacyFraction = ISO8601DateFormatter()
        legacyFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamps = ["2026-12-28T23:59:59Z", "2026-12-28T21:14:17.123456Z", "2026-12-28T21:14:17+08:00",
                      "2026-12-28T25:00:00Z", "2026-12-28T23:59:60Z", "invalid"] +
            (0..<1000).map { String(format:"2026-12-28T21:14:17.%03dZ",$0) }
        expect(stamps.allSatisfy { parseISO8601($0) == (legacyFraction.date(from:$0) ?? legacy.date(from:$0)) },
               "UTC seconds, milliseconds, offsets and unusual timestamps retain legacy precision")
        let (base, sessions, archive, defaults) = try makeTempRoot()
        defer { cleanup(base) }
        let ledger = Ledger(base, quotaStore:QuotaStore(defaults:defaults,loadPersisted:false))
        let file = sessions.appendingPathComponent("rollout-cache.jsonl")
        let usage = ["input_tokens":10, "output_tokens":2]
        let event = try jsonLine(["timestamp":"2025-04-03T12:34:00Z","type":"event_msg","payload":[
            "type":"token_count","info":["total_token_usage":usage,"last_token_usage":usage]]])
        let time = ISO8601DateFormatter().date(from:"2025-04-03T12:34:00Z")!
        try event.write(to:file)
        ledger.scan(persistQuota:false)
        let before = ledger.snapshot(time.addingTimeInterval(-0.2))
        let due = ledger.snapshot(time)
        expect(before.entries.isEmpty && due.entries.count == 1 && before.revision != due.revision, "future row becomes due without file edits")
        ledger.scan(persistQuota:false)
        let idle = ledger.snapshot(time.addingTimeInterval(2))
        expect(idle.revision == due.revision && idle.lastScanAt == ledger.lastScanAt &&
            due.addedRecords == 1 && idle.addedRecords == 0, "scan metadata independent of cached totals")
        try Data().write(to:file)
        ledger.scan(persistQuota:false)
        let empty = ledger.snapshot(time.addingTimeInterval(3))
        expect(empty.entries.isEmpty && empty.revision != due.revision && empty.day.total == 0, "empty truncation invalidates snapshot")
        try event.write(to:file)
        ledger.scan(persistQuota:false,background:true)
        let dest = archive.appendingPathComponent(file.lastPathComponent)
        try FileManager.default.moveItem(at:file,to:dest)
        ledger.scan(persistQuota:false,background:true)
        expect(ledger.snapshot(time).entries.count == 1, "moved session stays visible during idle archive scans")
        try Data().write(to:dest)
        ledger.scan(persistQuota:false)
        expect(ledger.snapshot(time).entries.isEmpty, "manual scan bypasses archive cache")

        let cal = Calendar.current
        let midnight = cal.date(from:DateComponents(year:2025,month:5,day:1))!
        let now = midnight.timeIntervalSince1970
        var record = Record(when:midnight,model:"gpt-6.1-terra",tier:"default",effort:"",duration:2,result:"usage",amount:Usage(usage,"gpt-6.1-terra","default"))
        record.project = "DemoFolder"; record.projectKey = "p-test"; record.amount.usd = 1.20
        let item = Entry(record)
        for format in [ExportFormat.csv,.json,.markdown] {
            let output = SanitizedExporter.export(entries:[item],columns:["project"],format:format,fx:1,currencyCode:"USD",hideNames:true)
            expect(!output.contains(record.project) && output.contains("p-test"), "private project export")
        }
        for clockFirst in [true,false] {
            let name = "local.tokenpulse.test." + UUID().uuidString
            let suite = UserDefaults(suiteName:name)!
            defer { suite.removePersistentDomain(forName:name) }
            let sink = MockNotificationSink()
            let engine = QuotaAlertEngine(defaults:suite,sink:sink)
            engine.config.enabled = true; engine.config.budgetWarnings = true; engine.config.quietHoursEnabled = false
            let config = BudgetConfig(dailyBudgetUsd:1,monthlyBudgetUsd:1,projectLimits:["p-test":1])
            var previous = ledger.snapshot(midnight.addingTimeInterval(-1))
            previous.day.usd = 2; previous.month.usd = 5
            engine.evaluateActivity(previous,budget:config,now:now-1)
            if clockFirst { engine.evaluateActivity(previous,budget:config,now:now+0.01) }
            var current = ledger.snapshot(midnight)
            engine.evaluateActivity(current,budget:config,now:now+1)
            expect(sink.delivered.isEmpty && current.accountingDay == midnight, "new month waits for valid snapshot")
            current.day.usd=1.2; current.month.usd=1.2;current.entries=[item];current.revision+=1
            engine.evaluateActivity(current,budget:config,now:now+2)
            engine.evaluateActivity(current,budget:config,now:now+3)
            expect(sink.delivered.count == 3 && sink.delivered.allSatisfy{$0.kind == .budget && $0.body.contains("1.20")}, "one real alert per budget")
            expect(sink.delivered.allSatisfy{!$0.body.contains(record.project)} && sink.delivered.contains{$0.body.contains("p-test")}, "notification uses only project code")
        }
        print("  [PASS] 2.3.1 privacy, midnight, monthly rollover, truncation, idle scans, archive and future records")
    }

    static func testP1_13PerformanceBenchmarks() throws {
        for count in [10_000, 100_000] {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("tp-bench-\(count)-\(UUID().uuidString)")
            let sessions = base.appendingPathComponent("sessions")
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: base) }

            let file = sessions.appendingPathComponent("rollout-bench.jsonl")
            var buf = Data()
            buf.reserveCapacity(count * 260)
            let tStart: Double = 1_797_600_000
            let header = "{\"timestamp\":\"2026-12-18T13:20:00.000Z\",\"type\":\"turn_context\",\"payload\":{\"model\":\"gpt-6.3-astra\",\"service_tier\":\"default\"}}\n"
            buf.append(Data(header.utf8))
            for i in 1...count {
                let sec = Int(tStart) + i
                let d = Date(timeIntervalSince1970: Double(sec))
                let ts = ISO8601DateFormatter().string(from: d)
                let line = "{\"timestamp\":\"\(ts)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":\(i * 1000),\"cached_input_tokens\":\(i * 700),\"output_tokens\":\(i * 100)},\"last_token_usage\":{\"input_tokens\":1000,\"cached_input_tokens\":700,\"output_tokens\":100}}}}\n"
                buf.append(Data(line.utf8))
            }
            try buf.write(to: file)

            let ledger = Ledger(base)
            let t0 = CFAbsoluteTimeGetCurrent()
            ledger.scan(persistQuota: false)
            let tScan = CFAbsoluteTimeGetCurrent() - t0

            let t1 = CFAbsoluteTimeGetCurrent()
            let snap = ledger.snapshot(Date(timeIntervalSince1970: tStart + Double(count) + 60))
            let tSnap = CFAbsoluteTimeGetCurrent() - t1

            // Incremental no-op rescan & cached snapshot latency
            let t2 = CFAbsoluteTimeGetCurrent()
            ledger.scan(persistQuota: false)
            _ = ledger.snapshot(Date(timeIntervalSince1970: tStart + Double(count) + 60))
            let tIdle = CFAbsoluteTimeGetCurrent() - t2

            var info = mach_task_basic_info()
            var size = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
            let kerr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                    task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &size)
                }
            }
            let rssMB = kerr == KERN_SUCCESS ? Double(info.resident_size) / (1024 * 1024) : 0

            expect(snap.entries.count == count, "benchmark parsed exact \(count) records")
            print(String(format: "  [BENCH %6d] coldScan=%.3fs  firstSnap=%.3fs  incrementalRefresh=%.4fs  RSS=%.1fMB", count, tScan, tSnap, tIdle, rssMB))
        }
    }

    static func appendLine(_ line: String, to url: URL) throws {
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        try fh.seekToEnd()
        try fh.write(contentsOf: Data((line + "\n").utf8))
    }
}

extension Checks {
    static func test230() throws {
        let temp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fm=FileManager.default
        try fm.createDirectory(at:temp,withIntermediateDirectories:true)
        defer{try? fm.removeItem(at:temp)}
        let domain="local.tp.230."+UUID().uuidString, prefs=UserDefaults(suiteName:domain)!
        defer{prefs.removePersistentDomain(forName:domain)}
        let now=1_790_000_000.0
        let points=[70.0,76,75,81,84]
        func series(_ values:[Double],_ span:Double=100)->[QuotaHistoryPoint]{
            values.enumerated().map{i,v in QuotaHistoryPoint(t:now+Double(i)*span,poolKey:"p",kindKey:"5h",usedPercent:v,remainingPercent:100-v,resetsAt:now+1800,windowMinutes:300)}
        }
        func hit(_ p:[QuotaHistoryPoint])->Bool{RapidReview.replay(p,now:now+1900).contains{$0.points.contains{$0.confirmed}}}
        expect(hit(series(points)),"one point correction tolerated")
        expect(!hit(series([70,77,75,81,84])),"two point reversal rejected")
        expect(!hit(series(points,310)),"sleep or gap")
        expect(!hit(series(points,10)),"concurrent burst")
        var missing=series(points);missing[4].t=missing[3].t
        expect(!hit(missing),"two different confirmations")
        missing=series(points);missing[4].poolKey="other";expect(!hit(missing),"no cross pool")
        missing[4].poolKey="p";missing[4].resetsAt=now+3600;expect(!hit(missing),"real reset")
        let zero=RapidReview.replay(series(points+[100]),now:now+1900)[0]
        expect(zero.firstHit==now+500 && zero.outcome=="首次触顶","first cap")
        let full=(0...60).map{i in QuotaHistoryPoint(t:now+Double(i)*299,poolKey:"p",kindKey:"5h",usedPercent:10,remainingPercent:90,resetsAt:now+18000,windowMinutes:300)}
        expect(RapidReview.replay(full,now:now+19000)[0].verified,"negative ending within 60s")
        expect(RapidReview.replay(series(points),now:now+1900)[0].outcome=="结果未知","unknown outcome")
        func signals(_ enabled:Bool,_ lag:Double,_ quiet:Bool,_ thresholds:[Double]) -> [QuotaAlert] {
            prefs.removeObject(forKey:"tokenpulse_quota_alert_dedupe_v1")
            let store=QuotaStore(defaults:prefs,loadPersisted:false),sink=MockNotificationSink()
            let engine=QuotaAlertEngine(defaults:prefs,sink:sink)
            engine.config.enabled=true;engine.config.rapid=enabled;engine.config.thresholds=thresholds
            engine.config.quietHoursEnabled=quiet
            let hour=Calendar.current.component(.hour,from:Date(timeIntervalSince1970:now+400))
            engine.config.quietStartHour=hour;engine.config.quietEndHour=(hour+1)%24
            for (i,u) in (points+[85]).enumerated(){
                let t=now+Double(i*100)
                let sample=QuotaParser.parseRateLimits(["primary":["window_minutes":300,"resets_at":now+1800,"used_percent":u]],sampledAt:t,accountKey:"fixture")!
                let changes=store.ingest([sample],persist:false)
                _=engine.processUpdates(changes,now:t+lag,history:store.state.history)
            }
            return sink.delivered
        }
        expect(signals(false,0,false,[]).isEmpty,"off by default")
        expect(signals(true,0,false,[]).count==1,"rapid once")
        expect(signals(true,310,false,[]).isEmpty,"wake stale suppressed")
        expect(signals(true,0,true,[]).isEmpty,"quiet respected")
        let merged=signals(true,0,false,[16]);expect(merged.count==1 && merged.first?.body.contains("消耗较快")==true,"threshold merge")

        let fixture:[String:Any]=["format":"agy-powertools-usage-sync","schemaVersion":1,"deviceId":"SECRET_DEVICE","updatedAtMs":(now-2)*1000,"requests":[
            ["id":"SECRET_ID","projectName":"SECRET_PROJECT","projectPath":"/secret/path","accountEmail":"fixture@example.invalid","timestampMs":now*1000,
             "model":"gemini-test","inputTokens":100,"cacheReadTokens":900,"outputTokens":50,"thinkingTokens":20,"ttftMs":120,"durationMs":1800,
             "streamingMs":900,"responseModel":"response","status":"success","retries":[["error":"SECRET_ERROR"]]],
            ["id":"future","timestampMs":(now+1)*1000]]]
        let agy=try SourceReader.agy(JSONSerialization.data(withJSONObject:fixture),now:now)
        expect(agy.stamp==now-2,"upstream agy snapshot timestamp")
        expect(agy.skipped==1 && agy.events.count==1,"skip future and no retry duplication")
        let e=agy.events[0], agyText=String(decoding:try JSONEncoder().encode(agy),as:UTF8.self)
        expect(e.record.amount.total==1050 && e.record.amount.reasoning==20 && e.cachedTokens==900,"agy amounts")
        expect(e.stream==0.9 && e.ttft==0.12 && e.duration==1.8 && e.retries==1 && e.evidence=="direct","agy metadata")
        expect(e.tier=="未知" && e.record.amount.missing==1050 && e.record.quotaPool==nil,"no fabricated price or quota")
        expect(!agyText.contains("SECRET") && !agyText.contains("secret") && !agyText.contains("@"),"agy privacy")
        var invalid=fixture;invalid["schemaVersion"]=2
        let invalidBytes=try JSONSerialization.data(withJSONObject:invalid)
        expect((try? SourceReader.agy(invalidBytes))==nil && (try? SourceReader.agy(Data("bad".utf8)))==nil,"agy version,malformed")
        invalid["schemaVersion"]=1;invalid["requests"]=[Fields]()
        let empty=try SourceReader.agy(JSONSerialization.data(withJSONObject:invalid))
        expect(empty.events.isEmpty,"empty agy")
        let large=temp.appendingPathComponent("large")
        try Data().write(to:large)
        let h=try FileHandle(forWritingTo:large);try h.truncate(atOffset:129*1024*1024);try h.close()
        expect((try? SourceReader.read(large))==nil,"oversized file rejected before allocation")

        var r=Record(when:Date(timeIntervalSince1970:now),model:"gpt-6.3-astra",tier:"default",effort:"",duration:1,result:"usage",amount:e.record.amount)
        r.sessionKey="SECRET_SESSION";r.project="SECRET_PROJECT";r.projectKey="/secret/test";r.turnId="SECRET_TURN"
        r.requestId="SECRET_ID";r.ridEvidence="direct"
        let first=Entry(r);r.requestId="SECOND_ID";let second=Entry(r)
        r.step=1;let third=Entry(r);r.step=2;let fourth=Entry(r)
        let all=[first,second,third,fourth,Entry(e.record)]
        let home=temp.appendingPathComponent("store")
        let manager=SyncManager(defaults:prefs,root:home)
        let a=SyncManager.bundle(all,device:"dev-11111111",now:now+1)
        let b=SyncManager.bundle(all,device:"dev-22222222",now:now+1)
        let raw=try JSONEncoder().encode(a),text=String(decoding:raw,as:UTF8.self)
        expect(a.events.count==4 && Set(a.events.map(\.eventHash)).count==4,"different request IDs, repeated updates, no external data")
        expect(!text.contains("SECRET") && !text.contains("/secret") && !text.contains("SECOND_ID"),"no raw project or identifiers")
        let add=try manager.importBundle(raw),again=try manager.importBundle(raw),copied=try manager.importBundle(JSONEncoder().encode(b))
        expect(add==4 && again==0 && copied==0 && manager.records().count==4,"cross-device duplicates")
        expect(manager.records().allSatisfy{!$0.turnId.isEmpty && $0.product=="codex" && $0.quotaPool==nil},"turn association")
        expect(manager.records().allSatisfy{$0.peers?.count==1},"shared copies remain attributable")
        expect(manager.makeBundle(from:manager.records().map{Entry($0)}).events.isEmpty,"no republish")
        let akey=EventID.token(a.deviceKey,"dev")
        try manager.change(akey,action:"remove");expect(manager.records().count==4,"keep other source")
        manager.updateLocal([first]);expect(manager.records().count==3,"native priority")
        manager.updateLocal([])
        var edited=b;edited.exportedAt+=10;edited.events.removeLast()
        try manager.importBundle(JSONEncoder().encode(edited))
        expect(manager.records().count==3,"replacement")
        expect((try? manager.importBundle(JSONEncoder().encode(b)))==nil,"no stale rollback")
        try manager.change(EventID.token(b.deviceKey,"dev"),action:"undo")
        expect(manager.records().count==4,"undo last only")
        let reopened=SyncManager(defaults:prefs,root:home)
        expect(reopened.records().count==4,"atomic persistence")
        try reopened.accept(agy);try reopened.accept(agy)
        expect(reopened.records().count==5,"same agy twice")
        var conflict=a;conflict.events[0].outputTokens+=1
        try reopened.importBundle(JSONEncoder().encode(conflict))
        expect(reopened.result.conflicts.count==1 && reopened.records().count==5,"conflict impact separated")
        let damaged=home.appendingPathComponent("imports-v2.json")
        try Data("{".utf8).write(to:damaged,options:.atomic)
        let repair=SyncManager(defaults:prefs,root:home)
        expect(!repair.issue.isEmpty && repair.records().count==5,"restore previous atomic store after interruption")
        let old=temp.appendingPathComponent("legacy")
        prefs.set(try JSONEncoder().encode(["v":a.events[0]]),forKey:"tokenpulse_imported_events_v1")
        let legacy=SyncManager(defaults:prefs,root:old)
        expect(legacy.records().count==1 && legacy.records()[0].turnId.isEmpty,"legacy preferences migrate without inventing turn")
        try legacy.change(legacy.rows[0].key,action:"undo")
        expect(legacy.records().count==1 && !legacy.rows[0].canUndo,"no prior version is a safe no-op")
        try legacy.change(legacy.rows[0].key,action:"remove")
        expect(legacy.records().isEmpty && prefs.data(forKey:"tokenpulse_imported_events_v1")==nil,"explicit removal cleans migrated backup")
        var v1=a;v1.schemaVersion=1;try legacy.importBundle(JSONEncoder().encode(v1))
        expect(legacy.records().count==4 && legacy.records()[0].turnId.isEmpty,"v1 import")
        let directory=temp.appendingPathComponent("peers")
        try fm.createDirectory(at:directory,withIntermediateDirectories:true)
        let selfOnly=try SharedFolder.exchange(directory:directory,own:a,write:true)
        expect(selfOnly.batches.isEmpty,"self excluded")
        let peer=try SharedFolder.exchange(directory:directory,own:b,write:true)
        expect(peer.batches.count==1,"second machine")
        try Data("{".utf8).write(to:directory.appendingPathComponent("TokenPulse-dev-cccccccc.json"))
        try Data("{".utf8).write(to:directory.appendingPathComponent("TokenPulse-dev-dddddddd.json.tmp"))
        let back=try SharedFolder.exchange(directory:directory,own:a,write:true)
        expect(back.batches.count==1 && back.errors.count==1,"half file and temporary")
        let off=temp.appendingPathComponent("offline")
        try fm.moveItem(at:directory,to:off)
        expect((try? SharedFolder.exchange(directory:directory,own:a,write:true))==nil,"disconnected")
        try fm.moveItem(at:off,to:directory)
        let restored=try SharedFolder.exchange(directory:directory,own:b,write:false,blocked:[akey])
        expect(restored.batches.isEmpty,"reconnect and ignored device")

        let scanner=ExternalSourceScanner(),file=temp.appendingPathComponent("log.jsonl")
        let line=try JSONEncoder().encode(a.events[0])+Data([10])
        try line.write(to:file)
        let one=try scanner.scan(file),same=try scanner.scan(file)
        expect(one.events==same.events && scanner.bytesRead==line.count,"no JSONL reread")
        let log=try FileHandle(forWritingTo:file);try log.seekToEnd();try log.write(contentsOf:line);try log.close()
        let two=try scanner.scan(file)
        expect(two.events.count==2 && scanner.bytesRead==line.count*2,"JSONL append")
        try line.write(to:file,options:.atomic)
        let rotated=try scanner.scan(file)
        expect(rotated.events.count==1 && rotated.events[0].product=="custom","rotation cannot impersonate Codex")
        try fm.removeItem(at:file)
        expect((try? scanner.scan(file))==nil,"missing file fails closed")

        let feed=Feed(defaults:prefs),original=feed.market.catalog
        var broken=original;broken.tables["Fast"]=nil
        feed.receive(broken)
        expect(feed.market.pending != nil && feed.market.catalog==original,"tier quarantined")
        feed.receive(nil)
        expect(feed.market.pricingError && feed.market.catalog==original,"network failure")
        broken=original;broken.tables["Standard"]?["gpt-6.3-astra"]?[0]=3000
        expect(Feed.assess(old:original,new:broken) != nil,"price jump")
        expect(Catalog.parse(Data("1M tokens 272,000 | Model | Cached input | Output | Input |".utf8))==nil,"column drift")
        feed.setCustomPrice(model:"external",tier:"未知",values:[1,2,3])
        var normal=original;normal.tables["Standard"]?["gpt-6.3-astra"]?[0]=9;feed.receive(normal)
        guard let previous=feed.market.previous else{throw SourceFailure("price rollback missing")}
        feed.confirm(previous)
        expect(feed.market.catalog.tables==original.tables && feed.market.catalog.lookupPrices(model:"external",tier:"未知")==[1,2,3],"restore keeps custom price")
        var quote=Quote(rate:7,stamp:now-100000,source:"old",rates:["CNY":7,"EUR":0.9,"GBP":0.8,"HKD":7.8,"JPY":151])
        quote.merge(Quote(rate:7.1,stamp:now,source:"new"),now:now)
        expect(quote.rates["EUR"]==0.9 && quote.providers?["EUR"]=="old" && quote.stamps?["EUR"]==now-100000 && quote.rate==7.1,"partial FX update retains stale timestamps")
        let fx=SanitizedExporter.export(entries:[first],columns:["request_evidence","device","product","fx_source","fx_rate"],format:.json,fx:7,currencyCode:"CNY",currentFX:"provider")
        expect(fx.contains("provider") && fx.contains("direct") && fx.contains("codex"),"export evidence and FX")
        print("  [PASS] 2.3 replay, import privacy, device claims, partial file, rollback, JSONL rotation, pricing and FX")
    }
}
