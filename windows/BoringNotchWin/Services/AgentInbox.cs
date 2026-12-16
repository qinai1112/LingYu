using System;
using System.Linq;
using System.Collections.Generic;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services;

// Session-only: never persist conversation text or reusable approval actions.
internal static class AgentInbox
{
    private static readonly List<LiveActivityItem> history=new();
    private static readonly HashSet<string> seen=new();
    private static readonly Queue<string> order=new();
    public static string Key(LiveActivityItem item)=>$"{item.Id}|{item.Status}|{item.TurnKey??item.StartedAt?.ToUnixTimeMilliseconds().ToString()??item.Title}";
    public static void Add(LiveActivityItem item)
    {
        if(item.Source!=LiveActivitySource.AiAgent || item.Status is not (LiveActivityStatus.Success or LiveActivityStatus.Error))return;
        lock(history)
        {
            var key=Key(item);
            if(!seen.Add(key))return;
            order.Enqueue(key);
            if(order.Count>256)seen.Remove(order.Dequeue());
            history.Insert(0,item);
            if(history.Count>50)history.RemoveAt(50);
        }
    }
    public static LiveActivityItem[] Snapshot(){lock(history)return history.ToArray();}
    public static void Clear(){lock(history)history.Clear();}
}
