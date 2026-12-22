using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text.RegularExpressions;

namespace BoringNotchWin.Core.Media
{
    /// <summary>
    /// Pure System-only synced LRC parser (zero WPF/Win32/Interop dependencies).
    /// Supports [mm:ss], [mm:ss.xx], [mm:ss.xxx], multi-timestamps per line, and [offset:ms].
    /// </summary>
    public static class LrcParser
    {
        private static readonly Regex LrcTagRegex = new Regex(
            @"\[(\d{1,2}):(\d{2})(?:\.(\d{1,3}))?\]",
            RegexOptions.Compiled);

        private static readonly Regex LrcOffsetRegex = new Regex(
            @"^\[offset:([+-]?\d+)\]$",
            RegexOptions.Compiled | RegexOptions.IgnoreCase);

        public static List<(double TimeSeconds, string Text)> ParseLrcRaw(string raw)
        {
            var list = new List<(double TimeSeconds, string Text)>();
            if (string.IsNullOrWhiteSpace(raw)) return list;

            double offsetSeconds = 0;
            string[] rawLines = raw.Split(new[] { "\r\n", "\n" }, StringSplitOptions.RemoveEmptyEntries);
            foreach (string rawLine in rawLines)
            {
                var offsetMatch = LrcOffsetRegex.Match(rawLine.Trim());
                if (offsetMatch.Success && double.TryParse(offsetMatch.Groups[1].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out double offsetMs))
                {
                    offsetSeconds = offsetMs / 1000.0;
                    break;
                }
            }

            foreach (string rawLine in rawLines)
            {
                var matches = LrcTagRegex.Matches(rawLine);
                if (matches.Count == 0) continue;

                string text = LrcTagRegex.Replace(rawLine, "").Trim();
                if (string.IsNullOrWhiteSpace(text)) continue;

                if (text.StartsWith("作词", StringComparison.Ordinal) ||
                    text.StartsWith("作曲", StringComparison.Ordinal) ||
                    text.StartsWith("编曲", StringComparison.Ordinal) ||
                    text == "纯音乐，请欣赏" || text == "纯音乐,请欣赏")
                {
                    continue;
                }

                foreach (Match m in matches)
                {
                    int min = int.Parse(m.Groups[1].Value, CultureInfo.InvariantCulture);
                    int sec = int.Parse(m.Groups[2].Value, CultureInfo.InvariantCulture);
                    double frac = 0;
                    if (m.Groups[3].Success)
                    {
                        string fracStr = m.Groups[3].Value;
                        double parsed = double.Parse(fracStr, CultureInfo.InvariantCulture);
                        frac = fracStr.Length switch
                        {
                            1 => parsed / 10.0,
                            2 => parsed / 100.0,
                            _ => parsed / 1000.0
                        };
                    }

                    list.Add((Math.Max(0, min * 60.0 + sec + frac - offsetSeconds), text));
                }
            }

            return list
                .OrderBy(l => l.TimeSeconds)
                .GroupBy(l => Math.Round(l.TimeSeconds, 2))
                .Select(g => g.First())
                .ToList();
        }
    }
}
