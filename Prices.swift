import Foundation

// MARK: - Multi-Currency (P2) & Pricing Accuracy (P1-10)

enum CurrencyCode: String, Codable, CaseIterable, Equatable {
    case USD, CNY, EUR, JPY, GBP, HKD
    var symbol: String {
        switch self {
        case .USD: return "$"
        case .CNY: return "¥"
        case .EUR: return "€"
        case .JPY: return "JP¥"
        case .GBP: return "£"
        case .HKD: return "HK$"
        }
    }
    var defaultRateFromUSD: Double {
        switch self {
        case .USD: return 1.0
        case .CNY: return 7.0
        case .EUR: return 0.92
        case .JPY: return 150.0
        case .GBP: return 0.79
        case .HKD: return 7.8
        }
    }
    var label: String {
        switch self {
        case .USD: return "美元 (USD)"
        case .CNY: return "人民币 (CNY)"
        case .EUR: return "欧元 (EUR)"
        case .JPY: return "日元 (JPY)"
        case .GBP: return "英镑 (GBP)"
        case .HKD: return "港币 (HKD)"
        }
    }
}

enum PricingMode: String, Codable, Equatable {
    case current = "current"
    case saved = "saved"
}

struct PricingOverrides: Codable, Equatable {
    // tier -> model -> [input, output, read, 30m_write, 12h_write, (optional long 5)]
    var customTables: [String: [String: [Double]]] = [:]
    // alias -> target canonical model
    var aliases: [String: String] = [:]

    var isEmpty: Bool { customTables.isEmpty && aliases.isEmpty }
}

struct SavedQuoteInfo: Codable, Equatable {
    var usd: Double?
    var rateVersion: String
    var fxRate: Double
    var fxStamp: Double
    var fxSource: String
    var isFallback: Bool
    var fxRates: [String: Double]? = nil
    var uncachedUSD: Double? = nil
    var labels: [String:String]? = nil
    var cacheSpread: Double? = nil
}

struct Catalog: Codable, Equatable {
    // USD per million, short then long. In each group: input, output, read, 30m write, 12h write.
    var tables = [String: [String: [Double]]]()
    var checked = 0.0
    var overrides = PricingOverrides()

    static func tier(_ raw: String) -> String {
        switch raw.lowercased() {
        case "fast", "priority": return "Fast"
        case "", "default", "standard", "auto": return "Standard"
        case "batch": return "Batch"
        case "flex": return "Flex"
        case "ultrafast", "ultra_fast": return "Ultrafast"
        default: return raw
        }
    }

    private static let versionFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    var versionLabel: String {
        if checked > 0 {
            let d = Date(timeIntervalSince1970: checked)
            return "OpenAI 官方 · \(Self.versionFormatter.string(from: d))"
        }
        return "内置价格表 · 2026-12-19"
    }

    static func parse(_ data: Data) -> Self? {
        guard data.count < 2_000_000, let text = String(data: data, encoding: .utf8),
              text.contains("272,000"), text.contains("1M tokens") else { return nil }
        var result = Self(), name = "", cols = 0
        for raw in text.components(separatedBy: .newlines) {
            let l = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if l.hasPrefix("###") {
                name = ["Standard", "Fast", "Ultrafast", "Batch", "Flex"].first { l == "### " + $0 + " pricing data" || l == "#### " + $0 } ?? ""
                cols = 0; continue
            }
            if name.isEmpty || !l.hasPrefix("|") { continue }
            let fields = l.dropFirst().dropLast().components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            if fields.first == "Model" {
                let labels = ["Short context input", "Short context output", "Short context cached input", "Short context 30m write", "Short context 12h write"]
                if Array(fields.dropFirst()) == labels + labels.map({ $0.replacingOccurrences(of: "Short", with: "Long") }) { cols = 10 }
                else if fields == ["Model", "Input", "Output", "Cached input"] { cols = 3 }
                else { cols = 0 }
                continue
            }
            guard cols > 0, fields.count == cols + 1, let key = fields[0].split(separator: " ").first.map(String.init),
                  key.hasPrefix("gpt-"), key.count < 80, key.allSatisfy({ $0.isLetter || $0.isNumber || "-._".contains($0) }) else { continue }
            let numbers = fields.dropFirst().compactMap { x -> Double? in
                if x == "-" || x == "—" { return -1 }
                guard x.hasPrefix("$"), let value = Double(x.dropFirst()), value.isFinite, value >= 0, value <= 10000 else { return nil }
                return value
            }
            guard numbers.count == cols, numbers[0] > 0, numbers[1] > 0 else { continue }
            result.tables[name, default: [:]][key] = numbers
        }
        guard (result.tables["Standard"]?.count ?? 0) >= 5, (result.tables["Fast"]?.count ?? 0) >= 3 else { return nil }
        result.checked = Date().timeIntervalSince1970
        return result
    }

