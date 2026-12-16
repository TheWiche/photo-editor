//! Magic eraser: LaMa inpainting (see `model.rs`; runtime in `ai.rs`).
//!
//! The hole is split into clusters; each cluster is processed on a square crop around it with
//! enough context, resized to the model resolution, and the result is resized back and blended
//! into the full resolution layer with a soft edge. Pixels outside the hole are not touched,
//! and the layer alpha is kept.

use std::path::Path;

use anyhow::{bail, Result};
use fast_image_resize::PixelType;
use ort::session::Session;
use ort::value::Tensor;
use rayon::prelude::*;

use super::ai::{self, ort_err};
use super::paint::Coverage;
use super::raster::{resize_bytes, Raster};

/// Model resolution (the ONNX export has a fixed 512 x 512 input).
pub const SIZE: usize = 512;
/// Coverage above this is part of the hole.
const HOLE_THRESHOLD: f32 = 0.05;
/// Mask dilation at model resolution, so anti-aliased object edges are regenerated too.
const DILATE: usize = 4;
/// Tile size used to find separate hole clusters.
const TILE: usize = 16;
/// Above this many clusters everything is processed as one crop.
const MAX_CLUSTERS: usize = 12;
/// XNNPACK on Android. Not DirectML: every LaMa export fails there at run time (a MatMul of the
/// Fourier units is rejected by DirectML 1.15 with E_INVALIDARG), so trying the GPU first only
/// costs a failed load (~10 s) before the CPU fallback in `ai`.
const ACCELERATE: bool = cfg!(not(windows));

/// Rectangle in layer pixels, half open.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Area {
    pub x0: usize,
    pub y0: usize,
    pub x1: usize,
    pub y1: usize,
}

impl Area {
    fn union(self, o: Area) -> Area {
        Area {
            x0: self.x0.min(o.x0),
            y0: self.y0.min(o.y0),
            x1: self.x1.max(o.x1),
            y1: self.y1.max(o.y1),
        }
    }

    fn intersects(self, o: Area) -> bool {
        self.x0 < o.x1 && o.x0 < self.x1 && self.y0 < o.y1 && o.y0 < self.y1
    }

    fn w(self) -> usize {
        self.x1 - self.x0
    }

    fn h(self) -> usize {
        self.y1 - self.y0
    }
}

/// Crop processed by the model for a hole with bounding box `hole`: a square with 128 px of
/// context on each side (at least 1/8 of the hole size for big holes), never smaller than the
/// model resolution so small holes are not upscaled; shifted inside the layer and clipped to
/// it. Little context keeps the model output close to full resolution.
pub fn context(hole: Area, lw: usize, lh: usize) -> Area {
    let side = hole.w().max(hole.h());
    let s = (side + 256).max(side * 5 / 4).max(SIZE);
    let (cw, ch) = (s.min(lw), s.min(lh));
    let cx = (hole.x0 + hole.x1) / 2;
    let cy = (hole.y0 + hole.y1) / 2;
    let x0 = cx.saturating_sub(cw / 2).min(lw - cw);
    let y0 = cy.saturating_sub(ch / 2).min(lh - ch);
    Area {
        x0,
        y0,
        x1: x0 + cw,
        y1: y0 + ch,
    }
}

