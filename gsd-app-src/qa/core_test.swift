import Foundation
@main struct T { static func main() {
 var fails = 0
 func ck(_ n:String,_ ok:Bool,_ d:String=""){ if !ok {fails+=1; print("FAIL",n,"\n",d)} else {print("ok  ",n)} }
 let B="## Ayush\n\n### No Sleep\n- [ ] a1\n- [ ] a2\n\n### Best Effort\n\n## Rohit\n\n### No Sleep\n- [ ] r1\n- [ ] \n\n### Best Effort\n"
 func rep(_ s:String,_ a:String,_ b:String)->String{ precondition(s.contains(a)); return s.replacingOccurrences(of:a,with:b)}
 let M=SyncCore.merge
 var m=M(B,rep(B,"a2","a2 more"),rep(B,"r1","r1 z")); ck("two people different sections",m.contains("a2 more")&&m.contains("r1 z"),m)
 m=M(B,rep(B,"- [ ] a1\n",""),rep(B,"r1","r1 z")); ck("delete stays deleted",!m.contains("a1")&&m.contains("r1 z"),m)
 m=M(B,rep(B,"a1","reworded"),rep(B,"- [ ] a2\n","- [ ] a2\n- [ ] new\n")); ck("reword no dup",!m.contains("a1")&&m.contains("reworded")&&m.contains("new"),m)
 m=M(B,rep(B,"- [ ] a1","- [x] a1"),rep(B,"a1","a1 b")); ck("tick+reword",m.contains("- [x] a1 b"),m)
 let la=rep(B,"- [ ] a1\n- [ ] a2\n","- [ ] a2\n- [x] a1\n"), ra=rep(B,"- [ ] a1\n- [ ] a2\n","- [ ] a1\n- [ ] a2\n- [ ] a3\n")
 m=M(B,la,ra); ck("tick-moves + add",m.components(separatedBy:"] a1").count==2&&m.contains("- [x] a1")&&m.contains("a3"),m)
 m=M(B,rep(B,"r1\n- [ ] \n","r1\n- [ ] foo\n"),rep(B,"r1\n- [ ] \n","r1\n- [ ] bar\n")); ck("same blank line keeps both",m.contains("foo")&&m.contains("bar"),m)
 m=M(B,rep(B,"- [ ] a2\n","- [ ] a2\n- [ ] uploa\n"),rep(B,"- [ ] a2\n","- [ ] a2\n- [ ] upl\n")); ck("half typed never doubles",!m.contains("] upl\n")&&m.contains("uploa"),m)
 ck("emoji cursor", { let n="## Ayush\n- [ ] 🎉🎉 party\n- [ ] x"; let o="## Ayush\n- [ ] x"; return SyncCore.moveCursor(o.utf16.count,from:o,to:n)==n.utf16.count }())
 // random fuzz: independent sections => exact composition, both orders agree
 var g=SystemRandomNumberGenerator(); var bad=0
 for _ in 0..<40000 {
  func mk(_ p:String)->[String]{ (0..<Int.random(in:0...5,using:&g)).map{"- [ ] \(p)\($0)"} }
  func mut(_ x:[String],_ tag:String)->[String]{ var x=x; for k in 0..<Int.random(in:1...4,using:&g){ switch Int.random(in:0...3,using:&g){ case 0: x.insert("- [ ] \(tag)n\(k)",at:Int.random(in:0...x.count,using:&g)); case 1 where !x.isEmpty: x.remove(at:Int.random(in:0..<x.count,using:&g)); case 2 where !x.isEmpty: let i=Int.random(in:0..<x.count,using:&g); x[i]+="e"; case 3 where !x.isEmpty: let i=Int.random(in:0..<x.count,using:&g); let s=x.remove(at:i); x.append(s.replacingOccurrences(of:"[ ]",with:"[x]")); default:break}}; return x}
  func doc(_ a:[String],_ r:[String])->String{ (["## Ayush","","### No Sleep"]+a+["","### Best Effort","","## Rohit","","### No Sleep"]+r+["","### Best Effort",""]).joined(separator:"\n")}
  let a=mk("a"),r=mk("r"),a2=mut(a,"A"),r2=mut(r,"R")
  if M(doc(a,r),doc(a2,r),doc(a,r2)) != doc(a2,r2) || M(doc(a,r),doc(a,r2),doc(a2,r)) != doc(a2,r2) {bad+=1; if bad==1{print(doc(a,r),"\n--L\n",doc(a2,r),"\n--R\n",doc(a,r2),"\n--OUT\n",M(doc(a,r),doc(a2,r),doc(a,r2)))}}
  // same section additions: nothing added is lost, no duplicate
  let x=mut(a,"X"),y=mut(a,"Y"); let mm=M(doc(a,[]),doc(x,[]),doc(y,[]))
  for t in x+y where t.contains("Xn")||t.contains("Yn"){ let k=SyncCore.task(t)!.text; let c=mm.components(separatedBy:"\n").filter{SyncCore.task($0)?.text.replacingOccurrences(of:"e",with:"").hasPrefix(k.replacingOccurrences(of:"e",with:""))==true}.count; if c != 1 {bad+=1; if bad<3{print("SAME-SECTION",k,c,"\n",doc(a,[]),"\n--\n",doc(x,[]),"\n--\n",doc(y,[]),"\n==\n",mm)}} }
 }
 ck("fuzz 40000 bad=\(bad)",bad==0)
 let d=try! JSONSerialization.jsonObject(with:Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))) as! [String:[String:Any]]
 let p=d["2026-12-22"]!["content"] as! String,t=d["2026-12-23"]!["content"] as! String
 let carry=SyncCore.unfinished(days:[p]); let out=SyncCore.addCarried(carry,to:t)
 ck("REAL Dec22->23: all \(carry.count) carried + planned kept",carry.allSatisfy{out.contains("- [ ] "+$0.text)}&&out.contains("Paywall Testing!!!")&&SyncCore.addCarried(carry,to:out)==out,out)
 print(out); print("FAILS",fails); exit(fails==0 ? 0:1)
}}
