//! Selections: an 8-bit coverage mask in document pixels (antialiased edges, feathering).

use std::sync::Arc;

use anyhow::{bail, Result};
use fast_image_resize::PixelType;
use rayon::prelude::*;

use super::raster::{resize_bytes, Raster};
use crate::api::editor::{Point, Rect, SelectionMode};

/// Non-empty selection covering a `width` x `height` document.
#[derive(Clone)]
pub struct Selection {
    pub width: u32,
    pub height: u32,
    pub mask: Arc<Vec<u8>>,
    pub bounds: Rect,
}

impl Selection {
    /// `None` when the mask is empty.
    pub fn from_mask(width: u32, height: u32, mask: Vec<u8>) -> Option<Selection> {
        debug_assert_eq!(mask.len(), width as usize * height as usize);
        let w = width as usize;
        let rows: Vec<Option<(usize, usize)>> = mask
            .par_chunks(w.max(1))
            .map(|row| {
                Some((
                    row.iter().position(|&v| v != 0)?,
                    row.iter().rposition(|&v| v != 0)?,
                ))
            })
            .collect();
        let y0 = rows.iter().position(Option::is_some)?;
        let y1 = rows.iter().rposition(Option::is_some)?;
        let (mut x0, mut x1) = (usize::MAX, 0);
        for (a, b) in rows[y0..=y1].iter().flatten() {
            x0 = x0.min(*a);
            x1 = x1.max(*b);
        }
        let bounds = Rect {
            x: x0 as i32,
            y: y0 as i32,
            width: (x1 - x0 + 1) as u32,
            height: (y1 - y0 + 1) as u32,
        };
        Some(Selection {
            width,
            height,
            mask: Arc::new(mask),
            bounds,
        })
    }

    /// Coverage at a document pixel, 0 outside.
    #[inline]
    pub fn at(&self, x: i64, y: i64) -> u8 {
        if x < 0 || y < 0 || x >= self.width as i64 || y >= self.height as i64 {
            0
        } else {
            self.mask[y as usize * self.width as usize + x as usize]
        }
    }
}

fn empty(w: u32, h: u32) -> Vec<u8> {
    vec![0u8; w as usize * h as usize]
}

/// Clipped integer row/column range of a rectangle.
fn clip(rect: &Rect, w: u32, h: u32) -> Option<(usize, usize, usize, usize)> {
    let x0 = (rect.x as i64).clamp(0, w as i64);
    let y0 = (rect.y as i64).clamp(0, h as i64);
    let x1 = (rect.x as i64 + rect.width as i64).clamp(0, w as i64);
    let y1 = (rect.y as i64 + rect.height as i64).clamp(0, h as i64);
    (x1 > x0 && y1 > y0).then_some((x0 as usize, y0 as usize, x1 as usize, y1 as usize))
}

pub fn rect_mask(w: u32, h: u32, rect: &Rect) -> Vec<u8> {
    let mut m = empty(w, h);
    if let Some((x0, y0, x1, y1)) = clip(rect, w, h) {
        m.par_chunks_mut(w as usize)
            .skip(y0)
            .take(y1 - y0)
            .for_each(|row| row[x0..x1].fill(255));
    }
    m
}

/// Ellipse inscribed in `rect`, antialiased.
pub fn ellipse_mask(w: u32, h: u32, rect: &Rect) -> Vec<u8> {
    let mut m = empty(w, h);
    let (a, b) = (rect.width as f64 / 2.0, rect.height as f64 / 2.0);
    if a < 0.5 || b < 0.5 {
        return m;
    }
    let (cx, cy) = (rect.x as f64 + a, rect.y as f64 + b);
    let Some((x0, y0, x1, y1)) = clip(rect, w, h) else {
        return m;
    };
    let min_r = a.min(b);
    m.par_chunks_mut(w as usize)
        .enumerate()
        .skip(y0)
        .take(y1 - y0)
        .for_each(|(y, row)| {
            let dy = (y as f64 + 0.5 - cy) / b;
            for (x, v) in row.iter_mut().enumerate().take(x1).skip(x0) {
                let dx = (x as f64 + 0.5 - cx) / a;
                let f = (dx * dx + dy * dy).sqrt();
                let d = (f - 1.0) * min_r; // approximate signed distance in pixels
                *v = ((0.5 - d).clamp(0.0, 1.0) * 255.0 + 0.5) as u8;
            }
        });
    m
}

