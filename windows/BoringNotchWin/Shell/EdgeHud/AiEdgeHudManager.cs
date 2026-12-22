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
    public static class AiEdgeHudManager
    {
        private static AiEdgeHudWindow? _window;
        private static bool _started;

        public static void Start()
        {
            if (_started) return;
            _started = true;
            SettingsService.Shared.SettingsChanged += OnSettingsChanged;
            SyncLifecycle();
        }

        public static void Shutdown()
        {
            SettingsService.Shared.SettingsChanged -= OnSettingsChanged;
            _started = false;
            Application.Current?.Dispatcher.Invoke(() =>
            {
                if (_window != null)
                {
                    try { _window.Close(); } catch { }
                    _window = null;
                }
            });
        }

        private static void OnSettingsChanged()
        {
            Application.Current?.Dispatcher.BeginInvoke(SyncLifecycle);
        }

        private static bool locked,sleeping;
        public static void Pause(bool value,bool session)
        {
            Application.Current?.Dispatcher.BeginInvoke(()=>{
                if(session)locked=value;else sleeping=value;
                if(!_started || _window==null)return;
                _window.SetPaused(locked||sleeping);
            });
        }
        public static void SyncLifecycle()
        {
            var s = SettingsService.Shared.Current;
            bool shouldShow = !App.IsSmokeTestMode && s.AiQuotaEnabled && s.AiEdgeHudEnabled;
            if (!shouldShow)
            {
                if (_window != null)
                {
                    try { _window.Close(); } catch { }
                    _window = null;
                }
                return;
            }

            if (_window == null)
            {
                _window = new AiEdgeHudWindow();
                _window.Show();
                _window.SetPaused(locked||sleeping);
            }
            else
            {
                _window.RefreshFromSettings();
            }
        }
    }
}
