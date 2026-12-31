import Cocoa
import SwiftUI
import ServiceManagement
import WebKit

// MARK: - Display Preferences (P0-02 & P2)

enum AppTheme: String, CaseIterable, Codable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    var label: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

enum NumberStyle: String, CaseIterable, Codable {
    case western = "KMB"
    case chinese = "万亿"

    var label: String { self == .western ? "K / M / B" : "万 / 亿" }
}

func short(_ n: Int, style: NumberStyle = .western) -> String {
    if style == .chinese {
        for (v, s) in [(100_000_000, "亿"), (10_000, "万")] where n >= v {
            return String(format: n >= 100 * v ? "%.0f%@" : (n >= 10 * v ? "%.1f%@" : "%.2f%@"), Double(n) / Double(v), s)
        }
        return String(n)
    }
    for (v, s) in [(1_000_000_000, "B"), (1_000_000, "M"), (1_000, "K")] where n >= v {
        return String(format: n >= 100 * v ? "%.0f%@" : (n >= 10 * v ? "%.1f%@" : "%.2f%@"), Double(n) / Double(v), s)
    }
    return String(n)
}

func cash(_ u: Usage, _ currency: CurrencyCode, _ rate: Double) -> String {
    if u.missing > 0 && u.total == u.missing { return "—" }
    let a = u.amount(currency, fallback: rate)
    let digits = currency == .JPY ? "%.0f" : "%.2f"
    let smallThreshold = currency == .JPY ? 1.0 : 0.01
    let smallText = currency == .JPY ? "<1" : "<0.01"
    return currency.symbol + (a > 0 && a < smallThreshold ? smallText : String(format: digits, a)) + (u.missing > 0 ? "*" : "")
}

func cashUsd(_ usd: Double, _ currency: CurrencyCode, _ rate: Double) -> String {
    let a = usd * rate
    let digits = currency == .JPY ? "%.0f" : "%.2f"
    let smallThreshold = currency == .JPY ? 1.0 : 0.01
    let smallText = currency == .JPY ? "<1" : "<0.01"
    return currency.symbol + (a > 0 && a < smallThreshold ? smallText : String(format: digits, a))
}

let names = ["今日", "最近会话", "本月"]

// MARK: - App ViewModel

final class Model: ObservableObject {
    let defaults: UserDefaults

    @Published var localNames = LocalNames()
    @Published var showNames: Bool {
        didSet {
            defaults.set(!showNames, forKey:"hideLocalNames")
            if !showNames { localNames = LocalNames() }
            refreshNames?()
            changed?()
        }
    }
    @Published var aliases: [String:String] {
        didSet { defaults.set(aliases, forKey:"accountAliases"); changed?() }
    }
    var refreshNames: (() -> Void)?
    func accountLabel(_ pool:QuotaPoolSnapshot) -> String {
        guard showNames, pool.accountConfirmed else { return pool.accountLabel }
        return aliases[pool.poolKey] ?? localNames.accounts[pool.poolKey] ?? pool.accountLabel
    }
    func monitorTitle(_ t: TurnTrace) -> String {
        guard showNames else { return t.sid }
        return localNames.threads[t.sid] ?? (t.project.isEmpty ? t.sid : t.project)
    }
    func monitorProject(_ t: TurnTrace) -> String {
        guard showNames else { return t.projectKey }
        return localNames.projects[t.projectKey] ?? t.project
    }
    var displayNames: LocalNames {
        guard showNames else { return LocalNames() }
        var labels = localNames
        for pool in snap.quota.orderedPools where pool.accountConfirmed {
            labels.accounts[pool.poolKey] = accountLabel(pool)
        }
        return labels
    }
    var scanStatus: ScanStatus?
    private var capacityCache=[String:(window:QuotaWindowSnapshot,currency:CurrencyCode,rate:Double,saved:Bool,value:QuotaCapacity)]()
    @Published var snap = Snapshot() {didSet {capacityCache.removeAll()}}
    func capacity(_ w:QuotaWindowSnapshot, pool:String) -> QuotaCapacity {
        let key=pool+"|"+w.kindKey
        let saved=pricingMode == .saved
        if let hit=capacityCache[key],hit.saved==saved,hit.window==w,hit.currency==currency,hit.rate==activeRate,
           w.status(at:now) != .waitingReset,w.sampledAt<=now,hit.value.reason != "等待本轮采样" {
            return hit.value
        }
        let value=QuotaCapacity.estimate(w,pool:pool,entries:snap.entries,now:now,currency:currency,rate:activeRate,saved:saved)
        capacityCache[key]=(w,currency,activeRate,saved,value)
        return value
    }

    func capacityLine(_ w:QuotaWindowSnapshot, pool:String) -> (text:String,help:String) {
        let q=capacity(w,pool:pool)
        guard let n=q.totalTokens else {
            let reason=q.reason ?? "数据不足"
            return (reason,"满额估算 · "+reason)
        }
        let units:[(Int,String)] = numberStyle == .chinese
            ? [(100_000_000,"亿"),(10_000,"万")] : [(1_000_000_000,"B"),(1_000_000,"M"),(1_000,"K")]
        let amount=q.totalAmount.map {cashUsd($0,currency,1)} ?? "金额待补价"
        var text=String(n)
        if let (base,suffix)=units.first(where:{n >= $0.0}) {
            let rounded=(Double(n)/Double(base)*100).rounded()/100
            text=rounded.formatted(.number.precision(.fractionLength(0...2)))+suffix
        }
        let price=q.totalAmount == nil ? "已定价 \(q.priced) / \(q.count) 条，暂不推算金额" :
            "API 等价费用 \(cashUsd(q.amount,currency,1)) ÷ \(formatPercent(w.usedPercent)) ≈ \(amount)"
        let help="按本轮消耗推算 100% 额度\n\(q.tokens.formatted()) Token ÷ \(formatPercent(w.usedPercent)) ≈ \(n.formatted()) Token\n\(price)\n仅按本机同池全部模型估算，不代表官方限额或实际扣款。"
        let note=q.fallbackNote
        return ("\(text) Token · \(amount)" + (note.isEmpty ? "" : " · 回退"),
                help + (note.isEmpty ? "" : "\n部分记录回退至" + note))
    }
    @Published var rate = Rate()
    @Published var ready = false
    @Published var now = Date().timeIntervalSince1970
    @Published var history = [Double](repeating: 0, count: 48)
    @Published var market = Market()

    @Published var range: Int { didSet { defaults.set(range, forKey: "range"); changed?() } }
    @Published var yuan: Bool {
        didSet {
            defaults.set(yuan, forKey: "yuan")
            if yuan && currency == .USD { currency = .CNY }
            else if !yuan && currency == .CNY { currency = .USD }
            changed?()
        }
    }
    @Published var currency: CurrencyCode {
        didSet {
            defaults.set(currency.rawValue, forKey: "currencyCode")
            let isYuan = (currency == .CNY)
            if yuan != isYuan { yuan = isYuan }
            changed?()
        }
    }
    @Published var manual: Bool { didSet { defaults.set(manual, forKey: "manualExchange"); changed?() } }
    @Published var fallback: Double { didSet { defaults.set(fallback, forKey: "fx"); changed?() } }

    // P0-02 Menu bar & Quota preferences
    @Published var alertConfig: QuotaAlertConfig {
        didSet {
            if let d = try? JSONEncoder().encode(alertConfig) { defaults.set(d, forKey: "tokenpulse_quota_alert_cfg_v1") }
            onAlertConfigChanged?(alertConfig)
        }
    }
    @Published var panelAlerts: [QuotaAlert] = []
    @Published var notificationsDenied = false

    // P1-10 & P1-07
    @Published var pricingMode: PricingMode { didSet { defaults.set(pricingMode.rawValue, forKey: "pricingMode"); onPricingModeChanged?(pricingMode) } }
    @Published var cacheConfig: CacheAnomalyConfig {
        didSet {
            if let d = try? JSONEncoder().encode(cacheConfig) { defaults.set(d, forKey: "cacheAnomalyConfig") }
            changed?()
        }
    }

    // P2 Display, Budget, Data Sources & Accessibility
    @Published var theme: AppTheme { didSet { defaults.set(theme.rawValue, forKey: "appTheme"); onThemeChanged?(theme); changed?() } }
    @Published var numberStyle: NumberStyle { didSet { defaults.set(numberStyle.rawValue, forKey: "numberStyle"); changed?() } }
    @Published var compactPopover: Bool { didSet { defaults.set(compactPopover, forKey: "compactPopover") } }
    @Published var pinnedPopover: Bool = false { didSet { onPinChanged?(pinnedPopover) } }
    @Published var reduceMotion: Bool { didSet { defaults.set(reduceMotion, forKey: "reduceMotion"); changed?() } }
    @Published var budgetConfig: BudgetConfig {
        didSet {
            if let d = try? JSONEncoder().encode(budgetConfig) { defaults.set(d, forKey: "budgetConfig") }
            changed?()
        }
    }
    @Published var sourceConfig: DataSourceConfig {
        didSet {
            if let d = try? JSONEncoder().encode(sourceConfig) { defaults.set(d, forKey: "sourceConfig") }
            onSourceConfigChanged?(sourceConfig)
        }
    }

