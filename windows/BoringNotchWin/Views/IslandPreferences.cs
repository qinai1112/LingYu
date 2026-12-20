using System;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Input;
using System.Windows.Threading;
using BoringNotchWin.Models;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views;

internal static class IslandPreferences
{
    internal static readonly string[] Labels={"首页","暂存架","截录","翻译","剪贴板","计算器","转换","快传"};
    internal static int[] Order=>(SettingsService.Shared.Current.IslandOrder??Array.Empty<int>()).Concat(Enumerable.Range(0,8)).Where(i=>i>=0&&i<8).Distinct().ToArray();
    internal static int Default=>Math.Clamp(SettingsService.Shared.Current.IslandDefault,0,7);
    internal static void Edit(Window owner)
    {
        var cfg=SettingsService.Shared.Current;
        var order=Order;
        int hidden=cfg.IslandHidden,first=Default;
        var body=new StackPanel{Margin=new Thickness(22)};
        var win=new Window{Owner=owner,Title="灵屿 · 顶部功能",Content=body,Width=410,SizeToContent=SizeToContent.Height,ResizeMode=ResizeMode.NoResize,WindowStartupLocation=WindowStartupLocation.CenterOwner,Background=new SolidColorBrush(Color.FromRgb(21,24,30))};
        Button Btn(string label,Action action)
        {
            var b=new Button{Content=label,Style=(Style)owner.FindResource("NotchPillButton"),Margin=new Thickness(5,0,0,0),Height=27};
            b.Click+=(_,_)=>action();return b;
        }
        void Draw()
        {
            body.Children.Clear();
            body.Children.Add(new TextBlock{Text="勾选显示 · 隐藏的页面可从「更多」访问",Foreground=Brushes.LightGray,Margin=new Thickness(0,0,0,15)});
            foreach(int id in order)
            {
                int n=Array.IndexOf(order,id);
                var row=new StackPanel{Orientation=Orientation.Horizontal,Margin=new Thickness(0,4,0,4)};
                var check=new CheckBox{Content=Labels[id],Width=115,Foreground=Brushes.White,VerticalAlignment=VerticalAlignment.Center,IsChecked=(hidden&(1<<id))==0};
                check.Click+=(_,_)=>{hidden^=1<<id;if((hidden&255)==255)hidden&=~(1<<id);if((hidden&(1<<first))!=0)first=order.First(i=>(hidden&(1<<i))==0);Draw();};
                row.Children.Add(check);
                void Shift(int j){if(j>=0&&j<8){(order[n],order[j])=(order[j],order[n]);Draw();}}
                row.Children.Add(Btn("↑",()=>Shift(n-1)));row.Children.Add(Btn("↓",()=>Shift(n+1)));
                row.Children.Add(Btn(id==first?"✓ 默认页":"设为默认",()=>{first=id;hidden&=~(1<<id);Draw();}));
                body.Children.Add(row);
            }
            var bottom=new StackPanel{Orientation=Orientation.Horizontal,Margin=new Thickness(0,16,0,0)};
            bottom.Children.Add(Btn("恢复默认",()=>{order=Enumerable.Range(0,8).ToArray();hidden=first=0;Draw();}));
            bottom.Children.Add(Btn("保存并应用",()=>{cfg.IslandOrder=order;cfg.IslandHidden=hidden;cfg.IslandDefault=first;cfg.LastTabIndex=first;SettingsService.Shared.Save();win.Close();}));
            body.Children.Add(bottom);
        }
        Draw();win.ShowDialog();
    }
}

