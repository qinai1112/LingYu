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
        // MARK: - Hover & Spring-Loaded Drag-and-Drop (ONLY Shelf / Convert / Transfer, 1:1 macOS)

        private bool HasClosedInteractiveButtons()
        {
            return ClosedStopRecBtn.Visibility == Visibility.Visible
                || ClosedKvmBtn.Visibility == Visibility.Visible
                || ClosedTimerCoexistChip.Visibility == Visibility.Visible
                || ClosedTimerExtendBtn.Visibility == Visibility.Visible
                || ClosedTimerDismissBtn.Visibility == Visibility.Visible
                || ClosedExternalActionsHost.Visibility == Visibility.Visible;
        }

        private void SuppressHoverOpenAfterActionClick()
        {
            _hoverOpenTimer.Stop();
            _suppressHoverOpenUntilUtc = DateTimeOffset.UtcNow.AddMilliseconds(600);
        }

        private void ScheduleHoverOpenIfEligible()
        {
            _hoverOpenTimer.Stop();
            if (_isExpanded || !_isIslandHovered || _isHoveringClosedActionButton) return;
            if (DateTimeOffset.UtcNow < _suppressHoverOpenUntilUtc) return;
            if (!SettingsService.Shared.Current.HoverToOpen) return;

            hoverAnchor=Mouse.GetPosition(IslandShell);
            // Plan A: relax hover-open delay to >= 480ms when closed pill has interactive buttons
            double delayMs = HasClosedInteractiveButtons()
                ? Math.Max(_configuredHoverOpenDelayMs, 480.0)
                : _configuredHoverOpenDelayMs;
            if (delayMs <= 0)
            {
                SetExpanded(true);
            }
            else
            {
                _hoverOpenTimer.Interval = TimeSpan.FromMilliseconds(delayMs);
                _hoverOpenTimer.Start();
            }
        }

        private void OnClosedActionAreaMouseEnter(object sender, MouseEventArgs e)
        {
            _isHoveringClosedActionButton = true;
            _hoverOpenTimer.Stop();
        }

        private void OnClosedActionAreaMouseLeave(object sender, MouseEventArgs e)
        {
            _isHoveringClosedActionButton = false;
            ScheduleHoverOpenIfEligible();
        }

        private void OnIslandMouseEnter(object sender, MouseEventArgs e)
        {
            if(!_isExpanded && !SettingsService.Shared.Current.RememberLastTab && _currentTab!=(NotchTab)IslandPreferences.Default)SelectTab((NotchTab)IslandPreferences.Default);
            _isIslandHovered = true;
            UpdateIslandShadow();
            _hoverCloseTimer.Stop();
            ScheduleHoverOpenIfEligible();
        }

        private void OnIslandMouseLeave(object sender, MouseEventArgs e)
        {
            if(undoFocus && Keyboard.FocusedElement is not TextBox) DisableKeyboardActivation();
            _isIslandHovered = false;
            _isHoveringClosedActionButton = false;
            UpdateIslandShadow();
            _hoverOpenTimer.Stop();
            if (_isExpanded && !ShouldKeepOpen())
            {
                _hoverCloseTimer.Start();
            }
        }

        private void OnIslandMouseLeftButtonUp(object sender, MouseButtonEventArgs e)
        {
            if (!_isExpanded)
            {
                if (_currentLiveSlots.Primary != null)
                {
                    OpenActivityDetail(_currentLiveSlots.Primary);
                    return;
                }
                if (AiQuotaService.Shared.GetIdleMiniRingSnapshots().Count > 0)
                {
                    AiQuotaService.Shared.ActiveDeckSubMode = MediaDeckSubMode.AiQuota;
                    SelectTab(NotchTab.MediaDeck);
                }
                SetExpanded(true);
            }
        }

        private void OnIslandDragEnter(object sender, DragEventArgs e)
        {
            if (e.Data.GetDataPresent(DataFormats.FileDrop) || e.Data.GetDataPresent(DataFormats.UnicodeText))
            {
                _isDragOverNotch = true;
                _hoverCloseTimer.Stop();
                if (!_isExpanded)
                {
                    SetExpanded(true);
                    if (!IsDropTargetTab(_currentTab))
                    {
                        beforeDrag = _currentTab;
                        SelectTab(recentDrop is { } last && Environment.TickCount64 - last.Time < 90000 ? last.Tab : NotchTab.Shelf);
                    }
                }
                e.Effects = DragDropEffects.Copy;
            }
            else
            {
                e.Effects = DragDropEffects.None;
            }
        }

        private void OnIslandDragOver(object sender, DragEventArgs e)
        {
            if (e.Data.GetDataPresent(DataFormats.FileDrop) || e.Data.GetDataPresent(DataFormats.UnicodeText))
            {
                _isDragOverNotch = true;
                _hoverCloseTimer.Stop();
                if (!_isExpanded)
                {
                    SetExpanded(true);
                    if (!IsDropTargetTab(_currentTab))
                    {
                        beforeDrag = _currentTab;
                        SelectTab(recentDrop is { } last && Environment.TickCount64 - last.Time < 90000 ? last.Tab : NotchTab.Shelf);
                    }
                }
                e.Effects = DragDropEffects.Copy;
            }
            else
            {
                e.Effects = DragDropEffects.None;
            }
        }

        private void OnIslandDragLeave(object sender, DragEventArgs e)
        {
            // Do not instantly drop _isDragOverNotch when moving across child element boundaries inside the island
            Dispatcher.BeginInvoke(async () =>
            {
                await Task.Delay(220);
                if (!IsCursorInsideIsland())
                {
                    _isDragOverNotch = false;
                    if (beforeDrag is { } previous) { beforeDrag = null; SelectTab(previous); }
                    if (_isExpanded && !ShouldKeepOpen())
                    {
                        _hoverCloseTimer.Start();
                    }
                }
            });
        }

        private async void OnIslandDrop(object sender, DragEventArgs e)
        {
            _isDragOverNotch = false;
            beforeDrag = null;
            if (e.Handled) return;

            if (e.Data.GetDataPresent(DataFormats.FileDrop) &&
                e.Data.GetData(DataFormats.FileDrop) is string[] files && files.Length > 0)
            {
                e.Handled = true;
                await RouteFallbackDroppedFilesAsync(files);
            }
            else if (e.Data.GetDataPresent(DataFormats.UnicodeText) &&
                     e.Data.GetData(DataFormats.UnicodeText) is string text && !string.IsNullOrWhiteSpace(text))
            {
                e.Handled = true;
                if (!_isExpanded) SetExpanded(true);
                if (_currentTab == NotchTab.Transfer)
                {
                    await TransferView.HandleDroppedTextFromExternalAsync(text);
                }
            }
        }

        private async Task RouteFallbackDroppedFilesAsync(string[] files)
        {
            if (files.Length == 0) return;
            if (!_isExpanded) SetExpanded(true);

            if (_currentTab == NotchTab.Convert)
            {
                ConvertView.HandleExternalDroppedFiles(files);
            }
            else if (_currentTab == NotchTab.Transfer)
            {
                await TransferView.HandleDroppedFilesFromExternalAsync(files);
            }
            else
            {
                if (_currentTab != NotchTab.Shelf) SelectTab(NotchTab.Shelf);
                ShelfService.Shared.AddPaths(files);
            }
        }

        private void OnTabDragEnter(object sender, DragEventArgs e)
        {
            if (!e.Data.GetDataPresent(DataFormats.FileDrop) && !e.Data.GetDataPresent(DataFormats.UnicodeText))
                return;

            if (sender is not Button btn || btn.Tag is not string tag ||
                !Enum.TryParse<NotchTab>(tag, out var targetTab) || !IsDropTargetTab(targetTab))
            {
                e.Effects = DragDropEffects.None;
                return;
            }

            _isDragOverNotch = true;
            _hoverCloseTimer.Stop();
            if (!_isExpanded) SetExpanded(true);

            if (_currentTab != targetTab)
            {
                SelectTab(targetTab);
            }

            var accent = ResolveAccentColor();
            btn.BorderBrush = new SolidColorBrush(Color.FromArgb(165, accent.R, accent.G, accent.B));
            btn.BorderThickness = new Thickness(1);
            e.Effects = DragDropEffects.Copy;
            e.Handled = true;
        }

        private void OnTabDragOver(object sender, DragEventArgs e)
        {
            if (sender is Button btn && btn.Tag is string tag &&
                Enum.TryParse<NotchTab>(tag, out var targetTab) && IsDropTargetTab(targetTab) &&
                (e.Data.GetDataPresent(DataFormats.FileDrop) || e.Data.GetDataPresent(DataFormats.UnicodeText)))
            {
                _isDragOverNotch = true;
                _hoverCloseTimer.Stop();
                if (!_isExpanded) SetExpanded(true);
                if (_currentTab != targetTab)
                {
                    SelectTab(targetTab);
                }
                e.Effects = DragDropEffects.Copy;
                e.Handled = true;
            }
            else
            {
                e.Effects = DragDropEffects.None;
            }
        }

        private void OnTabDragLeave(object sender, DragEventArgs e)
        {
            if (sender is Button btn)
            {
                btn.BorderBrush = Brushes.Transparent;
                btn.BorderThickness = new Thickness(0);
            }
        }

        private async void OnTabDrop(object sender, DragEventArgs e)
        {
            _isDragOverNotch = false;
            if (sender is not Button btn || btn.Tag is not string tag ||
                !Enum.TryParse<NotchTab>(tag, out var targetTab) || !IsDropTargetTab(targetTab))
            {
                return;
            }

            btn.BorderBrush = Brushes.Transparent;
            btn.BorderThickness = new Thickness(0);
            SelectTab(targetTab);

            if (e.Data.GetDataPresent(DataFormats.FileDrop) &&
                e.Data.GetData(DataFormats.FileDrop) is string[] files && files.Length > 0)
            {
                if (targetTab == NotchTab.Transfer)
                {
                    await TransferView.HandleDroppedFilesFromExternalAsync(files);
                    e.Handled = true;
                }
                else if (targetTab == NotchTab.Convert)
                {
                    ConvertView.HandleExternalDroppedFiles(files);
                    e.Handled = true;
                }
                else if (targetTab == NotchTab.Shelf)
                {
                    ShelfService.Shared.AddPaths(files);
                    e.Handled = true;
                }
            }
        }

        private void OnTabClick(object sender, RoutedEventArgs e)
        {
            if (sender is Button btn && btn.Tag is string tag && Enum.TryParse<NotchTab>(tag, out var tab))
            {
                SelectTab(tab);
            }
        }

        private void OnMediaDeckToggleClick(object sender, RoutedEventArgs e)
        {
            SelectTab(_currentTab == NotchTab.MediaDeck ? _lastNonDeckTab : NotchTab.MediaDeck);
        }

        private void OnCenterWindowClick(object sender, RoutedEventArgs e)
        {
            StartWindowCenterPicker();
        }

        private void OnKvmHeaderClick(object sender, RoutedEventArgs e)
        {
            if (string.Equals(KvmHeaderBtn.Tag as string, "release", StringComparison.Ordinal))
            {
                KvmService.Shared.ReleaseControlOnly();
            }
            else
            {
                KvmService.Shared.StartPrimaryControl();
            }
        }

        private void OnClosedKvmBtnClick(object sender, RoutedEventArgs e)
        {
            e.Handled = true;
            SuppressHoverOpenAfterActionClick();
            KvmService.Shared.ReleaseControlOnly();
        }

        private void OnClosedTimerCoexistClick(object sender, MouseButtonEventArgs e)
        {
            e.Handled = true;
            SuppressHoverOpenAfterActionClick();
            SelectTab(NotchTab.Calculator);
            CalculatorView.SwitchToTimerSubMode();
            SetExpanded(true);
        }

        private void OnClosedTimerExtendClick(object sender, RoutedEventArgs e)
        {
            e.Handled = true;
            SuppressHoverOpenAfterActionClick();
            TimerService.Shared.ExtendCountdown(60);
        }

        private void OnClosedTimerDismissClick(object sender, RoutedEventArgs e)
        {
            e.Handled = true;
            SuppressHoverOpenAfterActionClick();
            TimerService.Shared.DismissCompletedCountdown();
        }

        private void OnCollapseClick(object sender, RoutedEventArgs e) => SetExpanded(false);

        private void OnSettingsClick(object sender, RoutedEventArgs e) => OpenSettingsRequested?.Invoke(null);
    }
}
