//! Depth estimation with Depth Anything V2 Small (see `model.rs`; runtime in `ai.rs`) and the
//! portrait (depth of field) blur built on it.
//!
//! The model predicts relative inverse depth (larger = nearer) at about 518 px; it is
//! normalised to 0..1 (1 = nearest) and sampled bilinearly at full resolution.
//!
//! Blur: every pixel gets a radius from its depth distance to the focus plane. A few blurred
//! copies with doubling radii are computed (large radii on downscaled copies, which is cheap
//! and loses nothing) and each pixel interpolates between the two copies around its radius.
//! Each copy is fed only by pixels blurred at least about as much as it (normalised
//! convolution), so the sharper subject does not leave a halo on the blurred background.

use std::path::Path;

use anyhow::{bail, Result};
use fast_image_resize::PixelType;
use ort::session::Session;
use ort::value::Tensor;
use rayon::prelude::*;

use super::ai::{self, ort_err};
use super::raster::{resize_bytes, Raster};

/// Patch size of the model: input sides are multiples of it.
const PATCH: usize = 14;
/// Shorter input side (as the reference processor), unless the image is very elongated.
const SHORT: usize = 518;
/// Longer input side limit (attention memory grows with the square of the pixel count).
const LONG: usize = 1036;
const MEAN: [f32; 3] = [0.485, 0.456, 0.406];
const STD: [f32; 3] = [0.229, 0.224, 0.225];
/// GPU when available; `ai` falls back to the CPU.
const ACCELERATE: bool = true;

/// Maximum blur radius at strength 1, relative to the longest side of the layer.
const MAX_RADIUS: f32 = 0.025;
/// Depth difference from the focus plane that reaches the full radius.
const DEPTH_RANGE: f32 = 0.5;
/// Depth difference still considered in focus.
const IN_FOCUS: f32 = 0.05;
/// Smallest depth range of the blur ramp with the automatic focus (subject close to the
/// background).
const MIN_RANGE: f32 = 0.2;
/// Share of the subject (its farthest part) left outside the in-focus band, so that the soft
/// border of the depth map does not stretch the band into the background.
const SUBJECT_TAIL: f32 = 0.05;
/// Blurred copies, radii `r_max / 2^k`.
const LEVELS: usize = 5;

/// Relative depth, 1 = nearest, at the model resolution.
#[derive(Clone)]
pub struct DepthMap {
    pub w: usize,
    pub h: usize,
    pub d: Vec<f32>,
}

impl DepthMap {
    /// Bilinear sample at layer pixel (`x`, `y`) of a `lw` x `lh` layer.
    #[inline]
    fn at(&self, x: usize, y: usize, lw: usize, lh: usize) -> f32 {
        let sx =
            ((x as f32 + 0.5) * self.w as f32 / lw as f32 - 0.5).clamp(0.0, (self.w - 1) as f32);
        let sy =
            ((y as f32 + 0.5) * self.h as f32 / lh as f32 - 0.5).clamp(0.0, (self.h - 1) as f32);
        let (x0, y0) = (sx as usize, sy as usize);
        let (x1, y1) = ((x0 + 1).min(self.w - 1), (y0 + 1).min(self.h - 1));
        let (tx, ty) = (sx - x0 as f32, sy - y0 as f32);
        let a = self.d[y0 * self.w + x0] * (1.0 - tx) + self.d[y0 * self.w + x1] * tx;
        let b = self.d[y1 * self.w + x0] * (1.0 - tx) + self.d[y1 * self.w + x1] * tx;
        a * (1.0 - ty) + b * ty
    }
}

/// Model input size for a `w` x `h` image.
fn input_size(w: usize, h: usize) -> (usize, usize) {
    let round = |v: f32| ((v / PATCH as f32).round() as usize).max(1) * PATCH;
    let s = (SHORT as f32 / w.min(h) as f32).min(LONG as f32 / w.max(h) as f32);
    (round(w as f32 * s), round(h as f32 * s))
}

