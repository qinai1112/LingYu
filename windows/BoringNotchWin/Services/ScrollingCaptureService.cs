using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Drawing = System.Drawing;
using DrawingImaging = System.Drawing.Imaging;

namespace BoringNotchWin.Services
{
    internal enum StitchStepOutcome
    {
        InitialFrame,
        Stitched,
        Identical,
        ScrolledBackward,
        Misaligned,
        ReachedLimit
    }

    internal struct StitchRowSignature
    {
        public float L0, L1, L2, L3, L4, L5, L6, L7, L8, L9, L10, L11;
        public float E0, E1, E2, E3, E4, E5, E6, E7, E8, E9, E10, E11;
        public float GradEnergy;
    }

    internal readonly struct StitchMatchResult
    {
        public int Dy { get; init; }
        public float RgbSad { get; init; }
        public float EdgeNcc { get; init; }
        public int Overlap { get; init; }
        public bool Accepted { get; init; }
    }

    /// <summary>
    /// High-precision vertical image stitcher with deferred sticky header/footer anti-ghosting,
    /// scrollbar margin exclusion, 12-bucket luma+edge coarse search weighted toward textured rows,
    /// and dual-metric (2D RGB SAD + high-pass edge NCC) verification for both opaque and fixed-wallpaper apps.
    /// Operates on tight BGRA32 buffers using safe Marshal.Copy (zero unsafe code).
    /// </summary>
    internal sealed class ScrollingImageStitcher
    {
        public const int MaxOutputHeight = 25_000;

        public int Width { get; private set; }
        public int FrameHeight { get; private set; }
        public int StickyTop { get; private set; }
        public int StickyBottom { get; private set; }
        public int TotalBodyHeight { get; private set; }
        public int FrameCount { get; private set; }
        public int UnchangedStreak { get; private set; }
        public int LastStitchedRows { get; private set; }

        private bool _stickyAnalyzed;
        private readonly List<(int Height, byte[] Bgra)> _strips = new();
        private byte[] _lastFullFrameBgra = Array.Empty<byte>();
        private byte[] _lastBodyBgra = Array.Empty<byte>();
        private StitchRowSignature[] _lastBodySignatures = Array.Empty<StitchRowSignature>();
        private int _xStart;
        private int _xEnd;

        public int EstimatedOutputHeight => TotalBodyHeight + (_stickyAnalyzed ? StickyBottom : 0);
        public int CurrentBodyHeight => Math.Max(1, FrameHeight - StickyTop - StickyBottom);

        public StitchStepOutcome AppendFrame(Drawing.Bitmap bitmap)
        {
            byte[]? bgra = ExtractBgra32(bitmap, out int w, out int h);
            if (bgra == null) return StitchStepOutcome.Misaligned;
            return AppendBgraBuffer(bgra, w, h);
        }

