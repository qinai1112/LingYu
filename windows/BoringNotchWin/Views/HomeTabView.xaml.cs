using System;
using System.Globalization;
using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using BoringNotchWin.Models;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class HomeTabView : UserControl
    {
        public event Action? QuickNoteRequested;
        private readonly DispatcherTimer _clockTimer;
        private readonly DispatcherTimer _seekHintTimer;
        private bool _isSeeking;
        private string _seekTrackKey = "";
        private int _seekRequest;
        private bool _awaitingPosition;
        private int _renderedMonth = -1;
        private int _renderedDay = -1;
        private bool _renderedSundayStart;
        private string _renderedAccentHex = "";
        private string _renderedSourcesSignature = "";

        public HomeTabView()
        {
            InitializeComponent();

            _seekHintTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2.6) };
            _seekHintTimer.Tick += (_, _) =>
            {
                _seekHintTimer.Stop();
                SeekHintText.Visibility = Visibility.Collapsed;
            };

            SeekSlider.EditingChanged += editing =>
            {
                _isSeeking = editing;
                if (editing)
                {
                    _seekRequest++;
                    _awaitingPosition = false;
                    var track = MusicService.Shared.CurrentTrack;
                    _seekTrackKey = $"{track.TrackKey}|{track.SourceAppId}";
                }
            };

            // Live timestamp & lyrics preview while dragging (without spamming SMTC IPC!)
            SeekSlider.UserValueChanged += val =>
            {
                var track = MusicService.Shared.CurrentTrack;
                if (!track.HasTrack) return;
                double fraction = Math.Clamp(val / SeekSlider.Maximum, 0, 1);
                if (track.DurationSeconds <= 1)
                {
                    PosTimeText.Text = $"{fraction:P0}";
                    return;
                }
                val = fraction * track.DurationSeconds;
                PosTimeText.Text = FormatTime(val);
                if (SettingsService.Shared.Current.EnableLyrics)
                {
                    var (current, next) = LyricsService.Shared.GetLyricState(val);
                    if (!string.IsNullOrWhiteSpace(current) || !string.IsNullOrWhiteSpace(next))
                    {
                        LyricCurrentText.Text = string.IsNullOrWhiteSpace(current) ? "…" : current;
                        LyricNextText.Text = next;
                    }
                }
            };

            // Commit seek cleanly once on mouse release / click
            SeekSlider.ValueCommitted += async val =>
            {
                var track = MusicService.Shared.CurrentTrack;
                if (!track.HasTrack) return;

                if (_seekTrackKey != $"{track.TrackKey}|{track.SourceAppId}")
                {
                    ShowSeekHint("歌曲已切换，请重新拖动");
                    _ = Dispatcher.BeginInvoke(() => UpdateTrackUi(MusicService.Shared.CurrentTrack));
                    return;
                }

                int request = _seekRequest;
                _awaitingPosition = true;
                double fraction = Math.Clamp(val / SeekSlider.Maximum, 0, 1);
                var (ok, reason) = await MusicService.Shared.SeekFractionAsync(fraction);
                if (request != _seekRequest) return;
                _awaitingPosition = false;
                if (!ok) ShowSeekHint(reason ?? "播放器未确认跳转");
                _ = Dispatcher.BeginInvoke(() => UpdateTrackUi(MusicService.Shared.CurrentTrack));
            };

            _clockTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
            _clockTimer.Tick += (_, _) => UpdateCalendarAndClock();

            Loaded += (_, _) =>
            {
                ApplySettings();
                UpdateCalendarAndClock();
                _clockTimer.Start();
                UpdateTrackUi(MusicService.Shared.CurrentTrack);
            };
            AlbumArtFrame.ContextMenuOpening += OnAlbumArtContextMenuOpening;
            AlbumArtFrame.ContextMenu = new ContextMenu();
            Unloaded += (_, _) =>
            {
                _clockTimer.Stop();
                _seekHintTimer.Stop();
            };
        }

        private void OnAlbumArtContextMenuOpening(object sender, ContextMenuEventArgs e)
        {
            var track = MusicService.Shared.CurrentTrack;
            if (!track.HasTrack || AlbumArtFrame.ContextMenu == null)
            {
                e.Handled = true;
                return;
            }
            var menu = AlbumArtFrame.ContextMenu;
            menu.Items.Clear();
            string appName = string.IsNullOrWhiteSpace(track.SourceApp) ? track.SourceAppId : track.SourceApp;
            var ignoreItem = new MenuItem { Header = $"忽略「{appName}」（不再在灵动岛显示）" };
            string targetId = track.SourceAppId;
            string targetName = appName;
            ignoreItem.Click += async (_, _) => await MusicService.Shared.IgnoreMediaAppAsync(targetId, targetName);
            menu.Items.Add(ignoreItem);
        }

        private void OnQuickNoteClick(object sender, RoutedEventArgs e)
        {
            QuickNoteRequested?.Invoke();
        }

        private void ShowSeekHint(string message)
        {
            SeekHintText.Text = message;
            SeekHintText.Visibility = Visibility.Visible;
            _seekHintTimer.Stop();
            _seekHintTimer.Start();
        }

        public void ApplySettings()
        {
            var s = SettingsService.Shared.Current;

            if (s.ShowCalendar)
            {
                CalendarSection.Visibility = Visibility.Visible;
                CalendarGapCol.Width = new GridLength(14);
                CalendarCol.Width = new GridLength(184);
            }
            else
            {
                CalendarSection.Visibility = Visibility.Collapsed;
                CalendarGapCol.Width = new GridLength(0);
                CalendarCol.Width = new GridLength(0);
            }

            LyricsBlock.Visibility = s.EnableLyrics ? Visibility.Visible : Visibility.Collapsed;
            LyricMinusBtn.Visibility = s.EnableLyrics ? Visibility.Visible : Visibility.Collapsed;
            LyricPlusBtn.Visibility = s.EnableLyrics ? Visibility.Visible : Visibility.Collapsed;

            LyricToggleBtn.Background = new SolidColorBrush(s.EnableLyrics
                ? Color.FromArgb(48, 56, 189, 248)
                : Color.FromArgb(20, 255, 255, 255));
            LyricToggleBtn.Foreground = new SolidColorBrush(s.EnableLyrics
                ? Color.FromRgb(125, 211, 252)
                : Color.FromArgb(145, 255, 255, 255));
        }

        public void UpdateTrackUi(MusicTrackInfo track)
        {
            var s = SettingsService.Shared.Current;
            ApplySettings();

            if (!track.HasTrack)
            {
                TrackTitleText.Text = "暂无正在播放的音乐";
                TrackArtistText.Text = "支持网易云 / QQ音乐 / 酷狗 / Edge";
                TrackArtistText.Foreground = new SolidColorBrush(Color.FromRgb(142, 142, 147));
                AlbumArtImage.Source = null;
                AlbumPlaceholderIcon.Visibility = Visibility.Visible;
                AlbumGlowBackdrop.Opacity = 0;
                AppBadgeHost.Visibility = Visibility.Collapsed;
                PlayPauseIcon.Data = (Geometry)FindResource("IconPlay");
                PosTimeText.Text = "0:00";
                DurTimeText.Text = "0:00";
                if (!_isSeeking) SeekSlider.Value = 0;
                LyricCurrentText.Text = "播放音乐后自动同步简体歌词";
                LyricNextText.Text = "";
                UpdateMediaSourceSwitcher(track);
                return;
            }

            TrackTitleText.Text = track.Title;
            TrackArtistText.Text = string.IsNullOrWhiteSpace(track.Artist) ? track.SourceApp : track.Artist;
            TrackArtistText.Foreground = new SolidColorBrush(s.PlayerColorTinting ? track.AccentColor : Color.FromRgb(142, 142, 147));
            UpdateMediaSourceSwitcher(track);

            if (track.AlbumArt != null)
            {
                AlbumArtImage.Source = track.AlbumArt;
                AlbumPlaceholderIcon.Visibility = Visibility.Collapsed;
                AlbumGlowInnerStop.Color = Color.FromArgb(148, track.AccentColor.R, track.AccentColor.G, track.AccentColor.B);
                AlbumGlowMidStop.Color = Color.FromArgb(56, track.AccentColor.R, track.AccentColor.G, track.AccentColor.B);
                AlbumGlowBackdrop.Opacity = (s.EnableAlbumGlow && track.IsPlaying) ? 0.85 : 0;
            }
            else if (track.AppIcon != null)
            {
                AlbumArtImage.Source = track.AppIcon;
                AlbumPlaceholderIcon.Visibility = Visibility.Collapsed;
                AlbumGlowInnerStop.Color = Color.FromArgb(110, track.AccentColor.R, track.AccentColor.G, track.AccentColor.B);
                AlbumGlowMidStop.Color = Color.FromArgb(38, track.AccentColor.R, track.AccentColor.G, track.AccentColor.B);
                AlbumGlowBackdrop.Opacity = (s.EnableAlbumGlow && track.IsPlaying) ? 0.62 : 0;
            }
            else
            {
                AlbumArtImage.Source = null;
                AlbumPlaceholderIcon.Visibility = Visibility.Visible;
                AlbumGlowBackdrop.Opacity = 0;
            }

            if (track.AppIcon != null && track.AlbumArt != null)
            {
                AppBadgeImage.Source = track.AppIcon;
                AppBadgeHost.Visibility = Visibility.Visible;
            }
            else
            {
                AppBadgeHost.Visibility = Visibility.Collapsed;
            }

            PlayPauseIcon.Data = (Geometry)FindResource(track.IsPlaying ? "IconPause" : "IconPlay");
            DurTimeText.Text = track.DurationSeconds > 1 ? FormatTime(track.DurationSeconds) : "--:--";
            SeekSlider.FillBrush = s.SliderColorMode switch
            {
                SliderColorMode.Accent => ParseColorBrush(s.AccentColorHex, Color.FromRgb(56, 189, 248)),
                SliderColorMode.White => new SolidColorBrush(Color.FromArgb(242, 255, 255, 255)),
                _ => new SolidColorBrush(track.AccentColor)
            };

            if (!_isSeeking && !_awaitingPosition)
            {
                PosTimeText.Text = track.PositionUnavailable
                    ? (track.PlayerFraction is double fraction ? $"{fraction:P0}" : "--:--")
                    : FormatTime(track.PositionSeconds);
                SeekSlider.Maximum = track.DurationSeconds > 1 ? track.DurationSeconds : 100;
                SeekSlider.Value = track.PlayerFraction is double progress ? progress * SeekSlider.Maximum :
                    track.DurationSeconds > 1 ? track.PositionSeconds : 0;
            }

            if (s.EnableLyrics && !_isSeeking)
            {
                if (track.PositionUnavailable)
                {
                    LyricCurrentText.Text = track.Title;
                    LyricNextText.Text = "";
                    return;
                }
                var (current, next) = LyricsService.Shared.GetLyricState(track.PositionSeconds);
                if (string.IsNullOrWhiteSpace(current) && string.IsNullOrWhiteSpace(next))
                {
                    LyricCurrentText.Text = track.IsPlaying ? $"♪ {track.Title}" : "已暂停";
                    LyricNextText.Text = "";
                }
                else
                {
                    LyricCurrentText.Text = string.IsNullOrWhiteSpace(current) ? "…" : current;
                    LyricNextText.Text = next;
                }
            }
        }

        private void UpdateMediaSourceSwitcher(MusicTrackInfo track)
        {
            var sources = track.AvailableSources;
            if (!track.HasTrack || sources == null || sources.Count < 2)
            {
                if (_renderedSourcesSignature.Length > 0 || MediaSourceSwitcherHost.Visibility == Visibility.Visible)
                {
                    _renderedSourcesSignature = "";
                    MediaSourceSwitcherPanel.Children.Clear();
                    MediaSourceSwitcherHost.Visibility = Visibility.Collapsed;
                }
                return;
            }

            int count = Math.Min(sources.Count, 4);
            var sigBuilder = new StringBuilder(count * 32);
            for (int i = 0; i < count; i++)
            {
                var src = sources[i];
                sigBuilder.Append(src.Id).Append('|')
                    .Append(src.IsSelected ? '1' : '0')
                    .Append(src.IsPlaying ? '1' : '0')
                    .Append(src.AppIcon != null ? '1' : '0')
                    .Append('|').Append(src.Title).Append(';');
            }
            string sig = sigBuilder.ToString();
            if (string.Equals(sig, _renderedSourcesSignature, StringComparison.Ordinal))
                return;
            _renderedSourcesSignature = sig;

            MediaSourceSwitcherPanel.Children.Clear();
            for (int i = 0; i < count; i++)
            {
                var src = sources[i];
                bool isActive = src.IsSelected;
                var slot = new Grid
                {
                    Width = 18,
                    Height = 18,
                    Margin = new Thickness(i == 0 ? 0 : 3, 0, 0, 0),
                    Cursor = Cursors.Hand,
                    Background = Brushes.Transparent,
                    ToolTip = string.IsNullOrWhiteSpace(src.Title)
                        ? $"{src.SourceApp}（{(src.IsPlaying ? "播放中" : "已暂停")}）· 点击切换"
                        : $"{src.SourceApp} · {src.Title}（{(src.IsPlaying ? "播放中" : "已暂停")}）· 点击切换"
                };

                var ring = new Border
                {
                    Width = 18,
                    Height = 18,
                    CornerRadius = new CornerRadius(9),
                    Background = isActive
                        ? new SolidColorBrush(Color.FromArgb(46, 255, 255, 255))
                        : Brushes.Transparent,
                    BorderBrush = isActive
                        ? new SolidColorBrush(Color.FromArgb(175, 56, 189, 248))
                        : Brushes.Transparent,
                    BorderThickness = new Thickness(1)
                };
                slot.Children.Add(ring);

                if (src.AppIcon != null)
                {
                    var iconClip = new Border
                    {
                        Width = 13,
                        Height = 13,
                        CornerRadius = new CornerRadius(3.5),
                        ClipToBounds = true,
                        Opacity = isActive ? 1.0 : 0.62,
                        HorizontalAlignment = HorizontalAlignment.Center,
                        VerticalAlignment = VerticalAlignment.Center,
                        Child = new Image
                        {
                            Source = src.AppIcon,
                            Stretch = Stretch.Uniform
                        }
                    };
                    RenderOptions.SetBitmapScalingMode(iconClip, BitmapScalingMode.HighQuality);
                    slot.Children.Add(iconClip);
                }
                else
                {
                    string glyph = string.IsNullOrWhiteSpace(src.SourceApp) ? "♪" : src.SourceApp.Substring(0, 1);
                    slot.Children.Add(new TextBlock
                    {
                        Text = glyph,
                        FontSize = 9,
                        FontWeight = FontWeights.SemiBold,
                        Foreground = new SolidColorBrush(isActive
                            ? Color.FromArgb(245, 255, 255, 255)
                            : Color.FromArgb(170, 255, 255, 255)),
                        HorizontalAlignment = HorizontalAlignment.Center,
                        VerticalAlignment = VerticalAlignment.Center
                    });
                }

                if (src.IsPlaying)
                {
                    var dot = new Ellipse
                    {
                        Width = 5,
                        Height = 5,
                        Fill = new SolidColorBrush(Color.FromRgb(34, 197, 94)),
                        Stroke = new SolidColorBrush(Color.FromArgb(220, 0, 0, 0)),
                        StrokeThickness = 0.9,
                        HorizontalAlignment = HorizontalAlignment.Right,
                        VerticalAlignment = VerticalAlignment.Bottom,
                        Margin = new Thickness(0, 0, 0.5, 0.5),
                        IsHitTestVisible = false
                    };
                    slot.Children.Add(dot);
                }

                string targetId = src.Id;
                string targetAppId = src.SourceAppId;
                string targetAppName = string.IsNullOrWhiteSpace(src.SourceApp) ? src.SourceAppId : src.SourceApp;
                var slotMenu = new ContextMenu();
                var switchMenuItem = new MenuItem { Header = $"切换到 {targetAppName}" };
                switchMenuItem.Click += async (_, _) => await MusicService.Shared.SelectSourceAsync(targetId);
                var ignoreMenuItem = new MenuItem { Header = $"忽略「{targetAppName}」（不再在灵动岛显示）" };
                ignoreMenuItem.Click += async (_, _) => await MusicService.Shared.IgnoreMediaAppAsync(targetAppId, targetAppName);
                slotMenu.Items.Add(switchMenuItem);
                slotMenu.Items.Add(new Separator());
                slotMenu.Items.Add(ignoreMenuItem);
                slot.ContextMenu = slotMenu;

                slot.MouseEnter += (_, _) =>
                {
                    if (!isActive) ring.Background = new SolidColorBrush(Color.FromArgb(26, 255, 255, 255));
                };
                slot.MouseLeave += (_, _) =>
                {
                    if (!isActive) ring.Background = Brushes.Transparent;
                };
                slot.MouseLeftButtonUp += async (_, args) =>
                {
                    args.Handled = true;
                    await MusicService.Shared.SelectSourceAsync(targetId);
                };

                MediaSourceSwitcherPanel.Children.Add(slot);
            }

            MediaSourceSwitcherHost.Visibility = Visibility.Visible;
        }

        private void UpdateCalendarAndClock()
        {
            var s = SettingsService.Shared.Current;
            var now = DateTime.Now;
            ClockText.Text = s.ShowClockSeconds ? now.ToString("HH:mm:ss") : now.ToString("HH:mm");

            if (now.Month == _renderedMonth && now.Day == _renderedDay &&
                _renderedSundayStart == s.CalendarStartsSunday &&
                string.Equals(_renderedAccentHex, s.AccentColorHex, StringComparison.OrdinalIgnoreCase))
                return;

            _renderedMonth = now.Month;
            _renderedDay = now.Day;
            _renderedSundayStart = s.CalendarStartsSunday;
            _renderedAccentHex = s.AccentColorHex;

            var accentBrush = ParseColorBrush(s.AccentColorHex, Color.FromRgb(56, 189, 248));
            string[] weekdays = { "周日", "周一", "周二", "周三", "周四", "周五", "周六" };
            CalendarMonthText.Text = $"{now.Month}月{now.Day}日";
            CalendarWeekdayText.Text = weekdays[(int)now.DayOfWeek];
            CalendarWeekdayText.Foreground = accentBrush;

            // Update week header labels (Mon-first or Sun-first)
            CalendarWeekHeaderGrid.Children.Clear();
            string[] headers = s.CalendarStartsSunday
                ? new[] { "日", "一", "二", "三", "四", "五", "六" }
                : new[] { "一", "二", "三", "四", "五", "六", "日" };
            for (int i = 0; i < 7; i++)
            {
                bool weekend = s.CalendarStartsSunday ? (i == 0 || i == 6) : (i >= 5);
                CalendarWeekHeaderGrid.Children.Add(new TextBlock
                {
                    Text = headers[i],
                    FontSize = 9,
                    Foreground = weekend ? new SolidColorBrush(Color.FromArgb(145, accentBrush.Color.R, accentBrush.Color.G, accentBrush.Color.B)) : new SolidColorBrush(Color.FromArgb(105, 255, 255, 255)),
                    HorizontalAlignment = HorizontalAlignment.Center
                });
            }

            CalendarDaysGrid.Children.Clear();
            var firstDay = new DateTime(now.Year, now.Month, 1);
            int offset = s.CalendarStartsSunday ? (int)firstDay.DayOfWeek : (((int)firstDay.DayOfWeek + 6) % 7);
            int daysInMonth = DateTime.DaysInMonth(now.Year, now.Month);

            for (int cell = 0; cell < 42; cell++)
            {
                int dayNum = cell - offset + 1;
                if (dayNum < 1 || dayNum > daysInMonth)
                {
                    CalendarDaysGrid.Children.Add(new Border());
                    continue;
                }

                bool isToday = dayNum == now.Day;
                var border = new Border
                {
                    Width = 18,
                    Height = 18,
                    CornerRadius = new CornerRadius(9),
                    Background = isToday ? accentBrush : Brushes.Transparent,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center
                };
                border.Child = new TextBlock
                {
                    Text = dayNum.ToString(CultureInfo.InvariantCulture),
                    FontSize = 9.5,
                    FontWeight = isToday ? FontWeights.Bold : FontWeights.Normal,
                    Foreground = isToday
                        ? new SolidColorBrush(Color.FromRgb(5, 10, 16))
                        : new SolidColorBrush(Color.FromArgb(200, 255, 255, 255)),
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center
                };
                CalendarDaysGrid.Children.Add(border);
            }
        }

        private static SolidColorBrush ParseColorBrush(string? hex, Color fallback)
        {
            try
            {
                if (!string.IsNullOrWhiteSpace(hex) && ColorConverter.ConvertFromString(hex) is Color c)
                    return new SolidColorBrush(c);
            }
            catch { }
            return new SolidColorBrush(fallback);
        }

        private static string FormatTime(double seconds)
        {
            int total = Math.Max(0, (int)Math.Floor(seconds));
            return $"{total / 60}:{total % 60:00}";
        }

        private async void OnPrevClick(object sender, RoutedEventArgs e) => await MusicService.Shared.PreviousTrackAsync();
        private async void OnPlayPauseClick(object sender, RoutedEventArgs e) => await MusicService.Shared.TogglePlayPauseAsync();
        private async void OnNextClick(object sender, RoutedEventArgs e) => await MusicService.Shared.NextTrackAsync();

        private void OnLyricToggleClick(object sender, RoutedEventArgs e)
        {
            SettingsService.Shared.Current.EnableLyrics = !SettingsService.Shared.Current.EnableLyrics;
            SettingsService.Shared.Save();
            UpdateTrackUi(MusicService.Shared.CurrentTrack);
        }

        private void OnLyricMinusClick(object sender, RoutedEventArgs e)
        {
            SettingsService.Shared.Current.LyricsOffsetSeconds -= 0.5;
            SettingsService.Shared.Save();
            UpdateTrackUi(MusicService.Shared.CurrentTrack);
        }

        private void OnLyricPlusClick(object sender, RoutedEventArgs e)
        {
            SettingsService.Shared.Current.LyricsOffsetSeconds += 0.5;
            SettingsService.Shared.Save();
            UpdateTrackUi(MusicService.Shared.CurrentTrack);
        }
    }
}