/// Depth of `img` (transparent parts are seen on white).
pub fn estimate(img: &Raster, model_path: &Path) -> Result<DepthMap> {
    if !model_path.is_file() {
        bail!("no se encuentra el modelo de profundidad; descárgalo de nuevo");
    }
    let (w, h) = (img.width as usize, img.height as usize);
    if w == 0 || h == 0 {
        bail!("la capa está vacía");
    }
    let (iw, ih) = input_size(w, h);
    let small = resize_bytes(
        &img.data,
        w as u32,
        h as u32,
        iw as u32,
        ih as u32,
        PixelType::U8x4,
        true,
    )?;
    let plane = iw * ih;
    let mut input = vec![0f32; 3 * plane];
    for (c, dst) in input.chunks_mut(plane).enumerate() {
        dst.par_iter_mut().enumerate().for_each(|(i, v)| {
            let p = &small[i * 4..i * 4 + 4];
            let a = p[3] as f32 / 255.0;
            let rgb = (p[c] as f32 * a + 255.0 * (1.0 - a)) / 255.0;
            *v = (rgb - MEAN[c]) / STD[c];
        });
    }
    let (ow, oh, raw) = ai::with_session(model_path, ACCELERATE, |session: &mut Session| {
        let t = Tensor::from_array((vec![1i64, 3, ih as i64, iw as i64], input.clone()))
            .map_err(ort_err)?;
        let outputs = session.run(ort::inputs![t]).map_err(ort_err)?;
        let (shape, data) = outputs[0].try_extract_tensor::<f32>().map_err(ort_err)?;
        let n = shape.len();
        if n < 2 {
            bail!("el modelo de profundidad devolvió un resultado inesperado");
        }
        let (oh, ow) = (shape[n - 2] as usize, shape[n - 1] as usize);
        if ow * oh != data.len() || ow == 0 || oh == 0 {
            bail!("el modelo de profundidad devolvió un resultado inesperado");
        }
        Ok((ow, oh, data.to_vec()))
    })?;
    let (lo, hi) = raw
        .iter()
        .fold((f32::MAX, f32::MIN), |(lo, hi), &v| (lo.min(v), hi.max(v)));
    if !(lo.is_finite() && hi.is_finite()) {
        bail!("el modelo de profundidad devolvió un resultado inesperado");
    }
    let range = (hi - lo).max(1e-6);
    Ok(DepthMap {
        w: ow,
        h: oh,
        d: raw.iter().map(|&v| (v - lo) / range).collect(),
    })
}

/// Greyscale layer of the depth map at the layer size (white = near), opaque.
pub fn depth_raster(depth: &DepthMap, w: u32, h: u32) -> Raster {
    let (lw, lh) = (w as usize, h as usize);
    let mut data = vec![255u8; lw * lh * 4];
    data.par_chunks_mut(lw * 4)
        .enumerate()
        .for_each(|(y, row)| {
            for (x, p) in row.as_chunks_mut::<4>().0.iter_mut().enumerate() {
                let v = (depth.at(x, y, lw, lh) * 255.0 + 0.5) as u8;
                p[0] = v;
                p[1] = v;
                p[2] = v;
            }
        });
    Raster {
        width: w,
        height: h,
        data,
    }
}

/// What stays sharp: the depth band `lo..=hi`; `range` is the distance from the band that
/// reaches the full blur radius.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Focus {
    pub lo: f32,
    pub hi: f32,
    pub range: f32,
}