        internal StitchStepOutcome AppendBgraBuffer(byte[] bgra, int w, int h)
        {
            LastStitchedRows = 0;
            if (bgra == null || w < 32 || h < 32 || bgra.Length < w * h * 4)
            {
                return StitchStepOutcome.Misaligned;
            }

            if (FrameCount == 0)
            {
                Width = w;
                FrameHeight = h;
                _xStart = Math.Max(0, (int)(w * 0.05));
                _xEnd = Math.Min(w, (int)(w * 0.93));
                if (_xEnd - _xStart < 24)
                {
                    _xStart = 0;
                    _xEnd = w;
                }
                _lastFullFrameBgra = bgra;
                _strips.Clear();
                _strips.Add((h, bgra));
                TotalBodyHeight = h;
                FrameCount = 1;
                UnchangedStreak = 0;
                return StitchStepOutcome.InitialFrame;
            }

            if (w != Width || h != FrameHeight)
            {
                return StitchStepOutcome.Misaligned;
            }

            // 1. Bottom-of-page identity detection
            float wholeDiff = GridMeanDiff(
                _lastFullFrameBgra, bgra, w, h,
                _xStart, _xEnd,
                Math.Max(0, (int)(h * 0.08)),
                Math.Min(h, (int)(h * 0.92)));
            if (wholeDiff < 1.25f)
            {
                UnchangedStreak++;
                return StitchStepOutcome.Identical;
            }

            // 2. First real scroll transition: test provisional sticky bars first, then fall back
            //    to (0, 0) if needed. NEVER lock _stickyAnalyzed or trim Frame 0 until a valid
            //    downward scroll aligns!
            if (!_stickyAnalyzed)
            {
                var (candTop, candBottom) = DetectStickyBars(_lastFullFrameBgra, bgra, Width, FrameHeight, _xStart, _xEnd);
                var attempts = (candTop > 0 || candBottom > 0)
                    ? new[] { (candTop, candBottom), (0, 0) }
                    : new[] { (0, 0) };

                int chosenTop = 0, chosenBottom = 0;
                byte[]? chosenCurrBody = null;
                StitchRowSignature[]? chosenCurrSigs = null;
                StitchMatchResult? chosenMatch = null;

                foreach (var (tryTop, tryBottom) in attempts)
                {
                    int tryBodyH = FrameHeight - tryTop - tryBottom;
                    if (tryBodyH < 32) continue;

                    byte[] prevBody = SliceRows(_lastFullFrameBgra, Width, tryTop, tryBodyH);
                    var prevSigs = ComputeRowSignatures(prevBody, Width, tryBodyH, _xStart, _xEnd);
                    byte[] currBody = SliceRows(bgra, Width, tryTop, tryBodyH);
                    var currSigs = ComputeRowSignatures(currBody, Width, tryBodyH, _xStart, _xEnd);

                    var match = FindBestDownwardMatch(prevBody, prevSigs, currBody, currSigs, Width, tryBodyH, _xStart, _xEnd);
                    if (match.HasValue && match.Value.Accepted)
                    {
                        chosenTop = tryTop;
                        chosenBottom = tryBottom;
                        chosenCurrBody = currBody;
                        chosenCurrSigs = currSigs;
                        chosenMatch = match.Value;
                        break;
                    }
                }

                if (chosenMatch.HasValue && chosenCurrBody != null && chosenCurrSigs != null)
                {
                    UnchangedStreak = 0;
                    StickyTop = chosenTop;
                    StickyBottom = chosenBottom;
                    _stickyAnalyzed = true;

                    if (StickyBottom > 0 && _strips.Count == 1)
                    {
                        int keepH = FrameHeight - StickyBottom;
                        if (keepH > 0)
                        {
                            int keepBytes = keepH * Width * 4;
                            var trimmed = new byte[keepBytes];
                            Buffer.BlockCopy(_strips[0].Bgra, 0, trimmed, 0, keepBytes);
                            _strips[0] = (keepH, trimmed);
                            TotalBodyHeight = keepH;
                        }
                    }

                    int initBodyH = FrameHeight - StickyTop - StickyBottom;
                    int remAllowed = MaxOutputHeight - StickyBottom - TotalBodyHeight;
                    if (remAllowed <= 0) return StitchStepOutcome.ReachedLimit;

                    int dy = chosenMatch.Value.Dy;
                    int addRows = Math.Min(dy, remAllowed);
                    int srcStart = initBodyH - dy;
                    byte[] slice = SliceRows(chosenCurrBody, Width, srcStart, addRows);
                    _strips.Add((addRows, slice));
                    TotalBodyHeight += addRows;
                    FrameCount++;
                    LastStitchedRows = addRows;

                    _lastFullFrameBgra = bgra;
                    _lastBodyBgra = chosenCurrBody;
                    _lastBodySignatures = chosenCurrSigs;

                    return (TotalBodyHeight + StickyBottom >= MaxOutputHeight)
                        ? StitchStepOutcome.ReachedLimit
                        : StitchStepOutcome.Stitched;
                }

                // Detect upward scroll (e.g. inverted wheel or user scrolling up)
                var fullPrevSigs = ComputeRowSignatures(_lastFullFrameBgra, Width, FrameHeight, _xStart, _xEnd);
                var fullCurrSigs = ComputeRowSignatures(bgra, Width, FrameHeight, _xStart, _xEnd);
                var revMatch = FindBestDownwardMatch(bgra, fullCurrSigs, _lastFullFrameBgra, fullPrevSigs, Width, FrameHeight, _xStart, _xEnd);
                if (revMatch.HasValue && revMatch.Value.Accepted)
                {
                    UnchangedStreak = 0;
                    return StitchStepOutcome.ScrolledBackward;
                }

                // Small local change (tooltip/caret/scrollbar hover) without actual scroll -> treat as unchanged
                if (wholeDiff < 5.5f)
                {
                    UnchangedStreak++;
                    return StitchStepOutcome.Identical;
                }
                return StitchStepOutcome.Misaligned;
            }

            int bodyH = FrameHeight - StickyTop - StickyBottom;
            if (bodyH < 32) return StitchStepOutcome.Misaligned;

            byte[] currBodyBgra = SliceRows(bgra, Width, StickyTop, bodyH);
            var currBodySigs = ComputeRowSignatures(currBodyBgra, Width, bodyH, _xStart, _xEnd);

            var bestMatch = FindBestDownwardMatch(_lastBodyBgra, _lastBodySignatures, currBodyBgra, currBodySigs, Width, bodyH, _xStart, _xEnd);
            if (!bestMatch.HasValue || !bestMatch.Value.Accepted)
            {
                var revMatch = FindBestDownwardMatch(currBodyBgra, currBodySigs, _lastBodyBgra, _lastBodySignatures, Width, bodyH, _xStart, _xEnd);
                if (revMatch.HasValue && revMatch.Value.Accepted)
                {
                    UnchangedStreak = 0;
                    return StitchStepOutcome.ScrolledBackward;
                }

                float bodyDiff = GridMeanDiff(_lastBodyBgra, currBodyBgra, Width, bodyH, _xStart, _xEnd, 0, bodyH);
                if (bodyDiff < 2.2f)
                {
                    UnchangedStreak++;
                    return StitchStepOutcome.Identical;
                }
                return StitchStepOutcome.Misaligned;
            }

            UnchangedStreak = 0;

            int remainingAllowed = MaxOutputHeight - StickyBottom - TotalBodyHeight;
            if (remainingAllowed <= 0) return StitchStepOutcome.ReachedLimit;

            int bestDy = bestMatch.Value.Dy;
            int rowsToAdd = Math.Min(bestDy, remainingAllowed);
            int srcStartRow = bodyH - bestDy;
            byte[] newSlice = SliceRows(currBodyBgra, Width, srcStartRow, rowsToAdd);
            _strips.Add((rowsToAdd, newSlice));
            TotalBodyHeight += rowsToAdd;
            FrameCount++;
            LastStitchedRows = rowsToAdd;

            _lastFullFrameBgra = bgra;
            _lastBodyBgra = currBodyBgra;
            _lastBodySignatures = currBodySigs;

            return (TotalBodyHeight + StickyBottom >= MaxOutputHeight)
                ? StitchStepOutcome.ReachedLimit
                : StitchStepOutcome.Stitched;
        }

