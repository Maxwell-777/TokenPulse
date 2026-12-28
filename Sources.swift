import Foundation
import CryptoKit

struct SourceFailure: LocalizedError {
    let errorDescription: String?
    init(_ text:String) { errorDescription = text }
}

enum EventID {
    private static let hex=Array("0123456789abcdef".utf8)
    static func hash(_ fields: String...) -> String {
        // Length framing prevents ambiguous keys even when field values contain separators.
        let bytes = fields.map { "\($0.utf8.count):\($0)" }.joined()
        var result=[UInt8](); result.reserveCapacity(64)
        for d in SHA256.hash(data: Data(bytes.utf8)) {
            result.append(hex[Int(d >> 4)]);result.append(hex[Int(d & 15)])
        }
        return String(decoding:result,as:UTF8.self)
    }

    static func local(_ e: Entry) -> String {
        if !e.sid.isEmpty, !e.tid.isEmpty, let step=e.step {
            return hash(e.prod,e.sid,e.tid,String(step),e.r,e.ridEvidence=="direct" ? e.rid:"")
        }
        return hash(e.prod,e.sid,e.tid,String(e.t),e.r,e.m,e.s,String(e.i),String(e.c),String(e.o),
                    e.ridEvidence == "nearby" ? "" : e.rid)
    }
    static func token(_ raw:String, _ prefix:String) -> String {
        raw.isEmpty ? "" : prefix+"-"+hash(prefix,raw).prefix(24)
    }
    static func label(_ input:String, fallback:String="未知") -> String {
        guard !input.isEmpty, input.count<=128, !input.hasPrefix("sk-"),
              input.allSatisfy({ $0.isLetter || $0.isNumber || "-._: ()".contains($0) }) else {return fallback}
        return input
    }
}

struct PulseSyncBundle: Codable, Equatable {
    var schemaVersion = 2
    var deviceKey: String
    var exportedAt: Double
    var events: [PulseEvent]
}

extension PulseEvent {
    func valid(now:Double) -> Bool {
        timestamp > 0 && timestamp <= now && !eventHash.isEmpty && eventHash.count<=256 &&
        [inputTokens,cachedTokens,cacheWriteTokens,outputTokens,reasoningTokens,retries ?? 0].allSatisfy { (0...1_000_000_000).contains($0) } &&
        cachedTokens+cacheWriteTokens<=inputTokens && reasoningTokens<=outputTokens &&
        [duration,ttft ?? 0, stream ?? 0].allSatisfy { $0.isFinite && (0...864000).contains($0) }
    }
    var record:Record {
        let row=["input_tokens":inputTokens,"cached_input_tokens":cachedTokens,"cache_write_input_tokens":cacheWriteTokens,
                 "output_tokens":outputTokens,"reasoning_output_tokens":reasoningTokens]
        // Preserve metered failures in the same form as other usage with an error status.
        let metered = inputTokens > 0 || outputTokens > 0
        var r=Record(when:Date(timeIntervalSince1970:timestamp),model:model,tier:tier,effort:"",duration:duration,
                     result:metered ? "usage" : result,amount:Usage(row,model,tier))
        r.sessionKey=sessionKey;r.project=project;r.projectKey=project;r.source=source;r.product=product
        r.deviceKey=originDevice ?? "local";r.turnId=turn ?? "";r.parentSessionKey=parent ?? "";r.eventID=eventHash
        r.requestId=request ?? "";r.ridEvidence=ridEvidence;r.responseModel=response ?? "";r.evidence=evidence
        r.status = metered && result != "usage" ? result : status
        if r.status == "failed" { r.status = "error" }
        r.retries=retries;r.step=step;r.ttft=ttft;r.streamSeconds=stream
        return r
    }