    static var builtIn: Self = {
        var result = Self()
        for (m, (i, c, o)) in Usage.prices {
            for (k, f) in ["Standard": 1.0, "Fast": 2.0, "Batch": 0.5, "Flex": 0.5] {
                let a: [Double] = [i, o, c, i * 1.25, i * 2.5, i * 2, o * 1.5, c * 2, i * 2.5, i * 5]
                result.tables[k, default: [:]][m] = a.map { $0 * f }
            }
        }
        return result
    }()

    func resolveModel(_ model: String) -> String {
        var cur = model
        var visited = Set<String>()
        while let next = overrides.aliases[cur], !next.isEmpty, visited.insert(cur).inserted {
            cur = next
        }
        return cur
    }

    func lookupPrices(model: String, tier: String) -> [Double]? {
        let tKey = Self.tier(tier)
        if let custom = overrides.customTables[tKey]?[model] { return custom }
        let resolved = resolveModel(model)
        if let custom = overrides.customTables[tKey]?[resolved] { return custom }
        if let base = tables[tKey]?[resolved] { return base }
        return nil
    }

    /// Calculates USD cost. Note:
    /// - `u.output` already includes `u.reasoning`, so reasoning is NOT double-billed.
    /// - Long context threshold: `u.input > 272_000` (so 272,000 is short, 272,001 is long).
    /// - Cache writes default to 30m rate (`prices[i+3]`).
    func price(_ u: Usage, model: String, tier: String) -> Double? {
        guard let prices = lookupPrices(model: model, tier: tier) else { return nil }
        let i = prices.count == 10 && u.input > 272_000 ? 5 : 0
        guard prices.count >= i + 3, prices[i] >= 0, prices[i + 1] >= 0,
              u.cached == 0 || prices[i + 2] >= 0,
              u.writes == 0 || (prices.count > i + 3 && prices[i + 3] >= 0) else { return nil }
        let uncached = max(0, u.input - u.cached - u.writes)
        var fee = Double(uncached) * prices[i]
        fee += Double(u.cached) * prices[i + 2] + Double(u.output) * prices[i + 1]
        if u.writes > 0 { fee += Double(u.writes) * prices[i + 3] }
        return fee / 1_000_000.0
    }

    /// Estimate hypothetical USD cost if cached reads had been billed at normal uncached input rate.
    /// Transparently labeled as an API-equivalent estimate, never actual billing savings.
    func uncachedEquivalentPrice(_ u: Usage, model: String, tier: String) -> Double? {
        var noCache = u
        noCache.cached = 0
        return price(noCache, model: model, tier: tier)
    }
}

struct Quote: Codable, Equatable {
    var rate = 0.0, stamp = 0.0, checked = 0.0, source = ""
    var rates: [String: Double] = [:] // Additional currencies from USD