/// Hole bounding boxes grouped so that their context crops do not overlap.
pub fn clusters(hole: &Coverage, lw: usize, lh: usize) -> Vec<Area> {
    // Per tile: bounding box of its hole pixels.
    let tw = hole.w.div_ceil(TILE);
    let th = hole.h.div_ceil(TILE);
    let tiles: Vec<Option<Area>> = (0..tw * th)
        .into_par_iter()
        .map(|t| {
            let (tx, ty) = (t % tw, t / tw);
            let mut b: Option<Area> = None;
            for y in ty * TILE..((ty + 1) * TILE).min(hole.h) {
                for x in tx * TILE..((tx + 1) * TILE).min(hole.w) {
                    if hole.k[y * hole.w + x] > HOLE_THRESHOLD {
                        let p = Area {
                            x0: hole.x0 + x,
                            y0: hole.y0 + y,
                            x1: hole.x0 + x + 1,
                            y1: hole.y0 + y + 1,
                        };
                        b = Some(b.map_or(p, |b| b.union(p)));
                    }
                }
            }
            b
        })
        .collect();
    // Connected tiles (8-neighbourhood) form a component.
    let mut seen = vec![false; tiles.len()];
    let mut boxes = Vec::new();
    for start in 0..tiles.len() {
        if seen[start] || tiles[start].is_none() {
            continue;
        }
        seen[start] = true;
        let mut stack = vec![start];
        let mut b = tiles[start].unwrap();
        while let Some(t) = stack.pop() {
            let (tx, ty) = ((t % tw) as isize, (t / tw) as isize);
            for (ox, oy) in [
                (-1, -1),
                (0, -1),
                (1, -1),
                (-1, 0),
                (1, 0),
                (-1, 1),
                (0, 1),
                (1, 1),
            ] {
                let (nx, ny) = (tx + ox, ty + oy);
                if nx < 0 || ny < 0 || nx >= tw as isize || ny >= th as isize {
                    continue;
                }
                let n = ny as usize * tw + nx as usize;
                if let (false, Some(nb)) = (seen[n], tiles[n]) {
                    seen[n] = true;
                    b = b.union(nb);
                    stack.push(n);
                }
            }
        }
        boxes.push(b);
    }
    // Merge holes whose crops overlap, until stable.
    loop {
        let mut merged = false;
        'outer: for i in 0..boxes.len() {
            for j in i + 1..boxes.len() {
                if context(boxes[i], lw, lh).intersects(context(boxes[j], lw, lh)) {
                    let b = boxes.swap_remove(j);
                    boxes[i] = boxes[i].union(b);
                    merged = true;
                    break 'outer;
                }
            }
        }
        if !merged {
            break;
        }
    }
    if boxes.len() > MAX_CLUSTERS {
        let all = boxes.iter().copied().reduce(Area::union).unwrap();
        boxes = vec![all];
    }
    boxes
}

/// Fills the hole (coverage above a small threshold) of `img`. `None` when the hole is empty.
pub fn erase(img: &Raster, hole: &Coverage, model_path: &Path) -> Result<Option<Raster>> {
    let (lw, lh) = (img.width as usize, img.height as usize);
    let targets = clusters(hole, lw, lh);
    if targets.is_empty() {
        return Ok(None);
    }
    if !model_path.is_file() {
        bail!("no se encuentra el modelo del borrador mágico; descárgalo de nuevo");
    }
    let mut out = img.clone();
    let mut pending: Vec<bool> = hole.k.iter().map(|&k| k > HOLE_THRESHOLD).collect();
    for t in targets {
        fill(
            &mut out,
            hole,
            &mut pending,
            t,
            context(t, lw, lh),
            |image, mask| {
                ai::with_session(model_path, ACCELERATE, |session| run(session, image, mask))
            },
        )?;
    }
    Ok(Some(out))
}