/// Threshold that best splits `values` (0..1) in two groups (Otsu).
fn split(values: &[f32]) -> f32 {
    const BINS: usize = 128;
    let mut hist = [0u32; BINS];
    for &v in values {
        hist[((v * (BINS - 1) as f32) as usize).min(BINS - 1)] += 1;
    }
    let total = values.len() as f64;
    let sum: f64 = hist
        .iter()
        .enumerate()
        .map(|(i, &n)| i as f64 * n as f64)
        .sum();
    let (mut n0, mut sum0, mut best, mut at) = (0f64, 0f64, 0f64, 0usize);
    for (i, &n) in hist.iter().enumerate() {
        n0 += n as f64;
        sum0 += i as f64 * n as f64;
        let n1 = total - n0;
        if n0 == 0.0 || n1 == 0.0 {
            continue;
        }
        let diff = sum0 / n0 - (sum - sum0) / n1;
        let var = n0 * n1 * diff * diff;
        if var > best {
            best = var;
            at = i;
        }
    }
    (at + 1) as f32 / (BINS - 1) as f32
}

/// Focus at `point` (layer pixels): the depth plane there. Without a point: the whole
/// subject, taken as the near group of depths in the central part of the image, so that a
/// face is not blurred just because a shoulder or a hand is nearer.
pub fn focus_of(depth: &DepthMap, point: Option<(f32, f32)>, lw: usize, lh: usize) -> Focus {
    if let Some((x, y)) = point {
        let x = x.clamp(0.0, lw as f32 - 1.0) as usize;
        let y = y.clamp(0.0, lh as f32 - 1.0) as usize;
        let d = depth.at(x, y, lw, lh);
        return Focus {
            lo: d,
            hi: d,
            range: DEPTH_RANGE,
        };
    }
    let (w, h) = (depth.w, depth.h);
    let mut centre: Vec<f32> = (h / 5..h - h / 5)
        .flat_map(|y| (w / 5..w - w / 5).map(move |x| (x, y)))
        .map(|(x, y)| depth.d[y * w + x])
        .collect();
    if centre.is_empty() {
        centre = depth.d.clone();
    }
    let t = split(&depth.d);
    centre.sort_unstable_by(f32::total_cmp);
    let first = centre.partition_point(|&v| v < t);
    // No clear subject in the centre: focus on the nearest part of it.
    let subject = if first < centre.len() {
        &centre[first..]
    } else {
        &centre[centre.len() * 9 / 10..]
    };
    let lo = subject[(subject.len() as f32 * SUBJECT_TAIL) as usize];
    let mut back: Vec<f32> = depth.d.iter().copied().filter(|&v| v < t).collect();
    let range = if back.is_empty() {
        DEPTH_RANGE
    } else {
        let k = back.len() / 2;
        let median = *back.select_nth_unstable_by(k, f32::total_cmp).1;
        (lo - median).clamp(MIN_RANGE, DEPTH_RANGE)
    };
    Focus { lo, hi: 1.0, range }
}

/// Box blur of a planar f32 image (rows then columns), radius `r`, edges clamped.
fn box_blur(img: &mut [f32], w: usize, h: usize, ch: usize, r: usize) {
    if r == 0 {
        return;
    }
    let win = (2 * r + 1) as f32;
    // Rows.
    img.par_chunks_mut(w * ch)
        .for_each_init(Vec::new, |src: &mut Vec<f32>, row| {
            src.clear();
            src.extend_from_slice(row);
            for c in 0..ch {
                let get = |i: isize| src[i.clamp(0, w as isize - 1) as usize * ch + c];
                let mut sum: f32 = (-(r as isize)..=r as isize).map(get).sum();
                for x in 0..w {
                    row[x * ch + c] = sum / win;
                    sum += get(x as isize + r as isize + 1) - get(x as isize - r as isize);
                }
            }
        });
    // Columns, in vertical strips for cache friendliness.
    let stride = w * ch;
    let cols: Vec<Vec<f32>> = (0..w)
        .into_par_iter()
        .map(|x| {
            let mut out = vec![0f32; h * ch];
            for c in 0..ch {
                let get = |i: isize| img[i.clamp(0, h as isize - 1) as usize * stride + x * ch + c];
                let mut sum: f32 = (-(r as isize)..=r as isize).map(get).sum();
                for y in 0..h {
                    out[y * ch + c] = sum / win;
                    sum += get(y as isize + r as isize + 1) - get(y as isize - r as isize);
                }
            }
            out
        })
        .collect();
    img.par_chunks_mut(stride).enumerate().for_each(|(y, row)| {
        for (x, col) in cols.iter().enumerate() {
            row[x * ch..x * ch + ch].copy_from_slice(&col[y * ch..y * ch + ch]);
        }
    });
}