    var stamps: [String:Double]?
    var providers: [String:String]?
    func label(_ code:String) ->String {
        let time=stamps?[code] ?? stamp
        let name=providers?[code] ?? source
        return ((rates[code] ?? (code=="CNY" ? rate:0))>0 && time>0) ? name+" · "+String(Int(time)) : "备用汇率"
    }
    mutating func merge(_ incoming:Quote,now:Double) {
        var dates=stamps ?? [:], names=providers ?? [:]
        if rate>0 {rates["CNY"]=rate}
        for code in rates.keys {dates[code]=dates[code] ?? stamp;names[code]=names[code] ?? source}
        var values=incoming.rates
        if incoming.rate>0 {values["CNY"]=incoming.rate}
        for (code,value) in values where value>0 {
            let time=incoming.stamps?[code] ?? incoming.stamp
            guard time >= (dates[code] ?? 0) || (dates[code] ?? 0)>now+300 else {continue}
            rates[code]=value;dates[code]=time;names[code]=incoming.providers?[code] ?? incoming.source
            if code=="CNY" {rate=value;stamp=time;source=names[code] ?? "";checked=incoming.checked}
        }
        stamps=dates;providers=names
    }

    func rate(for currency: CurrencyCode, manualCNY: Bool, fallbackCNY: Double) -> Double {
        if currency == .USD { return 1.0 }
        if currency == .CNY {
            return (!manualCNY && rate > 0) ? rate : fallbackCNY
        }
        if let r = rates[currency.rawValue], r > 0 { return r }
        return currency.defaultRateFromUSD
    }

    static func parse(_ data: Data, daily: Bool = false) -> Self? {
        guard data.count < 100_000, let d = try? JSONSerialization.jsonObject(with: data) as? Fields, d["base"] as? String == "USD" else { return nil }
        let now = Date().timeIntervalSince1970
        let v: Double, t: Double
        var extras: [String: Double] = [:]
        if daily {
            guard d["quote"] as? String == "CNY", let x = d["rate"] as? Double, let day = d["date"] as? String,
                  let s = ISO8601DateFormatter().date(from: day + "T00:00:00Z") else { return nil }
            v = x; t = s.timeIntervalSince1970
            extras["CNY"] = x
        } else {
            guard d["success"] as? Bool == true, let rDict = d["rates"] as? Fields,
                  let x = rDict["CNY"] as? Double, let s = d["timestamp"] as? Double else { return nil }
            v = x; t = s
            for code in ["CNY", "EUR", "JPY", "GBP", "HKD"] {
                if let rv = rDict[code] as? Double, rv.isFinite, rv > 0, rv < 10000 {
                    extras[code] = rv
                }
            }
        }
        guard (1...20).contains(v), t <= now + 300, t > now - (daily ? 7 * 86400 : 86400) else { return nil }
        return Self(rate: v, stamp: t, checked: now, source: daily ? "Frankfurter · ECB" : "FXRatesAPI", rates: extras)
    }
}

struct MarketSnapshotRecord: Codable, Equatable {
    var dayKey: String // yyyy-MM-dd
    var catalog: Catalog
    var quote: Quote
    var savedAt: Double
}

