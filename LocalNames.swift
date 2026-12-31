import Foundation
import SQLite3

// Presentation metadata never enters the ledger, export snapshots, diagnostics or sync bundles.
struct LocalNames: Encodable, Equatable {
    var threads = [String:String]()
    var projects = [String:String]()
    var subtitles = [String:String]()
    var accounts = [String:String]()

    static func label(_ s: String?) -> String {
        String((s ?? "").split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator:" ").prefix(120))
    }

    private static func read(_ db: OpaquePointer, _ sql: String, _ visit: ([String]) -> Void) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            visit((0..<sqlite3_column_count(stmt)).map { i in
                sqlite3_column_text(stmt, i).map { String(cString:$0) } ?? ""
            })
        }
    }

    static func load(root: URL, sessions: Set<String>) -> LocalNames {
        var names = LocalNames()
        guard !sessions.isEmpty else { return names }
        // The title field in some Codex versions contains the entire first message.
        // Use only explicit display names and the sidebar name index.
        struct IndexRow: Decodable { let id: String, thread_name: String }
        let index = root.appendingPathComponent("session_index.jsonl")
        if let data = try? Data(contentsOf:index, options:.mappedIfSafe) {
            let decoder = JSONDecoder()
            for line in data.split(separator:0x0a) where line.count < 16384 {
                guard let row = try? decoder.decode(IndexRow.self, from:Data(line)) else { continue }
                let key = anonKey(row.id,prefix:"s")
                if sessions.contains(key) { names.threads[key] = label(row.thread_name) }
            }
        }
        let files = (try? FileManager.default.contentsOfDirectory(atPath:root.path)) ?? []
        guard let file = files.filter({ $0.hasPrefix("state_") && $0.hasSuffix(".sqlite") })
            .max(by: { $0.localizedStandardCompare($1) == .orderedAscending }) else { return names }
        var opened: OpaquePointer?
        defer { if let opened { sqlite3_close(opened) } }
        guard sqlite3_open_v2(root.appendingPathComponent(file).path, &opened, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db = opened else { return names }
        sqlite3_busy_timeout(db, 100)
        var projects = [String:String](), roots = [(String,String)]()
        read(db, "SELECT id, name FROM projects") { projects[$0[0]] = label($0[1]) }
        read(db, "SELECT project_id, path FROM project_roots ORDER BY length(path) DESC") { row in
            if let name = projects[row[0]], !name.isEmpty, row[1].hasPrefix("/") {
                roots.append((URL(fileURLWithPath:row[1]).standardizedFileURL.path, name))
            }
        }
        var children = [String:String]()
        read(db,"SELECT child_thread_id, parent_thread_id FROM thread_spawn_edges") { row in
            children[anonKey(row[0],prefix:"s")] = anonKey(row[1],prefix:"s")
        }
        var columns = Set<String>()
        read(db, "PRAGMA table_info(threads)") { columns.insert($0[1]) }
        let select = ["id","name","cwd","project_id","agent_nickname"].map { columns.contains($0) ? $0 : "NULL" }.joined(separator:",")
        var independent = [String:[String]](), dates = [String:String](), agents = [String:String]()
        read(db, "SELECT \(select) FROM threads ORDER BY " + (columns.contains("updated_at") ? "updated_at DESC" : "id")) { row in
            let sid = anonKey(row[0],prefix:"s")
            guard sessions.contains(sid) else { return }
            let title = label(row[1]), nickname = label(row[4])
            if !title.isEmpty { names.threads[sid] = title }
            if !nickname.isEmpty { agents[sid] = nickname }
            guard row[2].hasPrefix("/") else { return }
            let url = URL(fileURLWithPath:row[2]).standardizedFileURL
            let path = url.path, pk = anonKey(path,prefix:"p")
            if let project = projects[row[3]] ?? roots.first(where:{ path == $0.0 || path.hasPrefix($0.0 + "/") })?.1,
               !project.isEmpty {
                names.projects[pk] = project
                if url.lastPathComponent != project { names.subtitles[pk] = url.lastPathComponent }
            } else if path.range(of:#"/Documents/Codex/\d{4}-\d{2}-\d{2}/[^/]+$"#,options:.regularExpression) != nil {
                dates[pk] = url.deletingLastPathComponent().lastPathComponent
                if nickname.isEmpty, children[sid] == nil, let name = names.threads[sid], !name.isEmpty {
                    independent[pk,default:[]].append(name)
                }
            }
        }
        for (pk,date) in dates where names.projects[pk] == nil {
            let list = independent[pk] ?? []
            names.projects[pk] = list.first ?? "独立对话"
            names.subtitles[pk] = (list.count > 1 ? "共 \(list.count) 个对话" : "独立对话") + " · " + date
        }
        for sid in sessions where names.threads[sid]?.isEmpty != false {
            var cursor = sid, visited = Set<String>()
            while let parent = children[cursor], visited.insert(cursor).inserted {
                cursor = parent
                if let title = names.threads[parent], !title.isEmpty, children[parent] == nil {
                    names.threads[sid] = title + " ↳ " + (agents[sid] ?? "子任务")
                    break
                }
            }
            if names.threads[sid] == nil, let agent = agents[sid] { names.threads[sid] = "子任务 · " + agent }
        }
        return names
    }
}