/// Inpaints the still pending hole pixels inside `target` using the model on `crop`.
/// `model(rgb, hole)` takes three 8-bit RGB planes and a 0/1 hole plane at `SIZE` x `SIZE`
/// and returns three RGB planes. Pending pixels outside `target` are hidden from the model
/// (they are filled later) and left untouched.
fn fill(
    out: &mut Raster,
    hole: &Coverage,
    pending: &mut [bool],
    target: Area,
    crop: Area,
    model: impl Fn(&[u8], &[u8]) -> Result<Vec<u8>>,
) -> Result<()> {
    let (cw, ch) = (crop.w(), crop.h());
    let pending_at = |x: usize, y: usize, pending: &[bool]| {
        x >= hole.x0
            && y >= hole.y0
            && x < hole.x0 + hole.w
            && y < hole.y0 + hole.h
            && pending[(y - hole.y0) * hole.w + (x - hole.x0)]
    };
    // 255 = unknown to the model; `tgt` marks the pixels filled now.
    let mut bin = vec![0u8; cw * ch];
    let mut tgt = vec![0u8; cw * ch];
    bin.par_chunks_mut(cw)
        .zip(tgt.par_chunks_mut(cw))
        .enumerate()
        .for_each(|(row, (line, tl))| {
            let y = crop.y0 + row;
            for (i, (v, t)) in line.iter_mut().zip(tl.iter_mut()).enumerate() {
                let x = crop.x0 + i;
                if pending_at(x, y, pending) {
                    *v = 255;
                    if x >= target.x0 && x < target.x1 && y >= target.y0 && y < target.y1 {
                        *t = 255;
                    }
                }
            }
        });

    // Model inputs: RGB planes and the (dilated) hole at the model resolution.
    let pixels = out.crop(crop.x0 as u32, crop.y0 as u32, cw as u32, ch as u32);
    let small = resize_bytes(
        &pixels.data,
        cw as u32,
        ch as u32,
        SIZE as u32,
        SIZE as u32,
        PixelType::U8x4,
        false,
    )?;
    let small_mask = resize_bytes(
        &bin,
        cw as u32,
        ch as u32,
        SIZE as u32,
        SIZE as u32,
        PixelType::U8,
        false,
    )?;
    let mask = dilate(
        &small_mask
            .iter()
            .map(|&m| (m > 0) as u8)
            .collect::<Vec<_>>(),
        SIZE,
        SIZE,
        DILATE,
    );
    let plane = SIZE * SIZE;
    let mut rgb = vec![0u8; 3 * plane];
    for (c, dst) in rgb.chunks_mut(plane).enumerate() {
        dst.par_iter_mut()
            .enumerate()
            .for_each(|(i, v)| *v = small[i * 4 + c]);
    }

    let pred = model(&rgb, &mask)?;
    if pred.len() != 3 * plane {
        bail!("el modelo devolvió un resultado de tamaño inesperado");
    }
    let mut rgba = vec![255u8; plane * 4];
    rgba.par_chunks_mut(4).enumerate().for_each(|(i, p)| {
        for c in 0..3 {
            p[c] = pred[c * plane + i];
        }
    });
    let filled = resize_bytes(
        &rgba,
        SIZE as u32,
        SIZE as u32,
        cw as u32,
        ch as u32,
        PixelType::U8x4,
        false,
    )?;

    // Soft edge: 1 in the hole, fading out within the dilated area the model regenerated.
    let ratio = cw.max(ch) as f32 / SIZE as f32;
    let sigma = (DILATE as f32 * ratio / 2.5).max(0.8);
    let weight = soft_mask(&tgt, &bin, cw, ch, sigma);

    let lw = out.width as usize;
    out.data
        .par_chunks_mut(lw * 4)
        .skip(crop.y0)
        .take(ch)
        .enumerate()
        .for_each(|(row, line)| {
            for i in 0..cw {
                let w = weight[row * cw + i];
                if w <= 0.0 {
                    continue;
                }
                let x = crop.x0 + i;
                let p = &mut line[x * 4..x * 4 + 3];
                let f = &filled[(row * cw + i) * 4..(row * cw + i) * 4 + 3];
                for c in 0..3 {
                    p[c] =
                        (p[c] as f32 * (1.0 - w) + f[c] as f32 * w + 0.5).clamp(0.0, 255.0) as u8;
                }
            }
        });
    for (row, line) in tgt.chunks(cw).enumerate() {
        for (i, &t) in line.iter().enumerate() {
            if t > 0 {
                let (x, y) = (crop.x0 + i, crop.y0 + row);
                pending[(y - hole.y0) * hole.w + (x - hole.x0)] = false;
            }
        }
    }
    Ok(())
}

/// Square dilation (max filter) of a 0/1 mask.
fn dilate(m: &[u8], w: usize, h: usize, r: usize) -> Vec<u8> {
    let mut rows = vec![0u8; m.len()];
    rows.par_chunks_mut(w).enumerate().for_each(|(y, out)| {
        let src = &m[y * w..(y + 1) * w];
        for (x, o) in out.iter_mut().enumerate() {
            *o = src[x.saturating_sub(r)..(x + r + 1).min(w)]
                .iter()
                .copied()
                .max()
                .unwrap_or(0);
        }
    });
    let mut out = vec![0u8; m.len()];
    out.par_chunks_mut(w).enumerate().for_each(|(y, line)| {
        for (x, o) in line.iter_mut().enumerate() {
            *o = (y.saturating_sub(r)..(y + r + 1).min(h))
                .map(|yy| rows[yy * w + x])
                .max()
                .unwrap_or(0);
        }
    });
    out
}

