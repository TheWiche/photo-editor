//! Non-destructive tonal adjustments, compiled into a per-channel lookup table plus a
//! saturation factor so they can be applied on the fly while compositing.
//!
//! Definitions (all values in 0..1, sliders in -100..100):
//! * brightness `b`: `v + 0.5 * b/100` (additive offset)
//! * contrast `c`: `(v - 0.5) * (1 + c/100)^2 + 0.5` (flat grey at -100, x4 slope at +100)
//! * curve: monotone cubic (Fritsch-Carlson) through the points; (0,0) and (1,1) are added
//!   when the curve does not start at x = 0 or end at x = 1. Empty = identity.
//! * saturation `s`: `L + (v - L) * (1 + s/100)` with Rec.709 luma `L` (grey at -100).
//!
//! Brightness, contrast and the curve are applied per channel in that order (folded into the
//! LUT), saturation last.

use crate::api::editor::{Adjustments, CurvePoint};

pub fn neutral() -> Adjustments {
    Adjustments { levels: crate::api::editor::Levels { black: 0.0, white: 1.0, gamma: 1.0 }, hsl: Vec::new(),
        brightness: 0.0,
        contrast: 0.0,
        saturation: 0.0,
        curve: Vec::new(),
    }
}

/// Clamps slider values and curve points into their documented ranges; drops NaNs.
pub fn sanitize(adj: &Adjustments) -> Adjustments {
    let clamp = |v: f32| {
        if v.is_finite() {
            v.clamp(-100.0, 100.0)
        } else {
            0.0
        }
    };
    Adjustments { levels: crate::api::editor::Levels { black: 0.0, white: 1.0, gamma: 1.0 }, hsl: Vec::new(),
        brightness: clamp(adj.brightness),
        contrast: clamp(adj.contrast),
        saturation: clamp(adj.saturation),
        curve: adj
            .curve
            .iter()
            .filter(|p| p.x.is_finite() && p.y.is_finite())
            .map(|p| CurvePoint {
                x: p.x.clamp(0.0, 1.0),
                y: p.y.clamp(0.0, 1.0),
            })
            .collect(),
    }
}

pub fn is_identity(adj: &Adjustments) -> bool {
    adj.brightness == 0.0 && adj.contrast == 0.0 && adj.saturation == 0.0 && adj.curve.is_empty()
}

/// Adjustments ready to be applied to 8-bit pixels.
pub struct Compiled {
    /// Channel value (0..255) -> adjusted value in 0..1.
    pub lut: [f32; 256],
    /// Saturation multiplier, `None` when neutral.
    pub saturation: Option<f32>,
}

impl Compiled {
    pub fn new(adj: &Adjustments) -> Compiled {
        let adj = sanitize(adj);
        let b = adj.brightness / 100.0 * 0.5;
        let c = adj.contrast / 100.0;
        let slope = (1.0 + c) * (1.0 + c);
        let curve = Curve::new(&adj.curve);
        let mut lut = [0f32; 256];
        for (i, out) in lut.iter_mut().enumerate() {
            let mut v = i as f32 / 255.0;
            v = (v + b).clamp(0.0, 1.0);
            v = ((v - 0.5) * slope + 0.5).clamp(0.0, 1.0);
            if let Some(curve) = &curve {
                v = curve.eval(v).clamp(0.0, 1.0);
            }
            *out = v;
        }
        let saturation = (adj.saturation != 0.0).then_some(1.0 + adj.saturation / 100.0);
        Compiled { lut, saturation }
    }

    /// Straight RGB in 0..1 after adjustment.
    #[inline(always)]
    pub fn apply(&self, r: u8, g: u8, b: u8) -> [f32; 3] {
        let (mut r, mut g, mut b) = (
            self.lut[r as usize],
            self.lut[g as usize],
            self.lut[b as usize],
        );
        if let Some(s) = self.saturation {
            let l = 0.2126 * r + 0.7152 * g + 0.0722 * b;
            r = (l + (r - l) * s).clamp(0.0, 1.0);
            g = (l + (g - l) * s).clamp(0.0, 1.0);
            b = (l + (b - l) * s).clamp(0.0, 1.0);
        }
        [r, g, b]
    }
}

/// Monotone cubic Hermite spline (Fritsch-Carlson), so the curve never overshoots.
struct Curve {
    xs: Vec<f32>,
    ys: Vec<f32>,
    ms: Vec<f32>,
}

impl Curve {
    fn new(points: &[CurvePoint]) -> Option<Curve> {
        if points.is_empty() {
            return None;
        }
        let mut pts: Vec<(f32, f32)> = points.iter().map(|p| (p.x, p.y)).collect();
        pts.sort_by(|a, b| a.0.total_cmp(&b.0));
        // Same x twice: the later point wins.
        pts.dedup_by(|later, earlier| {
            if (later.0 - earlier.0).abs() < 1e-6 {
                earlier.1 = later.1;
                true
            } else {
                false
            }
        });
        if pts[0].0 > 0.0 {
            pts.insert(0, (0.0, 0.0));
        }
        if pts[pts.len() - 1].0 < 1.0 {
            pts.push((1.0, 1.0));
        }
        let n = pts.len();
        let xs: Vec<f32> = pts.iter().map(|p| p.0).collect();
        let ys: Vec<f32> = pts.iter().map(|p| p.1).collect();
        // n >= 2 here: the end points were added above when missing.
        let d: Vec<f32> = (0..n - 1)
            .map(|i| (ys[i + 1] - ys[i]) / (xs[i + 1] - xs[i]))
            .collect();
        let mut ms = vec![0f32; n];
        ms[0] = d[0];
        ms[n - 1] = d[n - 2];
        for i in 1..n - 1 {
            ms[i] = if d[i - 1] * d[i] <= 0.0 {
                0.0
            } else {
                (d[i - 1] + d[i]) / 2.0
            };
        }
        for i in 0..n - 1 {
            if d[i] == 0.0 {
                ms[i] = 0.0;
                ms[i + 1] = 0.0;
                continue;
            }
            let a = ms[i] / d[i];
            let b = ms[i + 1] / d[i];
            let h = a * a + b * b;
            if h > 9.0 {
                let t = 3.0 / h.sqrt();
                ms[i] = t * a * d[i];
                ms[i + 1] = t * b * d[i];
            }
        }
        Some(Curve { xs, ys, ms })
    }

    fn eval(&self, x: f32) -> f32 {
        let n = self.xs.len();
        if x <= self.xs[0] {
            return self.ys[0];
        }
        if x >= self.xs[n - 1] {
            return self.ys[n - 1];
        }
        let i = self
            .xs
            .partition_point(|&v| v <= x)
            .saturating_sub(1)
            .min(n - 2);
        let h = self.xs[i + 1] - self.xs[i];
        let t = (x - self.xs[i]) / h;
        let (t2, t3) = (t * t, t * t * t);
        let h00 = 2.0 * t3 - 3.0 * t2 + 1.0;
        let h10 = t3 - 2.0 * t2 + t;
        let h01 = -2.0 * t3 + 3.0 * t2;
        let h11 = t3 - t2;
        h00 * self.ys[i] + h10 * h * self.ms[i] + h01 * self.ys[i + 1] + h11 * h * self.ms[i + 1]
    }
}
