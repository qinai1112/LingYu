using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.CompilerServices;
using System.Windows.Media;

namespace BoringNotchWin.Models
{
    public enum NotchTab
    {
        Home = 0,
        Shelf = 1,
        Capture = 2,
        Translate = 3,
        Clipboard = 4,
        Calculator = 5,
        Convert = 6,
        Transfer = 7,
        MediaDeck = 8
    }

    public enum DockPosition
    {
        Center = 0,
        Left = 1,
        Right = 2
    }

    public enum NightPreset
    {
        WarmEyeCare = 0,
        LateNightDim = 1,
        PureUltraDim = 2
    }

    public enum SliderColorMode
    {
        AlbumArt = 0,
        Accent = 1,
        White = 2
    }

    public enum TranslationEngine
    {
        FreeOnline = 0,
        CustomAI = 1
    }

    public enum TranslationDirection
    {
        Auto = 0,
        EnToZh = 1,
        ZhToEn = 2
    }

    public enum ConverterSourceKind
    {
        Unknown = 0,
        Image = 1,
        Pdf = 2,
        Document = 3,
        Video = 4,
        Audio = 5
    }

    public sealed class AppSettings
    {
        // General & Behavior (1:1 macOS GeneralSettings)
        public DockPosition DockPosition { get; set; } = DockPosition.Center;
        public bool PeekModeEnabled { get; set; } = false;
        public int ClosedNotchHeight { get; set; } = 32; // 28 compact, 32 standard, 36 tall
        public bool AutoHideInFullscreen { get; set; } = true;
        public bool HoverToOpen { get; set; } = true;
        public double HoverDelaySeconds { get; set; } = 0.14;
        public bool RememberLastTab { get; set; } = false;
        public int LastTabIndex { get; set; } = 0;
        public bool StartWithWindows { get; set; } = false;
        public bool HideFromScreenRecording { get; set; } = true;

        // Appearance (1:1 macOS Appearance + Advanced Accent)
        public string AccentColorHex { get; set; } = "#FF38BDF8";
        public bool ShowSettingsIconInNotch { get; set; } = true;
        public bool EnableAlbumGlow { get; set; } = true;
        public bool PlayerColorTinting { get; set; } = true;
        public SliderColorMode SliderColorMode { get; set; } = SliderColorMode.AlbumArt;
        public bool EnableWindowShadow { get; set; } = true;

        // Media & Lyrics (1:1 macOS Media)
        public bool EnableLyrics { get; set; } = true;
        public bool ShowClosedLyrics { get; set; } = true;
        public int ClosedLyricsWidth { get; set; } = 360; // 280 compact, 360 standard, 440 wide
        public double LyricsOffsetSeconds { get; set; } = 0.0;

        // Calendar (1:1 macOS CalendarSettings)
        public bool ShowCalendar { get; set; } = true;
        public bool CalendarStartsSunday { get; set; } = false;
        public bool ShowClockSeconds { get; set; } = false;

        // Shelf & LAN Transfer (1:1 macOS Shelf + QuickTransfer)
        public bool AutoRemoveShelfAfterDrag { get; set; } = false;
        public bool AllowBackgroundLanReceive { get; set; } = false;
        public bool TransferOnlyPairedPeers { get; set; } = false;
        public string TransferSaveDirectory { get; set; } = "";
        public int TransferPreferredPort { get; set; } = 18765;
        public string DeviceName { get; set; } = "";
        public string PeerId { get; set; } = "";

        // Updates & Dorm Privacy
        public bool AutoCheckUpdates { get; set; } = true;
        public long LastUpdateCheckUnix { get; set; } = 0;

        // Capture / Screenshots / Recording (1:1 macOS ScreenshotsSettings)
        public bool ScreenshotAutoCopy { get; set; } = true;
        public bool ScreenshotRemoveAfterDrag { get; set; } = false;
        public int ScreenshotMaxCount { get; set; } = 50;
        public int RecordingFPS { get; set; } = 144;
        public bool RecordingCaptureSystemAudio { get; set; } = true;
        public bool RecordingCaptureMicrophone { get; set; } = false;
        public bool RecordingClickHighlight { get; set; } = false;

        // Translation (1:1 macOS TranslationSettings)
        public TranslationEngine TranslationEngine { get; set; } = TranslationEngine.FreeOnline;
        public TranslationDirection TranslationDirection { get; set; } = TranslationDirection.Auto;
        public string TranslationAIBaseUrl { get; set; } = "https://api.deepseek.com/v1";
        public string TranslationAIModel { get; set; } = "deepseek-chat";
        public string TranslationAIApiKey { get; set; } = "";
        public bool KeepNotchOpenInTranslation { get; set; } = true;

        // Clipboard (1:1 macOS ClipboardSettings)
        public bool EnableClipboardHistory { get; set; } = true;
        public int ClipboardHistoryMaxCount { get; set; } = 60;

