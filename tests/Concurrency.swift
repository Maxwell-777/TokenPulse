import Foundation

@main struct ConcurrencyChecks {
    static func main() throws {
        let domain = "local.TokenPulse.concurrent." + UUID().uuidString
        let prefs = UserDefaults(suiteName: domain)!
        defer { prefs.removePersistentDomain(forName: domain) }
        if CommandLine.arguments.count > 1 {
            let input = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
            let plist = try PropertyListSerialization.propertyList(from: input, format: nil) as! [String: Any]
            for key in ["tokenpulse_quota_state_v1", "tokenpulse_pricing_history_v1"] {
                prefs.set(plist[key], forKey: key)
            }
            let old = try JSONDecoder().decode(QuotaState.self, from: plist["tokenpulse_quota_state_v1"] as! Data)
            let days = try JSONDecoder().decode([String: MarketSnapshotRecord].self, from: plist["tokenpulse_pricing_history_v1"] as! Data)
            let migrated = QuotaStore(defaults: prefs).state
            precondition(migrated.history == old.history && migrated.activePoolKey == old.activePoolKey)
            precondition(PricingHistoryStore(defaults: prefs).read().days == days)
            print("[PASS] Preserved \(old.history.count) history points and \(days.count) saved market days")
        }
        let storage = QuotaStore(defaults: prefs, loadPersisted: false)
        let pricing = PricingHistoryStore(defaults: prefs)
        let start = 1797681600.0
        let group = DispatchGroup()
        let ui = DispatchQueue(label: "test.snapshot-reader")
        let feed = DispatchQueue(label: "test.pricing-writer")
        let ledger = DispatchQueue(label: "test.quota-writer")
        let catalog = Catalog.builtIn
        for i in 0..<500 {
            feed.async(group: group) {
                pricing.record(catalog: catalog, quote: Quote(rate: 7), now: start + Double(i)*3600)
            }
            ledger.async(group: group) {
                let t = start + Double(i)*10
                let rl: Fields = ["primary":["used_percent":Double(i)/6,"window_minutes":300,"resets_at":start+18000]]
                let sample = QuotaParser.parseRateLimits(rl,sampledAt:t,accountKey:nil)!
                storage.ingest([sample], persist:false)
                let snapshot = storage.state
                let history = pricing.read()
                ui.async(group: group) {
                    for kind in ["5h","7d","5h"] {
                        _ = snapshot.estimatedExhaustion(poolKey:snapshot.activePoolKey,kindKey:kind,at:t)
                    }
                    precondition(snapshot.history.count == i+1)
                    _ = history.days[PricingHistoryStore.dayKey(for:t)]
                }
            }
        }
        group.wait()
        precondition(storage.state.history.count == 500)
        print("[PASS] Concurrent feed, 500 immutable quota snapshots and 1500 ETA reads")
    }
}
