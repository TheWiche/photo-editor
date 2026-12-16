//! Brush strokes. A stroke is rasterised into a coverage mask first (dabs combined with `max`),
//! so the opacity applies to the stroke as a whole and overlapping dabs do not build up.
//! The same coverage drives painting, the retouch tools and the magic eraser mask.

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

impl Placement {
    /// Document pixel under the centre of layer pixel (`lx`, `ly`).
    #[inline]
    pub fn doc_pixel(&self, lx: usize, ly: usize) -> (i64, i64) {
        (
            (self.x + (lx as f64 + 0.5) * self.scale).floor() as i64,
            (self.y + (ly as f64 + 0.5) * self.scale).floor() as i64,
        )
    }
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

/// A rectangle of the layer (`x0`, `y0`, `w`, `h`) with a weight per pixel (row major).
pub struct Coverage {
    pub x0: usize,
    pub y0: usize,
    pub w: usize,
    pub h: usize,
    pub k: Vec<f32>,
}

impl Coverage {
    /// Multiplies the weights by `factor` and the selection coverage; `None` if nothing is left.
    pub fn finish(
        mut self,
        factor: f32,
        at: Placement,
        selection: Option<&Selection>,
    ) -> Option<Coverage> {
        let w = self.w;
        let (x0, y0) = (self.x0, self.y0);
        self.k.par_chunks_mut(w).enumerate().for_each(|(row, ks)| {
            for (i, k) in ks.iter_mut().enumerate() {
                if *k <= 0.0 {
                    continue;
                }
                *k *= factor;
                if let Some(sel) = selection {
                    let (dx, dy) = at.doc_pixel(x0 + i, y0 + row);
                    *k *= sel.at(dx, dy) as f32 / 255.0;
                }
            }
        });
        self.k.iter().any(|&k| k > 0.0).then_some(self)
    }

    /// Grows the rectangle by `margin` pixels (clipped to `lw` x `lh`), new pixels weigh 0.
    pub fn expanded(&self, margin: usize, lw: usize, lh: usize) -> Coverage {
        let x0 = self.x0.saturating_sub(margin);
        let y0 = self.y0.saturating_sub(margin);
        let x1 = (self.x0 + self.w + margin).min(lw);
        let y1 = (self.y0 + self.h + margin).min(lh);
        let (w, h) = (x1 - x0, y1 - y0);
        let mut k = vec![0f32; w * h];
        for row in 0..self.h {
            let d = (self.y0 + row - y0) * w + (self.x0 - x0);
            k[d..d + self.w].copy_from_slice(&self.k[row * self.w..(row + 1) * self.w]);
        }
        Coverage { x0, y0, w, h, k }
    }

    /// Per-pixel maximum of several coverages over their union rectangle.
    pub fn union(covs: Vec<Coverage>) -> Option<Coverage> {
        let x0 = covs.iter().map(|c| c.x0).min()?;
        let y0 = covs.iter().map(|c| c.y0).min()?;
        let x1 = covs.iter().map(|c| c.x0 + c.w).max()?;
        let y1 = covs.iter().map(|c| c.y0 + c.h).max()?;
        let w = x1 - x0;
        let mut k = vec![0f32; w * (y1 - y0)];
        for c in &covs {
            for row in 0..c.h {
                let d = (c.y0 + row - y0) * w + (c.x0 - x0);
                for (o, &v) in k[d..d + c.w]
                    .iter_mut()
                    .zip(&c.k[row * c.w..(row + 1) * c.w])
                {
                    *o = o.max(v);
                }
            }
        }
        Some(Coverage {
            x0,
            y0,
            w,
            h: y1 - y0,
            k,
        })
    }

