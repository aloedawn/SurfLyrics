namespace SurfLyrics.Core;

public sealed record LyricsCandidate(string Title, string Artist, string Album, long DurationMs);

// The same rejection gates, weights and ambiguity margin as the macOS matcher.
public static class CandidateMatcher
{
    private readonly record struct PreparedTrack(
        HashSet<string> EditionTags,
        string[] TitleTokens,
        string[] CleanTitleTokens,
        string[] ArtistTokens,
        string[] AlbumTokens,
        long DurationMs)
    {
        public static PreparedTrack Create(MusicTrack track)
        {
            var titleTokens = Tokens(track.Title);
            return new(
                Editions(track.Title),
                titleTokens,
                WithoutRemaster(titleTokens),
                Tokens(track.Artist),
                track.Album.Length > 0 ? Tokens(track.Album) : [],
                track.DurationMs);
        }
    }

    public static string[] Tokens(string text)
    {
        if (string.IsNullOrEmpty(text)) return [];
        var normalized = text.Normalize(NormalizationForm.FormKD);
        var tokens = new List<string>(8);
        var current = new StringBuilder(16);
        foreach (char raw in normalized)
        {
            if (CharUnicodeInfo.GetUnicodeCategory(raw) == UnicodeCategory.NonSpacingMark) continue;
            char ch = char.ToLowerInvariant(raw);
            if (char.IsLetterOrDigit(ch))
            {
                current.Append(ch);
            }
            else if (current.Length > 0)
            {
                var token = current.ToString();
                if (tokens.Count > 0 && token is "feat" or "ft" or "featuring")
                    return [.. tokens];
                tokens.Add(token);
                current.Clear();
            }
        }
        if (current.Length > 0)
        {
            var token = current.ToString();
            if (tokens.Count > 0 && token is "feat" or "ft" or "featuring")
                return [.. tokens];
            tokens.Add(token);
        }
        return [.. tokens];
    }

    private static string[] WithoutRemaster(string[] tokens)
    {
        bool hasRemaster = false;
        foreach (var t in tokens)
        {
            if (t is "remaster" or "remastered") { hasRemaster = true; break; }
        }
        if (!hasRemaster) return tokens;
        var filtered = new List<string>(tokens.Length);
        foreach (var t in tokens)
        {
            if (t is "remaster" or "remastered") continue;
            if (t.Length == 4 && t.All(char.IsDigit)) continue;
            filtered.Add(t);
        }
        return [.. filtered];
    }

    private static double Similarity(string[] left, string[] right)
    {
        if (left.Length == 0 || right.Length == 0) return 0;
        if (left.SequenceEqual(right)) return 1;
        var remaining = new Dictionary<string, int>(right.Length, StringComparer.Ordinal);
        foreach (var item in right)
            remaining[item] = remaining.GetValueOrDefault(item) + 1;
        int common = 0;
        foreach (var token in left)
        {
            if (remaining.TryGetValue(token, out int count) && count > 0)
            {
                common++;
                remaining[token] = count - 1;
            }
        }
        double dice = 2.0 * common / (left.Length + right.Length);
        return Math.Max(dice, .85 * Math.Max(EditSimilarity(string.Join(' ', left), string.Join(' ', right)),
            EditSimilarity(string.Concat(left), string.Concat(right))));
    }

    private static double EditSimilarity(string left, string right)
    {
        if (left.Length == 0 || right.Length == 0) return left == right ? 1 : 0;
        if (left == right) return 1;
        // Bound work for malformed provider metadata.
        int longestLength = Math.Max(left.Length, right.Length);
        if (longestLength > 512) return 0;

        int prefix = 0;
        int minCount = Math.Min(left.Length, right.Length);
        while (prefix < minCount && left[prefix] == right[prefix]) prefix++;

        int leftEnd = left.Length;
        int rightEnd = right.Length;
        while (leftEnd > prefix && rightEnd > prefix && left[leftEnd - 1] == right[rightEnd - 1])
        {
            leftEnd--;
            rightEnd--;
        }

        var leftSpan = left.AsSpan(prefix, leftEnd - prefix);
        var rightSpan = right.AsSpan(prefix, rightEnd - prefix);
        if (leftSpan.IsEmpty || rightSpan.IsEmpty)
            return 1.0 - (double)Math.Max(leftSpan.Length, rightSpan.Length) / longestLength;

        int rightLen = rightSpan.Length;
        Span<int> bufferA = stackalloc int[rightLen + 1];
        Span<int> bufferB = stackalloc int[rightLen + 1];
        for (int j = 0; j <= rightLen; j++) bufferA[j] = j;
        Span<int> previous = bufferA;
        Span<int> current = bufferB;

        for (int i = 0; i < leftSpan.Length; i++)
        {
            current[0] = i + 1;
            char lc = leftSpan[i];
            for (int j = 0; j < rightLen; j++)
            {
                int cost = lc == rightSpan[j] ? 0 : 1;
                int del = previous[j + 1] + 1;
                int ins = current[j] + 1;
                int sub = previous[j] + cost;
                int min = del < ins ? del : ins;
                current[j + 1] = min < sub ? min : sub;
            }
            var tmp = previous;
            previous = current;
            current = tmp;
        }
        return 1.0 - (double)previous[rightLen] / longestLength;
    }

    public static bool SameTitle(string left, string right) =>
        WithoutRemaster(Tokens(left)).SequenceEqual(WithoutRemaster(Tokens(right)));

