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

            var app = new App();
            app.InitializeComponent();
            app.Run();
        }
    }
}