    /// Selection coverage (0..1) sampled at the centres of the pixels of a `lw` x `lh` layer
    /// placed at `at`; `None` when the selection misses the layer.
    pub fn from_selection(sel: &Selection, lw: u32, lh: u32, at: Placement) -> Option<Coverage> {
        let b = sel.bounds;
        let to_layer = |v: f64, o: f64| (v - o) / at.scale;
        let x0 = to_layer(b.x as f64, at.x).floor().clamp(0.0, lw as f64) as usize;
        let y0 = to_layer(b.y as f64, at.y).floor().clamp(0.0, lh as f64) as usize;
        let x1 = to_layer(b.x as f64 + b.width as f64, at.x)
            .ceil()
            .clamp(0.0, lw as f64) as usize;
        let y1 = to_layer(b.y as f64 + b.height as f64, at.y)
            .ceil()
            .clamp(0.0, lh as f64) as usize;
        if x0 >= x1 || y0 >= y1 {
            return None;
        }
        let (w, h) = (x1 - x0, y1 - y0);
        let mut k = vec![0f32; w * h];
        k.par_chunks_mut(w).enumerate().for_each(|(row, ks)| {
            for (i, v) in ks.iter_mut().enumerate() {
                let (dx, dy) = at.doc_pixel(x0 + i, y0 + row);
                *v = sel.at(dx, dy) as f32 / 255.0;
            }
        });
        k.iter()
            .any(|&v| v > 0.0)
            .then_some(Coverage { x0, y0, w, h, k })
    }
}

/// Coverage (0..1, before opacity and selection) of a stroke of diameter `size` (document
/// pixels) through `points` (document pixels) on a layer of `lw` x `lh` placed at `at`.
pub fn stroke_coverage(
    lw: u32,
    lh: u32,
    at: Placement,
    points: &[Point],
    size: f32,
    hardness: f32,
) -> Result<Option<Coverage>> {
    if !(size.is_finite() && size > 0.0) {
        bail!("el tamaño del pincel debe ser positivo");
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
        bail!("un trazo necesita al menos un punto");
    }
    let hardness = if hardness.is_finite() {
        hardness.clamp(0.0, 1.0)
    } else {
        1.0
    };
    let r = ((size as f64 / 2.0 / at.scale) as f32).clamp(0.5, 20_000.0);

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

    let (lw, lh) = (lw as i64, lh as i64);
    let fx0 = dabs.iter().map(|d| d.0).fold(f32::MAX, f32::min) - r - 1.0;
    let fy0 = dabs.iter().map(|d| d.1).fold(f32::MAX, f32::min) - r - 1.0;
    let fx1 = dabs.iter().map(|d| d.0).fold(f32::MIN, f32::max) + r + 1.0;
    let fy1 = dabs.iter().map(|d| d.1).fold(f32::MIN, f32::max) + r + 1.0;
    let x0 = (fx0.floor() as i64).clamp(0, lw) as usize;
    let y0 = (fy0.floor() as i64).clamp(0, lh) as usize;
    let x1 = (fx1.ceil() as i64).clamp(0, lw) as usize;
    let y1 = (fy1.ceil() as i64).clamp(0, lh) as usize;
    if x0 >= x1 || y0 >= y1 {
        return Ok(None);
    }
    let (w, h) = (x1 - x0, y1 - y0);
    let mut k = vec![0f32; w * h];
    k.par_chunks_mut(w).enumerate().for_each(|(row, cov)| {
        let py = (y0 + row) as f32 + 0.5;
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
    });
    Ok(Some(Coverage { x0, y0, w, h, k }))
}

/// Returns the painted copy of `layer`, or `None` when the stroke does not change it.
pub fn stroke(
    layer: &Raster,
    at: Placement,
    points: &[Point],
    brush: &BrushSettings,
    erase: bool,
    selection: Option<&Selection>,
) -> Result<Option<Raster>> {
    let Some(cov) = stroke_coverage(
        layer.width,
        layer.height,
        at,
        points,
        brush.size,
        brush.hardness,
    )?
    else {
        return Ok(None);
    };
    let opacity = if brush.opacity.is_finite() {
        brush.opacity.clamp(0.0, 1.0)
    } else {
        1.0
    };
    let Some(cov) = cov.finish(opacity, at, selection) else {
        return Ok(None);
    };

    let [ca, cr, cg, cb] = brush.color.to_be_bytes();
    let color_a = ca as f32 / 255.0;
    let src = [cr as f32 / 255.0, cg as f32 / 255.0, cb as f32 / 255.0];
    let lw = layer.width as usize;
    let mut out = layer.clone();
    out.data
        .par_chunks_mut(lw * 4)
        .skip(cov.y0)
        .take(cov.h)
        .zip(cov.k.par_chunks(cov.w))
        .for_each(|(row, ks)| {
            for (i, &k) in ks.iter().enumerate() {
                if k <= 0.0 {
                    continue;
                }
                let x = cov.x0 + i;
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
        });
    let rb = lw * 4;
    let rows = cov.y0 * rb..(cov.y0 + cov.h) * rb;
    Ok((layer.data[rows.clone()] != out.data[rows]).then_some(out))
}
