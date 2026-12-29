namespace SurfLyrics.SettingsUi;

// The Rust host owns persistence. Keep these JSON fields aligned with rust/windows/src/settings.rs.
public sealed class Preferences
{
    public bool SpotifyLyrics { get; set; } = true;
    public bool Lrclib { get; set; } = true;
    public bool Musixmatch { get; set; } = true;
    public bool AutoConnectSpotify { get; set; }
    public bool TaskbarLyrics { get; set; } = true;
    public bool FadeLyrics { get; set; } = true;
    public double TaskbarFontSize { get; set; } = 13;
    public int OffsetMs { get; set; }
}

// Private, current-user-only pipe. No credentials or track/lyric text cross it.
public sealed record SettingsRequest(string Action, Preferences? Settings = null, bool StartAtLogin = false);
public sealed record SettingsResponse(bool Success, string Message, Preferences? Settings = null, bool StartAtLogin = false);