final class PricingHistoryStore {
    private let defaults: UserDefaults
    private let key = "tokenpulse_pricing_history_v1"
    private let lock = NSLock()
    private var revision = 0
    private var snapshots: [String: MarketSnapshotRecord] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let d = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode([String: MarketSnapshotRecord].self, from: d) {
            self.snapshots = decoded
        }
    }

    // One immutable view for an entire ledger pass, including when the feed refreshes mid-pass.
    func read() -> (revision: Int, days: [String: MarketSnapshotRecord]) {
        lock.lock(); defer { lock.unlock() }
        return (revision, snapshots)
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    static func dayKey(for ts: Double) -> String {
        dateFormatter.string(from: Date(timeIntervalSince1970: ts))
    }

    func record(catalog: Catalog, quote: Quote, now: Double = Date().timeIntervalSince1970) {
        let dk = Self.dayKey(for: now)
        lock.lock(); defer { lock.unlock() }
        // Preserve migrated days. Only fill missing currencies, never rewrite a saved rate or price.
        if let existing = snapshots[dk] {
            var updated = existing
            if updated.quote.rate <= 0 && quote.rate > 0 {
                updated.quote = quote
                updated.quote.rates.merge(existing.quote.rates) { _, original in original }
                for code in existing.quote.rates.keys {
                    if updated.quote.stamps==nil {updated.quote.stamps=[:]}
                    if updated.quote.providers==nil {updated.quote.providers=[:]}
                    updated.quote.stamps?[code]=existing.quote.stamps?[code] ?? existing.quote.stamp
                    updated.quote.providers?[code]=existing.quote.providers?[code] ?? existing.quote.source
                }
            }
            for (code, rate) in quote.rates where rate > 0 && (existing.quote.rates[code] ?? 0) <= 0 {
                updated.quote.rates[code] = rate
                if updated.quote.stamps==nil {updated.quote.stamps=[:];updated.quote.providers=[:]}
                updated.quote.stamps?[code]=quote.stamps?[code] ?? quote.stamp
                updated.quote.providers?[code]=quote.providers?[code] ?? quote.source
            }
            guard updated != existing else { return }
            snapshots[dk] = updated
        } else {
            snapshots[dk] = MarketSnapshotRecord(dayKey: dk, catalog: catalog, quote: quote, savedAt: now)
        }
        revision += 1
        if snapshots.count > 120 {
            let keep = snapshots.keys.sorted().suffix(120)
            snapshots = snapshots.filter { keep.contains($0.key) }
        }
        if let d = try? JSONEncoder().encode(snapshots) {
            defaults.set(d, forKey: key)
        }
    }

    /// Look up historical snapshot for event timestamp; if unavailable, returns fallback flag = true using current market.
    static func quoteInfo(days: [String: MarketSnapshotRecord], for usage: Usage, model: String, tier: String, at ts: Double, currentCatalog: Catalog, currentQuote: Quote, fallbackFX: Double) -> SavedQuoteInfo {
        let dk = Self.dayKey(for: ts)
        if let hist = days[dk] {
            let cat = hist.catalog
            var rates = hist.quote.rates.filter { $0.value.isFinite && $0.value > 0 }
            if hist.quote.rate > 0 { rates["CNY"] = hist.quote.rate }
            rates["USD"] = 1
            let usd = cat.price(usage, model: model, tier: tier)
            var spread:Double?
            if usd != nil, let p=cat.lookupPrices(model:model,tier:tier) {
                let base=p.count==10 && usage.input>272_000 ? 5 : 0
                if p.count>base+2 && p[base+2]>=0 {spread=max(0,p[base]-p[base+2])}
            }
            let fx = hist.quote.rate > 0 ? hist.quote.rate : fallbackFX
            return SavedQuoteInfo(
                usd: usd,
                rateVersion: cat.overrides.customTables[Catalog.tier(tier)]?[model] != nil ? "当日手动价":cat.versionLabel,
                fxRate: fx,
                fxStamp: hist.quote.stamp,
                fxSource: hist.quote.source.isEmpty ? "历史备用" : hist.quote.source,
                isFallback: false,
                fxRates: rates,
                uncachedUSD: cat.uncachedEquivalentPrice(usage, model: model, tier: tier),
                labels: Dictionary(uniqueKeysWithValues:rates.keys.map{($0,hist.quote.label($0))}), cacheSpread:spread
            )
        }
        // Fallback to current pricing when no historical snapshot existed at record time
        let usd = currentCatalog.price(usage, model: model, tier: tier)
        let fx = currentQuote.rate > 0 ? currentQuote.rate : fallbackFX
        return SavedQuoteInfo(
            usd: usd,
            rateVersion: currentCatalog.versionLabel,
            fxRate: fx,
            fxStamp: currentQuote.stamp,
            fxSource: currentQuote.source.isEmpty ? "当前备用" : currentQuote.source,
            isFallback: true
        )
    }
}

struct Market: Codable, Equatable {
    var catalog = Catalog.builtIn, quote = Quote()
    var quarantine:String?
    var pending:Catalog?
    var previous:Catalog?
    var pricingError = false, fxError = false, loading = false
}

struct PriceChange: Codable {
    let at: Double
    let model: String
    let tier: String
    let before: [Double]?
    let after: [Double]?
}

