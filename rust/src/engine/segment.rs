//! Smart selection with SAM 2.1 (see `model.rs`; runtime in `ai.rs`).
//!
//! The visible image is stretched to 1024 x 1024 (as the reference processor does) and
//! encoded once; every click then only runs the small prompt decoder on the cached image
//! embeddings. The best of the three proposed masks (by predicted IoU) is upsampled from
//! 256 x 256 to the canvas with a narrow soft edge.

use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};
use std::path::{Path, PathBuf};

use anyhow::{bail, Result};
use ort::session::Session;
use ort::value::Tensor;
use rayon::prelude::*;

use super::ai::{self, ort_err};
use super::model;
use crate::api::editor::SmartPoint;

/// Encoder input resolution.
const SIZE: usize = 1024;
const MEAN: [f32; 3] = [0.485, 0.456, 0.406];
const STD: [f32; 3] = [0.229, 0.224, 0.225];
/// Logit range turned into the soft selection edge.
const EDGE: f32 = 1.0;
/// GPU when available; `ai` falls back to the CPU.
const ACCELERATE: bool = true;

/// Encoder output for one image, reused while the visible image does not change.
pub struct Embedding {
    key: u64,
    tensors: Vec<(Vec<i64>, Vec<f32>)>,
}

/// The stretched composite as RGB bytes.
pub type Image = Vec<u8>;

fn key(rgb: &[u8]) -> u64 {
    let mut h = DefaultHasher::new();
    rgb.hash(&mut h);
    h.finish()
}

/// Path of the decoder next to the encoder file.
fn decoder_path(encoder: &Path) -> PathBuf {
    encoder.with_file_name(model::SEGMENT_DECODER)
}

/// `rgba` is the composite stretched to 1024 x 1024; transparent parts are shown on white.
pub fn to_rgb(rgba: &[u8]) -> Image {
    rgba.par_chunks(4)
        .flat_map_iter(|p| {
            let a = p[3] as u32;
            (0..3).map(move |c| ((p[c] as u32 * a + 255 * (255 - a) + 127) / 255) as u8)
        })
        .collect()
}

fn encode(rgb: &[u8], encoder: &Path) -> Result<Embedding> {
    let plane = SIZE * SIZE;
    let mut input = vec![0f32; 3 * plane];
    for (c, dst) in input.chunks_mut(plane).enumerate() {
        dst.par_iter_mut()
            .enumerate()
            .for_each(|(i, v)| *v = (rgb[i * 3 + c] as f32 / 255.0 - MEAN[c]) / STD[c]);
    }
    let tensors = ai::with_session(encoder, ACCELERATE, |session: &mut Session| {
        let pixels = Tensor::from_array((vec![1i64, 3, SIZE as i64, SIZE as i64], input.clone()))
            .map_err(ort_err)?;
        let outputs = session
            .run(ort::inputs!["pixel_values" => pixels])
            .map_err(ort_err)?;
        let mut tensors = Vec::new();
        for i in 0..3 {
            let (shape, data) = outputs[i].try_extract_tensor::<f32>().map_err(ort_err)?;
            tensors.push((shape.to_vec(), data.to_vec()));
        }
        Ok(tensors)
    })?;
    Ok(Embedding {
        key: key(rgb),
        tensors,
    })
}

/// Low resolution mask logits (256 x 256) for the clicks, in canvas coordinates.
fn decode(
    emb: &Embedding,
    points: &[SmartPoint],
    cw: u32,
    ch: u32,
    decoder: &Path,
) -> Result<(usize, Vec<f32>)> {
    let (sx, sy) = (SIZE as f32 / cw as f32, SIZE as f32 / ch as f32);
    let n = points.len() as i64;
    let coords: Vec<f32> = points.iter().flat_map(|p| [p.x * sx, p.y * sy]).collect();
    let labels: Vec<i64> = points.iter().map(|p| p.include as i64).collect();
    ai::with_session(decoder, ACCELERATE, |session: &mut Session| {
        let mut inputs: Vec<(String, ort::value::DynValue)> = vec![
            (
                "input_points".into(),
                Tensor::from_array((vec![1i64, 1, n, 2], coords.clone()))
                    .map_err(ort_err)?
                    .into_dyn(),
            ),
            (
                "input_labels".into(),
                Tensor::from_array((vec![1i64, 1, n], labels.clone()))
                    .map_err(ort_err)?
                    .into_dyn(),
            ),
            (
                "input_boxes".into(),
                Tensor::from_array((vec![1i64, 0, 4], Vec::<f32>::new()))
                    .map_err(ort_err)?
                    .into_dyn(),
            ),
        ];
        for (i, (shape, data)) in emb.tensors.iter().enumerate() {
            inputs.push((
                format!("image_embeddings.{i}"),
                Tensor::from_array((shape.clone(), data.clone()))
                    .map_err(ort_err)?
                    .into_dyn(),
            ));
        }
        let outputs = session.run(inputs).map_err(ort_err)?;
        let (_, iou) = outputs["iou_scores"]
            .try_extract_tensor::<f32>()
            .map_err(ort_err)?;
        let (shape, masks) = outputs["pred_masks"]
            .try_extract_tensor::<f32>()
            .map_err(ort_err)?;
        let (mh, mw) = (
            shape[shape.len() - 2] as usize,
            shape[shape.len() - 1] as usize,
        );
        if iou.is_empty() || masks.len() != iou.len() * mh * mw || mh != mw {
            bail!("el modelo de selección devolvió un resultado inesperado");
        }
        let best = (0..iou.len())
            .max_by(|&a, &b| iou[a].total_cmp(&iou[b]))
            .unwrap_or(0);
        Ok((mw, masks[best * mh * mw..(best + 1) * mh * mw].to_vec()))
    })
}