    // Callbacks wired by AppDelegate
    var showMonitor: (() -> Void)?
    var show: ((Int?, String?) -> Void)?
    var reload: (() -> Void)?
    var didClose: (() -> Void)?
    var changed: (() -> Void)?
    var onAlertConfigChanged: ((QuotaAlertConfig) -> Void)?
    var onEnableAlerts: ((Bool) -> Void)?
    var onTestNotification: (() -> Void)?
    var onDismissAlerts: (() -> Void)?
    var onSelectPool: ((String) -> Void)?
    var onClearQuotaHistory: (() -> Void)?
    var onPricingModeChanged: ((PricingMode) -> Void)?
    var onSetCustomPrice: ((String, String, [Double]) -> Void)?
    var onSetAlias: ((String, String) -> Void)?
    var onClearOverrides: (() -> Void)?
    var onThemeChanged: ((AppTheme) -> Void)?
    var onPinChanged: ((Bool) -> Void)?
    var onSourceConfigChanged: ((DataSourceConfig) -> Void)?
    var manage:((String,String)->Void)?
    var sourceMessage=""
    var onExportBundle: (() -> Void)?
    var onImportBundle: (() -> Void)?
    var onClearSync: (() -> Void)?
    var onExportDiagnostics: (() -> Void)?
    var estimateExhaustion: ((String, String, Double) -> Double?)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.showNames = !defaults.bool(forKey:"hideLocalNames")
        self.aliases = defaults.dictionary(forKey:"accountAliases") as? [String:String] ?? [:]
        self.range = defaults.integer(forKey: "range")
        let savedYuan = defaults.bool(forKey: "yuan")
        self.yuan = savedYuan
        if let rawCur = defaults.string(forKey: "currencyCode"), let c = CurrencyCode(rawValue: rawCur) {
            self.currency = c
        } else {
            self.currency = savedYuan ? .CNY : .USD
        }
        self.manual = defaults.bool(forKey: "manualExchange")
        self.fallback = defaults.object(forKey: "fx") as? Double ?? 7.0
        if let d = defaults.data(forKey: "tokenpulse_quota_alert_cfg_v1"),
           let cfg = try? JSONDecoder().decode(QuotaAlertConfig.self, from: d) {
            self.alertConfig = cfg
        } else {
            self.alertConfig = QuotaAlertConfig()
        }
        self.pricingMode = PricingMode(rawValue: defaults.string(forKey: "pricingMode") ?? "") ?? .current
        if let d = defaults.data(forKey: "cacheAnomalyConfig"),
           let cfg = try? JSONDecoder().decode(CacheAnomalyConfig.self, from: d) {
            self.cacheConfig = cfg
        } else {
            self.cacheConfig = CacheAnomalyConfig()
        }
        self.theme = AppTheme(rawValue: defaults.string(forKey: "appTheme") ?? "") ?? .dark
        self.numberStyle = NumberStyle(rawValue: defaults.string(forKey: "numberStyle") ?? "") ?? .western
        self.compactPopover = defaults.bool(forKey: "compactPopover")
        self.reduceMotion = defaults.bool(forKey: "reduceMotion")
        if let d = defaults.data(forKey: "budgetConfig"),
           let cfg = try? JSONDecoder().decode(BudgetConfig.self, from: d) {
            self.budgetConfig = cfg
        } else {
            self.budgetConfig = BudgetConfig()
        }
        if let d = defaults.data(forKey: "sourceConfig"),
           let cfg = try? JSONDecoder().decode(DataSourceConfig.self, from: d) {
            self.sourceConfig = cfg
        } else {
            self.sourceConfig = DataSourceConfig()
        }
    }

    var fx: Double { !manual && market.quote.rate > 0 ? market.quote.rate : fallback }
    var activeRate: Double { market.quote.rate(for: currency, manualCNY: manual, fallbackCNY: fallback) }
    var secondaryCurrency: CurrencyCode { currency == .USD ? .CNY : .USD }
    var secondaryRate: Double { market.quote.rate(for: secondaryCurrency, manualCNY: manual, fallbackCNY: fallback) }
    var usage: Usage { range == 1 ? snap.session : (range == 2 ? snap.month : snap.day) }

    var activePool: QuotaPoolSnapshot? { snap.quota.primaryPool }

    var modelName: String {
        let raw = snap.model
        let name = raw.replacingOccurrences(of: "gpt-", with: "GPT-")
            .replacingOccurrences(of: "-astra", with: " Astra")
            .replacingOccurrences(of: "-terra", with: " Terra")
            .replacingOccurrences(of: "-luna", with: " Luna")
            .replacingOccurrences(of: "-sol", with: " Sol")
        return name.isEmpty ? "暂无会话" : name + (["priority", "fast"].contains(snap.tier.lowercased()) ? "  ·  Fast" : "")
    }
}

// MARK: - SwiftUI Components

// Opaque backgrounds and non-vibrant text stay legible over light and dark desktop windows.
enum Ink {
    static func pair(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor:NSColor(name:nil) { appearance in
            let hex = appearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed:CGFloat(hex >> 16)/255, green:CGFloat((hex >> 8) & 255)/255,
                           blue:CGFloat(hex & 255)/255, alpha:1)
        })
    }
    static let surface = pair(0xFCFDFE, 0x161920)
    static let text = pair(0x121B2C, 0xF6F8FA)
    static let muted = pair(0x445267, 0xBCC6D5)
    static let teal = pair(0x006559, 0x54E2CE)
    static let amber = pair(0x8A4200, 0xFFC16E)
    static let red = pair(0xA12033, 0xFF8D97)
    static let blue = pair(0x174DBD, 0x8BB7FF)
}

struct Spark: View {
    var points: [Double]
    var body: some View {
        Canvas { ctx, size in
            let h = size.height - 2, top = max(10, points.max() ?? 0)
            var line = Path()
            for (i, v) in points.enumerated() {
                let p = CGPoint(x: Double(i) * size.width / Double(max(1, points.count - 1)), y: h - h * v / top)
                if i == 0 { line.move(to: p) } else { line.addLine(to: p) }
            }
            var area = line
            area.addLine(to: CGPoint(x: size.width, y: h)); area.addLine(to: CGPoint(x: 0, y: h)); area.closeSubpath()
            ctx.fill(area, with: .linearGradient(Gradient(colors: [Ink.teal.opacity(0.32), Ink.teal.opacity(0.02)]), startPoint: .zero, endPoint: CGPoint(x: 0, y: h)))
            ctx.stroke(line, with: .color(Ink.teal), style: StrokeStyle(lineWidth: 1.8, lineJoin: .round))
        }
    }
}

struct QuotaRing: View {
    var window: QuotaWindowSnapshot
    var now: Double
    var eta: Double?
    var compact: Bool
    var capacity:(text:String,help:String)?=nil
    var onTap: () -> Void

    var status: QuotaStatus { window.status(at: now) }
    var tint: Color {
        switch status {
        case .normal: return Ink.teal
        case .low: return Ink.amber
        case .critical, .exhausted, .restricted: return Ink.red
        case .waitingReset: return Ink.blue
        case .unknown: return Ink.muted
        }
    }
    var iconName: String {
        switch status {
        case .normal: return "checkmark.circle.fill"
        case .low: return "exclamationmark.triangle.fill"
        case .critical, .exhausted: return "xmark.octagon.fill"
        case .restricted: return "lock.fill"
        case .waitingReset: return "clock.arrow.circlepath"
        case .unknown: return "questionmark.circle"
        }
    }
    var statusText: String {
        switch status {
        case .normal: return "正常"
        case .low: return "接近限额"
        case .critical: return "即将触顶"
        case .exhausted: return "已触顶"
        case .waitingReset: return "等待新快照"
        case .restricted: return "受限"
        case .unknown: return "待确认"
        }
    }

    private var spokenLabel:String {
        var text=window.label+"额度，状态"+statusText
        if status != .waitingReset {text+="，剩余"+formatPercent(window.remainingPercent)}
        if let capacity {text+="，满额估算"+capacity.text}
        return text
    }
    @ViewBuilder private var estimateRow:some View {
        if let capacity {
            HStack(spacing:5) {
                Image(systemName:"square.3.layers.3d").foregroundStyle(Ink.muted)
                Text("满额估算").foregroundStyle(Ink.muted)
                Spacer(minLength:2)
                Text(capacity.text).fontWeight(.semibold).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.85)
            }.font(.caption2).help(capacity.help)
        }
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: iconName).foregroundStyle(tint).font(.caption)
                    Text(window.label).font(.caption.weight(.semibold))
                    Spacer()
                    Text(statusText).font(.caption2.weight(.medium)).padding(.horizontal, 5).padding(.vertical, 1)
                        .background(tint.opacity(0.09), in: Capsule()).foregroundStyle(tint)
                }
                HStack(spacing: 10) {
                    ZStack {
                        Circle().stroke(Ink.muted.opacity(0.22), lineWidth: 5.5)
                        Circle().trim(from: 0, to: status == .waitingReset ? 0 : CGFloat(max(0, min(1, window.remainingPercent / 100.0))))
                            .stroke(tint, style: StrokeStyle(lineWidth: 5.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        Text(status == .waitingReset ? "待定" : formatPercent(window.remainingPercent))
                            .font(.system(size: 11.5, weight: .bold, design: .rounded)).monospacedDigit()
                    }.frame(width: 48, height: 48).fixedSize()
                    VStack(alignment: .leading, spacing: 2) {
                        if status == .waitingReset {
                            Text("已到重置点，等待核实").font(.caption.weight(.medium)).foregroundStyle(Ink.blue)
                            Text("等待 Codex 返回最新额度").font(.caption2).foregroundStyle(Ink.muted)
                        } else {
                            Text("剩余 \(formatPercent(window.remainingPercent)) · 已用 \(formatPercent(window.usedPercent))")
                                .font(.caption.weight(.medium)).monospacedDigit()
                            if let cd = window.countdownSeconds(at: now), let r = window.resetsAt {
                                Text("重置 \(formatResetShort(r)) · \(formatCountdown(cd))").font(.caption2).foregroundStyle(Ink.muted).monospacedDigit()
                            } else if window.resetTimeAnomaly {
                                Text("重置时间异常，已降级").font(.caption2).foregroundStyle(Ink.amber)
                            } else {
                                Text("重置时间未知").font(.caption2).foregroundStyle(Ink.muted)
                            }
                        }
                        if !compact, let pace = window.weeklyPace(at: now) {
                            let dir = pace.delta >= 0 ? "快" : "慢"
                            Text(String(format: "较匀速%@ %.1f 个百分点（时间 %.0f%%）", dir, abs(pace.delta), pace.timeProgress))
                                .font(.caption2).foregroundStyle(pace.delta > 10 ? Ink.amber : Ink.muted)
                        }
                        if !compact, let eta {
                            Text("估算耗尽 " + formatResetShort(eta)).font(.caption2).foregroundStyle(Ink.amber)
                        }
                    }
                }
                estimateRow
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tint.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(tint.opacity(0.22), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(spokenLabel))
    }
}

struct Dashboard: View {
    @ObservedObject var m: Model
    @State var settings = false
    @State var login = SMAppService.mainApp.status == .enabled
    @State var note = ""
    @State var thresholdsText = ""

    var u: Usage { m.usage }
    var s: Snapshot { m.snap }