    mutating func normalize(origin:String?, legacy:Bool=false, custom:Bool=false) {
        originDevice=origin
        product = custom ? "custom" : (["codex","claude","agy","custom"].contains(product) ? product : "unknown")
        model=EventID.label(model,fallback:"未知模型"); tier=EventID.label(tier)
        source=["桌面","CLI","其他","未知","IDE","acp","antigravity","Antigravity","Claude Code","JSONL"].contains(source) ? source : "其他"
        result=["usage","retry","stop","error","rate_limit","unknown"].contains(result) ? result : "unknown"
        if !["direct","id","nearby"].contains(evidence ?? "") {evidence=nil}
        if !["direct","id","nearby"].contains(ridEvidence ?? "") {ridEvidence=nil}
        response=EventID.label(response ?? "",fallback:"")
        if !["success","error","record","recorded","unknown","ok","failed"].contains(status ?? "") {status=nil}
        if legacy || custom || eventHash.count != 64 || !eventHash.allSatisfy(\.isHexDigit) {
            eventHash=EventID.hash(legacy ? "legacy" : product,eventHash)
        }
        if legacy { uncertain=true;turn=nil;request=nil;ridEvidence=nil;step=nil }
        sessionKey=EventID.token(sessionKey,"s");turn=EventID.token(turn ?? "","t")
        parent=EventID.token(parent ?? "","s");request=EventID.token(request ?? "","r")
        project=EventID.token(project,"p")
    }
}

struct SourceBatch: Codable,Equatable {
    var key:String, kind:String, stamp:Double, events:[PulseEvent]
    var skipped=0, reason="", paused=false, added=0, duplicates=0
    var synced=Date().timeIntervalSince1970
    // Transient scanner state. Never replace a longer snapshot with a partial write.
    var incompleteTail:Bool?
    var first:Double? {events.lazy.map(\.timestamp).min()}
    var last:Double? {events.lazy.map(\.timestamp).max()}
}

struct SourceRow:Encodable {
    var key:String,kind:String,paused:Bool,synced:Double,first:Double?,last:Double?
    var count:Int,added:Int,duplicates:Int,skipped:Int,reason:String
    var canUndo:Bool
    init(_ b:SourceBatch, canUndo:Bool) {
        self.canUndo=canUndo
        key=b.key;kind=b.kind;paused=b.paused;synced=b.synced;first=b.first;last=b.last
        count=b.events.count;added=b.added;duplicates=b.duplicates;skipped=b.skipped;reason=b.reason
    }
}

struct ImportStore:Codable {
    var batches=[String:SourceBatch]()
    var undo=[String:SourceBatch]()
    var ignored=Set<String>()
    var paths=[String:String]() // local only; never in published snapshots or settings exports
    var undoPaths:[String:String]? // optional for pre-2.3.3 caches
    var migrated=false
}

struct MergeResult {
    var events=[String:PulseEvent]()
    var conflicts=[PulseEvent]()
    var duplicateCount=0
    var peers=[String:[String]]()
    init(_ batches:[String:SourceBatch], local:[String:Entry]) {
        var uncertain=[String:String]()
        for key in batches.keys.sorted() {
            for e in batches[key]!.events {
                if let row=local[e.eventHash] {
                    // Request IDs are anonymized again on import. Compare like-for-like metering fields.
                    if row.i != e.inputTokens || row.o != e.outputTokens || row.c != e.cachedTokens ||
                        row.w != e.cacheWriteTokens || row.a != e.reasoningTokens ||
                        EventID.label(row.m) != e.model || EventID.label(row.s) != e.tier || row.t != e.timestamp {
                        conflicts.append(e)
                    } else { duplicateCount+=1 }
                    continue
                }
                if let other=events[e.eventHash] {
                    if other.inputTokens != e.inputTokens || other.outputTokens != e.outputTokens ||
                        other.cachedTokens != e.cachedTokens || other.cacheWriteTokens != e.cacheWriteTokens ||
                        other.reasoningTokens != e.reasoningTokens || other.model != e.model ||
                        other.tier != e.tier || other.timestamp != e.timestamp ||
                        (other.request != e.request && other.ridEvidence=="direct" && e.ridEvidence=="direct") {
                        conflicts.append(e)
                    } else {
                        duplicateCount+=1
                        if let peer=e.originDevice,peer != other.originDevice,peers[e.eventHash]?.contains(peer) != true {
                            peers[e.eventHash,default:[]].append(peer)
                        }
                    }
                    continue
                }
                if e.uncertain==true {
                    let k=EventID.hash(e.product,String(e.timestamp),e.model,String(e.inputTokens),String(e.outputTokens))
                    if let origin=uncertain[k],origin != key || batches[key]?.kind != "旧包 v1" {conflicts.append(e);continue}
                    uncertain[k]=key
                }
                events[e.eventHash]=e
            }
        }
    }
}

