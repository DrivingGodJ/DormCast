namespace DormCast.Receiving;

// Four-timestamp NTP-style monotonic clock tracker for /stream native timeline playback.
public sealed class TimelineClock
{
    public sealed record Sample(double AtMs, double RttMs, double OffsetMs);

    readonly object _gate = new();
    readonly List<Sample> _samples = [];
    double? _lastGoodOffset;

    public Sample? Best
    {
        get
        {
            lock (_gate)
            {
                Sample? best = null;
                foreach (var s in _samples)
                    if (best == null || s.RttMs < best.RttMs) best = s;
                return best;
            }
        }
    }

    public int SampleCount { get { lock (_gate) return _samples.Count; } }

    public bool Ready
    {
        get
        {
            lock (_gate)
            {
                if (_lastGoodOffset.HasValue) return true;
                if (_samples.Count < 3) return false;
                Sample? best = null;
                foreach (var s in _samples)
                    if (best == null || s.RttMs < best.RttMs) best = s;
                return best is { RttMs: <= 100 };
            }
        }
    }

    public bool Observe(double t0, double t1, double t2, double t3)
    {
        if (!double.IsFinite(t0) || !double.IsFinite(t1) || !double.IsFinite(t2) || !double.IsFinite(t3)) return false;
        if (t3 < t0 || t2 < t1) return false;
        var rtt = (t3 - t0) - (t2 - t1);
        if (rtt is < -1 or > 1000) return false;
        var offset = ((t1 - t0) + (t2 - t3)) / 2.0;
        lock (_gate)
        {
            _samples.Add(new Sample(t3, Math.Max(0, rtt), offset));
            _samples.RemoveAll(s => t3 - s.AtMs > 30000);
            if (_samples.Count > 24)
                _samples.RemoveRange(0, _samples.Count - 24);
            if (_samples.Count >= 3)
            {
                Sample? best = null;
                foreach (var s in _samples)
                    if (best == null || s.RttMs < best.RttMs) best = s;
                if (best is { RttMs: <= 100 })
                    _lastGoodOffset = best.OffsetMs;
            }
        }
        return true;
    }

    public void Clear()
    {
        lock (_gate)
        {
            _samples.Clear();
            _lastGoodOffset = null;
        }
    }

    public double? ServerNowMs(double localNowMs)
    {
        lock (_gate)
        {
            if (_samples.Count >= 3)
            {
                Sample? best = null;
                foreach (var s in _samples)
                    if (best == null || s.RttMs < best.RttMs) best = s;
                if (best is { RttMs: <= 100 })
                {
                    _lastGoodOffset = best.OffsetMs;
                    return localNowMs + best.OffsetMs;
                }
            }
            return _lastGoodOffset is { } last ? localNowMs + last : null;
        }
    }

    // Proportional rate pull tracks the timeline smoothly (+/- 1.5% max) without triggering
    // audible pitch warble, snapping cleanly when discontinuities exceed 150ms.
    public static double ComputePlaybackStep(double cursorFrames, double desiredFrames, out bool snap)
    {
        if (!double.IsFinite(cursorFrames) || !double.IsFinite(desiredFrames))
        {
            snap = true;
            return 1.0;
        }
        if (Math.Abs(desiredFrames - cursorFrames) > 48000.0 * 0.15)
        {
            snap = true;
            return 1.0;
        }
        snap = false;
        return 1.0 + Math.Clamp((desiredFrames - cursorFrames) / 24000.0, -0.015, 0.015);
    }
}
