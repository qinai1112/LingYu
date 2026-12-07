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
        private bool _isSeeking;
        private int _renderedMonth = -1;
        private int _renderedDay = -1;

        public HomeTabView()
        {
            InitializeComponent();

            SeekSlider.EditingChanged += editing => _isSeeking = editing;
            SeekSlider.UserValueChanged += val =>
            {
                if (MusicService.Shared.CurrentTrack.DurationSeconds > 1)
                {
                    _ = MusicService.Shared.SeekAsync(val);
                }
            };

            _clockTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
            _clockTimer.Tick += (_, _) => UpdateCalendarAndClock();

            Loaded += (_, _) =>
            {
                UpdateCalendarAndClock();
                _clockTimer.Start();
                UpdateTrackUi(MusicService.Shared.CurrentTrack);
            };
            Unloaded += (_, _) => _clockTimer.Stop();
        }

        public void UpdateTrackUi(MusicTrackInfo track)
        {
            if (!track.HasTrack)
            {
                TrackTitleText.Text = "暂无正在播放的音乐";
                TrackArtistText.Text = "支持网易云 / QQ音乐 / 酷狗 / Edge";
                SourceBadge.Visibility = Visibility.Collapsed;
                AlbumArtImage.Source = null;
                AlbumPlaceholder.Visibility = Visibility.Visible;
                PlayPauseBtn.Content = "▶";
                PosTimeText.Text = "0:00";
                DurTimeText.Text = "0:00";
                if (!_isSeeking) SeekSlider.Value = 0;
                LyricLineText.Text = "播放音乐后自动同步纯白原语歌词";
                return;
            }

            TrackTitleText.Text = track.Title;
            TrackArtistText.Text = string.IsNullOrWhiteSpace(track.Artist) ? track.SourceApp : track.Artist;

            if (!string.IsNullOrWhiteSpace(track.SourceApp))
            {
                SourceBadgeText.Text = track.SourceApp;
                SourceBadge.Visibility = Visibility.Visible;
            }
            else
            {
                SourceBadge.Visibility = Visibility.Collapsed;
            }

            if (track.AlbumArt != null)
            {
                AlbumArtImage.Source = track.AlbumArt;
                AlbumPlaceholder.Visibility = Visibility.Collapsed;
            }
            else
            {
                AlbumArtImage.Source = null;
                AlbumPlaceholder.Visibility = Visibility.Visible;
            }

            PlayPauseBtn.Content = track.IsPlaying ? "⏸" : "▶";
            PosTimeText.Text = FormatTime(track.PositionSeconds);
            DurTimeText.Text = track.DurationSeconds > 1 ? FormatTime(track.DurationSeconds) : "--:--";

            if (!_isSeeking)
            {
                SeekSlider.Maximum = Math.Max(1.0, track.DurationSeconds > 1 ? track.DurationSeconds : 100.0);
                SeekSlider.Value = track.DurationSeconds > 1 ? Math.Min(track.DurationSeconds, track.PositionSeconds) : 0;
            }

            string lyric = LyricsService.Shared.GetActiveLine(track.PositionSeconds);
            LyricLineText.Text = string.IsNullOrWhiteSpace(lyric)
                ? (track.IsPlaying ? $"♪ {track.Title}" : "已暂停")
                : lyric;
        }

        private void UpdateCalendarAndClock()
        {
            var now = DateTime.Now;
            ClockText.Text = now.ToString("HH:mm");

            if (now.Month == _renderedMonth && now.Day == _renderedDay) return;
            _renderedMonth = now.Month;
            _renderedDay = now.Day;

            string[] weekdays = { "周日", "周一", "周二", "周三", "周四", "周五", "周六" };
            CalendarMonthText.Text = $"{now.Year}年{now.Month}月";
            CalendarWeekdayText.Text = weekdays[(int)now.DayOfWeek];

            CalendarDaysGrid.Children.Clear();
            var firstDay = new DateTime(now.Year, now.Month, 1);
            int offset = ((int)firstDay.DayOfWeek + 6) % 7; // Monday = 0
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
                    CornerRadius = new CornerRadius(5),
                    Background = isToday ? new SolidColorBrush(Color.FromRgb(56, 189, 248)) : Brushes.Transparent,
                    Margin = new Thickness(1)
                };
                border.Child = new TextBlock
                {
                    Text = dayNum.ToString(CultureInfo.InvariantCulture),
                    FontSize = 9.5,
                    FontWeight = isToday ? FontWeights.Bold : FontWeights.Normal,
                    Foreground = isToday
                        ? new SolidColorBrush(Color.FromRgb(8, 12, 18))
                        : new SolidColorBrush(Color.FromArgb(210, 255, 255, 255)),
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
