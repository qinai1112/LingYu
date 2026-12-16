using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using BoringNotchWin.Models;
using BoringNotchWin.Services;
using Microsoft.Win32;

namespace BoringNotchWin.Views;

public partial class WorkspaceWindow : Window
{
    private static WorkspaceWindow? _open;
    private static AppSettings Settings => SettingsService.Shared.Current;
    private static DownloadCenter Downloads => DownloadCenter.Shared;
    private static FileChains Chains => FileChains.Shared;
    private string[] _files = Array.Empty<string>();
    private int _page;
    private bool _locked;
    private Recipe Selected => Recipes.SelectedIndex >= 0 ? (Recipe)Recipes.SelectedIndex : Recipe.Pdf;
    private readonly string[] _names = { "论文瘦身", "截图分享", "批量整理", "双端交付" };

    internal static void Open(int page = 0, string[]? files = null)
    {
        _open ??= new WorkspaceWindow();
        if (files != null) _open.SelectFiles(files);
        _open.Display(page);
        _open.Show();
        if (_open.WindowState == WindowState.Minimized) _open.WindowState = WindowState.Normal;
        _open.Activate();
    }

    internal WorkspaceWindow()
    {
        InitializeComponent();
        Watch.IsChecked = Settings.WatchDownloads;
        Alerts.IsChecked = Settings.DownloadAlerts;
        Recipes.ItemsSource = _names;
        SelectFiles(Array.Empty<string>());
        Downloads.Changed += ShowDownloads;
        Chains.Changed += ShowJobs;
        _timer.Tick += (_, _) => Measure();
        StateChanged += (_, _) => RefreshSampling();
        IsVisibleChanged += (_, _) => RefreshSampling();
        SystemEvents.SessionSwitch += OnSession;
        SystemEvents.PowerModeChanged += OnPower;
        Closed += (_, _) =>
        {
            _timer.Stop();
            SystemEvents.SessionSwitch -= OnSession;
            SystemEvents.PowerModeChanged -= OnPower;
            Downloads.Changed -= ShowDownloads;
            Chains.Changed -= ShowJobs;
            if (_open == this) _open = null;
        };
        Display(0);
    }

    private void OnSession(object sender, SessionSwitchEventArgs e)
    {
        if (e.Reason is SessionSwitchReason.SessionLock or SessionSwitchReason.SessionUnlock)
            Dispatcher.InvokeAsync(() => { _locked = e.Reason == SessionSwitchReason.SessionLock; RefreshSampling(); });
    }

    private void OnPower(object sender, PowerModeChangedEventArgs e)
    {
        if (e.Mode == PowerModes.Suspend) Dispatcher.InvokeAsync(() => StopSampling());
        if (e.Mode == PowerModes.Resume) Dispatcher.InvokeAsync(() => RefreshSampling());
    }

    private void Navigate(object sender, RoutedEventArgs e) => Display(int.Parse((string)((Button)sender).Tag));
    internal void Display(int page)
    {
        _page = page;
        var tabs = new[] { DownloadsTab, ChainsTab, MetricsTab };
        UIElement[] panes = { DownloadsPane, ChainsPane, MetricsPane };
        for (int i = 0; i < tabs.Length; i++)
        {
            tabs[i].Foreground = i == page ? Brushes.LightSkyBlue : Brushes.White;
            tabs[i].FontWeight = i == page ? FontWeights.Bold : FontWeights.Normal;
            panes[i].Visibility = i == page ? Visibility.Visible : Visibility.Collapsed;
        }
        if (page == 0) Downloads.Publish();
        if (page == 1) ShowJobs();
        RefreshSampling();
    }

    private void ToggleWatch(object sender, RoutedEventArgs e)
    {
        Settings.WatchDownloads = Watch.IsChecked == true;
        SettingsService.Shared.SaveSilent();
        Downloads.Restart();
    }
    private void ToggleAlerts(object sender, RoutedEventArgs e)
    {
        Settings.DownloadAlerts = Alerts.IsChecked == true;
        SettingsService.Shared.SaveSilent();
        Downloads.Publish();
    }
    private void ChooseFolder(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFolderDialog { Title = "选择监听目录" };
        if (dialog.ShowDialog(this) == true) SetFolder(dialog.FolderName);
    }
    private void RestoreFolder(object sender, RoutedEventArgs e) => SetFolder("");
    private void SetFolder(string folder)
    {
        Settings.DownloadFolder = folder;
        Watch.IsChecked = true;
        ToggleWatch(Watch, new RoutedEventArgs());
    }
    private void Mute(object sender, RoutedEventArgs e) => Downloads.Mute();
    private void ClearDownloads(object sender, RoutedEventArgs e) => Downloads.ClearHistory();

