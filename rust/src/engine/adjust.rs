//! Non-destructive tonal adjustments, compiled into a per-channel lookup table plus colour
//! operations so they can be applied on the fly while compositing.
//!
//! Definitions (all values in 0..1, sliders in -100..100):
//! * levels: `((v - black) / (white - black))^(1 / gamma)` (gamma > 1 brightens midtones)
//! * brightness `b`: `v + 0.5 * b/100` (additive offset)
//! * contrast `c`: `(v - 0.5) * (1 + c/100)^2 + 0.5` (flat grey at -100, x4 slope at +100)
//! * curve: monotone cubic (Fritsch-Carlson) through the points; (0,0) and (1,1) are added
//!   when the curve does not start at x = 0 or end at x = 1. Empty = identity.
//! * HSL: 8 hue bands (red 0°, orange 30°, yellow 60°, green 120°, aqua 180°, blue 240°,
//!   purple 270°, magenta 300°) with linear cross-fades between neighbouring centres, so the
//!   band weights always sum to 1. Per band: hue ±30° at ±100, saturation x(1 ± 1),
//!   lightness ±0.5 scaled by the pixel's saturation (greys are not affected).
//! * saturation `s`: `L + (v - L) * (1 + s/100)` with Rec.709 luma `L` (grey at -100).
//!
//! Levels, brightness, contrast and the curve are applied per channel in that order (folded
//! into the LUT), then HSL, then saturation.

use anyhow::{bail, Result};

use crate::api::editor::{Adjustments, CurvePoint, HslShift, Levels};

pub const HSL_BANDS: usize = 8;
const BAND_HUES: [f32; HSL_BANDS] = [0.0, 30.0, 60.0, 120.0, 180.0, 240.0, 270.0, 300.0];

pub fn neutral_levels() -> Levels {
    Levels {
        black: 0.0,
        white: 1.0,
        gamma: 1.0,
    }
}

pub fn neutral() -> Adjustments {
    Adjustments {
        brightness: 0.0,
        contrast: 0.0,
        saturation: 0.0,
        curve: Vec::new(),
        levels: neutral_levels(),
        hsl: Vec::new(),
    }
}

/// Rejects structurally invalid input (the HSL list must be empty or have 8 entries).
pub fn validate(adj: &Adjustments) -> Result<()> {
    if !adj.hsl.is_empty() && adj.hsl.len() != HSL_BANDS {
        bail!("los ajustes HSL deben estar vacíos o tener exactamente {HSL_BANDS} valores");
    }
    Ok(())
}

fn sanitize_levels(l: &Levels) -> Levels {
    let f = |v: f32, d: f32| if v.is_finite() { v } else { d };
    let black = f(l.black, 0.0).clamp(0.0, 1.0);
    let white = f(l.white, 1.0).clamp(0.0, 1.0);
    let gamma = f(l.gamma, 1.0).clamp(0.1, 10.0);
    // Keep at least one 8-bit step between the end points.
    let min_gap = 1.0 / 255.0;
    let (black, white) = if white - black >= min_gap {
        (black, white)
    } else if black + min_gap <= 1.0 {
        (black, black + min_gap)
    } else {
        (1.0 - min_gap, 1.0)
    };
    Levels {
        black,
        white,
        gamma,
    }
}

/// Clamps every value into its documented range, drops NaNs and normalises neutral HSL
/// (all zero or malformed) to the empty list.
pub fn sanitize(adj: &Adjustments) -> Adjustments {
    let clamp = |v: f32| {
        if v.is_finite() {
            v.clamp(-100.0, 100.0)
        } else {
            0.0
        }
    };
    let hsl: Vec<HslShift> = if adj.hsl.len() == HSL_BANDS {
        adj.hsl
            .iter()
            .map(|h| HslShift {
                hue: clamp(h.hue),
                saturation: clamp(h.saturation),
                lightness: clamp(h.lightness),
            })
            .collect()
    } else {
        Vec::new()
    };
    let hsl_neutral = hsl
        .iter()
        .all(|h| h.hue == 0.0 && h.saturation == 0.0 && h.lightness == 0.0);
    Adjustments {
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
        levels: sanitize_levels(&adj.levels),
        hsl: if hsl_neutral { Vec::new() } else { hsl },
    }
}

pub fn is_identity(adj: &Adjustments) -> bool {
    adj.brightness == 0.0
        && adj.contrast == 0.0
        && adj.saturation == 0.0
        && adj.curve.is_empty()
        && adj.levels == neutral_levels()
        && adj
            .hsl
            .iter()
            .all(|h| h.hue == 0.0 && h.saturation == 0.0 && h.lightness == 0.0)
}

/// Adjustments ready to be applied to 8-bit pixels.
pub struct Compiled {
    /// Channel value (0..255) -> adjusted value in 0..1.
    pub lut: [f32; 256],
    /// Per band (hue degrees, saturation factor - 1, lightness offset), `None` when neutral.
    pub hsl: Option<[(f32, f32, f32); HSL_BANDS]>,
    /// Saturation multiplier, `None` when neutral.
    pub saturation: Option<f32>,
}