/// Closed polygon (even-odd rule), antialiased with 4 sub-scanlines and exact horizontal
/// coverage at span ends.
pub fn polygon_mask(w: u32, h: u32, points: &[Point]) -> Vec<u8> {
    let mut m = empty(w, h);
    let pts: Vec<(f64, f64)> = points
        .iter()
        .filter(|p| p.x.is_finite() && p.y.is_finite())
        .map(|p| (p.x as f64, p.y as f64))
        .collect();
    if pts.len() < 3 {
        return m;
    }
    let edges: Vec<((f64, f64), (f64, f64))> = (0..pts.len())
        .map(|i| (pts[i], pts[(i + 1) % pts.len()]))
        .filter(|(a, b)| a.1 != b.1)
        .collect();
    let ymin = pts
        .iter()
        .map(|p| p.1)
        .fold(f64::MAX, f64::min)
        .floor()
        .max(0.0) as usize;
    let ymax = (pts
        .iter()
        .map(|p| p.1)
        .fold(f64::MIN, f64::max)
        .ceil()
        .max(0.0) as usize)
        .min(h as usize);
    if ymin >= ymax {
        return m;
    }
    const SUB: usize = 4;
    let wf = w as f64;
    m.par_chunks_mut(w as usize)
        .enumerate()
        .skip(ymin)
        .take(ymax - ymin)
        .for_each_init(
            || (vec![0f32; w as usize + 1], Vec::new()),
            |(acc, xs), (y, row)| {
                acc.fill(0.0);
                for s in 0..SUB {
                    let sy = y as f64 + (s as f64 + 0.5) / SUB as f64;
                    xs.clear();
                    for &((x0, y0), (x1, y1)) in &edges {
                        if (y0 <= sy && sy < y1) || (y1 <= sy && sy < y0) {
                            xs.push(x0 + (sy - y0) / (y1 - y0) * (x1 - x0));
                        }
                    }
                    xs.sort_by(f64::total_cmp);
                    for pair in xs.as_chunks::<2>().0 {
                        let a = pair[0].clamp(0.0, wf);
                        let b = pair[1].clamp(0.0, wf);
                        if b <= a {
                            continue;
                        }
                        let (ia, ib) = (a.floor() as usize, b.floor() as usize);
                        if ia == ib {
                            acc[ia] += (b - a) as f32;
                        } else {
                            acc[ia] += (ia as f64 + 1.0 - a) as f32;
                            for v in &mut acc[ia + 1..ib] {
                                *v += 1.0;
                            }
                            acc[ib] += (b - ib as f64) as f32;
                        }
                    }
                }
                for (v, a) in row.iter_mut().zip(acc.iter()) {
                    *v = ((a / SUB as f32).clamp(0.0, 1.0) * 255.0 + 0.5) as u8;
                }
            },
        );
    m
}

/// Magic wand on a straight RGBA composite: pixels whose channels all differ by at most
/// `tolerance` from the seed, either connected to it (4-neighbourhood) or anywhere.
pub fn wand_mask(img: &Raster, x: i32, y: i32, tolerance: u8, contiguous: bool) -> Result<Vec<u8>> {
    if x < 0 || y < 0 || x as u32 >= img.width || y as u32 >= img.height {
        bail!("el punto de la varita mágica está fuera de la imagen");
    }
    let (w, h) = (img.width as usize, img.height as usize);
    let si = (y as usize * w + x as usize) * 4;
    let seed: [u8; 4] = img.data[si..si + 4].try_into().expect("4 bytes");
    let tol = tolerance as i32;
    let matches = |p: &[u8; 4]| (0..4).all(|c| (p[c] as i32 - seed[c] as i32).abs() <= tol);
    let px = img.data.as_chunks::<4>().0;

    if !contiguous {
        return Ok(px
            .par_iter()
            .map(|p| if matches(p) { 255 } else { 0 })
            .collect());
    }
    // Scanline flood fill.
    let mut m = vec![0u8; w * h];
    let mut stack = vec![(x as usize, y as usize)];
    while let Some((sx, sy)) = stack.pop() {
        let row = sy * w;
        if m[row + sx] != 0 || !matches(&px[row + sx]) {
            continue;
        }
        let mut l = sx;
        while l > 0 && m[row + l - 1] == 0 && matches(&px[row + l - 1]) {
            l -= 1;
        }
        let mut r = sx;
        while r + 1 < w && m[row + r + 1] == 0 && matches(&px[row + r + 1]) {
            r += 1;
        }
        m[row + l..=row + r].fill(255);
        for ny in [sy.wrapping_sub(1), sy + 1] {
            if ny >= h {
                continue;
            }
            let nrow = ny * w;
            let mut i = l;
            while i <= r {
                if m[nrow + i] == 0 && matches(&px[nrow + i]) {
                    stack.push((i, ny));
                    // Skip the rest of this run: one seed per run is enough.
                    while i <= r && m[nrow + i] == 0 && matches(&px[nrow + i]) {
                        i += 1;
                    }
                } else {
                    i += 1;
                }
            }
        }
    }
    Ok(m)
}