/// A blurred copy: premultiplied RGB + weight at `1 / scale` resolution.
struct Level {
    w: usize,
    h: usize,
    /// Layer pixels per level pixel.
    scale: f32,
    /// r, g, b, weight (r, g, b already divided by the weight).
    px: Vec<f32>,
}

impl Level {
    #[inline]
    fn at(&self, x: usize, y: usize) -> [f32; 3] {
        let sx = ((x as f32 + 0.5) / self.scale - 0.5).clamp(0.0, (self.w - 1) as f32);
        let sy = ((y as f32 + 0.5) / self.scale - 0.5).clamp(0.0, (self.h - 1) as f32);
        let (x0, y0) = (sx as usize, sy as usize);
        let (x1, y1) = ((x0 + 1).min(self.w - 1), (y0 + 1).min(self.h - 1));
        let (tx, ty) = (sx - x0 as f32, sy - y0 as f32);
        let p = |x: usize, y: usize| &self.px[(y * self.w + x) * 3..(y * self.w + x) * 3 + 3];
        let mut out = [0f32; 3];
        for (c, o) in out.iter_mut().enumerate() {
            let a = p(x0, y0)[c] * (1.0 - tx) + p(x1, y0)[c] * tx;
            let b = p(x0, y1)[c] * (1.0 - tx) + p(x1, y1)[c] * tx;
            *o = a * (1.0 - ty) + b * ty;
        }
        out
    }
}

/// Blur radius in layer pixels of every pixel, from its distance to the in-focus band.
fn radii(depth: &DepthMap, focus: Focus, r_max: f32, lw: usize, lh: usize) -> Vec<f32> {
    let mut r = vec![0f32; lw * lh];
    r.par_chunks_mut(lw).enumerate().for_each(|(y, row)| {
        for (x, v) in row.iter_mut().enumerate() {
            let d = depth.at(x, y, lw, lh);
            let dist = (focus.lo - d).max(d - focus.hi).max(0.0);
            let dd = (dist - IN_FOCUS).max(0.0);
            *v = r_max * (dd / (focus.range - IN_FOCUS)).min(1.0);
        }
    });
    r
}

