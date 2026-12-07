using System;
using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Threading;
using BoringNotchWin.Models;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class HomeTabView : UserControl
    {
        private readonly DispatcherTimer _clockTimer;
        private readonly DispatcherTimer _seekHintTimer;
        private bool _isSeeking;
        private DateTime _lastSeekCommitUtc = DateTime.MinValue;
        private int _renderedMonth = -1;
        private int _renderedDay = -1;

        public HomeTabView()
        {
            InitializeComponent();

            _seekHintTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2.6) };
            _seekHintTimer.Tick += (_, _) =>
            {
                _seekHintTimer.Stop();
                SeekHintText.Visibility = Visibility.Collapsed;
            };

            SeekSlider.EditingChanged += editing => _isSeeking = editing;

            // Live timestamp & lyrics preview while dragging (without spamming SMTC IPC!)
            SeekSlider.UserValueChanged += val =>
            {
                var track = MusicService.Shared.CurrentTrack;
                if (!track.HasTrack) return;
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

                if (track.DurationSeconds <= 1)
                {
                    ShowSeekHint("当前播放器未提供总时长");
                    return;
                }

                _lastSeekCommitUtc = DateTime.UtcNow;
                var (ok, reason) = await MusicService.Shared.SeekAsync(val);
                if (!ok)
                {
                    _lastSeekCommitUtc = DateTime.MinValue;
                    ShowSeekHint(reason ?? "当前播放器暂不支持系统进度跳转");
                    UpdateTrackUi(MusicService.Shared.CurrentTrack);
                }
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
            Unloaded += (_, _) =>
            {
                _clockTimer.Stop();
                _seekHintTimer.Stop();
            };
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
                return;
            }

            TrackTitleText.Text = track.Title;
            TrackArtistText.Text = string.IsNullOrWhiteSpace(track.Artist) ? track.SourceApp : track.Artist;
            TrackArtistText.Foreground = new SolidColorBrush(track.AccentColor);

            if (track.AlbumArt != null)
            {
                AlbumArtImage.Source = track.AlbumArt;
                AlbumPlaceholderIcon.Visibility = Visibility.Collapsed;
                AlbumGlowBackdrop.Background = new SolidColorBrush(track.AccentColor);
                AlbumGlowBackdrop.Opacity = track.IsPlaying ? 0.42 : 0.12;
            }
            else if (track.AppIcon != null)
            {
                AlbumArtImage.Source = track.AppIcon;
                AlbumPlaceholderIcon.Visibility = Visibility.Collapsed;
                AlbumGlowBackdrop.Background = new SolidColorBrush(track.AccentColor);
                AlbumGlowBackdrop.Opacity = track.IsPlaying ? 0.28 : 0.08;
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
            SeekSlider.FillBrush = new SolidColorBrush(track.AccentColor);

            bool inSeekGrace = (DateTime.UtcNow - _lastSeekCommitUtc).TotalSeconds < 0.75;
            if (!_isSeeking && !inSeekGrace)
            {
                PosTimeText.Text = FormatTime(track.PositionSeconds);
                SeekSlider.Maximum = Math.Max(1.0, track.DurationSeconds > 1 ? track.DurationSeconds : 100.0);
                SeekSlider.Value = track.DurationSeconds > 1 ? Math.Min(track.DurationSeconds, track.PositionSeconds) : 0;
            }

            if (s.EnableLyrics && !_isSeeking)
            {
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

        private void UpdateCalendarAndClock()
        {
            var now = DateTime.Now;
            ClockText.Text = now.ToString("HH:mm");

            if (now.Month == _renderedMonth && now.Day == _renderedDay) return;
            _renderedMonth = now.Month;
            _renderedDay = now.Day;

            string[] weekdays = { "周日", "周一", "周二", "周三", "周四", "周五", "周六" };
            CalendarMonthText.Text = $"{now.Month}月{now.Day}日";
            CalendarWeekdayText.Text = weekdays[(int)now.DayOfWeek];

            CalendarDaysGrid.Children.Clear();
            var firstDay = new DateTime(now.Year, now.Month, 1);
            int offset = ((int)firstDay.DayOfWeek + 6) % 7;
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
                    Background = isToday ? new SolidColorBrush(Color.FromRgb(56, 189, 248)) : Brushes.Transparent,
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
