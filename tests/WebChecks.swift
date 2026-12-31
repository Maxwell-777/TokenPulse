
import SwiftUI
import SQLite3
extension Insights {
    func captureTabs(_ tabs:[Int], dir: URL) {
        guard let tab = tabs.first else { QA.finish();return }
        web.evaluateJavaScript("tabIndex=\(tab);render();window.scrollTo(0,0);if(tabIndex===0)document.querySelector('[data-sess]')?.closest('.split')?.scrollIntoView({block:'center'});if(tabIndex===1)document.querySelector('.quotaLine')?.scrollIntoView({block:'center'});true") { _,_ in
            DispatchQueue.main.asyncAfter(deadline: .now()+0.3) {
                self.captureSnapshot(to:dir.appendingPathComponent("qa-\(tab).png")) {
                    self.captureTabs(Array(tabs.dropFirst()),dir:dir)
                }
            }
        }
    }

    func checkLayouts(_ sizes:[Int]){
        guard let width=sizes.first else {
            if let out=ProcessInfo.processInfo.environment["QA_SCREENS"] {
                captureTabs([5,1,2,4,0],dir:URL(fileURLWithPath:out))
            } else { QA.finish() }
            return
        }
        window.setContentSize(NSSize(width:width,height:760))
        window.setFrameOrigin(NSPoint(x:-6000,y:0))
        DispatchQueue.main.asyncAfter(deadline:.now()+0.2){
            self.web.evaluateJavaScript("""
            (()=>{
               if(innerWidth!==\(width))throw Error('actual viewport '+innerWidth);
               for(const i of [0,1,2,3,4,5]){
                 tabIndex=i;render();
                 if(document.body.scrollWidth>innerWidth+1)throw Error('page overflow '+i+' '+innerWidth);
                 for(const node of document.querySelectorAll('.scope,.fitTable,#main>.row')){
                   if(node.getBoundingClientRect().right>innerWidth+1)throw Error('control overflow '+i);
                 }
               }
               return true;
            })()
            """){ok,err in
                guard ok as? Bool==true,err==nil else{print("Layout failure",err as Any);exit(7)}
                print("[PASS] Six tabs at verified viewport \(width) px")
                self.checkLayouts(Array(sizes.dropFirst()))
            }
        }
    }

