//! Retouch tools: clone stamp, healing brush, blur and pixelate.
//!
//! Every tool reads only the layer as it was before the stroke and mixes a "target" image
//! into it with the stroke weights (brush hardness, opacity, selection), in premultiplied
//! space. The healing brush is gradient-domain: it clones the source texture and adds a smooth
//! membrane that interpolates the colour difference measured on the ring just outside the
//! stroke (push-pull pyramid), so the patch takes the destination's colour and light
//! without carrying the blemish into it.

use anyhow::Result;
use rayon::prelude::*;

use super::paint::Coverage;
use super::raster::Raster;
use crate::api::editor::RetouchEffect;

type Px = [f32; 4];

#[inline]
fn premul(p: &[u8]) -> Px {
    let a = p[3] as f32 / 255.0;
    [
        p[0] as f32 / 255.0 * a,
        p[1] as f32 / 255.0 * a,
        p[2] as f32 / 255.0 * a,
        a,
    ]
}

/// Bilinear premultiplied sample at layer coordinates (pixel centres at +0.5); `None`
/// outside the layer.
fn sample(img: &Raster, x: f32, y: f32) -> Option<Px> {
    let (w, h) = (img.width as i64, img.height as i64);
    let fx = x - 0.5;
    let fy = y - 0.5;
    if fx < -0.5 || fy < -0.5 || fx > w as f32 - 0.5 || fy > h as f32 - 0.5 {
        return None;
    }
    let x0 = fx.floor() as i64;
    let y0 = fy.floor() as i64;
    let tx = fx - x0 as f32;
    let ty = fy - y0 as f32;
    let get = |xi: i64, yi: i64| {
        let xi = xi.clamp(0, w - 1) as usize;
        let yi = yi.clamp(0, h - 1) as usize;
        let i = (yi * w as usize + xi) * 4;
        premul(&img.data[i..i + 4])
    };
    let (a, b, c, d) = (
        get(x0, y0),
        get(x0 + 1, y0),
        get(x0, y0 + 1),
        get(x0 + 1, y0 + 1),
    );
    let mut out = [0f32; 4];
    for i in 0..4 {
        out[i] =
            (a[i] * (1.0 - tx) + b[i] * tx) * (1.0 - ty) + (c[i] * (1.0 - tx) + d[i] * tx) * ty;
    }
    Some(out)
}

/// Pre-stroke pixels of the coverage rectangle, premultiplied.
fn region(img: &Raster, cov: &Coverage) -> Vec<Px> {
    let lw = img.width as usize;
    let mut out = vec![[0f32; 4]; cov.w * cov.h];
    out.par_chunks_mut(cov.w)
        .enumerate()
        .for_each(|(row, dst)| {
            let s = ((cov.y0 + row) * lw + cov.x0) * 4;
            for (d, p) in dst
                .iter_mut()
                .zip(img.data[s..s + cov.w * 4].as_chunks::<4>().0)
            {
                *d = premul(p);
            }
        });
    out
}

/// Mixes `target` (premultiplied, coverage sized) into a copy of `img` with the weights.
fn mix(img: &Raster, cov: &Coverage, target: &[Px], weight_ok: &[bool]) -> Option<Raster> {
    let lw = img.width as usize;
    let mut out = img.clone();
    out.data
        .par_chunks_mut(lw * 4)
        .skip(cov.y0)
        .take(cov.h)
        .enumerate()
        .for_each(|(row, line)| {
            for i in 0..cov.w {
                let j = row * cov.w + i;
                let k = cov.k[j];
                if k <= 0.0 || !weight_ok[j] {
                    continue;
                }
                let x = cov.x0 + i;
                let p = &mut line[x * 4..x * 4 + 4];
                let d = premul(p);
                let t = target[j];
                let a = d[3] * (1.0 - k) + t[3] * k;
                if a <= 1e-6 {
                    p.copy_from_slice(&[0, 0, 0, 0]);
                    continue;
                }
                for c in 0..3 {
                    let v = (d[c] * (1.0 - k) + t[c] * k) / a;
                    p[c] = (v * 255.0 + 0.5).clamp(0.0, 255.0) as u8;
                }
                p[3] = (a * 255.0 + 0.5).clamp(0.0, 255.0) as u8;
            }
        });
    let rb = lw * 4;
    let rows = cov.y0 * rb..(cov.y0 + cov.h) * rb;
    (img.data[rows.clone()] != out.data[rows]).then_some(out)
}

