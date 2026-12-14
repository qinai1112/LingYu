using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Windows.Media;

namespace BoringNotchWin.Services
{
    public readonly struct SpringSpec
    {
        public double Response { get; }
        public double DampingFraction { get; }

        public SpringSpec(double response, double dampingFraction)
        {
            Response = Math.Max(0.05, response);
            DampingFraction = Math.Max(0.15, dampingFraction);
        }

        // Matches macOS Phase 1 unified spring parameters:
        // Open = snappy micro-bounce, Close = crisp zero-overshoot, Bubble = smooth detached slide
        public static readonly SpringSpec Open = new(0.34, 0.80);
        public static readonly SpringSpec Close = new(0.34, 0.98);
        public static readonly SpringSpec Bubble = new(0.34, 0.80);
        public static readonly SpringSpec Hover = new(0.24, 0.82);
        public static readonly SpringSpec Content = new(0.30, 0.92);
    }

    /// <summary>
    /// Exact analytical second-order damped harmonic oscillator driven by CompositionTarget.Rendering.
    /// - Automatically renders at native display refresh rate (60 / 120 / 144 / 240Hz).
    /// - Interruptible with continuous velocity preservation (zero teleport or jump-back).
    /// - Unconditionally stable even across transient frame hitches (dt clamped <= 33ms).
    /// - Zero idle overhead: immediately unsubscribes from CompositionTarget.Rendering once settled.
    /// </summary>
    public sealed class SpringAnimator : IDisposable
    {
        private sealed class Channel
        {
            public double Value;
            public double Velocity;
            public double Target;
            public SpringSpec Spec;
            public double PosEpsilon;
            public double VelEpsilon;
            public bool IsActive;
            public Action<double> OnUpdate = null!;
            public Action? OnSettled;
        }

        private readonly Dictionary<string, Channel> _channels = new(StringComparer.Ordinal);
        private readonly List<Action> _settledCallbacks = new();
        private readonly Stopwatch _clock = new();
        private double _lastTimestampSeconds;
        private bool _isAttached;
        private bool _disposed;

        /// <summary>
        /// Optional callback invoked once per rendered frame after all active channels update
        /// (ideal for refreshing a shared layout clip once per frame instead of once per property).
        /// </summary>
        public Action? AfterFrameCallback { get; set; }

        public bool IsRunning => _isAttached;

        public void SetImmediate(string key, double value, Action<double>? onUpdate = null)
        {
            if (_disposed) return;

            if (_channels.TryGetValue(key, out var ch))
            {
                ch.Value = value;
                ch.Target = value;
                ch.Velocity = 0;
                ch.IsActive = false;
                ch.OnSettled = null;
                if (onUpdate != null) ch.OnUpdate = onUpdate;
                ch.OnUpdate?.Invoke(value);
            }
            else if (onUpdate != null)
            {
                _channels[key] = new Channel
                {
                    Value = value,
                    Target = value,
                    Velocity = 0,
                    Spec = SpringSpec.Open,
                    PosEpsilon = 0.15,
                    VelEpsilon = 0.5,
                    IsActive = false,
                    OnUpdate = onUpdate
                };
                onUpdate(value);
            }

            DetachIfAllSettled();
        }

        public void AnimateTo(
            string key,
            double currentFallback,
            double target,
            SpringSpec spec,
            Action<double> onUpdate,
            double posEpsilon = 0.15,
            double velEpsilon = 0.5,
            Action? onSettled = null,
            double? forceStartValue = null)
        {
            if (_disposed) return;

            if (!_channels.TryGetValue(key, out var ch))
            {
                ch = new Channel
                {
                    Value = forceStartValue ?? currentFallback,
                    Velocity = 0,
                    Target = target,
                    Spec = spec,
                    PosEpsilon = posEpsilon,
                    VelEpsilon = velEpsilon,
                    OnUpdate = onUpdate,
                    OnSettled = onSettled
                };
                _channels[key] = ch;
            }
            else
            {
                if (forceStartValue.HasValue)
                {
                    ch.Value = forceStartValue.Value;
                    ch.Velocity = 0;
                }
                else if (!ch.IsActive)
                {
                    // Sync with externally changed value when idle, preserving zero residual velocity
                    ch.Value = currentFallback;
                    ch.Velocity = 0;
                }
                ch.Target = target;
                ch.Spec = spec;
                ch.PosEpsilon = posEpsilon;
                ch.VelEpsilon = velEpsilon;
                ch.OnUpdate = onUpdate;
                ch.OnSettled = onSettled;
            }

            if (Math.Abs(ch.Value - ch.Target) < ch.PosEpsilon && Math.Abs(ch.Velocity) < ch.VelEpsilon)
            {
                ch.Value = ch.Target;
                ch.Velocity = 0;
                ch.IsActive = false;
                var cb = ch.OnSettled;
                ch.OnSettled = null;
                ch.OnUpdate(ch.Value);
                AfterFrameCallback?.Invoke();
                cb?.Invoke();
                DetachIfAllSettled();
                return;
            }

            ch.IsActive = true;
            AttachIfNeeded();
        }

