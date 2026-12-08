using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Documents;
using System.Xml.Linq;
using Windows.Storage.Streams;
using Drawing = System.Drawing;
using Drawing2D = System.Drawing.Drawing2D;
using DrawingImaging = System.Drawing.Imaging;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Full-parity offline Windows PDF & Document conversion engine (1:1 macOS FileConversionEngine):
    /// - PDF -> PNG / JPG (multi-page via native Windows.Data.Pdf.PdfDocument, zero external binaries)
    /// - PDF -> TXT / Word DOCX (via UglyToad.PdfPig + pure C# OOXML writer, full CJK Unicode support)
    /// - DOCX / ODT / RTF / HTML / MD / TXT / CSV / JSON / XML -> PDF (A4 paginated via Edge headless + GDI+ fallback) / DOCX / HTML / RTF / TXT
    /// </summary>
    public static class DocumentToolsService
    {
        private static readonly Regex HtmlScriptStyleRegex = new(@"<(script|style)[^>]*>.*?</\1>", RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.Compiled);
        private static readonly Regex HtmlBlockBreakRegex = new(@"</?(?:p|div|br|li|tr|h[1-6]|blockquote|hr)[^>]*>", RegexOptions.IgnoreCase | RegexOptions.Compiled);
        private static readonly Regex HtmlTagRegex = new(@"<[^>]+>", RegexOptions.Compiled);

        // MARK: - PDF -> PNG / JPG (Native Windows.Data.Pdf)

        public static async Task<string> RenderPdfToImagesAsync(
            string pdfPath,
            string targetExt,
            string outputDirectory,
            Action<double, string>? progressCallback,
            CancellationToken ct)
        {
            string ext = targetExt.TrimStart('.').ToLowerInvariant();
            string stem = Path.GetFileNameWithoutExtension(pdfPath);

            byte[] pdfBytes = await File.ReadAllBytesAsync(pdfPath, ct);
            using var srcStream = new InMemoryRandomAccessStream();
            await srcStream.WriteAsync(pdfBytes.AsBuffer());
            srcStream.Seek(0);

            var pdfDoc = await Windows.Data.Pdf.PdfDocument.LoadFromStreamAsync(srcStream);
            uint pageCount = pdfDoc.PageCount;
            if (pageCount == 0)
            {
                throw new InvalidOperationException("PDF 文件没有可渲染的页面");
            }

            bool multiPage = pageCount > 1;
            string destDir = multiPage
                ? MakeUniqueDirectory(outputDirectory, $"{stem}_{ext.ToUpperInvariant()}页面")
                : outputDirectory;
            Directory.CreateDirectory(destDir);

            string singleOutPath = "";

            for (uint i = 0; i < pageCount; i++)
            {
                ct.ThrowIfCancellationRequested();
                double ratio = 0.08 + 0.88 * (i / (double)pageCount);
                progressCallback?.Invoke(ratio, $"正在渲染第 {i + 1} / {pageCount} 页…");

                using var page = pdfDoc.GetPage(i);
                uint targetW = (uint)Math.Clamp(page.Size.Width * 2.0, 1000, 2400);
                var opts = new Windows.Data.Pdf.PdfPageRenderOptions
                {
                    DestinationWidth = targetW,
                    BackgroundColor = Windows.UI.Color.FromArgb(255, 255, 255, 255)
                };

                using var renderStream = new InMemoryRandomAccessStream();
                await page.RenderToStreamAsync(renderStream, opts);
                renderStream.Seek(0);

                string outFile = multiPage
                    ? Path.Combine(destDir, $"第{i + 1:000}页.{ext}")
                    : ImageToolsService.MakeUniqueOutputPath(destDir, stem, ext);

                if (ext == "png")
                {
                    using var readStream = renderStream.AsStreamForRead();
                    await using var fs = File.Create(outFile);
                    await readStream.CopyToAsync(fs, ct);
                }
                else
                {
                    using var readStream = renderStream.AsStreamForRead();
                    using var bmp = new Drawing.Bitmap(readStream);
                    ImageToolsService.SaveBitmapWithFormat(bmp, outFile, ext, jpegQuality: 90);
                }

                if (!multiPage) singleOutPath = outFile;
            }

            return multiPage ? destDir : singleOutPath;
        }

        // MARK: - PDF -> TXT / DOCX (PdfPig)

        public static string ExtractPdfToText(string pdfPath, Action<double, string>? progressCallback, CancellationToken ct)
        {
            using var pdf = UglyToad.PdfPig.PdfDocument.Open(pdfPath);
            int total = pdf.NumberOfPages;
            var sb = new StringBuilder();
            int idx = 0;
            foreach (var page in pdf.GetPages())
            {
                ct.ThrowIfCancellationRequested();
                idx++;
                progressCallback?.Invoke(0.1 + 0.75 * (idx / (double)Math.Max(1, total)), $"正在提取第 {idx} / {total} 页文字…");
                string text = (page.Text ?? "").Trim();
                if (sb.Length > 0) sb.AppendLine().AppendLine();
                sb.Append(text);
            }
            return sb.ToString();
        }

        public static string ConvertPdfToTxt(string pdfPath, string outputDir, Action<double, string>? progressCallback, CancellationToken ct)
        {
            string stem = Path.GetFileNameWithoutExtension(pdfPath);
            string text = ExtractPdfToText(pdfPath, progressCallback, ct);
            string outPath = ImageToolsService.MakeUniqueOutputPath(outputDir, stem, "txt");
            File.WriteAllText(outPath, text, new UTF8Encoding(encoderShouldEmitUTF8Identifier: true));
            return outPath;
        }

        public static string ConvertPdfToDocx(string pdfPath, string outputDir, Action<double, string>? progressCallback, CancellationToken ct)
        {
            string stem = Path.GetFileNameWithoutExtension(pdfPath);
            string text = ExtractPdfToText(pdfPath, progressCallback, ct);
            progressCallback?.Invoke(0.90, "正在封装 Word (DOCX) 文档…");
            string outPath = ImageToolsService.MakeUniqueOutputPath(outputDir, stem, "docx");
            WriteDocxFromText(text, outPath);
            return outPath;
        }

        // MARK: - Document Readers (DOCX / ODT / RTF / HTML / MD / TXT)

        public static string ReadDocumentPlainText(string filePath)
        {
            string ext = Path.GetExtension(filePath).ToLowerInvariant();
            return ext switch
            {
                ".docx" => ReadDocxText(filePath),
                ".odt" => ReadOdtText(filePath),
                ".rtf" => ReadRtfText(filePath),
                ".html" or ".htm" => StripHtmlToText(ReadTextSmart(filePath)),
                ".doc" => TryReadLegacyDoc(filePath),
                _ => ReadTextSmart(filePath)
            };
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        private static extern int MultiByteToWideChar(
            uint codePage,
            uint dwFlags,
            byte[] lpMultiByteStr,
            int cbMultiByte,
            char[]? lpWideCharStr,
            int cchWideChar);

        private static string ReadTextSmart(string path)
        {
            byte[] bytes = File.ReadAllBytes(path);
            if (bytes.Length == 0) return "";

            // UTF-8 BOM
            if (bytes.Length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF)
                return Encoding.UTF8.GetString(bytes, 3, bytes.Length - 3);
            // UTF-16 LE / BE BOM
            if (bytes.Length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE)
                return Encoding.Unicode.GetString(bytes, 2, bytes.Length - 2);
            if (bytes.Length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF)
                return Encoding.BigEndianUnicode.GetString(bytes, 2, bytes.Length - 2);

            try
            {
                return new UTF8Encoding(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true).GetString(bytes);
            }
            catch
            {
                // Fallback to native Windows GB18030 (CP 54936) / GBK (CP 936) for legacy Chinese ANSI text files
                foreach (uint cp in new uint[] { 54936, 936 })
                {
                    try
                    {
                        int chars = MultiByteToWideChar(cp, 0, bytes, bytes.Length, null, 0);
                        if (chars > 0)
                        {
                            var buf = new char[chars];
                            int written = MultiByteToWideChar(cp, 0, bytes, bytes.Length, buf, chars);
                            if (written > 0) return new string(buf, 0, written);
                        }
                    }
                    catch { }
                }
                return Encoding.UTF8.GetString(bytes);
            }
        }

        private static string ReadDocxText(string docxPath)
        {
            using var archive = ZipFile.OpenRead(docxPath);
            var entry = archive.GetEntry("word/document.xml")
                ?? throw new InvalidOperationException("DOCX 文件结构损坏（缺少 word/document.xml）");

            using var stream = entry.Open();
            var doc = XDocument.Load(stream);
            XNamespace w = "http://schemas.openxmlformats.org/wordprocessingml/2006/main";

            var lines = new List<string>();
            foreach (var p in doc.Descendants(w + "p"))
            {
                var sb = new StringBuilder();
                foreach (var node in p.Descendants())
                {
                    if (node.Name == w + "t") sb.Append(node.Value);
                    else if (node.Name == w + "tab") sb.Append('\t');
                    else if (node.Name == w + "br" || node.Name == w + "cr") sb.AppendLine();
                }
                lines.Add(sb.ToString());
            }
            return string.Join(Environment.NewLine, lines);
        }

        private static string ReadOdtText(string odtPath)
        {
            using var archive = ZipFile.OpenRead(odtPath);
            var entry = archive.GetEntry("content.xml")
                ?? throw new InvalidOperationException("ODT 文件缺少 content.xml");

            using var stream = entry.Open();
            var doc = XDocument.Load(stream);
            XNamespace textNs = "urn:oasis:names:tc:opendocument:xmlns:text:1.0";

            var lines = new List<string>();
            foreach (var el in doc.Descendants())
            {
                if (el.Name == textNs + "p" || el.Name == textNs + "h")
                {
                    lines.Add(el.Value);
                }
            }
            return string.Join(Environment.NewLine, lines);
        }

        private static string ReadRtfText(string rtfPath)
        {
            string? extracted = null;
            try
            {
                var app = Application.Current;
                if (app != null)
                {
                    app.Dispatcher.Invoke(() =>
                    {
                        var flowDoc = new FlowDocument();
                        var range = new TextRange(flowDoc.ContentStart, flowDoc.ContentEnd);
                        using var fs = File.OpenRead(rtfPath);
                        range.Load(fs, DataFormats.Rtf);
                        extracted = range.Text;
                    });
                }
            }
            catch { }

            if (extracted != null) return extracted.TrimEnd('\r', '\n');

            // Fallback raw RTF strip
            string raw = ReadTextSmart(rtfPath);
            return Regex.Replace(raw, @"\\[a-zA-Z]+\d*\s?|[{}]", "").Trim();
        }

        private static string TryReadLegacyDoc(string docPath)
        {
            string? soffice = LocateLibreOffice();
            if (!string.IsNullOrEmpty(soffice))
            {
                string tmpDir = Path.Combine(Path.GetTempPath(), $"bn_doc_{Guid.NewGuid():N}");
                Directory.CreateDirectory(tmpDir);
                try
                {
                    var psi = new ProcessStartInfo(soffice, $"--headless --convert-to txt:Text --outdir \"{tmpDir}\" \"{docPath}\"")
                    {
                        UseShellExecute = false,
                        CreateNoWindow = true
                    };
                    using var p = Process.Start(psi);
                    p?.WaitForExit(15000);
                    string? txtFile = Directory.GetFiles(tmpDir, "*.txt").FirstOrDefault();
                    if (txtFile != null) return ReadTextSmart(txtFile);
                }
                finally
                {
                    try { Directory.Delete(tmpDir, true); } catch { }
                }
            }
            throw new InvalidOperationException("旧版二进制 .doc 格式需要先在 Word / WPS 中另存为 .docx 后再转换（或安装 LibreOffice）");
        }

        private static string StripHtmlToText(string html)
        {
            string s = HtmlScriptStyleRegex.Replace(html, "");
            s = HtmlBlockBreakRegex.Replace(s, "\n");
            s = HtmlTagRegex.Replace(s, "");
            s = WebUtility.HtmlDecode(s);
            s = Regex.Replace(s, @"\n{3,}", "\n\n");
            return s.Trim();
        }

        // MARK: - Document Writers (PDF / DOCX / HTML / RTF / TXT)

        public static void WriteDocxFromText(string text, string outputPath)
        {
            string? dir = Path.GetDirectoryName(outputPath);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);

            var lines = (text ?? "").Replace("\r\n", "\n").Split('\n');
            var bodyXml = new StringBuilder();
            foreach (string line in lines)
            {
                string escaped = EscapeXml(line);
                bodyXml.Append("<w:p><w:r><w:rPr><w:rFonts w:ascii=\"Microsoft YaHei\" w:hAnsi=\"Microsoft YaHei\" w:eastAsia=\"Microsoft YaHei\"/><w:sz w:val=\"22\"/></w:rPr><w:t xml:space=\"preserve\">")
                       .Append(escaped)
                       .Append("</w:t></w:r></w:p>");
            }

            string contentTypes =
                "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>" +
                "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">" +
                "<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>" +
                "<Default Extension=\"xml\" ContentType=\"application/xml\"/>" +
                "<Override PartName=\"/word/document.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml\"/>" +
                "</Types>";

            string rootRels =
                "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>" +
                "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">" +
                "<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"word/document.xml\"/>" +
                "</Relationships>";

            string docXml =
                "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>" +
                "<w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\">" +
                "<w:body>" + bodyXml +
                "<w:sectPr><w:pgSz w:w=\"11906\" w:h=\"16838\"/><w:pgMar w:top=\"1440\" w:right=\"1440\" w:bottom=\"1440\" w:left=\"1440\"/></w:sectPr>" +
                "</w:body></w:document>";

            if (File.Exists(outputPath)) File.Delete(outputPath);
            using var zip = ZipFile.Open(outputPath, ZipArchiveMode.Create);
            WriteZipEntry(zip, "[Content_Types].xml", contentTypes);
            WriteZipEntry(zip, "_rels/.rels", rootRels);
            WriteZipEntry(zip, "word/document.xml", docXml);
        }

        public static void WriteRtfFromText(string text, string outputPath)
        {
            var sb = new StringBuilder();
            sb.Append(@"{\rtf1\ansi\ansicpg936\deff0{\fonttbl{\f0\fnil\fcharset134 Microsoft YaHei;}}\viewkind4\uc1\pard\f0\fs22 ");
            string normalized = (text ?? "").Replace("\r\n", "\n");
            foreach (char c in normalized)
            {
                if (c == '\n') sb.Append(@"\par ").AppendLine();
                else if (c == '\\') sb.Append(@"\\");
                else if (c == '{') sb.Append(@"\{");
                else if (c == '}') sb.Append(@"\}");
                else if (c == '\t') sb.Append(@"\tab ");
                else if (c < 128) sb.Append(c);
                else sb.Append($@"\u{(short)c}?");
            }
            sb.Append('}');
            File.WriteAllText(outputPath, sb.ToString(), Encoding.ASCII);
        }

        public static string BuildStyledHtml(string title, string sourcePath, string plainText)
        {
            string ext = Path.GetExtension(sourcePath).ToLowerInvariant();
            if (ext == ".html" || ext == ".htm")
            {
                return ReadTextSmart(sourcePath);
            }

            var body = new StringBuilder();
            bool isMd = ext == ".md" || ext == ".markdown";
            var lines = (plainText ?? "").Replace("\r\n", "\n").Split('\n');
            bool inCode = false;

            foreach (string rawLine in lines)
            {
                if (isMd && rawLine.TrimStart().StartsWith("```"))
                {
                    body.Append(inCode ? "</code></pre>\n" : "<pre><code>\n");
                    inCode = !inCode;
                    continue;
                }
                if (inCode)
                {
                    body.Append(WebUtility.HtmlEncode(rawLine)).Append('\n');
                    continue;
                }

                if (isMd && rawLine.StartsWith("### "))
                    body.Append("<h3>").Append(FormatInlineMd(rawLine.Substring(4))).Append("</h3>\n");
                else if (isMd && rawLine.StartsWith("## "))
                    body.Append("<h2>").Append(FormatInlineMd(rawLine.Substring(3))).Append("</h2>\n");
                else if (isMd && rawLine.StartsWith("# "))
                    body.Append("<h1>").Append(FormatInlineMd(rawLine.Substring(2))).Append("</h1>\n");
                else if (isMd && (rawLine.StartsWith("- ") || rawLine.StartsWith("* ")))
                    body.Append("<p style=\"padding-left:16px;margin:4px 0;\">• ").Append(FormatInlineMd(rawLine.Substring(2))).Append("</p>\n");
                else if (string.IsNullOrWhiteSpace(rawLine))
                    body.Append("<div style=\"height:10px\"></div>\n");
                else
                    body.Append("<p>").Append(isMd ? FormatInlineMd(rawLine) : WebUtility.HtmlEncode(rawLine)).Append("</p>\n");
            }
            if (inCode) body.Append("</code></pre>\n");

            return "<!doctype html><html><head><meta charset=\"utf-8\">" +
                   $"<title>{WebUtility.HtmlEncode(title)}</title>" +
                   "<style>@page{size:A4;margin:18mm 16mm;}body{font-family:'Microsoft YaHei UI','PingFang SC',system-ui,sans-serif;max-width:780px;margin:28px auto;padding:0 18px;line-height:1.72;color:#18181b;font-size:14px;}h1{font-size:22px;border-bottom:1px solid #e4e4e7;padding-bottom:6px;}h2{font-size:18px;margin-top:20px;}h3{font-size:15px;}p{margin:6px 0;white-space:pre-wrap;word-break:break-word;}pre{background:#f4f4f5;padding:12px;border-radius:8px;overflow:auto;font-size:12.5px;}code{font-family:Consolas,monospace;background:#f4f4f5;padding:1px 4px;border-radius:4px;}pre code{background:none;padding:0;}</style>" +
                   $"</head><body>{body}</body></html>";
        }

        public static async Task<string> ConvertDocumentToPdfAsync(
            string sourcePath,
            string outputDir,
            Action<double, string>? progressCallback,
            CancellationToken ct)
        {
            string stem = Path.GetFileNameWithoutExtension(sourcePath);
            string outPdf = ImageToolsService.MakeUniqueOutputPath(outputDir, stem, "pdf");

            // Fast native fidelity path for DOCX/DOC/ODT/RTF if LibreOffice is installed
            string ext = Path.GetExtension(sourcePath).ToLowerInvariant();
            if ((ext == ".doc" || ext == ".docx" || ext == ".odt" || ext == ".rtf") && !string.IsNullOrEmpty(LocateLibreOffice()))
            {
                progressCallback?.Invoke(0.25, "正在通过 LibreOffice 生成排版 PDF…");
                if (await TryLibreOfficeToPdfAsync(sourcePath, outPdf, ct))
                    return outPdf;
            }

            progressCallback?.Invoke(0.20, "正在解析文档内容…");
            string plainText = ReadDocumentPlainText(sourcePath);
            string html = BuildStyledHtml(stem, sourcePath, plainText);

            // Strategy A: Built-in Microsoft Edge headless PDF printer (selectable vector text + crisp A4 Chinese layout!)
            string? edge = LocateEdgeBrowser();
            if (!string.IsNullOrEmpty(edge))
            {
                progressCallback?.Invoke(0.55, "正在生成 A4 矢量排版 PDF…");
                string tmpHtml = Path.Combine(Path.GetTempPath(), $"bn_pdf_{Guid.NewGuid():N}.html");
                string tmpProfile = Path.Combine(Path.GetTempPath(), $"bn_edge_{Guid.NewGuid():N}");
                try
                {
                    Directory.CreateDirectory(tmpProfile);
                    await File.WriteAllTextAsync(tmpHtml, html, Encoding.UTF8, ct);
                    string fileUri = new Uri(tmpHtml).AbsoluteUri;
                    var psi = new ProcessStartInfo(edge,
                        $"--headless=new --disable-gpu --no-first-run --no-default-browser-check --user-data-dir=\"{tmpProfile}\" --no-pdf-header-footer --print-to-pdf=\"{outPdf}\" \"{fileUri}\"")
                    {
                        UseShellExecute = false,
                        CreateNoWindow = true,
                        RedirectStandardError = false,
                        RedirectStandardOutput = false
                    };
                    using var proc = Process.Start(psi);
                    if (proc != null)
                    {
                        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                        timeoutCts.CancelAfter(TimeSpan.FromSeconds(30));
                        using var reg = timeoutCts.Token.Register(() => { try { if (!proc.HasExited) proc.Kill(true); } catch { } });
                        try { await proc.WaitForExitAsync(timeoutCts.Token); }
                        catch (OperationCanceledException) when (!ct.IsCancellationRequested) { }
                        if (File.Exists(outPdf) && new FileInfo(outPdf).Length > 500)
                        {
                            return outPdf;
                        }
                    }
                }
                catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
                catch { }
                finally
                {
                    try { if (File.Exists(tmpHtml)) File.Delete(tmpHtml); } catch { }
                    try { if (Directory.Exists(tmpProfile)) Directory.Delete(tmpProfile, true); } catch { }
                }
            }

            // Strategy B: 100% offline GDI+ A4 page rasterizer -> PDF 1.4 (runs off UI thread, never fails)
            progressCallback?.Invoke(0.65, "正在进行离线 A4 分页渲染…");
            await Task.Run(() => RenderPlainTextToPdfFallbackAsync(plainText, outPdf, ct), ct);
            return outPdf;
        }

        private static async Task RenderPlainTextToPdfFallbackAsync(string text, string outPdf, CancellationToken ct)
        {
            const int pageW = 1240; // A4 @ 150dpi
            const int pageH = 1754;
            const int marginX = 96;
            const int marginY = 104;
            const int lineHeight = 36;
            int usableW = pageW - marginX * 2;
            int maxLinesPerPage = (pageH - marginY * 2) / lineHeight;

            var tempPages = new List<string>();
            try
            {
                using var font = new Drawing.Font("Microsoft YaHei UI", 16f, Drawing.FontStyle.Regular, Drawing.GraphicsUnit.Pixel);
                var wrappedLines = new List<string>();

                using (var measureBmp = new Drawing.Bitmap(10, 10))
                using (var g = Drawing.Graphics.FromImage(measureBmp))
                {
                    foreach (string para in (text ?? "").Replace("\r\n", "\n").Split('\n'))
                    {
                        if (string.IsNullOrEmpty(para))
                        {
                            wrappedLines.Add("");
                            continue;
                        }
                        var cur = new StringBuilder();
                        foreach (char ch in para)
                        {
                            cur.Append(ch);
                            if (g.MeasureString(cur.ToString(), font).Width > usableW && cur.Length > 1)
                            {
                                cur.Length -= 1;
                                wrappedLines.Add(cur.ToString());
                                cur.Clear();
                                cur.Append(ch);
                            }
                        }
                        if (cur.Length > 0) wrappedLines.Add(cur.ToString());
                    }
                }

                if (wrappedLines.Count == 0) wrappedLines.Add(" ");

                int totalPages = (int)Math.Ceiling(wrappedLines.Count / (double)maxLinesPerPage);
                for (int p = 0; p < totalPages; p++)
                {
                    ct.ThrowIfCancellationRequested();
                    using var bmp = new Drawing.Bitmap(pageW, pageH, DrawingImaging.PixelFormat.Format24bppRgb);
                    using (var g = Drawing.Graphics.FromImage(bmp))
                    {
                        g.Clear(Drawing.Color.White);
                        g.TextRenderingHint = Drawing.Text.TextRenderingHint.AntiAliasGridFit;
                        g.SmoothingMode = Drawing2D.SmoothingMode.HighQuality;
                        int start = p * maxLinesPerPage;
                        int end = Math.Min(wrappedLines.Count, start + maxLinesPerPage);
                        for (int i = start; i < end; i++)
                        {
                            float y = marginY + (i - start) * lineHeight;
                            g.DrawString(wrappedLines[i], font, Drawing.Brushes.Black, marginX, y);
                        }
                    }
                    string tmpPng = Path.Combine(Path.GetTempPath(), $"bn_a4_{Guid.NewGuid():N}.png");
                    bmp.Save(tmpPng, DrawingImaging.ImageFormat.Png);
                    tempPages.Add(tmpPng);
                }

                await ImageToolsService.MergeImagesToPdfAsync(tempPages, outPdf);
            }
            finally
            {
                foreach (string p in tempPages)
                {
                    try { if (File.Exists(p)) File.Delete(p); } catch { }
                }
            }
        }

        private static async Task<bool> TryLibreOfficeToPdfAsync(string sourcePath, string targetPdfPath, CancellationToken ct)
        {
            string? soffice = LocateLibreOffice();
            if (string.IsNullOrEmpty(soffice)) return false;

            string tmpDir = Path.Combine(Path.GetTempPath(), $"bn_lo_{Guid.NewGuid():N}");
            Directory.CreateDirectory(tmpDir);
            try
            {
                var psi = new ProcessStartInfo(soffice, $"--headless --convert-to pdf --outdir \"{tmpDir}\" \"{sourcePath}\"")
                {
                    UseShellExecute = false,
                    CreateNoWindow = true
                };
                using var proc = Process.Start(psi);
                if (proc == null) return false;
                using var reg = ct.Register(() => { try { if (!proc.HasExited) proc.Kill(true); } catch { } });
                await proc.WaitForExitAsync(ct);

                string? produced = Directory.GetFiles(tmpDir, "*.pdf").FirstOrDefault();
                if (!string.IsNullOrEmpty(produced) && File.Exists(produced))
                {
                    File.Copy(produced, targetPdfPath, overwrite: true);
                    return true;
                }
            }
            catch (OperationCanceledException) { throw; }
            catch { }
            finally
            {
                try { Directory.Delete(tmpDir, true); } catch { }
            }
            return false;
        }

        private static string? LocateEdgeBrowser()
        {
            string[] candidates =
            {
                @"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
                @"C:\Program Files\Microsoft\Edge\Application\msedge.exe",
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"Microsoft\Edge\Application\msedge.exe")
            };
            return candidates.FirstOrDefault(File.Exists);
        }

        private static string? LocateLibreOffice()
        {
            string[] candidates =
            {
                @"C:\Program Files\LibreOffice\program\soffice.exe",
                @"C:\Program Files (x86)\LibreOffice\program\soffice.exe"
            };
            return candidates.FirstOrDefault(File.Exists);
        }

        private static string FormatInlineMd(string line)
        {
            string s = WebUtility.HtmlEncode(line);
            s = Regex.Replace(s, @"\*\*(.+?)\*\*", "<strong>$1</strong>");
            s = Regex.Replace(s, @"`([^`]+)`", "<code>$1</code>");
            return s;
        }

        private static string EscapeXml(string s)
        {
            if (string.IsNullOrEmpty(s)) return "";
            var sb = new StringBuilder(s.Length);
            foreach (char c in s)
            {
                // Strip illegal XML 1.0 control characters (keeps tab 0x09, LF 0x0A, CR 0x0D)
                if ((c < 0x20 && c != '\t' && c != '\n' && c != '\r') ||
                    (c >= 0xD800 && c <= 0xDFFF && !char.IsSurrogate(c)) ||
                    c == 0xFFFE || c == 0xFFFF)
                {
                    continue;
                }
                switch (c)
                {
                    case '&': sb.Append("&amp;"); break;
                    case '<': sb.Append("&lt;"); break;
                    case '>': sb.Append("&gt;"); break;
                    case '"': sb.Append("&quot;"); break;
                    case '\'': sb.Append("&apos;"); break;
                    default: sb.Append(c); break;
                }
            }
            return sb.ToString();
        }

        private static void WriteZipEntry(ZipArchive zip, string path, string content)
        {
            var entry = zip.CreateEntry(path, CompressionLevel.Optimal);
            using var writer = new StreamWriter(entry.Open(), new UTF8Encoding(false));
            writer.Write(content);
        }

        public static string MakeUniqueDirectory(string parentDir, string baseName)
        {
            string candidate = Path.Combine(parentDir, baseName);
            int i = 1;
            while (Directory.Exists(candidate))
            {
                candidate = Path.Combine(parentDir, $"{baseName} ({i})");
                i++;
            }
            Directory.CreateDirectory(candidate);
            return candidate;
        }
    }
}
