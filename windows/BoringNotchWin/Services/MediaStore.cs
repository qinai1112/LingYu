using System;
using System.IO;
using System.Linq;
using System.Collections.Generic;
using System.Text.Json;

namespace BoringNotchWin.Services;

internal sealed class MediaStore
{
    public record Mark(bool Star, string Tag);
    public record Result(int Count,int Failed,string Message);
    private readonly string[] roots;
    private readonly string index;
    private readonly Dictionary<string,Mark> marks = new(StringComparer.OrdinalIgnoreCase);
    private readonly Stack<(DateTime expiry,List<string> files)> history = new();
    public MediaStore(string home)
    {
        roots = new[]{"Screenshots","Recordings"}.Select(n=>Path.GetFullPath(Path.Combine(home,n))).ToArray();
        index=Path.Combine(home,"media-marks.json");
        if(File.Exists(index))
        {
            try { foreach(var p in JsonSerializer.Deserialize<Dictionary<string,Mark>>(File.ReadAllText(index))!) marks[p.Key]=p.Value; }
            catch { ReadError=true; }
        }
    }
    public bool ReadError {get;}
    public Mark Get(string file)=>marks.GetValueOrDefault(file,new(false,""));
    public void Set(IEnumerable<string> files,Func<Mark,Mark> change)
    {
        if(ReadError) throw new IOException("收藏记录无法读取，请检查 media-marks.json");
        var copy=new Dictionary<string,Mark>(marks,marks.Comparer);
        foreach(var f in files)
        {
            var m=change(Get(f));
            if(!m.Star && m.Tag.Length==0) copy.Remove(f); else copy[f]=m;
        }
        File.WriteAllText(index+".tmp",JsonSerializer.Serialize(copy));
        File.Move(index+".tmp",index,true);
        marks.Clear();
        foreach(var kv in copy) marks.Add(kv.Key,kv.Value);
    }
    public static bool Supported(string f)=>Path.GetExtension(f).ToLowerInvariant() is ".png" or ".jpg" or ".jpeg" or ".bmp" or ".webp" or ".tif" or ".tiff" or ".mp4" or ".gif";
    private static bool SafeDir(string p)=>Directory.Exists(p) && !File.GetAttributes(p).HasFlag(FileAttributes.ReparsePoint);
    private static string Trash(string root)=>Path.Combine(root,"最近删除");
    private static bool Batch(string dir,out DateTime stamp)
    {
        stamp=default;
        var parts=Path.GetFileName(dir).Split('_');
        if(parts.Length!=2 || !Guid.TryParseExact(parts[1],"N",out _) || !long.TryParse(parts[0],out long ticks) || ticks<=0 || ticks>DateTime.MaxValue.Ticks) return false;
        stamp=new DateTime(ticks,DateTimeKind.Utc);
        return true;
    }
    public IEnumerable<(string path,DateTime date)> Recent()
    {
        foreach(var root in roots)
        {
            var t=Trash(root);
            if(!SafeDir(t)) continue;
            foreach(var f in Directory.GetFiles(t).Where(Supported)) yield return(f,File.GetLastWriteTime(f));
            foreach(var d in Directory.GetDirectories(t))
                if(Batch(d,out var stamp) && SafeDir(d))
                    foreach(var f in Directory.GetFiles(d).Where(Supported)) yield return(f,stamp.ToLocalTime());
        }
    }
    public void Retire(Action<string> recycle)
    {
        foreach(var root in roots)
        {
            var t=Trash(root);
            if(!SafeDir(t)) continue;
            foreach(var d in Directory.GetDirectories(t))
            {
                if(!Batch(d,out var stamp)|| !SafeDir(d) || stamp>DateTime.UtcNow.AddDays(-7)) continue;
                foreach(var f in Directory.GetFiles(d).Where(Supported))
                    if(!File.GetAttributes(f).HasFlag(FileAttributes.ReparsePoint)) recycle(f);
                if(!Directory.EnumerateFileSystemEntries(d).Any()) Directory.Delete(d);
            }
        }
    }
    public Result Remove(IEnumerable<string> paths,bool manual=true)
    {
        var moved=new List<string>();
        int failed=0;
        string batch=$"{DateTime.UtcNow.Ticks}_{Guid.NewGuid():N}";
        foreach(var p in paths.Distinct(StringComparer.OrdinalIgnoreCase).ToArray())
        {
            try
            {
                var root=Path.GetDirectoryName(Path.GetFullPath(p))!;
                if(ReadError || !roots.Contains(root,StringComparer.OrdinalIgnoreCase) || !Supported(p) || Get(p).Star ||
                    File.GetAttributes(p).HasFlag(FileAttributes.ReparsePoint)) { failed++;continue; }
                var dir=Path.Combine(Trash(root),batch);
                Directory.CreateDirectory(Trash(root));
                if(!SafeDir(Trash(root))) throw new IOException();
                Directory.CreateDirectory(dir);
                var target=Path.Combine(dir,Path.GetFileName(p));
                File.Move(p,target);
                moved.Add(target);
            }
            catch { failed++; }
        }
        Prune();
        if(manual && moved.Count>0) history.Push((DateTime.UtcNow.AddSeconds(60),moved));
        return new(moved.Count,failed,$"已移入最近删除 {moved.Count} 项"+(failed>0?$" · {failed} 项保留":""));
    }
    private void Prune()
    {
        while(history.TryPeek(out var h) && (h.expiry<=DateTime.UtcNow || !h.files.Any(File.Exists))) history.Pop();
    }
    public bool CanUndo { get {Prune(); return history.Count>0;} }
    public Result Undo()=>CanUndo?Restore(history.Pop().files.Where(File.Exists)):new(0,0,"没有可撤销的操作");
    public Result Restore(IEnumerable<string> paths)
    {
        int count=0,failed=0;
        foreach(var p in paths.Distinct(StringComparer.OrdinalIgnoreCase).ToArray())
        {
            try
            {
                var dir=Path.GetDirectoryName(Path.GetFullPath(p))!;
                var t=Batch(dir,out _)?Path.GetDirectoryName(dir)!:dir;
                var root=roots.First(r=>string.Equals(Trash(r),t,StringComparison.OrdinalIgnoreCase));
                if(!SafeDir(dir)||!SafeDir(t)||!Supported(p)||File.GetAttributes(p).HasFlag(FileAttributes.ReparsePoint)) throw new IOException();
                var dest=Path.Combine(root,Path.GetFileName(p));
                for(int i=1;File.Exists(dest);i++) dest=Path.Combine(root,$"{Path.GetFileNameWithoutExtension(p)}_已恢复_{i}{Path.GetExtension(p)}");
                File.Move(p,dest);
                count++;
                if(dir!=t) try {Directory.Delete(dir,false);} catch(IOException) {}
            }
            catch { failed++; }
        }
        return new(count,failed,$"已恢复 {count} 项"+(failed>0?$" · {failed} 项未恢复":""));
    }
}
