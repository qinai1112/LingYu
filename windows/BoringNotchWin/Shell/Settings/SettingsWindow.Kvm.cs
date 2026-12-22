using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Shapes;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;
using BoringNotchWin.Services;
using Microsoft.Win32;

namespace BoringNotchWin.Views
{
    public partial class SettingsWindow
    {
        // MARK: - Cross-Device KVM Settings

        private void RefreshKvmSection()
        {
            _isLoading = true;
            try
            {
                var kvm = KvmService.Shared;
                var cfg = kvm.Config;
                KvmDiagnostics.Text=kvm.Diagnostics;
                KvmEnabledCheck.IsChecked = cfg.Enabled;
                KvmOnlyPairedCheck.IsChecked = cfg.OnlyPairedMode;
                KvmLinkDisplayCheck.IsChecked = cfg.LinkDisplaySwitch;
                KvmSyncClipboardCheck.IsChecked = cfg.SyncClipboard;
                KvmMapCmdCheck.IsChecked = cfg.MapCmdToCtrl;
                KvmInvertScrollCheck.IsChecked = cfg.InvertScroll;

                int selIdx = cfg.LocalInputSource switch
                {
                    0x11 => 1,
                    0x12 => 2,
                    _ => 0
                };
                KvmLocalInputCombo.SelectedIndex = selIdx;

                int remoteIdx = cfg.RemoteInputSource switch
                {
                    0x12 => 1,
                    0x0F => 2,
                    _ => 0
                };
                KvmRemoteInputCombo.SelectedIndex = remoteIdx;

                // Query Windows SCM service status asynchronously off the UI thread (never block UI on sc.exe!)
                ApplyKvmServiceStatusUi(kvm.IsUsingLockScreenService);
                if (!kvm.IsUsingLockScreenService)
                {
                    _ = System.Threading.Tasks.Task.Run(() => KvmLockScreenHost.IsServiceRunning())
                        .ContinueWith(t => Dispatcher.BeginInvoke(() =>
                        {
                            if (!t.IsFaulted && string.Equals(_activeSection, "Kvm", StringComparison.OrdinalIgnoreCase))
                            {
                                ApplyKvmServiceStatusUi(t.Result);
                            }
                        }));
                }

                KvmPeersContainer.Children.Clear();
                var discovered = kvm.DiscoveredPeers;
                var trusted = kvm.TrustedPeers;

                if (discovered.Count == 0 && trusted.Count == 0)
                {
                    KvmPeersContainer.Children.Add(new TextBlock
                    {
                        Text = "暂未发现其他灵屿设备，请确保 Mac 端已升级到灵屿 v4.0 并处于同一局域网。",
                        FontFamily = (FontFamily)FindResource("NotchFont"),
                        FontSize = 11,
                        Foreground = new SolidColorBrush(Color.FromRgb(142, 142, 147)),
                        TextWrapping = TextWrapping.Wrap
                    });
                    return;
                }

                bool firstRow = true;
                foreach (var peer in discovered)
                {
                    if (!firstRow) KvmPeersContainer.Children.Add(new Border { Style = (Style)FindResource("RowDivider") });
                    firstRow = false;

                    bool isTrusted = kvm.IsPeerTrusted(peer.PeerId);
                    var row = new Grid();
                    var left = new StackPanel { Margin = new Thickness(0, 0, 120, 0) };
                    var titleRow = new StackPanel { Orientation = Orientation.Horizontal };
                    titleRow.Children.Add(new Ellipse { Width = 7, Height = 7, Fill = new SolidColorBrush(Color.FromRgb(34, 197, 94)), Margin = new Thickness(0, 0, 6, 0), VerticalAlignment = VerticalAlignment.Center });
                    string alias=SettingsService.Shared.Current.PeerAliases.GetValueOrDefault(peer.PeerId,peer.DeviceName);
                    titleRow.Children.Add(new TextBlock { Text = $"{alias}  ({peer.Platform})", ToolTip=peer.DeviceName,MaxWidth=184,TextTrimming=TextTrimming.CharacterEllipsis,Style = (Style)FindResource("RowTitle") });
                    var rename=new Button{Content="备注",Margin=new Thickness(7,0,0,0),Style=(Style)FindResource("NotchPillButton")};
                    rename.Click+=(_,_)=>{
                        string text=Microsoft.VisualBasic.Interaction.InputBox("仅保存到本机，输入 - 恢复原名","灵屿 · 设备备注",alias).Trim();
                        if(text.Length==0)return;
                        var names=SettingsService.Shared.Current.PeerAliases;
                        if(text=="-")names.Remove(peer.PeerId);else names[peer.PeerId]=text[..Math.Min(32,text.Length)];
                        SettingsService.Shared.SaveSilent();RefreshKvmSection();
                    };
                    titleRow.Children.Add(rename);
                    left.Children.Add(titleRow);
                    left.Children.Add(new TextBlock { Text = $"在线 · {peer.Ip}", Style = (Style)FindResource("RowSubtitle") });
                    row.Children.Add(left);

                    var capturedPeer = peer;
                    if (isTrusted)
                    {
                        bool active = kvm.IsActiveSession;
                        bool controlling = kvm.IsControllingRemote;
                        var btn = new Button
                        {
                            Content = active ? (controlling ? "归还本机" : "释放控制") : "接管键鼠",
                            Style = (Style)FindResource("NotchPillButton"),
                            Height = 25,
                            Padding = new Thickness(11, 0, 11, 0),
                            HorizontalAlignment = HorizontalAlignment.Right,
                            VerticalAlignment = VerticalAlignment.Center,
                            Background = new SolidColorBrush(active ? Color.FromArgb(190, 34, 197, 94) : Color.FromArgb(46, 34, 197, 94)),
                            Foreground = new SolidColorBrush(active ? Colors.White : Color.FromRgb(74, 222, 128)),
                            FontWeight = FontWeights.SemiBold
                        };
                        bool isReleaseBtn = active;
                        btn.Click += (_, _) =>
                        {
                            if (isReleaseBtn) kvm.ReleaseControlOnly();
                            else if (kvm.Config.TrustedPeers.TryGetValue(capturedPeer.PeerId, out var tp))
                                kvm.StartControllingPeer(tp, waitForBoot: false, switchDisplayIfLinked: true);
                        };
                        row.Children.Add(btn);
                    }
                    else
                    {
                        var pairBtn = new Button
                        {
                            Content = "发起配对",
                            Style = (Style)FindResource("NotchPillButton"),
                            Height = 25,
                            Padding = new Thickness(11, 0, 11, 0),
                            HorizontalAlignment = HorizontalAlignment.Right,
                            VerticalAlignment = VerticalAlignment.Center,
                            Background = new SolidColorBrush(Color.FromArgb(46, 245, 158, 11)),
                            Foreground = new SolidColorBrush(Color.FromRgb(251, 146, 60)),
                            FontWeight = FontWeights.SemiBold
                        };
                        pairBtn.Click += async (_, _) =>
                        {
                            pairBtn.IsEnabled = false;
                            await kvm.PairWithPeerAsync(capturedPeer);
                            RefreshKvmSection();
                        };
                        row.Children.Add(pairBtn);
                    }
                    KvmPeersContainer.Children.Add(row);
                }

                foreach (var tp in trusted)
                {
                    if (!firstRow) KvmPeersContainer.Children.Add(new Border { Style = (Style)FindResource("RowDivider") });
                    firstRow = false;

                    bool isDefault = string.Equals(cfg.PreferredPeerId, tp.PeerId, StringComparison.OrdinalIgnoreCase);
                    bool online = kvm.IsPeerOnline(tp.PeerId);
                    var row = new Grid();
                    var left = new StackPanel { Margin = new Thickness(0, 0, 160, 0) };
                    left.Children.Add(new TextBlock
                    {
                        Text = isDefault ? $"已信任 · {tp.DeviceName}（默认联动目标）" : $"已信任 · {tp.DeviceName}",
                        Style = (Style)FindResource("RowTitle")
                    });
                    left.Children.Add(new TextBlock
                    {
                        Text = $"上次地址：{tp.LastIp} · {(online ? "在线" : "离线")}",
                        Style = (Style)FindResource("RowSubtitle")
                    });
                    row.Children.Add(left);

                    var actions = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center };
                    string pid = tp.PeerId;
                    if (!isDefault)
                    {
                        var prefBtn = new Button
                        {
                            Content = "设为默认",
                            Style = (Style)FindResource("NotchPillButton"),
                            Height = 24,
                            Padding = new Thickness(9, 0, 9, 0),
                            Margin = new Thickness(0, 0, 6, 0)
                        };
                        prefBtn.Click += (_, _) => { kvm.SetPreferredPeer(pid); RefreshKvmSection(); };
                        actions.Children.Add(prefBtn);
                    }
                    var rmBtn = new Button
                    {
                        Content = "取消信任",
                        Style = (Style)FindResource("NotchPillButton"),
                        Height = 24,
                        Padding = new Thickness(9, 0, 9, 0),
                        Background = new SolidColorBrush(Color.FromArgb(36, 239, 68, 68)),
                        Foreground = new SolidColorBrush(Color.FromRgb(248, 113, 113))
                    };
                    rmBtn.Click += (_, _) => { kvm.RemoveTrustedPeer(pid); RefreshKvmSection(); };
                    actions.Children.Add(rmBtn);
                    row.Children.Add(actions);

                    KvmPeersContainer.Children.Add(row);
                }
            }
            finally
            {
                _isLoading = false;
            }
        }

