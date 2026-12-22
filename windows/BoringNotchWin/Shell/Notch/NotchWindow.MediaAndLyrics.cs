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
        // MARK: - Phase 2: Album Ambient Glow (450ms smooth color transition + zero idle overhead)

        private bool _ambientGlowDirty;

        private void ApplyAmbientGlowBrushes()
        {
            byte r = (byte)Math.Clamp(Math.Round(_ambientR), 0, 255);
            byte g = (byte)Math.Clamp(Math.Round(_ambientG), 0, 255);
            byte b = (byte)Math.Clamp(Math.Round(_ambientB), 0, 255);
            double op = Math.Clamp(_ambientOpacity, 0.0, 1.0);

            AlbumAmbientGlowOverlay.Opacity = op;
            double washScale = _isExpanded ? 0.72 : 1.0;
            _ambientGlowTopStop.Color = Color.FromArgb(0, r, g, b);
            _ambientGlowMidStop.Color = Color.FromArgb((byte)Math.Round(34 * washScale), r, g, b);
            _ambientGlowBottomStop.Color = Color.FromArgb((byte)Math.Round(66 * washScale), r, g, b);

            // Blend default #16FFFFFF rim smoothly with album accent rim
            byte br = (byte)Math.Clamp(Math.Round(255 * (1 - op) + r * op), 0, 255);
            byte bg = (byte)Math.Clamp(Math.Round(255 * (1 - op) + g * op), 0, 255);
            byte bb = (byte)Math.Clamp(Math.Round(255 * (1 - op) + b * op), 0, 255);
            byte ba = (byte)Math.Clamp(Math.Round(22 + 98 * op), 22, 130);
            _ambientBorderBrush.Color = Color.FromArgb(ba, br, bg, bb);
            if (op > 0.05)
            {
                IslandShell.BorderBrush = _ambientBorderBrush;
                LeftMusicCapsule.BorderBrush = _ambientBorderBrush;
                RightMicroCapsule.BorderBrush = _ambientBorderBrush;
            }
            else
            {
                bool liquid = string.Equals(SettingsService.Shared.Current.NotchSurfaceMaterial, "liquid", StringComparison.OrdinalIgnoreCase);
                var border = CreateFresnelBorderBrush(liquid);
                IslandShell.BorderBrush = border;
                LeftMusicCapsule.BorderBrush = border;
                RightMicroCapsule.BorderBrush = border;
            }
        }

        private void UpdateAlbumAmbientGlow()
        {
            var s = SettingsService.Shared.Current;
            var track = MusicService.Shared.CurrentTrack;
            bool shouldShow = s.EnableAlbumAmbientGlow
                && track.HasTrack
                && track.IsPlaying
                && (_isExpanded || _currentLiveSlots.Primary?.BuiltinKind == LiveActivityBuiltinKind.Music);

            var targetColor = track.AccentColor;
            double targetOpacity = shouldShow ? 1.0 : 0.0;

            _spring.AnimateTo("glow.r", _ambientR, targetColor.R, AmbientGlowSpec,
                v => { _ambientR = v; _ambientGlowDirty = true; }, posEpsilon: 0.4, velEpsilon: 1.5);
            _spring.AnimateTo("glow.g", _ambientG, targetColor.G, AmbientGlowSpec,
                v => { _ambientG = v; _ambientGlowDirty = true; }, posEpsilon: 0.4, velEpsilon: 1.5);
            _spring.AnimateTo("glow.b", _ambientB, targetColor.B, AmbientGlowSpec,
                v => { _ambientB = v; _ambientGlowDirty = true; }, posEpsilon: 0.4, velEpsilon: 1.5);
            _spring.AnimateTo("glow.opacity", _ambientOpacity, targetOpacity, AmbientGlowSpec,
                v => { _ambientOpacity = v; _ambientGlowDirty = true; }, posEpsilon: 0.004, velEpsilon: 0.02);
        }

        // MARK: - Phase 2: Smooth Fade-Edge Marquee for Overflowing Closed Lyrics

        private void StopLyricsMarquee(bool clearKey = true)
        {
            if (_marqueeRenderingAttached)
            {
                _marqueeRenderingAttached = false;
                CompositionTarget.Rendering -= OnLyricsMarqueeRendering;
            }
            _marqueeClock.Stop();
            ClosedLyricsMarqueeTranslate.X = 0;
            if (clearKey) _marqueeActiveKey = "";
        }

        private void OnLyricsMarqueeRendering(object? sender, EventArgs e)
        {
            if (_isExpanded || ClosedLyricsMarqueeHost.Visibility != Visibility.Visible)
            {
                StopLyricsMarquee(clearKey: false);
                return;
            }

            double elapsed = _marqueeClock.Elapsed.TotalSeconds;
            if (elapsed <= MarqueeHoldSec)
            {
                ClosedLyricsMarqueeTranslate.X = _marqueeStartPad;
                return;
            }

            double t = (elapsed - MarqueeHoldSec) / Math.Max(0.1, _marqueeDurationSec);
            if (t >= 1.0)
            {
                ClosedLyricsMarqueeTranslate.X = _marqueeStartPad - _marqueeOverflow;
                // Reached end of line: rest calmly and detach Rendering for 0% idle overhead
                _marqueeRenderingAttached = false;
                CompositionTarget.Rendering -= OnLyricsMarqueeRendering;
                _marqueeClock.Stop();
                return;
            }

            ClosedLyricsMarqueeTranslate.X = _marqueeStartPad - (_marqueeOverflow * t);
        }

        private double MeasureBannerTextWidth(string text)
        {
            if (string.IsNullOrEmpty(text)) return 0;
            try
            {
                var dpi = VisualTreeHelper.GetDpi(this);
                var typeface = new Typeface(
                    ClosedBannerText.FontFamily,
                    ClosedBannerText.FontStyle,
                    ClosedBannerText.FontWeight,
                    ClosedBannerText.FontStretch);
                var ft = new FormattedText(
                    text,
                    CultureInfo.CurrentUICulture,
                    FlowDirection.LeftToRight,
                    typeface,
                    ClosedBannerText.FontSize,
                    Brushes.White,
                    dpi.PixelsPerDip);
                return Math.Ceiling(ft.WidthIncludingTrailingWhitespace);
            }
            catch
            {
                return text.Length * 11.0;
            }
        }

        private bool UpdateClosedLyricsDisplay(string text, bool enableMarquee, double lineDurationSec, bool timerCoexist)
        {
            if (!enableMarquee || string.IsNullOrWhiteSpace(text))
            {
                StopLyricsMarquee();
                ClosedLyricsMarqueeHost.Visibility = Visibility.Collapsed;
                ClosedBannerText.Visibility = Visibility.Visible;
                ClosedBannerText.Text = text;
                return false;
            }

            double pillWidth = ComputeCollapsedPillWidth();
            if (ShouldShowSideBubble()) pillWidth = Math.Min(pillWidth, 600);
            double rightAllowance = timerCoexist ? 94.0 : 24.0;
            double containerWidth = Math.Max(100.0, pillWidth - 22.0 - 27.0 - rightAllowance);
            double textWidth = MeasureBannerTextWidth(text);

            if (textWidth <= containerWidth - 6.0)
            {
                StopLyricsMarquee();
                ClosedLyricsMarqueeHost.Visibility = Visibility.Collapsed;
                ClosedBannerText.Visibility = Visibility.Visible;
                ClosedBannerText.Text = text;
                return false;
            }

            ClosedBannerText.Visibility = Visibility.Collapsed;
            ClosedLyricsMarqueeHost.Visibility = Visibility.Visible;
            ClosedLyricsMarqueeText.Text = text;

            const double pad = 12.0;
            double overflow = Math.Max(2.0, textWidth - Math.Max(20.0, containerWidth - pad * 2.0));
            string key = $"{text}|{(int)Math.Round(containerWidth)}";
            if (string.Equals(_marqueeActiveKey, key, StringComparison.Ordinal))
            {
                return true;
            }

            _marqueeActiveKey = key;
            _marqueeStartPad = pad;
            _marqueeOverflow = overflow;
            double available = Math.Max(1.2, lineDurationSec - 1.1);
            double speed = Math.Clamp(overflow / available, 28.0, 55.0);
            _marqueeDurationSec = Math.Max(0.9, overflow / speed);

            ClosedLyricsMarqueeTranslate.X = pad;
            _marqueeClock.Restart();
            if (!_marqueeRenderingAttached)
            {
                _marqueeRenderingAttached = true;
                CompositionTarget.Rendering += OnLyricsMarqueeRendering;
            }
            return true;
        }
    }
}
