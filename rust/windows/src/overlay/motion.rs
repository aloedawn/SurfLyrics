//! Two independent settling components from docs/WINDOWS_ANIMATION.md.
//! The model ticks at 120 Hz, independent of monitor presentation cadence.
use std::f64::consts::PI;

const STEP: f64 = 1.0 / 120.0;
const A: f64 = 3.2 * PI;
const B: f64 = 2.4 * PI;

#[derive(Clone, Copy, Default)]
struct Component {
    x: f64,
    v: f64,
}

impl Component {
    fn rest(x: f64) -> Self {
        Self { x, v: 0.0 }
    }

    fn sample(self, goal: f64, dt: f64) -> Self {
        if dt == 0.0 || (self.x == goal && self.v == 0.0) {
            return self;
        }
        let d = self.x - goal;
        let c = (self.v + A * d) / B;
        let (sin, cos) = (B * dt).sin_cos();
        let decay = (-A * dt).exp();
        Self {
            x: goal + decay * (d * cos + c * sin),
            v: decay * ((-A * d + B * c) * cos + (-A * c - B * d) * sin),
        }
    }
}

#[derive(Default)]
pub(super) struct Spring {
    parts: [Component; 2],
    goal: f64,
    fraction: f64,
}

impl Spring {
    pub(super) fn snap(&mut self, x: f64) {
        self.goal = x / 2.0;
        self.parts = [Component::rest(self.goal); 2];
        self.fraction = 0.0;
    }

    pub(super) fn retarget(&mut self, x: f64) {
        if self.goal != x / 2.0 {
            // Preserve sub-frame position AND velocity on interruptions.
            self.parts = self.parts.map(|p| p.sample(self.goal, self.fraction));
            self.fraction = 0.0;
            self.goal = x / 2.0;
        }
    }

    pub(super) fn settled(&self) -> bool {
        self.parts.iter().all(|p| p.x == self.goal && p.v == 0.0)
    }

    pub(super) fn position(&self) -> f64 {
        self.parts
            .iter()
            .map(|p| p.sample(self.goal, self.fraction).x)
            .sum()
    }

    pub(super) fn advance(&mut self, seconds: f64) {
        if self.settled() || !seconds.is_finite() || seconds <= 0.0 {
            return;
        }
        self.fraction += seconds;
        while self.fraction + 1e-12 >= STEP {
            for (part, tolerance) in self.parts.iter_mut().zip([0.5, 0.25]) {
                *part = part.sample(self.goal, STEP);
                if (part.x - self.goal).abs() < tolerance && part.v.abs() < tolerance {
                    *part = Component::rest(self.goal);
                }
            }
            if self.settled() {
                self.fraction = 0.0;
                break;
            }
            self.fraction = (self.fraction - STEP).max(0.0);
        }
    }
}

/// Fade-in, fade-out. The outgoing line may already be partially transparent.
pub(super) fn opacities(seconds: f64, outgoing_start: f32) -> (f32, f32) {
    let remaining = |duration| (1.0 - (seconds / duration) as f32).clamp(0.0, 1.0).powi(2);
    (1.0 - remaining(0.180), outgoing_start * remaining(0.120))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_measured_settling_vectors() {
        let data: serde_json::Value = serde_json::from_str(include_str!(
            "../../../../windows/SurfLyrics.Tests/Fixtures/macos-spring-settling.json"
        ))
        .unwrap();
        for case in data["Cases"].as_array().unwrap() {
            let amplitude = case["amplitude_points"].as_f64().unwrap();
            let stops = &case["component_stop_s"];
            let mut spring = Spring::default();
            spring.snap(1024.0);
            spring.retarget(1024.0 + amplitude);
            for n in 1..=120 {
                let t = n as f64 / 120.0;
                spring.advance(STEP);
                let active = [0, 1]
                    .into_iter()
                    .filter(|&i| t < stops[i].as_f64().unwrap() - 1e-10)
                    .count();
                let q = (-A * t).exp() * ((B * t).cos() + 4.0 / 3.0 * (B * t).sin());
                let expected = 1024.0 + amplitude * (1.0 - q * active as f64 / 2.0);
                assert!(
                    (spring.position() - expected).abs() < 1e-9,
                    "{case}, step {n}"
                );
                assert_eq!(spring.settled(), active == 0);
            }
        }
    }

    #[test]
    fn frame_cadence_does_not_change_trajectory() {
        for rate in [60, 120, 144] {
            let mut spring = Spring::default();
            spring.retarget(129.0);
            for n in 1..=12 {
                for _ in 0..rate / 12 {
                    spring.advance(1.0 / rate as f64);
                }
                let mut reference = Spring::default();
                reference.retarget(129.0);
                reference.advance(n as f64 / 12.0);
                assert!((spring.position() - reference.position()).abs() < 1e-9);
                if n == 5 {
                    assert!((spring.position() - 130.95623596252653).abs() < 1e-9);
                }
            }
        }
    }

    #[test]
    fn interrupts_preserve_momentum_and_duplicate_targets_do_not_restart() {
        for t in [0.12, 0.12345, 0.25, 0.4] {
            let mut spring = Spring::default();
            spring.retarget(232.0);
            spring.advance(t);
            let velocity = |s: &Spring| -> f64 {
                s.parts.iter().map(|p| p.sample(s.goal, s.fraction).v).sum()
            };
            let (x, v) = (spring.position(), velocity(&spring));
            spring.retarget(-129.0);
            assert_eq!((x, v), (spring.position(), velocity(&spring)));
            spring.advance(0.03);
            let expected = Component { x, v }.sample(-129.0, 0.03);
            assert!((spring.position() - expected.x).abs() < 1e-9);
            let fraction = spring.fraction;
            spring.retarget(-129.0);
            assert_eq!(fraction, spring.fraction);
            spring.snap(42.0);
            spring.advance(1.0);
            assert!(spring.settled());
            assert_eq!(spring.position(), 42.0);
        }
    }

    #[test]
    fn interrupted_fades_preserve_outgoing_opacity() {
        assert_eq!(opacities(0.0, 0.5), (0.0, 0.5));
        assert_eq!(opacities(0.06, 0.5).1, 0.125);
        assert_eq!(opacities(0.09, 0.5).0, 0.75);
        assert_eq!(opacities(0.12, 0.5).1, 0.0);
        assert_eq!(opacities(0.18, 0.5), (1.0, 0.0));
    }
}