        public BitmapSource? RenderPreviewBitmapSource(int targetWidth = 86, int maxHeight = 280)
        {
            if (Width <= 0 || TotalBodyHeight <= 0 || _strips.Count == 0) return null;

            int totalH = TotalBodyHeight;
            double scale = (double)targetWidth / Width;
            int scaledFullH = Math.Max(1, (int)Math.Round(totalH * scale));
            int outW = Math.Max(1, targetWidth);
            int outH = Math.Min(maxHeight, scaledFullH);

            double startSrcY = scaledFullH > maxHeight
                ? totalH - (maxHeight / scale)
                : 0.0;

            int[] starts = new int[_strips.Count];
            int acc = 0;
            for (int i = 0; i < _strips.Count; i++)
            {
                starts[i] = acc;
                acc += _strips[i].Height;
            }

            int outStride = outW * 4;
            byte[] outBytes = new byte[outStride * outH];

            for (int oy = 0; oy < outH; oy++)
            {
                int sy = Math.Clamp((int)(startSrcY + oy / scale), 0, totalH - 1);
                int lo = 0, hi = starts.Length - 1;
                while (lo < hi)
                {
                    int mid = (lo + hi + 1) >> 1;
                    if (starts[mid] <= sy) lo = mid;
                    else hi = mid - 1;
                }
                int localRow = sy - starts[lo];
                byte[] src = _strips[lo].Bgra;
                int srcRowOff = localRow * Width * 4;
                int dstRowOff = oy * outStride;

                for (int ox = 0; ox < outW; ox++)
                {
                    int sx = Math.Min(Width - 1, (int)(ox / scale));
                    int sIdx = srcRowOff + sx * 4;
                    int dIdx = dstRowOff + ox * 4;
                    outBytes[dIdx] = src[sIdx];
                    outBytes[dIdx + 1] = src[sIdx + 1];
                    outBytes[dIdx + 2] = src[sIdx + 2];
                    outBytes[dIdx + 3] = 255;
                }
            }

            var bmp = BitmapSource.Create(
                outW, outH, 96, 96,
                PixelFormats.Bgra32,
                null,
                outBytes,
                outStride);
            bmp.Freeze();
            return bmp;
        }