    var body: some View {
        VStack(spacing: m.compactPopover ? 9 : 12) {
            HStack(spacing: 7) {
                Image(systemName: "waveform.path.ecg").foregroundStyle(Ink.teal).font(.title3.weight(.bold))
                Text("TokenPulse").font(.system(size: 15, weight: .bold, design: .rounded))
                Spacer()
                Button { m.pinnedPopover.toggle() } label: {
                    Image(systemName: m.pinnedPopover ? "pin.fill" : "pin")
                        .foregroundStyle(m.pinnedPopover ? Ink.teal : Ink.muted)
                        .frame(width: 22, height: 22)
                }.help(m.pinnedPopover ? "取消固定面板" : "固定面板").accessibilityLabel(m.pinnedPopover ? "取消固定面板" : "固定面板")
                Button {
                    if !settings {
                        thresholdsText = m.alertConfig.thresholds.map { formatThreshold($0).replacingOccurrences(of: "%", with: "") }.joined(separator: ",")
                    }
                    settings.toggle()
                } label: {
                    Image(systemName: settings ? "chevron.backward" : "gearshape").frame(width: 22, height: 22)
                }.help(settings ? "返回统计" : "设置与统计口径").accessibilityLabel(settings ? "返回统计" : "设置")
            }.buttonStyle(.plain)

            if settings {
                ScrollView(.vertical, showsIndicators: true) { options.padding(.trailing, 2) }
                    .frame(maxHeight: 460)
            } else {
                metrics
            }

            HStack(spacing: 8) {
                Button { m.show?(0, nil) } label: {
                    HStack {
                        Image(systemName: "chart.xyaxis.line")
                        Text("用量分析与明细").fontWeight(.medium)
                        Spacer()
                        Image(systemName: "arrow.up.forward")
                    }.padding(.horizontal, 10).padding(.vertical, 8)
                        .background(Ink.teal.opacity(0.13), in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain)
                Button { m.showMonitor?() } label: {
                    Label("任务", systemImage: "rectangle.on.rectangle").fontWeight(.medium)
                        .padding(.horizontal, 9).padding(.vertical, 8)
                        .background(Color.indigo.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain).help("打开实时任务悬浮窗")
                Button { m.show?(1, nil) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "gauge.with.dots.needle.67percent")
                        Text("额度").fontWeight(.medium)
                    }.padding(.horizontal, 10).padding(.vertical, 8)
                        .background(Ink.blue.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain).help("打开分析窗口的额度页")
            }

            Divider()
            HStack {
                if !m.ready { Text("正在读取本机会话…") }
                else if s.errors > 0 { Text("有 \(s.errors) 处数据读取失败").foregroundStyle(Ink.amber) }
                else if s.updated == .distantPast { Text("暂无本地用量") }
                else { Text("最近记录  " + s.updated.formatted(.dateTime.month().day().hour().minute().second())) }
                Spacer()
                Button("退出") { NSApp.terminate(nil) }.buttonStyle(.plain)
            }.font(.caption).foregroundStyle(Ink.muted)
        }
        .padding(16)
        .frame(width: 368)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(Ink.text)
        .background(Ink.surface.ignoresSafeArea())
        .preferredColorScheme(m.theme.colorScheme)
    }

    var metrics: some View {
        VStack(spacing: m.compactPopover ? 9 : 11) {
            // Panel alert banner (notification denied fallback or live alerts)
            if let topAlert = m.panelAlerts.first {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "bell.badge.fill").foregroundStyle(Ink.amber)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(topAlert.title).font(.caption.weight(.semibold))
                        Text(topAlert.body).font(.caption2).foregroundStyle(Ink.muted)
                        if m.notificationsDenied {
                            Text("系统通知权限已关闭，当前降级为面板提示。").font(.caption2).foregroundStyle(Ink.amber)
                        }
                    }
                    Spacer()
                    Button { m.onDismissAlerts?() } label: { Image(systemName: "xmark").font(.caption2) }.buttonStyle(.plain)
                }
                .padding(8)
                .background(Ink.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            // P0-02 Quota Section
            quotaCard

            // Speed Card
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Circle().fill(m.rate.value > 0 ? Ink.teal : Ink.muted.opacity(0.5)).frame(width: 7, height: 7)
                    Text(m.rate.mode + (m.rate.isAggregate && m.rate.value > 0 && m.now - m.rate.stamp >= 2 ? " · \(Int(max(0, m.now - m.rate.stamp))) 秒前" : ""))
                    Spacer()
                    Text(m.modelName).lineLimit(1)
                }.font(.caption).foregroundStyle(Ink.muted)
                HStack(alignment: .center, spacing: 5) {
                    Text(String(format: "%.1f", m.rate.value)).font(.system(size: m.compactPopover ? 26 : 30, weight: .semibold, design: .rounded)).monospacedDigit()
                    Text("t/s").font(.callout).foregroundStyle(Ink.muted)
                    Spacer()
                    Spark(points: m.history).frame(width: 148, height: 30)
                }
            }.padding(11).background(Ink.teal.opacity(0.055), in: RoundedRectangle(cornerRadius: 11))

            Picker("菜单栏统计周期", selection: $m.range) {
                ForEach(0..<3, id: \.self) { i in Text(names[i]).tag(i) }
            }.labelsHidden().pickerStyle(.segmented).help("切换菜单栏和下方统计范围")

            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Token 总量").foregroundStyle(Ink.muted).font(.caption)
                    Text(u.total.formatted()).font(.system(size: 19, weight: .semibold, design: .rounded)).lineLimit(1).minimumScaleFactor(0.7)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    Text(m.pricingMode == .saved ? "每日快照估价" : "API 等价估算").foregroundStyle(Ink.muted).font(.caption)
                    Text(cash(u, m.currency, m.activeRate)).font(.system(size: 19, weight: .semibold, design: .rounded)).lineLimit(1).minimumScaleFactor(0.7)
                }
            }

            if !m.compactPopover {
                VStack(spacing: 6) {
                    row("输入", u.input.formatted(), Ink.blue)
                    row("其中缓存命中", u.cached.formatted() + String(format: "  ·  %.1f%%", u.hit * 100), Ink.muted)
                    if u.writes > 0 { row("其中缓存写入", u.writes.formatted(), Ink.muted) }
                    row("输出", u.output.formatted(), Ink.teal)
                    row("其中推理", u.reasoning.formatted(), Ink.muted)
                }
            }
            if u.missing > 0 {
                Text("* 已排除缺少单价的 \(u.missing.formatted()) 个 Token").foregroundStyle(Ink.amber).font(.caption)
            }

            if m.pricingMode == .saved, m.currency != .USD,
               u.usd > (u.conversions?[m.currency.rawValue]?.coveredUSD ?? 0) + 0.000000001 {
                Text("部分记录缺少当日汇率，已用当前汇率换算").foregroundStyle(Ink.amber).font(.caption)
            }

            // P2 Budget mini bar when configured
            if m.budgetConfig.dailyBudgetUsd > 0 || m.budgetConfig.monthlyBudgetUsd > 0 {
                let b = BudgetStatus.compute(snap: s, config: m.budgetConfig, now: Date(timeIntervalSince1970: m.now))
                VStack(alignment: .leading, spacing: 4) {
                    if b.dailyBudgetUsd > 0 {
                        let frac = min(1.0, b.dailySpentUsd / b.dailyBudgetUsd)
                        HStack {
                            Text("今日 API 预算").font(.caption2).foregroundStyle(Ink.muted)
                            Spacer()
                            Text((b.dailyUnpriced ? "未计价" : cashUsd(b.dailySpentUsd, .USD, 1) + (b.dailyIncomplete ? "（仅已计价）" : "")) + " / " + cashUsd(b.dailyBudgetUsd, .USD, 1))
                                .font(.caption2).monospacedDigit()
                        }
                        if !b.dailyUnpriced { ProgressView(value: frac).tint(frac >= 0.9 ? Ink.red : (frac >= 0.75 ? Ink.amber : Ink.teal)) }
                    }
                    if b.monthlyBudgetUsd > 0 {
                        let frac = min(1.0, b.monthlySpentUsd / b.monthlyBudgetUsd)
                        HStack {
                            Text("本月 API 预算（非官方额度）").font(.caption2).foregroundStyle(Ink.muted)
                            Spacer()
                            Text((b.monthlyUnpriced ? "未计价" : cashUsd(b.monthlySpentUsd, .USD, 1) + (b.monthlyIncomplete ? "（仅已计价）" : "")) + " / " + cashUsd(b.monthlyBudgetUsd, .USD, 1))
                                .font(.caption2).monospacedDigit()
                        }
                        if !b.monthlyUnpriced { ProgressView(value: frac).tint(frac >= 0.9 ? Ink.red : (frac >= 0.75 ? Ink.amber : Ink.blue)) }
                    }
                }.padding(8).background(Ink.muted.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }

            if !m.compactPopover {
                Divider()
                HStack {
                    Text("近 7 天").fontWeight(.medium)
                    Spacer()
                    Text(short(s.bars.reduce(0, +), style: m.numberStyle) + " tokens").foregroundStyle(Ink.muted)
                }.font(.callout)
                HStack(alignment: .bottom, spacing: 8) {
                    ForEach(0..<s.days.count, id: \.self) { i in
                        VStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 3).fill(i == 6 ? Ink.teal : Ink.muted.opacity(0.28))
                                .frame(height: max(2, 38 * Double(s.bars[i]) / Double(max(1, s.bars.max() ?? 0))))
                            Text(i == 6 ? "今天" : s.days[i]).font(.caption2).foregroundStyle(Ink.muted)
                        }.help(s.bars[i].formatted() + " tokens")
                    }
                }.frame(height: 54, alignment: .bottom)
            }

            HStack {
                Text("折合 " + cash(u, m.secondaryCurrency, m.secondaryRate))
                Spacer()
                Text("仅供参考，不代表扣款")
            }.font(.caption).foregroundStyle(Ink.muted)
        }
    }

    @ViewBuilder
    var quotaCard: some View {
        let pools = s.quota.orderedPools
        if let pool = m.activePool {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: "gauge.with.dots.needle.67percent").foregroundStyle(Ink.blue).font(.caption)
                    Text("官方额度快照").font(.caption.weight(.semibold))
                    if pools.count > 1 {
                        Menu(pool.limitName ?? pool.limitId) {
                            ForEach(pools, id: \.poolKey) { p in
                                Button(m.accountLabel(p) + " · " + (p.limitName ?? p.limitId)) { m.onSelectPool?(p.poolKey) }
                            }
                        }.menuStyle(.borderlessButton).font(.caption).fixedSize()
                    } else {
                        Text(pool.limitName ?? pool.limitId).font(.caption2).foregroundStyle(Ink.muted)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Ink.muted.opacity(0.14), in: Capsule())
                    }
                    Spacer()
                    Text("更新 " + formatResetShort(pool.lastUpdated)).font(.caption2).foregroundStyle(Ink.muted)
                }

                // Account attribution disclaimer
                HStack(spacing: 4) {
                    Image(systemName: pool.accountConfirmed ? "person.crop.circle.badge.checkmark" : "info.circle")
                        .font(.caption2).foregroundStyle(pool.accountConfirmed ? Ink.teal : Ink.muted)
                    Text(m.accountLabel(pool)).font(.caption.weight(.medium)).foregroundStyle(Ink.text).lineLimit(1).truncationMode(.middle).help(m.accountLabel(pool))
                }

                // Limit-reached notice (kept separate from windows without forced attribution!)
                if let notice = pool.limitNotice {
                    HStack(alignment: .top, spacing: 5) {
                        Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(Ink.red).font(.caption2)
                        Text((notice.kindKey == nil ? "历史限制提示，归属待确认" : "客户端提示已触及限制") + "（\(notice.reason) · \(formatResetShort(notice.sampledAt))），若下方仍显示有余量请以客户端通知为准。")
                            .font(.caption2).foregroundStyle(Ink.red)
                    }.padding(6).background(Ink.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                }

                // Only render windows that actually exist (NEVER show fake 5h when only weekly exists!)
                if let w5 = pool.fiveHour {
                    QuotaRing(
                        window: w5, now: m.now,
                        eta: m.estimateExhaustion?(pool.poolKey, "5h", m.now),
                        compact: m.compactPopover, capacity:m.capacityLine(w5,pool:pool.poolKey)
                    ) { m.show?(1, "5h") }
                }
                if let w7 = pool.weekly {
                    QuotaRing(
                        window: w7, now: m.now,
                        eta: m.estimateExhaustion?(pool.poolKey, "7d", m.now),
                        compact: m.compactPopover, capacity:m.capacityLine(w7,pool:pool.poolKey)
                    ) { m.show?(1, "7d") }
                }
                ForEach(pool.otherWindows, id: \.kindKey) { wo in
                    QuotaRing(
                        window: wo, now: m.now,
                        eta: m.estimateExhaustion?(pool.poolKey, wo.kindKey, m.now),
                        compact: m.compactPopover
                    ) { m.show?(1, wo.kindKey) }
                }
            }
        } else {
            HStack(spacing: 7) {
                Image(systemName: "gauge.with.dots.needle.0percent").foregroundStyle(Ink.muted)
                VStack(alignment: .leading, spacing: 1) {
                    Text("尚无官方额度快照").font(.caption.weight(.medium))
                    Text("待本机 Codex 日志写入 rate_limits 后自动显示，不按 Token 推算。").font(.caption2).foregroundStyle(Ink.muted)
                }
            }
            .padding(9).frame(maxWidth: .infinity, alignment: .leading)
            .background(Ink.muted.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
        }
    }

    func row(_ key: String, _ value: String, _ tint: Color) -> some View {
        HStack(spacing: 7) {
            Circle().fill(tint.opacity(0.8)).frame(width: 6, height: 6)
            Text(key).foregroundStyle(key.hasPrefix("其中") ? Ink.muted : Ink.text)
            Spacer()
            Text(value).monospacedDigit()
        }.font(.callout)
    }

    var options: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("面板与显示").font(.headline)
            Picker("显示币种", selection: $m.currency) {
                ForEach(CurrencyCode.allCases, id: \.self) { c in Text(c.rawValue).tag(c) }
            }.pickerStyle(.segmented)
            Picker("外观主题", selection: $m.theme) {
                ForEach(AppTheme.allCases, id: \.self) { t in Text(t.label).tag(t) }
            }.pickerStyle(.segmented)
            Picker("数字单位", selection: $m.numberStyle) {
                ForEach(NumberStyle.allCases, id: \.self) { s in Text(s.label).tag(s) }
            }.pickerStyle(.segmented)
            Toggle("紧凑小面板", isOn: $m.compactPopover)
            Toggle("减少动画效果", isOn: $m.reduceMotion)
            Toggle("本机显示账号、项目和会话名", isOn: $m.showNames)
            if m.showNames {
                if let pool = m.activePool, pool.accountConfirmed {
                    HStack {
                        Text("账号备注")
                        TextField("留空自动识别", text: Binding(
                            get: { m.aliases[pool.poolKey] ?? "" },
                            set: { value in
                                let name = String(value.prefix(48))
                                m.aliases[pool.poolKey] = name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? nil : name
                            }
                        )).textFieldStyle(.roundedBorder)
                        Button("刷新名称") { m.refreshNames?() }.controlSize(.small)
                    }
                    Text(m.localNames.accounts[pool.poolKey] ?? "未取得匹配的工作区名称，可填写本机备注。")
                        .font(.caption).foregroundStyle(Ink.muted).lineLimit(2)
                }
                Text("使用 Codex 的工作区和对话标题，邮箱打码显示。名称仅在本机使用。")
                    .font(.caption).foregroundStyle(Ink.muted)
            }

            Divider()
            Text("低额度与重置提醒").font(.headline)
            Toggle("启用通知与面板提醒", isOn: Binding(
                get: { m.alertConfig.enabled },
                set: { on in m.onEnableAlerts?(on) }
            ))
            if m.notificationsDenied {
                Text("系统通知权限被拒绝，将自动降级为小面板顶部提醒横幅。").font(.caption).foregroundStyle(Ink.amber)
            }
            if m.alertConfig.enabled {
                Picker("提前耗尽预警", selection: Binding(get: { m.alertConfig.leadMinutes ?? 0 },
                                                     set: { m.alertConfig.leadMinutes = $0 })) {
                    Text("关闭").tag(0)
                    ForEach([15,30,60], id: \.self) { n in Text("\(n) 分").tag(n) }
                }.pickerStyle(.segmented)
                Toggle("5 小时低余量且消耗较快", isOn: Binding(get: { m.alertConfig.rapid == true },set: { m.alertConfig.rapid=$0 }))
                Toggle("任务完成提醒", isOn: Binding(get: { m.alertConfig.completedTasks == true },
                                              set: { m.alertConfig.completedTasks = $0 }))
                Toggle("达到日、月或项目预算时提醒", isOn: Binding(get: { m.alertConfig.budgetWarnings == true },
                                                       set: { m.alertConfig.budgetWarnings = $0 }))
                HStack {
                    Text("剩余阈值 (%)").font(.caption)
                    TextField("20,10,5,0", text: $thresholdsText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { applyThresholds() }
                    Button("应用") { applyThresholds() }.controlSize(.small)
                }
                Toggle("5 小时窗口提醒", isOn: $m.alertConfig.notify5h)
                Toggle("周限额提醒", isOn: $m.alertConfig.notifyWeekly)
                Toggle("重置到点与恢复提醒", isOn: $m.alertConfig.notifyReset)
                Toggle("启用静默时段（\(m.alertConfig.quietStartHour):00 - \(m.alertConfig.quietEndHour):00）", isOn: $m.alertConfig.quietHoursEnabled)
                if m.alertConfig.quietHoursEnabled {
                    HStack {
                        Stepper("起 \(m.alertConfig.quietStartHour)时", value: $m.alertConfig.quietStartHour, in: 0...23).font(.caption)
                        Stepper("止 \(m.alertConfig.quietEndHour)时", value: $m.alertConfig.quietEndHour, in: 0...23).font(.caption)
                    }
                }
            }
            HStack {
                Button("发送模拟通知") { m.onTestNotification?() }
                Spacer()
                Button("清空额度历史") { m.onClearQuotaHistory?() }
            }.controlSize(.small)

            Divider()
            Text("汇率与报价").font(.headline)
            Toggle("自动更新美元兑人民币汇率", isOn: Binding(get: { !m.manual }, set: { m.manual = !$0 }))
            HStack {
                Text(m.manual ? "手动汇率" : (m.market.quote.source.isEmpty ? "备用汇率" : m.market.quote.source))
                Spacer()
                if m.manual { Stepper(String(format: "1 USD = %.2f CNY", m.fx), value: $m.fallback, in: 1...15, step: 0.01).fixedSize() }
                else { Text(String(format: "1 USD = %.5f CNY", m.fx)).monospacedDigit() }
            }
            HStack {
                Text(m.market.pricingError || m.market.fxError ? "部分报价未同步" : "联网更新公开报价").foregroundStyle(Ink.muted)
                Spacer()
                Button(m.market.loading ? "同步中…" : "刷新报价") { m.reload?() }.disabled(m.market.loading)
            }

            Divider()
            Text("数据源与系统").font(.headline)
            Toggle("Codex 本机日志（只读）", isOn: $m.sourceConfig.codexEnabled)
            Button("管理数据源与设备…") { m.show?(4,nil) }
            Text("不同产品的额度池永不合并。").font(.caption2).foregroundStyle(Ink.muted)
            Toggle("登录时启动", isOn: Binding(get: { login }, set: { on in
                do {
                    if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                    login = SMAppService.mainApp.status == .enabled
                    note = on && !login ? "请在系统设置的登录项中允许启动。" : ""
                } catch { note = "更改失败，请检查系统设置中的登录项。" }
            }))
            if !note.isEmpty { Text(note).font(.caption).foregroundStyle(Ink.amber) }
            Text("快捷键：⌥⌘P 打开/关闭小面板").font(.caption2).foregroundStyle(Ink.muted)
        }.font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    private func applyThresholds() {
        let parsed = thresholdsText
            .split(separator: ",")
            .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            .filter { $0.isFinite && $0 >= 0 && $0 <= 100 }
        if !parsed.isEmpty {
            m.alertConfig.thresholds = Array(Set(parsed)).sorted(by: >)
        }
    }
}

