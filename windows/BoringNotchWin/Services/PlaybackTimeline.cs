using System;

namespace BoringNotchWin.Services
{
    // Only a real player sample can establish a position. Wall-clock timestamps from
    // some SMTC providers are stale after a scrub. Interpolate with monotonic time.
    internal sealed class PlaybackTimeline
    {
        private string _key = "";
        private double _raw, _position;
        private long _tick;
        private DateTimeOffset _stamp;
        private bool _playing;

        internal static double Bound(double value, double duration) =>
            !double.IsFinite(value) ? 0 : Math.Clamp(value, 0, duration > 1 ? duration : double.MaxValue);

        internal double Observe(string key, double raw, double duration, DateTimeOffset stamp,
            bool playing, double rate, long tick, DateTimeOffset now)
        {
            bool changed = _key != key;
            bool moved = Math.Abs(raw - _raw) > 0.001;
            bool resumed = playing && !_playing && !changed;
            if (changed || moved || stamp != _stamp)
            {
                double age = (now - stamp).TotalSeconds;
                // Only compensate for delivery latency. Never add the entire elapsed time
                // since the beginning of the song to a newly reported seek.
                _position = raw;
                if (playing && !resumed && age > 0 && age < 1 && (changed || stamp != _stamp))
                    _position += age * rate;
            }
            else if (_playing && playing)
            {
                _position += Math.Clamp((tick - _tick) / 1000.0, 0, 2) * rate;
            }
            _tick = tick;
            _stamp = stamp;
            _playing = playing;
            _key = key;
            _raw = raw;
            return _position = Bound(_position, duration);
        }

        internal void Reset() => _key = "";

        internal static bool Confirmed(double? before, double? after, double target, double tolerance)
        {
            if (after is not double actual || !double.IsFinite(actual) || !double.IsFinite(target)) return false;
            if (Math.Abs(actual - target) > tolerance) return false;
            return before is not double old || Math.Abs(old - target) <= tolerance ||
                Math.Abs(actual - target) < Math.Abs(old - target);
        }
    }
}
