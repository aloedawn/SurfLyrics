namespace SurfLyrics.Core;

public sealed record MusicTrack(string Player, string Title, string Artist, string Album,
    long DurationMs, string? SpotifyId = null)
{
    public string Identity => string.Join('\u001f', Player, Title, Artist, Album, DurationMs);
}

public sealed record LyricsLine(long TimeMs, string Text);

public sealed record LyricsLookup(int Index, string? CurrentText, long? NextLineTimeMs);

public sealed record TimedLyrics(IReadOnlyList<LyricsLine> Lines, string Source)
{
    public int IndexAt(long positionMs)
    {
        int low = 0, high = Lines.Count - 1, found = -1;
        while (low <= high)
        {
            int mid = low + (high - low) / 2;
            if (Lines[mid].TimeMs <= positionMs) { found = mid; low = mid + 1; }
            else high = mid - 1;
        }
        return found;
    }

    public LyricsLookup Lookup(long positionMs)
    {
        int index = IndexAt(positionMs);
        string? currentText = index >= 0 ? Lines[index].Text : null;
        long? nextLineTimeMs = index + 1 < Lines.Count ? Lines[index + 1].TimeMs : null;
        return new(index, currentText, nextLineTimeMs);
    }

    public static bool IsInstrumental(string text)
    {
        foreach (var r in text.EnumerateRunes())
        {
            if (!Rune.IsWhiteSpace(r) && r.Value is not (0x266A or 0x266B or 0x266C or 0x2669 or 0x1F3B5 or 0x1F3B6 or 0xFE0E or 0xFE0F))
                return false;
        }
        return true;
    }
}

public enum FetchStatus { Found, NotFound, TransientFailure }
public sealed record LyricsResult(FetchStatus Status, TimedLyrics? Lyrics = null)
{
    public static LyricsResult Missing { get; } = new(FetchStatus.NotFound);
    public static LyricsResult Transient { get; } = new(FetchStatus.TransientFailure);
    public static LyricsResult FromLrc(string lrc, string source)
    {
        var lines = LrcParser.Parse(lrc);
        return lines.Any(l => !TimedLyrics.IsInstrumental(l.Text))
            ? new(FetchStatus.Found, new(lines, source)) : Missing;
    }
}

public interface ILyricsProvider
{
    Task<LyricsResult> FetchAsync(MusicTrack track, CancellationToken cancellationToken);
}

public static class LrcParser
{
    public static IReadOnlyList<LyricsLine> Parse(string lrc)
    {
        if (Encoding.UTF8.GetByteCount(lrc) > 1_000_000) return [];
        long offset = 0;
        var span = lrc.AsSpan();
        foreach (var line in span.EnumerateLines())
        {
            var trimmed = line.Trim();
            if (trimmed.StartsWith("[offset:", StringComparison.OrdinalIgnoreCase)
                && trimmed.EndsWith(']')
                && long.TryParse(trimmed[8..^1], NumberStyles.Integer, CultureInfo.InvariantCulture, out var value))
                offset = Math.Clamp(value, -60_000, 60_000);
        }

        var result = new List<LyricsLine>();
        var lineTimestamps = new List<(long Minutes, int Seconds, int Millis)>(4);
        foreach (var raw in span.EnumerateLines())
        {
            lineTimestamps.Clear();
            int pos = 0;
            int lastEnd = 0;
            while (pos < raw.Length)
            {
                int openRel = raw[pos..].IndexOf('[');
                if (openRel < 0) break;
                int open = pos + openRel;
                int closeRel = raw[(open + 1)..].IndexOf(']');
                if (closeRel < 0) break;
                int close = open + 1 + closeRel;
                if (TryParseTimestamp(raw[(open + 1)..close], out long minutes, out int seconds, out int millis))
                {
                    lineTimestamps.Add((minutes, seconds, millis));
                    lastEnd = close + 1;
                    pos = close + 1;
                }
                else
                {
                    pos = open + 1;
                }
            }

            if (lineTimestamps.Count == 0) continue;
            var textSpan = raw[lastEnd..].Trim();
            if (Encoding.UTF8.GetByteCount(textSpan) > 16_384) continue;
            string text = textSpan.ToString();
            foreach (var (minutes, seconds, millis) in lineTimestamps)
            {
                if (minutes > 1440 || seconds >= 60) continue;
                long time = minutes * 60_000 + seconds * 1000 + millis + offset;
                if (time is < 0 or > 86_400_000) continue;
                result.Add(new(time, text));
                if (result.Count > 10_000) return [];
            }
        }

        result.Sort((a, b) => a.TimeMs.CompareTo(b.TimeMs));
        return result;
    }

    private static bool TryParseTimestamp(ReadOnlySpan<char> tag, out long minutes, out int seconds, out int millis)
    {
        minutes = 0;
        seconds = 0;
        millis = 0;
        int colon = tag.IndexOf(':');
        if (colon <= 0) return false;
        if (!TryParseAsciiNonNegativeLong(tag[..colon], out minutes)) return false;

        var rest = tag[(colon + 1)..];
        int sep = rest.IndexOfAny('.', ':');
        if (sep >= 0)
        {
            var secSpan = rest[..sep];
            var fracSpan = rest[(sep + 1)..];
            if (secSpan.Length is 0 or > 2 || fracSpan.IsEmpty) return false;
            if (!TryParseAsciiNonNegativeInt(secSpan, out seconds)) return false;
            if (!TryParseFractionMillis(fracSpan, out millis)) return false;
            return true;
        }

        if (rest.Length is 0 or > 2) return false;
        return TryParseAsciiNonNegativeInt(rest, out seconds);
    }

    private static bool TryParseAsciiNonNegativeLong(ReadOnlySpan<char> slice, out long value)
    {
        value = 0;
        if (slice.IsEmpty) return false;
        foreach (char c in slice)
        {
            if (c is < '0' or > '9') return false;
            int digit = c - '0';
            if (value > (long.MaxValue - digit) / 10) return false;
            value = value * 10 + digit;
        }
        return true;
    }

    private static bool TryParseAsciiNonNegativeInt(ReadOnlySpan<char> slice, out int value)
    {
        value = 0;
        if (slice.IsEmpty) return false;
        foreach (char c in slice)
        {
            if (c is < '0' or > '9') return false;
            int digit = c - '0';
            if (value > (int.MaxValue - digit) / 10) return false;
            value = value * 10 + digit;
        }
        return true;
    }

    private static bool TryParseFractionMillis(ReadOnlySpan<char> slice, out int millis)
    {
        millis = 0;
        int multiplier = 100;
        foreach (char c in slice)
        {
            if (c is < '0' or > '9') return false;
            if (multiplier > 0)
            {
                millis += (c - '0') * multiplier;
                multiplier /= 10;
            }
        }
        return true;
    }
}

public static class JsonFields
{
    public static JsonElement At(this JsonElement item, params string[] path)
    {
        foreach (var key in path)
            if (item.ValueKind != JsonValueKind.Object || !item.TryGetProperty(key, out item)) return default;
        return item;
    }
    public static string Text(this JsonElement item) => item.ValueKind == JsonValueKind.String ? item.GetString() ?? "" : "";
    public static double Number(this JsonElement item) =>
        double.TryParse(item.ToString(), NumberStyles.Float, CultureInfo.InvariantCulture, out var value) && double.IsFinite(value) ? value : 0;
}