/// 1 on `tgt`, 0 on the other `unknown` pixels, `clamp(2 * gaussian(tgt), 0, 1)` elsewhere
/// (three box passes).
fn soft_mask(tgt: &[u8], unknown: &[u8], w: usize, h: usize, sigma: f32) -> Vec<f32> {
    let r = ((((12.0 * sigma * sigma / 3.0 + 1.0).sqrt() - 1.0) / 2.0).round() as usize).max(1);
    let mut m: Vec<f32> = tgt.iter().map(|&v| v as f32 / 255.0).collect();
    for _ in 0..3 {
        box_rows(&mut m, w, r);
    }
    let mut t = transpose(&m, w, h);
    for _ in 0..3 {
        box_rows(&mut t, h, r);
    }
    transpose(&t, h, w)
        .into_iter()
        .zip(tgt.iter().zip(unknown))
        .map(|(v, (&t, &u))| {
            if t > 0 {
                1.0
            } else if u > 0 {
                0.0
            } else {
                (v * 2.0).clamp(0.0, 1.0)
            }
        })
        .collect()
}

/// Box blur along rows, zero outside.
fn box_rows(m: &mut [f32], w: usize, r: usize) {
    let win = (2 * r + 1) as f32;
    m.par_chunks_mut(w)
        .for_each_init(Vec::new, |src: &mut Vec<f32>, row| {
            src.clear();
            src.extend_from_slice(row);
            let get = |i: isize| {
                if i < 0 || i >= w as isize {
                    0.0
                } else {
                    src[i as usize]
                }
            };
            let mut sum: f32 = (-(r as isize)..=r as isize).map(get).sum();
            for (i, v) in row.iter_mut().enumerate() {
                *v = sum / win;
                sum += get(i as isize + r as isize + 1) - get(i as isize - r as isize);
            }
        });
}

fn transpose(m: &[f32], w: usize, h: usize) -> Vec<f32> {
    let mut out = vec![0f32; m.len()];
    out.par_chunks_mut(h).enumerate().for_each(|(x, col)| {
        for (y, v) in col.iter_mut().enumerate() {
            *v = m[y * w + x];
        }
    });
    out
}