        public Drawing.Bitmap? RenderFinalBitmap()
        {
            if (Width <= 0 || TotalBodyHeight <= 0 || _strips.Count == 0) return null;

            int footerRows = (_stickyAnalyzed && StickyBottom > 0 && _lastFullFrameBgra.Length == Width * FrameHeight * 4)
                ? StickyBottom
                : 0;
            int finalHeight = Math.Min(MaxOutputHeight, TotalBodyHeight + footerRows);
            if (finalHeight <= 0) return null;

            var output = new Drawing.Bitmap(Width, finalHeight, DrawingImaging.PixelFormat.Format32bppArgb);
            var rect = new Drawing.Rectangle(0, 0, Width, finalHeight);
            var bd = output.LockBits(rect, DrawingImaging.ImageLockMode.WriteOnly, DrawingImaging.PixelFormat.Format32bppArgb);
            try
            {
                int rowBytes = Width * 4;
                int dstRow = 0;
                IntPtr scan0 = bd.Scan0;
                int stride = bd.Stride;

                foreach (var strip in _strips)
                {
                    int copyRows = Math.Min(strip.Height, finalHeight - dstRow);
                    if (copyRows <= 0) break;
                    if (stride == rowBytes)
                    {
                        Marshal.Copy(strip.Bgra, 0, IntPtr.Add(scan0, dstRow * stride), copyRows * rowBytes);
                    }
                    else
                    {
                        for (int r = 0; r < copyRows; r++)
                        {
                            Marshal.Copy(strip.Bgra, r * rowBytes, IntPtr.Add(scan0, (dstRow + r) * stride), rowBytes);
                        }
                    }
                    dstRow += copyRows;
                }

                if (footerRows > 0 && dstRow < finalHeight)
                {
                    int copyRows = Math.Min(footerRows, finalHeight - dstRow);
                    int srcStartRow = FrameHeight - footerRows;
                    int srcOff = srcStartRow * rowBytes;
                    if (srcOff >= 0 && srcOff + copyRows * rowBytes <= _lastFullFrameBgra.Length)
                    {
                        if (stride == rowBytes)
                        {
                            Marshal.Copy(_lastFullFrameBgra, srcOff, IntPtr.Add(scan0, dstRow * stride), copyRows * rowBytes);
                        }
                        else
                        {
                            for (int r = 0; r < copyRows; r++)
                            {
                                Marshal.Copy(_lastFullFrameBgra, srcOff + r * rowBytes, IntPtr.Add(scan0, (dstRow + r) * stride), rowBytes);
                            }
                        }
                    }
                }
            }
            finally
            {
                output.UnlockBits(bd);
            }
            return output;
        }

