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
        Misaligned,
        ReachedLimit
    }

    internal struct StitchRowSignature
    {
        public float B0, B1, B2, B3, B4, B5, B6, B7;
        public float GradEnergy;
    }

    /// <summary>
    /// High-precision vertical image stitcher with automatic sticky header/footer anti-ghosting,
    /// scrollbar margin exclusion, 8-bucket row fingerprint coarse search, and 2D RGB SAD verification.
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

        private bool _stickyAnalyzed;
        private readonly List<(int Height, byte[] Bgra)> _strips = new();
        private byte[] _lastFullFrameBgra = Array.Empty<byte>();
        private byte[] _lastBodyBgra = Array.Empty<byte>();
        private StitchRowSignature[] _lastBodySignatures = Array.Empty<StitchRowSignature>();
        private int _xStart;
        private int _xEnd;

        public int EstimatedOutputHeight => TotalBodyHeight + (_stickyAnalyzed ? StickyBottom : 0);

        public StitchStepOutcome AppendFrame(Drawing.Bitmap bitmap)
        {
            byte[]? bgra = ExtractBgra32(bitmap, out int w, out int h);
            if (bgra == null || w < 32 || h < 32)
            {
                return StitchStepOutcome.Misaligned;
            }

            if (FrameCount == 0)
            {
                Width = w;
                FrameHeight = h;
                _xStart = Math.Max(0, (int)(w * 0.06));
                _xEnd = Math.Min(w, (int)(w * 0.92));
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
                Math.Max(0, (int)(h * 0.10)),
                Math.Min(h, (int)(h * 0.90)));
            if (wholeDiff < 1.25f)
            {
                UnchangedStreak++;
                return StitchStepOutcome.Identical;
            }
            UnchangedStreak = 0;

            // 2. Sticky top/bottom bar auto-detection on first scroll delta
            if (!_stickyAnalyzed)
            {
                DetectStickyBars(_lastFullFrameBgra, bgra);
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
                _lastBodyBgra = SliceRows(_lastFullFrameBgra, Width, StickyTop, initBodyH);
                _lastBodySignatures = ComputeRowSignatures(_lastBodyBgra, Width, initBodyH, _xStart, _xEnd);
            }

            int bodyH = FrameHeight - StickyTop - StickyBottom;
            if (bodyH < 32) return StitchStepOutcome.Misaligned;

            byte[] currBodyBgra = SliceRows(bgra, Width, StickyTop, bodyH);
            var currSigs = ComputeRowSignatures(currBodyBgra, Width, bodyH, _xStart, _xEnd);

            // 3. Coarse-to-fine overlap alignment
            int minOverlap = Math.Max(24, bodyH / 8);
            const int minShift = 6;
            int maxShift = bodyH - minOverlap;
            if (maxShift < minShift) return StitchStepOutcome.Misaligned;

            var candidates = new List<(int Dy, float Score)>(8);
            for (int dy = minShift; dy <= maxShift; dy++)
            {
                int ov = bodyH - dy;
                float score = CoarseOverlapScore(_lastBodySignatures, currSigs, dy, ov);
                if (candidates.Count < 6)
                {
                    candidates.Add((dy, score));
                    candidates.Sort((a, b) => a.Score.CompareTo(b.Score));
                }
                else if (score < candidates[^1].Score)
                {
                    int nearIdx = candidates.FindIndex(c => Math.Abs(c.Dy - dy) < 5);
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
            var tested = new HashSet<int>();

            int checkCount = Math.Min(4, candidates.Count);
            for (int i = 0; i < checkCount; i++)
            {
                int lo = Math.Max(minShift, candidates[i].Dy - 2);
                int hi = Math.Min(maxShift, candidates[i].Dy + 2);
                for (int dy = lo; dy <= hi; dy++)
                {
                    if (!tested.Add(dy)) continue;
                    int ov = bodyH - dy;
                    float sad = Fine2DSad(_lastBodyBgra, currBodyBgra, Width, dy, ov, _xStart, _xEnd);
                    if (sad < bestSad)
                    {
                        bestSad = sad;
                        bestDy = dy;
                    }
                }
            }

            if (bestDy < minShift) return StitchStepOutcome.Misaligned;

            int overlapH = bodyH - bestDy;
            float threshold = (overlapH >= bodyH / 3) ? 19.5f : 14.5f;
            if (bestSad > threshold) return StitchStepOutcome.Misaligned;

            int remainingAllowed = MaxOutputHeight - StickyBottom - TotalBodyHeight;
            if (remainingAllowed <= 0) return StitchStepOutcome.ReachedLimit;

            int rowsToAdd = Math.Min(bestDy, remainingAllowed);
            int srcStartRow = bodyH - bestDy;
            byte[] newSlice = SliceRows(currBodyBgra, Width, srcStartRow, rowsToAdd);
            _strips.Add((rowsToAdd, newSlice));
            TotalBodyHeight += rowsToAdd;
            FrameCount++;

            _lastFullFrameBgra = bgra;
            _lastBodyBgra = currBodyBgra;
            _lastBodySignatures = currSigs;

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

        private void DetectStickyBars(byte[] frame0, byte[] frame1)
        {
            int maxTop = Math.Min(320, (int)(FrameHeight * 0.35));
            int maxBottom = Math.Min(240, (int)(FrameHeight * 0.25));

            int top = 0;
            while (top < maxTop)
            {
                if (RowMeanDiff(frame0, frame1, Width, top, _xStart, _xEnd) < 2.6f) top++;
                else break;
            }
            if (top < 8) top = 0;

            int bottom = 0;
            while (bottom < maxBottom)
            {
                int row = FrameHeight - 1 - bottom;
                if (RowMeanDiff(frame0, frame1, Width, row, _xStart, _xEnd) < 2.6f) bottom++;
                else break;
            }
            if (bottom < 8) bottom = 0;

            int remaining = FrameHeight - top - bottom;
            if (remaining < Math.Max(48, FrameHeight / 3))
            {
                StickyTop = 0;
                StickyBottom = 0;
            }
            else
            {
                StickyTop = top;
                StickyBottom = bottom;
            }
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
            int span = Math.Max(8, xEnd - xStart);
            const int samplesPerBucket = 6;
            const int totalSamples = 8 * samplesPerBucket;
            float[] bv = new float[8];

            for (int r = 0; r < height; r++)
            {
                int rowOff = r * width * 4;
                float gradSum = 0;
                float prevLuma = -1;

                for (int b = 0; b < 8; b++)
                {
                    float acc = 0;
                    for (int s = 0; s < samplesPerBucket; s++)
                    {
                        int sampleIdx = b * samplesPerBucket + s;
                        int x = xStart + (sampleIdx * span) / totalSamples;
                        int idx = rowOff + x * 4;
                        // BGRA order
                        float luma = 0.114f * bgra[idx] + 0.587f * bgra[idx + 1] + 0.299f * bgra[idx + 2];
                        acc += luma;
                        if (prevLuma >= 0) gradSum += Math.Abs(luma - prevLuma);
                        prevLuma = luma;
                    }
                    bv[b] = acc / samplesPerBucket;
                }

                sigs[r] = new StitchRowSignature
                {
                    B0 = bv[0], B1 = bv[1], B2 = bv[2], B3 = bv[3],
                    B4 = bv[4], B5 = bv[5], B6 = bv[6], B7 = bv[7],
                    GradEnergy = gradSum / Math.Max(1, totalSamples - 1)
                };
            }
            return sigs;
        }

        private static float CoarseOverlapScore(StitchRowSignature[] prev, StitchRowSignature[] curr, int dy, int overlap)
        {
            int probes = Math.Min(24, overlap);
            float total = 0;
            for (int p = 0; p < probes; p++)
            {
                int k = (p * overlap) / probes;
                ref readonly var a = ref prev[dy + k];
                ref readonly var b = ref curr[k];
                float bd = Math.Abs(a.B0 - b.B0) + Math.Abs(a.B1 - b.B1)
                    + Math.Abs(a.B2 - b.B2) + Math.Abs(a.B3 - b.B3)
                    + Math.Abs(a.B4 - b.B4) + Math.Abs(a.B5 - b.B5)
                    + Math.Abs(a.B6 - b.B6) + Math.Abs(a.B7 - b.B7);
                total += (bd / 8.0f) + 0.45f * Math.Abs(a.GradEnergy - b.GradEnergy);
            }
            return total / Math.Max(1, probes);
        }

        private static float Fine2DSad(byte[] prev, byte[] curr, int width, int dy, int overlap, int xStart, int xEnd)
        {
            int rows = Math.Min(28, overlap);
            const int cols = 44;
            int xSpan = Math.Max(1, xEnd - xStart);
            int sum = 0;
            for (int r = 0; r < rows; r++)
            {
                int k = (r * overlap) / rows;
                int pRow = (dy + k) * width * 4;
                int cRow = k * width * 4;
                for (int c = 0; c < cols; c++)
                {
                    int x = xStart + (c * xSpan) / cols;
                    int pIdx = pRow + x * 4;
                    int cIdx = cRow + x * 4;
                    sum += Math.Abs(prev[pIdx] - curr[cIdx]);
                    sum += Math.Abs(prev[pIdx + 1] - curr[cIdx + 1]);
                    sum += Math.Abs(prev[pIdx + 2] - curr[cIdx + 2]);
                }
            }
            return sum / (float)Math.Max(1, rows * cols * 3);
        }
    }
}
