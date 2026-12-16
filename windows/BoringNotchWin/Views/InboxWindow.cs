using System;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using BoringNotchWin.Models;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views;

internal sealed class InboxWindow:Window
{
    private static InboxWindow? current;
    private readonly StackPanel rows=new();
    public static void Open()
    {
        current??=new InboxWindow();
        current.Show();current.Activate();current.Render();
    }
    private InboxWindow()
    {
        Title="灵屿 · Agent 收件箱";Width=470;Height=520;
        WindowStartupLocation=WindowStartupLocation.CenterScreen;
        Background=new SolidColorBrush(Color.FromRgb(16,19,24));
        var root=new DockPanel{Margin=new Thickness(20)};
        var clear=ActionButton("清空本次记录",()=>{AgentInbox.Clear();Render();});
        DockPanel.SetDock(clear,Dock.Bottom);root.Children.Add(clear);
        root.Children.Add(new ScrollViewer{Content=rows,VerticalScrollBarVisibility=ScrollBarVisibility.Auto});
        Content=root;
        LiveActivityHub.Shared.StateChanged+=Update;
        Closed+=(_,_)=>{LiveActivityHub.Shared.StateChanged-=Update;current=null;};
    }
    private void Update()=>Dispatcher.BeginInvoke(Render);
    private Button ActionButton(string label,Action fn)
    {
        var b=new Button{Content=label,HorizontalAlignment=HorizontalAlignment.Left,Style=(Style)FindResource("NotchPillButton"),Margin=new Thickness(0,6,6,0)};
        b.Click+=(_,_)=>fn();return b;
    }
    private LiveActivityItem? last;
    private void Render()
    {
        var items=AgentInbox.Snapshot();
        if(items.Length>0 && last==items[0])return;
        last=items.Length>0?items[0]:null;
        rows.Children.Clear();
        rows.Children.Add(new TextBlock{Foreground=Brushes.LightGray,Text=$"本次启动 · {items.Length} 条记录 · 最多保留 50 条",Margin=new Thickness(0,0,0,14)});
        foreach(var item in items)
        {
            var box=new StackPanel();
            box.Children.Add(new TextBlock{Text=$"{item.UpdatedAt.LocalDateTime:MM/dd HH:mm:ss}     {item.Icon}",Foreground=Brushes.Turquoise});
            box.Children.Add(new TextBlock{Text=item.Title,TextWrapping=TextWrapping.Wrap,Foreground=Brushes.White,Margin=new Thickness(0,5,0,2)});
            var buttons=new StackPanel{Orientation=Orientation.Horizontal};
            buttons.Children.Add(ActionButton("复制",()=>{try{Clipboard.SetText(item.Title);}catch{MessageBox.Show("剪贴板正忙，请重试");}}));
            foreach(var a in item.Actions)if(a.Type==LiveActivityActionType.FocusApp)
                buttons.Children.Add(ActionButton("切回",()=>LiveActivityHub.Shared.PerformAction(a,item.Id)));
            box.Children.Add(buttons);
            rows.Children.Add(new Border{Child=box,CornerRadius=new CornerRadius(12),Padding=new Thickness(12),Margin=new Thickness(0,0,7,9),Background=new SolidColorBrush(Color.FromRgb(32,37,46))});
        }
    }
}