final class Feed {
    private(set) var changes = [PriceChange]()
    private var priorCatalog = Catalog.builtIn
    private func trackChanges() {
        let next = market.catalog
        defer { priorCatalog = next }
        var changesNow = [PriceChange]()
        let tiers = Set(priorCatalog.tables.keys).union(next.tables.keys)
            .union(priorCatalog.overrides.customTables.keys).union(next.overrides.customTables.keys)
        let stamp = Date().timeIntervalSince1970
        for tier in tiers.sorted() {
            func names(_ catalog: Catalog) -> Set<String> {
                Set((catalog.tables[tier] ?? [:]).keys)
                    .union((catalog.overrides.customTables[tier] ?? [:]).keys).union(catalog.overrides.aliases.keys)
            }
            for name in names(priorCatalog).union(names(next)).sorted() {
                let old = priorCatalog.lookupPrices(model: name, tier: tier)
                let new = next.lookupPrices(model: name, tier: tier)
                if old != new {
                    changesNow.append(PriceChange(at:stamp, model:name, tier:tier, before:old, after:new))
                }
            }
        }
        guard !changesNow.isEmpty else { return }
        changes = Array((changesNow + changes).prefix(250))
        defaults.set(try? JSONEncoder().encode(changes), forKey: "priceChanges220")
    }
    private let defaults: UserDefaults
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 12; c.timeoutIntervalForResource = 18
        c.urlCache = nil; c.httpCookieStorage = nil; c.urlCredentialStorage = nil
        return URLSession(configuration: c)
    }()
    private(set) var market = Market()
    let history: PricingHistoryStore
    var changed: ((Market) -> Void)?
    private var nextFX = 0.0, nextTable = 0.0, lastManual = 0.0
    private let overridesKey = "tokenpulse_pricing_overrides_v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.history = PricingHistoryStore(defaults: defaults)
        if let d = defaults.data(forKey: "publicMarket2"), let m = try? JSONDecoder().decode(Market.self, from: d) {
            market = m; market.loading = false
        }
        if let od = defaults.data(forKey: overridesKey), let ov = try? JSONDecoder().decode(PricingOverrides.self, from: od) {
            market.catalog.overrides = ov
        }
        priorCatalog = market.catalog
        if let raw = defaults.data(forKey: "priceChanges220"),
           let saved = try? JSONDecoder().decode([PriceChange].self, from: raw) { changes = saved }
    }

    static func validLabel(_ value: String) -> Bool {
        !value.isEmpty && value == EventID.label(value)
    }
    static func validQuote(_ values: [Double]) -> Bool {
        [3,5,10].contains(values.count) && values.allSatisfy { (0...1e6).contains($0) }
    }

    func setCustomPrice(model: String, tier: String, values: [Double]) {
        guard Self.validLabel(model), !tier.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, Self.validLabel(tier), Self.validLabel(Catalog.tier(tier)), Self.validQuote(values) else { return }
        let tKey = Catalog.tier(tier)
        market.catalog.overrides.customTables[tKey, default: [:]][model] = values
        saveOverrides()
    }

    func removeCustomPrice(model: String, tier: String) {
        let tKey = Catalog.tier(tier)
        market.catalog.overrides.customTables[tKey]?.removeValue(forKey: model)
        if market.catalog.overrides.customTables[tKey]?.isEmpty == true {
            market.catalog.overrides.customTables.removeValue(forKey: tKey)
        }
        saveOverrides()
    }

    func setAlias(from alias: String, to target: String) {
        let a = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty else { return }
        if t.isEmpty { market.catalog.overrides.aliases.removeValue(forKey: a) }
        else {
            guard Self.validLabel(a), Self.validLabel(t) else { return }
            market.catalog.overrides.aliases[a] = t
        }
        saveOverrides()
    }

    func clearOverrides() {
        market.catalog.overrides = PricingOverrides()
        saveOverrides()
    }

    private func saveOverrides() {
        trackChanges()
        if let od = try? JSONEncoder().encode(market.catalog.overrides) {
            defaults.set(od, forKey: overridesKey)
        }
        if let d = try? JSONEncoder().encode(market) {
            defaults.set(d, forKey: "publicMarket2")
        }
        changed?(market)
    }

    private func get(_ url: String) async -> Data? {
        guard let u = URL(string: url),
              let (data, r) = try? await session.data(from: u),
              (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    private func currency() async -> Quote? {
        if let data = await get("https://api.fxratesapi.com/latest?base=USD&currencies=CNY,EUR,JPY,GBP,HKD"),
           let v = Quote.parse(data) { return v }
        if let data = await get("https://api.fxratesapi.com/latest?base=USD&currencies=CNY"),
           let v = Quote.parse(data) { return v }
        if let data = await get("https://api.frankfurter.dev/v2/rate/USD/CNY?providers=ECB") {
            return Quote.parse(data, daily: true)
        }
        return nil
    }

    private func pricing() async -> Catalog? {
        guard let data = await get("https://developers.openai.com/api/docs/pricing.md") else { return nil }
        return Catalog.parse(data)
    }

    static func assess(old:Catalog,new:Catalog)->String? {
        var errors=[String]()
        for (tier,models) in old.tables where !models.isEmpty {
            guard let next=new.tables[tier], !next.isEmpty else {errors.append(tier+" 整档缺失");continue}
            for (name,p) in models {
                guard let q=next[name] else {errors.append(name+" "+tier+" 缺失");continue}
                var bad=p.count != q.count
                for (a,b) in zip(p,q) {
                    if a>=0 && b<0 {bad=true}
                    if a>0 && (b>3.0*a || b<a/3.0) {bad=true}
                }
                if bad {
                    errors.append(name+" "+tier+" 字段或单价异常")
                }
            }
        }
        for (_,models) in new.tables {
            for (model,prices) in models where ![3,5,10].contains(prices.count) || prices.prefix(2).contains(where:{$0<=0}) || prices.contains(where:{!$0.isFinite || $0>10000 || $0 < -1}) {errors.append(model+" 单价无效")}
        }
        return errors.isEmpty ? nil:errors.sorted().prefix(6).joined(separator:" · ")
    }
    func receive(_ incoming:Catalog?) {
        guard let incoming else {
            market.pricingError=true;market.quarantine="连接失败或表格格式无法识别，沿用上次有效价";return
        }
        if let problem=Self.assess(old:market.catalog,new:incoming) {
            market.pricingError=true;market.quarantine=problem;market.pending=incoming;return
        }
        adopt(incoming)
    }
    private func adopt(_ incoming:Catalog) {
        var next=incoming;next.overrides=market.catalog.overrides
        if next.tables != market.catalog.tables {market.previous=market.catalog}
        market.catalog=next;market.pricingError=false;market.pending=nil;market.quarantine=nil
        trackChanges()
    }
    func confirm(_ candidate:Catalog) {
        guard candidate==market.pending || candidate==market.previous else{return}
        adopt(candidate);nextTable=Date().timeIntervalSince1970+3600;saveOverrides()
    }
    func restoreOverrides(_ overrides:PricingOverrides){market.catalog.overrides=overrides;saveOverrides()}

    func refresh(force: Bool = false) {
        let now = Date().timeIntervalSince1970
        guard !market.loading, now - lastManual >= 10 else { return }
        let fx = force || now >= nextFX, table = force || now >= nextTable
        guard fx || table else { return }
        if force { lastManual = now }
        market.loading = true; changed?(market)
        Task { @MainActor in
            async let q: Quote? = fx ? self.currency() : nil
            async let p: Catalog? = table ? self.pricing() : nil
            let (quote, prices) = await (q, p)
            if fx {
                market.fxError = quote == nil
                if let v = quote {
                    market.quote.merge(v,now:now)
                    market.fxError = market.quote.stamp > v.stamp
                }
                nextFX = now + (market.fxError ? 180 : 600)
            }
            if table {
                receive(prices)
                nextTable = now + (market.pricingError ? 600 : 3600)
            }
            market.loading = false
            history.record(catalog: market.catalog, quote: market.quote, now: now)
            if let d = try? JSONEncoder().encode(market) { defaults.set(d, forKey: "publicMarket2") }
            changed?(market)
        }
    }
}
