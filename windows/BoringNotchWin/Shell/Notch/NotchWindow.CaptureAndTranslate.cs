using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Effects;
using System.Windows.Threading;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class NotchWindow
    {
        // MARK: - Phase 2 Interactive Screenshot & Selection Translation Flows

        public async void StartInteractiveScreenshot()
        {
            if (_isCapturingScreen) return;
            _isCapturingScreen = true;
            bool wasExpanded = _isExpanded;

            try
            {
                SetExpanded(false);
                Visibility = Visibility.Hidden;
                await Task.Delay(180);

                var overlay = new CaptureOverlayWindow();
                bool capturedOk = false;
                overlay.CaptureCompleted += ok => capturedOk = ok;
                overlay.Closed += (_, _) =>
                {
                    Dispatcher.BeginInvoke(() =>
                    {
                        _isCapturingScreen = false;
                        if (!_isHiddenForFullscreen)
                        {
                            Visibility = Visibility.Visible;
                            Topmost = false;
                            Topmost = true;
                        }
                        if (capturedOk)
                        {
                            if (wasExpanded)
                            {
                                SetExpanded(true);
                                SelectTab(NotchTab.Capture);
                            }
                            else
                            {
                                ShowClosedToast("截屏已吸入灵动岛");
                            }
                        }
                    });
                };
                overlay.Show();
                overlay.Activate();
            }
            catch
            {
                _isCapturingScreen = false;
                if (!_isHiddenForFullscreen) Visibility = Visibility.Visible;
            }
        }

        public void ToggleScrollingCaptureFromHotkey()
        {
            if (_activeScrollingOverlay != null)
            {
                _activeScrollingOverlay.TriggerFinishOrCancelFromHotkey();
                return;
            }
            StartScrollingCapture();
        }

        public async void StartScrollingCapture()
        {
            if (_isCapturingScreen || _activeScrollingOverlay != null) return;
            _isCapturingScreen = true;
            bool wasExpanded = _isExpanded;
            IntPtr prevForeground = Win32Native.GetForegroundWindow();

            try
            {
                SetExpanded(false);
                Visibility = Visibility.Hidden;
                await Task.Delay(180);

                var picker = new CaptureOverlayWindow(
                    regionPickOnly: true,
                    customGuideText: "拖动框选长截图区域 · 松手后自动滚动拼接，动鼠标可切手动（右键或 Esc 取消）");
                System.Drawing.Rectangle? chosen = null;
                picker.RegionSelected += rect => chosen = rect;
                picker.Closed += (_, _) =>
                {
                    _ = Dispatcher.BeginInvoke(async () =>
                    {
                        if (!_isHiddenForFullscreen)
                        {
                            Visibility = Visibility.Visible;
                            Topmost = false;
                            Topmost = true;
                        }

                        if (chosen == null || chosen.Value.Width < 60 || chosen.Value.Height < 80)
                        {
                            if (prevForeground != IntPtr.Zero)
                            {
                                Win32Native.FocusExternalWindowAtPoint(0, 0, prevForeground);
                            }
                            _isCapturingScreen = false;
                            return;
                        }

                        // Hand foreground back to the window under the selected capture area BEFORE scrolling starts
                        int cx = chosen.Value.Left + chosen.Value.Width / 2;
                        int cy = chosen.Value.Top + chosen.Value.Height / 2;
                        Win32Native.FocusExternalWindowAtPoint(cx, cy, prevForeground);

                        await Task.Delay(140);
                        var scroller = new ScrollingCaptureOverlayWindow(chosen.Value, prevForeground);
                        _activeScrollingOverlay = scroller;
                        scroller.SessionCompleted += savedOk =>
                        {
                            _ = Dispatcher.BeginInvoke(() =>
                            {
                                _activeScrollingOverlay = null;
                                _isCapturingScreen = false;
                                if (savedOk)
                                {
                                    if (wasExpanded)
                                    {
                                        SetExpanded(true);
                                        SelectTab(NotchTab.Capture);
                                    }
                                    else
                                    {
                                        ShowClosedToast("长截图已吸入灵动岛并复制");
                                    }
                                }
                            });
                        };
                        scroller.Show();
                    });
                };
                picker.Show();
                picker.Activate();
            }
            catch
            {
                _activeScrollingOverlay = null;
                _isCapturingScreen = false;
                if (!_isHiddenForFullscreen) Visibility = Visibility.Visible;
            }
        }

        public async void StartFullscreenRecording()
        {
            SetExpanded(false);
            await Task.Delay(220);
            await ScreenRecorderService.Shared.StartRecordingAsync(null);
        }

        public async void StartRegionRecording()
        {
            if (_isCapturingScreen) return;
            _isCapturingScreen = true;
            try
            {
                SetExpanded(false);
                Visibility = Visibility.Hidden;
                await Task.Delay(180);

                var overlay = new CaptureOverlayWindow(regionPickOnly: true);
                System.Drawing.Rectangle? chosen = null;
                overlay.RegionSelected += rect => chosen = rect;
                overlay.Closed += (_, _) =>
                {
                    Dispatcher.BeginInvoke(async () =>
                    {
                        _isCapturingScreen = false;
                        if (!_isHiddenForFullscreen)
                        {
                            Visibility = Visibility.Visible;
                            Topmost = false;
                            Topmost = true;
                        }
                        if (chosen != null)
                        {
                            await Task.Delay(120);
                            await ScreenRecorderService.Shared.StartRecordingAsync(chosen);
                        }
                    });
                };
                overlay.Show();
                overlay.Activate();
            }
            catch
            {
                _isCapturingScreen = false;
                if (!_isHiddenForFullscreen) Visibility = Visibility.Visible;
            }
        }

        public void StartWindowCenterPicker()
        {
            SetExpanded(false);
            WindowCenterService.Shared.StartPicker();
        }

        private async void OnClosedStopRecClick(object sender, RoutedEventArgs e)
        {
            e.Handled = true;
            SuppressHoverOpenAfterActionClick();
            var item = await ScreenRecorderService.Shared.StopRecordingAsync();
            if (item != null)
            {
                SetExpanded(true);
                SelectTab(NotchTab.Capture);
                CaptureView.SwitchToRecordingSubMode();
            }
        }

        private async Task TriggerSelectionTranslateAsync()
        {
            try
            {
                // Fire non-destructive Ctrl+C BEFORE activating/expanding the notch
                var translateTask = TranslationService.Shared.GrabSelectionAndTranslateAsync();
                await Task.Delay(155);
                SetExpanded(true);
                SelectTab(NotchTab.Translate);
                await translateTask;
            }
            catch { }
        }
    }
}
