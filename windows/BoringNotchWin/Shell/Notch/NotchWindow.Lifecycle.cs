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
        private IntPtr ResolveTargetMonitorHandle()
        {
            var monitors = Win32Native.GetMonitorDescriptors();
            if (monitors.Count == 0)
            {
                return Win32Native.MonitorFromPoint(new Win32Native.POINT { X = 0, Y = 0 }, Win32Native.MONITOR_DEFAULTTOPRIMARY);
            }

            var s = SettingsService.Shared.Current;
            if (s.DisplayFollowMode == MultiDisplayMode.LockSpecific && !string.IsNullOrWhiteSpace(s.LockedMonitorDeviceName))
            {
                foreach (var m in monitors)
                {
                    if (string.Equals(m.DeviceName, s.LockedMonitorDeviceName, StringComparison.OrdinalIgnoreCase))
                        return m.Handle;
                }
            }
            else if (s.DisplayFollowMode == MultiDisplayMode.FollowCursor)
            {
                if (Win32Native.GetCursorPos(out var pt))
                {
                    IntPtr h = Win32Native.MonitorFromPoint(pt, Win32Native.MONITOR_DEFAULTTONEAREST);
                    if (h != IntPtr.Zero) return h;
                }
                if (_currentMonitorHandle != IntPtr.Zero) return _currentMonitorHandle;
            }

            foreach (var m in monitors)
            {
                if (m.IsPrimary) return m.Handle;
            }
            return monitors[0].Handle;
        }

        private void PositionWindowOnMonitor(IntPtr hMonitor)
        {
            if (hMonitor == IntPtr.Zero)
            {
                hMonitor = Win32Native.MonitorFromPoint(new Win32Native.POINT { X = 0, Y = 0 }, Win32Native.MONITOR_DEFAULTTOPRIMARY);
            }
            _currentMonitorHandle = hMonitor;

            var mi = new Win32Native.MONITORINFO { cbSize = System.Runtime.InteropServices.Marshal.SizeOf<Win32Native.MONITORINFO>() };
            if (!Win32Native.GetMonitorInfo(hMonitor, ref mi))
            {
                double sw = SystemParameters.PrimaryScreenWidth;
                Top = 0;
                Left = (sw - Width) / 2.0;
                return;
            }

            uint dpiX = Win32Native.SafeGetMonitorDpiX(hMonitor);
            double scale = dpiX / 96.0;
            int physW = (int)Math.Round(Width * scale);
            int physH = (int)Math.Round(Height * scale);
            int margin = (int)Math.Round(12.0 * scale);
            var rc = mi.rcMonitor;

            int physX = SettingsService.Shared.Current.DockPosition switch
            {
                DockPosition.Left => Math.Max(rc.Left + margin, rc.Left + (int)Math.Round(rc.Width * 0.16) - physW / 2),
                DockPosition.Right => Math.Min(rc.Right - physW - margin, rc.Left + (int)Math.Round(rc.Width * 0.84) - physW / 2),
                _ => rc.Left + (rc.Width - physW) / 2
            };
            int physY = rc.Top;

            if (_hwnd != IntPtr.Zero)
            {
                // Exact physical-pixel positioning handles negative coordinates and mixed Per-Monitor DPI cleanly
                Win32Native.SetWindowPos(
                    _hwnd,
                    Win32Native.HWND_TOPMOST,
                    physX,
                    physY,
                    physW,
                    physH,
                    Win32Native.SWP_NOACTIVATE);
            }
            else
            {
                Left = physX / scale;
                Top = physY / scale;
            }
        }

        public void RepositionToDock()
        {
            PositionWindowOnMonitor(ResolveTargetMonitorHandle());
        }

        private void UpdateCursorFollowTimer()
        {
            bool shouldRun = SettingsService.Shared.Current.DisplayFollowMode == MultiDisplayMode.FollowCursor
                && Win32Native.GetActiveMonitorsPrimaryFirst().Count > 1;
            if (shouldRun)
            {
                if (!_cursorFollowTimer.IsEnabled) _cursorFollowTimer.Start();
            }
            else
            {
                if (_cursorFollowTimer.IsEnabled) _cursorFollowTimer.Stop();
                _pendingMonitorHandle = IntPtr.Zero;
            }
        }

        private void EvaluateCursorMonitorFollow()
        {
            if (_isMigratingMonitor ||
                _isExpanded ||
                _isDragOverNotch ||
                _allowKeyboardActivation ||
                _isCapturingScreen ||
                ScreenRecorderService.Shared.IsRecording ||
                KvmService.Shared.IsActiveSession ||
                (Win32Native.GetAsyncKeyState(Win32Native.VK_LBUTTON) & 0x8000) != 0)
            {
                _pendingMonitorHandle = IntPtr.Zero;
                return;
            }

            if (SettingsService.Shared.Current.DisplayFollowMode != MultiDisplayMode.FollowCursor)
            {
                _cursorFollowTimer.Stop();
                return;
            }

            if (!Win32Native.GetCursorPos(out var pt)) return;
            IntPtr targetMon = Win32Native.MonitorFromPoint(pt, Win32Native.MONITOR_DEFAULTTONEAREST);
            if (targetMon == IntPtr.Zero || targetMon == _currentMonitorHandle)
            {
                _pendingMonitorHandle = IntPtr.Zero;
                return;
            }

            var now = DateTimeOffset.UtcNow;
            if (_pendingMonitorHandle != targetMon)
            {
                _pendingMonitorHandle = targetMon;
                _pendingMonitorSinceUtc = now;
                return;
            }

            if ((now - _pendingMonitorSinceUtc).TotalMilliseconds < 250) return;

            _pendingMonitorHandle = IntPtr.Zero;
            MigrateToMonitorSmoothly(targetMon);
        }

        private async void MigrateToMonitorSmoothly(IntPtr targetMon)
        {
            if (_isMigratingMonitor) return;
            _isMigratingMonitor = true;
            try
            {
                _spring.AnimateTo("migrate.opacity", IslandShell.Opacity, 0.0, new SpringSpec(0.14, 1.0),
                    v => IslandShell.Opacity = Math.Clamp(v, 0.0, 1.0), posEpsilon: 0.02, velEpsilon: 0.1);
                await Task.Delay(85);
                PositionWindowOnMonitor(targetMon);
                // Re-apply once after WPF processes any Per-Monitor DPI change
                await Task.Delay(25);
                PositionWindowOnMonitor(targetMon);
                CheckFullscreenAutoHide();
                _spring.AnimateTo("migrate.opacity", 0.0, 1.0, SpringSpec.Bubble,
                    v => IslandShell.Opacity = Math.Clamp(v, 0.0, 1.0), posEpsilon: 0.005, velEpsilon: 0.02, forceStartValue: 0.0);
            }
            catch { IslandShell.Opacity = 1.0; }
            finally
            {
                _isMigratingMonitor = false;
            }
        }

        public void OpenQuickNoteEntry()
        {
            SelectTab(NotchTab.Clipboard);
            SetExpanded(true);
            ClipboardView.SwitchToNotesAndFocus();
        }

        public void ToggleExpandedFromUser() => SetExpanded(!_isExpanded);

        public void ApplyCollapsedAppearance()
        {
            if (_isExpanded) return;

            var primary = _currentLiveSlots.Primary;
            bool recActive = ScreenRecorderService.Shared.IsRecording || ScreenRecorderService.Shared.IsFinalizing;
            bool taskActive = ArchiveService.Shared.ShouldShowClosedBanner || ConverterService.Shared.Phase == ConverterPhase.Converting;
            bool timerUrgent = TimerService.Shared.IsCountdownCompleted || TimerService.Shared.IsCountdownCritical();
            bool aiAlertActive = _activeAiLowAlert != null;
            bool externalActive = primary != null && primary.Source != LiveActivitySource.Builtin;
            bool peek = SettingsService.Shared.Current.PeekModeEnabled
                && string.IsNullOrEmpty(_activeToastMessage)
                && !recActive
                && !taskActive
                && !timerUrgent
                && !aiAlertActive
                && !externalActive;
            PeekBar.Visibility = peek ? Visibility.Visible : Visibility.Collapsed;
            ClosedPillContent.Visibility = peek ? Visibility.Collapsed : Visibility.Visible;

            double pillH = GetCollapsedPillHeight();
            double targetW = peek ? PeekWidth : ComputeCollapsedPillWidth();
            bool showSideBubble = !peek && ShouldShowSideBubble();
            if (showSideBubble)
            {
                // Keep MainPill strictly centered while reserving 8px gap + 30px bubble inside 740px window (half = 370px)
                targetW = Math.Min(targetW, 600);
            }
            double targetH = peek ? PeekHeight : pillH;
            bool floating = !peek && IsFloatingClosedStyle;
            double topMargin = floating ? 6.0 : 0.0;
            IslandShell.Margin = new Thickness(0, topMargin, 0, 0);
            IslandShadowBackdrop.Margin = new Thickness(0, topMargin, 0, 0);
            IslandShell.BorderThickness = floating ? new Thickness(0.95) : new Thickness(0.8, 0, 0.8, 0.8);
            ApplySurfaceMaterialToShell();

            AnimateIslandSize(targetW, targetH, peek ? 4 : Math.Min(18, pillH / 2.0));
            UpdateDetachedMusicCapsules(peek, targetW, pillH, topMargin);
            UpdateSideBubblePosition(showSideBubble && RightMicroCapsule.Visibility != Visibility.Visible, targetW, pillH);
            UpdateClosedTimerLoop();
        }

        private double ComputeCollapsedPillWidth()
        {
            if (!string.IsNullOrEmpty(_activeToastMessage)) return Math.Max(320, GetCollapsedLyricsWidth());
            if (_activeImeBadge.HasValue) return CollapsedPillWidth;

            var primary = _currentLiveSlots.Primary;
            if (primary != null)
            {
                if (primary.Source != LiveActivitySource.Builtin)
                {
                    int actionBonus = Math.Min(2, primary.Actions.Count) * 52;
                    int progressBonus = (primary.Status == LiveActivityStatus.Running
                        && (primary.Progress.HasValue || string.Equals(primary.Icon, "download", StringComparison.OrdinalIgnoreCase)))
                        ? 96 : 0;
                    return Math.Clamp(280 + actionBonus + progressBonus, CollapsedPillWidth, 490);
                }

                switch (primary.BuiltinKind)
                {
                    case LiveActivityBuiltinKind.Recording:
                        return 268;
                    case LiveActivityBuiltinKind.Kvm:
                        return Math.Max(CollapsedPillWidth, 276);
                    case LiveActivityBuiltinKind.Archive:
                    case LiveActivityBuiltinKind.Converter:
                        return Math.Max(CollapsedPillWidth, 290);
                    case LiveActivityBuiltinKind.TimerCompleted:
                        return 304;
                    case LiveActivityBuiltinKind.AiLowQuota:
                        return 288;
                    case LiveActivityBuiltinKind.Music:
                        {
                            var s = SettingsService.Shared.Current;
                            var trk = MusicService.Shared.CurrentTrack;
                            bool threeCap = ShouldUseThreeCapsuleMusicMode(trk);
                            if (threeCap)
                            {
                                double centerW = Math.Clamp(GetCollapsedLyricsWidth() - 40, 220, 340);
                                bool timerCoexist = TimerService.Shared.HasActiveTimer && !TimerService.Shared.IsCountdownCompleted;
                                return timerCoexist ? Math.Min(390, centerW + 74) : centerW;
                            }
                            double lyricsW = GetCollapsedLyricsWidth();
                            double baseW = (s.EnableLyrics && s.ShowClosedLyrics) ? lyricsW : CollapsedPillWidth;
                            bool timerCoexist2 = TimerService.Shared.HasActiveTimer && !TimerService.Shared.IsCountdownCompleted;
                            return timerCoexist2 ? Math.Min(540, baseW + 86) : baseW;
                        }
                    case LiveActivityBuiltinKind.Timer:
                        return 236;
                }
            }

            var idleAiItems = AiQuotaService.Shared.GetIdleMiniRingSnapshots();
            if (idleAiItems.Count > 0)
            {
                return Math.Max(CollapsedPillWidth, idleAiItems.Count * 54 + 28);
            }
            if (HasAnyIdleMicroWidget())
            {
                var sIdle = SettingsService.Shared.Current;
                bool hasNet = string.Equals(sIdle.ClosedNotchLeftMicroWidget, "netSpeed", StringComparison.OrdinalIgnoreCase)
                           || string.Equals(sIdle.ClosedNotchRightMicroWidget, "netSpeed", StringComparison.OrdinalIgnoreCase);
                return hasNet ? 268 : 238;
            }
            return CollapsedPillWidth;
        }

        private void UpdateClosedTimerLoop()
        {
            bool shouldTick = !_isExpanded && TimerService.Shared.HasRunningTimer;
            if (shouldTick)
            {
                if (!_closedTimerTick.IsEnabled) _closedTimerTick.Start();
            }
            else
            {
                if (_closedTimerTick.IsEnabled) _closedTimerTick.Stop();
            }

            var p = _currentLiveSlots.Primary;
            bool shouldTickLiveElapsed = !_isExpanded
                && p != null
                && p.Source != LiveActivitySource.Builtin
                && p.Status == LiveActivityStatus.Running
                && p.StartedAt.HasValue;
            if (shouldTickLiveElapsed)
            {
                if (!_liveElapsedTick.IsEnabled) _liveElapsedTick.Start();
            }
            else
            {
                if (_liveElapsedTick.IsEnabled) _liveElapsedTick.Stop();
            }
        }

        private void AnimateWings(bool absorb)
        {
            foreach (var wing in new[] { LeftMusicCapsule, RightMicroCapsule })
            {
                var offset = wing == LeftMusicCapsule ? LeftMusicCapsuleTranslate : RightMicroCapsuleTranslate;
                double sign = wing == LeftMusicCapsule ? 1 : -1;
                var duration = TimeSpan.FromMilliseconds(absorb ? 95 : 320);
                IEasingFunction curve = absorb ? new QuadraticEase { EasingMode = EasingMode.EaseIn }
                    : new BackEase { Amplitude = 0.5, EasingMode = EasingMode.EaseOut };
                double x = (double)offset.GetAnimationBaseValue(TranslateTransform.XProperty);
                var move = new DoubleAnimation(absorb ? offset.X : x + sign * 62, absorb ? x + sign * 62 : x, duration)
                    { EasingFunction = curve, FillBehavior = FillBehavior.Stop };
                var fade = new DoubleAnimation(absorb ? wing.Opacity : 0, absorb ? 0 : 1, duration)
                    { FillBehavior = FillBehavior.Stop };
                offset.BeginAnimation(TranslateTransform.XProperty, move);
                wing.BeginAnimation(OpacityProperty, fade);
                var scale = new ScaleTransform();
                wing.RenderTransformOrigin = new Point(.5,.5);
                var transforms = new TransformGroup();
                transforms.Children.Add(scale);
                transforms.Children.Add(offset);
                wing.RenderTransform = transforms;
                var zoom = new DoubleAnimation(absorb ? 1 : .82, absorb ? .82 : 1, duration)
                    { EasingFunction = curve, FillBehavior = FillBehavior.Stop };
                scale.BeginAnimation(ScaleTransform.ScaleXProperty,zoom);
                scale.BeginAnimation(ScaleTransform.ScaleYProperty,zoom);
            }
        }

        public async void SetExpanded(bool expand)
        {
            if (_isExpanded == expand) return;
            if (expand) OperationFeedback.Consume();
            _isExpanded = expand;
            int generation = ++expansionGeneration;
            if (!expand && beforeDrag is { } original) { beforeDrag = null; SelectTab(original); }
            if (!expand)
            {
                _isExpandedLocked = false;
                UpdateExpandedLockButtonVisual();
                HomeView.ExitEditMode();
                Banner.Visibility = Visibility.Collapsed;
                undoFocus = false;
            }
            ApplySurfaceMaterialToShell();

            _isHoveringClosedActionButton = false;
            _hoverOpenTimer.Stop();
            _hoverCloseTimer.Stop();

            if (expand)
            {
                _closedTimerTick.Stop();
                _liveElapsedTick.Stop();
                SetSpectrum(false);
                StopLyricsMarquee();
                HideSideBubbleImmediate();
                if (LeftMusicCapsule.IsVisible && SystemParameters.ClientAreaAnimation && !_isDragOverNotch)
                {
                    AnimateWings(true);
                    await Task.Delay(85);
                    if (!_isExpanded || generation != expansionGeneration || !IsLoaded) return;
                }
                LeftMusicCapsule.Visibility = Visibility.Collapsed;
                RightMicroCapsule.Visibility = Visibility.Collapsed;
                IslandShell.Margin = new Thickness(0);
                IslandShadowBackdrop.Margin = new Thickness(0);
                IslandShell.BorderThickness = new Thickness(0.95, 0, 0.95, 0.95);

                ExpandedHost.Visibility = Visibility.Visible;
                ExpandedHost.IsHitTestVisible = true;
                UpdateIndicators();

                // Synchronized physical spring expansion with dynamic 3-size presets + concentric corner radius
                var metrics = SettingsService.Shared.Current.GetExpandedSizeMetrics();
                AnimateIslandSize(metrics.Width, metrics.Height, metrics.OuterBottomRadius, SpringSpec.Open);
                _spring.AnimateTo("expanded.opacity", ExpandedHost.Opacity, 1.0, SpringSpec.Content,
                    v => ExpandedHost.Opacity = Math.Clamp(v, 0.0, 1.0), posEpsilon: 0.004, velEpsilon: 0.02);
                _spring.AnimateTo("expanded.scale", ExpandedScale.ScaleX, 1.0, SpringSpec.Open,
                    v => { double s = Math.Clamp(v, 0.85, 1.04); ExpandedScale.ScaleX = s; ExpandedScale.ScaleY = s; },
                    posEpsilon: 0.002, velEpsilon: 0.01);
                _spring.AnimateTo("collapsed.opacity", CollapsedHost.Opacity, 0.0, SpringSpec.Content,
                    v => CollapsedHost.Opacity = Math.Clamp(v, 0.0, 1.0), posEpsilon: 0.008, velEpsilon: 0.04,
                    onSettled: () => { if (_isExpanded) CollapsedHost.Visibility = Visibility.Collapsed; });
                _spring.AnimateTo("collapsed.scale", CollapsedScale.ScaleX, 0.96, SpringSpec.Content,
                    v => { double s = Math.Clamp(v, 0.90, 1.04); CollapsedScale.ScaleX = s; CollapsedScale.ScaleY = s; },
                    posEpsilon: 0.003, velEpsilon: 0.02);
            }
            else
            {
                DisableKeyboardActivation();
                _isDragOverNotch = false;

                ExpandedHost.IsHitTestVisible = false;
                CollapsedHost.Visibility = Visibility.Visible;
                UpdateClosedBanner();
                ApplyCollapsedAppearance();
                if (LeftMusicCapsule.IsVisible && SystemParameters.ClientAreaAnimation) AnimateWings(false);

                _spring.AnimateTo("collapsed.opacity", CollapsedHost.Opacity, 1.0, SpringSpec.Content,
                    v => CollapsedHost.Opacity = Math.Clamp(v, 0.0, 1.0), posEpsilon: 0.004, velEpsilon: 0.02);
                _spring.AnimateTo("collapsed.scale", CollapsedScale.ScaleX, 1.0, SpringSpec.Close,
                    v => { double s = Math.Clamp(v, 0.90, 1.04); CollapsedScale.ScaleX = s; CollapsedScale.ScaleY = s; },
                    posEpsilon: 0.002, velEpsilon: 0.01);
                _spring.AnimateTo("expanded.opacity", ExpandedHost.Opacity, 0.0, SpringSpec.Content,
                    v => ExpandedHost.Opacity = Math.Clamp(v, 0.0, 1.0), posEpsilon: 0.008, velEpsilon: 0.04,
                    onSettled: () => { if (!_isExpanded) ExpandedHost.Visibility = Visibility.Collapsed; });
                _spring.AnimateTo("expanded.scale", ExpandedScale.ScaleX, 0.96, SpringSpec.Close,
                    v => { double s = Math.Clamp(v, 0.85, 1.04); ExpandedScale.ScaleX = s; ExpandedScale.ScaleY = s; },
                    posEpsilon: 0.003, velEpsilon: 0.02);
            }
            UpdateIslandShadow();
            UpdateAlbumAmbientGlow();
        }

        private void UpdateIslandShadow()
        {
            // Decoupled sibling shadow backdrop fades smoothly at 144Hz via SpringAnimator without attaching
            // any shader Effect to IslandShell's live visual tree.
            bool showShadow = SettingsService.Shared.Current.EnableWindowShadow && (_isExpanded || _isIslandHovered);
            _spring.AnimateTo("shadow", IslandShadowBackdrop.Opacity, showShadow ? 1.0 : 0.0, SpringSpec.Content, v =>
            {
                IslandShadowBackdrop.Opacity = Math.Clamp(v, 0.0, 1.0);
            }, posEpsilon: 0.006, velEpsilon: 0.03);
        }

        private void AnimateIslandSize(double targetWidth, double targetHeight, double bottomCornerRadius, SpringSpec? specOverride = null)
        {
            if (Math.Abs(targetWidth - _lastAnimTargetW) < 0.5 &&
                Math.Abs(targetHeight - _lastAnimTargetH) < 0.5 &&
                Math.Abs(bottomCornerRadius - _lastAnimTargetRadius) < 0.5)
            {
                return;
            }
            _lastAnimTargetW = targetWidth;
            _lastAnimTargetH = targetHeight;
            _lastAnimTargetRadius = bottomCornerRadius;

            // Ensure no legacy WPF Storyboard/Animation holds lock over these properties
            IslandShell.BeginAnimation(WidthProperty, null);
            IslandShell.BeginAnimation(HeightProperty, null);

            double curW = double.IsNaN(IslandShell.Width) || IslandShell.Width <= 0 ? CollapsedPillWidth : IslandShell.Width;
            double curH = double.IsNaN(IslandShell.Height) || IslandShell.Height <= 0 ? GetCollapsedPillHeight() : IslandShell.Height;
            double curR = IslandShell.CornerRadius.BottomLeft;

            SpringSpec spec = specOverride ?? ((_isExpanded || targetWidth > curW + 10) ? SpringSpec.Open : SpringSpec.Close);

            _spring.AnimateTo("island.w", curW, targetWidth, spec,
                v => IslandShell.Width = Math.Max(24.0, v), posEpsilon: 0.15, velEpsilon: 0.5);
            _spring.AnimateTo("island.h", curH, targetHeight, spec,
                v => IslandShell.Height = Math.Max(4.0, v), posEpsilon: 0.15, velEpsilon: 0.5);
            _spring.AnimateTo("island.r", curR, bottomCornerRadius, spec,
                v =>
                {
                    double r = Math.Max(0.0, v);
                    bool fullPill = !_isExpanded && IsFloatingClosedStyle && !SettingsService.Shared.Current.PeekModeEnabled;
                    IslandShell.CornerRadius = fullPill ? new CornerRadius(r) : new CornerRadius(0, 0, r, r);
                },
                posEpsilon: 0.12, velEpsilon: 0.4);
        }

        private void UpdateContentCornerClip()
        {
            double w = IslandContentHost.ActualWidth;
            double h = IslandContentHost.ActualHeight;
            if (w <= 0 || h <= 0)
            {
                w = double.IsNaN(IslandShell.Width) ? 0 : IslandShell.Width;
                h = double.IsNaN(IslandShell.Height) ? 0 : IslandShell.Height;
                if (w <= 0 || h <= 0) return;
            }
            double r = Math.Min(IslandShell.CornerRadius.BottomLeft, Math.Min(w / 2.0, h));
            bool fullPill = IslandShell.CornerRadius.TopLeft > 0.5;
            if (r <= 0.5)
            {
                _contentClipGeometry.Rect = new Rect(0, 0, w, h);
                _contentClipGeometry.RadiusX = 0;
                _contentClipGeometry.RadiusY = 0;
            }
            else if (fullPill)
            {
                _contentClipGeometry.Rect = new Rect(0, 0, w, h);
                _contentClipGeometry.RadiusX = r;
                _contentClipGeometry.RadiusY = r;
            }
            else
            {
                // Shift top edge up by r so top corners remain square while bottom corners clip cleanly to exact radius r
                _contentClipGeometry.Rect = new Rect(0, -r, w, h + r);
                _contentClipGeometry.RadiusX = r;
                _contentClipGeometry.RadiusY = r;
            }
            if (!ReferenceEquals(IslandContentHost.Clip, _contentClipGeometry))
            {
                IslandContentHost.Clip = _contentClipGeometry;
            }
        }

        private void EnableKeyboardActivationForCurrentSession()
        {
            if (_hwnd == IntPtr.Zero) return;
            _allowKeyboardActivation = true;
            long exStyle = Win32Native.GetWindowLongPtr(_hwnd, Win32Native.GWL_EXSTYLE);
            if ((exStyle & Win32Native.WS_EX_NOACTIVATE) != 0)
            {
                exStyle &= ~Win32Native.WS_EX_NOACTIVATE;
                Win32Native.SetWindowLongPtr(_hwnd, Win32Native.GWL_EXSTYLE, exStyle);
            }
            Win32Native.SetForegroundWindow(_hwnd);
            Activate();
        }

        private void DisableKeyboardActivation()
        {
            if (!_allowKeyboardActivation) return;
            undoFocus=false;
            _allowKeyboardActivation = false;
            if (_hwnd == IntPtr.Zero) return;
            long exStyle = Win32Native.GetWindowLongPtr(_hwnd, Win32Native.GWL_EXSTYLE);
            exStyle |= Win32Native.WS_EX_NOACTIVATE;
            Win32Native.SetWindowLongPtr(_hwnd, Win32Native.GWL_EXSTYLE, exStyle);
            Keyboard.ClearFocus();
        }

        private void CheckFullscreenAutoHide()
        {
            if (_isCapturingScreen) return;

            if (!SettingsService.Shared.Current.AutoHideInFullscreen)
            {
                if (_isHiddenForFullscreen)
                {
                    _isHiddenForFullscreen = false;
                    Visibility = Visibility.Visible;
                }
                return;
            }

            bool isFullscreen = _fullscreenMonitor.IsFullscreenAppActiveOnMonitor(_hwnd, _currentMonitorHandle);
            if (isFullscreen && !_isHiddenForFullscreen)
            {
                _isHiddenForFullscreen = true;
                SetExpanded(false);
                Visibility = Visibility.Hidden;
            }
            else if (!isFullscreen && _isHiddenForFullscreen)
            {
                _isHiddenForFullscreen = false;
                Visibility = Visibility.Visible;
                Topmost = false;
                Topmost = true;
            }
        }

        private void HandleDdcVolumeKey(int deltaPercent)
        {
            if (!AudioControlService.Shared.IsUsingDdcBridge) return;
            var (vol, muted) = AudioControlService.Shared.StepDdcMasterVolume(deltaPercent);
            ShowClosedToast(muted ? "显示器音量 0%（静音）" : $"显示器音量 {vol}%", 1.6);
        }

        private void HandleDdcMuteKey()
        {
            if (!AudioControlService.Shared.IsUsingDdcBridge) return;
            var (vol, muted) = AudioControlService.Shared.ToggleMasterMuteWithResult();
            ShowClosedToast(muted ? "🔇 显示器已静音" : $"🔊 显示器音量 {vol}%", 1.6);
        }

        private void ShowClosedToast(string message, double durationSeconds = 4.0)
        {
            if (_isExpanded && (Banner.Visibility!=Visibility.Visible || bannerAction==null)) ShowFeedback(message);
            _activeToastMessage = message;
            _toastTimer.Stop();
            _toastTimer.Interval = TimeSpan.FromSeconds(durationSeconds);
            _toastTimer.Start();
            UpdateClosedBanner();
            if (!_isExpanded) ApplyCollapsedAppearance();
        }

        private void FlashImeBadgeInNotch(InputTargetLanguage language)
        {
            if (_isHiddenForFullscreen) return;
            _activeImeBadge = language;
            _imeFlashTimer.Stop();
            _imeFlashTimer.Start();
            UpdateClosedBanner();
        }

        private void ShowAiLowQuotaAlert(AiLowQuotaAlert alert)
        {
            if (_isHiddenForFullscreen || !AiQuotaService.Shared.IsEnabled) return;
            if (_activeAiLowAlert != null)
            {
                if (_pendingAiAlerts.Count < 3) _pendingAiAlerts.Enqueue(alert);
                return;
            }
            _activeAiLowAlert = alert;
            _aiAlertTimer.Stop();
            _aiAlertTimer.Start();
            UpdateClosedBanner();
            if (!_isExpanded) ApplyCollapsedAppearance();
        }
    }
}