    private static StackPanel AddRow(Panel host, string title, string detail, string? path)
    {
        var row = new DockPanel { Margin = new Thickness(13,10,8,10) };
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        DockPanel.SetDock(buttons, Dock.Right);
        row.Children.Add(buttons);
        var text = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        text.Children.Add(new TextBlock { Text = title, TextTrimming = TextTrimming.CharacterEllipsis, ToolTip = title, FontWeight = FontWeights.SemiBold });
        text.Children.Add(new TextBlock { Text = detail, TextWrapping = TextWrapping.Wrap, FontSize = 11.5, Foreground = Brushes.LightSteelBlue });
        if (path != null)
        {
            Point? start = null;
            text.PreviewMouseLeftButtonDown += (_, e) => start = e.GetPosition(text);
            text.MouseMove += (_, e) =>
            {
                if (start is not Point origin || e.LeftButton != MouseButtonState.Pressed ||
                    (e.GetPosition(text)-origin).Length < 5 || !File.Exists(path)) return;
                start = null;
                DragDrop.DoDragDrop(text, new DataObject(DataFormats.FileDrop, new[] { path }), DragDropEffects.Copy);
            };
        }
        row.Children.Add(text);
        host.Children.Add(new Border { Background = new SolidColorBrush(Color.FromRgb(30,32,38)), CornerRadius = new CornerRadius(13),
            Margin = new Thickness(0,3,4,3), Child = row });
        return buttons;
    }

    private static void AddAction(Panel panel, string title, Action action)
    {
        var button = new Button { Content = title };
        button.Click += (_, _) => action();
        panel.Children.Add(button);
    }
    private void ShowDownloads()
    {
        if (_page != 0) return;
        Folder.Text = Downloads.Status;
        Folder.ToolTip = Folder.Text;
        DownloadRows.Children.Clear();
        if (!Downloads.Items.Any()) AddRow(DownloadRows, "暂无下载", "仅记录新任务 · 视频与音乐缓冲不触发下载提示", null);
        foreach (var item in Downloads.Items)
        {
            bool available = item.Ready && File.Exists(item.Path);
            string detail = item.Ready && !available ? "文件已移动或删除" : item.Detail;
            if (item.Progress.HasValue) detail += $" · {item.Progress:P0}";
            var buttons = AddRow(DownloadRows, Path.GetFileName(item.Path), detail, available ? item.Path : null);
            if (available)
            {
                if (item.Path.EndsWith(".zip", StringComparison.OrdinalIgnoreCase))
                    AddAction(buttons, "预览", () => new ArchivePreviewWindow(item.Path).Show());
                AddAction(buttons, "定位", () => ShelfService.RevealInExplorer(item.Path));
                AddAction(buttons, "暂存", () => { ShelfService.Shared.AddPaths(new[] { item.Path }); Notice.Text = "已加入暂存架"; });
                AddAction(buttons, "处理", () => { SelectFiles(new[] { item.Path }); Display(1); });
            }
            else if (item.Retry != null) AddAction(buttons, "重试", item.Retry);
            else if (item.Running && item.Cancellation != null) AddAction(buttons, "取消", () => { if (item.Running) item.Cancellation.Cancel(); });
        }
    }

