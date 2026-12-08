using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Windows Lock-Screen & UAC KVM Daemon Host (zero extra NuGet packages — pure Win32 SCM + Session Token P/Invoke):
    /// 1) --kvm-service (Session 0 LocalSystem Windows Service "LingYuKvmService"):
    ///      Watches WTSGetActiveConsoleSessionId() and spawns "BoringNotchWin.exe --kvm-agent" into the
    ///      active interactive console session (Session 1) as SYSTEM so SendInput works seamlessly on the
    ///      Windows 11 Lock Screen (Winlogon), UAC Secure Desktop, and Normal User Desktop.
    /// 2) --kvm-agent (Session 1 SYSTEM interactive process):
    ///      Runs KvmReceiverCore (UDP 18767 + TCP 18768 + UDP 18769) + Localhost IPC (127.0.0.1:18770)
    ///      so the user's desktop WPF app attaches with zero port conflicts.
    /// </summary>
    public static class KvmLockScreenHost
    {
        public const string ServiceName = "LingYuKvmService";
        public const string ServiceDisplayName = "灵屿跨机键鼠守护服务 (LingYu KVM)";

        private static readonly ManualResetEventSlim ServiceStopEvent = new(false);
        private static IntPtr _statusHandle;
        private static SERVICE_STATUS _serviceStatus;
        private static ServiceMainDelegate? _serviceMainKeepAlive;
        private static HandlerExDelegate? _handlerExKeepAlive;
        private static Process? _agentProcess;
        private static uint _agentSessionId = 0xFFFFFFFF;
        private static readonly object AgentLock = new();

        // MARK: - Mode 1: Session 0 Windows Service (--kvm-service)

        public static void RunAsWindowsService()
        {
            _serviceMainKeepAlive = ServiceMain;
            var table = new SERVICE_TABLE_ENTRY[]
            {
                new() { lpServiceName = ServiceName, lpServiceProc = _serviceMainKeepAlive },
                new() { lpServiceName = null, lpServiceProc = null }
            };
            StartServiceCtrlDispatcherW(table);
        }

        private static void ServiceMain(uint argc, IntPtr argv)
        {
            _handlerExKeepAlive = ServiceControlHandler;
            _statusHandle = RegisterServiceCtrlHandlerExW(ServiceName, _handlerExKeepAlive, IntPtr.Zero);
            if (_statusHandle == IntPtr.Zero) return;

            _serviceStatus = new SERVICE_STATUS
            {
                dwServiceType = SERVICE_WIN32_OWN_PROCESS,
                dwCurrentState = SERVICE_RUNNING,
                dwControlsAccepted = SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN | SERVICE_ACCEPT_PRESHUTDOWN | SERVICE_ACCEPT_SESSIONCHANGE
            };
            SetServiceStatus(_statusHandle, ref _serviceStatus);

            try
            {
                while (!ServiceStopEvent.IsSet)
                {
                    EnsureAgentRunningInActiveConsoleSession();
                    ServiceStopEvent.Wait(1500);
                }
            }
            finally
            {
                StopAgentProcess();
                _serviceStatus.dwCurrentState = SERVICE_STOPPED;
                _serviceStatus.dwControlsAccepted = 0;
                SetServiceStatus(_statusHandle, ref _serviceStatus);
            }
        }

        private static uint ServiceControlHandler(uint dwControl, uint dwEventType, IntPtr lpEventData, IntPtr lpContext)
        {
            switch (dwControl)
            {
                case SERVICE_CONTROL_PRESHUTDOWN:
                case SERVICE_CONTROL_SHUTDOWN:
                    SendLocalIpcShutdownSignal();
                    _serviceStatus.dwCurrentState = SERVICE_STOP_PENDING;
                    SetServiceStatus(_statusHandle, ref _serviceStatus);
                    ServiceStopEvent.Set();
                    return 0;

                case SERVICE_CONTROL_STOP:
                    _serviceStatus.dwCurrentState = SERVICE_STOP_PENDING;
                    SetServiceStatus(_statusHandle, ref _serviceStatus);
                    ServiceStopEvent.Set();
                    return 0;

                case SERVICE_CONTROL_SESSIONCHANGE:
                    return 0;

                default:
                    return 0;
            }
        }

        private static void EnsureAgentRunningInActiveConsoleSession()
        {
            uint activeSession = WTSGetActiveConsoleSessionId();
            if (activeSession == 0xFFFFFFFF) return;

            lock (AgentLock)
            {
                if (_agentProcess != null)
                {
                    bool exited = false;
                    try { exited = _agentProcess.HasExited; } catch { exited = true; }
                    if (!exited && _agentSessionId == activeSession)
                    {
                        return;
                    }
                    try { if (!exited) _agentProcess.Kill(true); } catch { }
                    try { _agentProcess.Dispose(); } catch { }
                    _agentProcess = null;
                }

                string? exePath = Environment.ProcessPath;
                if (string.IsNullOrWhiteSpace(exePath)) return;

                if (TryLaunchInSession(exePath, "--kvm-agent", activeSession, out int pid))
                {
                    try
                    {
                        _agentProcess = Process.GetProcessById(pid);
                        _agentSessionId = activeSession;
                    }
                    catch { }
                }
            }
        }

        private static void StopAgentProcess()
        {
            lock (AgentLock)
            {
                if (_agentProcess != null)
                {
                    try { if (!_agentProcess.HasExited) _agentProcess.Kill(true); } catch { }
                    try { _agentProcess.Dispose(); } catch { }
                    _agentProcess = null;
                }
            }
        }

        private static void SendLocalIpcShutdownSignal()
        {
            try
            {
                using var tcp = new TcpClient();
                if (!tcp.ConnectAsync(IPAddress.Loopback, KvmWireConstants.LocalIpcPort).Wait(300)) return;
                using var writer = new StreamWriter(tcp.GetStream(), Encoding.UTF8) { AutoFlush = true };
                writer.WriteLine("{\"cmd\":\"notify_shutdown\"}");
                Thread.Sleep(250);
            }
            catch { }
        }

        private static bool TryLaunchInSession(string exePath, string arguments, uint sessionId, out int processId)
        {
            processId = 0;
            IntPtr hProcessToken = IntPtr.Zero;
            IntPtr hDupToken = IntPtr.Zero;
            try
            {
                if (!OpenProcessToken(GetCurrentProcess(), TOKEN_ALL_ACCESS, out hProcessToken))
                    return false;

                if (!DuplicateTokenEx(hProcessToken, MAXIMUM_ALLOWED, IntPtr.Zero,
                        SECURITY_IMPERSONATION_LEVEL.SecurityIdentification,
                        TOKEN_TYPE.TokenPrimary, out hDupToken))
                    return false;

                uint sid = sessionId;
                if (!SetTokenInformation(hDupToken, TOKEN_SESSION_ID, ref sid, sizeof(uint)))
                    return false;

                var si = new STARTUPINFO
                {
                    cb = Marshal.SizeOf<STARTUPINFO>(),
                    lpDesktop = @"winsta0\default"
                };

                string cmdLine = $"\"{exePath}\" {arguments}";
                bool ok = CreateProcessAsUserW(
                    hDupToken,
                    null,
                    cmdLine,
                    IntPtr.Zero,
                    IntPtr.Zero,
                    false,
                    CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT,
                    IntPtr.Zero,
                    Path.GetDirectoryName(exePath),
                    ref si,
                    out PROCESS_INFORMATION pi);

                if (!ok) return false;

                processId = (int)pi.dwProcessId;
                CloseHandle(pi.hThread);
                CloseHandle(pi.hProcess);
                return true;
            }
            catch
            {
                return false;
            }
            finally
            {
                if (hDupToken != IntPtr.Zero) CloseHandle(hDupToken);
                if (hProcessToken != IntPtr.Zero) CloseHandle(hProcessToken);
            }
        }

        // MARK: - Mode 2: Session 1 SYSTEM Interactive Agent (--kvm-agent)

        public static string IpcTokenPath => Path.Combine(AppPaths.SharedProgramDataDir, "ipc.tok");

        public static string ReadIpcToken()
        {
            try
            {
                if (File.Exists(IpcTokenPath))
                    return File.ReadAllText(IpcTokenPath).Trim();
            }
            catch { }
            return "";
        }

        private static string WriteFreshIpcToken()
        {
            string tok = KvmWireConstants.RandomHex(24);
            try
            {
                Directory.CreateDirectory(AppPaths.SharedProgramDataDir);
                File.WriteAllText(IpcTokenPath, tok, Encoding.UTF8);
            }
            catch { }
            return tok;
        }

        public static void RunAsSessionAgent()
        {
            using var singleAgentMutex = new Mutex(true, @"Global\LingYu_KvmAgent_Active_v1", out bool created);
            if (!created) return;

            using var receiver = new KvmReceiverCore(isServiceAgent: true);
            var ipcClients = new ConcurrentDictionary<Guid, StreamWriter>();
            var cts = new CancellationTokenSource();
            string ipcToken = WriteFreshIpcToken();

            void BroadcastIpc(object payload)
            {
                string line = JsonSerializer.Serialize(payload);
                foreach (var kv in ipcClients.ToArray())
                {
                    try
                    {
                        lock (kv.Value)
                        {
                            kv.Value.WriteLine(line);
                        }
                    }
                    catch
                    {
                        ipcClients.TryRemove(kv.Key, out _);
                    }
                }
            }

            receiver.PeersChanged += peers => BroadcastIpc(new { ev = "peers", peers });
            receiver.ControlledStateChanged += (pid, name) => BroadcastIpc(new { ev = "controlled", peerId = pid, peerName = name });
            receiver.PairPromptRequested += args =>
            {
                // On Lock Screen or when desktop app is not attached, reject immediately instead of stalling 45s!
                if (ipcClients.IsEmpty)
                {
                    receiver.ResolvePairPrompt(args.RequestId, false);
                    return;
                }
                BroadcastIpc(new
                {
                    ev = "pair_prompt",
                    requestId = args.RequestId,
                    peerId = args.PeerId,
                    deviceName = args.DeviceName,
                    platform = args.Platform,
                    pin = args.Pin,
                    secret = args.Secret
                });
            };
            receiver.RemoteClipboardReceived += text => BroadcastIpc(new { ev = "clipboard", text });
            receiver.ReleaseLocalHostRequested += (vcp, reason) => BroadcastIpc(new { ev = "release_host", switchDisplayVcp = vcp, reason });
            receiver.ToastMessage += msg => BroadcastIpc(new { ev = "toast", message = msg });
            receiver.ConfigUpdated += () => BroadcastIpc(new { ev = "config_updated" });

            receiver.Start();

            // Localhost IPC server on 127.0.0.1:18770 for desktop WPF app
            var ipcListener = new TcpListener(IPAddress.Loopback, KvmWireConstants.LocalIpcPort);
            try
            {
                ipcListener.Server.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                ipcListener.Start();
            }
            catch
            {
                return;
            }

            AppDomain.CurrentDomain.ProcessExit += (_, _) =>
            {
                receiver.NotifyShutdownToController();
                cts.Cancel();
            };

            try
            {
                while (!cts.IsCancellationRequested)
                {
                    TcpClient client;
                    try { client = ipcListener.AcceptTcpClient(); }
                    catch { break; }

                    _ = Task.Run(async () =>
                    {
                        Guid cid = Guid.NewGuid();
                        using (client)
                        {
                            try
                            {
                                client.NoDelay = true;
                                using var stream = client.GetStream();
                                using var reader = new StreamReader(stream, Encoding.UTF8);
                                using var writer = new StreamWriter(stream, Encoding.UTF8) { AutoFlush = true };

                                // Authenticate localhost IPC client via per-boot random token before granting control
                                using var authCts = CancellationTokenSource.CreateLinkedTokenSource(cts.Token);
                                authCts.CancelAfter(TimeSpan.FromSeconds(5));
                                string? firstLine = await reader.ReadLineAsync(authCts.Token).ConfigureAwait(false);
                                if (string.IsNullOrWhiteSpace(firstLine) || !ValidateIpcAuthLine(firstLine, ipcToken))
                                {
                                    return;
                                }

                                ipcClients[cid] = writer;

                                // Push initial state snapshot immediately on desktop app connect
                                lock (writer)
                                {
                                    writer.WriteLine(JsonSerializer.Serialize(new
                                    {
                                        ev = "hello",
                                        lockScreenCapable = true,
                                        peers = receiver.GetPeersSnapshot(),
                                        controlledPeerId = receiver.ControlledByPeerId,
                                        controlledPeerName = receiver.ControlledByPeerName
                                    }));
                                }

                                while (!cts.IsCancellationRequested)
                                {
                                    string? line = await reader.ReadLineAsync(cts.Token).ConfigureAwait(false);
                                    if (line == null) break;
                                    HandleIpcCommand(line, receiver);
                                }
                            }
                            catch { }
                            finally
                            {
                                ipcClients.TryRemove(cid, out _);
                            }
                        }
                    }, cts.Token);
                }
            }
            finally
            {
                try { ipcListener.Stop(); } catch { }
                receiver.Stop();
            }
        }

        private static bool ValidateIpcAuthLine(string line, string expectedToken)
        {
            if (string.IsNullOrEmpty(expectedToken)) return true;
            try
            {
                using var doc = JsonDocument.Parse(line);
                string cmd = doc.RootElement.TryGetProperty("cmd", out var c) ? (c.GetString() ?? "") : "";
                string tok = doc.RootElement.TryGetProperty("token", out var t) ? (t.GetString() ?? "") : "";
                return cmd == "auth" && KvmWireConstants.ConstantTimeEquals(tok, expectedToken);
            }
            catch
            {
                return false;
            }
        }

        private static void HandleIpcCommand(string json, KvmReceiverCore receiver)
        {
            try
            {
                using var doc = JsonDocument.Parse(json);
                string cmd = doc.RootElement.TryGetProperty("cmd", out var c) ? (c.GetString() ?? "") : "";
                switch (cmd)
                {
                    case "reload_config":
                        receiver.ReloadConfig();
                        break;
                    case "probe_now":
                        receiver.ProbePeersNow();
                        break;
                    case "pair_reply":
                        string reqId = doc.RootElement.GetProperty("requestId").GetString() ?? "";
                        bool approved = doc.RootElement.GetProperty("approved").GetBoolean();
                        receiver.ResolvePairPrompt(reqId, approved);
                        break;
                    case "release_remote":
                        int vcp = doc.RootElement.TryGetProperty("switchDisplayVcp", out var v) ? v.GetInt32() : 0;
                        string reason = doc.RootElement.TryGetProperty("reason", out var r) ? (r.GetString() ?? "user") : "user";
                        _ = receiver.SendReleaseToActiveControllerAsync(vcp, reason);
                        break;
                    case "send_clipboard":
                        string text = doc.RootElement.TryGetProperty("text", out var t) ? (t.GetString() ?? "") : "";
                        _ = receiver.SendClipboardToActiveControllerAsync(text);
                        break;
                    case "notify_shutdown":
                        receiver.NotifyShutdownToController();
                        break;
                }
            }
            catch { }
        }

        // MARK: - Service Status & One-Click Elevated Registration Helpers (for Settings UI)

        public static bool IsServiceInstalled()
        {
            try
            {
                using var p = Process.Start(new ProcessStartInfo("sc.exe", $"query {ServiceName}")
                {
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardOutput = true
                });
                if (p == null) return false;
                p.WaitForExit(2000);
                return p.ExitCode == 0;
            }
            catch { return false; }
        }

        public static bool IsServiceRunning()
        {
            try
            {
                using var p = Process.Start(new ProcessStartInfo("sc.exe", $"query {ServiceName}")
                {
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardOutput = true
                });
                if (p == null) return false;
                string output = p.StandardOutput.ReadToEnd();
                p.WaitForExit(2000);
                return p.ExitCode == 0 && output.Contains("RUNNING", StringComparison.OrdinalIgnoreCase);
            }
            catch { return false; }
        }

        public static bool InstallAndStartServiceElevated()
        {
            try
            {
                string? exe = Environment.ProcessPath;
                if (string.IsNullOrWhiteSpace(exe)) return false;
                string programDataDir = AppPaths.SharedProgramDataDir;

                string script =
                    $"mkdir \"{programDataDir}\" 2>nul & " +
                    $"icacls \"{programDataDir}\" /grant *S-1-5-32-545:(OI)(CI)M /T /Q & " +
                    $"sc failure {ServiceName} reset= 0 actions= \"\" >nul 2>&1 & " +
                    $"sc stop {ServiceName} >nul 2>&1 & " +
                    $"timeout /t 2 /nobreak >nul & " +
                    $"sc delete {ServiceName} >nul 2>&1 & " +
                    $"timeout /t 1 /nobreak >nul & " +
                    $"sc create {ServiceName} binPath= \"\\\"{exe}\\\" --kvm-service\" start= auto DisplayName= \"{ServiceDisplayName}\" & " +
                    $"sc failure {ServiceName} reset= 60 actions= restart/3000/restart/5000/restart/10000 & " +
                    $"netsh advfirewall firewall delete rule name=\"LingYu LAN KVM\" >nul 2>&1 & " +
                    $"netsh advfirewall firewall delete rule name=\"LingYu LAN KVM UDP\" >nul 2>&1 & " +
                    $"netsh advfirewall firewall delete rule name=\"LingYu LAN Inbound\" >nul 2>&1 & " +
                    $"netsh advfirewall firewall add rule name=\"LingYu LAN Inbound\" dir=in action=allow program=\"{exe}\" remoteip=localsubnet profile=any & " +
                    $"sc start {ServiceName}";

                var psi = new ProcessStartInfo("cmd.exe", $"/c {script}")
                {
                    UseShellExecute = true,
                    Verb = "runas",
                    WindowStyle = ProcessWindowStyle.Hidden
                };
                using var proc = Process.Start(psi);
                proc?.WaitForExit(10000);
                return IsServiceRunning();
            }
            catch
            {
                return false;
            }
        }

        // MARK: - Win32 SCM & Session Launch P/Invoke

        private const uint SERVICE_WIN32_OWN_PROCESS = 0x00000010;
        private const uint SERVICE_STOPPED = 0x00000001;
        private const uint SERVICE_STOP_PENDING = 0x00000003;
        private const uint SERVICE_RUNNING = 0x00000004;
        private const uint SERVICE_ACCEPT_STOP = 0x00000001;
        private const uint SERVICE_ACCEPT_SHUTDOWN = 0x00000004;
        private const uint SERVICE_ACCEPT_SESSIONCHANGE = 0x00000080;
        private const uint SERVICE_ACCEPT_PRESHUTDOWN = 0x00000100;
        private const uint SERVICE_CONTROL_STOP = 0x00000001;
        private const uint SERVICE_CONTROL_SHUTDOWN = 0x00000005;
        private const uint SERVICE_CONTROL_SESSIONCHANGE = 0x0000000E;
        private const uint SERVICE_CONTROL_PRESHUTDOWN = 0x0000000F;

        private const uint TOKEN_ALL_ACCESS = 0xF01FF;
        private const uint MAXIMUM_ALLOWED = 0x02000000;
        private const int TOKEN_SESSION_ID = 12;
        private const uint CREATE_UNICODE_ENVIRONMENT = 0x00000400;
        private const uint CREATE_NO_WINDOW = 0x08000000;

        private delegate void ServiceMainDelegate(uint argc, IntPtr argv);
        private delegate uint HandlerExDelegate(uint dwControl, uint dwEventType, IntPtr lpEventData, IntPtr lpContext);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct SERVICE_TABLE_ENTRY
        {
            public string? lpServiceName;
            public ServiceMainDelegate? lpServiceProc;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct SERVICE_STATUS
        {
            public uint dwServiceType;
            public uint dwCurrentState;
            public uint dwControlsAccepted;
            public uint dwWin32ExitCode;
            public uint dwServiceSpecificExitCode;
            public uint dwCheckPoint;
            public uint dwWaitHint;
        }

        private enum SECURITY_IMPERSONATION_LEVEL { SecurityAnonymous = 0, SecurityIdentification = 1, SecurityImpersonation = 2, SecurityDelegation = 3 }
        private enum TOKEN_TYPE { TokenPrimary = 1, TokenImpersonation = 2 }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct STARTUPINFO
        {
            public int cb;
            public string? lpReserved;
            public string? lpDesktop;
            public string? lpTitle;
            public uint dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
            public short wShowWindow, cbReserved2;
            public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct PROCESS_INFORMATION
        {
            public IntPtr hProcess;
            public IntPtr hThread;
            public uint dwProcessId;
            public uint dwThreadId;
        }

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool StartServiceCtrlDispatcherW(SERVICE_TABLE_ENTRY[] lpServiceStartTable);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr RegisterServiceCtrlHandlerExW(string lpServiceName, HandlerExDelegate lpHandlerProc, IntPtr lpContext);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool SetServiceStatus(IntPtr hServiceStatus, ref SERVICE_STATUS lpServiceStatus);

        [DllImport("kernel32.dll")]
        private static extern uint WTSGetActiveConsoleSessionId();

        [DllImport("kernel32.dll")]
        private static extern IntPtr GetCurrentProcess();

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr hObject);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool OpenProcessToken(IntPtr ProcessHandle, uint DesiredAccess, out IntPtr TokenHandle);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool DuplicateTokenEx(
            IntPtr hExistingToken, uint dwDesiredAccess, IntPtr lpTokenAttributes,
            SECURITY_IMPERSONATION_LEVEL ImpersonationLevel, TOKEN_TYPE TokenType, out IntPtr phNewToken);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool SetTokenInformation(IntPtr TokenHandle, int TokenInformationClass, ref uint TokenInformation, uint TokenInformationLength);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CreateProcessAsUserW(
            IntPtr hToken, string? lpApplicationName, string lpCommandLine,
            IntPtr lpProcessAttributes, IntPtr lpThreadAttributes, bool bInheritHandles,
            uint dwCreationFlags, IntPtr lpEnvironment, string? lpCurrentDirectory,
            ref STARTUPINFO lpStartupInfo, out PROCESS_INFORMATION lpProcessInformation);
    }
}
