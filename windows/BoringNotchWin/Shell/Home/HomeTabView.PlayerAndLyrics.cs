using BoringNotchWin.Interop;
using System.Runtime.InteropServices;
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using System.Windows.Threading;
using BoringNotchWin.Controls;
using BoringNotchWin.Models;
using BoringNotchWin.Services;
using Microsoft.Win32;
using Drawing = System.Drawing;
using Path = System.Windows.Shapes.Path;

namespace BoringNotchWin.Views
{
    public partial class HomeTabView
    {
        // MARK: - 1. Player Card (Retro Cassette & Minimal Album Skins)

        private UIElement BuildPlayerCard(double cardRadius)
        {
            var s = SettingsService.Shared.Current;
            bool isCassette = !string.Equals(s.HomePlayerSkin, "album", StringComparison.OrdinalIgnoreCase);
            return isCassette ? BuildCassettePlayerCard(cardRadius) : BuildMinimalAlbumPlayerCard(cardRadius);
        }

        private Button BuildPlayerSkinToggleButton(bool isCassette)
        {
            var btn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 22,
                Height = 22,
                Background = new SolidColorBrush(Color.FromArgb(30, 255, 255, 255)),
                ToolTip = isCassette ? "切换为极简专辑外观" : "切换为复古磁带机外观",
                Content = new TextBlock
                {
                    Text = isCassette ? "◎" : "▤",
                    FontSize = 10,
                    Foreground = Brushes.White,
                    VerticalAlignment = VerticalAlignment.Center,
                    HorizontalAlignment = HorizontalAlignment.Center
                }
            };
            btn.Click += (_, _) =>
            {
                var cur = SettingsService.Shared.Current;
                cur.HomePlayerSkin = isCassette ? "album" : "cassette";
                SettingsService.Shared.Save();
                RebuildSlots(force: true);
                UpdateTrackUi(_lastTrack);
            };
            return btn;
        }