/// Clone stamp: target = layer sampled at +(`dx`, `dy`) layer pixels.
pub fn clone(img: &Raster, cov: &Coverage, dx: f32, dy: f32) -> Option<Raster> {
    let (target, ok) = shifted(img, cov, dx, dy);
    mix(img, cov, &target, &ok)
}

fn shifted(img: &Raster, cov: &Coverage, dx: f32, dy: f32) -> (Vec<Px>, Vec<bool>) {
    let n = cov.w * cov.h;
    let mut target = vec![[0f32; 4]; n];
    let mut ok = vec![false; n];
    target
        .par_chunks_mut(cov.w)
        .zip(ok.par_chunks_mut(cov.w))
        .enumerate()
        .for_each(|(row, (t, o))| {
            let y = (cov.y0 + row) as f32 + 0.5 + dy;
            for i in 0..cov.w {
                let x = (cov.x0 + i) as f32 + 0.5 + dx;
                if let Some(s) = sample(img, x, y) {
                    t[i] = s;
                    o[i] = true;
                }
            }
        });
    (target, ok)
}

/// Healing brush. `cov` must have a margin of at least two weightless pixels around the
/// stroke (see `Coverage::expanded`): that ring is where the colour difference is measured.
pub fn heal(img: &Raster, cov: &Coverage, hole: &[bool], dx: f32, dy: f32) -> Option<Raster> {
    let (src, ok) = shifted(img, cov, dx, dy);
    let dst = region(img, cov);
    let n = cov.w * cov.h;
    // Known values: straight colour difference destination - source on the ring.
    let mut diff = vec![[0f32; 3]; n];
    let mut known = vec![0f32; n];
    for j in 0..n {
        if !hole[j] && ok[j] && dst[j][3] > 1e-3 && src[j][3] > 1e-3 {
            for c in 0..3 {
                diff[j][c] = dst[j][c] / dst[j][3] - src[j][c] / src[j][3];
            }
            known[j] = 1.0;
        }
    }
    if known.iter().all(|&k| k == 0.0) {
        // No ring to learn from (stroke covers the layer edge): plain clone.
        return mix(img, cov, &src, &ok);
    }
    let membrane = push_pull(&diff, &known, cov.w, cov.h);
    let target: Vec<Px> = (0..n)
        .into_par_iter()
        .map(|j| {
            let s = src[j];
            if s[3] <= 1e-6 {
                return s;
            }
            // Healed colour on the source alpha, re-premultiplied.
            let mut t = [0f32; 4];
            for c in 0..3 {
                t[c] = ((s[c] / s[3] + membrane[j][c]).clamp(0.0, 1.0)) * s[3];
            }
            t[3] = s[3];
            t
        })
        .collect();
    mix(img, cov, &target, &ok)
}