        // Global Hotkeys (1:1 macOS Shortcuts)
        public string HotkeyToggleNotch { get; set; } = "Alt+Space";
        public string HotkeyScreenshot { get; set; } = "Alt+A";
        public string HotkeyTranslate { get; set; } = "Alt+T";
        public string HotkeyCenterWindow { get; set; } = "Alt+Shift+C";
        public string HotkeyPinWindow { get; set; } = "Alt+Shift+T";
    }

    public sealed class MusicTrackInfo : INotifyPropertyChanged
    {
        public string Title { get; set; } = "";
        public string Artist { get; set; } = "";
        public string Album { get; set; } = "";
        public string SourceApp { get; set; } = "";
        public string SourceAppId { get; set; } = "";
        public bool IsPlaying { get; set; }
        public double PositionSeconds { get; set; }
        public double DurationSeconds { get; set; }
        public bool HasExactTimeline { get; set; }
        public bool CanSeek { get; set; }
        public ImageSource? AlbumArt { get; set; }
        public ImageSource? AppIcon { get; set; }
        public Color AccentColor { get; set; } = Color.FromRgb(56, 189, 248);

        public bool HasTrack => !string.IsNullOrWhiteSpace(Title);
        public string TrackKey => $"{Title.Trim()}|{Artist.Trim()}";

        public event PropertyChangedEventHandler? PropertyChanged;
        public void Notify([CallerMemberName] string? name = null) =>
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
    }

    public sealed class LyricLine
    {
        public double TimeSeconds { get; set; }
        public string Text { get; set; } = "";
    }

    public enum RecordingExportPreset
    {
        HighQualityMp4 = 0,
        CompressedMp4 = 1,
        Gif = 2
    }

    public sealed class RecordingItem
    {
        public string Id { get; set; } = "";
        public string FilePath { get; set; } = "";
        public string FileName { get; set; } = "";
        public DateTime CreatedAt { get; set; } = DateTime.Now;
        public double DurationSeconds { get; set; }
        public long FileSize { get; set; }
        public ImageSource? Thumbnail { get; set; }

        public string FormattedDuration
        {
            get
            {
                int total = Math.Max(0, (int)Math.Round(DurationSeconds));
                int m = total / 60;
                int s = total % 60;
                return $"{m:00}:{s:00}";
            }
        }

        public string FormattedSize => ShelfFileItem.FormatBytes(FileSize);
    }

    public sealed class ScreenshotItem
    {
        public string Id { get; set; } = "";
        public string FilePath { get; set; } = "";
        public string FileName { get; set; } = "";
        public DateTime CreatedAt { get; set; } = DateTime.Now;
        public int PixelWidth { get; set; }
        public int PixelHeight { get; set; }
        public ImageSource? Thumbnail { get; set; }
    }

    public sealed class TranslationHistoryItem
    {
        public string Id { get; set; } = Guid.NewGuid().ToString("N");
        public string SourceText { get; set; } = "";
        public string TranslatedText { get; set; } = "";
        public string PairLabel { get; set; } = "英→中";
        public DateTime Timestamp { get; set; } = DateTime.Now;
    }

    public sealed class ConverterTargetOption
    {
        public string Id { get; set; } = "";
        public string Title { get; set; } = "";
        public string Subtitle { get; set; } = "";
        public bool Accent { get; set; }
        public bool RequiresFFmpeg { get; set; }
    }

    public sealed class ShelfFileItem
    {
        public string Id { get; set; } = Guid.NewGuid().ToString("N");
        public string FilePath { get; set; } = "";
        public string FileName { get; set; } = "";
        public long FileSize { get; set; }
        public bool IsDirectory { get; set; }
        public DateTime AddedAt { get; set; } = DateTime.Now;
        public ImageSource? Icon { get; set; }

        public string FormattedSize => IsDirectory ? "文件夹" : FormatBytes(FileSize);

        public static string FormatBytes(long bytes)
        {
            if (bytes < 1024) return $"{bytes} B";
            double kb = bytes / 1024.0;
            if (kb < 1024) return $"{kb:0.#} KB";
            double mb = kb / 1024.0;
            if (mb < 1024) return $"{mb:0.##} MB";
            return $"{mb / 1024.0:0.##} GB";
        }
    }

    public sealed class ClipboardEntry
    {
        public string Id { get; set; } = Guid.NewGuid().ToString("N");
        public bool IsImage { get; set; }
        public string Text { get; set; } = "";
        public string PreviewTitle { get; set; } = "";
        public byte[]? ImagePngBytes { get; set; }
        public ImageSource? Thumbnail { get; set; }
        public int ImageWidth { get; set; }
        public int ImageHeight { get; set; }
        public bool IsPinned { get; set; }
        public DateTime Timestamp { get; set; } = DateTime.Now;

        public string TimeLabel => Timestamp.ToString("HH:mm");
        public string MetaLabel => IsImage
            ? $"{ImageWidth}×{ImageHeight} 图片"
            : $"{Text.Length} 字符";
    }

