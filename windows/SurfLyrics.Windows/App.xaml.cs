using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Threading;
using Microsoft.Win32;
using Forms = System.Windows.Forms;

namespace SurfLyrics.Windows;

public partial class App : System.Windows.Application
{
    private static readonly JsonSerializerOptions IndentedJson = new() { WriteIndented = true };

    public Preferences Settings { get; private set; } = new();
    public bool Exiting { get; private set; }
    private readonly CancellationTokenSource lifetime = new();
    private readonly MediaSessionReader media = new();
    private readonly SpotifyClient spotify = new();
    private readonly HttpClient http = new(new SocketsHttpHandler
    {
        UseCookies = false,
        PooledConnectionLifetime = TimeSpan.FromMinutes(5)
    })
    {
        Timeout = TimeSpan.FromSeconds(10),
        MaxResponseContentBufferSize = 1_000_000
    };
    private readonly LrclibProvider lrclib;
    private readonly MusixmatchProvider musixmatch;
    private LyricsService service = null!;
    private TaskbarWindow? taskbar;
    private Forms.NotifyIcon? tray;
    private Mutex? instance;
    private PlaybackSnapshot? playback;
    private string? currentTrackIdentity;
    private TimedLyrics? lyrics;
    private CancellationTokenSource? lyricRequest;
    private bool loading;
    private string? issue;
    private DateTimeOffset nextRetry;
    private DateTimeOffset nextConnect;
    private Task? connectTask;
    private bool mediaApiAvailable;
    private DispatcherTimer? lyricTimer;
    private DispatcherTimer? syncTimer;
    private bool isRefreshInFlight;
    private bool needsTrailingRefresh;
    private ProbeMode? pendingProbeMode;
    private long lastSyncTimestamp;
    private string? lastTrayText;
    private string? diagnosticPath;