/// Combines a new shape with the current selection.
pub fn combine(
    current: Option<&Selection>,
    shape: Vec<u8>,
    mode: SelectionMode,
    w: u32,
    h: u32,
) -> Option<Selection> {
    let cur = current.filter(|s| s.width == w && s.height == h);
    let mask = match (mode, cur) {
        (SelectionMode::Replace, _) | (SelectionMode::Add, None) => shape,
        (SelectionMode::Subtract | SelectionMode::Intersect, None) => return None,
        (SelectionMode::Add, Some(c)) => c
            .mask
            .par_iter()
            .zip(shape.par_iter())
            .map(|(&a, &b)| a.max(b))
            .collect(),
        (SelectionMode::Subtract, Some(c)) => c
            .mask
            .par_iter()
            .zip(shape.par_iter())
            .map(|(&a, &b)| ((a as u32 * (255 - b as u32) + 127) / 255) as u8)
            .collect(),
        (SelectionMode::Intersect, Some(c)) => c
            .mask
            .par_iter()
            .zip(shape.par_iter())
            .map(|(&a, &b)| ((a as u32 * b as u32 + 127) / 255) as u8)
            .collect(),
    };
    Selection::from_mask(w, h, mask)
}

pub fn select_all(w: u32, h: u32) -> Option<Selection> {
    Selection::from_mask(w, h, vec![255; w as usize * h as usize])
}

pub fn invert(current: Option<&Selection>, w: u32, h: u32) -> Option<Selection> {
    match current.filter(|s| s.width == w && s.height == h) {
        None => select_all(w, h),
        Some(s) => Selection::from_mask(w, h, s.mask.par_iter().map(|&v| 255 - v).collect()),
    }
}

/// Gaussian-like blur of the mask (three box blur passes) with standard deviation `radius / 2`.
pub fn feather(sel: &Selection, radius: f32) -> Option<Selection> {
    if !radius.is_finite() || radius < 0.5 {
        return Some(sel.clone());
    }
    let sigma = (radius.min(1000.0) / 2.0) as f64;
    // Box radius for three passes approximating the gaussian.
    let r = (((12.0 * sigma * sigma / 3.0 + 1.0).sqrt() - 1.0) / 2.0)
        .round()
        .max(1.0) as usize;
    let (w, h) = (sel.width as usize, sel.height as usize);
    let mut m: Vec<u8> = sel.mask.as_ref().clone();
    for _ in 0..3 {
        blur_rows(&mut m, w, r);
    }
    let mut t = transpose(&m, w, h);
    for _ in 0..3 {
        blur_rows(&mut t, h, r);
    }
    Selection::from_mask(sel.width, sel.height, transpose(&t, h, w))
}

/// Box blur of radius `r` along rows of length `w` (edges clamp to zero coverage outside).
fn blur_rows(m: &mut [u8], w: usize, r: usize) {
    let win = (2 * r + 1) as u32;
    m.par_chunks_mut(w)
        .for_each_init(Vec::new, |src: &mut Vec<u8>, row| {
            src.clear();
            src.extend_from_slice(row);
            let get = |i: isize| {
                if i < 0 || i as usize >= w {
                    0u32
                } else {
                    src[i as usize] as u32
                }
            };
            let mut sum: u32 = (-(r as isize)..=r as isize).map(get).sum();
            for (i, v) in row.iter_mut().enumerate() {
                *v = ((sum + win / 2) / win) as u8;
                let i = i as isize;
                sum = sum + get(i + r as isize + 1) - get(i - r as isize);
            }
        });
}

fn transpose(m: &[u8], w: usize, h: usize) -> Vec<u8> {
    let mut out = vec![0u8; m.len()];
    // Rows of the output are columns of the input.
    out.par_chunks_mut(h).enumerate().for_each(|(x, row)| {
        for (y, v) in row.iter_mut().enumerate() {
            *v = m[y * w + x];
        }
    });
    out
}

/// White RGBA overlay with alpha = coverage, at `pw` x `ph`.
pub fn overlay(sel: &Selection, pw: u32, ph: u32) -> Result<Vec<u8>> {
    let small = if pw == sel.width && ph == sel.height {
        sel.mask.as_ref().clone()
    } else {
        resize_bytes(
            &sel.mask,
            sel.width,
            sel.height,
            pw,
            ph,
            PixelType::U8,
            false,
        )?
    };
    Ok(small
        .par_iter()
        .flat_map_iter(|&a| [255, 255, 255, a])
        .collect())
}
