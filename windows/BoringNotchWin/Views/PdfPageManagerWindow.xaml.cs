using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class PdfPageManagerWindow : Window
    {
        private const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;

        [DllImport("dwmapi.dll", PreserveSig = true)]
        private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

        private readonly List<PdfPageEntryWin> _workingPages;

        public PdfPageManagerWindow()
        {
            InitializeComponent();
            SourceInitialized += (_, _) =>
            {
                try
                {
                    var hwnd = new WindowInteropHelper(this).Handle;
                    if (hwnd != IntPtr.Zero)
                    {
                        int useDark = 1;
                        DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, ref useDark, sizeof(int));
                    }
                }
                catch { }
            };
            var svc = PdfToolboxService.Shared;
            _workingPages = svc.Pages.Select(p => new PdfPageEntryWin
            {
                OriginalIndex = p.OriginalIndex,
                Rotation = p.Rotation,
                Thumbnail = p.Thumbnail,
                DocumentVersion = p.DocumentVersion,
                IsBlank = p.IsBlank
            }).ToList();

            TitleText.Text = svc.InputPaths.Count > 0 ? Path.GetFileName(svc.InputPaths[0]) : "PDF 页面管理";
            RenderGrid();
        }

        private void RenderGrid()
        {
            CountText.Text = $"共 {_workingPages.Count} 页";
            PagesWrap.Children.Clear();

            for (int i = 0; i < _workingPages.Count; i++)
            {
                int idx = i;
                var entry = _workingPages[i];

                var card = new Border
                {
                    Width = 116,
                    Margin = new Thickness(0, 0, 10, 10),
                    Padding = new Thickness(7),
                    CornerRadius = new CornerRadius(10),
                    Background = new SolidColorBrush(Color.FromArgb(18, 255, 255, 255)),
                    BorderBrush = entry.IsBlank
                        ? new SolidColorBrush(Color.FromArgb(180, 239, 68, 68))
                        : new SolidColorBrush(Color.FromArgb(24, 255, 255, 255)),
                    BorderThickness = new Thickness(1)
                };

                var stack = new StackPanel();
                var imgHost = new Grid { Width = 96, Height = 120, Background = new SolidColorBrush(Color.FromArgb(16, 255, 255, 255)) };

                if (entry.Thumbnail is { Length: > 0 })
                {
                    var bmp = new BitmapImage();
                    bmp.BeginInit();
                    bmp.CacheOption = BitmapCacheOption.OnLoad;
                    using var stream = new System.IO.MemoryStream(entry.Thumbnail);
                    bmp.StreamSource = stream;
                    bmp.EndInit();
                    var img = new Image
                    {
                        Source = bmp,
                        Stretch = Stretch.Uniform,
                        RenderTransformOrigin = new Point(0.5, 0.5),
                        RenderTransform = new RotateTransform(entry.Rotation)
                    };
                    imgHost.Children.Add(img);
                }
                else
                {
                    imgHost.Children.Add(new TextBlock
                    {
                        Text = $"P{entry.OriginalIndex + 1}",
                        Foreground = Brushes.Gray,
                        HorizontalAlignment = HorizontalAlignment.Center,
                        VerticalAlignment = VerticalAlignment.Center
                    });
                }

                if (entry.IsBlank)
                {
                    imgHost.Children.Add(new Border
                    {
                        Background = new SolidColorBrush(Color.FromArgb(220, 239, 68, 68)),
                        CornerRadius = new CornerRadius(6),
                        Padding = new Thickness(5, 1, 5, 1),
                        HorizontalAlignment = HorizontalAlignment.Right,
                        VerticalAlignment = VerticalAlignment.Top,
                        Margin = new Thickness(4),
                        Child = new TextBlock { Text = "空白", FontSize = 9, Foreground = Brushes.White, FontWeight = FontWeights.Bold }
                    });
                }
                stack.Children.Add(imgHost);

                var controls = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 6, 0, 0), HorizontalAlignment = HorizontalAlignment.Center };
                controls.Children.Add(new TextBlock
                {
                    Text = $"#{idx + 1}",
                    FontSize = 10,
                    Foreground = Brushes.White,
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(0, 0, 4, 0)
                });

                controls.Children.Add(MakeMiniBtn("←", idx > 0, () => { (_workingPages[idx - 1], _workingPages[idx]) = (_workingPages[idx], _workingPages[idx - 1]); RenderGrid(); }));
                controls.Children.Add(MakeMiniBtn("→", idx + 1 < _workingPages.Count, () => { (_workingPages[idx + 1], _workingPages[idx]) = (_workingPages[idx], _workingPages[idx + 1]); RenderGrid(); }));
                controls.Children.Add(MakeMiniBtn("↻", true, () => { _workingPages[idx].Rotation = (_workingPages[idx].Rotation + 90) % 360; RenderGrid(); }));
                controls.Children.Add(MakeMiniBtn("✕", _workingPages.Count > 1, () => { _workingPages.RemoveAt(idx); RenderGrid(); }, isDanger: true));

                stack.Children.Add(controls);
                card.Child = stack;
                PagesWrap.Children.Add(card);
            }
        }

        private Button MakeMiniBtn(string label, bool enabled, Action onClick, bool isDanger = false)
        {
            var btn = new Button
            {
                Content = label,
                Style = (Style)FindResource("NotchPillButton"),
                Width = 19,
                Height = 19,
                Margin = new Thickness(1.5, 0, 0, 0),
                FontSize = 9.5,
                Padding = new Thickness(0),
                IsEnabled = enabled,
                Background = new SolidColorBrush(isDanger ? Color.FromArgb(52, 239, 68, 68) : Color.FromArgb(26, 255, 255, 255)),
                Foreground = isDanger ? new SolidColorBrush(Color.FromRgb(248, 113, 113)) : Brushes.White,
                BorderThickness = new Thickness(0)
            };
            btn.Click += (_, _) => onClick();
            return btn;
        }

        private void OnExtractRangeClick(object sender, RoutedEventArgs e)
        {
            string spec = RangeBox.Text.Trim();
            if (string.IsNullOrEmpty(spec)) return;
            PdfToolboxService.Shared.RunExtractRange(spec);
            Close();
        }

        private async void OnScanBlanksClick(object sender, RoutedEventArgs e)
        {
            await PdfToolboxService.Shared.ScanBlankPagesAsync(autoRemove: false);
            var blanks = new HashSet<int>(PdfToolboxService.Shared.Pages.Where(p => p.IsBlank).Select(p => p.OriginalIndex));
            foreach (var p in _workingPages) p.IsBlank = blanks.Contains(p.OriginalIndex);
            BlankBar.Visibility = Visibility.Visible;
            BlankStatusText.Text = PdfToolboxService.Shared.BlankScanMessage;
            RemoveBlanksBtn.Visibility = blanks.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            RenderGrid();
        }

        private void OnRemoveBlanksClick(object sender, RoutedEventArgs e)
        {
            _workingPages.RemoveAll(p => p.IsBlank);
            if (_workingPages.Count == 0) return;
            RemoveBlanksBtn.Visibility = Visibility.Collapsed;
            RenderGrid();
        }

        private void OnExportClick(object sender, RoutedEventArgs e)
        {
            if (_workingPages.Count == 0) return;
            PdfToolboxService.Shared.RunApplyPages(_workingPages);
            Close();
        }
    }
}