        private void ApplyKvmServiceStatusUi(bool svcRunning)
        {
            if (svcRunning)
            {
                KvmLockServiceTitle.Text = "锁屏键鼠守护服务：运行中 ✓";
                KvmLockServiceTitle.Foreground = new SolidColorBrush(Color.FromRgb(74, 222, 128));
                KvmLockServiceSubtitle.Text = "已支持 Windows 11 锁屏输密码界面、UAC 提权弹窗与正常桌面全程无缝输入。";
                KvmInstallServiceBtn.Content = "重新修复服务";
            }
            else
            {
                KvmLockServiceTitle.Text = "锁屏键鼠守护服务：未运行（仅桌面态可用）";
                KvmLockServiceTitle.Foreground = new SolidColorBrush(Color.FromRgb(251, 146, 60));
                KvmLockServiceSubtitle.Text = "当前为免安装便携模式（登录进桌面后可用）。点击右侧按钮一键注册系统服务，即可支持开机锁屏界面输密码。";
                KvmInstallServiceBtn.Content = "安装并启动锁屏服务";
            }
        }

        private void OnKvmSettingChanged(object sender, RoutedEventArgs e)
        {
            if (_isLoading) return;
            var cfg = KvmService.Shared.Config;
            cfg.Enabled = KvmEnabledCheck.IsChecked == true;
            cfg.OnlyPairedMode = KvmOnlyPairedCheck.IsChecked == true;
            cfg.LinkDisplaySwitch = KvmLinkDisplayCheck.IsChecked == true;
            cfg.SyncClipboard = KvmSyncClipboardCheck.IsChecked == true;
            cfg.MapCmdToCtrl = KvmMapCmdCheck.IsChecked == true;
            cfg.InvertScroll = KvmInvertScrollCheck.IsChecked == true;
            cfg.LocalInputSource = KvmLocalInputCombo.SelectedIndex switch
            {
                1 => 0x11,
                2 => 0x12,
                _ => 0x0F
            };
            cfg.RemoteInputSource = KvmRemoteInputCombo.SelectedIndex switch
            {
                1 => 0x12,
                2 => 0x0F,
                _ => 0x11
            };
            KvmService.Shared.SaveConfigAndNotify();
        }

        private void OnRefreshKvmPeersClick(object sender, RoutedEventArgs e)
        {
            KvmService.Shared.RefreshPeersNow();
            RefreshKvmSection();
        }

        private async void OnInstallKvmServiceClick(object sender, RoutedEventArgs e)
        {
            KvmInstallServiceBtn.IsEnabled = false;
            KvmInstallServiceBtn.Content = "正在注册服务…";
            bool ok = await System.Threading.Tasks.Task.Run(() => KvmLockScreenHost.InstallAndStartServiceElevated());
            KvmInstallServiceBtn.IsEnabled = true;
            RefreshKvmSection();
            MessageBox.Show(
                ok ? "锁屏键鼠守护服务已成功安装并启动！\n以后 Windows 开机进入锁屏输密码界面时，即可直接使用 Mac 键鼠输入密码登录。"
                   : "未能完成服务注册（可能取消了管理员授权）。便携模式下仍可在登录桌面后正常使用跨机键鼠。",
                "灵屿跨机键鼠守护服务",
                MessageBoxButton.OK,
                ok ? MessageBoxImage.Information : MessageBoxImage.Warning);
        }
    }
}
