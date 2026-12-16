using System;
using System.IO;
using System.Linq;
using System.Collections.Generic;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Input;
using System.Windows.Controls.Primitives;
using System.Windows.Media.Imaging;
using Microsoft.VisualBasic.FileIO;

namespace BoringNotchWin.Services;
internal static class MediaActions
{
    public static readonly MediaStore Store=new(AppPaths.LocalDataDir);
    public static event Action<string,bool>? Changed;
    public static void Cleanup()
    {
        _=Task.Run(()=>{
            try { Store.Retire(f=>FileSystem.DeleteFile(f,UIOption.OnlyErrorDialogs,RecycleOption.SendToRecycleBin, UICancelOption.ThrowException)); }
            catch(Exception e){System.Diagnostics.Debug.WriteLine(e.Message);}
        });
    }
    public static void Delete(IEnumerable<string> files,bool confirm=false)
    {
        var list=files.Distinct().Where(p=>!Store.Get(p).Star).ToArray();
        if(list.Length==0){Changed?.Invoke("收藏的素材已保留，请先取消收藏",false);return;}
        if(confirm && MessageBox.Show($"将 {list.Length} 项移入最近删除？收藏保留，7 天后转至回收站。","灵屿 · 素材库",MessageBoxButton.YesNo,MessageBoxImage.Warning,MessageBoxResult.No)!=MessageBoxResult.Yes)return;
        Refresh(Store.Remove(list),true);
    }
    public static void Restore(IEnumerable<string> files)=>Refresh(Store.Restore(files),false);
    public static void Undo()=>Refresh(Store.Undo(),false);
    public static void Key(object sender,KeyEventArgs e)
    {
        if(e.Key!=System.Windows.Input.Key.Z || Keyboard.Modifiers!=ModifierKeys.Control || e.IsRepeat ||
            Keyboard.FocusedElement is TextBoxBase || !Store.CanUndo)return;
        e.Handled=true;
        Undo();
    }
    private static void Refresh(MediaStore.Result r,bool deleting)
    {
        if(r.Count>0)
        {
            ScreenshotService.Shared.LoadSavedScreenshots();
            ScreenRecorderService.Shared.RefreshLibrary();
        }
        Changed?.Invoke(Store.ReadError?"收藏文件无法读取，未执行删除":r.Message,deleting && r.Count>0);
    }
}

internal static class MediaThumbs
{
    private static readonly Dictionary<(string,long,long,int),BitmapSource> cache=new();
    private static readonly LinkedList<(string,long,long,int)> order=new();
    public static long Bytes {get;private set;}
    private const int Limit=18*1024*1024;
    public static void Clear(){lock(cache){cache.Clear();order.Clear();Bytes=0;}}
    public static BitmapSource Load(string path,int size)
    {
        var f=new FileInfo(path);
        var key=(path,f.LastWriteTimeUtc.Ticks,f.Length,size);
        lock(cache) if(cache.TryGetValue(key,out var hit)){order.Remove(key);order.AddLast(key);return hit;}
        using var stream=File.OpenRead(path);
        var source=BitmapFrame.Create(stream,BitmapCreateOptions.DelayCreation,BitmapCacheOption.None);
        int w=source.PixelWidth,h=source.PixelHeight;
        stream.Position=0;
        var img=new BitmapImage();
        img.BeginInit();
        img.CacheOption=BitmapCacheOption.OnLoad;
        img.StreamSource=stream;
        if(w>=h)img.DecodePixelWidth=Math.Min(size,w);else img.DecodePixelHeight=Math.Min(size,h);
        img.EndInit();img.Freeze();
        if(size<=400)lock(cache)
        {
            if(cache.ContainsKey(key))return cache[key];
            cache[key]=img;order.AddLast(key);
            Bytes+=4L*img.PixelWidth*img.PixelHeight;
            while(Bytes>Limit && order.First!=null)
            {
                var k=order.First.Value;
                Bytes-=4L*cache[k].PixelWidth*cache[k].PixelHeight;
                cache.Remove(k);order.RemoveFirst();
            }
        }
        return img;
    }
}
