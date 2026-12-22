import AppKit
import SwiftUI
@main struct Sim {
 static var fails=0
 static func ck(_ n:String,_ ok:Bool,_ d:@autoclosure()->String=""){ print(ok ?"  ok  ":"  FAIL",n); if !ok {fails+=1; print(d())} }
 static func run(_ s:Double){ RunLoop.main.run(until:Date().addingTimeInterval(s)) }
 static func http(_ m:String,_ p:String,_ b:Any?=nil)->Any? { var r=URLRequest(url:URL(string:FirebaseDB.baseURL+"/"+p.addingPercentEncoding(withAllowedCharacters:.urlPathAllowed)!)!); r.httpMethod=m; r.setValue("1",forHTTPHeaderField:"X-Raw"); if let b {r.httpBody=try! JSONSerialization.data(withJSONObject:b,options:.fragmentsAllowed)}; let g=DispatchSemaphore(value:0); var o:Any?; URLSession.shared.dataTask(with:r){d,_,_ in o=d.flatMap{try? JSONSerialization.jsonObject(with:$0,options:.fragmentsAllowed)}; g.signal()}.resume(); g.wait(); return o }
 static func ctl(_ d:[String:Any]){ _=http("PUT","ctl",d) }
 static func srv(_ d:String,_ nb:String="Daily")->String { http("GET","notebooks/\(nb)/\(d)/content.json") as? String ?? "(none)" }
 static func seed(_ d:String,_ t:String,_ nb:String="Daily"){ _=http("PUT","notebooks/\(nb)/\(d)/content.json",t) }
 static func puts()->[[String]]{ http("GET","puts") as! [[String]] }
 static func dir()->URL{ let u=URL(fileURLWithPath:NSTemporaryDirectory()).appendingPathComponent("gsdqa-"+UUID().uuidString); return u }
 static func at(_ s:String)->Date{ let f=DateFormatter(); f.dateFormat="yyyy-MM-dd HH:mm:ss"; return f.date(from:s)! }
 static func clock(_ s:String){ let off=at(s).timeIntervalSinceNow; NoteStore.now={Date().addingTimeInterval(off)} }
 static func add(_ s:NoteStore,_ who:String,_ t:String){ s.edited(SyncCore.addCarried([(who,"No Sleep",t)],to:s.text)) }
 static func n(_ t:String,_ x:String)->Int{ t.components(separatedBy:x).count-1 }
 static func main(){
  let real=(try! JSONSerialization.jsonObject(with:Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[2])))) as! [String:[String:Any]]
  let D="2026-12-22", tmpl=NoteStore.template(for:"Daily"); clock("2026-12-22 11:00:00"); _=http("PUT","carryDone/\(D).json",true)
  switch CommandLine.arguments[1] {
  case "typing": // one person types for 10s while two others edit
   seed(D,real[D]!["content"] as! String); ctl(["delay":0.3]); let a=NoteStore(baseDir:dir()),b=NoteStore(baseDir:dir()),c=NoteStore(baseDir:dir()); run(3)
   add(a,"Ayush","T"); for i in 0..<100 { a.edited(a.text.replacingOccurrences(of:"- [ ] T"+String(repeating:"z",count:i)+"\n",with:"- [ ] T"+String(repeating:"z",count:i+1)+"\n")); if i==20{add(b,"Rohit","from rohit")}; if i==55{add(c,"Eleanora","from el")}; if i==70 {b.edited(b.text.replacingOccurrences(of:"- [ ] LOB",with:"- [x] LOB"))}; run(0.1)}
   ck("others' edits appear while typing",a.text.contains("from rohit")&&a.text.contains("from el"),a.text); run(6)
   let t=srv(D); ck("everything kept, once",n(t,"T"+String(repeating:"z",count:100))==1&&n(t,"- [ ] Tz")==1&&n(t,"from rohit")==1&&n(t,"from el")==1&&t.contains("- [x] LOB"),t); ck("all 3 screens match",a.text==t&&b.text==t&&c.text==t)
  case "chaos": // random edits, delays, lost replies
   seed(D,tmpl); ctl(["delay":0.4,"lose":0.2]); let ss=(0..<3).map{_ in NoteStore(baseDir:dir())}; run(3); let w=["Ayush","Rohit","Eleanora"]; var want:[Set<String>]=[[],[],[]]
   for k in 0..<60 { let i=Int.random(in:0..<3); let s=ss[i]; if Int.random(in:0..<4)==0, let x=want[i].randomElement() { s.edited(s.text.components(separatedBy:"\n").filter{SyncCore.task($0)?.text != x}.joined(separator:"\n")); want[i].remove(x) } else { let x="\(w[i])-\(k)"; add(s,w[i],x); want[i].insert(x) }; run(Double.random(in:0.05...0.5)) }
   ctl(["delay":0,"lose":0]); run(7); let t=srv(D); var ok=true; for i in 0..<3 { let got=SyncCore.lines(t).filter{$0.person==w[i]}.compactMap{SyncCore.task($0.text)?.text}; if Set(got) != want[i] || got.count != want[i].count {ok=false; print(w[i],"got",got.sorted(),"want",want[i].sorted())} }
   ck("60 random edits by 3 people: exact result",ok,t); ck("all 3 screens match",ss.allSatisfy{$0.text==t})
  case "rollover":
   seed(D,real[D]!["content"] as! String); seed("2026-12-23",real["2026-12-23"]!["content"] as! String); ctl(["delay":0.4]); clock("2026-12-23 03:59:57"); let ss=(0..<3).map{_ in NoteStore(baseDir:dir())}; run(2); ck("before 4 AM still shows Dec 22",ss[0].dateString==D&&ss[0].isToday); run(9)
   let t=srv("2026-12-23"); let want=SyncCore.unfinished(days:[real[D]!["content"] as! String]); ck("all \(want.count) unfinished carried once",want.allSatisfy{n(t,"- [ ] "+$0.text+"\n")==1},t); ck("3 planned tasks kept",t.contains("Lob review")&&t.contains("Paywall Testing!!!")); ck("each in own section",want.allSatisfy{w in SyncCore.lines(t).contains{$0.person==w.person&&SyncCore.task($0.text)?.text==w.text}}); ck("open apps moved to Dec 23",ss.allSatisfy{$0.dateString=="2026-12-23"&&$0.text==t}); ck("Dec 22 untouched",srv(D)==real[D]!["content"] as! String)
   ss[1].edited(ss[1].text.replacingOccurrences(of:"- [ ] LOB\n",with:"")); run(4); let late=NoteStore(baseDir:dir()); run(5); ck("deleted task doesn't come back when someone opens later",!srv("2026-12-23").contains("LOB\n")&&late.text==srv("2026-12-23"))
  case "gap": // nobody opens for 3 days, one day planned
   seed(D,tmpl.replacingOccurrences(of:"## Rohit\n\n### No Sleep\n",with:"## Rohit\n\n### No Sleep\n- [ ] old one\n- [x] finished\n")); seed("2026-12-24",tmpl.replacingOccurrences(of:"## Ayush\n\n### No Sleep\n",with:"## Ayush\n\n### No Sleep\n- [ ] planned\n")); clock("2026-12-26 10:00:00"); let a=NoteStore(baseDir:dir()); run(4); let t=srv("2026-12-26"); ck("carries over a gap",t.contains("old one")&&t.contains("planned") && !t.contains("finished"),t); _=a
  case "offline":
   seed(D,tmpl); let h=dir(); var a:NoteStore?=NoteStore(baseDir:h); run(3); ctl(["down":1]); add(a!,"Ayush","typed offline"); run(8); ck("tells you it's offline",!a!.syncMessage.isEmpty); ck("text not wiped",a!.text.contains("typed offline")); a!.save(); a=nil
   seed(D,srv(D).replacingOccurrences(of:"## Rohit\n\n### No Sleep\n",with:"## Rohit\n\n### No Sleep\n- [ ] rohit meanwhile\n")); ctl(["down":0]); let b=NoteStore(baseDir:h); run(4); let t=srv(D); ck("after restart both survive",n(t,"typed offline")==1&&n(t,"rohit meanwhile")==1&&b.text==t,t); ck("warning cleared",b.syncMessage.isEmpty)
   ctl(["down":1]); add(b,"Ayush","left behind"); b.goToNextDay(); run(3); ctl(["down":0]); run(4); ck("edit on a page I left still sends",srv(D).contains("left behind"))
  case "opening":
   seed(D,real[D]!["content"] as! String); let h=dir(); try! FileManager.default.createDirectory(at:h.appendingPathComponent("Daily"),withIntermediateDirectories:true); try! (tmpl+"\n- [ ] weeks old").write(to:h.appendingPathComponent("Daily/\(D).md"),atomically:true,encoding:.utf8)
   let a=NoteStore(baseDir:h); run(3); a.goToNextDay(); a.goToNextDay(); a.goToToday(); a.switchNotebook(to:"Weekly goals"); a.goToNextDay(); a.switchNotebook(to:"Daily"); a.goToToday(); run(4)
   ck("opening and browsing uploads nothing",puts().isEmpty,"\(puts())"); ck("stale copy replaced",a.text==srv(D)); a.switchNotebook(to:"Weekly goals"); a.edited(a.text.replacingOccurrences(of:"Rohit:\n",with:"Rohit:\n- [ ] wk\n")); run(3); ck("weekly page saves under Sunday Dec 20",srv("2026-12-20","Weekly goals").contains("wk"))
  case "notebooks":
   _=http("PUT","deletedNotebooks/test.json",true); ctl(["delay":0.3]); let a=NoteStore(baseDir:dir()),b=NoteStore(baseDir:dir()); run(3); a.createNotebook(name:"test"); a.edited("- [ ] hello"); run(7); ck("re-using a deleted name works",a.currentNotebook=="test"&&a.text=="- [ ] hello"&&a.notebooks.contains("test")); ck("shows up for others",b.notebooks.contains("test"),"\(b.notebooks)"); b.switchNotebook(to:"test"); run(3); ck("content reaches others",b.text=="- [ ] hello"); a.edited("- [ ] hello again"); a.deleteNotebook(name:"test"); run(8); ck("deleted for everyone",!a.notebooks.contains("test") && !b.notebooks.contains("test")&&b.currentNotebook=="Daily"); ck("not re-uploaded",http("GET","notebooks/test.json") is NSNull&&http("GET","notebookList/test.json") is NSNull)
  case "outdated":
   seed(D,tmpl); _=http("PUT","minBuild.json","2099-01-01"); let a=NoteStore(baseDir:dir()); run(3); add(a,"Ayush","nope"); run(4); ck("old build can't upload",puts().isEmpty); ck("says so",a.syncMessage.contains("Update")); ck("keeps text",a.text.contains("nope"))
  case "editor": // the real text view
   _=NSApplication.shared; seed(D,tmpl); let s=NoteStore(baseDir:dir()); run(3); let hv=NSHostingView(rootView:RichEditorView(store:s)); let w=NSWindow(contentRect:NSRect(x:0,y:0,width:400,height:500),styleMask:.titled,backing:.buffered,defer:false); w.contentView=hv; run(0.5); let tv=MarkdownNSTextView.active!; func ty(_ x:String){ for ch in x { tv.insertText(String(ch),replacementRange:tv.selectedRange()); run(0.02)} }
   let ns={tv.string as NSString}; tv.setSelectedRange(NSRange(location:NSMaxRange(ns().range(of:"### No Sleep",range:NSRange(location:ns().range(of:"## Rohit").location,length:60))),length:0)); tv.insertNewline(nil); ty("one 🎉"); tv.insertNewline(nil); ty("tw"); seed(D,SyncCore.addCarried([("Ayush","No Sleep","added above 🎉"),("Ayush","No Sleep","x2")],to:srv(D))); run(5); ty("o"); run(4); let t=srv(D); ck("Return makes checkboxes; cursor stays on my line when lines arrive above",t.contains("- [ ] one 🎉\n- [ ] two\n")&&n(t,"x2")==1,t); tv.insertNewline(nil); tv.insertNewline(nil); ck("Return twice leaves a blank line",tv.string.contains("- [ ] two\n\n"),tv.string)
   let r=ns().lineRange(for:ns().range(of:"one 🎉")); tv.onCheckboxToggle?(r); run(4); ck("ticking a box works and syncs",srv(D).contains("- [x] one 🎉")&&n(srv(D),"one 🎉")==1,srv(D)); ck("screen = server",tv.string==srv(D))
  default: fatalError() }
  exit(fails==0 ? 0:1)
 }}
