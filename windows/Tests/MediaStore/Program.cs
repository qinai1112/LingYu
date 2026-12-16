using BoringNotchWin.Services;
using BoringNotchWin.Models;
var dir=Directory.CreateTempSubdirectory().FullName;
void Check(bool ok){if(!ok)throw new Exception("media regression");}
try{
    var shots=Directory.CreateDirectory(Path.Combine(dir,"Screenshots")).FullName;
    var movies=Directory.CreateDirectory(Path.Combine(dir,"Recordings")).FullName;
    string Make(string folder,string name){var f=Path.Combine(folder,name);File.WriteAllText(f,"original");return f;}
    var a=Make(shots,"截图.png");var b=Make(movies,"录屏.mp4");var c=Make(shots,"收藏.jpg");var external=Make(dir,"clipboard.png");
    var store=new MediaStore(dir);
    store.Set(new[]{c},_=>new(true,"工作"));
    Check(new MediaStore(dir).Get(c)==new MediaStore.Mark(true,"工作"));
    var result=store.Remove(new[]{a,b,c,external,a});
    Check(result.Count==2 && result.Failed==2 && File.Exists(c)&&File.Exists(external)&&store.CanUndo);
    Check(store.Recent().Count()==2);
    File.WriteAllText(a,"new");
    Check(store.Undo().Count==2 && File.ReadAllText(a)=="new" && File.ReadAllText(b)=="original" && !store.CanUndo);
    Check(File.ReadAllText(Path.Combine(shots,"截图_已恢复_1.png"))=="original");
    store.Remove(new[]{a,b});
    Check(store.Restore(new[]{store.Recent().First().path}).Count==1 && store.Undo().Count==1);
    var trash=Path.Combine(shots,"最近删除");
    var legacy=Make(trash,"legacy.png");
    var old=Directory.CreateDirectory(Path.Combine(trash,$"{DateTime.UtcNow.AddDays(-8).Ticks}_{Guid.NewGuid():N}")).FullName;
    var expired=Make(old,"old.png");
    store.Remove(new[]{b},false);
    var calls=new List<string>();
    store.Retire(calls.Add);
    Check(calls.SequenceEqual(new[]{expired}) && !store.CanUndo);
    Check(new MediaStore(dir).Restore(new[]{legacy}).Count==1);
    Check(store.Restore(new[]{external}).Count==0);
    Console.WriteLine("PASS batch, conflict, partial recovery, marks, expiry, legacy, path boundaries");
}finally{Directory.Delete(dir,true);}
var l=MediaPixels.Center(new byte[]{100,12,9,255},1,1,3,3);
var r=MediaPixels.Center(new byte[]{11,12,10,255},1,1,3,3);
Check(l[16]==100 && l[0]==0);
MediaPixels.Highlight(l,r);
Check(l[16]==255 && l[17]==0 && l[18]==4 && l[0]==0);
Console.WriteLine("PASS centered comparison, clipping and difference intensity");
LiveActivityItem Item(string id,string turn,string text,LiveActivityStatus status=LiveActivityStatus.Success)=>new(){
    Id=id,Title=text,TurnKey=turn,Status=status,Source=LiveActivitySource.AiAgent
};
var one=Item("agent.codex","a","完成");
AgentInbox.Add(one);
AgentInbox.Add(Item("agent.codex","a","换标题"));
AgentInbox.Add(Item("agent.codex","b","完成"));
AgentInbox.Add(Item("agent.claude","a","完成"));
AgentInbox.Add(Item("agent.claude","c","等待",LiveActivityStatus.Waiting));
Check(AgentInbox.Snapshot().Length==3);
AgentInbox.Clear();AgentInbox.Add(one);
Check(AgentInbox.Snapshot().Length==0);
for(int i=0;i<75;i++)AgentInbox.Add(Item("agent.codex","new"+i,"ok"));
Check(AgentInbox.Snapshot().Length==50&&AgentInbox.Snapshot()[0].TurnKey=="new74");
Console.WriteLine("PASS agent dedup, separate sessions, history clearing and retention limit");
