import Cocoa
import WebKit

struct ScanStatus: Encodable, Equatable {
    let scanTime: Double
    let addedRecords, skippedFiles, readableFiles, errors: Int
    init(_ snapshot: Snapshot) {
        scanTime = max(0,snapshot.lastScanAt.timeIntervalSince1970)
        addedRecords = snapshot.addedRecords; skippedFiles = snapshot.skippedFiles
        readableFiles = snapshot.readableFiles; errors = snapshot.errors
    }
}

struct QuotaMetaPayload: Encodable {
    let scan: ScanStatus?
    let reviews: [RapidReview]?
    let quota: QuotaState?
    let now: Double
    let etaByKey: [String: Double]
}

struct DisplaySettings: Encodable {
    let sources:[SourceRow]
    let scanTime:Double, addedRecords:Int, skippedFiles:Int
    let sharing:Bool, codexOn:Bool, rapidEnabled:Bool
    let sourceMessage:String
    let conflicts:Int, conflictTokens:Int
    let showNames: Bool
    let localNames: LocalNames
    let budget: BudgetStatus
    let fx: Double
    let currency: String
    let currencySymbol: String
    let currencyRate: Double
    let yuan: Bool
    let manual: Bool
    let theme: String
    let numberStyle: String
    let reduceMotion: Bool
    let cacheConfig: CacheAnomalyConfig
    let budgetConfig: BudgetConfig
}

struct FullPayload: Encodable {
    let generation: Int
    let entries: [Entry]
    let turns: [TurnTrace]
    let priceChanges: [PriceChange]
    let compactions: [CompactionEvent]
    let anomalies: [CacheAnomalyEvent]
    let baseGeneration: Int?
    let start, remove: Int
    let diagnostics: DiagnosticsReport
    let reviews: [RapidReview]?
    let quota: QuotaState?
    let etaByKey: [String: Double]
    let market: Market
    let errors: Int
    let pricingMode: String
    let now: Double
    let deviceKey: String
    let importedCount: Int
    let isAggregateStream: Bool
    let streamMode: String
}

final class Insights: NSObject, WKScriptMessageHandler, WKNavigationDelegate, NSWindowDelegate {
    private let model: Model
    private let ledger: Ledger
    private let feed: Feed
    private let syncManager: SyncManager
    private let alertEngine: QuotaAlertEngine
    private var window: NSWindow!
    private var web: WKWebView!
    private var loaded = false, generation = 0
    private var exportSnapshot: ExportSnapshot?
    private var appliedCacheConfig: CacheAnomalyConfig?
    private var lastScan: ScanStatus?
    private var lastQuotaRevision = -1
    private var lastSentEntryRevision = -1
    private var pendingTab: Int? = nil
    private var pendingQuotaWindow: String? = nil
    private(set) var sentBytes = 0
    var onReady: (() -> Void)?

