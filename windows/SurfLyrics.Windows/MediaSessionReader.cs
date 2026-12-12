using System.Runtime.InteropServices;
using Windows.Media.Control;

namespace SurfLyrics.Windows;

public enum ProbeMode
{
    PositionOnly = 0,
    TrackAndState = 1,
    FullMetadata = 2
}

public static class ProbeModeExtensions
{
    public static ProbeMode Merge(this ProbeMode current, ProbeMode incoming) =>
        (ProbeMode)Math.Max((int)current, (int)incoming);
}

public sealed record PlaybackSnapshot(MusicTrack Track, long PositionMs, bool IsPlaying, long SampledTimestamp)
{
    public long PositionAt(long timestamp)
    {
        long elapsedMs = IsPlaying ? Math.Max(0, (long)Stopwatch.GetElapsedTime(SampledTimestamp, timestamp).TotalMilliseconds) : 0;
        long max = Track.DurationMs > 0 ? Track.DurationMs : 86_400_000;
        return Math.Clamp(PositionMs + elapsedMs, 0, max);
    }

    public long PositionNow => PositionAt(Stopwatch.GetTimestamp());
}

public sealed class MediaSessionReader : IDisposable
{
    private const long PositionMaxDriftMs = 1_000;
    private const long StallElapsedThresholdMs = 1_100;
    private const long EndOfTrackGuardMs = 1_500;

    private readonly Lock stateLock = new();
    private GlobalSystemMediaTransportControlsSessionManager? manager;
    private GlobalSystemMediaTransportControlsSession? selected;
    private MusicTrack? cachedTrack;
    private long cachedLastPositionMs;
    private bool cachedIsPlaying;
    private bool metadataDirty = true;
    private bool eventsSubscribed;
    private bool hadSpotifySession;
    private bool disposed;

    public int SupportedSessionCount { get; private set; }
    public bool HasEventsSubscribed => eventsSubscribed;
    public event Action<ProbeMode>? PlaybackChanged;
    public event Action? SpotifySessionLost;

    private static string? Player(string id) => id.Contains("spotify", StringComparison.OrdinalIgnoreCase) ? "Spotify"
        : id.Contains("AppleMusic", StringComparison.OrdinalIgnoreCase) || id.Contains("iTunes", StringComparison.OrdinalIgnoreCase) ? "Apple Music" : null;

    public Task<PlaybackSnapshot?> ReadAsync(CancellationToken ct) =>
        ReadAsync(ProbeMode.FullMetadata, null, ct);

