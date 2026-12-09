using System;
using System.Linq;
using BoringNotchWin.Services;

namespace BoringNotchWin
{
    public static class Program
    {
        [STAThread]
        public static void Main(string[] args)
        {
            if (args != null && args.Any(a => string.Equals(a, "--kvm-service", StringComparison.OrdinalIgnoreCase)))
            {
                KvmLockScreenHost.RunAsWindowsService();
                return;
            }

            if (args != null && args.Any(a => string.Equals(a, "--kvm-agent", StringComparison.OrdinalIgnoreCase)))
            {
                KvmLockScreenHost.RunAsSessionAgent();
                return;
            }

            if (args != null && args.Any(a => string.Equals(a, "--smoke-test", StringComparison.OrdinalIgnoreCase)))
            {
                App.IsSmokeTestMode = true;
            }

            var app = new App();
            app.InitializeComponent();
            app.Run();
            if (App.IsSmokeTestMode && App.SmokeTestExitCode != 0)
            {
                Environment.Exit(App.SmokeTestExitCode);
            }
        }
    }
}