impl Compiled {
    pub fn new(adj: &Adjustments) -> Compiled {
        let adj = sanitize(adj);
        let lv = adj.levels;
        let inv_gamma = 1.0 / lv.gamma;
        let b = adj.brightness / 100.0 * 0.5;
        let c = adj.contrast / 100.0;
        let slope = (1.0 + c) * (1.0 + c);
        let curve = Curve::new(&adj.curve);
        let mut lut = [0f32; 256];
        for (i, out) in lut.iter_mut().enumerate() {
            let mut v = i as f32 / 255.0;
            v = ((v - lv.black) / (lv.white - lv.black)).clamp(0.0, 1.0);
            if lv.gamma != 1.0 {
                v = v.powf(inv_gamma);
            }
            v = (v + b).clamp(0.0, 1.0);
            v = ((v - 0.5) * slope + 0.5).clamp(0.0, 1.0);
            if let Some(curve) = &curve {
                v = curve.eval(v).clamp(0.0, 1.0);
            }
            *out = v;
        }
        let hsl = (!adj.hsl.is_empty()).then(|| {
            let mut bands = [(0.0, 0.0, 0.0); HSL_BANDS];
            for (b, h) in bands.iter_mut().zip(&adj.hsl) {
                *b = (
                    h.hue / 100.0 * 30.0,
                    h.saturation / 100.0,
                    h.lightness / 100.0 * 0.5,
                );
            }
            bands
        });
        let saturation = (adj.saturation != 0.0).then_some(1.0 + adj.saturation / 100.0);
        Compiled {
            lut,
            hsl,
            saturation,
        }
    }

    /// Straight RGB in 0..1 after adjustment.
    #[inline(always)]
    pub fn apply(&self, r: u8, g: u8, b: u8) -> [f32; 3] {
        let (mut r, mut g, mut b) = (
            self.lut[r as usize],
            self.lut[g as usize],
            self.lut[b as usize],
        );
        if let Some(bands) = &self.hsl {
            [r, g, b] = apply_hsl(bands, r, g, b);
        }
        if let Some(s) = self.saturation {
            let l = 0.2126 * r + 0.7152 * g + 0.0722 * b;
            r = (l + (r - l) * s).clamp(0.0, 1.0);
            g = (l + (g - l) * s).clamp(0.0, 1.0);
            b = (l + (b - l) * s).clamp(0.0, 1.0);
        }
        [r, g, b]
    }
}

/// Weights of the two bands around `hue` (degrees, 0..360): (lower band, upper band, t).
#[inline]
fn band_weights(hue: f32) -> (usize, usize, f32) {
    let i = BAND_HUES
        .iter()
        .rposition(|&b| hue >= b)
        .unwrap_or(HSL_BANDS - 1);
    let j = (i + 1) % HSL_BANDS;
    let start = BAND_HUES[i];
    let end = if j == 0 { 360.0 } else { BAND_HUES[j] };
    (i, j, ((hue - start) / (end - start)).clamp(0.0, 1.0))
}

pub fn rgb_to_hsl(r: f32, g: f32, b: f32) -> (f32, f32, f32) {
    let max = r.max(g).max(b);
    let min = r.min(g).min(b);
    let l = (max + min) / 2.0;
    let d = max - min;
    if d <= 1e-6 {
        return (0.0, 0.0, l);
    }
    let s = if l > 0.5 {
        d / (2.0 - max - min)
    } else {
        d / (max + min)
    };
    let h = if max == r {
        (g - b) / d + if g < b { 6.0 } else { 0.0 }
    } else if max == g {
        (b - r) / d + 2.0
    } else {
        (r - g) / d + 4.0
    };
    (h * 60.0, s, l)
}

pub fn hsl_to_rgb(h: f32, s: f32, l: f32) -> [f32; 3] {
    if s <= 0.0 {
        return [l, l, l];
    }
    let q = if l < 0.5 {
        l * (1.0 + s)
    } else {
        l + s - l * s
    };
    let p = 2.0 * l - q;
    let hk = h / 360.0;
    let f = |t: f32| {
        let t = t.rem_euclid(1.0);
        if t < 1.0 / 6.0 {
            p + (q - p) * 6.0 * t
        } else if t < 0.5 {
            q
        } else if t < 2.0 / 3.0 {
            p + (q - p) * (2.0 / 3.0 - t) * 6.0
        } else {
            p
        }
    };
    [f(hk + 1.0 / 3.0), f(hk), f(hk - 1.0 / 3.0)]
}

#[inline]
fn apply_hsl(bands: &[(f32, f32, f32); HSL_BANDS], r: f32, g: f32, b: f32) -> [f32; 3] {
    let (h, s, l) = rgb_to_hsl(r, g, b);
    if s <= 0.0 {
        return [r, g, b];
    }
    let (i, j, t) = band_weights(h);
    let dh = bands[i].0 * (1.0 - t) + bands[j].0 * t;
    let ds = bands[i].1 * (1.0 - t) + bands[j].1 * t;
    let dl = bands[i].2 * (1.0 - t) + bands[j].2 * t;
    let h2 = (h + dh).rem_euclid(360.0);
    let s2 = (s * (1.0 + ds)).clamp(0.0, 1.0);
    let l2 = (l + dl * s).clamp(0.0, 1.0);
    let out = hsl_to_rgb(h2, s2, l2);
    [
        out[0].clamp(0.0, 1.0),
        out[1].clamp(0.0, 1.0),
        out[2].clamp(0.0, 1.0),
    ]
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