        private UIElement BuildCassettePlayerCard(double cardRadius)
        {
            double sc = SizeScale;
            var card = new Border
            {
                CornerRadius = new CornerRadius(cardRadius),
                BorderBrush = MakeGlassBorder(82, 14, 36),
                BorderThickness = new Thickness(0.95),
                ClipToBounds = true,
                Background = new LinearGradientBrush(
                    Color.FromArgb(245, 38, 41, 51),
                    Color.FromArgb(250, 18, 20, 26),
                    45)
            };

            var outer = new Grid { Margin = new Thickness(Math.Round(10 * sc), Math.Round(9 * sc), Math.Round(10 * sc), Math.Round(9 * sc)) };
            outer.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            outer.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(8) });
            outer.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Math.Round(56 * sc)) });

            // Left tape deck body
            var leftGrid = new Grid();
            leftGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            leftGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(6) });
            leftGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

            var titleStack = new StackPanel();
            _playerTitleText = new TextBlock
            {
                Text = "等待播放音乐",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(12 * sc, 1),
                FontWeight = FontWeights.SemiBold,
                Foreground = Brushes.White,
                TextTrimming = TextTrimming.CharacterEllipsis
            };
            _playerArtistText = new TextBlock
            {
                Text = "网易云 / QQ音乐 / Edge",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(9.8 * sc, 1),
                Foreground = new SolidColorBrush(Color.FromArgb(165, 255, 255, 255)),
                TextTrimming = TextTrimming.CharacterEllipsis,
                Margin = new Thickness(0, 1.5, 0, 0)
            };
            titleStack.Children.Add(_playerTitleText);
            titleStack.Children.Add(_playerArtistText);
            Grid.SetRow(titleStack, 0);
            leftGrid.Children.Add(titleStack);

            // Tape window with dual spinning reels + hover prev/next controls
            double reelDia = Math.Round(24 * sc);
            _cassetteBarTrackW = Math.Round(24 * sc);
            var windowBorder = new Border
            {
                CornerRadius = new CornerRadius(9),
                Background = new SolidColorBrush(Color.FromArgb(128, 0, 0, 0)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(26, 255, 255, 255)),
                BorderThickness = new Thickness(0.8)
            };
            var windowGrid = new Grid();

            var reelsRow = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
            reelsRow.Children.Add(BuildReel(reelDia, out _reelRotA));
            var tapeBarTrack = new Border
            {
                Width = _cassetteBarTrackW,
                Height = 3.5,
                CornerRadius = new CornerRadius(1.75),
                Background = new SolidColorBrush(Color.FromArgb(36, 255, 255, 255)),
                Margin = new Thickness(Math.Round(10 * sc), 0, Math.Round(10 * sc), 0),
                VerticalAlignment = VerticalAlignment.Center,
                ClipToBounds = true
            };
            _cassetteBarFill = new Border
            {
                Width = 0,
                Height = 3.5,
                CornerRadius = new CornerRadius(1.75),
                HorizontalAlignment = HorizontalAlignment.Left,
                Background = new SolidColorBrush(Color.FromRgb(250, 115, 24))
            };
            tapeBarTrack.Child = _cassetteBarFill;
            reelsRow.Children.Add(tapeBarTrack);
            reelsRow.Children.Add(BuildReel(reelDia, out _reelRotB));
            windowGrid.Children.Add(reelsRow);

            var hoverControls = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Visibility = Visibility.Collapsed
            };
            var prevBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 26,
                Height = 26,
                Margin = new Thickness(0, 0, 10, 0),
                Background = new SolidColorBrush(Color.FromArgb(46, 255, 255, 255)),
                ToolTip = "上一首",
                Content = new Path { Data = (Geometry)FindResource("IconPrev"), Fill = Brushes.White, Stretch = Stretch.Uniform, Width = 11, Height = 10 }
            };
            prevBtn.Click += async (_, _) => await MusicService.Shared.PreviousTrackAsync();
            var nextBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 26,
                Height = 26,
                Background = new SolidColorBrush(Color.FromArgb(46, 255, 255, 255)),
                ToolTip = "下一首",
                Content = new Path { Data = (Geometry)FindResource("IconNext"), Fill = Brushes.White, Stretch = Stretch.Uniform, Width = 11, Height = 10 }
            };
            nextBtn.Click += async (_, _) => await MusicService.Shared.NextTrackAsync();
            hoverControls.Children.Add(prevBtn);
            hoverControls.Children.Add(nextBtn);
            windowGrid.Children.Add(hoverControls);

            windowBorder.Child = windowGrid;
            Grid.SetRow(windowBorder, 2);
            leftGrid.Children.Add(windowBorder);
            Grid.SetColumn(leftGrid, 0);
            outer.Children.Add(leftGrid);

            card.MouseEnter += (_, _) => { reelsRow.Opacity = 0.22; hoverControls.Visibility = Visibility.Visible; };
            card.MouseLeave += (_, _) => { reelsRow.Opacity = 1.0; hoverControls.Visibility = Visibility.Collapsed; };

            // Right brushed-metal side deck (LED + Skin button + Mechanical Counter + Orange Play Button)
            var rightGrid = new Grid();
            rightGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            rightGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(5) });
            rightGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            rightGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            rightGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            var topRight = new Grid();
            _cassetteLedDot = new Ellipse
            {
                Width = 5.5,
                Height = 5.5,
                Fill = new SolidColorBrush(Color.FromArgb(72, 255, 255, 255)),
                HorizontalAlignment = HorizontalAlignment.Left,
                VerticalAlignment = VerticalAlignment.Center
            };
            topRight.Children.Add(_cassetteLedDot);
            var skinBtn = BuildPlayerSkinToggleButton(isCassette: true);
            skinBtn.HorizontalAlignment = HorizontalAlignment.Right;
            topRight.Children.Add(skinBtn);
            Grid.SetRow(topRight, 0);
            rightGrid.Children.Add(topRight);

            var counterBox = new Border
            {
                CornerRadius = new CornerRadius(5),
                Background = new SolidColorBrush(Color.FromArgb(195, 0, 0, 0)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(30, 255, 255, 255)),
                BorderThickness = new Thickness(0.7),
                Padding = new Thickness(4, 3, 4, 3)
            };
            _cassetteCounterText = new TextBlock
            {
                Text = "00:00",
                FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                FontSize = Math.Round(9.5 * sc, 1),
                FontWeight = FontWeights.Bold,
                Foreground = Brushes.White,
                HorizontalAlignment = HorizontalAlignment.Center
            };
            counterBox.Child = _cassetteCounterText;
            Grid.SetRow(counterBox, 2);
            rightGrid.Children.Add(counterBox);

            _playerPlayIcon = new Path
            {
                Data = (Geometry)FindResource("IconPlay"),
                Fill = Brushes.White,
                Stretch = Stretch.Uniform,
                Width = Math.Round(12 * sc),
                Height = Math.Round(12 * sc)
            };
            var hwPlayBtn = new Button
            {
                Style = (Style)FindResource("NotchPillButton"),
                Height = Math.Round(30 * sc),
                HorizontalAlignment = HorizontalAlignment.Stretch,
                Background = new LinearGradientBrush(Color.FromRgb(252, 128, 38), Color.FromRgb(224, 84, 18), 90),
                ToolTip = "播放 / 暂停",
                Content = _playerPlayIcon
            };
            hwPlayBtn.Click += async (_, _) => await MusicService.Shared.TogglePlayPauseAsync();
            Grid.SetRow(hwPlayBtn, 4);
            rightGrid.Children.Add(hwPlayBtn);

            Grid.SetColumn(rightGrid, 2);
            outer.Children.Add(rightGrid);
            card.Child = outer;
            AttachAlbumIgnoreMenu(card);
            return card;
        }

        private static Grid BuildReel(double diameter, out RotateTransform rot)
        {
            rot = new RotateTransform(0);
            var g = new Grid
            {
                Width = diameter,
                Height = diameter,
                RenderTransformOrigin = new Point(0.5, 0.5),
                RenderTransform = rot
            };
            g.Children.Add(new Ellipse
            {
                Fill = new SolidColorBrush(Color.FromArgb(20, 255, 255, 255)),
                Stroke = new SolidColorBrush(Color.FromArgb(65, 255, 255, 255)),
                StrokeThickness = 1.2
            });
            for (int i = 0; i < 3; i++)
            {
                g.Children.Add(new Border
                {
                    Width = 2.2,
                    Height = diameter * 0.56,
                    CornerRadius = new CornerRadius(1),
                    Background = new SolidColorBrush(Color.FromArgb(190, 255, 255, 255)),
                    RenderTransformOrigin = new Point(0.5, 0.5),
                    RenderTransform = new RotateTransform(i * 60)
                });
            }
            g.Children.Add(new Ellipse
            {
                Width = diameter * 0.34,
                Height = diameter * 0.34,
                Fill = new SolidColorBrush(Color.FromArgb(220, 0, 0, 0)),
                Stroke = new SolidColorBrush(Color.FromRgb(250, 115, 24)),
                StrokeThickness = 1
            });
            return g;
        }

        private UIElement BuildMinimalAlbumPlayerCard(double cardRadius)
        {
            double sc = SizeScale;
            var card = new Border
            {
                CornerRadius = new CornerRadius(cardRadius),
                BorderBrush = MakeGlassBorder(82, 14, 36),
                BorderThickness = new Thickness(0.95),
                ClipToBounds = true,
                Background = new LinearGradientBrush(
                    Color.FromArgb(240, 26, 30, 40),
                    Color.FromArgb(248, 12, 14, 19),
                    45)
            };

            var cardHost = new Grid();
            _albumCardAmbientOverlay = new Border
            {
                IsHitTestVisible = false,
                Opacity = 0.0
            };
            cardHost.Children.Add(_albumCardAmbientOverlay);

            var root = new Grid { Margin = new Thickness(Math.Round(11 * sc), Math.Round(9 * sc), Math.Round(11 * sc), Math.Round(9 * sc)) };
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            // Top row: cover + title/artist + skin switch
            double coverSize = Math.Round(52 * sc);
            var topGrid = new Grid();
            topGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(coverSize) });
            topGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(9) });
            topGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            topGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var artBorder = new Border
            {
                Width = coverSize,
                Height = coverSize,
                CornerRadius = new CornerRadius(Math.Round(11 * sc)),
                Background = new SolidColorBrush(Color.FromArgb(24, 255, 255, 255)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(62, 255, 255, 255)),
                BorderThickness = new Thickness(0.9),
                ClipToBounds = true
            };
            var artInner = new Grid();
            _playerPlaceholderIcon = new Path
            {
                Data = (Geometry)FindResource("IconMusicNote"),
                Stroke = new SolidColorBrush(Color.FromArgb(80, 255, 255, 255)),
                StrokeThickness = 1.8,
                Stretch = Stretch.Uniform,
                Width = Math.Round(20 * sc),
                Height = Math.Round(20 * sc)
            };
            _playerAlbumArt = new Image { Stretch = Stretch.UniformToFill };
            RenderOptions.SetBitmapScalingMode(_playerAlbumArt, BitmapScalingMode.HighQuality);
            artInner.Children.Add(_playerPlaceholderIcon);
            artInner.Children.Add(_playerAlbumArt);
            artBorder.Child = artInner;
            Grid.SetColumn(artBorder, 0);
            topGrid.Children.Add(artBorder);

            var metaStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
            _playerTitleText = new TextBlock
            {
                Text = "等待播放音乐",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(12.5 * sc, 1),
                FontWeight = FontWeights.SemiBold,
                Foreground = Brushes.White,
                TextTrimming = TextTrimming.CharacterEllipsis
            };
            _playerArtistText = new TextBlock
            {
                Text = "未在播放",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(10 * sc, 1),
                Foreground = new SolidColorBrush(Color.FromArgb(170, 255, 255, 255)),
                TextTrimming = TextTrimming.CharacterEllipsis,
                Margin = new Thickness(0, 2, 0, 0)
            };
            _playerSourcesPanel = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            _playerSourcesHost = new Border
            {
                Visibility = Visibility.Collapsed,
                CornerRadius = new CornerRadius(8),
                Background = new SolidColorBrush(Color.FromArgb(24, 255, 255, 255)),
                Padding = new Thickness(3, 1, 3, 1),
                Margin = new Thickness(0, 3, 0, 0),
                HorizontalAlignment = HorizontalAlignment.Left,
                Child = _playerSourcesPanel
            };
            metaStack.Children.Add(_playerTitleText);
            metaStack.Children.Add(_playerArtistText);
            metaStack.Children.Add(_playerSourcesHost);
            Grid.SetColumn(metaStack, 2);
            topGrid.Children.Add(metaStack);

            var skinBtn = BuildPlayerSkinToggleButton(isCassette: false);
            skinBtn.VerticalAlignment = VerticalAlignment.Top;
            Grid.SetColumn(skinBtn, 3);
            topGrid.Children.Add(skinBtn);

            Grid.SetRow(topGrid, 0);
            root.Children.Add(topGrid);

            // Middle transport bar
            var transport = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
            double skipSz = Math.Round(24 * sc);
            double playSz = Math.Round(30 * sc);
            var prevBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = skipSz,
                Height = skipSz,
                Background = Brushes.Transparent,
                ToolTip = "上一首",
                Content = new Path { Data = (Geometry)FindResource("IconPrev"), Fill = Brushes.White, Stretch = Stretch.Uniform, Width = Math.Round(11 * sc), Height = Math.Round(10 * sc) }
            };
            prevBtn.Click += async (_, _) => await MusicService.Shared.PreviousTrackAsync();

            _playerPlayIcon = new Path { Data = (Geometry)FindResource("IconPlay"), Fill = Brushes.White, Stretch = Stretch.Uniform, Width = Math.Round(12 * sc), Height = Math.Round(12 * sc) };
            var playBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = playSz,
                Height = playSz,
                Margin = new Thickness(Math.Round(14 * sc), 0, Math.Round(14 * sc), 0),
                Background = new SolidColorBrush(Color.FromArgb(52, 255, 255, 255)),
                ToolTip = "播放 / 暂停",
                Content = _playerPlayIcon
            };
            playBtn.Click += async (_, _) => await MusicService.Shared.TogglePlayPauseAsync();

            var nextBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = skipSz,
                Height = skipSz,
                Background = Brushes.Transparent,
                ToolTip = "下一首",
                Content = new Path { Data = (Geometry)FindResource("IconNext"), Fill = Brushes.White, Stretch = Stretch.Uniform, Width = Math.Round(11 * sc), Height = Math.Round(10 * sc) }
            };
            nextBtn.Click += async (_, _) => await MusicService.Shared.NextTrackAsync();

            transport.Children.Add(prevBtn);
            transport.Children.Add(playBtn);
            transport.Children.Add(nextBtn);
            Grid.SetRow(transport, 2);
            root.Children.Add(transport);

            // Bottom SlimSlider
            _playerSeekSlider = new SlimSlider
            {
                Minimum = 0,
                Maximum = 100,
                Value = 0,
                ShowThumb = false,
                Height = 11,
                FillBrush = new SolidColorBrush(Color.FromArgb(238, 255, 255, 255))
            };
            _playerSeekSlider.EditingChanged += editing =>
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
            _playerSeekSlider.ValueCommitted += async val =>
            {
                var track = MusicService.Shared.CurrentTrack;
                if (!track.HasTrack || _seekTrackKey != $"{track.TrackKey}|{track.SourceAppId}") return;
                int req = _seekRequest;
                _awaitingPosition = true;
                double frac = Math.Clamp(val / _playerSeekSlider.Maximum, 0, 1);
                await MusicService.Shared.SeekFractionAsync(frac);
                if (req != _seekRequest) return;
                _awaitingPosition = false;
                _ = Dispatcher.BeginInvoke(() => UpdateTrackUi(MusicService.Shared.CurrentTrack));
            };
            Grid.SetRow(_playerSeekSlider, 4);
            root.Children.Add(_playerSeekSlider);

            cardHost.Children.Add(root);
            card.Child = cardHost;
            AttachAlbumIgnoreMenu(card);
            return card;
        }

        private static void AttachAlbumIgnoreMenu(FrameworkElement el)
        {
            el.ContextMenu = new ContextMenu();
            el.ContextMenuOpening += (_, e) =>
            {
                var track = MusicService.Shared.CurrentTrack;
                if (!track.HasTrack || el.ContextMenu == null) { e.Handled = true; return; }
                el.ContextMenu.Items.Clear();
                string appName = string.IsNullOrWhiteSpace(track.SourceApp) ? track.SourceAppId : track.SourceApp;
                var item = new MenuItem { Header = $"忽略「{appName}」（不再在灵动岛显示）" };
                string id = track.SourceAppId;
                string name = appName;
                item.Click += async (_, _) => await MusicService.Shared.IgnoreMediaAppAsync(id, name);
                el.ContextMenu.Items.Add(item);
            };
        }

        // MARK: - 2. Frameless 3-Line Lyrics Card (Zero Outer Box — Floats Directly Over Glass!)

        private UIElement BuildFramelessLyricsCard()
        {
            double sc = SizeScale;
            var root = new Grid { Margin = new Thickness(4, 4, 4, 4), Background = Brushes.Transparent };
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            var linesStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
            _lyricPrevText = new TextBlock
            {
                Text = "",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(10.5 * sc, 1),
                Foreground = new SolidColorBrush(Color.FromArgb(95, 255, 255, 255)),
                TextTrimming = TextTrimming.CharacterEllipsis,
                TextAlignment = TextAlignment.Center,
                Margin = new Thickness(0, 0, 0, Math.Round(4 * sc))
            };
            _lyricCurrText = new TextBlock
            {
                Text = "播放音乐后自动同步歌词",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(13.5 * sc, 1),
                FontWeight = FontWeights.Bold,
                Foreground = Brushes.White,
                TextWrapping = TextWrapping.Wrap,
                MaxHeight = Math.Round(42 * sc),
                TextTrimming = TextTrimming.CharacterEllipsis,
                TextAlignment = TextAlignment.Center
            };
            _lyricNextText = new TextBlock
            {
                Text = "",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(10.5 * sc, 1),
                Foreground = new SolidColorBrush(Color.FromArgb(120, 255, 255, 255)),
                TextTrimming = TextTrimming.CharacterEllipsis,
                TextAlignment = TextAlignment.Center,
                Margin = new Thickness(0, Math.Round(4 * sc), 0, 0)
            };
            linesStack.Children.Add(_lyricPrevText);
            linesStack.Children.Add(_lyricCurrText);
            linesStack.Children.Add(_lyricNextText);
            Grid.SetRow(linesStack, 0);
            root.Children.Add(linesStack);

            var tools = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                HorizontalAlignment = HorizontalAlignment.Center,
                Opacity = 0.65
            };
            var minusBtn = new Button { Content = "-0.5", Style = (Style)FindResource("NotchSegmentButton"), Height = 18, Padding = new Thickness(5, 0, 5, 0), FontSize = 9, Foreground = new SolidColorBrush(Color.FromArgb(170, 255, 255, 255)), ToolTip = "歌词提前 0.5 秒" };
            minusBtn.Click += (_, _) => { SettingsService.Shared.Current.LyricsOffsetSeconds -= 0.5; SettingsService.Shared.Save(); UpdateTrackUi(_lastTrack); };

            bool enabled = SettingsService.Shared.Current.EnableLyrics;
            _lyricToggleBtn = new Button
            {
                Content = "词",
                Style = (Style)FindResource("NotchSegmentButton"),
                Height = 19,
                Padding = new Thickness(7, 0, 7, 0),
                Margin = new Thickness(3, 0, 3, 0),
                FontSize = 9.5,
                FontWeight = FontWeights.SemiBold,
                Background = new SolidColorBrush(enabled ? Color.FromArgb(46, 56, 189, 248) : Color.FromArgb(22, 255, 255, 255)),
                Foreground = new SolidColorBrush(enabled ? Color.FromRgb(125, 211, 252) : Color.FromArgb(150, 255, 255, 255)),
                ToolTip = "开启 / 关闭实时歌词"
            };
            _lyricToggleBtn.Click += (_, _) => { SettingsService.Shared.Current.EnableLyrics = !SettingsService.Shared.Current.EnableLyrics; SettingsService.Shared.Save(); RebuildSlots(force: true); UpdateTrackUi(_lastTrack); };

            var plusBtn = new Button { Content = "+0.5", Style = (Style)FindResource("NotchSegmentButton"), Height = 18, Padding = new Thickness(5, 0, 5, 0), FontSize = 9, Foreground = new SolidColorBrush(Color.FromArgb(170, 255, 255, 255)), ToolTip = "歌词延后 0.5 秒" };
            plusBtn.Click += (_, _) => { SettingsService.Shared.Current.LyricsOffsetSeconds += 0.5; SettingsService.Shared.Save(); UpdateTrackUi(_lastTrack); };

            tools.Children.Add(minusBtn);
            tools.Children.Add(_lyricToggleBtn);
            tools.Children.Add(plusBtn);
            Grid.SetRow(tools, 1);
            root.Children.Add(tools);

            root.MouseEnter += (_, _) => tools.Opacity = 1.0;
            root.MouseLeave += (_, _) => tools.Opacity = 0.65;
            return root;
        }

        // MARK: - Live Music & Lyrics Updates

        public void UpdateTrackUi(MusicTrackInfo track)
        {
            _lastTrack = track;
            var s = SettingsService.Shared.Current;

            if (!track.HasTrack)
            {
                if (_playerTitleText != null) _playerTitleText.Text = "等待播放音乐";
                if (_playerArtistText != null) _playerArtistText.Text = "网易云 / QQ音乐 / Edge";
                if (_playerAlbumArt != null) _playerAlbumArt.Source = null;
                if (_playerPlaceholderIcon != null) _playerPlaceholderIcon.Visibility = Visibility.Visible;
                if (_playerPlayIcon != null) _playerPlayIcon.Data = (Geometry)FindResource("IconPlay");
                if (_cassetteCounterText != null) _cassetteCounterText.Text = "00:00";
                if (_cassetteLedDot != null) _cassetteLedDot.Fill = new SolidColorBrush(Color.FromArgb(72, 255, 255, 255));
                if (_cassetteBarFill != null) _cassetteBarFill.Width = 0;
                if (_playerSeekSlider != null && !_isSeeking) _playerSeekSlider.Value = 0;
                if (_lyricPrevText != null) _lyricPrevText.Text = "";
                if (_lyricCurrText != null) _lyricCurrText.Text = "播放音乐后自动同步歌词";
                if (_lyricNextText != null) _lyricNextText.Text = "";
                SetCassetteReelSpin(false);
                UpdateMediaSourceSwitcher(track);
                return;
            }

            if (_playerTitleText != null) _playerTitleText.Text = track.Title;
            if (_playerArtistText != null) _playerArtistText.Text = string.IsNullOrWhiteSpace(track.Artist) ? track.SourceApp : track.Artist;

            var art = track.AlbumArt ?? track.AppIcon;
            if (_playerAlbumArt != null)
            {
                _playerAlbumArt.Source = art;
                _playerAlbumArt.Effect = s.EnableAlbumGlow && art != null
                    ? new System.Windows.Media.Effects.DropShadowEffect { Color = track.AccentColor, ShadowDepth = 0, BlurRadius = 14, Opacity = 0.55 } : null;
            }
            if (_playerPlaceholderIcon != null) _playerPlaceholderIcon.Visibility = art != null ? Visibility.Collapsed : Visibility.Visible;
            if (_albumCardAmbientOverlay != null)
            {
                if (s.PlayerColorTinting && track.HasTrack)
                {
                    var c = track.AccentColor;
                    _albumCardAmbientOverlay.Background = new RadialGradientBrush(
                        Color.FromArgb(92, c.R, c.G, c.B),
                        Colors.Transparent)
                    {
                        Center = new Point(0.22, 0.28),
                        GradientOrigin = new Point(0.22, 0.28),
                        RadiusX = 0.85,
                        RadiusY = 0.85
                    };
                    _albumCardAmbientOverlay.Opacity = track.IsPlaying ? 0.92 : 0.45;
                }
                else
                {
                    _albumCardAmbientOverlay.Opacity = 0.0;
                }
            }
            if (_playerPlayIcon != null) _playerPlayIcon.Data = (Geometry)FindResource(track.IsPlaying ? "IconPause" : "IconPlay");

            int elSec = Math.Max(0, (int)Math.Floor(track.PositionSeconds));
            if (_cassetteCounterText != null) _cassetteCounterText.Text = $"{elSec / 60:00}:{elSec % 60:00}";
            if (_cassetteLedDot != null)
            {
                _cassetteLedDot.Fill = new SolidColorBrush(track.IsPlaying ? Color.FromRgb(250, 115, 24) : Color.FromArgb(72, 255, 255, 255));
            }
            double frac = track.DurationSeconds > 1 ? Math.Clamp(track.PositionSeconds / track.DurationSeconds, 0, 1) : (track.PlayerFraction ?? 0);
            if (_cassetteBarFill != null) _cassetteBarFill.Width = _cassetteBarTrackW * frac;
            if (_playerSeekSlider != null && !_isSeeking && !_awaitingPosition)
            {
                _playerSeekSlider.Value = frac * _playerSeekSlider.Maximum;
                _playerSeekSlider.FillBrush = s.SliderColorMode switch
                {
                    SliderColorMode.White => new SolidColorBrush(Color.FromArgb(242, 255, 255, 255)),
                    _ => new SolidColorBrush(track.AccentColor)
                };
            }

            SetCassetteReelSpin(track.IsPlaying && IsVisible);
            UpdateMediaSourceSwitcher(track);

            if (_lyricCurrText != null)
            {
                if (!s.EnableLyrics)
                {
                    if (_lyricPrevText != null) _lyricPrevText.Text = "";
                    _lyricCurrText.Text = track.Title;
                    if (_lyricNextText != null) _lyricNextText.Text = track.Artist;
                }
                else
                {
                    var (prev, curr, next) = LyricsService.Shared.GetThreeLineLyricState(track.PositionSeconds);
                    if (_lyricPrevText != null) _lyricPrevText.Text = prev;
                    _lyricCurrText.Text = string.IsNullOrWhiteSpace(curr) ? track.Title : curr;
                    if (_lyricNextText != null) _lyricNextText.Text = string.IsNullOrWhiteSpace(next) ? (string.IsNullOrWhiteSpace(curr) ? track.Artist : "") : next;
                }
            }
        }

        private void SetCassetteReelSpin(bool active)
        {
            if (_reelRotA == null || _reelRotB == null) return;
            if (active == _reelSpinning) return;
            _reelSpinning = active;
            if (active)
            {
                var animA = new DoubleAnimation(0, 360, TimeSpan.FromSeconds(4.2)) { RepeatBehavior = RepeatBehavior.Forever };
                var animB = new DoubleAnimation(0, 360, TimeSpan.FromSeconds(4.2)) { RepeatBehavior = RepeatBehavior.Forever };
                _reelRotA.BeginAnimation(RotateTransform.AngleProperty, animA);
                _reelRotB.BeginAnimation(RotateTransform.AngleProperty, animB);
            }
            else
            {
                _reelRotA.BeginAnimation(RotateTransform.AngleProperty, null);
                _reelRotB.BeginAnimation(RotateTransform.AngleProperty, null);
            }
        }

        private void UpdateMediaSourceSwitcher(MusicTrackInfo track)
        {
            if (_playerSourcesHost == null || _playerSourcesPanel == null) return;
            var sources = track.AvailableSources;
            if (sources == null || sources.Count < 2)
            {
                if (_playerSourcesHost.Visibility != Visibility.Collapsed)
                {
                    _playerSourcesHost.Visibility = Visibility.Collapsed;
                    _playerSourcesPanel.Children.Clear();
                    _renderedSourcesSig = "";
                }
                return;
            }

            string sig = string.Join("|", sources.Select(x => $"{x.Id}:{x.IsSelected}:{x.IsPlaying}"));
            if (sig == _renderedSourcesSig) return;
            _renderedSourcesSig = sig;

            _playerSourcesPanel.Children.Clear();
            foreach (var src in sources.Take(4))
            {
                string cid = src.Id;
                var btn = new Button
                {
                    Style = (Style)FindResource("NotchCircleButton"),
                    Width = 17,
                    Height = 17,
                    Margin = new Thickness(1.5, 0, 1.5, 0),
                    Background = new SolidColorBrush(src.IsSelected ? Color.FromArgb(65, 56, 189, 248) : Color.FromArgb(20, 255, 255, 255)),
                    ToolTip = $"{src.SourceApp}（点击切换）",
                    Content = src.AppIcon != null
                        ? (UIElement)new Image { Source = src.AppIcon, Width = 11, Height = 11, Stretch = Stretch.Uniform }
                        : new TextBlock { Text = string.IsNullOrEmpty(src.SourceApp) ? "♪" : src.SourceApp[..1], FontSize = 8.5, Foreground = Brushes.White }
                };
                btn.Click += async (_, _) => await MusicService.Shared.SelectSourceAsync(cid);
                _playerSourcesPanel.Children.Add(btn);
            }
            _playerSourcesHost.Visibility = Visibility.Visible;
        }
    }
}
