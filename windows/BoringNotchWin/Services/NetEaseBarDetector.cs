using System;
using System.Collections.Generic;

namespace BoringNotchWin.Services
{
    // NetEase 3.x draws a thin gradient across the upper edge of its bottom
    // transport panel (and expands it with a circular red thumb / hover preview
    // while hovered). Confirm both its geometry and the central red play/pause button.
    internal static class NetEaseBarDetector
    {
        internal readonly record struct Bar(int Y, double Fraction);

        internal static Bar? Find(byte[] bgra, int width, int height, int stride, double scale)
        {
            if (width < 450 || height < 55 || stride < width * 4 ||
                (long)stride * height > bgra.Length || scale is < 0.5 or > 5) return null;

            bool Red(int x, int y)
            {
                int i = y * stride + x * 4;
                int b = bgra[i], g = bgra[i + 1], r = bgra[i + 2];
                return r >= 130 && r - g >= 60 && r - b >= 40 && Math.Abs(g - b) <= 80;
            }
            bool Track(int x, int y)
            {
                int i = y * stride + x * 4;
                int b = bgra[i], g = bgra[i + 1], r = bgra[i + 2];
                return r >= 28 && r <= 245 && Math.Abs(r - g) < 14 && Math.Abs(b - g) < 24;
            }
            bool CueDot(int x, int y)
            {
                int i = y * stride + x * 4;
                int b = bgra[i], g = bgra[i + 1], r = bgra[i + 2];
                return r >= 165 && g >= 145 && b >= 145 && Math.Abs(r - g) <= 40 && Math.Abs(b - g) <= 40;
            }

            int margin = Math.Max((int)Math.Ceiling(10 * scale), width / 160);
            int yStart = Math.Max(0, height - (int)(115 * scale));
            int yEnd = Math.Max(yStart, height - (int)(55 * scale));
            int maxCueWidth = Math.Max(3, (int)Math.Ceiling(11 * scale));
            int maxThumbSpan = Math.Max(6, (int)Math.Ceiling(20 * scale));
            int transitionSpan = Math.Max(2, (int)Math.Ceiling(4 * scale));

            var playedRows = new List<(int Y, int Split)>();
            var zeroRows = new List<int>();

            for (int y = yStart; y < yEnd; y++)
            {
                if (!Red(margin, y) && !Track(margin, y)) continue;

                // 1) Played (red) section — may include small white cue markers or a circular hover thumb center.
                int x = margin;
                int skippedPlayed = 0;
                while (x < width - margin)
                {
                    if (Red(x, y)) { x++; continue; }
                    int end = x;
                    while (end < width - margin && end - x < maxCueWidth &&
                           bgra[y * stride + end * 4 + 2] > 175 && !Red(end, y)) end++;
                    if (end == x || end >= width - margin || !Red(end, y) || ++skippedPlayed > 4) break;
                    x = end;
                }
                int split = x;
                bool hasRed = split > margin;

                // 2) Playhead transition: rounded cap, anti-aliased edge, or hovered circular thumb/glow.
                if (x < width - margin)
                {
                    int limit = Math.Min(width - margin, x + maxThumbSpan);
                    while (x < limit && !Track(x, y)) x++;
                    if (x >= limit && limit < width - margin) continue;
                }

                // 3) Unplayed (neutral gray) section: allow up to 3 piecewise-constant gray shades
                // (e.g., hover-preview highlight + buffered segment + unbuffered track) and small white cue dots.
                if (x < width - margin)
                {
                    int segLum = bgra[y * stride + x * 4 + 2];
                    int lumChanges = 0;
                    int skippedUnplayed = 0;
                    while (x < width - margin)
                    {
                        if (Track(x, y))
                        {
                            int lum = bgra[y * stride + x * 4 + 2];
                            if (Math.Abs(lum - segLum) < 15)
                            {
                                x++;
                                continue;
                            }
                            // Check if this luminance jump is a tiny white/bright cue dot on the gray track.
                            int cueEnd = x;
                            while (cueEnd < width - margin && cueEnd - x < maxCueWidth && CueDot(cueEnd, y))
                                cueEnd++;
                            if (cueEnd > x && cueEnd < width - margin && Track(cueEnd, y) &&
                                Math.Abs(bgra[y * stride + cueEnd * 4 + 2] - segLum) < 18 && ++skippedUnplayed <= 4)
                            {
                                x = cueEnd;
                                continue;
                            }
                            // Otherwise allow a clean step transition (hover preview / buffered shade).
                            if (++lumChanges > 3) break;
                            int step = Math.Min(width - margin - 1, x + transitionSpan);
                            while (x < step && !Track(x, y)) x++;
                            if (!Track(x, y)) break;
                            segLum = bgra[y * stride + x * 4 + 2];
                            x++;
                            continue;
                        }

                        // Non-Track pixel inside unplayed gray section: allow small white cue markers (r > 245).
                        int dotEnd = x;
                        while (dotEnd < width - margin && dotEnd - x < maxCueWidth && CueDot(dotEnd, y))
                            dotEnd++;
                        if (dotEnd > x && dotEnd < width - margin && Track(dotEnd, y) && ++skippedUnplayed <= 4)
                        {
                            x = dotEnd;
                            continue;
                        }
                        break;
                    }
                }
                if (x < width - margin) continue;

                // 4) Confirm the central red play/pause button beneath the transport bar.
                int h = height - y;
                int cy = y + h / 2;
                int offset = (int)Math.Round(h * 0.16);
                int center = width / 2;
                if (cy < 0 || cy >= height || center - 2 * offset < 0 || center + 2 * offset >= width) continue;
                if (!Red(center - offset, cy) || !Red(center + offset, cy) ||
                    Red(center - 2 * offset, cy) || Red(center + 2 * offset, cy)) continue;

                if (hasRed) playedRows.Add((y, split));
                else zeroRows.Add(y);
            }

            // Prefer rows with a red played segment so adjacent gray hover-shadow / border rows never poison detection.
            if (playedRows.Count > 0)
            {
                int maxRowGap = Math.Max(2, (int)Math.Ceiling(2 * scale));
                int maxClusterHeight = Math.Max(10, (int)Math.Ceiling(16 * scale));
                int maxEdgeSpread = Math.Max(16, (int)Math.Ceiling(24 * scale));

                var clusters = new List<(int First, int Last, List<int> Splits)>();
                foreach (var (y, split) in playedRows)
                {
                    if (clusters.Count > 0)
                    {
                        var cur = clusters[^1];
                        if (y - cur.Last <= maxRowGap)
                        {
                            cur.Splits.Add(split);
                            clusters[^1] = (cur.First, y, cur.Splits);
                            continue;
                        }
                    }
                    clusters.Add((y, y, new List<int> { split }));
                }

                // Reject ambiguous frames with multiple distant horizontal red bars.
                if (clusters.Count > 1 && clusters[^1].First - clusters[0].Last > 18 * scale)
                    return null;

                var best = clusters[0];
                foreach (var c in clusters)
                    if (c.Splits.Count > best.Splits.Count) best = c;

                if (best.Last - best.First + 1 > maxClusterHeight) return null;
                best.Splits.Sort();
                int medianSplit = best.Splits[best.Splits.Count / 2];
                if (best.Splits[^1] - best.Splits[0] > maxEdgeSpread)
                {
                    // Trim rounded hover-thumb edge rows that deviate far from the median playhead.
                    int inliers = 0;
                    foreach (int s in best.Splits)
                        if (Math.Abs(s - medianSplit) <= maxEdgeSpread) inliers++;
                    if (inliers * 2 < best.Splits.Count) return null;
                }

                double fraction = medianSplit >= width - margin ? 1.0 : (double)medianSplit / width;
                return new Bar((best.First + best.Last) / 2, fraction);
            }

            // 0% playback case (no red pixels past margin): require a thin track distinct from panel background.
            if (zeroRows.Count > 0)
            {
                int first = zeroRows[0], last = zeroRows[^1];
                if (last - first + 1 > 10 * scale) return null;
                int probeY = Math.Min(height - 1, last + Math.Max(3, (int)Math.Ceiling(4 * scale)));
                int sampleX = width - margin - 1;
                int trackLum = bgra[last * stride + sampleX * 4 + 2];
                int bgLum = bgra[probeY * stride + sampleX * 4 + 2];
                if (Math.Abs(trackLum - bgLum) < 8) return null;

                int edge = 0;
                for (int i = margin - 1; i >= 0; i--)
                    if (Red(i, last)) { edge = i + 1; break; }
                return new Bar((first + last) / 2, (double)edge / width);
            }

            return null;
        }
    }
}
