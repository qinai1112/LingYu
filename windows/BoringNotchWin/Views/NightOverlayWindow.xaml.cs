using System;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using BoringNotchWin.Interop;

namespace BoringNotchWin.Views
{
    /// <summary>
    /// Full-screen click-through, focus-free, capture-excluded overlay window.
    /// Works identically in SDR and HDR without altering GPU ICC profiles.
    /// </summary>
    public partial class NightOverlayWindow : Window
    {
        public NightOverlayWindow()
        {
            InitializeComponent();
            SourceInitialized += OnSourceInitialized;
        }

        private void OnSourceInitialized(object? sender, EventArgs e)
        {
            IntPtr hwnd = new WindowInteropHelper(this).Handle;
            if (hwnd == IntPtr.Zero) return;

            long exStyle = Win32Native.GetWindowLongPtr(hwnd, Win32Native.GWL_EXSTYLE);
            exStyle |= Win32Native.WS_EX_TRANSPARENT | Win32Native.WS_EX_TOOLWINDOW | Win32Native.WS_EX_NOACTIVATE;
            Win32Native.SetWindowLongPtr(hwnd, Win32Native.GWL_EXSTYLE, exStyle);

            // Exclude night tint overlay from screenshots & screen recordings
            Win32Native.SetWindowDisplayAffinity(hwnd, Win32Native.WDA_EXCLUDEFROMCAPTURE);
        }

        public void ApplyTint(Color color)
        {
            if (color.A == 0)
            {
                if (IsVisible) Hide();
                return;
            }

            Left = SystemParameters.VirtualScreenLeft;
            Top = SystemParameters.VirtualScreenTop;
            Width = SystemParameters.VirtualScreenWidth;
            Height = SystemParameters.VirtualScreenHeight;
            TintLayer.Background = new SolidColorBrush(color);

            if (!IsVisible)
            {
                Show();
            }
        }
    }
}