enum CodexDisplayAccount {
    // Require a workspace ID match. Never attach the current login to an unrelated historical pool.
    static func match(_ result: [String:Any], pools: [QuotaPoolSnapshot]) -> [String:String] {
        guard let routing = result["workspaceRouting"] as? [String:Any],
              let id = routing["chatgptAccountId"] as? String, !id.isEmpty,
              let account = result["account"] as? [String:Any], account["type"] as? String == "chatgpt" else { return [:] }
        var parts = [String]()
        let workspace = LocalNames.label(account["workspaceName"] as? String)
        if !workspace.isEmpty && !workspace.contains("@") { parts.append(workspace) }
        if let email = account["email"] as? String {
            let split = email.split(separator:"@")
            if split.count == 2 {
                parts.append(String(split[0].prefix(min(3, max(1,split[0].count-2)))) + "•••@" + String(split[1].prefix(48)))
            }
        }
        guard !parts.isEmpty else { return [:] }
        var map = [String:String]()
        for p in pools where p.product == "codex" && p.accountConfirmed &&
            p.poolKey == QuotaStore.poolKey(product:p.product,accountKey:id,limitId:p.limitId) {
            map[p.poolKey] = parts.joined(separator:" · ")
        }
        return map
    }

    // Query only the matched account's expired windows. Other devices, historical
    // workspaces and active windows must not be overwritten by this response.
    static func refreshedSample(_ result:Fields, for pool:QuotaPoolSnapshot, accountID:String,
                                at time:Double) -> QuotaEventSample? {
        guard pool.product=="codex",pool.accountConfirmed,!accountID.isEmpty,
              pool.poolKey==QuotaStore.poolKey(product:"codex",accountKey:accountID,limitId:pool.limitId),
              result["accountId"] as? String==accountID else {return nil}
        let buckets=result["rateLimitsByLimitId"] as? Fields
        guard let bucket=(buckets?[pool.limitId] as? Fields) ?? (result["rateLimits"] as? Fields),
              bucket["limitId"] as? String==pool.limitId else {return nil}
        var windows=[QuotaWindowSnapshot]()
        for slot in ["primary","secondary"] {
            guard let item=bucket[slot] as? Fields,
                  let minutes=integerValue(item["windowDurationMins"]),
                  let used=numberValue(item["usedPercent"]) else {continue}
            var fields:Fields=["window_minutes":minutes,"used_percent":used]
            fields["resets_at"]=item["resetsAt"]
            guard let w=QuotaWindowSnapshot.parse(fields,slot:slot,sampledAt:time,source:"Codex 额度查询"),
                  !w.resetTimeAnomaly,["5h","7d"].contains(w.kindKey),
                  let old=pool.windows[w.kindKey],old.needsCheck(at:time),
                  !windows.contains(where:{$0.kindKey==w.kindKey}) else {continue}
            if let reset=w.resetsAt {
                guard reset>time,reset-time<=Double(minutes)*60+1 else {continue}
            } else if used != 0 {continue}
            windows.append(w)
        }
        guard !windows.isEmpty else {return nil}
        // A percentage alone does not confirm that the account can submit work.
        let allowed=result["ordinaryUsageAllowed"] as? Bool
        let blocked=allowed == false || bucket["spendControlReached"] as? Bool == true ||
            !(bucket["rateLimitReachedType"] as? String ?? "").isEmpty
        if blocked || allowed == nil {
            for i in windows.indices {
                let old=pool.windows[windows[i].kindKey]
                windows[i].pendingReset=old?.pendingReset ?? old?.resetsAt
                windows[i].accessBlocked=blocked ? true : nil
            }
        }
        return QuotaEventSample(product:"codex",accountKey:accountID,limitId:pool.limitId,
            limitName:nil,sampledAt:time,source:"Codex 额度查询",windows:windows,limitNotice:nil)
    }