        public void Stop(string key)
        {
            if (_channels.TryGetValue(key, out var ch))
            {
                ch.IsActive = false;
                ch.Velocity = 0;
                ch.OnSettled = null;
                DetachIfAllSettled();
            }
        }

        public void StopAll()
        {
            foreach (var ch in _channels.Values)
            {
                ch.IsActive = false;
                ch.Velocity = 0;
                ch.OnSettled = null;
            }
            Detach();
        }

        public void Dispose()
        {
            if (_disposed) return;
            _disposed = true;
            StopAll();
            _channels.Clear();
            AfterFrameCallback = null;
        }

        private void AttachIfNeeded()
        {
            if (_isAttached || _disposed) return;
            _isAttached = true;
            _clock.Restart();
            _lastTimestampSeconds = 0;
            CompositionTarget.Rendering += OnRendering;
        }

        private void Detach()
        {
            if (!_isAttached) return;
            _isAttached = false;
            CompositionTarget.Rendering -= OnRendering;
            _clock.Stop();
        }

        private void DetachIfAllSettled()
        {
            if (!_isAttached) return;
            foreach (var ch in _channels.Values)
            {
                if (ch.IsActive) return;
            }
            Detach();
        }

        private void OnRendering(object? sender, EventArgs e)
        {
            if (_disposed)
            {
                Detach();
                return;
            }

            double nowSec = _clock.Elapsed.TotalSeconds;
            double dt = nowSec - _lastTimestampSeconds;
            _lastTimestampSeconds = nowSec;

            // WPF can raise Rendering twice in the same vblank; skip zero-dt duplicate ticks
            if (dt <= 0.0005) return;
            // Clamp dt <= 33ms so frame hitches never cause sudden jumps
            if (dt > 0.033) dt = 0.033;

            bool anyActive = false;
            bool anyUpdated = false;
            _settledCallbacks.Clear();

            foreach (var ch in _channels.Values)
            {
                if (!ch.IsActive) continue;

                StepAnalytical(ch, dt);
                anyUpdated = true;

                if (Math.Abs(ch.Value - ch.Target) < ch.PosEpsilon && Math.Abs(ch.Velocity) < ch.VelEpsilon)
                {
                    ch.Value = ch.Target;
                    ch.Velocity = 0;
                    ch.IsActive = false;
                    if (ch.OnSettled != null)
                    {
                        _settledCallbacks.Add(ch.OnSettled);
                        ch.OnSettled = null;
                    }
                }
                else
                {
                    anyActive = true;
                }

                ch.OnUpdate(ch.Value);
            }

            if (anyUpdated)
            {
                AfterFrameCallback?.Invoke();
            }

            if (!anyActive)
            {
                Detach();
            }

            if (_settledCallbacks.Count > 0)
            {
                // Copy before invoking in case a callback starts a new animation
                var pending = _settledCallbacks.ToArray();
                _settledCallbacks.Clear();
                foreach (var cb in pending)
                {
                    try { cb(); } catch { }
                }
            }
        }

        private static void StepAnalytical(Channel ch, double dt)
        {
            double omega = 2.0 * Math.PI / ch.Spec.Response;
            double zeta = ch.Spec.DampingFraction;
            double x0 = ch.Value - ch.Target;
            double v0 = ch.Velocity;

            double xNew;
            double vNew;

            if (zeta < 0.999)
            {
                // Underdamped harmonic oscillator
                double wd = omega * Math.Sqrt(1.0 - zeta * zeta);
                double decay = Math.Exp(-zeta * omega * dt);
                double a = x0;
                double b = (v0 + zeta * omega * x0) / wd;
                double cos = Math.Cos(wd * dt);
                double sin = Math.Sin(wd * dt);

                xNew = decay * (a * cos + b * sin);
                vNew = decay * ((b * wd - a * zeta * omega) * cos - (a * wd + b * zeta * omega) * sin);
            }
            else if (zeta <= 1.001)
            {
                // Critically damped
                double decay = Math.Exp(-omega * dt);
                double a = x0;
                double b = v0 + omega * x0;
                xNew = decay * (a + b * dt);
                vNew = decay * (b - omega * (a + b * dt));
            }
            else
            {
                // Overdamped
                double r = omega * Math.Sqrt(zeta * zeta - 1.0);
                double r1 = -zeta * omega + r;
                double r2 = -zeta * omega - r;
                double c1 = (v0 - r2 * x0) / (r1 - r2);
                double c2 = x0 - c1;
                double e1 = Math.Exp(r1 * dt);
                double e2 = Math.Exp(r2 * dt);

                xNew = c1 * e1 + c2 * e2;
                vNew = c1 * r1 * e1 + c2 * r2 * e2;
            }

            if (double.IsNaN(xNew) || double.IsInfinity(xNew))
            {
                ch.Value = ch.Target;
                ch.Velocity = 0;
            }
            else
            {
                ch.Value = ch.Target + xNew;
                ch.Velocity = double.IsNaN(vNew) || double.IsInfinity(vNew) ? 0 : vNew;
            }
        }
    }
}