    func audit(_ n: Int) {
        window.setFrameOrigin(NSPoint(x:-6000,y:0))
        window.orderBack(nil)
        onReady = { [self] in
            onReady = nil
            web.evaluateJavaScript("""
            period=3;tabIndex=3;sessionFilter='A';projectFilter='alpha';sourceFilter='CLI';
            model='gpt-6.3-astra';kind=5;focusSlice=[data.now-60,data.now-10].join(',');
            sort='t';dir=1;page=1;render();window.scrollTo(0,100);
            window.oldY=window.scrollY;window.oldGen=data.generation;
            $('curSelect').value='CNY';$('curSelect').dispatchEvent(new Event('change',{bubbles:true}));true
            """) { _, error in
                if let error { print(error); exit(2) }
                self.model.theme = .light
                self.model.numberStyle = .chinese
                self.model.reduceMotion = true
                self.model.budgetConfig.dailyBudgetUsd = 35
                self.model.cacheConfig.minInputTokens = 5800
                DispatchQueue.main.asyncAfter(deadline:.now()+0.6) {
                    self.web.evaluateJavaScript("""
                    (()=>{
                       const check=(test,msg)=>{if(!test)throw Error(msg)};
                       check(data.currency==='CNY'&&$('curSelect').value==='CNY'&&money(localFee(rows[0]))==='¥7.00','currency');
                       check(data.numberStyle==='万亿'&&document.documentElement.dataset.theme==='light'&&data.reduceMotion,'display');
                       check(data.budget.dailyBudgetUsd===35&&data.cacheConfig.minInputTokens===5800,'rules');
                       check(page===1&&displayedIndices.length===26&&data.generation===oldGen&&rows.length===\(n),'filter '+[page,displayedIndices.length,data.generation,oldGen,rows.length]);
                       check(window.scrollY===oldY,'scroll');
                       check(summary([{...rows[0],fxs:{CNY:6.5}},rows[0]]).f===13.5,'saved currency');
                       check(renderQuota().includes('重置点后待确认用量 1 条')&&renderQuota().includes('26 条用量记录'),'cycle');
                       check(renderDiagnostics(rows,data.now-100,data.now).includes('重试记录 1'),'retry');
                       selectedExportCols=['project','session','fee_local','time'];
                       for(const btn of document.querySelectorAll('[data-export]'))btn.click();
                       return true;
                    })()
                    """) { result, error in
                        guard result as? Bool == true, error == nil else { print("UI failed",error as Any);exit(2) }
                        DispatchQueue.main.asyncAfter(deadline:.now()+0.5) {
                            guard QA.formats.count == 3 else { print("export bridge failed",QA.formats);exit(2) }
                            print("[PASS] WKWebView \(n) rows, settings, scroll, quota, retry, 26 matching rows across pages, 3 exports")
                            guard n == 2000 else { QA.finish(); return }
                            let test = try! String(contentsOfFile:"tests/Features.js", encoding:.utf8)
                            self.web.evaluateJavaScript(test) { ok,err in
                                guard ok as? Bool == true else { print("Web check failed",err as Any);exit(6) }
                                print("[PASS] 2.3.6 throughput trends, full-cycle quota estimates, budgets, prices, dates, elapsed time, privacy, live updates, filters and exports")
                                let previous=self.model.budgetConfig
                                self.web.evaluateJavaScript("""
                                  send({action:'setBudget',daily:10000000001,monthly:160});
                                  send({action:'setBudget',daily:true,monthly:160});
                                  send({action:'setBudget',monthly:160});
                                  send({action:'setCustomPrice',model:'sample',tier:'',input:1,cached:1,output:1});
                                  send({action:'setCustomPrice',model:'sample',tier:'未知',input:3,cached:1,output:6});
                                  true
                                """){ value,err in
                                    precondition(err==nil && value as? Bool==true)
                                    DispatchQueue.main.asyncAfter(deadline:.now()+0.25) {
                                        precondition(self.model.budgetConfig==previous)
                                        precondition(QA.tiers==["未知"])
                                        self.checkLayouts([920,1200])
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
@main struct QA {
    static let domain = "local.TokenPulse.webtest." + UUID().uuidString
    static var tiers=[String]()
    static var formats = Set<String>()
    static func validate(_ rows: [Entry], _ columns: [String], _ format: ExportFormat, _ code: String, _ fx: Double) {
        guard code == "CNY", fx == 7, rows.count == 26, rows.first!.t < rows.last!.t,
              rows.allSatisfy({ $0.proj == "alpha" && $0.sid == "A" && $0.cmp == "explicit" }) else { exit(4) }
        let text = SanitizedExporter.export(entries: rows, columns: columns, format: format, fx: fx, currencyCode: code)
        guard text.components(separatedBy: "alpha").count == 27, !text.contains("beta") else { exit(5) }
        formats.insert(format.rawValue)
    }
    static func finish() {
        UserDefaults.standard.removePersistentDomain(forName:domain)
        exit(0)
    }
    static func testQuotaPanel(_ m:Model) {
        let time=1797681600.0
        let store=QuotaStore(defaults:m.defaults,loadPersisted:false)
        let original=QuotaParser.parseRateLimits(["limit_id":"codex",
            "primary":["window_minutes":300,"used_percent":98,"resets_at":time-5],
            "secondary":["window_minutes":10080,"used_percent":16,"resets_at":time+2000]],
            sampledAt:time-30,accountKey:"demo")!
        store.ingest([original],persist:false)
        let pool=store.state.primaryPool!
        func refresh(_ used:Double,account:String="demo",end:Double=time+17900,allowed:Bool?=true,
                     target:QuotaPoolSnapshot?=nil) -> QuotaEventSample? {
            let bucket:Fields=["limitId":"codex",
                "primary":["usedPercent":used,"windowDurationMins":300,"resetsAt":end],
                "secondary":["usedPercent":0,"windowDurationMins":10080,"resetsAt":time+604790]]
            var response:Fields=["accountId":account,"rateLimitsByLimitId":["codex":bucket]]
            response["ordinaryUsageAllowed"]=allowed
            return CodexDisplayAccount.refreshedSample(response,for:target ?? pool,accountID:"demo",at:time)
        }
        precondition(refresh(0,account:"other")==nil && refresh(0,end:time)==nil && refresh(101)==nil)
        precondition(refresh(23)?.windows.first?.remainingPercent==77)
        precondition(refresh(0,allowed:false)?.windows.first?.pendingReset != nil)
        let locked=refresh(0,allowed:false)!.windows[0]
        precondition(locked.status(at:time) == .restricted && locked.needsCheck(at:time))
        let blockedStore=QuotaStore(defaults:m.defaults,loadPersisted:false)
        blockedStore.ingest([original,refresh(0,allowed:false)!],persist:false)
        precondition(blockedStore.state.primaryPool?.fiveHour?.summary(at:time)=="受限")
        precondition(refresh(0,allowed:nil)?.windows.first?.status(at:time) == .unknown)
        var pending=pool
        pending.windows["5h"]=locked
        precondition(refresh(1,target:pending)?.windows.first?.status(at:time) == .normal)
        var both=pool
        both.windows["7d"]?.resetsAt=time-1
        precondition(refresh(0,target:both)?.windows.count==2)
        let fresh=refresh(0)!
        precondition(fresh.windows.count==1)
        store.ingest([fresh],persist:false)
        let current=store.state.primaryPool!
        precondition(current.fiveHour?.remainingPercent==100 && current.fiveHour?.status(at:time) == .normal)
        precondition(current.weekly==pool.weekly && refresh(0,target:current)==nil)
        func row(_ ago:Double,foreign:Bool=false,missing:Bool=false) -> Entry {
            var u=Usage()
            u.input=900;u.output=100;u.cached=500;u.usd=2;u.missing=missing ? 1000 : 0
            var record=Record(when:Date(timeIntervalSince1970:time-ago),model:"demo",tier:"default",
                              effort:"",duration:1,result:"usage",amount:u)
            record.quotaPool=foreign ? "other" : pool.poolKey
            return Entry(record)
        }
        let saved=m.snap,clock=m.now
        defer {m.snap=saved;m.now=clock}
        m.now=time
        m.snap.entries=[row(-1),row(30),row(60,foreign:true),row(19000)]
        var window=current.fiveHour!
        precondition(m.capacity(window,pool:pool.poolKey).totalTokens==nil)
        window.usedPercent=50;window.remainingPercent=50
        precondition(m.capacity(window,pool:pool.poolKey).totalTokens==2000)
        precondition(m.capacityLine(window,pool:pool.poolKey).text.contains("Token"))
        let week=QuotaCapacity.estimate(current.weekly!,pool:pool.poolKey,entries:m.snap.entries,now:time,currency:.CNY,rate:7)
        let converted=QuotaCapacity.estimate(current.weekly!,pool:pool.poolKey,entries:m.snap.entries,now:time,currency:.CNY,rate:7,saved:true)
        precondition(converted.rateFallback && !converted.priceFallback && !converted.fallbackNote.isEmpty)
        precondition(week.totalTokens==12500 && week.totalAmount==175)
        m.snap.entries=[row(30,missing:true)]
        let partial=m.capacity(window,pool:pool.poolKey)
        precondition(partial.totalTokens==2000 && partial.totalAmount==nil)
        m.now=time+17900
        precondition(m.capacity(window,pool:pool.poolKey).totalTokens==nil)
        print("[PASS] Verified 5h / 7d refresh, matching, stale responses, panel estimates, missing price and cache expiry")
    }

    static func testNames(_ m:Model) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at: root) }
        try #"{"id":"a","thread_name":"旧标题"}"#.write(to:root.appendingPathComponent("session_index.jsonl"),atomically:true,encoding:.utf8)
        var db:OpaquePointer?
        precondition(sqlite3_open(root.appendingPathComponent("state_12.sqlite").path,&db)==SQLITE_OK)
        let sql = """
        CREATE TABLE projects(id,name);
        CREATE TABLE project_roots(project_id,path);
        CREATE TABLE threads(id,name,cwd,project_id,agent_nickname,updated_at);
        CREATE TABLE thread_spawn_edges(child_thread_id,parent_thread_id);
        INSERT INTO projects VALUES('pr','工作项目');
        INSERT INTO project_roots VALUES('pr','/folder/app');
        INSERT INTO threads VALUES('a','会话甲','/folder/app/part',NULL,NULL,3),
            ('b','会话乙','/fixtures/Documents/Codex/2025-01-01/sample-thread',NULL,NULL,2),
            ('c',NULL,'/folder/app/part',NULL,'子线程',1),('d','无关对话','/else',NULL,NULL,0);
        INSERT INTO thread_spawn_edges VALUES('c','a');
        """
        precondition(sqlite3_exec(db,sql,nil,nil,nil)==SQLITE_OK)
        sqlite3_close(db)
        let ids=["a","b","c"].map { anonKey($0,prefix:"s") }
        let labels = LocalNames.load(root:root,sessions:Set(ids))
        precondition(labels.threads[ids[0]]=="会话甲" && labels.threads[ids[1]]=="会话乙" && labels.threads[ids[2]]=="会话甲 ↳ 子线程")
        precondition(labels.threads.count==3 && Set(labels.projects.values)==Set(["工作项目","会话乙"]))
        let store=QuotaStore(defaults:m.defaults,loadPersisted:false)
        let samples=["a","b"].map { id in QuotaParser.parseRateLimits(["primary":["window_minutes":300,"used_percent":20,"resets_at":1797681600]],sampledAt:1797681300,accountKey:id)! }
        store.ingest(samples,persist:false)
        let match=CodexDisplayAccount.match(["workspaceRouting":["chatgptAccountId":"a"],"account":["type":"chatgpt","email":"example@example.test","workspaceName":"空间甲"]],pools:store.state.orderedPools)
        let key=QuotaStore.poolKey(product:"codex",accountKey:"a",limitId:"default")
        precondition(match.count==1 && match[key]=="空间甲 · exa•••@example.test")
        precondition(CodexDisplayAccount.match(["account":["email":"x@a.test"]],pools:store.state.orderedPools).isEmpty)
        let pool=store.state.pools[key]!
        m.localNames.accounts=match
        m.aliases[key]="我的工作区"
        precondition(m.accountLabel(pool)=="我的工作区")
        m.showNames=false
        precondition(m.displayNames==LocalNames() && m.accountLabel(pool)==pool.accountLabel)
        let turn = TurnTrace(sid:"s-demo",tid:"t-demo",parent:"",root:"",project:"TestFolder",projectKey:"p-demo",
                             source:"CLI",model:"demo",start:nil,end:nil,last:0,state:"running")
        precondition(m.monitorTitle(turn) == turn.sid && m.monitorProject(turn) == turn.projectKey)
        m.aliases=[:];m.showNames=true
        precondition(m.monitorProject(turn) == turn.project)
        print("[PASS] Local project, renamed thread, child, masked account, wrong pool, alias and privacy")
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let suite = UserDefaults(suiteName: domain)!
        let item = NSStatusBar.system.statusItem(withLength:NSStatusItem.squareLength)
        AppDelegate.configureIcon(item.button!)
        precondition(item.button!.title.isEmpty && item.button!.imagePosition == .imageOnly && item.button!.image?.isTemplate == true)
        let m = Model(defaults: suite)
        if CommandLine.arguments[1]=="2000" {
            testQuotaPanel(m)
            try! testNames(m)
            let feed=Feed(defaults:suite)
            feed.changed={m.market=$0}
            let original=PortableSettings(m)
            var edited=original;edited.budget.dailyBudgetUsd=99
            do {try PortableSettings.restore(edited,model:m,feed:feed){false};fatalError()}catch{}
            precondition(PortableSettings(m)==original)
            try! PortableSettings.restore(edited,model:m,feed:feed){PortableSettings(m)==edited}
            let text=String(decoding:try! JSONEncoder().encode(edited),as:UTF8.self)
            precondition(!text.contains("deviceKey") && !text.contains("workspace") && !text.contains("dedupe"))
            try! PortableSettings.restore(original,model:m,feed:feed){PortableSettings(m)==original}
            print("[PASS] Configuration round trip, allowlist and forced rollback")
        }
        m.onSetCustomPrice={_,tier,_ in QA.tiers.append(tier)}
        m.currency = .USD; m.fallback = 7
        let l = Ledger(URL(fileURLWithPath:"fixtures"),quotaStore:QuotaStore(defaults:suite))
        let n = Int(CommandLine.arguments[1])!
        let now = floor(Date().timeIntervalSince1970)
        m.now = now
        let quota = QuotaParser.parseRateLimits(["primary":["window_minutes":300,"resets_at":now-10,"used_percent":99]], sampledAt:now-30,accountKey:nil)!
        l.quotaStore.ingest([quota],persist:false)
        let key = l.quotaStore.state.primaryPool!.poolKey
        var s = Snapshot()
        s.quota = l.quotaStore.state
        var u = Usage(["input_tokens":1000], "gpt-6.3-astra","default")
        u.usd = 1
        for i in 0..<n {
            let time = i == 26 ? now-10 : now-Double(12+i%30)
            var r = Record(when:Date(timeIntervalSince1970:time),model:"gpt-6.3-astra",tier:"default",effort:"",duration:2,
                           result:i == 30 ? "retry" : "usage",amount:u)
            r.quotaPool = i < 27 ? key : "unrelated"
            if i == 28 { r.product = "import"; r.quotaPool = key }
            r.sessionKey = i == 27 ? "B" : "A"; r.project = i < 29 ? "alpha" : "beta"
            r.source = "CLI"; r.compaction = i == 28 ? "" : "explicit"
            s.entries.append(Entry(r))
        }
        m.snap = s
        let win = Insights(model:m,ledger:l,feed:Feed(defaults:suite),syncManager:SyncManager(defaults:suite),
                           alertEngine:QuotaAlertEngine(defaults:suite,sink:MockNotificationSink()))
        m.changed = { win.syncSettings() }
        if n == 2000 {
            let delegate = AppDelegate()
            delegate.item = item
            delegate.model = m
            delegate.pop.animates = false
            delegate.pop.contentViewController = NSHostingController(rootView:Dashboard(m:m))
            item.button!.target = delegate
            item.button!.action = #selector(AppDelegate.openPanel)
            DispatchQueue.main.async {
                item.button!.performClick(nil)
                precondition(delegate.pop.isShown && item.button!.title.isEmpty)
                item.button!.performClick(nil)
                precondition(!delegate.pop.isShown)
                delegate.openMonitor()
                precondition(delegate.monitor?.isVisible == true && delegate.monitor?.level == .floating)
                delegate.monitor?.orderOut(nil)
                NSStatusBar.system.removeStatusItem(item)
                print("[PASS] Icon click, popover open/close and floating task monitor")
                // Opening the menu resets the live clock. Restore the fixture before checking the exclusive upper bound.
                m.now = now
                win.audit(n)
            }
        } else {
            NSStatusBar.system.removeStatusItem(item)
            win.audit(n)
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+70){ print("UI timeout");exit(3) }
        withExtendedLifetime(win){app.run()}
    }
}