/// Canvas coverage (0..255) of the object marked by `points`. `rgb` is `to_rgb` of the
/// stretched composite; `cache` keeps its embedding between clicks.
pub fn select(
    rgb: &[u8],
    cache: &mut Option<Embedding>,
    points: &[SmartPoint],
    cw: u32,
    ch: u32,
    encoder: &Path,
) -> Result<Vec<u8>> {
    if points.is_empty() {
        bail!("toca el objeto que quieres seleccionar");
    }
    if points.iter().any(|p| !(p.x.is_finite() && p.y.is_finite())) {
        bail!("punto de selección no válido");
    }
    if !points.iter().any(|p| p.include) {
        bail!("marca al menos un punto sobre el objeto");
    }
    if points
        .iter()
        .any(|p| p.x < 0.0 || p.y < 0.0 || p.x >= cw as f32 || p.y >= ch as f32)
    {
        bail!("el punto está fuera de la imagen");
    }
    if !encoder.is_file() || !decoder_path(encoder).is_file() {
        bail!("no se encuentra el modelo de selección inteligente; descárgalo de nuevo");
    }
    let k = key(rgb);
    if cache.as_ref().is_none_or(|e| e.key != k) {
        *cache = None;
        *cache = Some(encode(rgb, encoder)?);
    }
    let emb = cache.as_ref().expect("encoded above");
    let (m, logits) = decode(emb, points, cw, ch, &decoder_path(encoder))?;
    let mask = upsample(&logits, m, cw as usize, ch as usize);
    if !mask.par_iter().any(|&v| v > 127) {
        bail!("no se ha encontrado ningún objeto en ese punto");
    }
    Ok(mask)
}

/// Bilinear upsampling of `m` x `m` logits to `w` x `h` coverage (soft edge of `EDGE` logits).
fn upsample(logits: &[f32], m: usize, w: usize, h: usize) -> Vec<u8> {
    let (fx, fy) = (m as f32 / w as f32, m as f32 / h as f32);
    let mut out = vec![0u8; w * h];
    out.par_chunks_mut(w).enumerate().for_each(|(y, row)| {
        let sy = ((y as f32 + 0.5) * fy - 0.5).clamp(0.0, (m - 1) as f32);
        let y0 = sy.floor() as usize;
        let y1 = (y0 + 1).min(m - 1);
        let ty = sy - y0 as f32;
        for (x, o) in row.iter_mut().enumerate() {
            let sx = ((x as f32 + 0.5) * fx - 0.5).clamp(0.0, (m - 1) as f32);
            let x0 = sx.floor() as usize;
            let x1 = (x0 + 1).min(m - 1);
            let tx = sx - x0 as f32;
            let top = logits[y0 * m + x0] * (1.0 - tx) + logits[y0 * m + x1] * tx;
            let bottom = logits[y1 * m + x0] * (1.0 - tx) + logits[y1 * m + x1] * tx;
            let v = top * (1.0 - ty) + bottom * ty;
            *o = ((v / EDGE + 0.5).clamp(0.0, 1.0) * 255.0 + 0.5) as u8;
        }
    });
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn upsampled_mask_follows_the_sign_of_the_logits() {
        // Left half positive, right half negative.
        let m = 4;
        let logits: Vec<f32> = (0..16)
            .map(|i| if i % 4 < 2 { 8.0 } else { -8.0 })
            .collect();
        let out = upsample(&logits, m, 40, 20);
        assert_eq!(out[5 * 40 + 2], 255);
        assert_eq!(out[5 * 40 + 37], 0);
        // A narrow soft edge around the middle.
        let soft = out[5 * 40..6 * 40]
            .iter()
            .filter(|&&v| v > 0 && v < 255)
            .count();
        assert!(soft <= 4, "{soft}");
    }

    #[test]
    fn transparent_pixels_are_shown_on_white() {
        assert_eq!(
            to_rgb(&[10, 20, 30, 255, 0, 0, 0, 0]),
            vec![10, 20, 30, 255, 255, 255]
        );
    }
}