/// Portrait blur of `img`. `strength` 0..1; `focus` in layer pixels (`None` = the whole
/// subject). Alpha is kept.
pub fn blur(
    img: &Raster,
    depth: &DepthMap,
    strength: f32,
    focus: Option<(f32, f32)>,
) -> Result<Raster> {
    let strength = if strength.is_finite() {
        strength.clamp(0.0, 1.0)
    } else {
        0.0
    };
    let (lw, lh) = (img.width as usize, img.height as usize);
    let r_max = strength * MAX_RADIUS * lw.max(lh) as f32;
    if r_max < 0.5 {
        return Ok(img.clone());
    }
    let rad = radii(depth, focus_of(depth, focus, lw, lh), r_max, lw, lh);

    let mut levels = Vec::with_capacity(LEVELS);
    for k in 0..LEVELS {
        let r = r_max / (1u32 << (LEVELS - 1 - k)) as f32;
        // Downscale so the blur radius is about 3 level pixels (cheap, no visible loss); never
        // a full resolution copy (memory on phones).
        let scale = (r / 3.0).max(1.5);
        let (w, h) = (
            ((lw as f32 / scale).round() as usize).max(1),
            ((lh as f32 / scale).round() as usize).max(1),
        );
        let scale_x = lw as f32 / w as f32;
        // Premultiplied by the feed weight: r, g, b, weight.
        let mut px = vec![0f32; w * h * 4];
        px.par_chunks_mut(w * 4).enumerate().for_each(|(y, row)| {
            let (sy0, sy1) = (
                (y as f32 * scale_x) as usize,
                (((y + 1) as f32 * scale_x) as usize).clamp((y as f32 * scale_x) as usize + 1, lh),
            );
            for x in 0..w {
                let (sx0, sx1) = (
                    (x as f32 * scale_x) as usize,
                    (((x + 1) as f32 * scale_x) as usize)
                        .clamp((x as f32 * scale_x) as usize + 1, lw),
                );
                let mut acc = [0f32; 4];
                for sy in sy0.min(lh - 1)..sy1 {
                    for sx in sx0.min(lw - 1)..sx1 {
                        let i = sy * lw + sx;
                        // Only pixels blurred at least about as much as this copy feed it
                        // (a pixel spreads no further than its own radius), so sharper
                        // parts leave no halo on the blurred background.
                        let f = ((rad[i] - r * 0.5) / (r * 0.5)).clamp(0.0, 1.0) + 1e-4;
                        let p = &img.data[i * 4..i * 4 + 3];
                        acc[0] += p[0] as f32 * f;
                        acc[1] += p[1] as f32 * f;
                        acc[2] += p[2] as f32 * f;
                        acc[3] += f;
                    }
                }
                row[x * 4..x * 4 + 4].copy_from_slice(&acc);
            }
        });
        // Gaussian-like blur: three box passes of radius r / sqrt(3) each, in level pixels.
        let br = ((r / scale_x) / 3f32.sqrt()).round() as usize;
        for _ in 0..3 {
            box_blur(&mut px, w, h, 4, br.max(1));
        }
        let rgb: Vec<f32> = px
            .par_chunks(4)
            .flat_map_iter(|p| {
                let wgt = p[3].max(1e-6);
                [p[0] / wgt, p[1] / wgt, p[2] / wgt]
            })
            .collect();
        levels.push((
            r,
            Level {
                w,
                h,
                scale: scale_x,
                px: rgb,
            },
        ));
    }

    let mut out = img.clone();
    out.data
        .par_chunks_mut(lw * 4)
        .enumerate()
        .for_each(|(y, row)| {
            for (x, p) in row.as_chunks_mut::<4>().0.iter_mut().enumerate() {
                let r = rad[y * lw + x];
                if r < 0.25 {
                    continue;
                }
                // Between the sharp image (radius 0) or level k-1 and level k.
                let k = levels
                    .iter()
                    .position(|(lr, _)| *lr >= r)
                    .unwrap_or(LEVELS - 1);
                let (r1, hi) = (&levels[k].0, levels[k].1.at(x, y));
                let (r0, lo) = if k == 0 {
                    (0.0, [p[0] as f32, p[1] as f32, p[2] as f32])
                } else {
                    (levels[k - 1].0, levels[k - 1].1.at(x, y))
                };
                let t = ((r - r0) / (r1 - r0).max(1e-6)).clamp(0.0, 1.0);
                for c in 0..3 {
                    p[c] = (lo[c] * (1.0 - t) + hi[c] * t + 0.5).clamp(0.0, 255.0) as u8;
                }
            }
        });
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn map(w: usize, h: usize, f: impl Fn(usize, usize) -> f32) -> DepthMap {
        DepthMap {
            w,
            h,
            d: (0..w * h).map(|i| f(i % w, i / w)).collect(),
        }
    }

    #[test]
    fn input_size_keeps_the_aspect_in_patches() {
        assert_eq!(input_size(4000, 3000), (686, 518));
        assert_eq!(input_size(3000, 4000), (518, 686));
        let (w, h) = input_size(17498, 2801);
        assert!(w <= LONG && w % PATCH == 0 && h % PATCH == 0, "{w}x{h}");
        assert_eq!(input_size(1, 1), (518, 518));
    }

    #[test]
    fn in_focus_parts_stay_sharp_and_the_rest_is_blurred() {
        // Checkerboard; the left half is near (in focus), the right half far.
        let (w, h) = (400u32, 200u32);
        let data: Vec<u8> = (0..w * h)
            .flat_map(|i| {
                let (x, y) = (i % w, i / w);
                let v = if (x / 2 + y / 2) % 2 == 0 { 250 } else { 5 };
                [v, v, v, 255]
            })
            .collect();
        let img = Raster::from_rgba(w, h, data).unwrap();
        let depth = map(40, 20, |x, _| if x < 20 { 1.0 } else { 0.0 });
        let out = blur(&img, &depth, 1.0, None).unwrap();
        let px = |x: u32, y: u32| out.data[((y * w + x) * 4) as usize];
        assert_eq!(px(50, 100), img.data[((100 * w + 50) * 4) as usize]);
        let far = px(350, 100);
        assert!((90..170).contains(&far), "far pixel not blurred: {far}");
        assert!(out.data.chunks(4).all(|p| p[3] == 255));
        // Strength 0: unchanged; focus on the far half: the near half is blurred.
        assert_eq!(blur(&img, &depth, 0.0, None).unwrap(), img);
        let out = blur(&img, &depth, 1.0, Some((350.0, 100.0))).unwrap();
        let near = out.data[((100 * w + 50) * 4) as usize];
        assert!((90..170).contains(&near), "{near}");
    }

    #[test]
    fn a_sharp_subject_leaves_no_halo_on_the_background() {
        // Bright near square in the middle of a dark far background.
        let (w, h) = (400u32, 400u32);
        let inside = |x: u32, y: u32| (150..250).contains(&x) && (150..250).contains(&y);
        let data: Vec<u8> = (0..w * h)
            .flat_map(|i| {
                let v = if inside(i % w, i / w) { 250 } else { 10 };
                [v, v, v, 255]
            })
            .collect();
        let img = Raster::from_rgba(w, h, data).unwrap();
        let depth = map(40, 40, |x, y| {
            if (15..25).contains(&x) && (15..25).contains(&y) {
                1.0
            } else {
                0.0
            }
        });
        let out = blur(&img, &depth, 1.0, Some((200.0, 200.0))).unwrap();
        let px = |x: u32, y: u32| out.data[((y * w + x) * 4) as usize];
        assert_eq!(px(200, 200), 250);
        for (x, y) in [(270, 200), (200, 130), (300, 300), (120, 200)] {
            assert!(px(x, y) < 30, "halo at ({x}, {y}): {}", px(x, y));
        }
    }

    #[test]
    fn automatic_focus_keeps_the_whole_subject_sharp() {
        // Far background (0), and a subject whose depth goes from 0.6 (face) to 1.0 (hand).
        let depth = map(100, 100, |x, y| {
            if (20..80).contains(&x) && (20..80).contains(&y) {
                0.6 + 0.4 * (x - 20) as f32 / 59.0
            } else {
                0.0
            }
        });
        let f = focus_of(&depth, None, 100, 100);
        assert!(f.lo < 0.65 && f.hi == 1.0, "{f:?}");
        let r = radii(&depth, f, 10.0, 100, 100);
        assert!(
            (20..80).all(|x| r[50 * 100 + x] == 0.0),
            "subject blurred: {f:?}"
        );
        assert_eq!(r[5 * 100 + 5], 10.0);
        // A chosen point keeps the plane there only.
        let f = focus_of(&depth, Some((25.0, 50.0)), 100, 100);
        let r = radii(&depth, f, 10.0, 100, 100);
        assert!(r[50 * 100 + 25] == 0.0 && r[50 * 100 + 75] > 0.0);
    }

    #[test]
    fn depth_raster_is_white_where_near() {
        let depth = map(2, 1, |x, _| x as f32);
        let r = depth_raster(&depth, 10, 4);
        assert_eq!(&r.data[..4], &[0, 0, 0, 255]);
        assert_eq!(&r.data[9 * 4..10 * 4], &[255, 255, 255, 255]);
    }
}
