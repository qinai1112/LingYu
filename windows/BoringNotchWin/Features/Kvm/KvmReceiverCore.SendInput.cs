using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace BoringNotchWin.Services
{
    internal sealed partial class KvmReceiverCore
    {
        // MARK: - Dedicated Desktop-Aware SendInput Worker (Works on Winlogon Lock Screen + UAC + Default Desktop!)

        private void StartInjectorThread()
        {
            _injectStopRequested = false;
            _injectThread = new Thread(InjectorLoop)
            {
                IsBackground = true,
                Name = "LingYuKvmSendInput",
                Priority = ThreadPriority.Highest
            };
            _injectThread.Start();
        }

        private void EnqueueInject(Action action)
        {
            if (!_injectStopRequested)
            {
                _injectQueue.Enqueue(action);
                _injectSignal.Set();
            }
        }

        private void SetAbsMouseTarget(float nx, float ny)
        {
            float cx = Math.Clamp(nx, 0f, 1f);
            float cy = Math.Clamp(ny, 0f, 1f);
            lock (_absMouseLock)
            {
                _targetNormX = cx;
                _targetNormY = cy;
                if (!_absInitialized)
                {
                    _curNormX = cx;
                    _curNormY = cy;
                    _absInitialized = true;
                }
                _hasAbsTarget = true;
            }
            _lastMouseMoveUtc = DateTime.UtcNow;
            _injectSignal.Set();
        }

        private void InjectorLoop()
        {
            try
            {
                EnsureActiveInputDesktop(force: true);
                while (!_injectStopRequested)
                {
                    // Drain discrete actions (clicks, keys, wheel, release) immediately
                    while (_injectQueue.TryDequeue(out var act))
                    {
                        try { act(); } catch { }
                    }

                    // 125Hz smooth micro-interpolation for normalized absolute mouse target
                    bool needMoreSteps = StepAbsMouseSmoothOnThread();

                    if (needMoreSteps)
                    {
                        _injectSignal.WaitOne(7);
                        if (_isServiceAgent && (DateTime.UtcNow - _lastDesktopSwitchCheck).TotalMilliseconds > 350)
                        {
                            EnsureActiveInputDesktop(force: false);
                        }
                    }
                    else
                    {
                        bool hasSession;
                        lock (_stateLock) hasSession = _activeClient != null;
                        if (hasSession)
                        {
                            _injectSignal.WaitOne(250);
                            EnsureActiveInputDesktop(force: false);
                        }
                        else
                        {
                            // Wait indefinitely while no KVM session is active -> 0% idle wakeup!
                            _injectSignal.WaitOne();
                        }
                    }
                }
            }
            catch { }
            finally
            {
                if (_currentDesktopHandle != IntPtr.Zero)
                {
                    CloseDesktop(_currentDesktopHandle);
                    _currentDesktopHandle = IntPtr.Zero;
                }
            }
        }

        private bool StepAbsMouseSmoothOnThread()
        {
            float tx, ty, cx, cy;
            lock (_absMouseLock)
            {
                if (!_hasAbsTarget) return false;
                tx = _targetNormX;
                ty = _targetNormY;
                cx = _curNormX;
                cy = _curNormY;
            }

            float dx = tx - cx;
            float dy = ty - cy;
            float distSq = dx * dx + dy * dy;

            float nextX, nextY;
            bool done;
            if (distSq < 0.00000025f || distSq > 0.12f)
            {
                nextX = tx;
                nextY = ty;
                done = true;
            }
            else
            {
                // Crisp exponential chase (zero overshoot, smooths 15-20ms Wi-Fi clumping into silky 125Hz motion)
                const float alpha = 0.58f;
                nextX = cx + dx * alpha;
                nextY = cy + dy * alpha;
                done = false;
            }

            lock (_absMouseLock)
            {
                _curNormX = nextX;
                _curNormY = nextY;
                if (done && _targetNormX == tx && _targetNormY == ty)
                {
                    _hasAbsTarget = false;
                }
            }

            SendAbsMousePositionOnThread(nextX, nextY);
            return !done;
        }

        private void SnapAbsMouseToTargetOnThread()
        {
            float tx, ty;
            lock (_absMouseLock)
            {
                if (!_absInitialized) return;
                tx = _targetNormX;
                ty = _targetNormY;
                _curNormX = tx;
                _curNormY = ty;
                _hasAbsTarget = false;
            }
            SendAbsMousePositionOnThread(tx, ty);
        }

        private void SendAbsMousePositionOnThread(float nx, float ny)
        {
            int absX = (int)Math.Round(Math.Clamp(nx, 0f, 1f) * 65535.0);
            int absY = (int)Math.Round(Math.Clamp(ny, 0f, 1f) * 65535.0);
            var input = new INPUT
            {
                type = INPUT_MOUSE,
                U = new InputUnion
                {
                    mi = new MOUSEINPUT
                    {
                        dx = absX,
                        dy = absY,
                        dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
                        dwExtraInfo = KvmWireConstants.SyntheticExtraInfo
                    }
                }
            };
            SendSingleInput(input);
        }

        private void EnsureActiveInputDesktop(bool force)
        {
            var now = DateTime.UtcNow;
            if (!force && (now - _lastDesktopSwitchCheck).TotalMilliseconds < 350) return;
            _lastDesktopSwitchCheck = now;

            IntPtr hDesk = OpenInputDesktop(0, false, DESKTOP_ALL_ACCESS);
            if (hDesk == IntPtr.Zero) return;

            if (SetThreadDesktop(hDesk))
            {
                if (_currentDesktopHandle != IntPtr.Zero && _currentDesktopHandle != hDesk)
                {
                    CloseDesktop(_currentDesktopHandle);
                }
                _currentDesktopHandle = hDesk;
            }
            else
            {
                CloseDesktop(hDesk);
            }
        }

        private void SendSingleInput(INPUT input)
        {
            var arr = new[] { input };
            uint sent = SendInput(1, arr, Marshal.SizeOf<INPUT>());
            if (sent == 0)
            {
                // Desktop may have just transitioned (Default <-> Winlogon Lock Screen / UAC) -> re-bind and retry once!
                EnsureActiveInputDesktop(force: true);
                SendInput(1, arr, Marshal.SizeOf<INPUT>());
            }
        }

        private void InjectMouseMoveOnThread(float dx, float dy)
        {
            _accumDx += dx;
            _accumDy += dy;
            int ix = (int)MathF.Truncate(_accumDx);
            int iy = (int)MathF.Truncate(_accumDy);
            if (ix == 0 && iy == 0) return;
            _accumDx -= ix;
            _accumDy -= iy;

            var input = new INPUT
            {
                type = INPUT_MOUSE,
                U = new InputUnion
                {
                    mi = new MOUSEINPUT
                    {
                        dx = ix,
                        dy = iy,
                        dwFlags = MOUSEEVENTF_MOVE,
                        dwExtraInfo = KvmWireConstants.SyntheticExtraInfo
                    }
                }
            };
            SendSingleInput(input);
        }

        private void InjectMouseButtonOnThread(byte button, bool isDown)
        {
            // Ensure cursor snaps to exact final coordinate before clicking!
            SnapAbsMouseToTargetOnThread();

            uint bit = 1u << Math.Min(button, (byte)4);
            if (isDown) _heldButtonMask |= bit; else _heldButtonMask &= ~bit;

            uint flag;
            uint data = 0;
            switch (button)
            {
                case 0: flag = isDown ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP; break;
                case 1: flag = isDown ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP; break;
                case 2: flag = isDown ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP; break;
                case 3: flag = isDown ? MOUSEEVENTF_XDOWN : MOUSEEVENTF_XUP; data = 1; break;
                default: flag = isDown ? MOUSEEVENTF_XDOWN : MOUSEEVENTF_XUP; data = 2; break;
            }

            var input = new INPUT
            {
                type = INPUT_MOUSE,
                U = new InputUnion
                {
                    mi = new MOUSEINPUT
                    {
                        mouseData = data,
                        dwFlags = flag,
                        dwExtraInfo = KvmWireConstants.SyntheticExtraInfo
                    }
                }
            };
            SendSingleInput(input);
        }

        private void InjectMouseWheelOnThread(int deltaY, int deltaX)
        {
            if (deltaY != 0)
            {
                SendSingleInput(new INPUT
                {
                    type = INPUT_MOUSE,
                    U = new InputUnion
                    {
                        mi = new MOUSEINPUT
                        {
                            mouseData = unchecked((uint)deltaY),
                            dwFlags = MOUSEEVENTF_WHEEL,
                            dwExtraInfo = KvmWireConstants.SyntheticExtraInfo
                        }
                    }
                });
            }
            if (deltaX != 0)
            {
                SendSingleInput(new INPUT
                {
                    type = INPUT_MOUSE,
                    U = new InputUnion
                    {
                        mi = new MOUSEINPUT
                        {
                            mouseData = unchecked((uint)deltaX),
                            dwFlags = MOUSEEVENTF_HWHEEL,
                            dwExtraInfo = KvmWireConstants.SyntheticExtraInfo
                        }
                    }
                });
            }
        }

        private void InjectKeyOnThread(ushort hid, bool isDown)
        {
            if (!KvmHidMap.HidToVk.TryGetValue(hid, out int vk)) return;
            if (isDown) _heldHidKeys.Add(hid); else _heldHidKeys.Remove(hid);

            uint scan = MapVirtualKeyW((uint)vk, 0);
            uint flags = isDown ? 0u : KEYEVENTF_KEYUP;
            if (KvmHidMap.IsExtendedHidKey(hid)) flags |= KEYEVENTF_EXTENDEDKEY;

            ushort wVk = (ushort)vk;
            ushort wScan = (ushort)(scan & 0xFF);
            if (wScan != 0 && vk is not (0x5B or 0x5C))
            {
                flags |= KEYEVENTF_SCANCODE;
            }

            SendSingleInput(new INPUT
            {
                type = INPUT_KEYBOARD,
                U = new InputUnion
                {
                    ki = new KEYBDINPUT
                    {
                        wVk = (flags & KEYEVENTF_SCANCODE) != 0 ? (ushort)0 : wVk,
                        wScan = wScan,
                        dwFlags = flags,
                        dwExtraInfo = KvmWireConstants.SyntheticExtraInfo
                    }
                }
            });
        }

        private void ReleaseAllHeldInputsOnInjectorThread()
        {
            foreach (ushort hid in _heldHidKeys.ToArray())
            {
                InjectKeyOnThread(hid, false);
            }
            _heldHidKeys.Clear();

            uint mask = _heldButtonMask;
            _heldButtonMask = 0;
            for (byte b = 0; b < 5; b++)
            {
                if ((mask & (1u << b)) != 0)
                {
                    InjectMouseButtonOnThread(b, false);
                }
            }
        }

        public void Dispose() => Stop();

        // MARK: - Win32 SendInput & Desktop Switching P/Invoke

        private const uint INPUT_MOUSE = 0;
        private const uint INPUT_KEYBOARD = 1;
        private const uint MOUSEEVENTF_MOVE = 0x0001;
        private const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
        private const uint MOUSEEVENTF_LEFTUP = 0x0004;
        private const uint MOUSEEVENTF_RIGHTDOWN = 0x0008;
        private const uint MOUSEEVENTF_RIGHTUP = 0x0010;
        private const uint MOUSEEVENTF_MIDDLEDOWN = 0x0020;
        private const uint MOUSEEVENTF_MIDDLEUP = 0x0040;
        private const uint MOUSEEVENTF_XDOWN = 0x0080;
        private const uint MOUSEEVENTF_XUP = 0x0100;
        private const uint MOUSEEVENTF_WHEEL = 0x0800;
        private const uint MOUSEEVENTF_HWHEEL = 0x01000;
        private const uint MOUSEEVENTF_VIRTUALDESK = 0x4000;
        private const uint MOUSEEVENTF_ABSOLUTE = 0x8000;
        private const uint KEYEVENTF_EXTENDEDKEY = 0x0001;
        private const uint KEYEVENTF_KEYUP = 0x0002;
        private const uint KEYEVENTF_SCANCODE = 0x0008;
        private const uint DESKTOP_ALL_ACCESS = 0x000F01FF;

        [StructLayout(LayoutKind.Sequential)]
        private struct INPUT
        {
            public uint type;
            public InputUnion U;
        }

        [StructLayout(LayoutKind.Explicit)]
        private struct InputUnion
        {
            [FieldOffset(0)] public MOUSEINPUT mi;
            [FieldOffset(0)] public KEYBDINPUT ki;
            [FieldOffset(0)] public HARDWAREINPUT hi;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct MOUSEINPUT
        {
            public int dx;
            public int dy;
            public uint mouseData;
            public uint dwFlags;
            public uint time;
            public UIntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct KEYBDINPUT
        {
            public ushort wVk;
            public ushort wScan;
            public uint dwFlags;
            public uint time;
            public UIntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct HARDWAREINPUT
        {
            public uint uMsg;
            public ushort wParamL;
            public ushort wParamH;
        }

        [DllImport("user32.dll", SetLastError = true)]
        private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

        [DllImport("user32.dll")]
        private static extern uint MapVirtualKeyW(uint uCode, uint uMapType);

        [DllImport("user32.dll")]
        private static extern int GetSystemMetrics(int nIndex);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern IntPtr OpenInputDesktop(uint dwFlags, bool fInherit, uint dwDesiredAccess);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool SetThreadDesktop(IntPtr hDesktop);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool CloseDesktop(IntPtr hDesktop);
    }
}
