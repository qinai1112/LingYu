using System;
using System.Windows;
namespace BoringNotchWin.Services;

internal static class OperationFeedback
{
    public static event Action<string,string?,Action?>? Posted;
    public static void Post(string text,string? label=null,Action? run=null)
    {
        var d=Application.Current?.Dispatcher;
        if(d==null||d.HasShutdownStarted)return;
        if(d.CheckAccess())Posted?.Invoke(text,label,run);
        else d.BeginInvoke(()=>Posted?.Invoke(text,label,run));
    }
    public static void Saved(string message,string path)=>Post(message,"查看",()=>ShelfService.RevealInExplorer(path));
}
