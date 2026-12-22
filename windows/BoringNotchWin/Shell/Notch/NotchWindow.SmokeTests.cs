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
        internal async Task SmokeTestMediaDeckAsync()
        {
            SetExpanded(true);
            SelectTab(NotchTab.Calculator);
            CalculatorView.SwitchToTimerSubMode();
            UpdateLayout();
            SelectTab(NotchTab.MediaDeck);
            UpdateLayout();
            await MediaDeckView.RefreshAllAsync();
            UpdateLayout();
            if (!DisplayControlService.IsValidPhysicalMonitorHandle(IntPtr.Zero) ||
                DisplayControlService.IsValidPhysicalMonitorHandle(new IntPtr(-1)))
            {
                throw new InvalidOperationException("DisplayControlService physical monitor handle validation failed (0 must be valid, -1 invalid).");
            }
            if (MediaDeckView.InputButtonsCount < 3 || !MediaDeckView.AreAllInputButtonsEnabled)
            {
                throw new InvalidOperationException(
                    $"MediaDeck InputButtons smoke check failed: count={MediaDeckView.InputButtonsCount}, allEnabled={MediaDeckView.AreAllInputButtonsEnabled}");
            }
        }
    }
}
