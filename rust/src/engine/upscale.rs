//! Upscaling with Real-ESRGAN general x4v3 (see `model.rs`; runtime in `ai.rs`).
//!
//! The model takes fixed 128 x 128 tiles and returns them 4x larger. Tiles overlap: `PAD`
//! pixels on each side are discarded (they lack context) and the next `BAND` pixels are
//! cross-faded linearly with the neighbouring tile, so there are no seams. Rows of tiles are
//! accumulated in a strip buffer, so memory stays proportional to the image width. x2 runs
//! the x4 model and averages 2 x 2 blocks. Alpha is resized separately.

use std::path::Path;

use anyhow::{bail, Result};
use fast_image_resize::PixelType;
use ort::session::Session;
use ort::value::Tensor;
use rayon::prelude::*;

use super::ai::{self, ort_err};
use super::raster::{resize_bytes, Raster};

/// Scale of the model.
pub const MODEL_SCALE: usize = 4;
/// Model input tile.
const TILE: usize = 128;
/// Discarded border of each tile.
const PAD: usize = 8;
/// Cross-fade between neighbouring tiles.
const BAND: usize = 16;
/// Kept part of a tile.
const CORE: usize = TILE - 2 * PAD;
/// Distance between tiles.
const STEP: usize = CORE - BAND;
/// GPU when available; `ai` falls back to the CPU.
const ACCELERATE: bool = true;

/// Start (in input pixels) of the kept part of each tile along an axis of `len` pixels.
fn starts(len: usize) -> Vec<usize> {
    let n = if len <= CORE {
        1
    } else {
        (len - CORE).div_ceil(STEP) + 1
    };
    (0..n).map(|i| i * STEP).collect()
}

/// Number of model runs for an image.
pub fn tiles(w: u32, h: u32) -> usize {
    starts(w as usize).len() * starts(h as usize).len()
}

/// Weight of output pixel `o` (relative to the start of the kept part, in output pixels)
/// for tile `i` of `n`: ramps where the tile overlaps its neighbours.
#[inline]
fn weight(o: usize, i: usize, n: usize) -> f32 {
    let band = BAND * MODEL_SCALE;
    let core = CORE * MODEL_SCALE;
    if i > 0 && o < band {
        (o as f32 + 0.5) / band as f32
    } else if i + 1 < n && o >= core - band {
        1.0 - (o - (core - band)) as f32 / band as f32 - 0.5 / band as f32
    } else {
        1.0
    }
}

/// Index `i` reflected into `0..len` without repeating the edge (-1 -> 1, len -> len - 2).
#[inline]
fn mirror(i: isize, len: usize) -> usize {
    if len == 1 {
        return 0;
    }
    let period = 2 * (len as isize - 1);
    let m = i.rem_euclid(period);
    (if m < len as isize { m } else { period - m }) as usize
}

fn run_model(session: &mut Session, input: &[f32]) -> Result<Vec<f32>> {
    let t = TILE as i64;
    let tensor = Tensor::from_array((vec![1i64, 3, t, t], input.to_vec())).map_err(ort_err)?;
    let outputs = session.run(ort::inputs![tensor]).map_err(ort_err)?;
    let (_, data) = outputs[0].try_extract_tensor::<f32>().map_err(ort_err)?;
    if data.len() != 3 * TILE * TILE * MODEL_SCALE * MODEL_SCALE {
        bail!("el modelo de ampliación devolvió un resultado inesperado");
    }
    Ok(data.to_vec())
}

/// Upscales `img` by `factor` (2 or 4) with the model at `model_path`. `tick` is called
/// before every tile and stops the work when it fails (cancel).
pub fn upscale(
    img: &Raster,
    factor: u32,
    model_path: &Path,
    tick: &mut dyn FnMut() -> Result<()>,
) -> Result<Raster> {
    if !model_path.is_file() {
        bail!("no se encuentra el modelo de ampliación; descárgalo de nuevo");
    }
    upscale_with(img, factor, tick, |input| {
        ai::with_session(model_path, ACCELERATE, |session| run_model(session, input))
    })
}

