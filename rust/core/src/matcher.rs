//! Metadata matching shared by lyric providers and the desktop clients.
//! A close score cannot override an edition, duration or artist mismatch.
use crate::Track;
use std::collections::{HashMap, HashSet};
use unicode_normalization::{UnicodeNormalization, char::is_combining_mark};
use unicode_segmentation::UnicodeSegmentation;

fn folded(text: &str) -> String {
    if text.is_ascii() {
        return text.to_ascii_lowercase();
    }

    // Recompose Hangul and voiced kana before comparing graphemes. Stripping
    // every nonspacing mark would, for example, conflate が with か.
    let mut result = String::with_capacity(text.len());
    for ch in text
        .nfkd()
        .flat_map(char::to_lowercase)
        .filter(|ch| !matches!(ch, '\u{0300}'..='\u{036f}'))
        .nfc()
    {
        match ch {
            'ß' => result.push_str("ss"),
            'ς' => result.push('σ'),
            _ => result.push(ch),
        }
    }
    result
}

fn words(text: &str) -> impl Iterator<Item = &str> {
    text.split(|c: char| !c.is_alphanumeric() && !is_combining_mark(c))
        .filter(|token| !token.is_empty())
}

fn feature(token: &str) -> bool {
    matches!(token, "feat" | "ft" | "featuring")
}

fn tokens(text: &str) -> Vec<&str> {
    let mut words: Vec<_> = words(text).collect();
    if let Some(i) = words
        .iter()
        .position(|token| feature(token))
        .filter(|&i| i > 0)
    {
        words.truncate(i);
    }
    words
}

#[derive(Eq, Hash, PartialEq)]
enum Edition {
    Live,
    Remix,
    Acoustic,
    Instrumental,
    Karaoke,
    SpedUp,
    Slowed,
}

fn edition(token: &str) -> Option<Edition> {
    match token {
        "live" => Some(Edition::Live),
        "remix" | "remixed" => Some(Edition::Remix),
        "acoustic" => Some(Edition::Acoustic),
        "instrumental" => Some(Edition::Instrumental),
        "karaoke" => Some(Edition::Karaoke),
        "slowed" => Some(Edition::Slowed),
        _ => None,
    }
}

fn edition_tags(title: &str, tokens: &[&str]) -> HashSet<Edition> {
    let mut tags = HashSet::new();
    let mut add = |segment: &str| {
        let mut prev = "";
        for token in words(segment) {
            if feature(token) {
                break;
            }
            if let Some(tag) = edition(token) {
                tags.insert(tag);
            }
            if prev == "sped" && token == "up" {
                tags.insert(Edition::SpedUp);
            }
            prev = token;
        }
    };
    let (mut start, mut depth) = (0, 0);
    for (index, ch) in title.char_indices() {
        match ch {
            '(' | '[' | '{' => {
                if depth == 0 {
                    start = index + 1;
                }
                depth += 1;
            }
            ')' | ']' | '}' if depth > 0 => {
                depth -= 1;
                if depth == 0 {
                    add(&title[start..index]);
                }
            }
            _ => {}
        }
    }
    if let Some((_, suffix)) = [" - ", " – ", " — "]
        .iter()
        .find_map(|separator| title.split_once(separator))
    {
        add(suffix);
    }
    if let Some(tag) = tokens.last().and_then(|word| edition(word)) {
        tags.insert(tag);
    }
    if tokens.ends_with(&["sped", "up"]) {
        tags.insert(Edition::SpedUp);
    }
    tags
}

struct Title<'a> {
    original: Vec<&'a str>,
    without_remaster: Option<Vec<&'a str>>,
    editions: HashSet<Edition>,
}

impl<'a> Title<'a> {
    fn new(title: &'a str) -> Self {
        let original = tokens(title);
        let editions = edition_tags(title, &original);
        let remaster = |token: &str| matches!(token, "remaster" | "remastered");
        let without_remaster = original.iter().any(|word| remaster(word)).then(|| {
            original
                .iter()
                .copied()
                .filter(|word| {
                    !remaster(word)
                        && !(word.chars().count() == 4 && word.chars().all(char::is_numeric))
                })
                .collect()
        });
        Self {
            original,
            without_remaster,
            editions,
        }
    }

