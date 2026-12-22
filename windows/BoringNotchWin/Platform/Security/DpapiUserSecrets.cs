using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;
using Path = System.IO.Path;

namespace BoringNotchWin.Services
{
    internal static class UserSecrets
    {
        // MARK: - Native Windows DPAPI Encryption (Zero External Packages, CurrentUser Scope)

        [StructLayout(LayoutKind.Sequential)]
        private struct DATA_BLOB
        {
            public int cbData;
            public IntPtr pbData;
        }

        [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern bool CryptProtectData(
            ref DATA_BLOB pDataIn, string? szDataDescr, IntPtr pOptionalEntropy,
            IntPtr pvReserved, IntPtr pPromptStruct, int dwFlags, out DATA_BLOB pDataOut);

        [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern bool CryptUnprotectData(
            ref DATA_BLOB pDataIn, IntPtr ppszDataDescr, IntPtr pOptionalEntropy,
            IntPtr pvReserved, IntPtr pPromptStruct, int dwFlags, out DATA_BLOB pDataOut);

        [DllImport("kernel32.dll")]
        private static extern IntPtr LocalFree(IntPtr hMem);

        internal static string ProtectDpapi(string plain)
        {
            byte[] raw = Encoding.UTF8.GetBytes(plain);
            var inBlob = new DATA_BLOB { cbData = raw.Length, pbData = Marshal.AllocHGlobal(raw.Length) };
            try
            {
                Marshal.Copy(raw, 0, inBlob.pbData, raw.Length);
                if (!CryptProtectData(ref inBlob, "LingYuAiQuota", IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, 0, out var outBlob))
                    return "";
                try
                {
                    byte[] enc = new byte[outBlob.cbData];
                    Marshal.Copy(outBlob.pbData, enc, 0, outBlob.cbData);
                    return Convert.ToBase64String(enc);
                }
                finally
                {
                    if (outBlob.pbData != IntPtr.Zero) LocalFree(outBlob.pbData);
                }
            }
            catch { return ""; }
            finally
            {
                if (inBlob.pbData != IntPtr.Zero) Marshal.FreeHGlobal(inBlob.pbData);
            }
        }

        internal static string UnprotectDpapi(string base64)
        {
            try
            {
                byte[] enc = Convert.FromBase64String(base64);
                var inBlob = new DATA_BLOB { cbData = enc.Length, pbData = Marshal.AllocHGlobal(enc.Length) };
                try
                {
                    Marshal.Copy(enc, 0, inBlob.pbData, enc.Length);
                    if (!CryptUnprotectData(ref inBlob, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, 0, out var outBlob))
                        return "";
                    try
                    {
                        byte[] raw = new byte[outBlob.cbData];
                        Marshal.Copy(outBlob.pbData, raw, 0, outBlob.cbData);
                        return Encoding.UTF8.GetString(raw);
                    }
                    finally
                    {
                        if (outBlob.pbData != IntPtr.Zero) LocalFree(outBlob.pbData);
                    }
                }
                finally
                {
                    if (inBlob.pbData != IntPtr.Zero) Marshal.FreeHGlobal(inBlob.pbData);
                }
            }
            catch { return ""; }
        }
    }
}