/// `upscale` with the model as a function from a 3 x 128 x 128 tile (RGB, 0..1) to its
/// 3 x 512 x 512 result.
pub fn upscale_with(
    img: &Raster,
    factor: u32,
    tick: &mut dyn FnMut() -> Result<()>,
    model: impl Fn(&[f32]) -> Result<Vec<f32>>,
) -> Result<Raster> {
    if factor != 2 && factor != 4 {
        bail!("solo se puede ampliar x2 o x4");
    }
    let (w, h) = (img.width as usize, img.height as usize);
    if w == 0 || h == 0 {
        bail!("la imagen está vacía");
    }
    let reduce = MODEL_SCALE / factor as usize;
    let (ow, oh) = (w * factor as usize, h * factor as usize);
    let mut out = vec![0u8; ow * oh * 4];

    let xs = starts(w);
    let ys = starts(h);
    let s = MODEL_SCALE;
    let (bw, core) = (w * s, CORE * s);
    // Accumulated RGB of the output rows covered by the current row of tiles.
    let mut acc = vec![0f32; core * bw * 3];
    let plane = TILE * TILE;
    let oplane = plane * s * s;
    for (j, &ty) in ys.iter().enumerate() {
        for (i, &tx) in xs.iter().enumerate() {
            tick()?;
            // Tile input, mirrored at the borders: repeating the edge pixels makes the model
            // draw streaks along the image border.
            let mut input = vec![0f32; 3 * plane];
            for v in 0..TILE {
                let sy = mirror(ty as isize - PAD as isize + v as isize, h);
                for u in 0..TILE {
                    let sx = mirror(tx as isize - PAD as isize + u as isize, w);
                    let p = &img.data[(sy * w + sx) * 4..(sy * w + sx) * 4 + 3];
                    for c in 0..3 {
                        input[c * plane + v * TILE + u] = p[c] as f32 / 255.0;
                    }
                }
            }
            let pred = model(&input)?;
            if pred.len() != 3 * oplane {
                bail!("el modelo de ampliación devolvió un resultado inesperado");
            }
            // Kept part into the strip, weighted.
            let x0 = tx * s;
            let cols = core.min(bw - x0);
            acc.par_chunks_mut(bw * 3)
                .enumerate()
                .take(core.min(h * s - ty * s))
                .for_each(|(r, row)| {
                    let wy = weight(r, j, ys.len());
                    let tr = PAD * s + r;
                    for cx in 0..cols {
                        let wgt = wy * weight(cx, i, xs.len());
                        let tc = PAD * s + cx;
                        let dst = &mut row[(x0 + cx) * 3..(x0 + cx) * 3 + 3];
                        for c in 0..3 {
                            dst[c] += wgt * pred[c * oplane + tr * TILE * s + tc];
                        }
                    }
                });
        }
        // Rows no later tile touches are final.
        let last = j + 1 == ys.len();
        let done = if last {
            h * s - ty * s
        } else {
            (ys[j + 1] - ty) * s
        };
        let y_out = ty * s / reduce;
        let rows_out = done / reduce;
        let acc_ref = &acc;
        out.par_chunks_mut(ow * 4)
            .skip(y_out)
            .take(rows_out)
            .enumerate()
            .for_each(|(r, row)| {
                for (x, px) in row.as_chunks_mut::<4>().0.iter_mut().enumerate() {
                    for c in 0..3 {
                        let mut sum = 0.0;
                        for dy in 0..reduce {
                            let line = &acc_ref[(r * reduce + dy) * bw * 3..];
                            for dx in 0..reduce {
                                sum += line[(x * reduce + dx) * 3 + c];
                            }
                        }
                        let v = sum / (reduce * reduce) as f32;
                        px[c] = (v * 255.0 + 0.5).clamp(0.0, 255.0) as u8;
                    }
                }
            });
        if !last {
            // Keep the cross-fade band for the next row of tiles.
            acc.copy_within(done * bw * 3.., 0);
            let keep = core - done;
            acc[keep * bw * 3..].fill(0.0);
        }
    }

    // Alpha: resized on its own (the model only sees colour).
    let alpha: Vec<u8> = img.data.par_chunks(4).map(|p| p[3]).collect();
    if alpha.par_iter().all(|&a| a == 255) {
        out.par_chunks_mut(4).for_each(|p| p[3] = 255);
    } else {
        let big = resize_bytes(
            &alpha,
            w as u32,
            h as u32,
            ow as u32,
            oh as u32,
            PixelType::U8,
            false,
        )?;
        out.par_chunks_mut(4)
            .zip(big.par_iter())
            .for_each(|(p, &a)| p[3] = a);
    }
    Raster::from_rgba(ow as u32, oh as u32, out)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Nearest-neighbour "model".
    fn nearest(input: &[f32]) -> Result<Vec<f32>> {
        let s = MODEL_SCALE;
        let (t, o) = (TILE, TILE * s);
        let mut out = vec![0f32; 3 * o * o];
        for c in 0..3 {
            for y in 0..o {
                for x in 0..o {
                    out[c * o * o + y * o + x] = input[c * t * t + (y / s) * t + x / s];
                }
            }
        }
        Ok(out)
    }

    #[test]
    fn mirror_reflects_without_repeating_the_edge() {
        let got: Vec<usize> = (-5..9).map(|i| mirror(i, 4)).collect();
        assert_eq!(got, [1, 2, 3, 2, 1, 0, 1, 2, 3, 2, 1, 0, 1, 2]);
        assert!((-300..300).all(|i| mirror(i, 1) == 0));
        assert_eq!((mirror(-1, 2), mirror(2, 2), mirror(-130, 3)), (1, 0, 2));
    }

    #[test]
    fn tiles_cover_the_image_and_weights_sum_to_one() {
        for len in [1, 50, CORE, CORE + 1, 300, 1000] {
            let st = starts(len);
            assert!(st.last().unwrap() + CORE >= len, "{len}");
            let n = st.len();
            for o in 0..len * MODEL_SCALE {
                let sum: f32 = st
                    .iter()
                    .enumerate()
                    .filter(|(_, &t)| o >= t * MODEL_SCALE && o < (t + CORE) * MODEL_SCALE)
                    .map(|(i, &t)| weight(o - t * MODEL_SCALE, i, n))
                    .sum();
                assert!((sum - 1.0).abs() < 1e-5, "len {len} o {o}: {sum}");
            }
        }
    }

    #[test]
    fn tiled_result_has_no_seams() {
        // With a nearest-neighbour model the blended tiles must equal plain nearest scaling.
        let (w, h) = (301u32, 157u32);
        let data: Vec<u8> = (0..w * h * 4)
            .map(|i| {
                if i % 4 == 3 {
                    255
                } else {
                    ((i * 37) % 251) as u8
                }
            })
            .collect();
        let img = Raster::from_rgba(w, h, data).unwrap();
        let mut ticks = 0;
        let out = upscale_with(
            &img,
            4,
            &mut || {
                ticks += 1;
                Ok(())
            },
            nearest,
        )
        .unwrap();
        assert_eq!(ticks, tiles(w, h));
        assert_eq!((out.width, out.height), (w * 4, h * 4));
        for y in 0..out.height as usize {
            for x in 0..out.width as usize {
                let o = &out.data[(y * out.width as usize + x) * 4..][..4];
                let i = &img.data[((y / 4) * w as usize + x / 4) * 4..][..4];
                assert!(
                    o.iter().zip(i).all(|(a, b)| a.abs_diff(*b) <= 1),
                    "({x}, {y}): {o:?} vs {i:?}"
                );
            }
        }
        // x2 averages 2 x 2 blocks of the x4 result.
        let out2 = upscale_with(&img, 2, &mut || Ok(()), nearest).unwrap();
        assert_eq!((out2.width, out2.height), (w * 2, h * 2));
        assert_eq!(&out2.data[..4], &img.data[..4]);
    }

    #[test]
    fn cancel_stops_and_alpha_is_kept() {
        let img = Raster::from_rgba(200, 200, vec![128; 200 * 200 * 4]).unwrap();
        let mut n = 0;
        let err = upscale_with(
            &img,
            2,
            &mut || {
                n += 1;
                if n > 2 {
                    bail!("operación cancelada")
                }
                Ok(())
            },
            nearest,
        )
        .unwrap_err();
        assert!(err.to_string().contains("cancelada"));
        let out = upscale_with(&img, 2, &mut || Ok(()), nearest).unwrap();
        assert!(out.data.chunks(4).all(|p| p[3] == 128));
        assert!(upscale_with(&img, 3, &mut || Ok(()), nearest).is_err());
    }
}
