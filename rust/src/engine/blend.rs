//! Layer compositing (W3C Compositing and Blending Level 1, source-over with separable
//! blend modes). Works row by row in parallel with a premultiplied f32 accumulator.

use rayon::prelude::*;

use super::adjust::Compiled;
use super::raster::Raster;
use crate::api::editor::BlendMode;

/// One layer ready to be composited: a rectangle of `pixels` starting at (`src_x`, `src_y`)
/// lands on the output at (`dst_x`, `dst_y`), plus everything needed to adjust and blend it.
pub struct Pass<'a> {
    pub pixels: &'a Raster,
    pub src_x: u32,
    pub src_y: u32,
    pub dst_x: u32,
    pub dst_y: u32,
    pub width: u32,
    pub height: u32,
    pub opacity: f32,
    pub blend: BlendMode,
    pub adjust: Compiled,
    /// Adjustments are neutral: lets the single layer fast path skip the per pixel work.
    pub neutral: bool,
}

/// Separable blend function `B(Cb, Cs)`.
#[inline(always)]
pub fn blend_channel(mode: BlendMode, cb: f32, cs: f32) -> f32 {
    match mode {
        BlendMode::Normal => cs,
        BlendMode::Multiply => cb * cs,
        BlendMode::Screen => cb + cs - cb * cs,
        BlendMode::Overlay => {
            if cb <= 0.5 {
                2.0 * cb * cs
            } else {
                1.0 - 2.0 * (1.0 - cb) * (1.0 - cs)
            }
        }
        BlendMode::Darken => cb.min(cs),
        BlendMode::Lighten => cb.max(cs),
    }
}

#[inline(always)]
fn blend_row(acc: &mut [f32], src: &[u8], pass: &Pass) {
    let opacity = pass.opacity;
    let mode = pass.blend;
    for (dst, px) in acc
        .as_chunks_mut::<4>()
        .0
        .iter_mut()
        .zip(src.as_chunks::<4>().0.iter())
    {
        if px[3] == 0 {
            continue;
        }
        let sa = px[3] as f32 * (1.0 / 255.0) * opacity;
        if sa <= 0.0 {
            continue;
        }
        let cs = pass.adjust.apply(px[0], px[1], px[2]);
        let ba = dst[3];
        if ba <= 0.0 || mode == BlendMode::Normal {
            // B(Cb, Cs) = Cs: plain source-over.
            for c in 0..3 {
                dst[c] = sa * cs[c] + (1.0 - sa) * dst[c];
            }
        } else {
            let inv_ba = 1.0 / ba;
            for c in 0..3 {
                let cb = (dst[c] * inv_ba).min(1.0);
                let b = blend_channel(mode, cb, cs[c]);
                dst[c] = sa * (1.0 - ba) * cs[c] + sa * ba * b + (1.0 - sa) * dst[c];
            }
        }
        dst[3] = sa + ba * (1.0 - sa);
    }
}

#[inline(always)]
fn to_u8(v: f32) -> u8 {
    (v * 255.0 + 0.5).clamp(0.0, 255.0) as u8
}

/// Composites the layers (bottom first) into a straight RGBA8 buffer of `width` x `height`.
/// Every pass rectangle must lie inside both its source raster and the output.
pub fn composite(width: u32, height: u32, passes: &[Pass]) -> Vec<u8> {
    let w = width as usize;
    let rb = w * 4;
    let len = rb * height as usize;
    let passes: Vec<&Pass> = passes
        .iter()
        .filter(|p| p.opacity > 0.0 && p.width > 0 && p.height > 0)
        .collect();
    debug_assert!(passes.iter().all(|p| p.dst_x + p.width <= width
        && p.dst_y + p.height <= height
        && p.src_x + p.width <= p.pixels.width
        && p.src_y + p.height <= p.pixels.height));

    // Fast path: one plain layer exactly covering the output is the layer itself.
    if let [p] = passes.as_slice() {
        if p.neutral
            && p.opacity >= 1.0
            && p.dst_x == 0
            && p.dst_y == 0
            && p.src_x == 0
            && p.src_y == 0
            && p.width == width
            && p.height == height
            && p.pixels.width == width
            && p.pixels.height == height
        {
            return p.pixels.data.clone();
        }
    }

    let mut out = vec![0u8; len];
    if passes.is_empty() || len == 0 {
        return out;
    }
    out.par_chunks_mut(rb).enumerate().for_each_init(
        || vec![0f32; rb],
        |acc, (y, row)| {
            let y = y as u32;
            acc.fill(0.0);
            for pass in &passes {
                if y < pass.dst_y || y >= pass.dst_y + pass.height {
                    continue;
                }
                let sy = (pass.src_y + y - pass.dst_y) as usize;
                let spw = pass.pixels.width as usize;
                let s0 = (sy * spw + pass.src_x as usize) * 4;
                let n = pass.width as usize * 4;
                let d0 = pass.dst_x as usize * 4;
                blend_row(&mut acc[d0..d0 + n], &pass.pixels.data[s0..s0 + n], pass);
            }
            for (o, a) in row
                .as_chunks_mut::<4>()
                .0
                .iter_mut()
                .zip(acc.as_chunks::<4>().0.iter())
            {
                let alpha = a[3];
                if alpha <= 0.0 {
                    continue; // stays transparent black
                }
                let inv = 1.0 / alpha;
                o[0] = to_u8(a[0] * inv);
                o[1] = to_u8(a[1] * inv);
                o[2] = to_u8(a[2] * inv);
                o[3] = to_u8(alpha);
            }
        },
    );
    out
}