    private void PickFiles(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFileDialog { Multiselect = true, CheckFileExists = true };
        if (dialog.ShowDialog(this) == true) SelectFiles(dialog.FileNames);
    }
    private void SelectFiles(string[] files)
    {
        _files = files.Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        FilesLabel.Text = _files.Length == 0 ? "从暂存架、下载或截录添加文件" : $"{_files.Length} 项 · {Path.GetFileName(_files[0])}";
        FilesLabel.ToolTip = string.Join(Environment.NewLine, _files.Select(f => Path.GetFileName(f)));
        Recipes.SelectedIndex = (int)Enum.GetValues<Recipe>().FirstOrDefault(r => FileChains.Accepts(_files, r));
        UpdateRecipe();
    }
    private void PickRecipe(object sender, SelectionChangedEventArgs e) => UpdateRecipe();
    private void UpdateRecipe()
    {
        var recipe = Selected;
        Options.Visibility = SavePreset.Visibility = FollowUp.Visibility = TemplateName.Visibility = StorePreset.Visibility =
            recipe == Recipe.Send ? Visibility.Collapsed : Visibility.Visible;
        FollowUp.IsChecked = true;
        FollowUp.Content = recipe switch
        {
            Recipe.Pdf => "压缩后加入暂存架",
            Recipe.Share => "压缩后复制图片并替换剪贴板",
            _ => "打包前按 图片_001 顺序重命名"
        };
        Preview.Visibility = _files.Length == 1 && _files[0].EndsWith(".zip", StringComparison.OrdinalIgnoreCase) ?
            Visibility.Visible : Visibility.Collapsed;
        Options.ItemsSource = recipe switch
        {
            Recipe.Pdf => new[] { "轻度","均衡","极限" },
            Recipe.Share => new[] { "1 MB","2 MB","5 MB" },
            _ => new[] { "1280 px","1920 px","2560 px" }
        };
        Options.SelectedIndex = Math.Clamp(recipe switch
        {
            Recipe.Pdf => Settings.ChainPdfPreset,
            Recipe.Share => Settings.ChainSharePreset,
            _ => Settings.ChainBatchPreset
        }, 0, 2);
        Steps.Text = recipe switch
        {
            Recipe.Pdf => "压缩 PDF → 生成 *_压缩.pdf 副本",
            Recipe.Share => "移除 EXIF → 尝试压至目标体积 → 生成 *_分享 图片",
            Recipe.Batch => "限制长边 → 打包 ZIP",
            _ => "核对文件 → 选择已配对设备 → 确认发送"
        };
        QueueButton.Content = recipe == Recipe.Send ? "选择设备…" : "加入队列";
        QueueButton.IsEnabled = FileChains.Accepts(_files,recipe);
        JobNotice.Text = QueueButton.IsEnabled ? "保留原件 · 同名自动编号" :
            "请选择单份 PDF、单张或多张 PNG / JPG，其他文件可选择双端交付";
    }
    private void PreviewZip(object sender, RoutedEventArgs e)
    {
        if (_files.Length == 1 && File.Exists(_files[0])) new ArchivePreviewWindow(_files[0]).Show();
    }
    private void SaveTemplate(object sender, RoutedEventArgs e)
    {
        string name = TemplateName.Text.Trim();
        if (name.Length == 0) { JobNotice.Text = "请输入模板名称"; return; }
        Settings.ChainPresets ??= new();
        if (Settings.ChainPresets.ContainsKey(name) && MessageBox.Show(this, $"更新模板「{name}」？", "我的模板",
            MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) != MessageBoxResult.Yes) return;
        Settings.ChainPresets[name] = new[] { (int)Selected, Options.SelectedIndex, FollowUp.IsChecked == true ? 1 : 0 };
        SettingsService.Shared.SaveSilent();
        JobNotice.Text = $"已保存「{name}」";
        TemplateName.Clear();
    }
    private void LoadTemplate(object sender, RoutedEventArgs e)
    {
        Settings.ChainPresets ??= new();
        var menu = new ContextMenu();
        var remove = new MenuItem { Header = "移除模板" };
        foreach (var (name, values) in Settings.ChainPresets)
        {
            if (values is not { Length: 3 } || values[0] is < 0 or > 2 || values[1] is < 0 or > 2) continue;
            var action = new MenuItem { Header = name, IsEnabled = FileChains.Accepts(_files,(Recipe)values[0]) };
            action.Click += (_, _) =>
            {
                Recipes.SelectedIndex = values[0];
                Options.SelectedIndex = values[1];
                FollowUp.IsChecked = values[2] == 1;
                JobNotice.Text = $"已应用「{name}」";
            };
            menu.Items.Add(action);
            var delete = new MenuItem { Header = name };
            delete.Click += (_, _) => { Settings.ChainPresets.Remove(name); SettingsService.Shared.SaveSilent(); };
            remove.Items.Add(delete);
        }
        if (menu.Items.Count == 0) { JobNotice.Text = "尚无个人模板"; return; }
        menu.Items.Add(remove);
        menu.PlacementTarget = (Button)sender;
        menu.IsOpen = true;
    }