final class SyncManager {
    private let defaults:UserDefaults
    private let file:URL
    private(set) var state=ImportStore()
    private(set) var result=MergeResult([:],local:[:])
    private var local=[String:Entry]()
    private var localRevision:Int?
    private(set) var issue=""
    let deviceKey:String
    var importedEvents:[String:PulseEvent] {result.events}
    var sharedDirectory:String { didSet {defaults.set(sharedDirectory,forKey:"share230")} }
    var rows:[SourceRow] { state.batches.values.sorted{$0.key<$1.key}.map { SourceRow($0,canUndo:state.undo[$0.key] != nil) } }

    init(defaults:UserDefaults = .standard, root:URL?=nil) {
        self.defaults=defaults
        let identity="tokenpulse_device_anon_key_v1"
        let key=defaults.string(forKey:identity) ?? EventID.token(UUID().uuidString,"dev")
        deviceKey=key;defaults.set(key,forKey:identity)
        sharedDirectory=defaults.string(forKey:"share230") ?? ""
        let fm=FileManager.default
        let base=root ?? (defaults === UserDefaults.standard
                          ? fm.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent(Bundle.main.bundleIdentifier ?? "local.tokenpulse.TokenPulse")
                          : fm.temporaryDirectory.appendingPathComponent("tp-"+EventID.hash(key)))
        file=base.appendingPathComponent("imports-v2.json")
        do {
            try fm.createDirectory(at:base,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            if fm.fileExists(atPath:file.path) {
                do { state=try JSONDecoder().decode(ImportStore.self,from:Data(contentsOf:file)) }
                catch {
                    state=try JSONDecoder().decode(ImportStore.self,from:Data(contentsOf:file.appendingPathExtension("bak")))
                    issue="上次存储异常，已读取备份"
                    try Data(contentsOf:file).write(to:file.appendingPathExtension("damaged"),options:.atomic)
                    try JSONEncoder().encode(state).write(to:file,options:.atomic)
                }
            } else if let d=defaults.data(forKey:"tokenpulse_imported_events_v1") {
                let old=try JSONDecoder().decode([String:PulseEvent].self,from:d)
                var next=state
                for (id,events) in Dictionary(grouping:old.values,by:{$0.originDevice ?? "unknown"}) {
                    let k=EventID.token(id,"v1")
                    let safe=events.filter{$0.valid(now:Date().timeIntervalSince1970)}.map{ raw -> PulseEvent in
                        var e=raw;e.normalize(origin:k,legacy:true);return e
                    }
                    next.batches[k]=SourceBatch(key:k,kind:"旧包 v1",stamp:0,events:safe,reason:"缺失轮次保持未知",added:safe.count)
                }
                next.migrated=true;try persist(next)
            }
            result=MergeResult(state.batches,local:local)
        }catch {issue="导入库无法读取，已保留原文件";locked=true;sharedDirectory=""}
    }
    private var locked=false
    private func persist(_ next:ImportStore, removing:Bool=false) throws {
        guard !locked else {throw SourceFailure(issue)}
        let bytes=try JSONEncoder().encode(next)
        if removing {
            // Rebuild recovery data from the surviving sources, including their undo versions.
            let damaged=file.appendingPathExtension("damaged")
            if FileManager.default.fileExists(atPath:damaged.path) { try FileManager.default.removeItem(at:damaged) }
            try bytes.write(to:file.appendingPathExtension("bak"),options:.atomic)
            defaults.removeObject(forKey:"tokenpulse_imported_events_v1")
        } else if FileManager.default.fileExists(atPath:file.path) {
            try Data(contentsOf:file).write(to:file.appendingPathExtension("bak"),options:.atomic)
        }
        try bytes.write(to:file,options:.atomic)
        state=next;result=MergeResult(next.batches,local:local)
    }
    func updateLocal(_ entries:[Entry], revision:Int?=nil) {
        if let revision, localRevision==revision {return}
        localRevision=revision
        local.removeAll(keepingCapacity:true)
        for row in entries where row.dev==nil && row.prod=="codex" {
            local[EventID.local(row)]=row
        }
        result=MergeResult(state.batches,local:local)
    }
    static func bundle(_ entries:[Entry],device:String,now:Double) -> PulseSyncBundle {
        var seen=Set<String>(), events=[PulseEvent]()
        for e in entries where e.dev==nil && e.prod=="codex" {
            let hash=EventID.local(e)
            var v=PulseEvent(eventHash:hash,product:e.prod,timestamp:e.t,model:EventID.label(e.m),tier:EventID.label(e.s),
                             inputTokens:e.i,cachedTokens:e.c,cacheWriteTokens:e.w,outputTokens:e.o,reasoningTokens:e.a,
                             duration:e.d,result:e.r,sessionKey:EventID.token(e.sid,"s"),
                             project:EventID.token(e.pk ?? e.proj,"p"),source:["CLI","桌面","未知"].contains(e.src) ? e.src : "其他")
            v.turn=EventID.token(e.tid,"t");v.parent=EventID.token(e.psid,"s");v.request=EventID.token(e.rid,"r")
            v.response=EventID.label(e.rm,fallback:"");v.ridEvidence=e.ridEvidence;v.evidence=e.evidence
            v.step=e.step;v.stream=e.streamSeconds;v.ttft=e.tt
            v.uncertain=e.step==nil && e.ridEvidence != "direct" && e.rid.isEmpty
            if !seen.insert(hash).inserted {v.uncertain=true;v.eventHash=EventID.hash(hash,"collision",String(events.count))}
            events.append(v)
        }
        return PulseSyncBundle(deviceKey:device,exportedAt:now,events:events)
    }
    func makeBundle(from entries:[Entry],now:Double=Date().timeIntervalSince1970) -> PulseSyncBundle {
        Self.bundle(entries,device:deviceKey,now:now)
    }

    static func decode(_ data:Data, own:String, now:Double=Date().timeIntervalSince1970) throws -> SourceBatch? {
        guard data.count<=128*1024*1024 else{throw SourceFailure("统计包超过 128 MiB")}
        struct Version:Decodable {let schemaVersion:Int}
        guard [1,2].contains(try JSONDecoder().decode(Version.self,from:data).schemaVersion) else {throw SourceFailure("仅支持 TokenPulse v1 和 v2")}
        let b=try JSONDecoder().decode(PulseSyncBundle.self,from:data)
        guard [1,2].contains(b.schemaVersion), !b.deviceKey.isEmpty,b.exportedAt<=now+300,b.exportedAt>0,b.events.count<=250000 else {throw SourceFailure("统计包版本、时间或大小不兼容")}
        if b.deviceKey==own{return nil}
        let legacy=b.schemaVersion==1
        let id=EventID.token(b.deviceKey,legacy ? "v1":"dev")
        var batch=SourceBatch(key:id,kind:legacy ? "旧包 v1":"设备 v2",stamp:b.exportedAt,events:[])
        for var e in b.events {
            guard e.valid(now:now) else {throw SourceFailure("包含无效时间或用量，保留上次结果")}
            e.normalize(origin:id,legacy:legacy)
            batch.events.append(e)
        }
        return batch
    }

    func preview(_ b:SourceBatch) throws -> (SourceBatch,MergeResult) {
        var next=state.batches, batch=b
        if b.events.isEmpty && b.skipped>0 {throw SourceFailure("未发现有效记录，保留上次结果")}
        if let old=next[b.key] {
            guard b.stamp>=old.stamp || ["Claude Code","JSONL"].contains(b.kind) else { throw SourceFailure("快照早于已保存版本") }
            if b.incompleteTail==true && b.events.count<old.events.count {
                throw SourceFailure("末行尚未写完，保留上次完整快照")
            }
            if b.events.isEmpty && !old.events.isEmpty {throw SourceFailure("空快照，保留上次结果")}
            if (b.kind=="设备 v2" || b.kind.hasPrefix("Antigravity")) && b.stamp==old.stamp && old.events != b.events {throw SourceFailure("同一时间戳存在不同版本")}
        }
        next[b.key]=batch
        let after=MergeResult(next,local:local)
        let oldKeys=Set(result.events.keys)
        batch.added=after.events.keys.filter{!oldKeys.contains($0)}.count
        batch.duplicates=max(0,batch.events.count-batch.added-after.conflicts.filter{$0.originDevice==b.key}.count)
        return (batch,after)
    }
    @discardableResult func accept(_ input:SourceBatch,path:String?=nil,automatic:Bool=false) throws -> Int {
        if automatic && (state.ignored.contains(input.key) || state.batches[input.key]?.paused==true){return 0}
        if automatic, input.incompleteTail==true, let old=state.batches[input.key],
           input.events.count<old.events.count {return 0}
        let (b,_)=try preview(input)
        var next=state
        let old=next.batches[b.key]
        if let old, old.events != b.events || (path != nil && path != next.paths[b.key]) {
            next.undo[b.key]=old
            if next.undoPaths==nil {next.undoPaths=[:]}
            next.undoPaths?[b.key]=next.paths[b.key]
        }
        if old?.stamp==b.stamp && old?.events==b.events && old?.paused==false && automatic{return 0}
        next.ignored.remove(b.key);next.batches[b.key]=b
        if let path {next.paths[b.key]=path}
        try persist(next)
        return b.added
    }
    @discardableResult func importBundle(_ data:Data)throws->Int {
        guard let b=try Self.decode(data,own:deviceKey) else{return 0}
        return try accept(b)
    }
    func change(_ key:String,action:String) throws {
        var next=state
        guard var b=next.batches[key] else {return}
        if action=="pause" {b.paused.toggle();next.batches[key]=b}
        else if action=="undo" {
            guard var prior=next.undo.removeValue(forKey:key) else {return}
            prior.paused=true;next.batches[key]=prior
            // Older caches lack a path for the prior version. Do not reuse an unverified file.
            next.paths[key]=next.undoPaths?.removeValue(forKey:key)
        } else if action=="remove" {
            next.ignored.insert(key);next.undo[key]=nil;next.batches[key]=nil;next.paths[key]=nil
            next.undoPaths?[key]=nil
        } else {return}
        try persist(next,removing:action=="remove")
    }
    func records(forLedger:Bool=false)->[Record] {
        // Ledger masks local IDs at snapshot time, so a later native deletion can unmask a peer.
        let merged = forLedger && !local.isEmpty ? MergeResult(state.batches,local:[:]) : result
        return merged.events.values.map { e in
            var r=e.record;r.peers=merged.peers[e.eventHash];return r
        }
    }
    func clearCacheAndDisable(){
        sharedDirectory=""
        do {
            let empty = ImportStore(migrated:true)
            let bytes = try JSONEncoder().encode(empty)
            // Clear recovery data first. Normal saves still keep their previous generation.
            let damaged = file.appendingPathExtension("damaged")
            if FileManager.default.fileExists(atPath:damaged.path) { try FileManager.default.removeItem(at:damaged) }
            try bytes.write(to:file.appendingPathExtension("bak"),options:.atomic)
            defaults.removeObject(forKey:"tokenpulse_imported_events_v1")
            try bytes.write(to:file,options:.atomic)
            state=empty; result=MergeResult(empty.batches,local:local)
            locked=false; issue=""
        } catch { issue="未能完全清除本机导入缓存，请检查文件权限后重试" }
    }
}

enum SourceReader {
    static func read(_ url:URL) throws ->Data {
        let a=try url.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey])
        guard a.isRegularFile==true,a.isSymbolicLink != true,let size=a.fileSize,size<=128*1024*1024 else{throw SourceFailure("请选择不超过 128 MiB 的本地普通文件")}
        return try Data(contentsOf:url,options:.mappedIfSafe)
    }
    static func agy(_ data:Data,now:Double=Date().timeIntervalSince1970) throws -> SourceBatch {
        guard data.count<=128*1024*1024,let dict=try JSONSerialization.jsonObject(with:data) as? Fields,
              dict["format"] as? String=="agy-powertools-usage-sync",numberValue(dict["schemaVersion"])==1,
              let rows=dict["requests"] as? [Fields],rows.count<=250000 else {throw SourceFailure("需要 agy-powertools-usage-sync v1 快照，最多 25 万条")}
        let key=EventID.token((dict["deviceId"] as? String).flatMap{$0.isEmpty ? nil:$0} ?? "unknown","agy")
        var b=SourceBatch(key:key,kind:"Antigravity · 实验",stamp:numberValue(dict["updatedAtMs"] ?? dict["generatedAtMs"]).map{$0/1000} ?? now,events:[])
        guard b.stamp>0,b.stamp<=now+300 else {throw SourceFailure("快照时间异常")}
        for r in rows {
            func ms(_ k:String)->Double? {numberValue(r[k]).map{$0/1000}}
            func count(_ k:String)->Int { r[k] == nil ? 0 : (integerValue(r[k]).flatMap{(0...1_000_000_000).contains($0) ? $0:nil} ?? -1) }
            let i=count("inputTokens"), c=count("cacheReadTokens"),o=count("outputTokens"),a=count("thinkingTokens")
            guard let id=r["id"] as? String,!id.isEmpty,let t=ms("timestampMs"),i>=0,c>=0,o>=0,a>=0 else {b.skipped+=1;continue}
            let status=r["status"] as? String ?? "record"
            let error=["error","failed"].contains(status)
            let model=EventID.label(r["model"] as? String ?? "",fallback:"未知模型")
            let tier=EventID.label(r["serviceTier"] as? String ?? "")
            let project=(r["projectPath"] as? String).flatMap{$0.isEmpty ? nil:$0} ?? r["projectName"] as? String ?? ""
            let source=r["source"] as? String ?? ""
            var e=PulseEvent(originDevice:key,eventHash:EventID.hash("agy",id),product:"agy",timestamp:t,model:model,tier:tier,
                             inputTokens:i+c,cachedTokens:c,cacheWriteTokens:0,outputTokens:o,reasoningTokens:a,
                             duration:ms("durationMs") ?? 0,result:error && i+c+o==0 ? "error":"usage",
                             sessionKey:EventID.token(r["conversationId"] as? String ?? "","s"),project:EventID.token(project,"p"),
                             source:["ide","cli","acp","antigravity","other","cascade"].contains(source) ? source:"Antigravity")
            e.ttft=ms("ttftMs");e.stream=ms("streamingMs");e.step=integerValue(r["stepIndex"])
            e.request=EventID.token(id,"r");e.ridEvidence="direct"
            e.response=EventID.label(r["responseModel"] as? String ?? "",fallback:"")
            if e.response != "" {e.evidence="direct"}
            e.status=error ? "error" : (["success","ok"].contains(status) ? "success":"recorded")
            e.retries=(r["retries"] as? [Any])?.count ?? integerValue(r["retries"])
            if e.valid(now:now){b.events.append(e)}else{b.skipped+=1}
        }
        if b.skipped>0 {b.reason="无效 ID、未来时间或数量异常"}
        return b
    }
}

