using BoringNotchWin.Models;
using BoringNotchWin.Services;

namespace BoringNotchWin.Platform.Config
{
    /// <summary>
    /// Domain-scoped typed facades over SettingsService.Shared so new feature code does not
    /// scatter direct reads/writes against the global settings singleton while keeping
    /// settings.json serialization 100% backward-compatible.
    /// </summary>
    public static class SettingsSlices
    {
        public static AppSettings Current => SettingsService.Shared.Current;

        public static void Commit(System.Action<AppSettings> mutate)
        {
            mutate(SettingsService.Shared.Current);
            SettingsService.Shared.Save();
        }
    }
}