public partial class NotchWindow
{
    private string? layout;
    private Point hoverAnchor;
    private long scrollUntil;
    private bool undoFocus;
    private readonly DispatcherTimer feedbackTimer=new(){Interval=TimeSpan.FromSeconds(5)};
    private Action? bannerAction;
    private long lastProgress;
    private void IncomingProgress()
    {
        long now=Environment.TickCount64;
        if(now-System.Threading.Interlocked.Read(ref lastProgress)<350)return;
        System.Threading.Interlocked.Exchange(ref lastProgress,now);
        Dispatcher.BeginInvoke(()=>{
            var transfer=LanTransferService.Shared.ActiveTransfer;
            if(_isExpanded && transfer!=null && (Banner.Visibility!=Visibility.Visible || bannerAction==null))
                ShowFeedback($"{(transfer.Direction=="download"?"发送":"接收")} · {transfer.FileName}   {transfer.Percent}%");
        });
    }
    private void Operation(string text,string? label,Action? run)
    {
        if(!_isExpanded)ShowClosedToast(text);
        else ShowFeedback(text,false,label,run);
    }
    private void WireIsland()
    {
        void InputResult(bool ok)=>Dispatcher.BeginInvoke(()=>{
            if(ok){ShowClosedToast("已发送显示器切换指令");return;}
            string hint=DisplayControlService.Shared.LastDdcErrorHint;
            ShowClosedToast(string.IsNullOrEmpty(hint)?"显示器切换失败，请检查 DDC/CI":$"显示器切换失败（{hint}），请检查 DDC/CI");
        });
        void AudioToast(string msg)=>Dispatcher.BeginInvoke(()=>ShowClosedToast(msg));
        DisplayControlService.Shared.InputResult+=InputResult;
        AudioControlService.Shared.StatusToast+=AudioToast;
        Closed+=(_,_)=>{DisplayControlService.Shared.InputResult-=InputResult;AudioControlService.Shared.StatusToast-=AudioToast;};
        OperationFeedback.Posted+=Operation;
        LanTransferService.Shared.TransferProgressChanged+=IncomingProgress;
        Closed+=(_,_)=>{OperationFeedback.Posted-=Operation;LanTransferService.Shared.TransferProgressChanged-=IncomingProgress;};
        MediaActions.Changed+=OnMediaFeedback;
        Closed+=(_,_)=>{MediaActions.Changed-=OnMediaFeedback;feedbackTimer.Stop();};
        PreviewKeyDown+=MediaActions.Key;
        PreviewMouseWheel+=(_,_)=>scrollUntil=Environment.TickCount64+250;
        feedbackTimer.Tick+=(_,_)=>{feedbackTimer.Stop();if(Banner.IsMouseOver){feedbackTimer.Start();return;}Banner.Visibility=Visibility.Collapsed;};
        BannerUndo.Click+=(_,_)=>MediaActions.Undo();
        BannerLibrary.Click+=(_,_)=>{
            var action=bannerAction;
            bannerAction=null;
            // Dismiss the old UI before retry: the action can synchronously publish a new result.
            feedbackTimer.Stop();Banner.Visibility=Visibility.Collapsed;
            try{action?.Invoke();}catch(Exception ex){ShowFeedback(ex.Message);}
        };
        Deactivated+=(_,_)=>{if(undoFocus){undoFocus=false;DisableKeyboardActivation();}};
    }
    private void OnMediaFeedback(string message,bool undo)
    {
        if (!undo)
        {
            if (!_isExpanded) ShowClosedToast(message);
            else ShowFeedback(message);
            return;
        }
        if (!_isExpanded) return;
        if(undo && IslandShell.IsMouseOver && !_allowKeyboardActivation)
        {
            undoFocus=true;EnableKeyboardActivationForCurrentSession();
            Keyboard.Focus(this);
        }
    }
    private void ShowFeedback(string text,bool undo=false,string? label=null,Action? run=null)
    {
        bannerAction=undo?LibraryWindow.Open:run;
        BannerLibrary.Content=undo?"查看":label;
        BannerText.Text=text;
        BannerUndo.Visibility=undo?Visibility.Visible:Visibility.Collapsed;
        BannerLibrary.Visibility=bannerAction!=null?Visibility.Visible:Visibility.Collapsed;
        Banner.Visibility=Visibility.Visible;
        feedbackTimer.Stop();feedbackTimer.Start();
    }
    private void ApplyTabs()
    {
        var cfg=SettingsService.Shared.Current;
        var key=string.Join(",",IslandPreferences.Order)+":"+cfg.IslandHidden+":"+IslandPreferences.Default;
        if(layout==key)return;
        bool changed=layout!=null;
        layout=key;
        var buttons=new[]{TabHome,TabShelf,TabCapture,TabTranslate,TabClipboard,TabCalc,TabConvert,TabTransfer};
        var menu=new ContextMenu();
        TabsBar.Children.Clear();
        foreach(int i in IslandPreferences.Order)
        {
            var b=buttons[i];
            bool visible=(cfg.IslandHidden&(1<<i))==0||i==IslandPreferences.Default;
            b.Visibility=visible?Visibility.Visible:Visibility.Collapsed;
            TabsBar.Children.Add(b);
            if(!visible)
            {
                var item=new MenuItem{Header=IslandPreferences.Labels[i]};
                item.Click+=(_,_)=>SelectTab((NotchTab)i);
                menu.Items.Add(item);
            }
        }
        if(menu.Items.Count>0)
        {
            var more=new Button{Content="•••",ToolTip="更多",Style=(Style)FindResource("NotchPillButton"),ContextMenu=menu};
            menu.Closed+=(_,_)=>{if(!IslandShell.IsMouseOver)_hoverCloseTimer.Start();};
            more.Click+=(_,_)=>{menu.PlacementTarget=more;menu.IsOpen=true;};
            TabsBar.Children.Add(more);
        }
        if(changed)SelectTab((NotchTab)IslandPreferences.Default);
    }
}