/// Runs the LaMa export: `image` f32 [1,3,512,512] RGB 0..1 with the hole zeroed, `mask` f32
/// [1,1,512,512] (1 hole), output f32 RGB in 0..255 (0..1 is accepted too).
fn run(session: &mut Session, rgb: &[u8], hole: &[u8]) -> Result<Vec<u8>> {
    let inputs = session.inputs();
    if inputs.len() != 2 {
        bail!("el modelo de borrado no tiene el formato esperado");
    }
    let mask_idx = inputs
        .iter()
        .position(|i| i.name().to_ascii_lowercase().contains("mask"))
        .unwrap_or(1);
    let image_name = inputs[1 - mask_idx].name().to_string();
    let mask_name = inputs[mask_idx].name().to_string();
    let n = SIZE as i64;
    let plane = SIZE * SIZE;
    let image: Vec<f32> = rgb
        .iter()
        .enumerate()
        .map(|(i, &v)| v as f32 / 255.0 * (1 - hole[i % plane]) as f32)
        .collect();
    let mask: Vec<f32> = hole.iter().map(|&h| h as f32).collect();
    let image = Tensor::from_array((vec![1i64, 3, n, n], image)).map_err(ort_err)?;
    let mask = Tensor::from_array((vec![1i64, 1, n, n], mask)).map_err(ort_err)?;
    let outputs = session
        .run(ort::inputs![image_name => image, mask_name => mask])
        .map_err(ort_err)?;
    let (_, data) = outputs[0].try_extract_tensor::<f32>().map_err(ort_err)?;
    if data.len() != 3 * plane {
        bail!("el modelo devolvió un resultado de tamaño inesperado");
    }
    let max = data.iter().copied().fold(0.0, f32::max);
    let scale = if max > 2.0 { 1.0 } else { 255.0 };
    Ok(data
        .iter()
        .map(|&v| (v * scale + 0.5).clamp(0.0, 255.0) as u8)
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cov(x0: usize, y0: usize, w: usize, h: usize, f: impl Fn(usize, usize) -> f32) -> Coverage {
        let mut k = vec![0f32; w * h];
        for y in 0..h {
            for x in 0..w {
                k[y * w + x] = f(x0 + x, y0 + y);
            }
        }
        Coverage { x0, y0, w, h, k }
    }

    #[test]
    fn context_is_square_inside_the_layer() {
        let c = context(
            Area {
                x0: 10,
                y0: 10,
                x1: 30,
                y1: 20,
            },
            1000,
            800,
        );
        assert_eq!((c.w(), c.h()), (512, 512));
        assert_eq!((c.x0, c.y0), (0, 0));
        let c = context(
            Area {
                x0: 300,
                y0: 300,
                x1: 700,
                y1: 450,
            },
            1000,
            800,
        );
        assert_eq!((c.w(), c.h()), (656, 656));
        assert!(c.x0 <= 300 && c.x1 >= 700 && c.y0 <= 300 && c.y1 >= 450);
        // Larger than the layer: the whole layer.
        let c = context(
            Area {
                x0: 0,
                y0: 0,
                x1: 90,
                y1: 60,
            },
            100,
            60,
        );
        assert_eq!(
            c,
            Area {
                x0: 0,
                y0: 0,
                x1: 100,
                y1: 60
            }
        );
    }

    #[test]
    fn far_apart_holes_are_separate_clusters() {
        let blob = |cx: f32, cy: f32| {
            move |x: usize, y: usize| ((x as f32 - cx).hypot(y as f32 - cy) < 8.0) as u8 as f32
        };
        let (a, b) = (blob(100.0, 100.0), blob(1800.0, 1500.0));
        let hole = cov(0, 0, 2000, 1600, |x, y| a(x, y).max(b(x, y)));
        let c = clusters(&hole, 2000, 1600);
        assert_eq!(c.len(), 2);
        // Close holes share one crop.
        let b2 = blob(160.0, 120.0);
        let hole = cov(0, 0, 2000, 1600, |x, y| a(x, y).max(b2(x, y)));
        assert_eq!(clusters(&hole, 2000, 1600).len(), 1);
        // Below the threshold nothing is a hole.
        let hole = cov(0, 0, 50, 50, |_, _| 0.01);
        assert!(clusters(&hole, 50, 50).is_empty());
    }

    #[test]
    fn fill_replaces_only_the_hole_with_a_soft_edge() {
        let (w, h) = (300usize, 200usize);
        let mut img = Raster::from_rgba(w as u32, h as u32, vec![100; w * h * 4]).unwrap();
        for p in img.data.as_chunks_mut::<4>().0 {
            p[3] = 200;
        }
        let hole = cov(140, 90, 20, 20, |_, _| 1.0);
        let target = clusters(&hole, w, h)[0];
        let crop = context(target, w, h);
        let mut pending = vec![true; hole.k.len()];
        // Fake model: paints the masked area white.
        fill(&mut img, &hole, &mut pending, target, crop, |_, mask| {
            let mut out = vec![0u8; 3 * SIZE * SIZE];
            for c in 0..3 {
                for i in 0..SIZE * SIZE {
                    out[c * SIZE * SIZE + i] = if mask[i] > 0 { 255 } else { 100 };
                }
            }
            Ok(out)
        })
        .unwrap();
        assert!(pending.iter().all(|&p| !p));
        let px = |x: usize, y: usize| &img.data[(y * w + x) * 4..(y * w + x) * 4 + 4];
        assert_eq!(px(150, 100), &[255, 255, 255, 200]);
        assert_eq!(px(140, 90)[0], 255);
        assert_eq!(px(10, 10), &[100, 100, 100, 200]);
        let edge = px(137, 100)[0];
        assert!(edge > 100 && edge < 255, "soft edge {edge}");
    }
}