    private static HashSet<string> Editions(string title)
    {
        var lower = title.ToLowerInvariant();
        var segments = new List<string>(4);
        CollectBracketedSegments(lower, segments);
        int dash = IndexOfDashQualifier(lower);
        if (dash >= 0) segments.Add(lower[(dash + 3)..]);

        var tokens = Tokens(title);
        if (tokens.Length > 0 && tokens[^1] is "live" or "remix" or "remixed" or "acoustic" or "instrumental" or "karaoke" or "slowed")
            segments.Add(tokens[^1]);
        if (tokens.Length >= 2 && tokens[^2] == "sped" && tokens[^1] == "up")
            segments.Add("sped up");

        var tags = new HashSet<string>(StringComparer.Ordinal);
        foreach (var segment in segments)
        {
            if (ContainsFeatureWord(segment)) continue;
            var part = Tokens(segment);
            foreach (var t in part)
            {
                switch (t)
                {
                    case "live" or "acoustic" or "instrumental" or "karaoke" or "slowed":
                        tags.Add(t);
                        break;
                    case "remix" or "remixed":
                        tags.Add("remix");
                        break;
                }
            }
            if (segment.Contains("sped up", StringComparison.Ordinal)) tags.Add("sped up");
        }
        return tags;
    }

    private static void CollectBracketedSegments(string text, List<string> segments)
    {
        int depth = 0;
        int start = 0;
        for (int i = 0; i < text.Length; i++)
        {
            switch (text[i])
            {
                case '(' or '[' or '{':
                    if (depth == 0) start = i + 1;
                    depth++;
                    break;
                case ')' or ']' or '}':
                    if (depth > 0)
                    {
                        depth--;
                        if (depth == 0 && i > start)
                            segments.Add(text[start..i]);
                    }
                    break;
            }
        }
    }

    private static int IndexOfDashQualifier(string text)
    {
        for (int i = 0; i <= text.Length - 3; i++)
        {
            if (text[i] == ' ' && text[i + 2] == ' ' && text[i + 1] is '-' or '–' or '—')
                return i;
        }
        return -1;
    }

    private static bool ContainsFeatureWord(string segment)
    {
        int i = 0;
        while (i < segment.Length)
        {
            while (i < segment.Length && !char.IsLetterOrDigit(segment[i])) i++;
            int start = i;
            while (i < segment.Length && char.IsLetterOrDigit(segment[i])) i++;
            var word = segment.AsSpan(start, i - start);
            if (word.Equals("feat", StringComparison.Ordinal)
                || word.Equals("ft", StringComparison.Ordinal)
                || word.Equals("featuring", StringComparison.Ordinal))
                return true;
        }
        return false;
    }

    public static double? Score(MusicTrack track, LyricsCandidate candidate) =>
        Score(PreparedTrack.Create(track), candidate);

    private static double? Score(in PreparedTrack track, LyricsCandidate candidate)
    {
        if (!track.EditionTags.SetEquals(Editions(candidate.Title))) return null;
        double? duration = null;
        if (track.DurationMs > 0 && candidate.DurationMs > 0)
        {
            long tolerance = Math.Clamp((long)(track.DurationMs * .03), 4000, 8000);
            long difference = Math.Abs(track.DurationMs - candidate.DurationMs);
            if (difference > tolerance) return null;
            duration = 1.0 - (double)difference / tolerance;
        }
        var right = Tokens(candidate.Title);
        var cleanRight = WithoutRemaster(right);
        double title = Math.Max(Similarity(track.TitleTokens, right), Similarity(track.CleanTitleTokens, cleanRight));
        if (title < .55 || (Math.Min(track.CleanTitleTokens.Length, cleanRight.Length) == 1 && !track.CleanTitleTokens.SequenceEqual(cleanRight) && title < .9)) return null;
        double artist = Similarity(track.ArtistTokens, Tokens(candidate.Artist));
        if (artist < .45) return null;
        double total = title * .4 + artist * .25, weight = .65;
        if (track.AlbumTokens.Length > 0 && candidate.Album.Length > 0) { total += Similarity(track.AlbumTokens, Tokens(candidate.Album)) * .1; weight += .1; }
        if (duration.HasValue) { total += duration.Value * .25; weight += .25; }
        return total / weight;
    }

    public static int? Best(MusicTrack track, IReadOnlyList<LyricsCandidate> candidates)
    {
        var prepared = PreparedTrack.Create(track);
        var ranked = candidates.Select((c, i) => (Index: i, Score: Score(prepared, c)))
            .Where(x => x.Score.HasValue).OrderByDescending(x => x.Score).ToArray();
        if (ranked.Length == 0 || ranked[0].Score < .74) return null;
        var best = ranked[0];
        foreach (var other in ranked.Skip(1))
        {
            if (best.Score - other.Score >= .06) continue;
            var a = candidates[best.Index]; var b = candidates[other.Index];
            bool equivalent = SameTitle(a.Title, b.Title) && Tokens(a.Artist).SequenceEqual(Tokens(b.Artist))
                && (a.Album.Length == 0 || b.Album.Length == 0 || Tokens(a.Album).SequenceEqual(Tokens(b.Album)))
                && (a.DurationMs == 0 || b.DurationMs == 0 || Math.Abs(a.DurationMs - b.DurationMs) <= Math.Clamp((long)(Math.Min(a.DurationMs, b.DurationMs) * .03), 4000, 8000));
            if (!equivalent) return null;
        }
        return best.Index;
    }
}
