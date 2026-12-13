using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text.Json;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    public sealed class UnitDef
    {
        public string Code { get; init; } = "";
        public string Name { get; init; } = "";
        public double ToBaseFactor { get; init; } = 1.0;
    }

    public sealed class CalculatorService
    {
        private static readonly JsonSerializerOptions JsonOpts = new() { WriteIndented = false };
        private static readonly string StorePath = Path.Combine(AppPaths.LocalDataDir, "calculator_history.json");

        public static readonly Dictionary<string, UnitDef[]> UnitCategories = new()
        {
            ["长度"] = new[]
            {
                new UnitDef { Code = "m", Name = "米 (m)", ToBaseFactor = 1.0 },
                new UnitDef { Code = "km", Name = "千米 (km)", ToBaseFactor = 1000.0 },
                new UnitDef { Code = "cm", Name = "厘米 (cm)", ToBaseFactor = 0.01 },
                new UnitDef { Code = "mm", Name = "毫米 (mm)", ToBaseFactor = 0.001 },
                new UnitDef { Code = "in", Name = "英寸 (in)", ToBaseFactor = 0.0254 },
                new UnitDef { Code = "ft", Name = "英尺 (ft)", ToBaseFactor = 0.3048 },
                new UnitDef { Code = "mi", Name = "英里 (mi)", ToBaseFactor = 1609.344 }
            },
            ["重量"] = new[]
            {
                new UnitDef { Code = "kg", Name = "千克 (kg)", ToBaseFactor = 1.0 },
                new UnitDef { Code = "g", Name = "克 (g)", ToBaseFactor = 0.001 },
                new UnitDef { Code = "jin", Name = "斤", ToBaseFactor = 0.5 },
                new UnitDef { Code = "lb", Name = "磅 (lb)", ToBaseFactor = 0.45359237 },
                new UnitDef { Code = "oz", Name = "盎司 (oz)", ToBaseFactor = 0.02834952 },
                new UnitDef { Code = "t", Name = "吨 (t)", ToBaseFactor = 1000.0 }
            },
            ["温度"] = new[]
            {
                new UnitDef { Code = "C", Name = "摄氏 (°C)", ToBaseFactor = 1.0 },
                new UnitDef { Code = "F", Name = "华氏 (°F)", ToBaseFactor = 1.0 },
                new UnitDef { Code = "K", Name = "开尔文 (K)", ToBaseFactor = 1.0 }
            },
            ["数据"] = new[]
            {
                new UnitDef { Code = "B", Name = "字节 (B)", ToBaseFactor = 1.0 },
                new UnitDef { Code = "KB", Name = "KB", ToBaseFactor = 1024.0 },
                new UnitDef { Code = "MB", Name = "MB", ToBaseFactor = 1048576.0 },
                new UnitDef { Code = "GB", Name = "GB", ToBaseFactor = 1073741824.0 },
                new UnitDef { Code = "TB", Name = "TB", ToBaseFactor = 1099511627776.0 }
            },
            ["网速"] = new[]
            {
                new UnitDef { Code = "Mbps", Name = "Mbps (带宽)", ToBaseFactor = 1.0 },
                new UnitDef { Code = "MB/s", Name = "MB/s (下载)", ToBaseFactor = 8.0 },
                new UnitDef { Code = "KB/s", Name = "KB/s", ToBaseFactor = 8.0 / 1024.0 },
                new UnitDef { Code = "Gbps", Name = "Gbps", ToBaseFactor = 1000.0 }
            },
            ["面积"] = new[]
            {
                new UnitDef { Code = "m2", Name = "平方米 (m²)", ToBaseFactor = 1.0 },
                new UnitDef { Code = "km2", Name = "平方千米", ToBaseFactor = 1_000_000.0 },
                new UnitDef { Code = "mu", Name = "亩", ToBaseFactor = 666.6666667 },
                new UnitDef { Code = "ft2", Name = "平方英尺", ToBaseFactor = 0.09290304 }
            },
            ["时间"] = new[]
            {
                new UnitDef { Code = "s", Name = "秒 (s)", ToBaseFactor = 1.0 },
                new UnitDef { Code = "min", Name = "分钟 (min)", ToBaseFactor = 60.0 },
                new UnitDef { Code = "h", Name = "小时 (h)", ToBaseFactor = 3600.0 },
                new UnitDef { Code = "d", Name = "天 (d)", ToBaseFactor = 86400.0 }
            },
            ["汇率"] = new[]
            {
                new UnitDef { Code = "CNY", Name = "人民币 (CNY)", ToBaseFactor = 1.0 },
                new UnitDef { Code = "USD", Name = "美元 (USD)", ToBaseFactor = 7.25 },
                new UnitDef { Code = "EUR", Name = "欧元 (EUR)", ToBaseFactor = 7.85 },
                new UnitDef { Code = "JPY", Name = "日元 (JPY)", ToBaseFactor = 0.048 },
                new UnitDef { Code = "HKD", Name = "港币 (HKD)", ToBaseFactor = 0.93 },
                new UnitDef { Code = "GBP", Name = "英镑 (GBP)", ToBaseFactor = 9.20 }
            }
        };

        public static CalculatorService Shared { get; } = new CalculatorService();

        public List<CalcHistoryItem> History { get; } = new();

        private CalculatorService()
        {
            LoadHistoryFromDisk();
        }

        public bool TryEvaluate(string rawExpression, out string formattedResult, out string error)
        {
            formattedResult = "";
            error = "";
            if (string.IsNullOrWhiteSpace(rawExpression))
                return false;

            string expr = rawExpression
                .Replace("×", "*")
                .Replace("÷", "/")
                .Replace("（", "(")
                .Replace("）", ")")
                .Replace("，", "")
                .Replace(",", "")
                .Trim();

            try
            {
                var parser = new ExpressionParser(expr);
                double val = parser.Parse();
                if (double.IsNaN(val) || double.IsInfinity(val))
                {
                    error = "结果超出范围";
                    return false;
                }
                formattedResult = FormatNumber(val);
                return true;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return false;
            }
        }

        public void RecordHistory(string expr, string result)
        {
            if (string.IsNullOrWhiteSpace(expr) || string.IsNullOrWhiteSpace(result)) return;
            History.Insert(0, new CalcHistoryItem { Expression = expr.Trim(), Result = result, Timestamp = DateTime.Now });
            if (History.Count > 20) History.RemoveRange(20, History.Count - 20);
            SaveHistoryToDisk();
        }

        public void ClearHistory()
        {
            if (History.Count == 0) return;
            History.Clear();
            SaveHistoryToDisk();
        }

        private void LoadHistoryFromDisk()
        {
            try
            {
                if (!File.Exists(StorePath)) return;
                string json = File.ReadAllText(StorePath);
                var items = JsonSerializer.Deserialize<List<CalcHistoryItem>>(json, JsonOpts);
                if (items == null || items.Count == 0) return;
                History.AddRange(items.Where(x => !string.IsNullOrWhiteSpace(x.Expression) && !string.IsNullOrWhiteSpace(x.Result)).Take(20));
            }
            catch { }
        }

        private void SaveHistoryToDisk()
        {
            try
            {
                Directory.CreateDirectory(AppPaths.LocalDataDir);
                string tmp = StorePath + ".tmp";
                File.WriteAllText(tmp, JsonSerializer.Serialize(History, JsonOpts));
                File.Move(tmp, StorePath, overwrite: true);
            }
            catch { }
        }

        public static double ConvertUnit(string category, double value, UnitDef from, UnitDef to)
        {
            if (category == "温度")
            {
                double celsius = from.Code switch
                {
                    "F" => (value - 32.0) * 5.0 / 9.0,
                    "K" => value - 273.15,
                    _ => value
                };
                return to.Code switch
                {
                    "F" => celsius * 9.0 / 5.0 + 32.0,
                    "K" => celsius + 273.15,
                    _ => celsius
                };
            }

            double inBase = value * from.ToBaseFactor;
            return inBase / to.ToBaseFactor;
        }

        public static string FormatNumber(double val)
        {
            if (Math.Abs(val) < 1e-12) return "0";
            if (Math.Abs(val - Math.Round(val)) < 1e-10 && Math.Abs(val) < 1e15)
                return Math.Round(val).ToString("0", CultureInfo.InvariantCulture);
            return val.ToString("0.########", CultureInfo.InvariantCulture);
        }

        public static (int TotalChars, int NonSpaceChars, int CjkChars, int Words, int Lines) CountTextStats(string text)
        {
            if (string.IsNullOrEmpty(text)) return (0, 0, 0, 0, 0);
            int total = text.Length;
            int nonSpace = text.Count(c => !char.IsWhiteSpace(c));
            int cjk = text.Count(c => c >= 0x4E00 && c <= 0x9FFF);
            int lines = text.Split('\n').Length;
            int words = text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).Length;
            return (total, nonSpace, cjk, words, lines);
        }

        private sealed class ExpressionParser
        {
            private readonly string _s;
            private int _pos;

            public ExpressionParser(string s) => _s = s;

            public double Parse()
            {
                double val = ParseAddSub();
                SkipWs();
                if (_pos < _s.Length) throw new FormatException("表达式语法错误");
                return val;
            }

            private double ParseAddSub()
            {
                double left = ParseMulDiv();
                while (true)
                {
                    SkipWs();
                    if (Match('+')) left += ParseMulDiv();
                    else if (Match('-')) left -= ParseMulDiv();
                    else break;
                }
                return left;
            }

            private double ParseMulDiv()
            {
                double left = ParsePower();
                while (true)
                {
                    SkipWs();
                    if (Match('*')) left *= ParsePower();
                    else if (Match('/'))
                    {
                        double right = ParsePower();
                        if (Math.Abs(right) < 1e-15) throw new DivideByZeroException("除数不能为 0");
                        left /= right;
                    }
                    else if (Match('%'))
                    {
                        double right = ParsePower();
                        left %= right;
                    }
                    else break;
                }
                return left;
            }

            private double ParsePower()
            {
                double left = ParseUnary();
                SkipWs();
                if (Match('^'))
                {
                    double right = ParsePower();
                    return Math.Pow(left, right);
                }
                return left;
            }

            private double ParseUnary()
            {
                SkipWs();
                if (Match('+')) return ParseUnary();
                if (Match('-')) return -ParseUnary();
                return ParsePrimary();
            }

            private double ParsePrimary()
            {
                SkipWs();
                if (Match('('))
                {
                    double v = ParseAddSub();
                    SkipWs();
                    if (!Match(')')) throw new FormatException("缺少右括号");
                    return v;
                }

                if (_pos < _s.Length && (char.IsDigit(_s[_pos]) || _s[_pos] == '.'))
                {
                    int start = _pos;
                    while (_pos < _s.Length && (char.IsDigit(_s[_pos]) || _s[_pos] == '.')) _pos++;
                    if (!double.TryParse(_s.Substring(start, _pos - start), NumberStyles.Float, CultureInfo.InvariantCulture, out double num))
                        throw new FormatException("无效数字");
                    if (Match('%')) num /= 100.0;
                    return num;
                }

                if (_pos < _s.Length && char.IsLetter(_s[_pos]))
                {
                    int start = _pos;
                    while (_pos < _s.Length && char.IsLetter(_s[_pos])) _pos++;
                    string ident = _s.Substring(start, _pos - start).ToLowerInvariant();
                    if (ident == "pi") return Math.PI;
                    if (ident == "e") return Math.E;

                    SkipWs();
                    if (!Match('(')) throw new FormatException($"未知标识符 {ident}");
                    double arg = ParseAddSub();
                    SkipWs();
                    if (!Match(')')) throw new FormatException("函数缺少右括号");

                    return ident switch
                    {
                        "sqrt" => Math.Sqrt(arg),
                        "abs" => Math.Abs(arg),
                        "sin" => Math.Sin(arg * Math.PI / 180.0),
                        "cos" => Math.Cos(arg * Math.PI / 180.0),
                        "tan" => Math.Tan(arg * Math.PI / 180.0),
                        "ln" => Math.Log(arg),
                        "log" => Math.Log10(arg),
                        "round" => Math.Round(arg),
                        _ => throw new FormatException($"不支持函数 {ident}")
                    };
                }

                throw new FormatException("请输入有效算式");
            }

            private void SkipWs()
            {
                while (_pos < _s.Length && char.IsWhiteSpace(_s[_pos])) _pos++;
            }

            private bool Match(char c)
            {
                if (_pos < _s.Length && _s[_pos] == c)
                {
                    _pos++;
                    return true;
                }
                return false;
            }
        }
    }
}
