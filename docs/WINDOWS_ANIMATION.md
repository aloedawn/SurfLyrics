# Windows lyric motion

The taskbar keeps its transparent Win32 window fixed. DirectWrite measures
the incoming line in DIPs without trimming or horizontal scaling. Direct2D
draws the text at the position determined by the spring.
Its target is the reserved tray boundary minus the current shaped text width.
Windows retains its 6 DIP optical gap and bundled Pretendard JP Light 300.

## Empirical source

The reference was measured on macOS 27.2 build 26B5101f on a Retina 2x,
120Hz display with Reduce Motion disabled. The source main commit was
`8ecd9755f94a7e41990a1d3f1ed17e76274c79c7`. The repository retains the
[49 settling vectors](../rust/windows/tests/fixtures/macos-spring-settling.json)
used to check the Rust implementation. The original raw CSV traces are not
included.

## Model

Response 0.5 seconds is a natural period, not a fixed duration.
Damping is 0.8; A = 3.2π and B = 2.4π:

    p(t) = 1 - exp(-A*t) * (cos(B*t) + 4/3*sin(B*t))

First target crossing is approximately 331.3ms, and the peak at 416.667ms
overshoots by 1.516462%. Two equal contributions stop separately, with
displacement/velocity thresholds 0.5 DIP and 0.5 DIP/s, then 0.25 DIP and
0.25 DIP/s. Both conditions must hold. These parts and thresholds are an
empirical model; they are not claimed to be recovered Apple implementation code.

Settlement is checked on 120Hz model steps. Analytic interpolation provides
positions between those steps for other rendering rates. On retarget, each
contribution commits its current fractional time before taking the new target,
preserving both position and velocity. The response is evaluated with those
initial conditions; velocity is not reset and the progress is not clamped.

The new text and its shaped width change immediately at the current left position.
An expanding line can temporarily overlap notification icons. Equal targets
do not restart the spring; duplicate text does not restart the fade.
Text width is fractional so measurement does not introduce integer-DIP jumps.

Windows fades are an independent option: old text fades out in 120ms,
new text fades in over 180ms. These timings are Windows policy and have not
been measured as macOS behavior. Disabling the option, system animation
disablement, hiding the taskbar display, or moving its anchor snaps motion.

## Verification

Run `cargo test --locked --manifest-path rust/windows/Cargo.toml` from the
repository root. The [motion tests](../rust/windows/src/overlay/motion.rs)
compare the 49 settling vectors against independently sampled positions.
They check overshoot, continuity during retargeting, duplicate targets,
60/120/144 Hz sampling, snapping, and interrupted fades.

The model tests run without a desktop. Verify click-through, tray placement,
font shaping, full-screen hiding, animation cadence, and reduced motion on
Windows with the actual display. A rendering callback by itself cannot
confirm that a frame was presented.