// Owned by the serial import queue. Only decoded statistical fields survive a scan.
final class ExternalSourceScanner {
    private struct Cursor {
        var inode:UInt64=0,size:UInt64=0,offset:UInt64=0,modified:Date?,anchor=Data()
        var rows=[PulseEvent](),skips=0
        var head=Data()
        var nextDue = Double.infinity
        mutating func append(_ event:PulseEvent, now:Double) {
            rows.append(event)
            if event.timestamp > now { nextDue = min(nextDue,event.timestamp) }
        }
    }
    private var files=[String:Cursor]()
    private(set) var bytesRead=0
    static let claudeRoot=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")

    func clear() { files.removeAll() }

    func scan(_ url:URL,claude:Bool=false,force:Bool=false,now:Double=Date().timeIntervalSince1970) throws ->SourceBatch {
        let key=claude ? "claude" : EventID.token(url.standardizedFileURL.path,"jsonl")
        var b=SourceBatch(key:key,kind:claude ? "Claude Code":"JSONL",stamp:now,events:[])
        var failed=false, urls=[url]
        if claude {
            guard let it=FileManager.default.enumerator(at:url,includingPropertiesForKeys:nil,options:.skipsHiddenFiles,
                        errorHandler:{_,_ in failed=true;return false}) else {throw SourceFailure("无法访问 Claude Code 项目")}
            urls=it.compactMap{$0 as? URL}.filter{$0.pathExtension=="jsonl"}.sorted{$0.path<$1.path}
            guard !failed else {throw SourceFailure("无法访问部分项目，保留上次结果")}
        }
        for file in urls {
            let a=try FileManager.default.attributesOfItem(atPath:file.path)
            guard a[.type] as? FileAttributeType == .typeRegular,let size=a[.size] as? UInt64,let inode=a[.systemFileNumber] as? UInt64 else {throw SourceFailure("需要普通文件")}
            let m=a[.modificationDate] as? Date
            var c=force ? Cursor() : files[file.path] ?? Cursor()
            if c.inode != inode || size<c.size || (c.size==size && c.modified != m) {c=Cursor()}
            if c.inode==0 || size != c.size {
                let handle=try FileHandle(forReadingFrom:file);defer{try? handle.close()}
                if c.offset>0 {
                    try handle.seek(toOffset:c.offset-UInt64(c.anchor.count))
                    if try handle.read(upToCount:c.anchor.count) != c.anchor {c=Cursor()}
                    else if !c.head.isEmpty {
                        try handle.seek(toOffset:0)
                        if try handle.read(upToCount:c.head.count) != c.head {c=Cursor()}
                    }
                }
                try handle.seek(toOffset:c.offset)
                let before=c.offset
                var bytes=Data()
                while try handle.offset()<size {
                    let remaining=size-(try handle.offset())
                    guard let chunk=try handle.read(upToCount:Int(min(remaining,262144))),!chunk.isEmpty else {throw SourceFailure("文件读取中断")}
                    bytesRead+=chunk.count;bytes.append(chunk)
                    while let end=bytes.firstIndex(of:10) {
                        let line=bytes.prefix(upTo:end)
                        if !line.isEmpty {
                            if let e=Self.parse(Data(line),file:file,claude:claude){c.append(e,now:now)}
                            else {c.skips+=1}
                        }
                        c.offset+=UInt64(line.count+1);bytes.removeFirst(line.count+1)
                    }
                    if bytes.count>16*1024*1024 || c.rows.count>250000 {throw SourceFailure("日志过大，请分批导入")}
                }
                if !bytes.isEmpty,let e=Self.parse(bytes,file:file,claude:claude){c.append(e,now:now);c.offset=size}
                if c.offset==before && !bytes.isEmpty && c.rows.isEmpty {throw SourceFailure("未找到完整记录")}
                let n=Int(min(128,c.offset));try handle.seek(toOffset:c.offset-UInt64(n))
                c.anchor=try handle.read(upToCount:n) ?? Data()
                try handle.seek(toOffset:0)
                c.head=try handle.read(upToCount:Int(min(1024,c.offset))) ?? Data()
                c.size=size;c.inode=inode;c.modified=m
                files[file.path]=c
            }
            // Preserve file order even if the clock was ahead for just one record.
            if c.nextDue <= now {
                c.nextDue = c.rows.lazy.map(\.timestamp).filter { $0 > now }.min() ?? .infinity
                files[file.path]=c
            }
            if c.nextDue.isFinite { b.events += c.rows.filter { $0.timestamp <= now } }
            else { b.events += c.rows }
            if c.offset < c.size {b.incompleteTail=true}
            b.skipped += c.skips
        }
        if b.skipped>0 {b.reason="非用量行或字段无效"}
        return b
    }
    private static func parse(_ line:Data,file:URL,claude:Bool)->PulseEvent? {
        // Validate the payload now. The cursor publishes it only once its timestamp is due.
        let cutoff=Double.greatestFiniteMagnitude
        if !claude {
            guard var e=try? JSONDecoder().decode(PulseEvent.self,from:line),e.valid(now:cutoff) else{return nil}
            e.normalize(origin:nil,custom:true);if e.source=="其他" || e.source=="未知" {e.source="JSONL"};return e
        }
        guard let obj=try? JSONSerialization.jsonObject(with:line) as? Fields,
              let ts=obj["timestamp"] as? String,let t=parseISO8601(ts)?.timeIntervalSince1970,
              let msg=obj["message"] as? Fields,let u=extractIntDict(msg["usage"]),
              u.values.allSatisfy({(0...1_000_000_000).contains($0)}) else{return nil}
        let mid=msg["id"] as? String ?? "", sid=file.deletingPathExtension().lastPathComponent
        let rd=u["cache_read_input_tokens"] ?? 0,wr=u["cache_creation_input_tokens"] ?? 0
        var e=PulseEvent(eventHash:EventID.hash("claude",sid,mid.isEmpty ? ts:mid),product:"claude",timestamp:t,
                         model:EventID.label(msg["model"] as? String ?? "claude-unknown"),tier:"Standard",
                         inputTokens:(u["input_tokens"] ?? 0)+rd+wr,cachedTokens:rd,cacheWriteTokens:wr,
                         outputTokens:u["output_tokens"] ?? 0,reasoningTokens:0,duration:0,result:"usage",
                         sessionKey:EventID.token(sid,"s"),project:EventID.token(file.deletingLastPathComponent().path,"p"),source:"Claude Code")
        e.request=EventID.token(mid,"r");e.ridEvidence=mid.isEmpty ? nil:"direct";e.uncertain=mid.isEmpty
        return e.valid(now:cutoff) ? e:nil
    }
}