    fn clean(&self) -> &[&str] {
        self.without_remaster.as_deref().unwrap_or(&self.original)
    }

    fn similarity(&self, other: &Self) -> f64 {
        let original = similarity(&self.original, &other.original);
        if original < 1.0 && (self.without_remaster.is_some() || other.without_remaster.is_some()) {
            original.max(similarity(self.clean(), other.clean()))
        } else {
            original
        }
    }
}

/// Require ordered agreement before assigning a Spotify ID to a media session.
pub fn same_title(left: &str, right: &str) -> bool {
    let (left, right) = (folded(left), folded(right));
    let (a, b) = (Title::new(&left), Title::new(&right));
    !a.clean().is_empty() && a.clean() == b.clean() && a.editions == b.editions
}

fn similarity(left: &[&str], right: &[&str]) -> f64 {
    if left.is_empty() || right.is_empty() {
        return 0.0;
    }
    if left == right {
        return 1.0;
    }
    let mut remaining = HashMap::with_capacity(right.len());
    for &token in right {
        *remaining.entry(token).or_insert(0usize) += 1;
    }
    let mut intersection = 0usize;
    for &token in left {
        if let Some(count) = remaining.get_mut(token).filter(|n| **n > 0) {
            *count -= 1;
            intersection += 1;
        }
    }
    let dice = (2 * intersection) as f64 / (left.len() + right.len()) as f64;
    // Edit distance is discounted so token agreement wins over shared prefixes.
    if dice >= 0.85 {
        return dice;
    }
    let mut edit = edit_similarity(&left.join(" "), &right.join(" "));
    if left.len() > 1 || right.len() > 1 {
        edit = edit.max(edit_similarity(&left.concat(), &right.concat()));
    }
    dice.max(0.85 * edit)
}

fn edit_similarity(a: &str, b: &str) -> f64 {
    if a == b {
        return 1.0;
    }
    // Bound quadratic work on anomalously long provider fields.
    const LIMIT: usize = 512;
    let a: Vec<_> = a.graphemes(true).take(LIMIT + 1).collect();
    let b: Vec<_> = b.graphemes(true).take(LIMIT + 1).collect();
    let longest = a.len().max(b.len());
    if longest > LIMIT {
        return 0.0;
    }
    let prefix = a.iter().zip(&b).take_while(|(a, b)| a == b).count();
    let (a, b) = (&a[prefix..], &b[prefix..]);
    let suffix = a
        .iter()
        .rev()
        .zip(b.iter().rev())
        .take_while(|(a, b)| a == b)
        .count();
    let (a, b) = (&a[..a.len() - suffix], &b[..b.len() - suffix]);
    let mut row: Vec<_> = (0..=b.len()).collect();
    for (i, x) in a.iter().enumerate() {
        let mut diagonal = row[0];
        row[0] = i + 1;
        for (j, y) in b.iter().enumerate() {
            let value = (row[j].min(row[j + 1]) + 1).min(diagonal + usize::from(x != y));
            diagonal = std::mem::replace(&mut row[j + 1], value);
        }
    }
    1.0 - row[b.len()] as f64 / longest as f64
}

fn tolerance(duration_ms: i64) -> u64 {
    ((duration_ms as f64 * 0.03) as u64).clamp(4000, 8000)
}

struct FoldedTrack {
    title: String,
    artist: String,
    album: String,
    duration_ms: i64,
}

impl From<&Track> for FoldedTrack {
    fn from(track: &Track) -> Self {
        Self {
            title: folded(&track.title),
            artist: folded(&track.artist),
            album: folded(track.album.trim()),
            duration_ms: track.duration_ms,
        }
    }
}

struct Prepared<'a> {
    title: Title<'a>,
    artist: Vec<&'a str>,
    album: Option<Vec<&'a str>>,
    duration_ms: i64,
}