    private void SaveOption(object sender, RoutedEventArgs e)
    {
        if (Selected == Recipe.Pdf) Settings.ChainPdfPreset = Options.SelectedIndex;
        if (Selected == Recipe.Share) Settings.ChainSharePreset = Options.SelectedIndex;
        if (Selected == Recipe.Batch) Settings.ChainBatchPreset = Options.SelectedIndex;
        SettingsService.Shared.SaveSilent();
        JobNotice.Text = "已保存当前模板的默认参数";
    }
    private void Enqueue(object sender, RoutedEventArgs e)
    {
        if (Selected != Recipe.Send)
        {
            JobNotice.Text = Chains.Enqueue(new ChainJob(_files, Selected, Options.SelectedIndex, FollowUp.IsChecked == true)) ? "已加入队列" : "相同任务已在队列中";
            return;
        }
        var menu = new ContextMenu();
        foreach (var peer in LanTransferService.Shared.DiscoveredPeers.Where(p => KvmService.Shared.Config.TrustedPeers.ContainsKey(p.PeerId)))
        {
            var entry = new MenuItem { Header = peer.DeviceName };
            entry.Click += async (_, _) =>
            {
                var files = _files;
                try
                {
                    long total = files.Sum(p => new FileInfo(p).Length);
                    string names = string.Join(Environment.NewLine, files.Take(8).Select(p => Path.GetFileName(p)));
                    if (MessageBox.Show(this, $"向 {peer.DeviceName} 发送 {files.Length} 项（{total/1e6:F2} MB）？\n{names}",
                        "双端交付", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) != MessageBoxResult.Yes) return;
                    if (!KvmService.Shared.Config.TrustedPeers.ContainsKey(peer.PeerId)) return;
                    JobNotice.Text = "正在传输…";
                    var result = await LanTransferService.Shared.SendFilesToPeerAsync(peer, files);
                    JobNotice.Text = result.Message;
                }
                catch (Exception ex) { JobNotice.Text = ex.Message; }
            };
            menu.Items.Add(entry);
        }
        if (menu.Items.Count > 0) { menu.PlacementTarget = QueueButton; menu.IsOpen = true; }
        else { LanTransferService.Shared.RefreshPeersNow(); JobNotice.Text = "暂无配对设备，请检查两端快传和配对状态后重试"; }
    }

    private void ShowJobs()
    {
        if (_page != 1) return;
        Jobs.Children.Clear();
        foreach (var job in Chains.History)
        {
            var row = AddRow(Jobs, _names[(int)job.Recipe] + " · " + Path.GetFileName(job.Files[0]), job.Status, job.Output);
            if (!job.Finished) AddAction(row, "取消", () => Chains.Stop(job));
            else if (job.Output == null) AddAction(row, "重试", () => Chains.Enqueue(new ChainJob(job.Files, job.Recipe, job.Option, job.FollowUp)));
            else
            {
                if (job.Output.EndsWith(".zip",StringComparison.OrdinalIgnoreCase))
                    AddAction(row, "预览", () => new ArchivePreviewWindow(job.Output).Show());
                AddAction(row, "定位", () => ShelfService.RevealInExplorer(job.Output));
                AddAction(row, "继续处理", () => SelectFiles(new[] { job.Output }));
            }
        }
    }

