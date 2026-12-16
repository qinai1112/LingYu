using System;
using System.Collections.Generic;
using System.Linq;
using System.IO;
using System.Diagnostics;
using System.ComponentModel;
using System.Security.Cryptography;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views;

public partial class LibraryWindow : Window
{
    private sealed class Tile(string file,string kind,DateTime date,long bytes) : INotifyPropertyChanged
    {
        public string File=>file;
        public string Name=>Path.GetFileName(file);
        public string Kind=>kind;
        public long Size=>bytes;
        public DateTime Date=>date;
        public bool Movie=>Path.GetExtension(file).Equals(".mp4",StringComparison.OrdinalIgnoreCase);
        public string Fallback=>Preview==null?(Movie?"▶ 录屏":"图片"):"";
        public string Detail {get {var mark=MediaActions.Store.Get(file);return $"{(mark.Star?"★ ":"")}{kind}  {date:MM/dd HH:mm}  {mark.Tag}";}}
        public ImageSource? Preview {get;private set;}
        public event PropertyChangedEventHandler? PropertyChanged;
        public void Set(ImageSource? image){Preview=image;PropertyChanged?.Invoke(this,new(nameof(Preview)));PropertyChanged?.Invoke(this,new(nameof(Fallback)));}
    }
    private static LibraryWindow? instance;
    public static void Open()
    {
        instance??=new LibraryWindow();
        instance.Show();
        if(instance.WindowState==WindowState.Minimized)instance.WindowState=WindowState.Normal;
        instance.Activate();
        instance.Scan();
    }
    private List<Tile> tiles=new();
    private readonly Dictionary<string,string> words=new();
    private readonly HashSet<string> duplicates=new();
    private CancellationTokenSource scan=new();
    private string Page=>Section.SelectedItem as string??"全部";
    private Tile[] Selected=>GridFiles.SelectedItems.Cast<Tile>().ToArray();
    private LibraryWindow()
    {
        InitializeComponent();
        Section.ItemsSource=new[]{"全部","截图","录屏","剪贴板","收藏","重复","最近删除"};
        Section.SelectedIndex=0;
        Section.SelectionChanged+=(_,_)=>{pageIndex=0;Filter();};
        Query.TextChanged+=(_,_)=>{pageIndex=0;Filter();};
        GridFiles.SelectionChanged+=(_,_)=>UpdateStats();
        PreviewKeyDown+=MediaActions.Key;
        MediaActions.Changed+=Changed;
        Closed+=(_,_)=>{scan.Cancel();previews.Cancel();MediaActions.Changed-=Changed;instance=null;};
        Notice.Text="Ctrl 多选 · 双击打开 · 搜索文件名、日期和标签 · 剪贴板图片随历史保留";
    }
    private void Changed(string message,bool undo){Notice.Text=message;Scan();}
    private void Reload(object sender,RoutedEventArgs e)=>Scan();
    private async void Scan()
    {
        scan.Cancel();scan=new();
        var token=scan.Token;
        previews.Cancel();
        var clips=ClipboardService.Shared.Entries.Where(c=>c.IsImage).Select(c=>Path.Combine(AppPaths.LocalDataDir,"ClipboardImages",c.Id+".png")).ToArray();
        var shots=ScreenshotService.Shared.ScreenshotsDirectory;
        var movies=ScreenRecorderService.Shared.RecordingsDirectory;
        try
        {
            var result=await Task.Run(()=>{
                var files=new List<Tile>();
                void Add(string f,string kind,DateTime? date=null)
                {
                    token.ThrowIfCancellationRequested();
                    try{
                        var info=new FileInfo(f);
                        if(MediaStore.Supported(f)&&info.Exists&&!info.Attributes.HasFlag(FileAttributes.ReparsePoint))
                            files.Add(new(f,kind,date??info.CreationTime,info.Length));
                    }catch(IOException){}
                }
                foreach(var f in Directory.GetFiles(shots))Add(f,"截图");
                foreach(var f in Directory.GetFiles(movies))Add(f,"录屏");
                foreach(var f in clips)Add(f,"剪贴板");
                foreach(var f in MediaActions.Store.Recent())Add(f.path,"最近删除",f.date);
                return files.OrderByDescending(t=>t.Date).ToList();
            },token);
            if(token.IsCancellationRequested)return;
            tiles=result;
            Filter();
        }catch(OperationCanceledException){}catch(Exception ex){Notice.Text=ex.Message;}
    }
    private const int PageSize=60;
    private int pageIndex;
    private Tile[] filtered=Array.Empty<Tile>();
    private CancellationTokenSource previews=new();
    private void GoNext(object sender,RoutedEventArgs e){pageIndex++;ShowPage();}
    private void GoBack(object sender,RoutedEventArgs e){pageIndex--;ShowPage();}
    private async void ShowPage()
    {
        previews.Cancel();previews=new();
        var token=previews.Token;
        pageIndex=Math.Clamp(pageIndex,0,Math.Max(0,(filtered.Length-1)/PageSize));
        Back.IsEnabled=pageIndex>0;Next.IsEnabled=(pageIndex+1)*PageSize<filtered.Length;
        if(GridFiles.ItemsSource is Tile[] previous)foreach(var old in previous)old.Set(null);
        var visible=filtered.Skip(pageIndex*PageSize).Take(PageSize).ToArray();
        GridFiles.ItemsSource=visible;
        if(visible.Length>0)GridFiles.ScrollIntoView(visible[0]);
        UpdateStats();
        foreach(var t in visible.OrderBy(t=>t.Movie))
        {
            if(token.IsCancellationRequested)return;
            try
            {
                ImageSource? image;
                if(t.Movie)
                {
                    await ScreenRecorderService.Shared.EnsureInitializedAsync();
                    image=ScreenRecorderService.Shared.Items.FirstOrDefault(i=>i.FilePath==t.File)?.Thumbnail;
                }
                else image=await Task.Run(()=>MediaThumbs.Load(t.File,240),token);
                if(!token.IsCancellationRequested)t.Set(image);
            }
            catch(OperationCanceledException){return;}
            catch(Exception ex){Debug.WriteLine(ex.Message);}
        }
    }
    private void UpdateStats()
    {
        Stats.Text=$"{filtered.Length} 项   ·   {filtered.Sum(t=>t.Size)/1048576.0:F1} MB   ·   第 {pageIndex+1} / {Math.Max(1,(filtered.Length+PageSize-1)/PageSize)} 页   ·   已选 {GridFiles.SelectedItems.Count} 项";
    }
    private void Filter()
    {
        string q=Query.Text.Trim();
        var page=Page;
        filtered=tiles.Where(t=>(t.Kind=="最近删除")== (page=="最近删除") &&
            (page=="全部"||page==t.Kind||page=="收藏"&&MediaActions.Store.Get(t.File).Star||page=="重复"&&duplicates.Contains(t.File)) &&
            (q.Length==0||$"{t.Name} {t.Date:yyyy-MM-dd} {t.Detail} {words.GetValueOrDefault(t.File)}".Contains(q,StringComparison.OrdinalIgnoreCase))).ToArray();
        ShowPage();
        if(page!="最近删除" && Notice.Text.StartsWith("新删除"))Notice.Text="Ctrl 多选 · 双击打开 · 剪贴板图片随历史保留";
        if(page=="最近删除" && !Notice.Text.StartsWith("已恢复"))Notice.Text="新删除的文件保留 7 天，之后转至系统回收站。旧版暂存文件可手动恢复。";
    }
    private void All(object s,RoutedEventArgs e)=>GridFiles.SelectAll();
    private void Reveal(object s,RoutedEventArgs e){if(Selected.FirstOrDefault() is {} t)ShelfService.RevealInExplorer(t.File);}
    private void OpenItem(object s,MouseButtonEventArgs e)
    {
        if(e.ClickCount!=2 || ((FrameworkElement)s).DataContext is not Tile t)return;
        try{Process.Start(new ProcessStartInfo(t.File){UseShellExecute=true});}catch(Exception ex){Notice.Text=ex.Message;}
    }
    private void Mark(Func<MediaStore.Mark,MediaStore.Mark> edit)
    {
        if(Page=="最近删除"||Selected.Length==0)return;
        try{MediaActions.Store.Set(Selected.Select(t=>t.File),edit);Filter();}catch(Exception ex){Notice.Text=ex.Message;}
    }
    private void Star(object s,RoutedEventArgs e)
    {
        bool add=!Selected.All(t=>MediaActions.Store.Get(t.File).Star);
        Mark(m=>m with {Star=add});
    }
    private void TagFiles(object s,RoutedEventArgs e)
    {
        if(Selected.Length==0||Page=="最近删除")return;
        string tag=Microsoft.VisualBasic.Interaction.InputBox("输入标签，输入 - 清除标签","灵屿 · 素材标签",MediaActions.Store.Get(Selected[0].File).Tag).Trim();
        if(tag.Length>0)Mark(m=>m with {Tag=tag=="-"?"":tag});
    }
    private void Remove(object s,RoutedEventArgs e)
    {
        if(Page=="最近删除")return;
        var paths=Selected.Where(t=>t.Kind!="剪贴板").Select(t=>t.File).ToArray();
        if(paths.Length==0){Notice.Text="请选择截图或录屏，剪贴板原件只读";return;}
        MediaActions.Delete(paths,true);
    }
    private void Undo(object s,RoutedEventArgs e)=>MediaActions.Undo();
    private void Restore(object s,RoutedEventArgs e)
    {
        if(Page=="最近删除")MediaActions.Restore(Selected.Select(t=>t.File));
        else Notice.Text="请在最近删除中选择要恢复的素材";
    }
    private void Compare(object s,RoutedEventArgs e)
    {
        var pair=Selected;
        if(pair.Length!=2||pair.Any(t=>t.Movie)){Notice.Text="按住 Ctrl 选择两张图片";return;}
        new CompareWindow(pair[0].File,pair[1].File){Owner=this}.ShowDialog();
    }
    private void Duplicates(object s,RoutedEventArgs e)=>Analyze(false);
    private void IndexText(object s,RoutedEventArgs e)=>Analyze(true);
    private bool busy;
    private async void Analyze(bool ocr)
    {
        if(busy)return;
        busy=true;
        var ct=scan.Token;
        var seen=new Dictionary<string,string>();
        var matches=new HashSet<string>();
        int done=0,failed=0;
        try{
            var images=tiles.Where(t=>!t.Movie&&t.Kind!="最近删除").ToArray();
            foreach(var t in images)
            {
                ct.ThrowIfCancellationRequested();
                Notice.Text=$"正在{(ocr?"识别文字":"查重")} · {++done} / {images.Length}";
                try{
                    if(ocr)
                    {
                        var text=await Task.Run(()=>ImageToolsService.RecognizeTextOfflineAsync(t.File),ct);
                        if(text.Ok)words[t.File]=text.TextOrError;else failed++;
                    }
                    else
                    {
                        using var stream=File.OpenRead(t.File);
                        var hash=Convert.ToHexString(await SHA256.HashDataAsync(stream,ct));
                        if(seen.TryGetValue(hash,out var original)){matches.Add(original);matches.Add(t.File);}
                        else seen[hash]=t.File;
                    }
                }catch(IOException){failed++;}
            }
            ct.ThrowIfCancellationRequested();
            if(!ocr){duplicates.Clear();duplicates.UnionWith(matches);Query.Clear();Section.SelectedItem="重复";}
            Filter();
            Notice.Text=(ocr?$"本次窗口已索引 {done-failed} 张图片，可搜索画面文字":$"发现 {matches.Count} 张内容相同的图片")+(failed>0?$" · 跳过 {failed} 张":"");
        }catch(OperationCanceledException){}catch(Exception ex){Notice.Text=ex.Message;}finally{busy=false;}
    }
}
