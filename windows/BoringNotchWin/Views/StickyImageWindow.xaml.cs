using System;
using System.IO;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media.Imaging;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class StickyImageWindow : Window
    {
        private readonly string _imagePath;
        private readonly double _baseWidth;
        private readonly double _baseHeight;
        private double _scale = 1.0;

        public StickyImageWindow(string imagePath)
        {
            InitializeComponent();
            _imagePath = imagePath;

            var bmp = new BitmapImage();
            bmp.BeginInit();
            bmp.CacheOption = BitmapCacheOption.OnLoad;
            bmp.UriSource = new Uri(imagePath);
            bmp.EndInit();
            bmp.Freeze();

            PinImage.Source = bmp;

            double maxW = SystemParameters.PrimaryScreenWidth * 0.62;
            double maxH = SystemParameters.PrimaryScreenHeight * 0.62;
            double initScale = Math.Min(1.0, Math.Min(maxW / Math.Max(1, bmp.PixelWidth), maxH / Math.Max(1, bmp.PixelHeight)));
            _baseWidth = Math.Max(120, bmp.PixelWidth * initScale);
            _baseHeight = Math.Max(80, bmp.PixelHeight * initScale);

            Width = _baseWidth + 20;
            Height = _baseHeight + 20;

            BuildContextMenu();
        }

        private void BuildContextMenu()
        {
            var menu = new ContextMenu();

            var copyItem = new MenuItem { Header = "复制图片" };
            copyItem.Click += (_, _) => CopyImageAndFlash();
            menu.Items.Add(copyItem);

            var annotateItem = new MenuItem { Header = "标注 / 打码" };
            annotateItem.Click += (_, _) => ScreenshotService.Shared.OpenAnnotator(_imagePath);
            menu.Items.Add(annotateItem);

            var ocrItem = new MenuItem { Header = "离线识别文字 (OCR 复制)" };
            ocrItem.Click += async (_, _) =>
            {
                var (ok, txt) = await ImageToolsService.RecognizeTextOfflineAsync(_imagePath);
                if (ok)
                {
                    try { Clipboard.SetText(txt); } catch { }
                    await FlashToastAsync("已复制识别文字");
                }
                else
                {
                    await FlashToastAsync(txt);
                }
            };
            menu.Items.Add(ocrItem);

            var saveItem = new MenuItem { Header = "另存到桌面" };
            saveItem.Click += async (_, _) =>
            {
                try
                {
                    string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                    string dest = ImageToolsService.MakeUniqueOutputPath(desktop, Path.GetFileNameWithoutExtension(_imagePath), "png");
                    File.Copy(_imagePath, dest, overwrite: false);
                    await FlashToastAsync("已保存到桌面");
                }
                catch { }
            };
            menu.Items.Add(saveItem);

            menu.Items.Add(new Separator());

            var resetItem = new MenuItem { Header = "还原 100% 大小与不透明度" };
            resetItem.Click += (_, _) =>
            {
                _scale = 1.0;
                Opacity = 1.0;
                Width = _baseWidth + 20;
                Height = _baseHeight + 20;
            };
            menu.Items.Add(resetItem);

            var closeItem = new MenuItem { Header = "关闭贴图 (Esc)" };
            closeItem.Click += (_, _) => Close();
            menu.Items.Add(closeItem);

            ContextMenu = menu;
        }

        private void OnMouseDown(object sender, MouseButtonEventArgs e)
        {
            if (e.ClickCount == 2)
            {
                CopyImageAndFlash();
                return;
            }
            if (e.LeftButton == MouseButtonState.Pressed)
            {
                try { DragMove(); } catch { }
            }
        }

        private void OnMouseWheel(object sender, MouseWheelEventArgs e)
        {
            if (Keyboard.Modifiers.HasFlag(ModifierKeys.Shift))
            {
                Opacity = Math.Clamp(Opacity + (e.Delta > 0 ? 0.08 : -0.08), 0.28, 1.0);
                _ = FlashToastAsync($"透明度 {(int)Math.Round(Opacity * 100)}%");
                return;
            }

            _scale = Math.Clamp(_scale * (e.Delta > 0 ? 1.1 : 0.9), 0.25, 4.0);
            Width = Math.Max(90, _baseWidth * _scale) + 20;
            Height = Math.Max(60, _baseHeight * _scale) + 20;
        }

        private void CopyImageAndFlash()
        {
            if (PinImage.Source is BitmapSource src)
            {
                try
                {
                    ClipboardService.Shared.SuppressNextUpdate();
                    Clipboard.SetImage(src);
                    _ = FlashToastAsync("已复制图片");
                }
                catch { }
            }
        }

        private async Task FlashToastAsync(string msg)
        {
            ToastText.Text = msg;
            ToastBadge.Visibility = Visibility.Visible;
            await Task.Delay(1100);
            ToastBadge.Visibility = Visibility.Collapsed;
        }

        private void OnKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Escape) Close();
        }

        public void RefreshIfPathMatches(string updatedPath)
        {
            if (!string.Equals(_imagePath, updatedPath, StringComparison.OrdinalIgnoreCase)) return;
            Dispatcher.BeginInvoke(() =>
            {
                try
                {
                    if (!File.Exists(_imagePath)) return;
                    var bmp = new BitmapImage();
                    bmp.BeginInit();
                    bmp.CacheOption = BitmapCacheOption.OnLoad;
                    bmp.CreateOptions = BitmapCreateOptions.IgnoreImageCache;
                    bmp.UriSource = new Uri(_imagePath);
                    bmp.EndInit();
                    bmp.Freeze();
                    PinImage.Source = bmp;
                }
                catch { }
            });
        }

        private void OnCloseClick(object sender, RoutedEventArgs e) => Close();
    }
}
