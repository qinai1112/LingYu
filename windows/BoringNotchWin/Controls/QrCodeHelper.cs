using System;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using QRCoder;

namespace BoringNotchWin.Controls
{
    public static class QrCodeHelper
    {
        public static BitmapSource? GenerateQrBitmap(string content, int pixelsPerModule = 6)
        {
            if (string.IsNullOrWhiteSpace(content)) return null;
            try
            {
                using var generator = new QRCodeGenerator();
                using var data = generator.CreateQrCode(content, QRCodeGenerator.ECCLevel.M);
                var matrix = data.ModuleMatrix;
                int moduleCount = matrix.Count;
                int size = moduleCount * pixelsPerModule;
                int stride = size * 4;
                byte[] pixels = new byte[size * stride];

                // Fill pure white background
                Array.Fill(pixels, (byte)255);

                for (int row = 0; row < moduleCount; row++)
                {
                    var rowBits = matrix[row];
                    for (int col = 0; col < moduleCount; col++)
                    {
                        if (!rowBits[col]) continue;
                        int startY = row * pixelsPerModule;
                        int startX = col * pixelsPerModule;
                        for (int dy = 0; dy < pixelsPerModule; dy++)
                        {
                            int yOff = (startY + dy) * stride;
                            for (int dx = 0; dx < pixelsPerModule; dx++)
                            {
                                int idx = yOff + (startX + dx) * 4;
                                pixels[idx + 0] = 14;  // B
                                pixels[idx + 1] = 14;  // G
                                pixels[idx + 2] = 18;  // R
                                pixels[idx + 3] = 255; // A
                            }
                        }
                    }
                }

                var bmp = BitmapSource.Create(
                    size, size, 96, 96,
                    PixelFormats.Bgra32,
                    null,
                    pixels,
                    stride);
                bmp.Freeze();
                return bmp;
            }
            catch
            {
                return null;
            }
        }
    }
}