impl<'a> Prepared<'a> {
    fn new(track: &'a FoldedTrack) -> Self {
        Self {
            title: Title::new(&track.title),
            artist: tokens(&track.artist),
            album: (!track.album.is_empty()).then(|| tokens(&track.album)),
            duration_ms: track.duration_ms,
        }
    }

    fn score(&self, candidate: &Track) -> Option<f64> {
        let duration = if self.duration_ms > 0 && candidate.duration_ms > 0 {
            let delta = self.duration_ms.abs_diff(candidate.duration_ms);
            let limit = tolerance(self.duration_ms);
            if delta > limit {
                return None;
            }
            Some(1.0 - delta as f64 / limit as f64)
        } else {
            None
        };
        let title = folded(&candidate.title);
        let title = Title::new(&title);
        if self.title.editions != title.editions {
            return None;
        }
        let title_score = self.title.similarity(&title);
        if title_score < 0.55
            || (title_score < 0.9
                && self.title.clean().len().min(title.clean().len()) == 1
                && self.title.clean() != title.clean())
        {
            return None;
        }
        let artist_score = similarity(&self.artist, &tokens(&folded(&candidate.artist)));
        if artist_score < 0.45 {
            return None;
        }
        let mut weighted = title_score * 0.40 + artist_score * 0.25;
        let mut weight = 0.65;
        if let Some(album) = self
            .album
            .as_ref()
            .filter(|_| !candidate.album.trim().is_empty())
        {
            weighted += similarity(album, &tokens(&folded(&candidate.album))) * 0.10;
            weight += 0.10;
        }
        if let Some(duration) = duration {
            weighted += duration * 0.25;
            weight += 0.25;
        }
        Some(weighted / weight)
    }

    fn equivalent(&self, other: &Self) -> bool {
        let duration = self.duration_ms.min(other.duration_ms);
        (duration <= 0 || self.duration_ms.abs_diff(other.duration_ms) <= tolerance(duration))
            && self.title.editions == other.title.editions
            && self.title.similarity(&other.title) == 1.0
            && similarity(&self.artist, &other.artist) == 1.0
            && match (&self.album, &other.album) {
                (Some(a), Some(b)) => similarity(a, b) == 1.0,
                _ => true,
            }
    }
}

pub fn score(track: &Track, candidate: &Track) -> Option<f64> {
    Prepared::new(&FoldedTrack::from(track)).score(candidate)
}

/// First highest score wins only if near-ties refer to the same recording.
pub fn best(track: &Track, candidates: &[Track], threshold: f64, margin: f64) -> Option<usize> {
    let folded = FoldedTrack::from(track);
    let query = Prepared::new(&folded);
    let ranked: Vec<_> = candidates
        .iter()
        .enumerate()
        .filter_map(|(i, c)| query.score(c).map(|s| (i, s)))
        .collect();
    let &(index, score) = ranked.iter().reduce(|a, b| if b.1 > a.1 { b } else { a })?;
    if score < threshold {
        return None;
    }
    let mut winner = None;
    for (i, other_score) in ranked {
        if i != index && score - other_score < margin {
            let winner = winner.get_or_insert_with(|| FoldedTrack::from(&candidates[index]));
            let other = FoldedTrack::from(&candidates[i]);
            if !Prepared::new(winner).equivalent(&Prepared::new(&other)) {
                return None;
            }
        }
    }
    Some(index)
}