// MARK: - AppDelegate & Demo Screenshot Runner

struct TaskMonitor: View {
    @ObservedObject var m: Model
    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Image(systemName: "waveform.path.ecg").foregroundStyle(Ink.teal)
                Text(m.rate.mode).font(.caption)
                Spacer()
                Text(String(format:"%.1f t/s", m.rate.value)).monospacedDigit().bold()
            }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if m.snap.recent.isEmpty { Text("等待本机任务记录").foregroundStyle(Ink.muted) }
                    ForEach(m.snap.recent, id: \.turn.key) { item in
                        monitorRow(item)
                    }
                }
            }
            Button("查看任务树与上下文") { m.show?(5, nil) }
                .buttonStyle(.borderedProminent).tint(Ink.teal)
        }.padding(14).foregroundStyle(Ink.text).background(Ink.surface.ignoresSafeArea()).preferredColorScheme(m.theme.colorScheme)
    }

    private func monitorRow(_ item: MonitorRow) -> some View {
        let t = item.turn
        let live = t.state == "running" && m.now - t.last < 900
        let status = live ? "进行中" : ["done":"已完成","stop":"中断","error":"失败"][t.state] ?? "状态未知"
        let elapsed = t.start.flatMap { start in (t.end ?? (live ? m.now : nil)).map { max(0,$0 - start) } }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                if !t.parent.isEmpty { Image(systemName:"arrow.turn.down.right").foregroundStyle(Ink.muted) }
                Text(m.monitorTitle(t)).fontWeight(.semibold).lineLimit(1)
                Spacer()
                Text(status).font(.caption).foregroundStyle(live ? Ink.teal : Ink.muted)
                Text(elapsed.map { String(format:"%.0fs",$0) } ?? "—").monospacedDigit()
            }
            Text([m.monitorProject(t),t.model,t.tid].filter { !$0.isEmpty }.joined(separator: " · ")).lineLimit(1).font(.caption).foregroundStyle(Ink.muted)
            HStack {
                Text(short(item.usage.total, style: m.numberStyle) + " tokens")
                Text("工具 \(t.tools)")
                Spacer()
                Text(item.usage.total > 0 ? cash(item.usage,m.currency,m.activeRate) : "—")
            }.font(.caption).monospacedDigit()
            if item.window > 0 {
                ProgressView(value: min(1,Double(item.input)/Double(item.window))).tint(Ink.teal)
                Text("上下文约 \(short(item.input)) / \(short(item.window)) · 首字 " +
                     (t.ttft.map { String(format:"%.2fs",$0) } ?? "—")).font(.caption2).foregroundStyle(Ink.muted)
            }
        }.padding(10).background(Ink.muted.opacity(0.08),in:RoundedRectangle(cornerRadius:10))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: Model!
    let pop = NSPopover()
    var feed: Feed!
    var monitor: NSPanel?
    private var checkingReset=false
    private var lastResetCheck:(key:String,at:Double)?
    private func refreshExpiredQuota(now:Double, visible:Bool) {
        guard metadataRoot != nil,model.ready,model.sourceConfig.codexEnabled,!checkingReset,
              let pool=model.activePool,pool.product=="codex",pool.accountConfirmed else {return}
        let expired=[pool.fiveHour,pool.weekly].compactMap{$0}.filter{$0.needsCheck(at:now)}
        guard !expired.isEmpty else {return}
        let key=pool.poolKey+expired.map{"|\($0.kindKey):\($0.pendingReset ?? $0.resetsAt ?? 0)"}.joined()
        if let last=lastResetCheck,last.key==key,now>=last.at {
            guard visible,now-last.at>=120 else {return}
        }
        checkingReset=true
        lastResetCheck=(key,now)
        DispatchQueue.global(qos:.utility).async { [weak self] in
            let sample=CodexDisplayAccount.readExpired(pool)
            DispatchQueue.main.async {
                guard let self else {return}
                self.checkingReset=false
                guard let sample,self.model.sourceConfig.codexEnabled,
                      self.model.activePool?.poolKey==pool.poolKey else {return}
                self.q.async {
                    // Prefer logs that arrived during the request. Never replace a newer cycle.
                    guard self.scanSources.codexEnabled,let current=self.quotaStore.state.primaryPool,
                          current.poolKey==pool.poolKey else {return}
                    var accepted=sample
                    accepted.windows.removeAll { w in
                        guard let latest=current.windows[w.kindKey] else {return true}
                        return latest != pool.windows[w.kindKey] || !latest.needsCheck(at:w.sampledAt)
                    }
                    guard !accepted.windows.isEmpty else {return}
                    let updates=self.quotaStore.ingest([accepted])
                    let snapshot=self.ledger.snapshot(Date())
                    DispatchQueue.main.async {
                        let time=Date().timeIntervalSince1970
                        _=self.alertEngine.processUpdates(updates,now:time,history:snapshot.quota.history)
                        self.model.panelAlerts=self.alertEngine.panelAlerts
                        self.model.now=time
                        self.model.snap=snapshot
                        self.refresh()
                        self.details?.sync(forceFull:false)
                    }
                }
            }
        }
    }

    private var metadataRoot: URL?
    private var lastNameCheck = Date.distantPast
    private var lastAccountCheck = Date.distantPast
    private var previousPools = Set<String>()
    private var namesLoading = false
    private var namesAgain = false
    private func updateNames(force: Bool = false) {
        guard let root = metadataRoot, model.sourceConfig.codexEnabled, model.ready, model.showNames else { return }
        let now = Date()
        let pools = model.snap.quota.orderedPools.filter { $0.accountConfirmed }
        let keys = Set(pools.map(\.poolKey))
        let readAccount = !keys.isEmpty && (force || keys != previousPools || now.timeIntervalSince(lastAccountCheck) > 3600)
        guard force || readAccount || now.timeIntervalSince(lastNameCheck) > 15 else { return }
        if namesLoading { namesAgain = namesAgain || force; return }
        lastNameCheck = now; previousPools = keys
        if readAccount { lastAccountCheck = now }
        namesLoading = true
        let snapshot = model.snap
        DispatchQueue.global(qos:.utility).async {
            let sessions = Set(snapshot.entries.lazy.filter { $0.prod == "codex" && $0.dev == nil }.map(\.sid))
                .union(snapshot.turns.map(\.sid))
            let labels = LocalNames.load(root:root, sessions:sessions)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.model.showNames else { return }
                var merged = labels
                merged.accounts = self.model.localNames.accounts.filter { keys.contains($0.key) }
                if merged != self.model.localNames {
                    self.model.localNames = merged; self.details?.syncSettings()
                }
            }
            let accounts = readAccount ? CodexDisplayAccount.read(pools:pools) : [:]
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.namesLoading = false
                if self.model.showNames, !accounts.isEmpty {
                    self.model.localNames.accounts.merge(accounts) { _,new in new }
                    self.details?.syncSettings()
                }
                if self.namesAgain { self.namesAgain = false; self.updateNames(force:true) }
            }
        }
    }
    var details: Insights?
    var feedTimer: Timer?
    var uiTimer: Timer?
    var item: NSStatusItem!
    let q = DispatchQueue(label: "local.tokenpulse.read", qos: .utility)
    var timer: DispatchSourceTimer?
    var ledger: Ledger!
    private var scanSources = DataSourceConfig() // owned by the ledger queue after startup
    var stream: Stream!
    var quotaStore: QuotaStore!
    var alertEngine: QuotaAlertEngine!
    var syncManager: SyncManager!
    private let sourceQueue=DispatchQueue(label:"local.tokenpulse.sources",qos:.utility)
    private let scanner=ExternalSourceScanner()
    private var sourceBusy=false,shareBusy=false
    private var lastSharedRevision = -1
    private var sourceTimer:Timer?
    private var importEpoch=0, shareEpoch=0
    private var sourceIndex=0
    var globalKeyMonitor: Any?
    var localKeyMonitor: Any?

    private func argValue(_ flag: String) -> String? {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: flag), idx + 1 < args.count {
            return args[idx + 1]
        }
        return nil
    }

    func present(tab: Int? = nil, quotaWindow: String? = nil) {
        if !model.pinnedPopover { pop.performClose(nil) }
        if details == nil { details = Insights(model: model, ledger: ledger, feed: feed, syncManager: syncManager, alertEngine: alertEngine) }
        details?.open(tab: tab, quotaWindow: quotaWindow)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Support --render-demo <outDir> for automated synthetic 4-state screenshots (no real user data!)
        if let demoDir = argValue("--render-demo") {
            renderDemoScreenshots(outputDir: demoDir)
            return
        }

        let ignoreSingle = CommandLine.arguments.contains("--allow-multiple") || argValue("--prefs-suite") != nil
        if !ignoreSingle, let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }) {
            NSApp.terminate(nil); return
        }

        // Isolate UserDefaults when running with custom suite or non-production bundle ID
        let defaults: UserDefaults
        if let suite = argValue("--prefs-suite") {
            defaults = UserDefaults(suiteName: suite) ?? .standard
        } else if let id = Bundle.main.bundleIdentifier, id != "local.tokenpulse.TokenPulse" {
            defaults = UserDefaults(suiteName: id) ?? .standard
        } else {
            defaults = .standard
        }

        model = Model(defaults: defaults)
        feed = Feed(defaults: defaults)
        quotaStore = QuotaStore(defaults: defaults, loadPersisted: true)
        alertEngine = QuotaAlertEngine(defaults: defaults, sink: SystemNotificationSink())
        syncManager = SyncManager(defaults: defaults)

        let root: URL
        if let customRoot = argValue("--data-root") {
            root = URL(fileURLWithPath: customRoot)
        } else {
            root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        }
        if argValue("--data-root") == nil && argValue("--prefs-suite") == nil {
            metadataRoot = root
            model.refreshNames = { [weak self] in self?.updateNames(force:true) }
        }
        ledger = Ledger(root, quotaStore: quotaStore, pricingHistory: feed.history)
        stream = Stream(root, defaults: defaults)
        ledger.pricingMode = model.pricingMode
        ledger.fallbackFX = model.fallback
        ledger.importedRecords = syncManager.records()

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self; item.button?.action = #selector(openPanel)
        if let button = item.button { Self.configureIcon(button) }
        pop.behavior = .transient; pop.animates = !model.reduceMotion
        pop.contentViewController = NSHostingController(rootView: Dashboard(m: model))
        pop.appearance = model.theme.nsAppearance

        scanSources = model.sourceConfig
        wireModelCallbacks()
        installHotkeys()
        observeWake()
        refresh()

        model.market = feed.market
        ledger.pricing = feed.market.catalog
        ledger.currentQuote = feed.market.quote
        feed.changed = { [weak self] market in
            guard let self else { return }
            self.q.async {
                self.ledger.pricing = market.catalog
                self.ledger.currentQuote = market.quote
            }
            self.model.market = market; self.refresh(); self.details?.sync(forceFull: true)
        }
        feed.refresh()
        feedTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.feed.refresh() }

        // Independent 1s countdown & reset-due check timer
        uiTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = Date().timeIntervalSince1970
            self.refreshExpiredQuota(now:now,visible:self.pop.isShown || self.details != nil)
            let due = self.alertEngine.evaluateClock(self.model.snap.quota, now: now)
            if self.model.ready {
                self.alertEngine.evaluateActivity(self.model.snap, budget: self.model.budgetConfig, now: now)
            }
            if !due.isEmpty || self.model.panelAlerts.first?.id != self.alertEngine.panelAlerts.first?.id {
                self.model.panelAlerts = self.alertEngine.panelAlerts
            }
            if self.pop.isShown || self.monitor?.isVisible == true || self.details != nil || Int(now) % 5 == 0 {
                self.model.now = now
                if self.details != nil || self.monitor?.isVisible == true || self.pop.isShown { self.updateNames() }
                self.refresh()
                self.details?.syncQuotaTick(now: now)
            }
        }

        var snap = Snapshot(), last = 0.0
        sourceTimer=Timer.scheduledTimer(withTimeInterval:30,repeats:true){ [weak self] _ in
            self?.pollSources()
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+6){[weak self] in self?.pollSources()}
        let timer = DispatchSource.makeTimerSource(queue: q)
        self.timer = timer
        timer.schedule(deadline: .now(), repeating: .milliseconds(500), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            autoreleasepool {
                let nowSec = Date().timeIntervalSince1970
                var liveUpdates = [(pool: QuotaPoolSnapshot, window: QuotaWindowSnapshot, previous: QuotaWindowSnapshot?)]()
                let scanned = abs(nowSec - last) >= 1.35
                if scanned {
                    let wasInitial = !self.ledger.hasCompletedInitialScan
                    if self.scanSources.codexEnabled {liveUpdates=self.ledger.scan(persistQuota:true, background:true, now:nowSec)}
                    snap = self.ledger.snapshot(Date(timeIntervalSince1970: nowSec))
                    last = nowSec
                    if wasInitial {
                        let baseline = snap.quota
                        DispatchQueue.main.async {
                            self.alertEngine.seedBaseline(from: baseline, now: nowSec)
                        }
                    } else if !liveUpdates.isEmpty {
                        DispatchQueue.main.async { [liveUpdates, history=snap.quota.history] in
                            _ = self.alertEngine.processUpdates(liveUpdates, now: nowSec, history:history)
                            self.model.panelAlerts = self.alertEngine.panelAlerts
                            self.model.notificationsDenied = self.alertEngine.isPermissionDenied
                        }
                    }
                }
                let rate = self.scanSources.codexEnabled ? self.stream.read(self.ledger,snap,now:nowSec) : Rate()
                let current = snap
                DispatchQueue.main.async { [weak self] in
                    guard let self, let m = self.model else { return }
                    let changedSnap = !m.ready ||
                        current.revision != m.snap.revision ||
                        current.quotaRevision != m.snap.quotaRevision ||
                        current.updated != m.snap.updated ||
                        current.errors != m.snap.errors ||
                        current.day.total != m.snap.day.total ||
                        current.month.total != m.snap.month.total ||
                        current.days != m.snap.days
                    if scanned && changedSnap {
                        let entriesChanged = current.revision != m.snap.revision || !m.ready
                        m.scanStatus = ScanStatus(current); m.snap = current; m.ready = true
                        self.updateNames()
                        self.details?.sync(forceFull: entriesChanged)
                    } else if scanned && (m.snap.lastScanAt != current.lastScanAt || m.snap.readableFiles != current.readableFiles) {
                        // Only publish lightweight scan metadata, with no web table rebuild.
                        m.scanStatus = ScanStatus(current)
                    }
                    let previousRate = m.rate
                    if rate != previousRate { m.rate = rate }
                    if rate.value != 0 || m.history.contains(where: { $0 != 0 }) {
                        m.history = Array(m.history.dropFirst()) + [rate.value]
                    }
                    if changedSnap || rate != previousRate { self.refresh() }
                }
            }
        }
        timer.resume()
        if CommandLine.arguments.contains("--insights") { present() }
    }

    private func wireModelCallbacks() {
        model.changed = { [weak self] in
            guard let self else { return }
            let fallback = self.model.fallback
            self.q.async { self.ledger.fallbackFX = fallback }
            self.refresh(); self.details?.syncSettings()
        }
        model.showMonitor = { [weak self] in self?.openMonitor() }
        model.show = { [weak self] tab, win in self?.present(tab: tab, quotaWindow: win) }
        model.didClose = { [weak self] in self?.details = nil }
        model.reload = { [weak self] in
            self?.feed.refresh(force:true)
            self?.refreshExpiredQuota(now:Date().timeIntervalSince1970,visible:true)
        }
        model.onAlertConfigChanged = { [weak self] cfg in self?.alertEngine.config = cfg;self?.details?.syncSettings() }
        model.onEnableAlerts = { [weak self] on in
            guard let self else { return }
            self.alertEngine.enableAlerts(on) { granted in
                DispatchQueue.main.async {
                    self.model.alertConfig.enabled = on
                    self.model.notificationsDenied = on && !granted && self.alertEngine.isPermissionDenied
                }
            }
        }
        model.onTestNotification = { [weak self] in
            guard let self else { return }
            _ = self.alertEngine.sendSimulatedAlert()
            self.model.panelAlerts = self.alertEngine.panelAlerts
            self.model.notificationsDenied = self.alertEngine.isPermissionDenied
        }
        model.onDismissAlerts = { [weak self] in
            self?.alertEngine.dismissPanelAlerts()
            self?.model.panelAlerts = []
        }
        model.onSelectPool = { [weak self] key in
            guard let self else { return }
            self.q.async {
                self.quotaStore.selectPool(key)
                let snap = self.ledger.snapshot(Date())
                DispatchQueue.main.async {
                    self.model.snap = snap; self.refresh(); self.details?.sync(forceFull: false)
                }
            }
        }
        model.onClearQuotaHistory = { [weak self] in
            guard let self else { return }
            self.q.async {
                self.quotaStore.clearHistory()
                let snap = self.ledger.snapshot(Date())
                DispatchQueue.main.async {
                    self.model.snap = snap; self.details?.sync(forceFull: false)
                }
            }
        }
        model.onPricingModeChanged = { [weak self] mode in
            guard let self else { return }
            self.q.async {
                self.ledger.pricingMode = mode
                let snap = self.ledger.snapshot(Date())
                DispatchQueue.main.async {
                    self.model.snap = snap; self.refresh(); self.details?.sync(forceFull: true)
                }
            }
        }
        model.onSetCustomPrice = { [weak self] modelName, tier, values in
            self?.feed.setCustomPrice(model: modelName, tier: tier, values: values)
        }
        model.onSetAlias = { [weak self] alias, target in
            self?.feed.setAlias(from: alias, to: target)
        }
        model.onClearOverrides = { [weak self] in
            self?.feed.clearOverrides()
        }
        model.onThemeChanged = { [weak self] theme in
            self?.pop.appearance = theme.nsAppearance
            self?.monitor?.appearance = theme.nsAppearance
            self?.details?.applyTheme(theme)
        }
        model.onPinChanged = { [weak self] pinned in
            self?.pop.behavior = pinned ? .applicationDefined : .transient
        }
        model.onSourceConfigChanged = { [weak self] cfg in
            guard let self else{return}
            self.q.async { self.scanSources=cfg }
            self.details?.syncSettings()
        }
        model.manage={ [weak self] cmd,key in self?.manage(cmd,key:key) }
        model.estimateExhaustion = { [weak self] poolKey, kindKey, now in
            self?.model.snap.quota.estimatedExhaustion(poolKey: poolKey, kindKey: kindKey, at: now)
        }
        model.onExportBundle = { [weak self] in self?.exportSyncBundle() }
        model.onImportBundle = { [weak self] in self?.importSyncBundle() }
        model.onClearSync = { [weak self] in
            guard let self else { return }
            guard self.confirm("清除本机导入记录并停止共享？","原文件及其他设备上的快照将保留。") else{return}
            self.shareEpoch+=1; self.importEpoch+=1
            self.syncManager.clearCacheAndDisable()
            self.sourceQueue.async { self.scanner.clear() }
            self.note(self.syncManager.issue.isEmpty ? "已清除本机导入缓存并停止共享" : self.syncManager.issue)
            self.applySources()
        }
        model.onExportDiagnostics = { [weak self] in self?.exportDiagnostics() }
    }

    private func installHotkeys() {
        let handler: (NSEvent) -> Void = { [weak self] ev in
            let flags = ev.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == [.command, .option], ev.charactersIgnoringModifiers?.lowercased() == "p" {
                DispatchQueue.main.async { self?.openPanel() }
            }
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: handler)
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { ev in
            let flags = ev.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == [.command, .option], ev.charactersIgnoringModifiers?.lowercased() == "p" {
                DispatchQueue.main.async { self.openPanel() }
                return nil
            }
            return ev
        }
    }

    private func observeWake() {
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let now = Date().timeIntervalSince1970
            self.model.now = now
            _ = self.alertEngine.evaluateClock(self.model.snap.quota, now: now)
            self.model.panelAlerts = self.alertEngine.panelAlerts
            self.refresh()
            self.q.async {
                guard self.scanSources.codexEnabled else {return}
                let updates = self.ledger.scan(persistQuota: true)
                let snap = self.ledger.snapshot(Date(timeIntervalSince1970: now))
                DispatchQueue.main.async {
                    if !updates.isEmpty {
                        _ = self.alertEngine.processUpdates(updates, now: now, history:snap.quota.history)
                        self.model.panelAlerts = self.alertEngine.panelAlerts
                    }
                    self.model.snap = snap
                    self.refresh()
                    self.details?.sync(forceFull: true)
                }
            }
        }
    }

    private func exportSyncBundle() {
        let bundle=syncManager.makeBundle(from:model.snap.entries)
        guard confirm("预览 v2 统计包","本机 Codex 共 "+String(bundle.events.count)+" 条。仅含模型、档位、时间、用量、耗时、结果、证据和匿名标识。项目、会话、轮次与请求均替换为稳定代号。") else{return}
        saveJSON(bundle,name:"tokenpulse-sanitized-bundle.json")
    }

    private func importSyncBundle(){manage("bundle",key:"")}

    private func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "tokenpulse-diagnostics.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let rep = DiagnosticsReport.build(
            snap: model.snap, market: model.market, rate: model.rate,
            alertConfig: alertEngine.config, alertDenied: alertEngine.isPermissionDenied
        )
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(rep) {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func configureIcon(_ button: NSStatusBarButton) {
        let icon = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "TokenPulse")!
            .withSymbolConfiguration(.init(pointSize: 16, weight: .semibold))!
        icon.isTemplate = true
        button.title = ""
        button.imagePosition = .imageOnly
        button.image = icon
        button.setAccessibilityLabel("TokenPulse 用量与额度")
    }

    func refresh() {
        var lines = [
            "TokenPulse  ·  " + model.rate.mode + String(format: "  %.1f t/s", model.rate.value),
            names[model.range] + "  " + model.usage.total.formatted() + " tokens",
            "API 等价估算  " + cash(model.usage, model.currency, model.activeRate) + "  /  " + cash(model.usage, model.secondaryCurrency, model.secondaryRate)
        ]
        if let pool = model.activePool {
            if let w5 = pool.fiveHour {
                let st = w5.summary(at:model.now)
                lines.append("5 小时额度  \(st)")
            }
            if let w7 = pool.weekly {
                let st = w7.summary(at:model.now)
                lines.append("周限额  \(st)")
            }
        }
        if model.snap.updated != .distantPast { lines.append("最近用量  " + formatResetShort(model.snap.updated.timeIntervalSince1970)) }
        lines.append(model.pricingMode == .saved ? "按每日保存报价" : "当前报价 · " + (model.manual ? "手动汇率" : model.market.quote.source))
        let tip = lines.joined(separator: "\n")
        if item.button?.toolTip != tip { item.button?.toolTip = tip }
    }

    func openMonitor() {
        if !model.pinnedPopover { pop.performClose(nil) }
        if monitor == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 370, height: 410),
                                styleMask: [.titled,.closable,.resizable,.utilityWindow], backing: .buffered, defer: false)
            panel.appearance = model.theme.nsAppearance
            panel.title = "TokenPulse  ·  实时任务"
            panel.level = .floating
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.minSize = NSSize(width: 330, height: 260)
            panel.center()
            panel.setFrameAutosaveName("TokenPulseMonitor")
            panel.contentViewController = NSHostingController(rootView: TaskMonitor(m: model))
            panel.setContentSize(NSSize(width: 370, height: 410))
            monitor = panel
        }
        monitor?.makeKeyAndOrderFront(nil)
    }

    @objc func openPanel() {
        if pop.isShown { pop.performClose(nil); return }
        guard let b = item.button else { return }
        model.now = Date().timeIntervalSince1970
        refreshExpiredQuota(now:model.now,visible:true)
        NSApp.activate(ignoringOtherApps: true)
        pop.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
    }

    // MARK: - Synthetic 4-State Demo Screenshot Generator (Zero real user data!)

    private func renderDemoScreenshots(outputDir: String) {
        let outURL = URL(fileURLWithPath: outputDir)
        try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)
        let suite = UserDefaults(suiteName: "local.tokenpulse.TokenPulse.demo.\(UUID().uuidString)")!

        // Build 4 synthetic states strictly from synthetic mock data (never reads ~/.codex!)
        let baseNow: Double = 1_797_681_600 // 2026-12-19T12:00:00Z
        let states: [(name: String, label: String, now: Double, w5Used: Double, w7Used: Double, w5Reset: Double, w7Reset: Double, speed: Double)] = [
            ("01-normal", "正常", baseNow + 60, 25, 40, baseNow + 3600, baseNow + 417600, 63.4),
            ("02-near-limit", "接近限额", baseNow + 120, 88, 72, baseNow + 3600, baseNow + 417600, 48.2),
            ("03-exhausted", "已触顶", baseNow + 240, 100, 85, baseNow + 3600, baseNow + 417600, 0.0),
            ("04-waiting-reset", "等待重置", baseNow + 3601, 100, 85, baseNow + 3600, baseNow + 417600, 0.0)
        ]

        for st in states {
            let demoModel = Model(defaults: suite)
            demoModel.ready = true
            demoModel.now = st.now
            demoModel.theme = st.name == "01-normal" ? .light : .dark
            demoModel.rate = Rate(value: st.speed, stamp: st.now, calibrated: true, available: true, mode: st.speed > 0 ? "合计文本流估速" : "等待输出", isAggregate: true)
            demoModel.history = (0..<48).map { i in st.speed > 0 ? max(5, st.speed * (0.65 + 0.35 * sin(Double(i) / 4.0))) : 0 }

            let store = QuotaStore(defaults: suite, loadPersisted: false)
            // Populate synthetic curve history for mock-A
            let histSamples: [(Double, Double, Double)] = [
                (baseNow - 7200, 10, 35),
                (baseNow - 3600, 20, 38),
                (baseNow - 600, max(10, st.w5Used - 15), max(30, st.w7Used - 5)),
                (baseNow, st.w5Used, st.w7Used)
            ]
            for (t, u5, u7) in histSamples {
                let w5 = QuotaWindowSnapshot(kindKey: "5h", label: "5 小时", windowMinutes: 300, usedPercent: u5, remainingPercent: 100 - u5, resetsAt: st.w5Reset, resetTimeAnomaly: false, sampledAt: t, source: "合成测试样本", slot: "primary")
                let w7 = QuotaWindowSnapshot(kindKey: "7d", label: "周限额", windowMinutes: 10080, usedPercent: u7, remainingPercent: 100 - u7, resetsAt: st.w7Reset, resetTimeAnomaly: false, sampledAt: t, source: "合成测试样本", slot: "secondary")
                store.ingest([QuotaEventSample(product: "codex", accountKey: "demo-only", limitId: "mock-A", limitName: "模拟额度池 A", sampledAt: t, source: "合成测试样本", windows: [w5, w7], limitNotice: nil)], persist: false)
            }

            var snap = Snapshot()
            snap.quota = store.state
            snap.quotaRevision = store.state.revision
            var sampleRecord=Record(when:Date(timeIntervalSince1970:baseNow),model:"gpt-6.3-astra",tier:"Standard",effort:"",duration:1,result:"usage",amount:Usage(["input_tokens":7_400_000,"cached_input_tokens":7_200_000,"output_tokens":18_400], "gpt-6.3-astra","Standard"))
            sampleRecord.quotaPool=snap.quota.activePoolKey
            snap.entries=[Entry(sampleRecord)]
            snap.day = Usage(["input_tokens": 124_000, "cached_input_tokens": 96_000, "output_tokens": 18_400, "reasoning_output_tokens": 3_200], "gpt-6.3-astra", "default")
            snap.month = Usage(["input_tokens": 1_850_000, "cached_input_tokens": 1_420_000, "output_tokens": 265_000, "reasoning_output_tokens": 41_000], "gpt-6.3-astra", "default")
            snap.session = snap.day
            snap.model = "gpt-6.3-astra"
            snap.tier = "default"
            snap.updated = Date(timeIntervalSince1970: baseNow)
            snap.days = ["13", "14", "15", "16", "17", "18", "19"]
            snap.bars = [180_000, 240_000, 110_000, 320_000, 290_000, 210_000, 142_400]
            demoModel.snap = snap
            demoModel.localNames.accounts[snap.quota.activePoolKey] = "示例工作区"
            demoModel.estimateExhaustion = { pk, kk, n in store.estimatedExhaustion(poolKey: pk, kindKey: kk, at: n) }

            let rootView = VStack(spacing: 0) {
                // Synthetic menu bar preview strip above popover
                HStack {
                    Spacer()
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 12, weight: .medium, design: .default)).monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Color.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 6))
                }
                .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6)
                .background(Color(white: 0.12))

                Dashboard(m: demoModel)
                    .background(Color(nsColor: .windowBackgroundColor))
            }
            .environment(\.colorScheme, demoModel.theme.colorScheme ?? .dark)

            let hosting = NSHostingView(rootView: rootView)
            hosting.appearance = demoModel.theme.nsAppearance
            let fitting = hosting.fittingSize
            hosting.frame = NSRect(origin: .zero, size: NSSize(width: 392, height: max(560, fitting.height)))
            hosting.layoutSubtreeIfNeeded()

            let win = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            win.appearance = demoModel.theme.nsAppearance
            win.contentView = hosting
            win.display()

            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: outURL.appendingPathComponent("popover-\(st.name).png"))
                }
            }
        }

        // Also render Insights WKWebView Quota tab for "02-near-limit" to demonstrate full Analytics Quota UI
        let webModel = Model(defaults: suite)
        webModel.ready = true; webModel.now = baseNow + 120; webModel.theme = .dark
        let qStore = QuotaStore(defaults: suite, loadPersisted: false)
        // A dense synthetic series to exercise the compact chart.
        for i in 0...300 {
            let t = baseNow - 3600 + Double(i)*12
            let u5 = (12 + 76 * (Double(i)/300) + sin(Double(i)*Double.pi/50) * 2).rounded()
            let u7 = (55 + 17 * Double(i)/300).rounded()
            let w5 = QuotaWindowSnapshot(kindKey: "5h", label: "5 小时", windowMinutes: 300, usedPercent: u5, remainingPercent: 100 - u5, resetsAt: baseNow + 3600, resetTimeAnomaly: false, sampledAt: t, source: "合成测试样本", slot: "primary")
            let w7 = QuotaWindowSnapshot(kindKey: "7d", label: "周限额", windowMinutes: 10080, usedPercent: u7, remainingPercent: 100 - u7, resetsAt: baseNow + 362880, resetTimeAnomaly: false, sampledAt: t, source: "合成测试样本", slot: "secondary")
            qStore.ingest([QuotaEventSample(product: "codex", accountKey: "demo-only", limitId: "mock-A", limitName: "模拟额度池 A", sampledAt: t, source: "合成测试样本", windows: [w5, w7], limitNotice: nil)], persist: false)
        }
        var wSnap = Snapshot()
        wSnap.quota = qStore.state; wSnap.quotaRevision = qStore.state.revision
        var sampleRec1 = Record(when: Date(timeIntervalSince1970: baseNow), model: "gpt-6.3-astra", tier: "default", effort: "high", duration: 4.2, result: "usage", amount: Usage(["input_tokens": 42000, "cached_input_tokens": 35000, "output_tokens": 1800, "reasoning_output_tokens": 320], "gpt-6.3-astra", "default"), ttft: 0.85, sessionKey: "s-demo01", project: "TokenPulse", source: "桌面", toolCalls: 3, contextWindow: 272000)
        var sampleRec2 = Record(when: Date(timeIntervalSince1970: baseNow - 3600), model: "gpt-6.2-sol", tier: "priority", effort: "medium", duration: 2.1, result: "usage", amount: Usage(["input_tokens": 28000, "cached_input_tokens": 21000, "output_tokens": 1200, "reasoning_output_tokens": 180], "gpt-6.2-sol", "priority"), ttft: 0.42, sessionKey: "s-demo02", project: "TokenPulse", source: "CLI", toolCalls: 1, contextWindow: 272000)
        sampleRec1.quotaPool = qStore.state.activePoolKey
        sampleRec2.quotaPool = qStore.state.activePoolKey
        wSnap.entries = [Entry(sampleRec1, currentCatalog: Catalog.builtIn), Entry(sampleRec2, currentCatalog: Catalog.builtIn)]
        wSnap.day = sampleRec1.amount; wSnap.day += sampleRec2.amount
        wSnap.month = wSnap.day; wSnap.session = sampleRec1.amount
        webModel.snap = wSnap
        webModel.localNames.accounts[wSnap.quota.activePoolKey] = "示例工作区"
        webModel.localNames.threads = ["s-demo01":"优化菜单栏用量显示","s-demo02":"核对本周缓存命中率"]

        let dummyLedger = Ledger(outURL, quotaStore: qStore)
        let dummyFeed = Feed(defaults: suite)
        let dummySync = SyncManager(defaults: suite)
        let dummyAlert = QuotaAlertEngine(defaults: suite, sink: MockNotificationSink())
        let ins = Insights(model: webModel, ledger: dummyLedger, feed: dummyFeed, syncManager: dummySync, alertEngine: dummyAlert)
        var capturedQuota = false
        ins.onReady = {
            guard !capturedQuota else { return }
            capturedQuota = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                ins.captureSnapshot(to: outURL.appendingPathComponent("insights-quota-demo.png")) {
                    ins.open(tab: 0, quotaWindow: nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        ins.captureSnapshot(to: outURL.appendingPathComponent("insights-overview-demo.png")) {
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
        }
        ins.open(tab: 1, quotaWindow: "5h")
        // Keep strong ref during async snapshot
        self.details = ins
    }
}

// Portable preferences are a typed allowlist. Local account labels, paths, notification
// receipts, credentials, imported records and device identities are deliberately absent.
struct PortableSettings:Codable,Equatable {
    var version=1
    var currency:CurrencyCode,theme:AppTheme,numbers:NumberStyle,pricing:PricingMode
    var compact:Bool,reduce:Bool,manual:Bool,fx:Double
    var alerts:QuotaAlertConfig,cache:CacheAnomalyConfig,budget:BudgetConfig,overrides:PricingOverrides
    init(_ m:Model){
        currency=m.currency;theme=m.theme;numbers=m.numberStyle;pricing=m.pricingMode;manual=m.manual;fx=m.fallback
        compact=m.compactPopover;reduce=m.reduceMotion;alerts=m.alertConfig;cache=m.cacheConfig
        budget=m.budgetConfig;budget.projectLimits=nil;overrides=m.market.catalog.overrides
    }
    func validate()throws {
        let rules=alerts
        guard version==1,(1...20).contains(fx),budget.projectLimits==nil,
              budget.validAmounts,
              (60...7200).contains(cache.windowSeconds),(0...1).contains(cache.lowHitThreshold),
              (0...1).contains(cache.highHitThreshold),(0...1_000_000_000).contains(cache.minInputTokens),
              [0,15,30,60].contains(rules.leadMinutes ?? 0),(0...23).contains(rules.quietStartHour),
              (0...23).contains(rules.quietEndHour),rules.thresholds.allSatisfy({(0...100).contains($0)}) else {throw SourceFailure("配置版本或数值无效")}
        let labels=Array(overrides.aliases.keys)+Array(overrides.aliases.values)+Array(overrides.customTables.keys)+overrides.customTables.values.flatMap{$0.keys}
        guard labels.allSatisfy(Feed.validLabel),
              overrides.customTables.values.allSatisfy({$0.values.allSatisfy(Feed.validQuote)}) else {throw SourceFailure("自定义报价无效")}
    }
    func changes(from prior:Self)->String {
        var lines=[String]()
        if theme != prior.theme || numbers != prior.numbers || reduce != prior.reduce || compact != prior.compact {lines.append("外观和数字显示")}
        if currency != prior.currency || manual != prior.manual || fx != prior.fx || pricing != prior.pricing {lines.append("币种、汇率和计价方式 → "+currency.rawValue)}
        if budget != prior.budget {lines.append("日 / 月预算 → $\(budget.dailyBudgetUsd) / $\(budget.monthlyBudgetUsd)")}
        if alerts != prior.alerts {lines.append("提醒规则 → "+(alerts.enabled ? "开启":"关闭"))}
        if cache != prior.cache {lines.append("缓存诊断参数")}
        if overrides != prior.overrides {lines.append("自定义价格和别名")}
        return lines.isEmpty ? "设置完全一致":lines.joined(separator:"\n")
    }
    func apply(_ m:Model,feed:Feed){
        m.theme=theme;m.numberStyle=numbers;m.compactPopover=compact;m.reduceMotion=reduce
        m.manual=manual;m.fallback=fx;m.currency=currency;m.pricingMode=pricing
        var next=budget;next.projectLimits=m.budgetConfig.projectLimits
        m.budgetConfig=next;m.cacheConfig=cache;m.alertConfig=alerts
        feed.restoreOverrides(overrides)
    }
    static func restore(_ next:Self,model m:Model,feed:Feed,verify:()->Bool)throws {
        try next.validate()
        let before=Self(m)
        m.defaults.set(try JSONEncoder().encode(before),forKey:"recovery230")
        guard m.defaults.synchronize() else {throw SourceFailure("无法保存恢复点")}
        next.apply(m,feed:feed)
        if !m.defaults.synchronize() || !verify() {
            before.apply(m,feed:feed);m.defaults.synchronize()
            throw SourceFailure("恢复校验失败，已回滚")
        }
    }
}

extension AppDelegate {
    private func confirm(_ title:String,_ text:String)->Bool {
        let a=NSAlert();a.messageText=title;a.informativeText=text
        a.addButton(withTitle:"确认");a.addButton(withTitle:"取消")
        return a.runModal() == .alertFirstButtonReturn
    }
    private func saveJSON<T:Encodable>(_ value:T,name:String){
        let panel=NSSavePanel();panel.allowedContentTypes=[.json];panel.nameFieldStringValue=name
        guard panel.runModal() == .OK,let url=panel.url else{return}
        do {try JSONEncoder().encode(value).write(to:url,options:.atomic)}catch{NSApp.presentError(error)}
    }
    private func pick(directory:Bool=false)->URL? {
        let p=NSOpenPanel();p.canChooseDirectories=directory;p.canChooseFiles = !directory;p.allowsMultipleSelection=false
        return p.runModal() == .OK ? p.url:nil
    }
    private func note(_ text:String){model.sourceMessage=text;details?.syncSettings()}
    private func applySources(){
        let records=syncManager.records(forLedger:true)
        q.async {
            self.ledger.importedRecords=records
            let s=self.ledger.snapshot(Date())
            DispatchQueue.main.async {self.model.snap=s;self.details?.sync();self.refresh()}
        }
    }
    private func estimate(_ events:[PulseEvent])->(Int,Double,Double,Int) {
        let cal=Calendar.current,now=Date(),start=cal.startOfDay(for:now)
        let month=cal.dateInterval(of:.month,for:now)!.start
        var dayUSD=0.0,monthUSD=0.0,tokens=0,missing=0
        let saved=feed.history.read().days
        for e in events {
            tokens+=e.inputTokens+e.outputTokens
            let r=e.record
            let usd=model.pricingMode == .saved ? PricingHistoryStore.quoteInfo(days:saved,for:r.amount,model:r.model,tier:r.tier,at:e.timestamp,currentCatalog:model.market.catalog,currentQuote:model.market.quote,fallbackFX:model.fallback).usd : model.market.catalog.price(r.amount,model:r.model,tier:r.tier)
            guard let usd else {missing+=1;continue}
            if r.when>=start {dayUSD+=usd}
            if r.when>=month {monthUSD+=usd}
        }
        return (tokens,dayUSD,monthUSD,missing)
    }
    private func previewBatch(_ b:SourceBatch,path:String?)throws {
        let native=model.snap.entries.filter{$0.dev==nil && $0.prod=="codex"}
        syncManager.updateLocal(native,revision:model.snap.revision)
        let (batch,after)=try syncManager.preview(b)
        let prior=estimate(Array(syncManager.importedEvents.values)),next=estimate(Array(after.events.values))
        let before=model.snap
        let day=before.day.usd, month=before.month.usd
        let df=DateFormatter();df.dateFormat="yyyy-MM-dd HH:mm"
        let range=[b.first,b.last].compactMap{$0}.map{df.string(from:Date(timeIntervalSince1970:$0))}.joined(separator:" – ")
        let info="""
        \(range)
        新增 \(batch.added) · 重复或已有 \(batch.duplicates) · 跳过 \(batch.skipped) \(b.reason)
        待核对 \(after.conflicts.count) 条，共 \(after.conflicts.reduce(0){$0+$1.inputTokens+$1.outputTokens}) Token，未计入。
        导入用量 \(prior.0) → \(next.0) Token · 未定价 \(next.3) 条
        \(String(format:"已计价日预算用量 $%.2f → $%.2f\n月预算用量 $%.2f → $%.2f",day,day+next.1-prior.1,month,month+next.2-prior.2))
        同一来源更新时替换上次快照。外部用量不进入官方额度池。
        """
        guard confirm("导入预览 · "+batch.kind,info) else{return}
        try syncManager.accept(b,path:path);applySources();note("已导入 "+b.kind)
    }
    private func scanSource(_ cmd:String,url:URL,auto:Bool=false,key:String="") {
        if sourceBusy {if !auto {note("正在扫描，请稍后重试")};return}
        sourceBusy=true
        let epoch=importEpoch
        let device=syncManager.deviceKey
        sourceQueue.async {
            let result=Result{ () throws ->SourceBatch in
                if cmd=="bundle" {
                    guard let b=try SyncManager.decode(SourceReader.read(url),own:device) else{throw SourceFailure("已跳过本机统计包")}
                    return b
                }
                if cmd=="agy" {return try SourceReader.agy(SourceReader.read(url))}
                return try self.scanner.scan(url,claude:cmd=="claude",force:!auto)
            }
            DispatchQueue.main.async {
                defer{self.sourceBusy=false}
                guard epoch==self.importEpoch else {return}
                do {
                    let b=try result.get()
                    if auto {
                        guard let old=self.syncManager.state.batches[key],!old.paused,key==b.key else{return}
                        if old.events != b.events || old.skipped != b.skipped {try self.syncManager.accept(b,path:url.path,automatic:true);self.applySources()}
                    } else {try self.previewBatch(b,path:url.path)}
                }catch{self.note("已保留原有统计 · "+((error as? SourceFailure)?.localizedDescription ?? "文件损坏或权限不足"))}
            }
        }
    }
    private func exchange(_ only:String?=nil,force:Bool=false){
        let path=syncManager.sharedDirectory
        guard !path.isEmpty,!shareBusy,model.ready else{return}
        let device=syncManager.deviceKey,entries=model.snap.entries,revision=model.snap.revision
        let epoch=shareEpoch
        let write=(force || revision != lastSharedRevision) && model.sourceConfig.codexEnabled && model.snap.errors==0
        let blocked=syncManager.state.ignored.union(syncManager.state.batches.values.filter(\.paused).map(\.key))
        shareBusy=true
        sourceQueue.async {
            let result=Result{ () throws ->SharedFolder.Scan in
                let b=SyncManager.bundle(write ? entries:[],device:device,now:Date().timeIntervalSince1970)
                guard DispatchQueue.main.sync(execute:{ self.shareEpoch==epoch }) else {return SharedFolder.Scan()}
                return try SharedFolder.exchange(directory:URL(fileURLWithPath:path),own:b,write:write,blocked:blocked,only:only)
            }
            DispatchQueue.main.async {
                defer {self.shareBusy=false}
                guard epoch==self.shareEpoch else{return}
                do{
                    var scan=try result.get()
                    if write {self.lastSharedRevision=revision}
                    var changed=false
                    for b in scan.batches {
                        if self.syncManager.state.batches[b.key]?.stamp==b.stamp {continue}
                        do {try self.syncManager.accept(b,automatic:true);changed=true}
                        catch{scan.errors.append(error.localizedDescription)}
                    }
                    if changed {self.applySources()}
                    self.note(scan.errors.isEmpty ? "共享检查完成 · "+Date().formatted(date:.omitted,time:.standard):scan.errors.joined(separator:" · "))
                }catch{self.note("共享目录不可用，保留本机缓存，稍后自动重试")}
            }
        }
    }
    private func pollSources(){
        guard model.ready else{return}
        if !syncManager.sharedDirectory.isEmpty {exchange()}
        let eligible=syncManager.state.batches.values.filter{!$0.paused && ["Claude Code","JSONL"].contains($0.kind)}
        if let b=eligible.sorted(by:{$0.key<$1.key}).dropFirst(sourceIndex % max(1,eligible.count)).first,
           let path=syncManager.state.paths[b.key] {
            sourceIndex+=1;scanSource(b.kind=="JSONL" ? "jsonl":"claude",url:URL(fileURLWithPath:path),auto:true,key:b.key)
        }
    }
    private func manage(_ cmd:String,key:String) {
        do {
            switch cmd {
            case "codex":model.sourceConfig.codexEnabled.toggle()
            case "rescan":
                guard model.sourceConfig.codexEnabled else {note("请先恢复 Codex 扫描");return}
                q.async {
                    let changes=self.ledger.scan(force:true)
                    let s=self.ledger.snapshot(Date())
                    DispatchQueue.main.async {
                        _=self.alertEngine.processUpdates(changes,now:Date().timeIntervalSince1970,history:s.quota.history)
                        self.model.snap=s;self.details?.sync();self.note("已检查 Codex 日志 · "+String(s.readableFiles)+" 个文件")
                    }
                }
            case "bundle","jsonl","agy","claude":
                guard let url=cmd=="claude" ? ExternalSourceScanner.claudeRoot:pick() else{return}
                scanSource(cmd,url:url)
            case "pause","remove","undo":
                if cmd=="undo" && syncManager.state.undo[key]==nil {return}
                if cmd != "pause" && !confirm(cmd=="undo" ? "撤销该来源最近一次导入？":"移除此来源的本机缓存？","保留原文件和其他设备的数据。"){return}
                importEpoch+=1;shareEpoch+=1
                try syncManager.change(key,action:cmd);applySources();note("本机来源已更新")
            case "retry":
                if let path=syncManager.state.paths[key],let b=syncManager.state.batches[key] {
                    let type=b.kind=="JSONL" ? "jsonl":b.kind=="Claude Code" ? "claude":b.kind.hasPrefix("Antigravity") ? "agy":"bundle"
                    scanSource(type,url:URL(fileURLWithPath:path))
                }else if !syncManager.sharedDirectory.isEmpty {exchange(key)}
                else {manage("bundle",key:"")}
            case "share":
                if syncManager.sharedDirectory.isEmpty {
                    guard let url=pick(directory:true),confirm("使用这个共享目录？","每 30 秒检查其他设备 v2 统计包并合并。只发布本机 Codex 匿名统计，不发布项目名称或会话正文。其他使用该文件夹的人可以读取统计。") else{return}
                    shareEpoch+=1;syncManager.sharedDirectory=url.path;exchange(force:true)
                }else {shareEpoch+=1;syncManager.sharedDirectory="";note("已停止共享，保留已导入记录")}
            case "syncNow":exchange(force:true)
            case "priceAccept","priceRevert":
                guard let candidate=cmd=="priceAccept" ? feed.market.pending:feed.market.previous else{return}
                var usd=0.0,priced=0,old=0.0
                var next=candidate;next.overrides=feed.market.catalog.overrides
                for e in model.snap.entries where e.r=="usage" {
                    let u=Usage(["input_tokens":e.i,"cached_input_tokens":e.c,"cache_write_input_tokens":e.w,"output_tokens":e.o],e.m,e.s)
                    old+=feed.market.catalog.price(u,model:e.m,tier:e.s) ?? 0
                    if let fee=next.price(u,model:e.m,tier:e.s){usd+=fee;priced+=1}
                }
                if confirm("改用 "+candidate.versionLabel+"？",String(format:"按当前价重算全部已计价用量 $%.2f → $%.2f，更新后可计价 %d 条。保留手动价与历史快照。",old,usd,priced)){feed.confirm(candidate)}
            case "backup":
                let cfg=PortableSettings(model);try cfg.validate();saveJSON(cfg,name:"TokenPulse-settings.json")
            case "restore","revert":
                let bytes:Data
                if cmd=="restore" {guard let url=pick() else{return};bytes=try SourceReader.read(url)}
                else {guard let data=model.defaults.data(forKey:"recovery230") else{throw SourceFailure("暂无恢复点")};bytes=data}
                guard bytes.count<2_000_000 else {throw SourceFailure("配置文件过大")}
                let cfg=try JSONDecoder().decode(PortableSettings.self,from:bytes)
                try cfg.validate()
                guard confirm("恢复配置预览",cfg.changes(from:PortableSettings(model))+"\n保留本机身份、项目预算、数据源及历史。") else{return}
                try PortableSettings.restore(cfg,model:model,feed:feed){PortableSettings(self.model)==cfg}
                note("配置已恢复")
            default:return
            }
            details?.syncSettings()
        }catch {note((error as? SourceFailure)?.localizedDescription ?? "文件或设置无效，已保留上次结果")}
    }
}

@main struct TokenPulse {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