    static func read(pools:[QuotaPoolSnapshot]) -> [String:String] {
        query(pools:pools,expired:nil).names
    }

    static func readExpired(_ pool:QuotaPoolSnapshot) -> QuotaEventSample? {
        query(pools:[],expired:pool).sample
    }

    // A short-lived local stdio client. No socket listener, token request or login change.
    private static func query(pools:[QuotaPoolSnapshot],expired:QuotaPoolSnapshot?) -> (names:[String:String],sample:QuotaEventSample?) {
        var workspaceID=""
        let locations = ["/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
                         "/Applications/Codex.app/Contents/Resources/codex"]
        guard let path = locations.first(where:FileManager.default.isExecutableFile(atPath:)) else { return ([:],nil) }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath:path)
        process.arguments = ["app-server","--listen","stdio://"]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        var env = ProcessInfo.processInfo.environment
        env["CODEX_HOME"] = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
        process.environment = env
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return ([:],nil) }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline:.now()+8,execute:timeout)
        defer {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            process.waitUntilExit()
            timeout.cancel()
        }
        func send(_ payload: [String:Any]) throws {
            var data = try JSONSerialization.data(withJSONObject:payload)
            data.append(10)
            try input.fileHandleForWriting.write(contentsOf:data)
        }
        do {
            try send(["id":1,"method":"initialize","params":["clientInfo":["name":"tokenpulse","title":"TokenPulse","version":"2.3.6"],"capabilities":["experimentalApi":true]]])
            var pending = Data(), bytes = 0
            while bytes < 262144 {
                let chunk = output.fileHandleForReading.availableData
                guard !chunk.isEmpty else { break }
                bytes += chunk.count; pending.append(chunk)
                while let end = pending.firstIndex(of:10) {
                    let line = pending[..<end]
                    pending.removeSubrange(...end)
                    guard let message = try JSONSerialization.jsonObject(with:line) as? [String:Any],
                          let id = message["id"] as? Int else { continue }
                    guard let result = message["result"] as? [String:Any] else { return ([:],nil) }
                    if id == 1 {
                        try send(["method":"initialized"])
                        try send(["id":2,"method":"account/read","params":["refreshToken":false]])
                    } else if id == 2 {
                        guard let pool=expired else {return (match(result,pools:pools),nil)}
                        guard let account=result["account"] as? Fields,account["type"] as? String=="chatgpt",
                              let routing=result["workspaceRouting"] as? Fields,
                              let key=routing["chatgptAccountId"] as? String,!key.isEmpty,
                              pool.poolKey==QuotaStore.poolKey(product:"codex",accountKey:key,limitId:pool.limitId)
                        else {return ([:],nil)}
                        workspaceID=key
                        try send(["id":3,"method":"account/rateLimits/read","params":["excludeResetCreditDetails":true]])
                    } else if id==3,let pool=expired {
                        return ([:],refreshedSample(result,for:pool,accountID:workspaceID,at:Date().timeIntervalSince1970))
                    }
                }
            }
        } catch { return ([:],nil) }
        return ([:],nil)
    }
}