    public sealed class CalcHistoryItem
    {
        public string Expression { get; set; } = "";
        public string Result { get; set; } = "";
        public DateTime Timestamp { get; set; } = DateTime.Now;
    }

    public sealed class DisplayInputOption
    {
        public int VcpCode { get; set; }
        public string Label { get; set; } = "";
    }

    public sealed class DisplayState
    {
        public string DisplayName { get; set; } = "主显示器";
        public bool SupportsDdc { get; set; }
        public int Brightness { get; set; } = 70;
        public int Contrast { get; set; } = 50;
        public int InputSource { get; set; } = 0x0F;
        public int MonitorVolume { get; set; } = 100;
        public bool NightModeEnabled { get; set; }
        public NightPreset NightPreset { get; set; } = NightPreset.WarmEyeCare;
        public bool KeepAwakeEnabled { get; set; }

        public static readonly DisplayInputOption[] StandardInputs =
        {
            new DisplayInputOption { VcpCode = 0x11, Label = "HDMI 1" },
            new DisplayInputOption { VcpCode = 0x12, Label = "HDMI 2" },
            new DisplayInputOption { VcpCode = 0x0F, Label = "DP" }
        };

        public static string NightPresetLabel(NightPreset preset) => preset switch
        {
            NightPreset.WarmEyeCare => "暖护眼",
            NightPreset.LateNightDim => "深夜暗",
            NightPreset.PureUltraDim => "纯暗光",
            _ => "暖护眼"
        };
    }

    public sealed class AudioDeviceItem
    {
        public string Id { get; set; } = "";
        public string Name { get; set; } = "";
        public string ShortName { get; set; } = "";
        public bool IsDefault { get; set; }
        public bool IsHdmiOrMonitor { get; set; }
        public string IconGlyph { get; set; } = "";
    }

    public sealed class AppAudioSessionItem
    {
        public string Key { get; set; } = "";
        public string AppName { get; set; } = "";
        public string ExecutablePath { get; set; } = "";
        public List<uint> ProcessIds { get; set; } = new List<uint>();
        public int VolumePercent { get; set; } = 100;
        public bool IsMuted { get; set; }
        public bool IsActive { get; set; }
        public ImageSource? Icon { get; set; }
    }

    public sealed class AudioState
    {
        public List<AudioDeviceItem> Devices { get; set; } = new List<AudioDeviceItem>();
        public int MasterVolume { get; set; } = 50;
        public bool IsMuted { get; set; }
        public bool UsingDdcVolumeBridge { get; set; }
        public List<AppAudioSessionItem> AppSessions { get; set; } = new List<AppAudioSessionItem>();
    }

    public sealed class DiscoveredPeer
    {
        public string PeerId { get; set; } = "";
        public string DeviceName { get; set; } = "";
        public string Platform { get; set; } = "macOS";
        public string Ip { get; set; } = "";
        public int Port { get; set; } = 18765;
        public DateTime LastSeenUtc { get; set; } = DateTime.UtcNow;

        public string BaseUrl => $"http://{Ip}:{Port}";
        public string PlatformBadge => Platform.Equals("macOS", StringComparison.OrdinalIgnoreCase) ? "Mac" : "Win";
    }

    public sealed class TransferItemModel
    {
        public string Id { get; set; } = Guid.NewGuid().ToString("N");
        public string Kind { get; set; } = "receivedFile";
        public string Title { get; set; } = "";
        public string? FilePath { get; set; }
        public long FileSize { get; set; }
        public string? Text { get; set; }
        public string? SenderName { get; set; }
        public string? SenderPlatform { get; set; }
        public double Timestamp { get; set; }

        public bool IsFile => Kind == "receivedFile" || Kind == "sharedFile";
        public bool IsIncoming => Kind == "receivedFile" || Kind == "receivedText";
        public string FormattedSize => ShelfFileItem.FormatBytes(FileSize);
        public string FormattedTime => DateTimeOffset.FromUnixTimeSeconds((long)Timestamp).ToLocalTime().ToString("HH:mm");
        public string SourceTag
        {
            get
            {
                if (!IsIncoming) return "本机";
                if (!string.IsNullOrWhiteSpace(SenderName)) return $"来自 {SenderName}";
                return "网页发来";
            }
        }
    }

    public sealed class TransferProgressModel
    {
        public string Id { get; set; } = "";
        public string Direction { get; set; } = "upload";
        public string FileName { get; set; } = "";
        public long TransferredBytes { get; set; }
        public long TotalBytes { get; set; }
        public double Progress => TotalBytes > 0 ? Math.Clamp((double)TransferredBytes / TotalBytes, 0.0, 1.0) : 0.0;
        public int Percent => (int)Math.Round(Progress * 100.0);
        public string SizeSummary => $"{ShelfFileItem.FormatBytes(TransferredBytes)} / {ShelfFileItem.FormatBytes(TotalBytes)}";
    }
}
