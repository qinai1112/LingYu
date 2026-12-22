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
        // MARK: - 3. Clock Card (Saturn Starfield & Daylight Sky Skins + Responsive Right Orb)

        private UIElement BuildClockCard(double cardRadius)
        {
            double sc = SizeScale;
            bool isSaturn = !string.Equals(SettingsService.Shared.Current.HomeClockSkin, "sky", StringComparison.OrdinalIgnoreCase);
            bool isDay = DateTime.Now.Hour >= 6 && DateTime.Now.Hour < 18;

            var card = new Border
            {
                CornerRadius = new CornerRadius(cardRadius),
                BorderBrush = MakeGlassBorder(76, 14, 34),
                BorderThickness = new Thickness(0.95),
                ClipToBounds = true,
                Cursor = Cursors.Hand,
                ToolTip = "点击切换「星空土星 / 晴朗天空」外观",
                Background = isSaturn
                    ? new LinearGradientBrush(Color.FromRgb(15, 16, 40), Color.FromRgb(8, 10, 24), 45)
                    : (isDay
                        ? new LinearGradientBrush(Color.FromRgb(56, 138, 224), Color.FromRgb(118, 164, 198), 45)
                        : new LinearGradientBrush(Color.FromRgb(20, 36, 86), Color.FromRgb(10, 16, 40), 45))
            };

            var root = new Grid();

            // Responsive trailing-anchored Saturn / Sun-Moon decoration
            if (isSaturn)
            {
                var orb = new Grid
                {
                    Width = Math.Round(80 * sc),
                    Height = Math.Round(80 * sc),
                    HorizontalAlignment = HorizontalAlignment.Right,
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(0, Math.Round(8 * sc), Math.Round(4 * sc), 0),
                    IsHitTestVisible = false
                };
                orb.Children.Add(new Ellipse
                {
                    Fill = new RadialGradientBrush(Color.FromArgb(72, 252, 210, 138), Colors.Transparent)
                });
                orb.Children.Add(new Ellipse
                {
                    Width = Math.Round(78 * sc),
                    Height = Math.Round(21 * sc),
                    Stroke = new SolidColorBrush(Color.FromArgb(195, 250, 200, 108)),
                    StrokeThickness = 2.2,
                    RenderTransformOrigin = new Point(0.5, 0.5),
                    RenderTransform = new RotateTransform(-20)
                });
                orb.Children.Add(new Ellipse
                {
                    Width = Math.Round(36 * sc),
                    Height = Math.Round(36 * sc),
                    Fill = new RadialGradientBrush(Color.FromRgb(252, 214, 148), Color.FromRgb(118, 72, 46))
                    {
                        GradientOrigin = new Point(0.3, 0.3)
                    }
                });
                root.Children.Add(orb);
            }
            else
            {
                double orbD = Math.Round(68 * sc);
                root.Children.Add(new Ellipse
                {
                    Width = orbD,
                    Height = orbD,
                    HorizontalAlignment = HorizontalAlignment.Right,
                    VerticalAlignment = VerticalAlignment.Top,
                    Margin = new Thickness(0, 8, 8, 0),
                    IsHitTestVisible = false,
                    Fill = new RadialGradientBrush(
                        isDay ? Color.FromRgb(255, 238, 168) : Color.FromArgb(215, 224, 236, 255),
                        Colors.Transparent)
                });
            }

            var content = new Grid { Margin = new Thickness(Math.Round(11 * sc)) };
            content.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            content.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            content.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            content.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            var top = new Grid();
            _clockDateText = new TextBlock
            {
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(10.5 * sc, 1),
                FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(Color.FromArgb(228, 255, 255, 255))
            };
            _clockLunarText = new TextBlock
            {
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(9.8 * sc, 1),
                Foreground = new SolidColorBrush(Color.FromArgb(182, 255, 255, 255)),
                HorizontalAlignment = HorizontalAlignment.Right
            };
            top.Children.Add(_clockDateText);
            top.Children.Add(_clockLunarText);
            Grid.SetRow(top, 0);
            content.Children.Add(top);

            _clockTimeText = new TextBlock
            {
                Text = DateTime.Now.ToString("HH:mm"),
                FontFamily = new FontFamily("Segoe UI Variable Display, Segoe UI"),
                FontSize = Math.Round(36 * sc, 1),
                FontWeight = FontWeights.Bold,
                Foreground = Brushes.White
            };
            Grid.SetRow(_clockTimeText, 2);
            content.Children.Add(_clockTimeText);

            var sub = new TextBlock
            {
                Text = isSaturn ? "✦ 星辰模式" : (isDay ? "☀ 晴朗白昼" : "☾ 静谧夜空"),
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(9.5 * sc, 1),
                Foreground = new SolidColorBrush(isSaturn ? Color.FromRgb(250, 200, 108) : Color.FromArgb(195, 255, 255, 255))
            };
            Grid.SetRow(sub, 3);
            content.Children.Add(sub);

            if (SettingsService.Shared.Current.ShowCalendar)
            {
                _month = new TextBlock { FontFamily = new FontFamily("Consolas"), FontSize = 11,
                    Foreground = Brushes.White, TextAlignment = TextAlignment.Center };
                var combined = new StackPanel();
                combined.Children.Add(content);
                combined.Children.Add(_month);
                root.Children.Add(new Viewbox { Child = combined, StretchDirection = StretchDirection.DownOnly });
                _calendarDate = default;
            }
            else root.Children.Add(content);
            card.Child = root;
            card.MouseLeftButtonUp += (_, _) =>
            {
                var cur = SettingsService.Shared.Current;
                cur.HomeClockSkin = isSaturn ? "sky" : "saturn";
                SettingsService.Shared.Save();
                RebuildSlots(force: true);
            };
            return card;
        }

        private void UpdateClockLive()
        {
            if (_month != null && _calendarDate != DateTime.Today)
            {
                _calendarDate = DateTime.Today;
                bool sun = SettingsService.Shared.Current.CalendarStartsSunday;
                var first = new DateTime(_calendarDate.Year, _calendarDate.Month, 1);
                int offset = ((int)first.DayOfWeek + (sun ? 0 : 6)) % 7;
                string text = sun ? "Su Mo Tu We Th Fr Sa" : "Mo Tu We Th Fr Sa Su";
                text += "\n" + new string(' ', offset * 3);
                for (int day = 1; day <= DateTime.DaysInMonth(first.Year, first.Month); day++)
                    text += $"{day,2}" + ((offset + day) % 7 == 0 ? "\n" : " ");
                _month.Text = text.TrimEnd();
            }
            if (_clockTimeText == null) return;
            var now = DateTime.Now;
            bool showSec = SettingsService.Shared.Current.ShowClockSeconds;
            _clockTimeText.Text = showSec ? now.ToString("HH:mm:ss") : now.ToString("HH:mm");
            if (_clockDateText != null)
            {
                string[] weekdays = { "周日", "周一", "周二", "周三", "周四", "周五", "周六" };
                _clockDateText.Text = $"{now.Month}月{now.Day}日 {weekdays[(int)now.DayOfWeek]}";
            }
            if (_clockLunarText != null)
            {
                _clockLunarText.Text = FormatLunarDate(now);
            }
        }

        private static string FormatLunarDate(DateTime dt)
        {
            try
            {
                var cal = new ChineseLunisolarCalendar();
                int year = cal.GetYear(dt);
                int month = cal.GetMonth(dt);
                int leap = cal.GetLeapMonth(year);
                bool isLeap = leap > 0 && month == leap;
                if (leap > 0 && month >= leap) month--;
                int day = cal.GetDayOfMonth(dt);
                string m = (month >= 1 && month <= 12) ? LunarMonths[month - 1] : "";
                string d = (day >= 1 && day <= 30) ? LunarDays[day - 1] : "";
                return (isLeap ? "闰" : "") + m + d;
            }
            catch
            {
                return "";
            }
        }

        // MARK: - 4. Multi-Page Quick Notes Card (1:1 Pagination Dots, Bottom Copy/Done)

        private UIElement BuildQuickNotesCard(double cardRadius)
        {
            double sc = SizeScale;
            var activeNotes = QuickNotesService.Shared.GetSortedNotes().Where(n => !n.IsCompleted).Take(4).ToList();
            int clamped = activeNotes.Count == 0 ? 0 : Math.Clamp(_selectedNotePage, 0, activeNotes.Count - 1);
            _selectedNotePage = clamped;

            var card = new Border
            {
                CornerRadius = new CornerRadius(cardRadius),
                BorderBrush = MakeGlassBorder(76, 14, 34),
                BorderThickness = new Thickness(0.95),
                ClipToBounds = true,
                Background = new LinearGradientBrush(
                    Color.FromArgb(242, 36, 31, 23),
                    Color.FromArgb(245, 20, 18, 15),
                    45)
            };

            var mainCols = new Grid { Margin = new Thickness(Math.Round(11 * sc)) };
            mainCols.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            mainCols.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var leftGrid = new Grid();
            leftGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            leftGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(6) });
            leftGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            leftGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(6) });
            leftGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

            // Header
            var hdr = new Grid();
            var titleStack = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            titleStack.Children.Add(new Path
            {
                Data = (Geometry)FindResource("IconPencil"),
                Stroke = new SolidColorBrush(Color.FromRgb(252, 194, 76)),
                StrokeThickness = 1.8,
                Stretch = Stretch.Uniform,
                Width = 10,
                Height = 10,
                Margin = new Thickness(0, 0, 5, 0)
            });
            titleStack.Children.Add(new TextBlock
            {
                Text = "随手便签",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(11 * sc, 1),
                FontWeight = FontWeights.SemiBold,
                Foreground = Brushes.White
            });
            if (activeNotes.Count > 0)
            {
                titleStack.Children.Add(new Border
                {
                    CornerRadius = new CornerRadius(7),
                    Background = new SolidColorBrush(Color.FromArgb(42, 252, 194, 76)),
                    Padding = new Thickness(5, 0.5, 5, 0.5),
                    Margin = new Thickness(5, 0, 0, 0),
                    Child = new TextBlock
                    {
                        Text = activeNotes.Count.ToString(CultureInfo.InvariantCulture),
                        FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                        FontSize = 9.5,
                        FontWeight = FontWeights.Bold,
                        Foreground = new SolidColorBrush(Color.FromRgb(252, 194, 76))
                    }
                });
            }
            hdr.Children.Add(titleStack);

            var allBtn = new Button
            {
                Content = "全部",
                Style = (Style)FindResource("NotchSegmentButton"),
                Height = 18,
                Padding = new Thickness(4, 0, 4, 0),
                FontSize = 9.5,
                Foreground = new SolidColorBrush(Color.FromArgb(150, 255, 255, 255)),
                HorizontalAlignment = HorizontalAlignment.Right
            };
            allBtn.Click += (_, _) => QuickNoteRequested?.Invoke();
            hdr.Children.Add(allBtn);
            Grid.SetRow(hdr, 0);
            leftGrid.Children.Add(hdr);

            // Inline input composer
            var inputBorder = new Border
            {
                CornerRadius = new CornerRadius(8),
                Background = new SolidColorBrush(Color.FromArgb(100, 0, 0, 0)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(32, 255, 255, 255)),
                BorderThickness = new Thickness(0.9),
                Padding = new Thickness(7, 3, 7, 3)
            };
            var inputGrid = new Grid();
            var placeholder = new TextBlock
            {
                Text = "随手记… 回车保存",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(10 * sc, 1),
                Foreground = new SolidColorBrush(Color.FromArgb(115, 255, 255, 255)),
                VerticalAlignment = VerticalAlignment.Center,
                IsHitTestVisible = false
            };
            var tb = new TextBox
            {
                Background = Brushes.Transparent,
                BorderThickness = new Thickness(0),
                Foreground = Brushes.White,
                CaretBrush = Brushes.White,
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(10.5 * sc, 1),
                VerticalAlignment = VerticalAlignment.Center
            };
            tb.PreviewMouseLeftButtonDown += (_, _) => RequestKeyboardActivation?.Invoke();
            tb.GotFocus += (_, _) =>
            {
                RequestKeyboardActivation?.Invoke();
                inputBorder.BorderBrush = new SolidColorBrush(Color.FromArgb(190, 252, 194, 76));
            };
            tb.LostFocus += (_, _) => inputBorder.BorderBrush = new SolidColorBrush(Color.FromArgb(32, 255, 255, 255));
            tb.TextChanged += (_, _) => placeholder.Visibility = string.IsNullOrEmpty(tb.Text) ? Visibility.Visible : Visibility.Collapsed;
            tb.KeyDown += (_, e) =>
            {
                if (e.Key == Key.Enter)
                {
                    e.Handled = true;
                    string txt = tb.Text.Trim();
                    if (!string.IsNullOrEmpty(txt))
                    {
                        _selectedNotePage = 0;
                        QuickNotesService.Shared.AddNote(txt);
                    }
                }
            };
            inputGrid.Children.Add(placeholder);
            inputGrid.Children.Add(tb);
            inputBorder.Child = inputGrid;
            Grid.SetRow(inputBorder, 2);
            leftGrid.Children.Add(inputBorder);

            // Focused note body + bottom Copy/Done bar
            if (activeNotes.Count == 0)
            {
                var emptyTxt = new TextBlock
                {
                    Text = "支持中文输入，回车即存 · 随时速记待办与灵感",
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = Math.Round(9.8 * sc, 1),
                    Foreground = new SolidColorBrush(Color.FromArgb(110, 255, 255, 255)),
                    TextWrapping = TextWrapping.Wrap,
                    VerticalAlignment = VerticalAlignment.Center
                };
                Grid.SetRow(emptyTxt, 4);
                leftGrid.Children.Add(emptyTxt);
            }
            else
            {
                var note = activeNotes[clamped];
                string noteId = note.Id;
                string noteText = note.Text;
                var bodyGrid = new Grid();
                bodyGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
                bodyGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

                var noteBlock = new TextBlock
                {
                    Text = "○  " + noteText,
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = Math.Round(10.8 * sc, 1),
                    Foreground = new SolidColorBrush(Color.FromArgb(230, 255, 255, 255)),
                    TextWrapping = TextWrapping.Wrap,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    Cursor = Cursors.Hand,
                    ToolTip = "点击复制便签"
                };
                noteBlock.MouseLeftButtonUp += (_, _) =>
                {
                    try { Clipboard.SetText(noteText); OperationFeedback.Post("已复制便签内容"); } catch { }
                };
                Grid.SetRow(noteBlock, 0);
                bodyGrid.Children.Add(noteBlock);

                var actRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 4, 0, 0) };
                var copyBtn = new Button
                {
                    Content = "复制",
                    Style = (Style)FindResource("NotchPillButton"),
                    Height = Math.Round(19 * sc),
                    Padding = new Thickness(7, 0, 7, 0),
                    FontSize = Math.Round(9.2 * sc, 1),
                    Margin = new Thickness(0, 0, 6, 0),
                    Background = new SolidColorBrush(Color.FromArgb(24, 255, 255, 255)),
                    Foreground = new SolidColorBrush(Color.FromArgb(195, 255, 255, 255))
                };
                copyBtn.Click += (_, _) =>
                {
                    try { Clipboard.SetText(noteText); OperationFeedback.Post("已复制便签内容"); } catch { }
                };
                var doneBtn = new Button
                {
                    Content = "完成",
                    Style = (Style)FindResource("NotchPillButton"),
                    Height = Math.Round(19 * sc),
                    Padding = new Thickness(7, 0, 7, 0),
                    FontSize = Math.Round(9.2 * sc, 1),
                    Background = new SolidColorBrush(Color.FromArgb(40, 252, 194, 76)),
                    Foreground = new SolidColorBrush(Color.FromRgb(252, 194, 76))
                };
                doneBtn.Click += (_, _) => QuickNotesService.Shared.ToggleCompleted(noteId);

                actRow.Children.Add(copyBtn);
                actRow.Children.Add(doneBtn);
                Grid.SetRow(actRow, 1);
                bodyGrid.Children.Add(actRow);

                Grid.SetRow(bodyGrid, 4);
                leftGrid.Children.Add(bodyGrid);
            }

            Grid.SetColumn(leftGrid, 0);
            mainCols.Children.Add(leftGrid);

            // Exact 1:1 pagination dots — ONLY shown when >= 2 active notes exist!
            if (activeNotes.Count >= 2)
            {
                var dotsStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
                for (int i = 0; i < activeNotes.Count; i++)
                {
                    int idx = i;
                    bool sel = idx == clamped;
                    var dot = new Ellipse
                    {
                        Width = sel ? 7 : 5,
                        Height = sel ? 7 : 5,
                        Margin = new Thickness(0, 3, 0, 3),
                        Fill = new SolidColorBrush(sel ? Color.FromRgb(252, 194, 76) : Color.FromArgb(62, 255, 255, 255)),
                        Cursor = Cursors.Hand,
                        ToolTip = $"第 {idx + 1} 条便签"
                    };
                    dot.MouseLeftButtonUp += (_, _) => { _selectedNotePage = idx; RebuildSlots(force: true); };
                    dotsStack.Children.Add(dot);
                }
                var dotsPill = new Border
                {
                    CornerRadius = new CornerRadius(7),
                    Background = new SolidColorBrush(Color.FromArgb(84, 0, 0, 0)),
                    Padding = new Thickness(4, 5, 4, 5),
                    Margin = new Thickness(6, 0, 0, 0),
                    VerticalAlignment = VerticalAlignment.Center,
                    Child = dotsStack
                };
                Grid.SetColumn(dotsPill, 1);
                mainCols.Children.Add(dotsPill);
            }

            card.Child = mainCols;
            return card;
        }
    }
}
