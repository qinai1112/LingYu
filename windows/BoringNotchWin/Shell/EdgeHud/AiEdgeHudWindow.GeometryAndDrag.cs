using System.Windows.Media.Animation;
using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class AiEdgeHudWindow
    {
        private void OnExternalActivitiesUpdated()
        {
            if(!IsVisible)return;
            var s = SettingsService.Shared.Current;
            if (!s.AiEdgeHudShowAgents) return;

            var list = LiveActivityHub.Shared.GetExternalActivitiesSnapshot()
                .Where(a => !string.Equals(a.Id, "local.downloads", StringComparison.OrdinalIgnoreCase))
                .ToList();
            var urgent = list.OrderByDescending(x=>x.Status==LiveActivityStatus.Waiting)
                .FirstOrDefault(x=>x.Source==LiveActivitySource.AiAgent && (x.Status is LiveActivityStatus.Waiting or LiveActivityStatus.Success or LiveActivityStatus.Error) && !alerted.Contains(AgentInbox.Key(x)));
            if (urgent != null)
            {
                string sig=AgentInbox.Key(urgent);
                if (_selectedKey == null && alerted.Add(sig))
                {
                    alertOrder.Enqueue(sig);
                    if(alertOrder.Count>256)alerted.Remove(alertOrder.Dequeue());
                    _showAgentsDrawer = true;
                    _hoveredKey = null;
                    _agentAutoHideTimer.Stop();
                    if (urgent.Status != LiveActivityStatus.Waiting)
                    {
                        _agentAutoHideTimer.Start();
                    }
                }
            }
            RenderAll();
        }

        private void RepositionWindow(int itemCount = -1, bool hasAgents = false)
        {
            double sc = SettingsService.Shared.Current.GetAiEdgeHudScaleFactor();
            if (itemCount < 0)
            {
                itemCount = Math.Max(1, Math.Min(12, AiQuotaService.Shared.GetVisibleSnapshots().Count));
                hasAgents = SettingsService.Shared.Current.AiEdgeHudShowAgents
                    && LiveActivityHub.Shared.GetExternalActivitiesSnapshot()
                        .Any(a => !string.Equals(a.Id, "local.downloads", StringComparison.OrdinalIgnoreCase));
            }
            int count = Math.Max(1, itemCount);
            double railH = (count * 38.0 + (hasAgents ? 42.0 : 0.0) + 64.0) * sc;
            double baseH = Math.Clamp(railH, 136.0 * sc, 560.0 * sc);

            double w;
            double h;
            if (_selectedKey != null || _showAgentsDrawer)
            {
                w = Math.Round(384 * sc);
                h = Math.Max(baseH, Math.Round(306 * sc));
            }
            else if (_hoveredKey != null)
            {
                w = Math.Round(368 * sc);
                h = Math.Max(baseH, Math.Round(136 * sc));
            }
            else if (IsExpandedRail)
            {
                w = Math.Round(70 * sc);
                h = baseH;
            }
            else
            {
                w = Math.Round(18 * sc);
                h = Math.Max(Math.Round(92 * sc), Math.Round((count * 22.0 + (hasAgents ? 20.0 : 0.0) + 26.0) * sc));
            }

            var wa = SystemParameters.WorkArea;
            if (IsBottomDock)
            {
                bool detail = _selectedKey != null || _showAgentsDrawer;
                bool hover = _hoveredKey != null;
                double rail = (count * 42 + (hasAgents ? 54 : 0) + 106) * sc;
                w = IsExpandedRail ? Math.Max(rail, 326 * sc) : Math.Max(96, (count * 22 + 46) * sc);
                h = IsExpandedRail ? (detail ? 402 : hover ? 146 : 94) * sc : 18 * sc;
                Width = Math.Min(w,wa.Width);
                Height = Math.Min(h,wa.Height);
                Left = wa.Left + (wa.Width - Width)/2;
                Top = wa.Bottom - Height;
                return;
            }
            Width = w;
            Height = h;

            double ratio = Math.Clamp(SettingsService.Shared.Current.AiEdgeHudVerticalRatio, 0.14, 0.86);
            Left = IsLeftDock ? wa.Left : (wa.Right - w);
            double rawTop = wa.Top + wa.Height * ratio - h / 2.0;
            Top = Math.Clamp(rawTop, wa.Top + 16, Math.Max(wa.Top + 16, wa.Bottom - h - 16));
        }

        private void OnRootMouseEnter(object sender, MouseEventArgs e)
        {
            _hoverCollapseTimer.Stop();
            if (!_isRailHovered)
            {
                _isRailHovered = true;
                RenderAll();
            }
        }

        private void OnRailAreaMouseEnter(object sender, MouseEventArgs e)
        {
            _hoverCollapseTimer.Stop();
            if (!_isRailHovered)
            {
                _isRailHovered = true;
                RenderAll();
            }
        }

        private void OnRootMouseLeave(object sender, MouseEventArgs e)
        {
            if (_selectedKey == null && !_showAgentsDrawer && !_isDragging)
            {
                _hoverCollapseTimer.Stop();
                _hoverCollapseTimer.Start();
            }
        }

        private void OnAgentsDrawerClick(object sender, RoutedEventArgs e)
        {
            _hoverCollapseTimer.Stop();
            _agentAutoHideTimer.Stop();
            _selectedKey = null;
            _hoveredKey = null;
            _showAgentsDrawer = !_showAgentsDrawer;
            RenderAll();
        }

        private void OnOpenStatisticsClick(object sender, RoutedEventArgs e)
        {
            DismissOverlays();
            AiUsageStatisticsWindow.ShowOrActivate();
        }

        private void OnDragHandleMouseDown(object sender, MouseButtonEventArgs e)
        {
            _isDragging = true;
            _selectedKey = null;
            _hoveredKey = null;
            _showAgentsDrawer = false;

            // Preserve grab offset relative to HUD center so dragging starts smoothly from where the cursor holds it
            var screenPt = PointToScreen(e.GetPosition(this));
            var source = PresentationSource.FromVisual(this);
            double dpiY = source?.CompositionTarget?.TransformToDevice.M22 ?? 1.0;
            double dipY = screenPt.Y / dpiY;
            _dragGrabOffsetY = dipY - (Top + Height / 2.0);

            DragHandle.CaptureMouse();
            e.Handled = true;
        }

        private void OnDragHandleMouseMove(object sender, MouseEventArgs e)
        {
            if (!_isDragging) return;
            var screenPt = PointToScreen(e.GetPosition(this));
            var source = PresentationSource.FromVisual(this);
            double dpiX = source?.CompositionTarget?.TransformToDevice.M11 ?? 1.0;
            double dpiY = source?.CompositionTarget?.TransformToDevice.M22 ?? 1.0;
            double dipX = screenPt.X / dpiX;
            double dipY = screenPt.Y / dpiY;

            var wa = SystemParameters.WorkArea;
            string newSide = dipY > wa.Bottom - 64 ? "bottom" : dipX < (wa.Left + wa.Width / 2.0) ? "left" : "right";
            double desiredCenterY = dipY - _dragGrabOffsetY;
            double ratio = Math.Clamp((desiredCenterY - wa.Top) / Math.Max(1, wa.Height), 0.14, 0.86);

            var cur = SettingsService.Shared.Current;
            cur.AiEdgeHudSide = newSide;
            cur.AiEdgeHudVerticalRatio = ratio;
            RenderAll();
        }

        private void OnDragHandleMouseUp(object sender, MouseButtonEventArgs e)
        {
            if (!_isDragging) return;
            _isDragging = false;
            DragHandle.ReleaseMouseCapture();
            SettingsService.Shared.Save();
            RenderAll();
        }

        private void DismissOverlays()
        {
            _agentAutoHideTimer.Stop();
            _selectedKey = null;
            _hoveredKey = null;
            _showAgentsDrawer = false;
            if (!IsMouseOver) _isRailHovered = false;
            RenderAll();
        }

        private static Color GetHealthColor(AiQuotaSnapshotItem item)
        {
            if (!item.Available) return Color.FromArgb(80, 255, 255, 255);
            double used = 100.0 - item.LowestRemainingPercent;
            if (used >= 90) return Color.FromRgb(239, 68, 68);
            if (used >= 70) return Color.FromRgb(245, 158, 11);
            return AiQuotaService.GetBrandColor(item.ProviderId);
        }

        private static Color GetGlowSegmentColor(AiQuotaSnapshotItem item)
        {
            if (!item.Available) return Color.FromArgb(70, 255, 255, 255);
            double used = 100.0 - item.LowestRemainingPercent;
            if (used >= 90) return Color.FromRgb(239, 68, 68);
            if (used >= 70) return Color.FromRgb(245, 158, 11);
            return Color.FromRgb(46, 204, 113);
        }

        private static (string RateText, string EtaText, bool Risky) ComputeBurnRate(AiQuotaWindowInfo win)
        {
            double used = win.UsedPercent;
            if (!win.ResetEpoch.HasValue || win.ResetEpoch.Value <= 0)
                return ("速率待采样", "无重置时间", false);

            double remainingSec = Math.Max(0, win.ResetEpoch.Value - DateTimeOffset.UtcNow.ToUnixTimeSeconds());
            if (remainingSec <= 30)
                return ("即将重置", "准备回满", false);

            string lower = (win.Label ?? "").ToLowerInvariant();
            bool isWeekly = lower.Contains("周") || lower.Contains("7") || lower.Contains("week") || remainingSec > 6 * 3600;
            double totalWin = isWeekly ? 7 * 24 * 3600.0 : 5 * 3600.0;
            double elapsed = Math.Max(300.0, totalWin - remainingSec);
            string unit = isWeekly ? "天" : "h";

            if (used < 0.8)
                return ($"0% / {unit}", "几乎未消耗", false);

            double rate = used / (elapsed / (isWeekly ? 86400.0 : 3600.0));
            string rateText = $"{rate:0.0}% / {unit}";

            if (win.RemainingPercent <= 0.5)
                return (rateText, "已触顶 · 等重置", true);

            double etaSec = win.RemainingPercent * (elapsed / used);
            if (etaSec < remainingSec)
            {
                int mins = Math.Max(1, (int)(etaSec / 60.0));
                string eta = mins < 60
                    ? $"约 {mins}m 耗尽"
                    : (mins < 48 * 60 ? $"约 {mins / 60}h {mins % 60}m 耗尽" : $"约 {mins / (24 * 60)}天 耗尽");
                return (rateText, eta, true);
            }
            return (rateText, "节奏安全 · 有余量", false);
        }
    }
}
