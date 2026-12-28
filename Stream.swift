import Foundation
import SQLite3

struct Rate: Equatable {
    var value = 0.0, stamp = 0.0, calibrated = false, available = true
    var mode = "等待输出"
    var isAggregate = true
    var reconnectCount = 0
}

final class Stream {
    let root: URL
    private let defaults: UserDefaults
    var path = ""
    var inode: UInt64 = 0
    var lastDiscovery = 0.0
    var reconnectCount = 0
    var factor: Double?
    var previous = 0.0, arrived = 0.0, speed = 0.0, calibrationTime = 0.0

    init(_ root: URL, defaults: UserDefaults = .standard) {
        self.root = root
        self.defaults = defaults
        self.factor = defaults.object(forKey: "ratio") as? Double
    }

    func discoverDB(force: Bool = false, now: Double) {
        if !force && !path.isEmpty && (now - lastDiscovery) < 5.0 { return }
        lastDiscovery = now
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        let candidates = files.filter { $0.hasPrefix("logs_") && $0.hasSuffix(".sqlite") }
            .sorted { $0.localizedStandardCompare($1) == .orderedDescending }
        guard let file = candidates.first else {
            if !path.isEmpty { path = ""; inode = 0 }
            return
        }
        let nextPath = root.appendingPathComponent(file).path
        let nextInode = (try? fm.attributesOfItem(atPath: nextPath)[.systemFileNumber] as? UInt64) ?? 0
        if nextPath != path || (inode != 0 && nextInode != 0 && nextInode != inode) {
            if !path.isEmpty { reconnectCount += 1 }
            path = nextPath
            inode = nextInode
        }
    }

    func times(_ db: OpaquePointer, from: Double, to: Double) -> [Double] {
        var stmt: OpaquePointer?
        let query = """
        SELECT ts, ts_nanos FROM logs WHERE ts BETWEEN ? AND ?
        AND target='codex_app_server::outgoing_message'
        AND feedback_log_body LIKE 'app-server event: item/agentMessage/delta %'
        ORDER BY ts, ts_nanos, id
        """
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(from)); sqlite3_bind_int64(stmt, 2, Int64(to))
        var values = [Double]()
        while sqlite3_step(stmt) == SQLITE_ROW {
            let t = sqlite3_column_double(stmt, 0) + sqlite3_column_double(stmt, 1) * 1e-9
            if t >= from && t <= to { values.append(t) }
        }
        return values
    }

    // Use only final answers whose stream boundaries match recorded usage.
    func calibrate(_ db: OpaquePointer, _ ledger: Ledger) {
        let examples = ledger.files.values.flatMap { $0.samples }.sorted { $0.end > $1.end }.prefix(16)
        var ratios = [Double]()
        for e in examples {
            let ts = times(db, from: max(e.start, e.end - 180), to: e.end + 0.08)
            guard let end = ts.last, abs(e.end - end) < 0.45, ts.count >= 50 else { continue }
            let ratio = Double(e.tokens) / Double(ts.count)
            if ratio >= 0.8 && ratio <= 2.4 { ratios.append(ratio) }
            if ratios.count >= 5 { break }
        }
        if !ratios.isEmpty {
            factor = ratios.sorted()[ratios.count / 2]
            defaults.set(factor, forKey: "ratio")
        }
    }

    static func validDuration(ms: Double, elapsed: Double, visibleTokens: Int) -> Double? {
        let seconds = ms / 1000
        guard seconds.isFinite, seconds >= 0.5, visibleTokens >= 20, elapsed >= seconds,
              !(visibleTokens >= 500 && seconds < 1.5 && seconds < elapsed * 0.06) else { return nil }
        return seconds
    }

    func consume(_ values: [Double], _ now: Double) {
        guard let last = values.last, last > previous, now - last < 12 else { return }
        let slice = values.suffix(whileCloseTo: last)
        guard slice.count >= 3, let first = slice.first else { return }
        // Ignore very short bursts (e.g. buffered text delivered as a single flush).
        guard last - first >= 0.35, last - first > 0.001 * Double(slice.count) else { return }
        previous = last; arrived = now
        speed = Double(slice.count - 1) * (factor ?? 1.35) / max(0.42, last - first)
    }

    func read(_ ledger: Ledger, _ s: Snapshot, now: Double) -> Rate {
        var r = Rate()
        r.reconnectCount = reconnectCount
        var db: OpaquePointer?
        discoverDB(force: path.isEmpty || !FileManager.default.fileExists(atPath: path), now: now)
        defer { if let db { sqlite3_close(db) } }
        var opened = false
        if !path.isEmpty, sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db {
            opened = true
            sqlite3_busy_timeout(db, 30)
            if now - calibrationTime > 15 {
                calibrate(db, ledger); calibrationTime = now
            }
            consume(times(db, from: now - 14, to: now), now)
            r.calibrated = factor != nil
        } else {
            // Retry discovery on failure in case SQLite DB rotated
            discoverDB(force: true, now: now)
            if !path.isEmpty, sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db {
                opened = true
                sqlite3_busy_timeout(db, 30)
                consume(times(db, from: now - 14, to: now), now)
                r.calibrated = factor != nil
            }
        }
        r.available = opened
        r.reconnectCount = reconnectCount
        if now >= arrived && now >= previous && now - arrived < 3.5 && now - previous < 12 {
            // Stream events are aggregate across all concurrent local sessions; never attribute to a single session!
            r.value = speed; r.stamp = previous; r.mode = r.calibrated ? "本机合计流式估速" : "本机流式估速 · 未校准"; r.isAggregate = true
        } else if (0..<6).contains(now - s.updated.timeIntervalSince1970) && s.recentRate > 0 {
            r.value = s.recentRate; r.stamp = s.updated.timeIntervalSince1970; r.mode = "上一步均速 · 含等待"; r.isAggregate = false
        } else if !r.available {
            r.mode = "流日志不可用"
        }
        return r
    }
}

extension Array where Element == Double {
    func suffix(whileCloseTo end: Double) -> ArraySlice<Double> {
        var i = count
        while i > 0 && end - self[i - 1] <= 2.0 {
            if i < count && self[i] - self[i - 1] > 0.85 { break }
            i -= 1
        }
        return self[i...]
    }
}
