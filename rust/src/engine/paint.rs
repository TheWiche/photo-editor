//! Brush strokes. A stroke is rasterised into a coverage mask first (dabs combined with `max`),
//! so the opacity applies to the stroke as a whole and overlapping dabs do not build up.

use anyhow::{bail, Result};
use rayon::prelude::*;

use super::raster::Raster;
use super::selection::Selection;
use crate::api::editor::{BrushSettings, Point};

/// Where the layer sits in the document.
#[derive(Clone, Copy)]
pub struct Placement {
    pub x: f64,
    pub y: f64,
    pub scale: f64,
}

#[inline]
fn profile(d: f32, r: f32, hardness: f32) -> f32 {
    let edge = (r + 0.5 - d).clamp(0.0, 1.0);
    if hardness >= 0.999 {
        return edge;
    }
    let inner = r * hardness;
    if d <= inner {
        return edge;
    }
    let t = ((d - inner) / (r - inner).max(1e-3)).clamp(0.0, 1.0);
    (1.0 - t * t * (3.0 - 2.0 * t)) * edge
}

/// Returns the painted copy of `layer`, or `None` when the stroke does not touch it.
pub fn stroke(
    layer: &Raster,
    at: Placement,
    points: &[Point],
    brush: &BrushSettings,
    erase: bool,
    selection: Option<&Selection>,
) -> Result<Option<Raster>> {
    if !(brush.size.is_finite() && brush.size > 0.0) {
        bail!("brush size must be positive");
    }
    let pts: Vec<(f32, f32)> = points
        .iter()
        .filter(|p| p.x.is_finite() && p.y.is_finite())
        .map(|p| {
            (
                ((p.x as f64 - at.x) / at.scale) as f32,
                ((p.y as f64 - at.y) / at.scale) as f32,
            )
        })
        .collect();
    if pts.is_empty() {
        bail!("a stroke needs at least one point");
    }
    let hardness = if brush.hardness.is_finite() {
        brush.hardness.clamp(0.0, 1.0)
    } else {
        1.0
    };
    let opacity = if brush.opacity.is_finite() {
        brush.opacity.clamp(0.0, 1.0)
    } else {
        1.0
    };
    let r = ((brush.size as f64 / 2.0 / at.scale) as f32).clamp(0.5, 20_000.0);

    // Dabs along the polyline.
    let spacing = (r * 0.15).max(0.5);
    let mut dabs = vec![pts[0]];
    for w in pts.windows(2) {
        let (a, b) = (w[0], w[1]);
        let len = ((b.0 - a.0).powi(2) + (b.1 - a.1).powi(2)).sqrt();
        let n = (len / spacing).ceil().min(1_000_000.0) as usize;
        for i in 1..=n {
            let t = i as f32 / n as f32;
            dabs.push((a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t));
        }
    }

    let (lw, lh) = (layer.width as i64, layer.height as i64);
    let fx0 = dabs.iter().map(|d| d.0).fold(f32::MAX, f32::min) - r - 1.0;
    let fy0 = dabs.iter().map(|d| d.1).fold(f32::MAX, f32::min) - r - 1.0;
    let fx1 = dabs.iter().map(|d| d.0).fold(f32::MIN, f32::max) + r + 1.0;
    let fy1 = dabs.iter().map(|d| d.1).fold(f32::MIN, f32::max) + r + 1.0;
    let x0 = (fx0.floor() as i64).clamp(0, lw) as usize;
    let y0 = (fy0.floor() as i64).clamp(0, lh) as usize;
    let x1 = (fx1.ceil() as i64).clamp(0, lw) as usize;
    let y1 = (fy1.ceil() as i64).clamp(0, lh) as usize;
    if x0 >= x1 || y0 >= y1 || opacity <= 0.0 {
        return Ok(None);
    }

    let [ca, cr, cg, cb] = brush.color.to_be_bytes();
    let color_a = ca as f32 / 255.0;
    let src = [cr as f32 / 255.0, cg as f32 / 255.0, cb as f32 / 255.0];
    let w = layer.width as usize;
    let mut out = layer.clone();
    let mut touched = false;

    out.data
        .par_chunks_mut(w * 4)
        .enumerate()
        .skip(y0)
        .take(y1 - y0)
        .for_each_init(
            || vec![0f32; x1 - x0],
            |cov, (y, row)| {
                cov.fill(0.0);
                let py = y as f32 + 0.5;
                for &(dx, dy) in &dabs {
                    let ddy = py - dy;
                    if ddy.abs() > r + 1.0 {
                        continue;
                    }
                    let half = ((r + 1.0) * (r + 1.0) - ddy * ddy).max(0.0).sqrt();
                    let a = ((dx - half).floor() as i64).clamp(x0 as i64, x1 as i64) as usize;
                    let b = ((dx + half).ceil() as i64).clamp(x0 as i64, x1 as i64) as usize;
                    for x in a..b {
                        let ddx = x as f32 + 0.5 - dx;
                        let c = profile((ddx * ddx + ddy * ddy).sqrt(), r, hardness);
                        let cell = &mut cov[x - x0];
                        if c > *cell {
                            *cell = c;
                        }
                    }
                }
                let doc_y = (at.y + (y as f64 + 0.5) * at.scale).floor() as i64;
                for (i, &c) in cov.iter().enumerate() {
                    if c <= 0.0 {
                        continue;
                    }
                    let x = x0 + i;
                    let mut k = c * opacity;
                    if let Some(sel) = selection {
                        let doc_x = (at.x + (x as f64 + 0.5) * at.scale).floor() as i64;
                        k *= sel.at(doc_x, doc_y) as f32 / 255.0;
                        if k <= 0.0 {
                            continue;
                        }
                    }
                    let p = &mut row[x * 4..x * 4 + 4];
                    let da = p[3] as f32 / 255.0;
                    if erase {
                        p[3] = (da * (1.0 - k) * 255.0 + 0.5) as u8;
                    } else {
                        let sa = k * color_a;
                        let oa = sa + da * (1.0 - sa);
                        if oa > 0.0 {
                            for ch in 0..3 {
                                let d = p[ch] as f32 / 255.0;
                                let v = (src[ch] * sa + d * da * (1.0 - sa)) / oa;
                                p[ch] = (v * 255.0 + 0.5).clamp(0.0, 255.0) as u8;
                            }
                        }
                        p[3] = (oa * 255.0 + 0.5).clamp(0.0, 255.0) as u8;
                    }
                }
            },
        );
    // The stroke may be fully masked by the selection: compare the touched rows only.
    let rb = w * 4;
    if layer.data[y0 * rb..y1 * rb] != out.data[y0 * rb..y1 * rb] {
        touched = true;
    }
    Ok(touched.then_some(out))
}
