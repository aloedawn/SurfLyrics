use crate::{Line, Outcome, lrc::is_instrumental};
use serde_json::Value;

pub fn valid_id(id: &str) -> bool {
    id.len() == 22 && id.bytes().all(|b| b.is_ascii_alphanumeric())
}

pub fn decode(payload: &Value, expected_id: &str, duration_ms: i64) -> Outcome {
    if !valid_id(expected_id) || payload["trackID"].as_str() != Some(expected_id) {
        return Outcome::Transient;
    }
    match payload["status"].as_str() {
        Some("notFound" | "unsynced") => return Outcome::NotFound,
        Some("found") => (),
        _ => return Outcome::Transient,
    }
    if payload["syncType"] != "LINE_SYNCED" {
        return Outcome::NotFound;
    }
    let Some(raw) = payload["lines"].as_array() else {
        return Outcome::Transient;
    };
    if raw.len() > 10_000 {
        return Outcome::Transient;
    }
    let mut lines = Vec::with_capacity(raw.len());
    let max = if duration_ms > 0 {
        duration_ms.min(86_370_000) + 30_000
    } else {
        86_400_000
    };
    let mut last = 0;
    for line in raw {
        let Some(time_ms) = line["startTimeMs"]
            .as_str()
            .filter(|s| s.bytes().all(|b| b.is_ascii_digit()))
            .and_then(|s| s.parse::<i64>().ok())
            .filter(|&n| n >= last && n <= max)
        else {
            return Outcome::Transient;
        };
        let Some(text) = line["words"].as_str().filter(|s| s.len() <= 16_384) else {
            return Outcome::Transient;
        };
        lines.push(Line {
            time_ms,
            text: text.to_owned(),
        });
        last = time_ms;
    }
    if lines.iter().any(|l| !is_instrumental(&l.text)) {
        Outcome::Found(lines)
    } else {
        Outcome::NotFound
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn verify_id_bounds_and_gaps() {
        let id = "1234567890123456789012";
        let mut v = serde_json::json!({"trackID":id,"status":"found","syncType":"LINE_SYNCED","lines":[{"startTimeMs":"100","words":"x"},{"startTimeMs":"200","words":"♪"}]});
        assert!(matches!(decode(&v,id,500),Outcome::Found(lines) if lines.len()==2));
        assert_eq!(
            decode(&v, "1234567890123456789013", 500),
            Outcome::Transient
        );
        v["lines"][1]["startTimeMs"] = "80".into();
        assert_eq!(decode(&v, id, 500), Outcome::Transient);
        v["lines"][1]["startTimeMs"] = "99999".into();
        assert_eq!(decode(&v, id, 500), Outcome::Transient);
    }
}