        private static StitchMatchResult? FindBestDownwardMatch(
            byte[] prevBody,
            StitchRowSignature[] prevSigs,
            byte[] currBody,
            StitchRowSignature[] currSigs,
            int width,
            int bodyH,
            int xStart,
            int xEnd)
        {
            int minOverlap = Math.Max(24, bodyH / 12);
            const int minShift = 6;
            int maxShift = bodyH - minOverlap;
            if (maxShift < minShift) return null;

            var candidates = new List<(int Dy, float Score)>(14);
            for (int dy = minShift; dy <= maxShift; dy++)
            {
                int ov = bodyH - dy;
                float score = CoarseOverlapScore(prevSigs, currSigs, dy, ov);
                if (candidates.Count < 12)
                {
                    int nearIdx = candidates.FindIndex(c => Math.Abs(c.Dy - dy) < 4);
                    if (nearIdx >= 0)
                    {
                        if (score < candidates[nearIdx].Score)
                        {
                            candidates[nearIdx] = (dy, score);
                            candidates.Sort((a, b) => a.Score.CompareTo(b.Score));
                        }
                    }
                    else
                    {
                        candidates.Add((dy, score));
                        candidates.Sort((a, b) => a.Score.CompareTo(b.Score));
                    }
                }
                else if (score < candidates[^1].Score)
                {
                    int nearIdx = candidates.FindIndex(c => Math.Abs(c.Dy - dy) < 4);
                    if (nearIdx >= 0)
                    {
                        if (score < candidates[nearIdx].Score)
                        {
                            candidates[nearIdx] = (dy, score);
                            candidates.Sort((a, b) => a.Score.CompareTo(b.Score));
                        }
                    }
                    else
                    {
                        candidates[^1] = (dy, score);
                        candidates.Sort((a, b) => a.Score.CompareTo(b.Score));
                    }
                }
            }

            int bestDy = -1;
            float bestSad = float.MaxValue;
            float bestNcc = -1f;
            float bestRank = float.MaxValue;
            var tested = new HashSet<int>();

            int checkCount = Math.Min(8, candidates.Count);
            for (int i = 0; i < checkCount; i++)
            {
                int lo = Math.Max(minShift, candidates[i].Dy - 2);
                int hi = Math.Min(maxShift, candidates[i].Dy + 2);
                for (int dy = lo; dy <= hi; dy++)
                {
                    if (!tested.Add(dy)) continue;
                    int ov = bodyH - dy;
                    var (sad, ncc) = Fine2DMetrics(prevBody, currBody, width, dy, ov, xStart, xEnd);
                    float rank = sad - 18.0f * Math.Max(0f, ncc);
                    if (rank < bestRank)
                    {
                        bestRank = rank;
                        bestSad = sad;
                        bestNcc = ncc;
                        bestDy = dy;
                    }
                }
            }

            if (bestDy < minShift) return null;

            // Guard against non-scroll local changes (hover tooltips, blinking carets, video thumbnails):
            // if zero shift (dy == 0) matches clearly better than the best shifted candidate, no scroll happened!
            var (zeroSad, zeroNcc) = Fine2DMetrics(prevBody, currBody, width, 0, bodyH, xStart, xEnd);
            float zeroRank = zeroSad - 18.0f * Math.Max(0f, zeroNcc);
            if (zeroSad < 10.0f && zeroRank <= bestRank + 2.5f)
            {
                return new StitchMatchResult
                {
                    Dy = bestDy,
                    RgbSad = bestSad,
                    EdgeNcc = bestNcc,
                    Overlap = bodyH - bestDy,
                    Accepted = false
                };
            }

            int overlapH = bodyH - bestDy;
            float sadThreshold = (overlapH >= bodyH / 3) ? 21.0f : 15.5f;
            bool accepted = (bestSad <= sadThreshold)
                || (bestNcc >= 0.58f && bestSad <= 48.0f && overlapH >= Math.Max(48, bodyH / 6));
            return new StitchMatchResult
            {
                Dy = bestDy,
                RgbSad = bestSad,
                EdgeNcc = bestNcc,
                Overlap = overlapH,
                Accepted = accepted
            };
        }

        private static (int Top, int Bottom) DetectStickyBars(
            byte[] frame0,
            byte[] frame1,
            int width,
            int frameHeight,
            int xStart,
            int xEnd)
        {
            int maxTop = Math.Min(220, (int)(frameHeight * 0.25));
            int maxBottom = Math.Min(180, (int)(frameHeight * 0.20));

            int top = 0;
            while (top < maxTop)
            {
                if (RowMeanDiff(frame0, frame1, width, top, xStart, xEnd) < 2.6f) top++;
                else break;
            }
            if (top < 8) top = 0;

            int bottom = 0;
            while (bottom < maxBottom)
            {
                int row = frameHeight - 1 - bottom;
                if (RowMeanDiff(frame0, frame1, width, row, xStart, xEnd) < 2.6f) bottom++;
                else break;
            }
            if (bottom < 8) bottom = 0;

            int remaining = frameHeight - top - bottom;
            if (remaining < Math.Max(48, frameHeight / 2))
            {
                return (0, 0);
            }
            return (top, bottom);
        }