    public async Task<PlaybackSnapshot?> ReadAsync(ProbeMode mode, long? expectedProgressMs, CancellationToken ct)
    {
        if (manager == null)
        {
            var created = await GlobalSystemMediaTransportControlsSessionManager.RequestAsync().AsTask(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            lock (stateLock)
            {
                if (manager == null && !disposed)
                {
                    manager = created;
                    manager.SessionsChanged += OnSessionsChanged;
                    manager.CurrentSessionChanged += OnCurrentSessionChanged;
                    eventsSubscribed = true;
                }
            }
        }

        if (mode == ProbeMode.PositionOnly && expectedProgressMs.HasValue && TryFastPositionOnly(expectedProgressMs.Value, out var fastSnapshot))
            return fastSnapshot;

        var currentManager = manager!;
        var sessions = currentManager.GetSessions().Where(s => Player(s.SourceAppUserModelId) != null).ToArray();
        SupportedSessionCount = sessions.Length;

        bool hasSpotify = sessions.Any(s => Player(s.SourceAppUserModelId) == "Spotify");
        bool lostSpotify = false;
        lock (stateLock)
        {
            if (hadSpotifySession && !hasSpotify) lostSpotify = true;
            hadSpotifySession = hasSpotify;
        }
        if (lostSpotify) SpotifySessionLost?.Invoke();

        var currentId = currentManager.GetCurrentSession()?.SourceAppUserModelId;
        // A playing supported session wins over a paused one; preserve Windows' selected app on ties.
        var session = sessions.OrderByDescending(s => s.GetPlaybackInfo().PlaybackStatus == GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing)
            .ThenByDescending(s => s.SourceAppUserModelId == currentId).FirstOrDefault();
        if (session == null)
        {
            UpdateSelectedSession(null, null, 0, false, dirty: true);
            return null;
        }

        GlobalSystemMediaTransportControlsSession? prevSession;
        MusicTrack? prevTrack;
        bool isDirty;
        lock (stateLock)
        {
            prevSession = selected;
            prevTrack = cachedTrack;
            isDirty = metadataDirty;
        }

        if (mode != ProbeMode.FullMetadata && !isDirty && ReferenceEquals(session, prevSession) && prevTrack != null)
        {
            var playbackFast = session.GetPlaybackInfo();
            var timelineFast = session.GetTimelineProperties();
            var (playingFast, durationFast, positionFast) = ReadTiming(playbackFast, timelineFast);
            if (durationFast == prevTrack.DurationMs && !string.IsNullOrWhiteSpace(prevTrack.Title))
            {
                UpdateSelectedSession(session, prevTrack, positionFast, playingFast, dirty: false);
                return new(prevTrack, positionFast, playingFast, Stopwatch.GetTimestamp());
            }
        }

        var info = await session.TryGetMediaPropertiesAsync().AsTask(ct).WaitAsync(TimeSpan.FromSeconds(3), ct);
        var playback = session.GetPlaybackInfo();
        var timeline = session.GetTimelineProperties();
        if (string.IsNullOrWhiteSpace(info.Title))
        {
            UpdateSelectedSession(session, null, 0, false, dirty: true);
            return null;
        }

        var (playing, duration, position) = ReadTiming(playback, timeline);
        var track = new MusicTrack(Player(session.SourceAppUserModelId)!, info.Title.Trim(), info.Artist.Trim(), info.AlbumTitle.Trim(), duration);
        UpdateSelectedSession(session, track, position, playing, dirty: false);
        return new(track, position, playing, Stopwatch.GetTimestamp());
    }

    private bool TryFastPositionOnly(long expectedProgressMs, out PlaybackSnapshot? snapshot)
    {
        snapshot = null;
        GlobalSystemMediaTransportControlsSession? session;
        MusicTrack? track;
        long lastPos;
        bool wasPlaying;
        bool dirty;
        lock (stateLock)
        {
            session = selected;
            track = cachedTrack;
            lastPos = cachedLastPositionMs;
            wasPlaying = cachedIsPlaying;
            dirty = metadataDirty;
        }

        if (dirty || session == null || track == null || !wasPlaying || string.IsNullOrWhiteSpace(track.Title))
            return false;

        try
        {
            var playback = session.GetPlaybackInfo();
            var timeline = session.GetTimelineProperties();
            var (playing, duration, position) = ReadTiming(playback, timeline);
            if (!playing || duration != track.DurationMs) return false;

            long driftMs = Math.Abs(position - expectedProgressMs);
            long expectedAdvanceMs = expectedProgressMs - lastPos;
            bool appearsStalled = expectedAdvanceMs >= StallElapsedThresholdMs && position <= lastPos;
            bool nearEndOfTrack = duration > 0 && position >= Math.Max(0, duration - EndOfTrackGuardMs);
            if (driftMs > PositionMaxDriftMs || appearsStalled || nearEndOfTrack)
                return false;

            lock (stateLock)
            {
                if (ReferenceEquals(selected, session) && !metadataDirty)
                {
                    cachedLastPositionMs = position;
                    cachedIsPlaying = true;
                }
            }
            snapshot = new(track, position, true, Stopwatch.GetTimestamp());
            return true;
        }
        catch (Exception ex) when (ex is COMException or InvalidOperationException or UnauthorizedAccessException)
        {
            return false;
        }
    }

    private static (bool Playing, long DurationMs, long PositionMs) ReadTiming(
        GlobalSystemMediaTransportControlsSessionPlaybackInfo playback,
        GlobalSystemMediaTransportControlsSessionTimelineProperties timeline)
    {
        bool playing = playback.PlaybackStatus == GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing;
        long duration = Math.Max(0, (long)(timeline.EndTime - timeline.StartTime).TotalMilliseconds);
        long position = Math.Max(0, (long)(timeline.Position - timeline.StartTime).TotalMilliseconds);
        var now = DateTimeOffset.UtcNow;
        // A zero/default timestamp is reported by some players and must never extrapolate from 1601.
        if (playing && timeline.LastUpdatedTime.Year >= 2000 && timeline.LastUpdatedTime <= now)
            position += (long)Math.Min(86_400_000, (now - timeline.LastUpdatedTime).TotalMilliseconds);
        long clamped = Math.Clamp(position, 0, duration > 0 ? duration : 86_400_000);
        return (playing, duration, clamped);
    }

    private void UpdateSelectedSession(
        GlobalSystemMediaTransportControlsSession? nextSession,
        MusicTrack? track,
        long positionMs,
        bool isPlaying,
        bool dirty)
    {
        lock (stateLock)
        {
            if (!ReferenceEquals(selected, nextSession))
            {
                if (selected != null)
                {
                    selected.MediaPropertiesChanged -= OnSessionMediaPropertiesChanged;
                    selected.PlaybackInfoChanged -= OnSessionStateChanged;
                    selected.TimelinePropertiesChanged -= OnSessionStateChanged;
                }
                selected = nextSession;
                if (selected != null && !disposed)
                {
                    selected.MediaPropertiesChanged += OnSessionMediaPropertiesChanged;
                    selected.PlaybackInfoChanged += OnSessionStateChanged;
                    selected.TimelinePropertiesChanged += OnSessionStateChanged;
                }
            }
            cachedTrack = track;
            cachedLastPositionMs = positionMs;
            cachedIsPlaying = isPlaying;
            metadataDirty = dirty;
        }
    }

    private void OnSessionsChanged(GlobalSystemMediaTransportControlsSessionManager sender, SessionsChangedEventArgs args)
    {
        bool lostSpotify = false;
        try
        {
            var sessions = sender.GetSessions();
            bool hasSpotify = false;
            foreach (var s in sessions)
            {
                if (Player(s.SourceAppUserModelId) == "Spotify") { hasSpotify = true; break; }
            }
            lock (stateLock)
            {
                metadataDirty = true;
                if (hadSpotifySession && !hasSpotify) lostSpotify = true;
                hadSpotifySession = hasSpotify;
            }
        }
        catch (Exception ex) when (ex is COMException or InvalidOperationException)
        {
            lock (stateLock) metadataDirty = true;
        }
        if (lostSpotify) SpotifySessionLost?.Invoke();
        PlaybackChanged?.Invoke(ProbeMode.FullMetadata);
    }

    private void OnCurrentSessionChanged(GlobalSystemMediaTransportControlsSessionManager sender, CurrentSessionChangedEventArgs args)
    {
        lock (stateLock) metadataDirty = true;
        PlaybackChanged?.Invoke(ProbeMode.FullMetadata);
    }

    private void OnSessionMediaPropertiesChanged(GlobalSystemMediaTransportControlsSession sender, MediaPropertiesChangedEventArgs args)
    {
        lock (stateLock) metadataDirty = true;
        PlaybackChanged?.Invoke(ProbeMode.FullMetadata);
    }

    private void OnSessionStateChanged(GlobalSystemMediaTransportControlsSession sender, object args)
    {
        PlaybackChanged?.Invoke(ProbeMode.TrackAndState);
    }

    public async Task TogglePlaybackAsync()
    {
        GlobalSystemMediaTransportControlsSession? session;
        lock (stateLock) session = selected;
        if (session != null) await session.TryTogglePlayPauseAsync().AsTask().WaitAsync(TimeSpan.FromSeconds(3));
    }

    public void Dispose()
    {
        lock (stateLock)
        {
            if (disposed) return;
            disposed = true;
            if (manager != null)
            {
                manager.SessionsChanged -= OnSessionsChanged;
                manager.CurrentSessionChanged -= OnCurrentSessionChanged;
            }
            if (selected != null)
            {
                selected.MediaPropertiesChanged -= OnSessionMediaPropertiesChanged;
                selected.PlaybackInfoChanged -= OnSessionStateChanged;
                selected.TimelinePropertiesChanged -= OnSessionStateChanged;
                selected = null;
            }
            cachedTrack = null;
        }
    }
}