/// Smooth interpolation of sparse values (weights 0/1) over the whole grid: averages known
/// values down an image pyramid, then fills each level from the bilinearly upsampled coarser
/// level. A fast approximation of a membrane (Laplace) interpolant.
fn push_pull(vals: &[[f32; 3]], weights: &[f32], w: usize, h: usize) -> Vec<[f32; 3]> {
    if w <= 1 && h <= 1 {
        return vals.to_vec();
    }
    // Push: 2x2 weighted averages.
    let (cw, ch) = (w.div_ceil(2), h.div_ceil(2));
    let mut cv = vec![[0f32; 3]; cw * ch];
    let mut cwt = vec![0f32; cw * ch];
    for y in 0..ch {
        for x in 0..cw {
            let mut sum = [0f32; 3];
            let mut ws = 0f32;
            for (sx, sy) in [
                (2 * x, 2 * y),
                (2 * x + 1, 2 * y),
                (2 * x, 2 * y + 1),
                (2 * x + 1, 2 * y + 1),
            ] {
                if sx < w && sy < h {
                    let i = sy * w + sx;
                    let wt = weights[i];
                    ws += wt;
                    for c in 0..3 {
                        sum[c] += vals[i][c] * wt;
                    }
                }
            }
            let i = y * cw + x;
            if ws > 0.0 {
                cv[i] = [sum[0] / ws, sum[1] / ws, sum[2] / ws];
            }
            cwt[i] = ws.min(1.0);
        }
    }
    let coarse = push_pull(&cv, &cwt, cw, ch);
    // Pull: fill unknowns from the upsampled coarse level.
    let mut out = vec![[0f32; 3]; w * h];
    out.par_chunks_mut(w).enumerate().for_each(|(y, row)| {
        let fy = ((y as f32 + 0.5) / 2.0 - 0.5).clamp(0.0, (ch - 1) as f32);
        let y0 = fy.floor() as usize;
        let y1 = (y0 + 1).min(ch - 1);
        let ty = fy - y0 as f32;
        for (x, o) in row.iter_mut().enumerate() {
            let fx = ((x as f32 + 0.5) / 2.0 - 0.5).clamp(0.0, (cw - 1) as f32);
            let x0 = fx.floor() as usize;
            let x1 = (x0 + 1).min(cw - 1);
            let tx = fx - x0 as f32;
            let i = y * w + x;
            let wt = weights[i];
            for c in 0..3 {
                let up = (coarse[y0 * cw + x0][c] * (1.0 - tx) + coarse[y0 * cw + x1][c] * tx)
                    * (1.0 - ty)
                    + (coarse[y1 * cw + x0][c] * (1.0 - tx) + coarse[y1 * cw + x1][c] * tx) * ty;
                o[c] = vals[i][c] * wt + up * (1.0 - wt);
            }
        }
    });
    out
}

/// Blur or pixelate target for the coverage rectangle. `amount` is the blur standard
/// deviation or the block size, in layer pixels.
pub fn effect(
    img: &Raster,
    cov: &Coverage,
    effect: RetouchEffect,
    amount: f32,
) -> Result<Option<Raster>> {
    let target = match effect {
        RetouchEffect::Blur => blurred(img, cov, amount.max(0.3)),
        RetouchEffect::Pixelate => pixelated(img, cov, (amount.round() as usize).max(2)),
    };
    let ok = vec![true; cov.w * cov.h];
    Ok(mix(img, cov, &target, &ok))
}

fn blurred(img: &Raster, cov: &Coverage, sigma: f32) -> Vec<Px> {
    // Three box passes approximate a gaussian; read a margin so edges blur correctly.
    let r = ((((12.0 * sigma * sigma / 3.0 + 1.0).sqrt() - 1.0) / 2.0).round() as usize).max(1);
    let margin = 3 * r + 1;
    let lw = img.width as usize;
    let lh = img.height as usize;
    let x0 = cov.x0.saturating_sub(margin);
    let y0 = cov.y0.saturating_sub(margin);
    let x1 = (cov.x0 + cov.w + margin).min(lw);
    let y1 = (cov.y0 + cov.h + margin).min(lh);
    let (w, h) = (x1 - x0, y1 - y0);
    let mut buf = region(
        img,
        &Coverage {
            x0,
            y0,
            w,
            h,
            k: Vec::new(),
        },
    );
    for _ in 0..3 {
        box_rows(&mut buf, w, r);
    }
    let mut t = transpose(&buf, w, h);
    for _ in 0..3 {
        box_rows(&mut t, h, r);
    }
    let buf = transpose(&t, h, w);
    let mut out = vec![[0f32; 4]; cov.w * cov.h];
    out.par_chunks_mut(cov.w).enumerate().for_each(|(row, o)| {
        let s = (cov.y0 + row - y0) * w + (cov.x0 - x0);
        o.copy_from_slice(&buf[s..s + cov.w]);
    });
    out
}

