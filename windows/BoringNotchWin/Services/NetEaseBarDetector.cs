using System;

namespace BoringNotchWin.Services
{
    // NetEase 3.x draws a thin gradient across the upper edge of its bottom
    // transport panel. Confirm its geometry AND the central red play/pause button.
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
                return r >= 140 && r - g >= 70 && r - b >= 55 && Math.Abs(g - b) <= 65;
            }
            bool Track(int x, int y)
            {
                int i = y * stride + x * 4;
                int b = bgra[i], g = bgra[i + 1], r = bgra[i + 2];
                return r >= 35 && r <= 245 && Math.Abs(r - g) < 12 && Math.Abs(b - g) < 22;
            }

            int margin = Math.Max((int)Math.Ceiling(10 * scale), width / 160);
            int first = -1, last = -1, edge = -1;
            for (int y = Math.Max(0, height - (int)(115 * scale)); y < height - 55 * scale; y++)
            {
                if (!Red(margin, y) && !Track(margin, y)) continue;
                int x = margin;
                // The 3.x timeline includes a small white cue marker inside the played section.
                int skipped = 0;
                while (x < width - margin)
                {
                    if (Red(x, y)) { x++; continue; }
                    int end = x;
                    while (end < width - margin && end - x < 10 * scale &&
                           bgra[y * stride + end * 4 + 2] > 190 && !Red(end, y)) end++;
                    if (end == x || end >= width - margin || !Red(end, y) || ++skipped > 3) break;
                    x = end;
                }
                int split = x;
                // Rounded ends or a small marker at the playhead.
                if (x < width - margin)
                {
                    int limit = Math.Min(width - margin, x + (int)(14 * scale));
                    while (x < limit && !Track(x, y)) x++;
                    if (x >= limit && limit < width - margin) continue;
                }
                if (x < width - margin)
                {
                    int reference = bgra[(y * stride) + (width - margin - 1) * 4 + 2];
                    while (x < width - margin && Track(x, y) &&
                           Math.Abs(bgra[y * stride + x * 4 + 2] - reference) < 14) x++;
                }
                if (x < width - margin) continue;

                int h = height - y;
                int cy = y + h / 2;
                int offset = (int)Math.Round(h * 0.16);
                int center = width / 2;
                if (!Red(center - offset, cy) || !Red(center + offset, cy) ||
                    Red(center - 2 * offset, cy) || Red(center + 2 * offset, cy)) continue;
                if (first >= 0 && (last + 1 != y || Math.Abs(edge - split) > 16 * scale)) return null;
                if (first < 0) first = y;
                last = y;
                edge = split;
            }
            if (first < 0 || last - first + 1 > 10 * scale) return null;
            if (edge == margin)
            {
                // Recover the first few pixels of playback hidden by the border allowance.
                for (int i = margin - 1; i >= 0; i--)
                    if (Red(i, last)) { edge = i + 1; break; }
                if (edge == margin) edge = 0;
            }
            double fraction = edge == width - margin ? 1 : (double)edge / width;
            return new Bar((first + last) / 2, fraction);
        }
    }
}
