using System;
using System.Windows;
namespace BoringNotchWin.Services;

internal static class OperationFeedback
{
    public static event Action<string,string?,Action?>? Posted;
    private static readonly object Gate = new();
    private static (Models.NotchTab Tab,bool Recording,long At)? pending;
    public static void Result(Models.NotchTab tab, bool recording = false)
    {
        lock (Gate) pending = (tab, recording, Environment.TickCount64);
    }
    public static (Models.NotchTab Tab,bool Recording,long At)? Consume()
    {
        lock (Gate)
        {
            var next = pending;
            pending = null;
            return next is {} n && Environment.TickCount64 - n.At < 600000 ? n : null;
        }
    }
    public static void Post(string text,string? label=null,Action? run=null)
    {
        var d=Application.Current?.Dispatcher;
        if(d==null||d.HasShutdownStarted)return;
        if(d.CheckAccess())Posted?.Invoke(text,label,run);
        else d.BeginInvoke(()=>Posted?.Invoke(text,label,run));
    }
    public static void Saved(string message,string path)=>Post(message,"查看",()=>ShelfService.RevealInExplorer(path));
}