/// Box blur along rows; samples outside the row repeat the edge pixel.
fn box_rows(buf: &mut [Px], w: usize, r: usize) {
    let win = (2 * r + 1) as f32;
    buf.par_chunks_mut(w)
        .for_each_init(Vec::new, |src: &mut Vec<Px>, row| {
            src.clear();
            src.extend_from_slice(row);
            let get = |i: isize| src[i.clamp(0, w as isize - 1) as usize];
            let mut sum = [0f32; 4];
            for i in -(r as isize)..=r as isize {
                let p = get(i);
                for c in 0..4 {
                    sum[c] += p[c];
                }
            }
            for (i, v) in row.iter_mut().enumerate() {
                for c in 0..4 {
                    v[c] = sum[c] / win;
                }
                let add = get(i as isize + r as isize + 1);
                let sub = get(i as isize - r as isize);
                for c in 0..4 {
                    sum[c] += add[c] - sub[c];
                }
            }
        });
}

fn transpose(buf: &[Px], w: usize, h: usize) -> Vec<Px> {
    let mut out = vec![[0f32; 4]; buf.len()];
    out.par_chunks_mut(h).enumerate().for_each(|(x, col)| {
        for (y, v) in col.iter_mut().enumerate() {
            *v = buf[y * w + x];
        }
    });
    out
}

/// Block averages on a grid aligned to the layer origin.
fn pixelated(img: &Raster, cov: &Coverage, block: usize) -> Vec<Px> {
    let lw = img.width as usize;
    let lh = img.height as usize;
    let bx0 = cov.x0 / block;
    let by0 = cov.y0 / block;
    let bx1 = (cov.x0 + cov.w).div_ceil(block);
    let by1 = (cov.y0 + cov.h).div_ceil(block);
    let bw = bx1 - bx0;
    let avgs: Vec<Px> = (0..(by1 - by0) * bw)
        .into_par_iter()
        .map(|b| {
            let (bx, by) = (bx0 + b % bw, by0 + b / bw);
            let mut sum = [0f32; 4];
            let mut n = 0f32;
            for y in by * block..((by + 1) * block).min(lh) {
                for x in bx * block..((bx + 1) * block).min(lw) {
                    let i = (y * lw + x) * 4;
                    let p = premul(&img.data[i..i + 4]);
                    for c in 0..4 {
                        sum[c] += p[c];
                    }
                    n += 1.0;
                }
            }
            if n > 0.0 {
                for v in &mut sum {
                    *v /= n;
                }
            }
            sum
        })
        .collect();
    let mut out = vec![[0f32; 4]; cov.w * cov.h];
    out.par_chunks_mut(cov.w).enumerate().for_each(|(row, o)| {
        let by = (cov.y0 + row) / block - by0;
        for (i, v) in o.iter_mut().enumerate() {
            let bx = (cov.x0 + i) / block - bx0;
            *v = avgs[by * bw + bx];
        }
    });
    out
}

/// 256-bin luminance histogram (Rec.709 weights) of the pixels with non-zero alpha.
pub fn histogram(img: &Raster) -> Vec<u32> {
    img.data
        .par_chunks(4 * 4096)
        .fold(
            || vec![0u32; 256],
            |mut bins, chunk| {
                for p in chunk.as_chunks::<4>().0 {
                    if p[3] != 0 {
                        let l =
                            (54 * p[0] as u32 + 183 * p[1] as u32 + 19 * p[2] as u32 + 128) >> 8;
                        bins[l.min(255) as usize] += 1;
                    }
                }
                bins
            },
        )
        .reduce(
            || vec![0u32; 256],
            |mut a, b| {
                for (x, y) in a.iter_mut().zip(b) {
                    *x += y;
                }
                a
            },
        )
}