enum SharedFolder {
    struct Scan { var batches=[SourceBatch](),errors=[String]() }
    static func exchange(directory:URL,own:PulseSyncBundle,write:Bool,blocked:Set<String>=[],only:String?=nil) throws ->Scan {
        guard own.deviceKey.range(of:"^dev-[a-f0-9]{8,64}$",options:.regularExpression) != nil else {throw SourceFailure("设备代号无效")}
        let name="TokenPulse-"+own.deviceKey+".json"
        let files=try FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)
        var scan=Scan()
        if write {
            let target=directory.appendingPathComponent(name)
            let data=try JSONEncoder().encode(own)
            guard data.count<=128*1024*1024 else {throw SourceFailure("快照过大")}
            try data.write(to:target,options:.atomic)
        }
        for f in files where f.lastPathComponent != name && f.lastPathComponent.hasPrefix("TokenPulse-dev-") && f.pathExtension=="json" {
            let raw=String(f.deletingPathExtension().lastPathComponent.dropFirst("TokenPulse-".count))
            let key=EventID.token(raw,"dev")
            if blocked.contains(key) || (only != nil && only != key){continue}
            do {
                if let b=try SyncManager.decode(SourceReader.read(f),own:own.deviceKey),b.kind=="设备 v2",key==b.key {
                    scan.batches.append(b)
                } else {scan.errors.append("非 v2 或设备不匹配")}
            }catch {scan.errors.append("未完成或无权限的设备快照")}
        }
        return scan
    }
}