    init(model: Model, ledger: Ledger, feed: Feed, syncManager: SyncManager, alertEngine: QuotaAlertEngine) {
        self.model = model
        self.ledger = ledger
        self.feed = feed
        self.syncManager = syncManager
        self.alertEngine = alertEngine
        super.init()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(self, name: "pulse")
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 880)
        let size = NSSize(width: min(1240, visible.width - 45), height: min(900, visible.height - 55))
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.appearance = model.theme.nsAppearance
        window.title = "TokenPulse  ·  用量与额度分析"
        window.minSize = NSSize(width: 920, height: 580)
        window.isReleasedWhenClosed = false
        window.center(); window.delegate = self
        web = WKWebView(frame: NSRect(origin: .zero, size: size), configuration: config)
        web.underPageBackgroundColor = model.theme == .light ? NSColor(white: 0.96, alpha: 1) : NSColor(white: 0.055, alpha: 1)
        web.navigationDelegate = self
        window.contentView = web
        if let file = Bundle.main.url(forResource: "Dashboard", withExtension: "html"),
           let html = try? String(contentsOf: file, encoding: .utf8) {
            web.loadHTMLString(html, baseURL: nil)
        }
    }

    func open(tab: Int? = nil, quotaWindow: String? = nil) {
        pendingTab = tab
        pendingQuotaWindow = quotaWindow
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if loaded {
            applyPendingNav()
            sync(forceFull: true)
        }
    }

    func applyTheme(_ theme: AppTheme) {
        window.appearance = theme.nsAppearance
        web.underPageBackgroundColor = theme == .light ? NSColor(white: 0.96, alpha: 1) : NSColor(white: 0.055, alpha: 1)
        sync(forceFull: false)
    }

    func captureSnapshot(to url: URL, completion: @escaping () -> Void) {
        let cfg = WKSnapshotConfiguration()
        web.takeSnapshot(with: cfg) { image, _ in
            if let image, let tiff = image.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: url)
            }
            completion()
        }
    }

    func windowWillClose(_ notification: Notification) {
        generation += 1
        web.configuration.userContentController.removeScriptMessageHandler(forName: "pulse")
        model.didClose?()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        applyPendingNav()
        sync(forceFull: true)
    }

    private func applyPendingNav() {
        if let tab = pendingTab {
            let winArg = pendingQuotaWindow ?? ""
            pendingTab = nil; pendingQuotaWindow = nil
            web.callAsyncJavaScript("if(window.navigateTo)window.navigateTo(tab, win);return true",
                                    arguments: ["tab": tab, "win": winArg], in: nil, in: .page, completionHandler: nil)
        }
    }

    // Strict whitelisted message handler
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame else { return }
        if let cmd = message.body as? String {
            switch cmd {
            case "reloadAll": exportSnapshot = nil; lastQuotaRevision = -1; sync()
            case "usd": model.currency = .USD
            case "cny": model.currency = .CNY
            case "refresh": model.reload?()
            case "monitor": model.showMonitor?()
            case "clearOverrides": model.onClearOverrides?()
            case "clearQuotaHistory": model.onClearQuotaHistory?()
            case "testNotification": model.onTestNotification?()
            case "exportBundle": model.onExportBundle?()
            case "importBundle": model.onImportBundle?()
            case "clearSync": model.onClearSync?()
            case "exportDiagnostics": model.onExportDiagnostics?()
            default: break
            }
            return
        }
        guard let dict = message.body as? [String: Any], let action = dict["action"] as? String else { return }
        switch action {
        case "manage":
            if let cmd=dict["cmd"] as? String {model.manage?(cmd,dict["key"] as? String ?? "")}
        case "setCurrency":
            if let raw = dict["value"] as? String, let c = CurrencyCode(rawValue: raw) { model.currency = c }
        case "setPricingMode":
            if let raw = dict["value"] as? String, let pm = PricingMode(rawValue: raw) { model.pricingMode = pm }
        case "setTheme":
            if let raw = dict["value"] as? String, let t = AppTheme(rawValue: raw) { model.theme = t }
        case "selectPool":
            if let key = dict["poolKey"] as? String { model.onSelectPool?(key) }
        case "setCustomPrice":
            if let mName = dict["model"] as? String, !mName.isEmpty,
               let tier = dict["tier"] as? String, Feed.validLabel(tier),
               let inp = numberValue(dict["input"]), let out = numberValue(dict["output"]),
               let rd = numberValue(dict["cached"]),
               inp >= 0, out >= 0, rd >= 0 {
                let w30 = numberValue(dict["write30"]) ?? (inp * 1.25)
                let w12 = numberValue(dict["write12"]) ?? (inp * 2.5)
                model.onSetCustomPrice?(mName, tier, [inp, out, rd, w30, w12])
            }
        case "setAlias":
            if let from = dict["from"] as? String, let to = dict["to"] as? String {
                model.onSetAlias?(from, to)
            }
        case "setBudget":
            guard let daily=numberValue(dict["daily"]), let monthly=numberValue(dict["monthly"]) else {return}
            var config = model.budgetConfig
            config.dailyBudgetUsd = daily; config.monthlyBudgetUsd = monthly
            guard config.validAmounts else {return}
            model.budgetConfig = config
        case "projectBudget":
            guard let key = dict["key"] as? String, let amount = numberValue(dict["usd"]),
                  amount.isFinite, amount >= 0, amount <= 1e9 else { return }
            var config = model.budgetConfig
            var limits = config.projectLimits ?? [:]
            guard limits[key] != nil || model.snap.entries.contains(where: { $0.pk == key }) else { return }
            if amount == 0 { limits.removeValue(forKey: key) } else { limits[key] = amount }
            config.projectLimits = limits
            model.budgetConfig = config
        case "setCacheConfig":
            var cfg = model.cacheConfig
            if let w = numberValue(dict["windowMinutes"]), w >= 1, w <= 120 { cfg.windowSeconds = w * 60 }
            if let h = numberValue(dict["highPct"]), h >= 10, h <= 100 { cfg.highHitThreshold = h / 100.0 }
            if let l = numberValue(dict["lowPct"]), l >= 0, l <= 95 { cfg.lowHitThreshold = l / 100.0 }
            if let mi = numberValue(dict["minInput"]), mi >= 0 { cfg.minInputTokens = Int(mi) }
            model.cacheConfig = cfg
        case "exportData":
            handleExport(dict)
        default: break
        }
    }

    private func handleExport(_ message: [String: Any]) {
        let titles = Dictionary(uniqueKeysWithValues: SanitizedExporter.allColumns.map { ($0.key, $0.title) })
        guard let raw = message["format"] as? String, let format = ExportFormat(rawValue: raw),
              let columns = message["columns"] as? [String], !columns.isEmpty,
              columns.allSatisfy({ titles[$0] != nil }), Set(columns).count == columns.count,
              let id = message["generation"] as? Int, let indices = message["indices"] as? [Int],
              let filtered = exportSnapshot?.selection(generation: id, indices: indices),
              message["currency"] as? String == model.currency.rawValue,
              numberValue(message["rate"]) == model.activeRate else {
            let alert = NSAlert()
            alert.messageText = "无法导出当前明细"
            alert.informativeText = "请确认筛选结果和导出列均非空。若页面刚刷新，请核对后重新导出。"
            alert.beginSheetModal(for: window)
            return
        }
        let fx = model.activeRate, code = model.currency.rawValue
        let fxLabel = model.manual && code=="CNY" ? "手动" : model.market.quote.label(code)
        let dates = filtered.map(\.t)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let first = formatter.string(from: Date(timeIntervalSince1970: dates.min()!))
        let last = formatter.string(from: Date(timeIntervalSince1970: dates.max()!))
        let panel = NSSavePanel()
        panel.message = "全部匹配页共 \(filtered.count) 条 · \(code)\n\(first) 至 \(last)\n" +
            columns.compactMap { titles[$0] }.joined(separator: "、")
        panel.nameFieldStringValue = "tokenpulse-export." + (format == .markdown ? "md" : format.rawValue)
        if panel.runModal() == .OK, let url = panel.url {
            let hideNames = !model.showNames
            DispatchQueue.global(qos: .userInitiated).async {
                let text = SanitizedExporter.export(entries: filtered, columns: columns, format: format,
                                                    fx: fx, currencyCode: code,currentFX:fxLabel,hideNames:hideNames)
                do { try Data(text.utf8).write(to: url, options: .atomic) }
                catch { DispatchQueue.main.async { NSApp.presentError(error) } }
            }
        }
    }

    private var scan: ScanStatus {
        let current = ScanStatus(model.snap)
        if let latest = model.scanStatus, latest.scanTime > current.scanTime { return latest }
        return current
    }
    private func settingsJSON() -> String? {
        if syncManager.state.batches.values.contains(where: {$0.kind=="设备 v2"}) {
            syncManager.updateLocal(model.snap.entries,revision:model.snap.revision)
        }
        let settings = DisplaySettings(
            sources:syncManager.rows,scanTime:scan.scanTime,addedRecords:scan.addedRecords,skippedFiles:scan.skippedFiles,sharing:!syncManager.sharedDirectory.isEmpty,codexOn:model.sourceConfig.codexEnabled,
            rapidEnabled:model.alertConfig.rapid==true && model.alertConfig.enabled && model.alertConfig.notify5h,
            sourceMessage:[model.sourceMessage,syncManager.issue].filter{!$0.isEmpty}.joined(separator:" · "),
            conflicts:syncManager.result.conflicts.count,conflictTokens:syncManager.result.conflicts.reduce(0){$0+$1.inputTokens+$1.outputTokens},
            showNames: model.showNames, localNames: model.displayNames,
            budget: BudgetStatus.compute(snap: model.snap, config: model.budgetConfig,
                                         now: Date(timeIntervalSince1970: model.now)),
            fx: model.fx, currency: model.currency.rawValue, currencySymbol: model.currency.symbol,
            currencyRate: model.activeRate, yuan: model.yuan, manual: model.manual,
            theme: model.theme.rawValue, numberStyle: model.numberStyle.rawValue,
            reduceMotion: model.reduceMotion, cacheConfig: model.cacheConfig, budgetConfig: model.budgetConfig)
        guard let raw = try? JSONEncoder().encode(settings) else { return nil }
        return String(data: raw, encoding: .utf8)
    }

    func syncSettings() {
        guard loaded, window.isVisible, let settings = settingsJSON() else { return }
        web.callAsyncJavaScript("window.receiveSettings(JSON.parse(settings));return true",
                                arguments: ["settings": settings], in: nil, in: .page, completionHandler: nil)
        // Recompute only the cache analysis when its rules change.
        let config = model.cacheConfig
        guard config != appliedCacheConfig, let snapshot = exportSnapshot else { return }
        appliedCacheConfig = config
        let catalog = model.market.catalog
        DispatchQueue.global(qos: .userInitiated).async {
            let result = CacheAnalyzer.analyze(entries: snapshot.entries, config: config, catalog: catalog)
            guard let raw = try? JSONEncoder().encode(result), let json = String(data: raw, encoding: .utf8) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.exportSnapshot?.generation == snapshot.generation,
                      self.model.cacheConfig == config else { return }
                self.web.callAsyncJavaScript("window.receiveSettings({anomalies:JSON.parse(items)});return true",
                                            arguments: ["items": json], in: nil, in: .page, completionHandler: nil)
            }
        }
    }

    /// Lightweight tick update (P1-13): avoids re-serializing 100k entries on every 1-second countdown!
    func syncQuotaTick(now: Double) {
        guard loaded, window.isVisible else { return }
        var etas = [String: Double]()
        for pool in model.snap.quota.pools.values {
            for w in pool.windows.values {
                if let e = model.estimateExhaustion?(pool.poolKey, w.kindKey, now) {
                    etas["\(pool.poolKey)|\(w.kindKey)"] = e
                }
            }
        }
        let revision = model.snap.quota.revision
        let status = scan
        let meta = QuotaMetaPayload(scan:lastScan == status ? nil : status, reviews: lastQuotaRevision == revision ? nil : RapidReview.replay(model.snap.quota.history,now:now),quota: lastQuotaRevision == revision ? nil : model.snap.quota, now: now, etaByKey: etas)
        lastScan = status; lastQuotaRevision = revision
        guard let raw = try? JSONEncoder().encode(meta), let json = String(data: raw, encoding: .utf8) else { return }
        web.callAsyncJavaScript("if(window.receiveTick)window.receiveTick(JSON.parse(payload));return true",
                                arguments: ["payload": json], in: nil, in: .page, completionHandler: nil)
    }

    func sync(forceFull: Bool = true) {
        guard loaded, window.isVisible else { return }
        if !forceFull && lastSentEntryRevision == model.snap.revision {
            syncQuotaTick(now: model.now)
            return
        }
        generation += 1; let id = generation
        let snap = model.snap
        let now = model.now
        let market = model.market
        let priceChanges = feed.changes
        let pricingMode = model.pricingMode
        let cacheConfig = model.cacheConfig
        let rate = model.rate
        let alertCfg = alertEngine.config
        let alertDenied = alertEngine.isPermissionDenied
        let devKey = syncManager.deviceKey
        let impCount = syncManager.importedEvents.count
        var etas = [String: Double]()
        for pool in snap.quota.pools.values {
            for w in pool.windows.values {
                if let e = model.estimateExhaustion?(pool.poolKey, w.kindKey, now) {
                    etas["\(pool.poolKey)|\(w.kindKey)"] = e
                }
            }
        }
        lastSentEntryRevision = snap.revision
        let base = exportSnapshot
        let sendQuota = base == nil || lastQuotaRevision != snap.quota.revision

        DispatchQueue.global(qos: .utility).async {
            let anomalies = CacheAnalyzer.analyze(entries: snap.entries, config: cacheConfig, catalog: market.catalog)
            // A contiguous edit also covers prepends, deletions and re-priced rows.
            let old = base?.entries ?? [], rows = snap.entries
            var head = 0, tail = 0
            let n = min(old.count, rows.count)
            while head < n && old[head] == rows[head] { head += 1 }
            while tail < n - head && old[old.count-1-tail] == rows[rows.count-1-tail] { tail += 1 }
            let diag = DiagnosticsReport.build(snap: snap, market: market, rate: rate, alertConfig: alertCfg, alertDenied: alertDenied, now: now)

            let payload = FullPayload(
                generation: id,
                entries: Array(rows[head..<(rows.count-tail)]),
                turns: snap.turns,
                priceChanges: priceChanges,
                compactions: snap.compactions,
                anomalies: anomalies,
                baseGeneration: base?.generation, start: head, remove: old.count-head-tail,
                diagnostics: diag,
                reviews: sendQuota ? RapidReview.replay(snap.quota.history,now:now) : nil,
                quota: sendQuota ? snap.quota : nil,
                etaByKey: etas,
                market: market,
                errors: snap.errors,
                pricingMode: pricingMode.rawValue,
                now: now,
                deviceKey: devKey,
                importedCount: impCount,
                isAggregateStream: rate.isAggregate,
                streamMode: rate.mode
            )
            guard let raw = try? JSONEncoder().encode(payload), let json = String(data: raw, encoding: .utf8) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == id, let settings = self.settingsJSON() else { return }
                self.sentBytes += raw.count + settings.utf8.count
                self.lastQuotaRevision = snap.quota.revision
                self.exportSnapshot = ExportSnapshot(generation: id, entries: snap.entries)
                self.appliedCacheConfig = cacheConfig
                self.web.callAsyncJavaScript("window.receive(Object.assign(JSON.parse(payload), JSON.parse(settings)));return true", arguments: ["payload": json, "settings": settings], in: nil, in: .page) { result in
                    if case .failure(let e) = result { self.exportSnapshot = nil; self.lastSentEntryRevision = -1; NSLog("Dashboard error %@", e.localizedDescription) }
                    else if self.generation == id {
                        if self.appliedCacheConfig != self.model.cacheConfig { self.syncSettings() }
                        self.onReady?()
                    }
                }
            }
        }
    }
}
