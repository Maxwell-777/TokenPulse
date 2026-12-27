import SwiftUI
extension Insights {
    func soak(_ n:Int) {
        let start=Date()
        var count=0, initial=0, timings=[Double](), peak=0, content=0
        window.setFrameOrigin(NSPoint(x:-6000,y:0))
        window.orderBack(nil)
        onReady = { [self] in
            let elapsed=Date().timeIntervalSince(start)
            if count==0 {initial=sentBytes; print("first seconds",elapsed,"bytes",initial)}
            web.evaluateJavaScript("""
            (()=>{
              if(rows.length !== \(n+count))throw Error('delta');
              if(!\(count)){period=3;tabIndex=3;render();window.scrollTo(0,100);window.y0=scrollY;$('findRows').value='未提交草稿';$('findRows').dataset.edited='1'}
              if(scrollY!==y0||$('findRows').value!=='未提交草稿')throw Error('scroll or draft');
              const a=performance.now();projectFilter=\(count%2==0 ? "'beta'":"''");page=0;render();document.body.offsetHeight;return performance.now()-a
            })()
            """) { [self] result,error in
                guard let t=result as? Double else {print(error as Any);exit(2)}
                timings.append(t)
                // Only the QA binary queries the WebContent process identifier.
                let pid=(web.value(forKey:"_webProcessIdentifier") as? NSNumber)?.intValue ?? 0
                let proc=Process(), pipe=Pipe()
                proc.executableURL=URL(fileURLWithPath:"/bin/ps")
                proc.arguments=["-o","pid=,rss=","-p","\(getpid()),\(pid)"]
                proc.standardOutput=pipe; try! proc.run();proc.waitUntilExit()
                for line in String(decoding:pipe.fileHandleForReading.readDataToEndOfFile(),as:UTF8.self).split(separator:"\n"){
                    let f=line.split(separator:" ").compactMap{Int($0)}
                    if f.count==2 {if f[0]==pid{content=max(content,f[1])}else{peak=max(peak,f[1])}}
                }
                if count%20==0 || elapsed>=QA.length{
                    print("elapsed",elapsed,"appends",count,"delta bytes",sentBytes-initial,"rss KiB",peak,content,"P95 ms",timings.sorted()[Int(Double(timings.count-1)*0.95)])
                    fflush(stdout)
                }
                if elapsed>=QA.length{QA.finish()}
                count+=1
                DispatchQueue.main.asyncAfter(deadline:.now()+2.8){ [self] in
                    var s=model.snap
                    var r=Record(when:Date(),model:"gpt-6.3-astra",tier:"default",effort:"",duration:1,result:"usage",amount:Usage(["input_tokens":1000],"gpt-6.3-astra","default"))
                    r.project="beta"
                    s.entries.insert(Entry(r),at:0);s.revision+=1
                    model.snap=s;sync(forceFull:false)
                }
            }
        }
    }
}
@main struct QA {
    static let length=Double(CommandLine.arguments[2])!
    static let domain="local.TokenPulse.soak."+UUID().uuidString
    static func finish(){UserDefaults.standard.removePersistentDomain(forName:domain);exit(0)}
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let suite = UserDefaults(suiteName: domain)!
        let item = NSStatusBar.system.statusItem(withLength:NSStatusItem.squareLength)
        AppDelegate.configureIcon(item.button!)
        precondition(item.button!.title.isEmpty && item.button!.imagePosition == .imageOnly && item.button!.image?.isTemplate == true)
        let m = Model(defaults: suite)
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
        for i in 1...4000 { s.quota.history.append(QuotaHistoryPoint(t:now-Double(i*5),poolKey:key,kindKey:"5h",usedPercent:80,remainingPercent:20,resetsAt:now+3600,windowMinutes:300)) }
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
            s.entries.append(Entry(r,savedInfo:SavedQuoteInfo(usd:1,rateVersion:"2026-12-19",fxRate:7,fxStamp:now,fxSource:"test",isFallback:false,fxRates:["CNY":7,"EUR":0.91,"JPY":150,"GBP":0.8,"HKD":7.8]),useSaved:true))
        }
        m.snap = s
        let win = Insights(model:m,ledger:l,feed:Feed(defaults:suite),syncManager:SyncManager(defaults:suite),
                           alertEngine:QuotaAlertEngine(defaults:suite,sink:MockNotificationSink()))
        m.changed = { win.syncSettings() }
        win.soak(n)
        DispatchQueue.main.asyncAfter(deadline:.now()+length+80){exit(3)}
        withExtendedLifetime(win){app.run()}
    }
}