    public App()
    {
        lrclib = new(http);
        musixmatch = new(http);
    }

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        bool diagnostics = e.Args.Length == 2 && e.Args[0] == "--diagnostics";
        if (!diagnostics)
        {
            instance = new Mutex(true, @"Local\SurfLyrics.Windows", out bool first);
            if (!first) { Shutdown(); return; }
        }
        else diagnosticPath = Path.GetFullPath(e.Args[1]);
        Settings = Preferences.Load();
        http.DefaultRequestHeaders.UserAgent.ParseAdd("SurfLyrics/1.0 (https://github.com/aloedawn/surflyrics)");
        BuildService();
        taskbar = new(this);
        CreateTray();
        lyricTimer = new DispatcherTimer(DispatcherPriority.Render, Dispatcher) { IsEnabled = false };
        lyricTimer.Tick += (_, _) => OnLyricTimerTick();
        syncTimer = new DispatcherTimer(DispatcherPriority.Background, Dispatcher) { IsEnabled = false };
        syncTimer.Tick += (_, _) => OnSyncTimerTick();
        media.PlaybackChanged += OnMediaPlaybackChanged;
        media.SpotifySessionLost += OnSpotifySessionLost;
        SystemEvents.PowerModeChanged += OnPowerModeChanged;
        _ = ServeSettingsAsync();
        RequestPlaybackRefresh(ProbeMode.FullMetadata);
        if (diagnostics) _ = FinishDiagnosticsAsync();
    }

    private void BuildService()
    {
        var providers = new List<ILyricsProvider>();
        if (Settings.SpotifyLyrics) providers.Add(spotify);
        if (Settings.Lrclib) providers.Add(lrclib);
        if (Settings.Musixmatch) providers.Add(musixmatch);
        service = new(providers);
    }

    private void CreateTray()
    {
        var menu = NativeMenu.Create();
        menu.Items.Add("설정", null, (_, _) => Dispatcher.Invoke(OpenSettings));
        menu.Items.Add("재생 / 일시정지", null, (_, _) => Dispatcher.Invoke(() => _ = TogglePlaybackAsync()));
        menu.Items.Add("가사 다시 불러오기", null, (_, _) => Dispatcher.Invoke(() => ReloadLyrics()));
        menu.Items.Add(new Forms.ToolStripSeparator());
        menu.Items.Add("종료", null, (_, _) => Dispatcher.Invoke(ExitApp));
        var resource = GetResourceStream(new Uri("pack://application:,,,/Assets/SurfLyrics.ico"));
        using var stream = resource.Stream;
        tray = new Forms.NotifyIcon { Icon = new Icon(stream), Text = "SurfLyrics", ContextMenuStrip = menu, Visible = true };
    }

    private void OnMediaPlaybackChanged(ProbeMode mode)
    {
        if (!Exiting)
            Dispatcher.BeginInvoke(() => RequestPlaybackRefresh(mode));
    }

    private void OnSpotifySessionLost()
    {
        spotify.InvalidateEndpoint();
    }

    private void OnPowerModeChanged(object sender, PowerModeChangedEventArgs e)
    {
        if (!Exiting && e.Mode == PowerModes.Resume)
            Dispatcher.BeginInvoke(() => RequestPlaybackRefresh(ProbeMode.FullMetadata));
    }

    private void RequestPlaybackRefresh(ProbeMode mode)
    {
        if (Exiting) return;
        pendingProbeMode = pendingProbeMode.HasValue ? pendingProbeMode.Value.Merge(mode) : mode;
        if (isRefreshInFlight)
        {
            needsTrailingRefresh = true;
            return;
        }

        isRefreshInFlight = true;
        var requestedMode = pendingProbeMode.Value;
        pendingProbeMode = null;
        long? expectedProgressMs = requestedMode == ProbeMode.PositionOnly && playback is { IsPlaying: true }
            ? playback.PositionNow
            : null;
        _ = RunPlaybackRefreshAsync(requestedMode, expectedProgressMs);
    }

    private async Task RunPlaybackRefreshAsync(ProbeMode mode, long? expectedProgressMs)
    {
        PlaybackSnapshot? snapshot = null;
        Exception? error = null;
        try
        {
            snapshot = await media.ReadAsync(mode, expectedProgressMs, lifetime.Token);
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested)
        {
            isRefreshInFlight = false;
            return;
        }
        catch (Exception ex) when (ex is COMException or InvalidOperationException or TimeoutException or UnauthorizedAccessException)
        {
            error = ex;
        }

        if (Exiting)
        {
            isRefreshInFlight = false;
            return;
        }

        FinishPlaybackRefresh(snapshot, error);
    }

    private void FinishPlaybackRefresh(PlaybackSnapshot? snapshot, Exception? error)
    {
        isRefreshInFlight = false;
        if (error != null)
        {
            // A failed probe must not keep advancing the previous track's lyrics.
            lyricTimer?.Stop();
            lyricRequest?.Cancel();
            playback = null;
            currentTrackIdentity = null;
            lyrics = null;
            loading = false;
            nextRetry = default;
            issue = "음악 앱의 미디어 정보를 읽지 못했습니다. 잠시 후 다시 확인합니다.";
            Render();
            ScheduleSyncTimer(TimeSpan.FromSeconds(15));
        }
        else if (snapshot == null)
        {
            mediaApiAvailable = true;
            lyricTimer?.Stop();
            lyricRequest?.Cancel();
            playback = null;
            currentTrackIdentity = null;
            lyrics = null;
            loading = false;
            issue = null;
            nextRetry = default;
            Render();
            UpdateTimers();
        }
        else
        {
            mediaApiAvailable = true;
            lastSyncTimestamp = Stopwatch.GetTimestamp();
            bool changed = snapshot.Track.Identity != currentTrackIdentity;
            playback = snapshot;
            currentTrackIdentity = snapshot.Track.Identity;
            if (changed)
            {
                lyricRequest?.Cancel();
                lyrics = null;
                loading = false;
                issue = null;
                nextRetry = default;
                StartLyrics(snapshot.Track);
            }
            else if (!loading && lyrics == null && nextRetry != default && DateTimeOffset.UtcNow >= nextRetry)
            {
                StartLyrics(snapshot.Track);
            }

            if (snapshot.Track.Player == "Spotify" && Settings.SpotifyLyrics && Settings.AutoConnectSpotify
                && DateTimeOffset.UtcNow >= nextConnect && connectTask is not { IsCompleted: false })
            {
                nextConnect = DateTimeOffset.UtcNow.AddMinutes(2);
                connectTask = AutoConnectAsync();
            }

            Render();
            UpdateTimers();
        }

        if (needsTrailingRefresh && !Exiting)
        {
            needsTrailingRefresh = false;
            RequestPlaybackRefresh(pendingProbeMode ?? ProbeMode.TrackAndState);
        }
    }

    private void StartLyrics(MusicTrack track)
    {
        lyricRequest?.Cancel(); lyricRequest?.Dispose();
        lyricRequest = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        loading = true; nextRetry = default;
        _ = LoadLyricsAsync(track, lyricRequest.Token);
    }

    private async Task LoadLyricsAsync(MusicTrack track, CancellationToken ct)
    {
        try
        {
            var result = await service.FetchAsync(track, ct);
            if (ct.IsCancellationRequested || playback?.Track.Identity != track.Identity) return;
            lyrics = result.Lyrics;
            issue = result.Status == FetchStatus.TransientFailure ? "가사 연결을 확인하는 중" : result.Status == FetchStatus.NotFound ? "동기화 가사 없음" : null;
            if (result.Status == FetchStatus.TransientFailure) nextRetry = DateTimeOffset.UtcNow.AddSeconds(30);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) when (ex is IOException or COMException or InvalidOperationException)
        {
            if (!ct.IsCancellationRequested && playback?.Track.Identity == track.Identity)
            { issue = "가사를 불러오지 못했습니다"; nextRetry = DateTimeOffset.UtcNow.AddSeconds(30); }
        }
        finally
        {
            if (!ct.IsCancellationRequested && playback?.Track.Identity == track.Identity)
            {
                loading = false;
                Render();
                UpdateTimers();
            }
        }
    }

    private void UpdateTimers()
    {
        if (Exiting) return;
        ScheduleLyricTimer();
        var syncInterval = ComputeSyncInterval();
        if (syncInterval.HasValue) ScheduleSyncTimer(syncInterval.Value);
        else syncTimer?.Stop();
    }

    private void ScheduleLyricTimer()
    {
        if (lyricTimer == null || playback is not { IsPlaying: true } current || loading || lyrics == null)
        {
            lyricTimer?.Stop();
            return;
        }
        long posMs = current.PositionNow + Settings.OffsetMs;
        var nextTimeMs = lyrics.Lookup(posMs).NextLineTimeMs;
        if (!nextTimeMs.HasValue)
        {
            lyricTimer.Stop();
            return;
        }
        long delayMs = Math.Max(50, nextTimeMs.Value - posMs);
        lyricTimer.Stop();
        lyricTimer.Interval = TimeSpan.FromMilliseconds(delayMs);
        lyricTimer.Start();
    }

    private void OnLyricTimerTick()
    {
        lyricTimer?.Stop();
        if (Exiting || playback is not { IsPlaying: true } current || loading || lyrics == null) return;
        Render();
        ScheduleLyricTimer();
        if (lastSyncTimestamp != 0 && Stopwatch.GetElapsedTime(lastSyncTimestamp).TotalSeconds >= 1.5)
        {
            syncTimer?.Stop();
            RequestPlaybackRefresh(SyncProbeMode(current));
        }
    }

    private TimeSpan? ComputeSyncInterval()
    {
        if (playback is not { } current)
            return mediaApiAvailable && media.HasEventsSubscribed ? null : TimeSpan.FromSeconds(15);
        if (!current.IsPlaying)
            return TimeSpan.FromSeconds(15);
        if (loading)
            return TimeSpan.FromSeconds(5);

        long posMs = current.PositionNow;
        if (lyrics != null)
        {
            if (current.Track.DurationMs > 0)
            {
                double remaining = Math.Max(0, current.Track.DurationMs - posMs) / 1000.0;
                if (remaining < 8.0)
                    return TimeSpan.FromSeconds(Math.Max(0.5, remaining + 0.2));
            }
            return TimeSpan.FromSeconds(2.0);
        }

        double missingSeconds = current.Track.DurationMs > 0
            ? Math.Clamp(Math.Max(0, current.Track.DurationMs - posMs) / 1000.0 + 0.5, 1.0, 15.0)
            : 15.0;
        if (nextRetry != default)
        {
            double retrySeconds = Math.Max(0.5, (nextRetry - DateTimeOffset.UtcNow).TotalSeconds);
            missingSeconds = Math.Min(missingSeconds, retrySeconds);
        }
        return TimeSpan.FromSeconds(missingSeconds);
    }

    private void ScheduleSyncTimer(TimeSpan interval)
    {
        if (syncTimer == null || Exiting) return;
        syncTimer.Stop();
        syncTimer.Interval = interval;
        syncTimer.Start();
    }

    private void OnSyncTimerTick()
    {
        syncTimer?.Stop();
        if (Exiting) return;
        RequestPlaybackRefresh(playback is { } current ? SyncProbeMode(current) : ProbeMode.TrackAndState);
    }

    private ProbeMode SyncProbeMode(PlaybackSnapshot current)
    {
        if (!current.IsPlaying || loading || lyrics == null) return ProbeMode.TrackAndState;
        if (current.Track.DurationMs > 0)
        {
            double remaining = Math.Max(0, current.Track.DurationMs - current.PositionNow) / 1000.0;
            if (remaining < 8.0) return ProbeMode.TrackAndState;
        }
        return ProbeMode.PositionOnly;
    }

    private async Task AutoConnectAsync()
    {
        try
        {
            if (!await spotify.IsReadyAsync(lifetime.Token))
            {
                await ConnectSpotifyAsync();

            }
        }
        catch (OperationCanceledException) { }
    }

    public async Task<string> ConnectSpotifyAsync()
    {
        try
        {
            var message = await spotify.ConnectAsync(lifetime.Token);
            ReloadLyrics(clearAllCache: true);
            return message;
        }
        catch (Exception ex) when (ex is System.ComponentModel.Win32Exception or IOException or InvalidOperationException or System.Net.NetworkInformation.NetworkInformationException or OperationCanceledException or TimeoutException or COMException)
        { return "Spotify 연결을 준비하지 못했습니다. 다른 가사 소스로 계속합니다."; }
    }

    public async Task TogglePlaybackAsync()
    {
        try { await media.TogglePlaybackAsync(); }
        catch (Exception ex) when (ex is COMException or InvalidOperationException or TimeoutException) { issue = "음악 앱에서 재생을 조작해 주세요"; }
    }
    public void Render(bool forceLayout = false)
    {
        if (Exiting) return;
        taskbar?.Render(playback, lyrics, loading, forceLayout);
        if (tray != null)
        {
            var text = playback == null ? "SurfLyrics · 음악을 기다리는 중" : "SurfLyrics · " + playback.Track.Title;
            var bounded = text[..Math.Min(63, text.Length)];
            if (bounded != lastTrayText)
            {
                lastTrayText = bounded;
                tray.Text = bounded;
            }
        }
    }
    public bool SaveSettings() => Settings.Save();
    public void ReloadLyrics(bool clearAllCache = false)
    {
        lyricRequest?.Cancel();
        lyricTimer?.Stop();
        if (clearAllCache)
        {
            BuildService();
            service.Clear();
        }
        else if (playback != null)
        {
            service.Invalidate(playback.Track);
        }
        lyrics = null; issue = null; loading = false; nextRetry = default;
        if (playback != null) StartLyrics(playback.Track);
        Render(forceLayout: true);
        UpdateTimers();
    }
    private async Task FinishDiagnosticsAsync()
    {
        await Task.Delay(15_000);
        OpenSettings();
        await Task.Delay(2500);
        bool settingsLoaded = settingsReady;
        CloseSettings();
        File.WriteAllText(diagnosticPath!, JsonSerializer.Serialize(new { taskbarLoaded = taskbar?.IsLoaded == true, trayVisible = tray?.Visible == true,
            mediaApiAvailable, supportedSessions = media.SupportedSessionCount, hasTrack = playback != null,
            playbackPlayer = playback?.Track.Player, isPlaying = playback?.IsPlaying, lyricsSource = lyrics?.Source,
            syncedLineCount = lyrics?.Lines.Count ?? 0, settingsLoaded, clickThrough = taskbar?.ClickThrough == true,
            taskbarLocated = taskbar?.TaskbarLocated == true, taskbarVisible = taskbar?.IsVisible == true,
            trayIconColored = TrayIconHasColor(), spotifyBridgeEmbedded = true, pretendardJpBundled = LyricFont.Bundled, spotifyStoreDetected = SpotifyActivation.Find(null)?.AppId != null, osVersion = Environment.OSVersion.Version.ToString() }, IndentedJson));
        ExitApp();
    }
    private bool TrayIconHasColor()
    {
        if (tray?.Icon == null) return false;
        using var bitmap = tray.Icon.ToBitmap();
        for (int y = 0; y < bitmap.Height; y++)
            for (int x = 0; x < bitmap.Width; x++)
            {
                var pixel = bitmap.GetPixel(x, y);
                if (pixel.A > 128 && Math.Max(pixel.R, Math.Max(pixel.G, pixel.B)) -
                    Math.Min(pixel.R, Math.Min(pixel.G, pixel.B)) > 32) return true;
            }
        return false;
    }
    public void ExitApp()
    {
        if (Exiting) return;
        Exiting = true; CloseSettings(); lyricTimer?.Stop(); syncTimer?.Stop(); lifetime.Cancel(); lyricRequest?.Cancel();
        SaveSettings();
        Shutdown();
    }
    protected override void OnExit(ExitEventArgs e)
    {
        SystemEvents.PowerModeChanged -= OnPowerModeChanged;
        media.PlaybackChanged -= OnMediaPlaybackChanged;
        media.SpotifySessionLost -= OnSpotifySessionLost;
        media.Dispose();
        lifetime.Cancel(); lyricRequest?.Cancel(); tray?.Dispose(); http.Dispose(); spotify.Dispose(); instance?.Dispose();
        base.OnExit(e);
    }
}
