//! Background removal with ONNX Runtime (ISNet, see `model.rs`; runtime in `ai.rs`).

use std::path::Path;

use anyhow::{anyhow, bail, Result};
use fast_image_resize::PixelType;
use ort::session::{OutputSelector, RunOptions, Session};
use ort::value::Tensor;
use rayon::prelude::*;

use super::ai::{self, ort_err};
use super::raster::{resize_bytes, Raster};

/// ISNet input resolution.
const SIZE: usize = 1024;

fn run(session: &mut Session, input: &[f32]) -> Result<Vec<f32>> {
    let tensor = Tensor::from_array((vec![1i64, 3, SIZE as i64, SIZE as i64], input.to_vec()))
        .map_err(ort_err)?;
    // Only the final mask: ONNX Runtime then skips the side outputs (less memory and time).
    let first = session
        .outputs()
        .first()
        .map(|o| o.name().to_string())
        .ok_or_else(|| anyhow!("el modelo para quitar fondos no tiene el formato esperado"))?;
    let options = RunOptions::new()
        .map_err(ort_err)?
        .with_outputs(OutputSelector::no_default().with(first));
    let outputs = session
        .run_with_options(ort::inputs![tensor], &options)
        .map_err(ort_err)?;
    let (_, data) = outputs[0].try_extract_tensor::<f32>().map_err(ort_err)?;
    if data.len() < SIZE * SIZE {
        bail!("el modelo para quitar fondos devolvió un resultado inesperado");
    }
    Ok(data[..SIZE * SIZE].to_vec())
}

/// Foreground probability (0..1) at `SIZE` x `SIZE` for a `SIZE` x `SIZE` RGBA image.
fn predict(model_path: &Path, rgba: &[u8]) -> Result<Vec<f32>> {
    // ISNet preprocessing (as in DIS / rembg): x / max(x) - 0.5, NCHW.
    let max = rgba
        .par_chunks(4)
        .map(|p| p[0].max(p[1]).max(p[2]))
        .max()
        .unwrap_or(255)
        .max(1) as f32;
    let plane = SIZE * SIZE;
    let mut input = vec![0f32; 3 * plane];
    let (r, rest) = input.split_at_mut(plane);
    let (g, b) = rest.split_at_mut(plane);
    r.par_iter_mut()
        .zip(g.par_iter_mut())
        .zip(b.par_iter_mut())
        .zip(rgba.par_chunks(4))
        .for_each(|(((r, g), b), p)| {
            *r = p[0] as f32 / max - 0.5;
            *g = p[1] as f32 / max - 0.5;
            *b = p[2] as f32 / max - 0.5;
        });

    ai::with_session(model_path, true, |session| run(session, &input))
}

/// Returns a copy of `layer` whose alpha is multiplied by the predicted foreground mask.
/// Only the non transparent bounding box is analysed, so a small layer placed on a big
/// canvas gets the full model resolution.
pub fn cut_out(layer: &Raster, model_path: &Path) -> Result<Raster> {
    let (bx, by, bw, bh) = layer
        .opaque_bounds()
        .ok_or_else(|| anyhow!("la capa está vacía"))?;
    let region = layer.crop(bx, by, bw, bh);
    let small = resize_bytes(
        &region.data,
        bw,
        bh,
        SIZE as u32,
        SIZE as u32,
        PixelType::U8x4,
        false,
    )?;
    let pred = predict(model_path, &small)?;

    // Normalise to 0..1 like the reference implementation.
    let (lo, hi) = pred
        .par_iter()
        .fold(
            || (f32::MAX, f32::MIN),
            |(lo, hi), &v| (lo.min(v), hi.max(v)),
        )
        .reduce(|| (f32::MAX, f32::MIN), |a, b| (a.0.min(b.0), a.1.max(b.1)));
    let range = (hi - lo).max(1e-6);
    let mask_small: Vec<u8> = pred
        .par_iter()
        .map(|&v| (((v - lo) / range) * 255.0 + 0.5).clamp(0.0, 255.0) as u8)
        .collect();
    let mask = resize_bytes(
        &mask_small,
        SIZE as u32,
        SIZE as u32,
        bw,
        bh,
        PixelType::U8,
        false,
    )?;

    let mut out = layer.clone();
    let w = layer.width as usize;
    let (bx, by, bw) = (bx as usize, by as usize, bw as usize);
    out.data
        .par_chunks_mut(w * 4)
        .enumerate()
        .skip(by)
        .take(bh as usize)
        .for_each(|(y, row)| {
            let mrow = &mask[(y - by) * bw..(y - by + 1) * bw];
            for (px, &m) in row[bx * 4..(bx + bw) * 4]
                .as_chunks_mut::<4>()
                .0
                .iter_mut()
                .zip(mrow)
            {
                px[3] = ((px[3] as u32 * m as u32 + 127) / 255) as u8;
            }
        });
    Ok(out)
}