        private static byte[]? ExtractBgra32(Drawing.Bitmap bitmap, out int width, out int height)
        {
            width = bitmap.Width;
            height = bitmap.Height;
            if (width <= 0 || height <= 0) return null;

            var rect = new Drawing.Rectangle(0, 0, width, height);
            var bd = bitmap.LockBits(rect, DrawingImaging.ImageLockMode.ReadOnly, DrawingImaging.PixelFormat.Format32bppArgb);
            try
            {
                int rowBytes = width * 4;
                byte[] buf = new byte[rowBytes * height];
                if (bd.Stride == rowBytes)
                {
                    Marshal.Copy(bd.Scan0, buf, 0, buf.Length);
                }
                else
                {
                    for (int r = 0; r < height; r++)
                    {
                        Marshal.Copy(IntPtr.Add(bd.Scan0, r * bd.Stride), buf, r * rowBytes, rowBytes);
                    }
                }
                return buf;
            }
            finally
            {
                bitmap.UnlockBits(bd);
            }
        }

        private static byte[] SliceRows(byte[] bgra, int width, int startRow, int rowCount)
        {
            int rowBytes = width * 4;
            byte[] slice = new byte[rowCount * rowBytes];
            Buffer.BlockCopy(bgra, startRow * rowBytes, slice, 0, slice.Length);
            return slice;
        }

        private static float RowMeanDiff(byte[] a, byte[] b, int width, int row, int xStart, int xEnd)
        {
            const int cols = 40;
            int span = Math.Max(1, xEnd - xStart);
            int rowOff = row * width * 4;
            int sum = 0;
            for (int i = 0; i < cols; i++)
            {
                int x = xStart + (i * span) / cols;
                int idx = rowOff + x * 4;
                sum += Math.Abs(a[idx] - b[idx]);
                sum += Math.Abs(a[idx + 1] - b[idx + 1]);
                sum += Math.Abs(a[idx + 2] - b[idx + 2]);
            }
            return sum / (float)(cols * 3);
        }

        private static float GridMeanDiff(byte[] a, byte[] b, int width, int height, int xStart, int xEnd, int yStart, int yEnd)
        {
            const int rows = 20;
            const int cols = 20;
            int ySpan = Math.Max(1, yEnd - yStart);
            int xSpan = Math.Max(1, xEnd - xStart);
            int sum = 0;
            for (int r = 0; r < rows; r++)
            {
                int y = yStart + (r * ySpan) / rows;
                int rowOff = y * width * 4;
                for (int c = 0; c < cols; c++)
                {
                    int x = xStart + (c * xSpan) / cols;
                    int idx = rowOff + x * 4;
                    sum += Math.Abs(a[idx] - b[idx]);
                    sum += Math.Abs(a[idx + 1] - b[idx + 1]);
                    sum += Math.Abs(a[idx + 2] - b[idx + 2]);
                }
            }
            return sum / (float)(rows * cols * 3);
        }

        private static StitchRowSignature[] ComputeRowSignatures(byte[] bgra, int width, int height, int xStart, int xEnd)
        {
            var sigs = new StitchRowSignature[height];
            int span = Math.Max(12, xEnd - xStart);
            const int samplesPerBucket = 4;
            const int totalSamples = 12 * samplesPerBucket;
            float[] lv = new float[12];
            float[] ev = new float[12];

            for (int r = 0; r < height; r++)
            {
                int rowOff = r * width * 4;
                float gradSum = 0;
                float prevLuma = -1;

                for (int b = 0; b < 12; b++)
                {
                    float lAcc = 0;
                    float eAcc = 0;
                    for (int s = 0; s < samplesPerBucket; s++)
                    {
                        int sampleIdx = b * samplesPerBucket + s;
                        int x = xStart + (sampleIdx * span) / totalSamples;
                        int idx = rowOff + x * 4;
                        // BGRA order
                        float luma = 0.114f * bgra[idx] + 0.587f * bgra[idx + 1] + 0.299f * bgra[idx + 2];
                        lAcc += luma;
                        if (prevLuma >= 0)
                        {
                            float g = Math.Abs(luma - prevLuma);
                            eAcc += g;
                            gradSum += g;
                        }
                        prevLuma = luma;
                    }
                    lv[b] = lAcc / samplesPerBucket;
                    ev[b] = eAcc / samplesPerBucket;
                }

                sigs[r] = new StitchRowSignature
                {
                    L0 = lv[0], L1 = lv[1], L2 = lv[2], L3 = lv[3], L4 = lv[4], L5 = lv[5],
                    L6 = lv[6], L7 = lv[7], L8 = lv[8], L9 = lv[9], L10 = lv[10], L11 = lv[11],
                    E0 = ev[0], E1 = ev[1], E2 = ev[2], E3 = ev[3], E4 = ev[4], E5 = ev[5],
                    E6 = ev[6], E7 = ev[7], E8 = ev[8], E9 = ev[9], E10 = ev[10], E11 = ev[11],
                    GradEnergy = gradSum / Math.Max(1, totalSamples - 1)
                };
            }
            return sigs;
        }