/// Select a candidate using one JSON batch of metadata, without lyric payloads.
/// Returns a zero-based index within the candidates, or -1 if invalid/ambiguous.
///
/// # Safety
/// `data` must point to `length` readable bytes for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_best_match(
    data: *const u8,
    length: usize,
    threshold: f64,
    margin: f64,
) -> isize {
    if data.is_null()
        || length > isize::MAX as usize
        || !threshold.is_finite()
        || !margin.is_finite()
    {
        return -1;
    }
    // SAFETY: The Swift Data.withUnsafeBytes scope keeps this slice alive.
    let bytes = unsafe { std::slice::from_raw_parts(data, length) };
    let Ok(rows) = serde_json::from_slice::<Vec<Track>>(bytes) else {
        return -1;
    };
    let Some((track, candidates)) = rows.split_first() else {
        return -1;
    };
    best(track, candidates, threshold, margin).map_or(-1, |index| index as isize)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn track(title: &str) -> Track {
        Track {
            title: title.into(),
            artist: "Artist".into(),
            album: "Album".into(),
            duration_ms: 180_000,
            ..Default::default()
        }
    }

    #[test]
    fn metadata_normalization_and_spotify_title() {
        for (title, expected) in [
            ("HÉLLO！ (feat. Guest)", "hello"),
            ("Straße", "STRASSE"),
            ("Song - 2011 Remaster", "Song"),
            ("Song (feat. Live)", "Song ft. Live"),
            ("한글 ＳＯＮＧ", "한글 song"),
        ] {
            assert!(same_title(title, expected), "{title}");
            assert_eq!(score(&track(title), &track(expected)), Some(1.0));
        }
        assert!(!same_title("か", "が"));
        assert!(!same_title("Song One", "One Song"));
        assert!(!same_title("", "!!!"));
    }

    #[test]
    fn hard_gates_precede_ranking() {
        let song = track("Song");
        for title in [
            "Songs",
            "Another Song",
            "Song (Live)",
            "Song – Sped-Up",
            "Song Remix",
            "Song (Slowed + Reverb)",
            "Song [Karaoke]",
            "Song Acoustic",
            "Song - Instrumental",
        ] {
            assert_eq!(score(&song, &track(title)), None, "{title}");
        }
        assert_eq!(
            score(
                &song,
                &Track {
                    duration_ms: 185_401,
                    ..song.clone()
                }
            ),
            None
        );
        assert_eq!(
            score(
                &song,
                &Track {
                    artist: "Zzz".into(),
                    ..song.clone()
                }
            ),
            None
        );
        assert_eq!(
            score(
                &song,
                &Track {
                    duration_ms: 0,
                    album: String::new(),
                    ..song.clone()
                }
            ),
            Some(1.0)
        );
        assert!(score(&track("Song (Live at Seoul)"), &track("Song - Live")).unwrap() >= 0.74);
    }

    #[test]
    fn distinguish_duplicates_from_ambiguous_recordings() {
        let song = track("Song");
        let duplicate = Track {
            album: String::new(),
            duration_ms: 180_100,
            ..track("Song!")
        };
        let deluxe = Track {
            album: "Album Deluxe".into(),
            ..song.clone()
        };
        assert_eq!(
            best(
                &song,
                &[track("Other"), song.clone(), duplicate.clone()],
                0.74,
                0.06
            ),
            Some(1)
        );
        let ambiguous = [song.clone(), duplicate, deluxe];
        assert_eq!(best(&song, &ambiguous, 0.74, 0.06), None);
        assert_eq!(best(&song, &ambiguous, 0.74, 0.01), Some(0));
    }

    #[test]
    fn edit_similarity_accounts_for_graphemes_and_limits_work() {
        assert_eq!(edit_similarity("ab", "abc"), 1.0 - 1.0 / 3.0);
        assert_eq!(edit_similarity("a돌c", "a볼c"), 1.0 - 1.0 / 3.0);
        assert_eq!(edit_similarity(&"a".repeat(513), &"b".repeat(513)), 0.0);
        assert_eq!(similarity(&["ac", "dc"], &["acdc"]), 0.85);
        assert!(similarity(&["a", "a"], &["a", "b"]) < 1.0);
    }

    #[test]
    fn swift_metadata_batch_uses_candidate_indices() {
        fn pick(data: &[u8]) -> isize {
            // SAFETY: The borrowed bytes live for the whole call.
            unsafe { sl_best_match(data.as_ptr(), data.len(), 0.74, 0.06) }
        }
        assert_eq!(pick(br#"[{"title":"Song","artist":"A"},{"title":"Other","artist":"A"},{"title":"Song","artist":"A"}]"#), 1);
        assert_eq!(pick(b"[]"), -1);
        assert_eq!(pick(b"bad"), -1);
    }
}
