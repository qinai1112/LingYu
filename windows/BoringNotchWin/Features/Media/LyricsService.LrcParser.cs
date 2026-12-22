using System.Collections.Generic;
using System.Linq;
using BoringNotchWin.Core.Media;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    public sealed partial class LyricsService
    {
        public static List<LyricLine> ParseLrc(string raw)
        {
            return LrcParser.ParseLrcRaw(raw)
                .Select(x => new LyricLine
                {
                    TimeSeconds = x.TimeSeconds,
                    Text = x.Text
                })
                .ToList();
        }
    }
}