        private static float CoarseOverlapScore(StitchRowSignature[] prev, StitchRowSignature[] curr, int dy, int overlap)
        {
            int probes = Math.Min(48, overlap);
            float weightedErr = 0;
            float weightSum = 0;
            for (int p = 0; p < probes; p++)
            {
                int k = (p * overlap) / probes;
                ref readonly var a = ref prev[dy + k];
                ref readonly var b = ref curr[k];
                float ld = Math.Abs(a.L0 - b.L0) + Math.Abs(a.L1 - b.L1) + Math.Abs(a.L2 - b.L2)
                    + Math.Abs(a.L3 - b.L3) + Math.Abs(a.L4 - b.L4) + Math.Abs(a.L5 - b.L5)
                    + Math.Abs(a.L6 - b.L6) + Math.Abs(a.L7 - b.L7) + Math.Abs(a.L8 - b.L8)
                    + Math.Abs(a.L9 - b.L9) + Math.Abs(a.L10 - b.L10) + Math.Abs(a.L11 - b.L11);
                float ed = Math.Abs(a.E0 - b.E0) + Math.Abs(a.E1 - b.E1) + Math.Abs(a.E2 - b.E2)
                    + Math.Abs(a.E3 - b.E3) + Math.Abs(a.E4 - b.E4) + Math.Abs(a.E5 - b.E5)
                    + Math.Abs(a.E6 - b.E6) + Math.Abs(a.E7 - b.E7) + Math.Abs(a.E8 - b.E8)
                    + Math.Abs(a.E9 - b.E9) + Math.Abs(a.E10 - b.E10) + Math.Abs(a.E11 - b.E11);
                float w = 1.0f + Math.Min(4.0f, 0.30f * (a.GradEnergy + b.GradEnergy) * 0.5f);
                weightedErr += ((ld / 12.0f) + 1.35f * (ed / 12.0f)) * w;
                weightSum += w;
            }
            return weightedErr / Math.Max(1.0f, weightSum);
        }

        private static (float Sad, float Ncc) Fine2DMetrics(byte[] prev, byte[] curr, int width, int dy, int overlap, int xStart, int xEnd)
        {
            int rows = Math.Min(40, overlap);
            const int cols = 56;
            int xSpan = Math.Max(1, xEnd - xStart);
            int sadSum = 0;
            double dot = 0;
            double pNormSq = 0;
            double cNormSq = 0;

            for (int r = 0; r < rows; r++)
            {
                int k = (r * overlap) / rows;
                int pRow = (dy + k) * width * 4;
                int cRow = k * width * 4;
                double prevPLuma = 0;
                double prevCLuma = 0;
                for (int c = 0; c < cols; c++)
                {
                    int x = xStart + (c * xSpan) / cols;
                    int pIdx = pRow + x * 4;
                    int cIdx = cRow + x * 4;
                    int pb = prev[pIdx], pg = prev[pIdx + 1], pr = prev[pIdx + 2];
                    int cb = curr[cIdx], cg = curr[cIdx + 1], cr = curr[cIdx + 2];
                    sadSum += Math.Abs(pb - cb) + Math.Abs(pg - cg) + Math.Abs(pr - cr);

                    double pLuma = 0.114 * pb + 0.587 * pg + 0.299 * pr;
                    double cLuma = 0.114 * cb + 0.587 * cg + 0.299 * cr;
                    if (c > 0)
                    {
                        double pHp = pLuma - prevPLuma;
                        double cHp = cLuma - prevCLuma;
                        dot += pHp * cHp;
                        pNormSq += pHp * pHp;
                        cNormSq += cHp * cHp;
                    }
                    prevPLuma = pLuma;
                    prevCLuma = cLuma;
                }
            }
            float sad = sadSum / (float)Math.Max(1, rows * cols * 3);
            double denom = Math.Sqrt(pNormSq * cNormSq);
            float ncc = (pNormSq > 6400.0 && cNormSq > 6400.0 && denom > 1e-6) ? (float)(dot / denom) : 0f;
            return (sad, ncc);
        }
    }
}
