//! LRC timestamps are in minutes, seconds, and optional decimal fractions.
//! Preserve blank lines (instrumental gaps), stable ties and repeated tags.
use crate::Line;

pub fn is_instrumental(text: &str) -> bool {
    text.chars()
        .all(|c| c.is_whitespace() || "♪♫♬♩🎵🎶\u{fe0e}\u{fe0f}".contains(c))
}

fn number(s: &str) -> Option<i64> {
    if s.is_empty() || !s.as_bytes().iter().all(u8::is_ascii_digit) {
        return None;
    }
    s.parse().ok()
}

fn timestamp(tag: &str) -> Option<i64> {
    let (minute, rest) = tag.split_once(':')?;
    let (second, fraction) = match rest.split_once(['.', ':']) {
        Some((s, f)) => {
            if f.is_empty() || !f.as_bytes().iter().all(u8::is_ascii_digit) {
                return None;
            }
            let millis = f
                .bytes()
                .take(3)
                .zip([100, 10, 1])
                .map(|(b, scale)| i64::from(b - b'0') * scale)
                .sum::<i64>();
            (s, millis)
        }
        None => (rest, 0),
    };
    let seconds = number(second)?;
    if seconds >= 60 || second.len() > 2 {
        return None;
    }
    number(minute)?
        .checked_mul(60_000)?
        .checked_add(seconds * 1000 + fraction)
}

pub fn parse(input: &str) -> Vec<Line> {
    if input.len() > 1_000_000 {
        return vec![];
    }
    let rows = || input.split(['\r', '\n', '\u{2028}', '\u{2029}']);
    let offset = if input.as_bytes().contains(&b'o') || input.as_bytes().contains(&b'O') {
        rows()
            .rev()
            .find_map(|row| {
                let row = row.trim();
                if !row.get(..8)?.eq_ignore_ascii_case("[offset:") {
                    return None;
                }
                row.get(8..)?.strip_suffix(']')?.trim().parse::<i64>().ok()
            })
            .unwrap_or_default()
            .clamp(-60_000, 60_000)
    } else {
        0
    };
    const MAX_LINES: usize = 10_000;
    let mut lines = Vec::new();
    let mut times = Vec::with_capacity(4);
    let mut text_bytes = 0usize;
    for row in rows() {
        times.clear();
        let Some((_, after)) = row.split_once('[') else {
            continue;
        };
        let mut pending = after;
        let text = loop {
            let Some((tag, rest)) = pending.split_once(']') else {
                break "";
            };
            let Some(time) = timestamp(tag) else {
                break "";
            };
            if let Some(ms) = time.checked_add(offset).filter(|t| *t >= 0) {
                if lines.len() + times.len() >= MAX_LINES {
                    return vec![];
                }
                times.push(ms);
            }
            let trimmed = rest.trim_start();
            if let Some(next) = trimmed.strip_prefix('[')
                && let Some((tag, _)) = next.split_once(']')
                && timestamp(tag).is_some()
            {
                pending = next;
            } else {
                break trimmed.trim_end();
            }
        };
        if text.len() > 16_384 || times.is_empty() {
            continue;
        }
        // Repeated tags must not amplify a small response into an unbounded allocation.
        text_bytes += text.len() * times.len();
        if text_bytes > 4_000_000 {
            return vec![];
        }
        lines.extend(times.iter().map(|&time_ms| Line {
            time_ms,
            text: text.to_owned(),
        }));
    }
    lines.sort_by_key(|l| l.time_ms);
    lines
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Outcome;
    #[test]
    fn repeated_and_offset() {
        let lines = parse("[ar:x]\r\n[00:01][00:03.25]repeat\n[00:02] [Chorus]\n[offset:-100]");
        assert_eq!(
            lines
                .iter()
                .map(|l| (l.time_ms, l.text.as_str()))
                .collect::<Vec<_>>(),
            [(900, "repeat"), (1900, "[Chorus]"), (3150, "repeat")]
        );
    }
    #[test]
    fn rejects_bad_input_without_losing_gaps() {
        let r = parse("[00:01.0199]  \n[0:99]bad\n[999999999999999999:01]overflow\n[1:04:1]ok");
        assert_eq!(r.len(), 2);
        assert_eq!(r[0].time_ms, 1019);
        assert!(r[0].text.is_empty());
        assert_eq!(r[1].time_ms, 64100);
        assert_eq!(Outcome::from_lrc("[0:01]♫\n[0:03]🎵"), Outcome::NotFound);
        assert!(parse(&format!("{}{}", "[0:01]".repeat(1000), "a".repeat(5000))).is_empty());
    }
    #[test]
    fn timestamp_limit_includes_preceding_rows_and_empty_gaps() {
        let tags = "[0:01]".repeat(9_999);
        assert_eq!(parse(&format!("[0:00]x\n{tags}")).len(), 10_000);
        assert!(parse(&format!("[0:00]x\n{tags}[0:02]")).is_empty());
    }
    #[test]
    fn offsets_are_bounded_and_checked() {
        assert!(parse("[153722867280912:55.807]boundary\n[offset:1]").is_empty());
        assert!(parse("[00:01]early\n[offset:-1200]").is_empty());
        assert_eq!(parse("[00:00.25]x\n[OFFSET:+80000]")[0].time_ms, 60250);
    }
}