    private readonly DispatcherTimer _timer = new() { Interval = TimeSpan.FromSeconds(2) };
    private readonly Queue<double> _trend = new();
    private Dictionary<int,double> _previous = new();
    private double _last, _duration, _cpuTime;
    private double? _start;
    private string _report = "";
    private static double Now => Stopwatch.GetTimestamp()/(double)Stopwatch.Frequency;
    private void RefreshSampling()
    {
        if (_page != 2 || !IsVisible || _locked || WindowState == WindowState.Minimized) { StopSampling(); return; }
        if (!_timer.IsEnabled) { Measure(); _timer.Start(); }
    }
    private void StopSampling()
    {
        _timer.Stop(); _previous.Clear(); _trend.Clear(); Bars.Children.Clear();
        _start = null; Sample.Content = "开始 120 秒采样";
    }
    private void ToggleSample(object sender, RoutedEventArgs e)
    {
        if (_start != null) { _start = null; Sample.Content = "开始 120 秒采样"; return; }
        _start = Now; _duration = _cpuTime = 0;
        Sample.Content = "停止采样"; Report.Text = _report = ""; Copy.IsEnabled = false; Copy.Content = "复制报告";
    }
    private void Measure()
    {
        double now = Now, elapsed = now - _last, cpu = 0, memory = 0;
        var current = new Dictionary<int,double>();
        var lines = new List<string>();
        bool valid = false;
        foreach (var p in Process.GetProcessesByName("LingYu"))
        {
            using (p)
            {
                try
                {
                    if (p.Id != Environment.ProcessId &&
                        !string.Equals(p.MainModule?.FileName, Environment.ProcessPath, StringComparison.OrdinalIgnoreCase)) continue;
                    double seconds = p.TotalProcessorTime.TotalSeconds;
                    current[p.Id] = seconds;
                    double mib = p.WorkingSet64 / 1048576.0;
                    memory += mib;
                    string label = p.Id == Environment.ProcessId ? "主程序" : $"辅助进程 {p.Id}";
                    string value = "采样中";
                    if (elapsed is > 0 and < 6 && _previous.TryGetValue(p.Id, out var old))
                    {
                        valid = true;
                        double percent = Math.Max(0, seconds - old) * 100 / elapsed;
                        value = $"{percent:F2}%";
                        cpu += percent;
                    }
                    lines.Add($"{label}     {value}     {mib:F1} MiB");
                }
                catch (Exception ex) when (ex is InvalidOperationException or System.ComponentModel.Win32Exception or NotSupportedException) { }
            }
        }
        if (valid)
        {
            lines.Insert(0,$"合计     {cpu:F2}%      {memory:F1} MiB");
            _trend.Enqueue(cpu);
            if (_trend.Count > 30) _trend.Dequeue();
            double scale = Math.Max(1, _trend.Max());
            Bars.Children.Clear();
            foreach (double value in _trend)
                Bars.Children.Add(new Border { Width = 13, Margin = new Thickness(1,0,1,0), Height = 38*value/scale,
                    Background = Brushes.LightSkyBlue, VerticalAlignment = VerticalAlignment.Bottom, ToolTip = $"{value:F2}%" });
            if (_start.HasValue)
            {
                double period = Math.Max(0, now - Math.Max(_last, _start.Value));
                _duration += period; _cpuTime += period*cpu;
                Sample.Content = $"停止采样（{(int)_duration} 秒）";
                if (_duration >= 120)
                {
                    _start = null; Sample.Content = "开始 120 秒采样"; Copy.IsEnabled = true;
                    _report = $"灵屿 {typeof(WorkspaceWindow).Assembly.GetName().Version} · Windows · {_duration:F0} 秒 · {current.Count} 个进程 · 平均 CPU {_cpuTime/_duration:F2}% · 期末工作集 {memory:F1} MiB";
                    _report+="\n"+ModuleStats()+"\n"+KvmService.Shared.Diagnostics;
                    Report.Text = _report;
                }
            }
        }
        _last = now; _previous = current;
        Metrics.Text = lines.Count == 0 ? "暂无可读进程数据" : string.Join(Environment.NewLine, lines);
        var lan = LanTransferService.Shared;
        ServicesLabel.Text = $"下载中心 · {Downloads.Status}\n快传 · {(lan.ActiveTransfer != null ? "传输中" : lan.IsRunning ? "等待接收" : "已关闭")}     跨机键鼠 · {(KvmService.Shared.IsActiveSession ? "连接中" : "空闲")}     Agent · {(Settings.CodingAgentMonitorEnabled ? "已启用" : "已关闭")}";
        ServicesLabel.Text+="\n"+ModuleStats()+"\n"+KvmService.Shared.Diagnostics;
        Purge.Content = $"释放歌词、封面与缩略图缓存";
    }
    private static string ModuleStats()
    {
        var monitor=CodingAgentMonitorService.Shared;
        return $"Agent 检查 {monitor.PollCount} 次 · 上次 {monitor.LastPollMs:F1} ms · 间隔 {monitor.PollSeconds}s\n缩略图缓存 {MediaThumbs.Bytes/1048576.0:F1} MiB · 音乐缓存 {LyricsService.Shared.DerivedCacheCount} 项";
    }
    private void ClearCaches(object sender, RoutedEventArgs e)
    {
        LyricsService.Shared.ClearDerivedCaches();
        MediaThumbs.Clear();
        ScreenRecorderService.Shared.ClearPreviewCache();
        Purge.Content = "已释放缓存";
    }
    private void CopyReport(object sender, RoutedEventArgs e)
    {
        try { Clipboard.SetText(_report); Copy.Content = "已复制"; }
        catch { Copy.Content = "请重试"; }
    }
}
