//! Straight (non premultiplied) RGBA8 pixel buffers and the geometric operations on them.

use std::io::Cursor;

use anyhow::{anyhow, bail, Context, Result};
use fast_image_resize as fr;
use image::{DynamicImage, ImageDecoder, ImageReader};
use rayon::prelude::*;

/// Straight RGBA8, row major, no padding.
#[derive(Clone, PartialEq, Eq)]
pub struct Raster {
    pub width: u32,
    pub height: u32,
    pub data: Vec<u8>,
}

impl std::fmt::Debug for Raster {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Raster({}x{})", self.width, self.height)
    }
}

impl Raster {
    /// Fully transparent raster.
    pub fn transparent(width: u32, height: u32) -> Raster {
        Raster {
            width,
            height,
            data: vec![0; width as usize * height as usize * 4],
        }
    }

    pub fn from_rgba(width: u32, height: u32, data: Vec<u8>) -> Result<Raster> {
        if data.len() != width as usize * height as usize * 4 {
            bail!(
                "pixel buffer has {} bytes, expected {}x{}x4",
                data.len(),
                width,
                height
            );
        }
        Ok(Raster {
            width,
            height,
            data,
        })
    }

    pub fn byte_len(&self) -> usize {
        self.data.len()
    }

    fn row_bytes(&self) -> usize {
        self.width as usize * 4
    }

    /// Decodes PNG, JPEG or WebP and applies the EXIF orientation.
    pub fn decode(bytes: &[u8]) -> Result<Raster> {
        let reader = ImageReader::new(Cursor::new(bytes))
            .with_guessed_format()
            .context("no se pudo leer la imagen")?;
        match reader.format() {
            Some(image::ImageFormat::Png | image::ImageFormat::Jpeg | image::ImageFormat::WebP) => {
            }
            Some(other) => {
                bail!("formato de imagen {other:?} no compatible (se admite PNG, JPEG o WebP)")
            }
            None => bail!("formato de imagen no reconocido (se admite PNG, JPEG o WebP)"),
        }
        let mut decoder = reader
            .into_decoder()
            .context("no se pudo decodificar la imagen (archivo dañado o demasiado grande)")?;
        // A broken EXIF block must not prevent opening the photo.
        let orientation = decoder
            .orientation()
            .unwrap_or(image::metadata::Orientation::NoTransforms);
        let mut img = DynamicImage::from_decoder(decoder)
            .context("no se pudo decodificar la imagen (archivo dañado o demasiado grande)")?;
        img.apply_orientation(orientation);
        let rgba = img.into_rgba8();
        let (w, h) = rgba.dimensions();
        if w == 0 || h == 0 {
            bail!("la imagen está vacía");
        }
        Raster::from_rgba(w, h, rgba.into_raw())
    }

    /// Rotated copy by 90 degrees.
    pub fn rotate90(&self, clockwise: bool) -> Raster {
        let (w, h) = (self.width as usize, self.height as usize);
        // Output is h wide and w tall.
        let mut out = vec![0u8; self.data.len()];
        let src = &self.data;
        out.par_chunks_mut(h * 4).enumerate().for_each(|(oy, row)| {
            for ox in 0..h {
                // clockwise: out(ox, oy) = in(oy, h-1-ox); counter-clockwise: in(w-1-oy, ox)
                let (sx, sy) = if clockwise {
                    (oy, h - 1 - ox)
                } else {
                    (w - 1 - oy, ox)
                };
                let si = (sy * w + sx) * 4;
                row[ox * 4..ox * 4 + 4].copy_from_slice(&src[si..si + 4]);
            }
        });
        Raster {
            width: self.height,
            height: self.width,
            data: out,
        }
    }

    /// Mirrored copy (`horizontal` mirrors left/right, otherwise top/bottom).
    pub fn flip(&self, horizontal: bool) -> Raster {
        let rb = self.row_bytes();
        let h = self.height as usize;
        let mut out = vec![0u8; self.data.len()];
        out.par_chunks_mut(rb).enumerate().for_each(|(y, row)| {
            if horizontal {
                let src = &self.data[y * rb..(y + 1) * rb];
                for (dst, s) in row
                    .as_chunks_mut::<4>()
                    .0
                    .iter_mut()
                    .zip(src.as_chunks::<4>().0.iter().rev())
                {
                    dst.copy_from_slice(s);
                }
            } else {
                let sy = h - 1 - y;
                row.copy_from_slice(&self.data[sy * rb..(sy + 1) * rb]);
            }
        });
        Raster {
            width: self.width,
            height: self.height,
            data: out,
        }
    }

    /// Sub-rectangle copy; the rectangle must lie inside the raster.
    pub fn crop(&self, x: u32, y: u32, width: u32, height: u32) -> Raster {
        debug_assert!(x + width <= self.width && y + height <= self.height);
        let rb = self.row_bytes();
        let orb = width as usize * 4;
        let mut out = vec![0u8; orb * height as usize];
        out.par_chunks_mut(orb.max(1))
            .enumerate()
            .for_each(|(oy, row)| {
                let start = (y as usize + oy) * rb + x as usize * 4;
                row.copy_from_slice(&self.data[start..start + orb]);
            });
        Raster {
            width,
            height,
            data: out,
        }
    }

    /// Resampled copy (alpha aware, antialiased when shrinking).
    pub fn resized(&self, width: u32, height: u32) -> Result<Raster> {
        if width == self.width && height == self.height {
            return Ok(self.clone());
        }
        let data = resize_bytes(
            &self.data,
            self.width,
            self.height,
            width,
            height,
            fr::PixelType::U8x4,
            true,
        )?;
        Raster::from_rgba(width, height, data)
    }

    /// Resamples the source rectangle (`left`, `top`, `width`, `height`; fractional, in source
    /// pixels) to `dw` x `dh`. Used to place scaled layers without materialising the whole
    /// scaled image.
    pub fn resized_region(&self, region: (f64, f64, f64, f64), dw: u32, dh: u32) -> Result<Raster> {
        let data = resize_region_bytes(&self.data, self.width, self.height, region, dw, dh)?;
        Raster::from_rgba(dw, dh, data)
    }

    /// Bounding box `(x, y, w, h)` of the pixels with non-zero alpha, `None` if fully transparent.
    pub fn opaque_bounds(&self) -> Option<(u32, u32, u32, u32)> {
        let w = self.width as usize;
        let rows: Vec<Option<(usize, usize)>> = self
            .data
            .par_chunks(w * 4)
            .map(|row| {
                let first = row.as_chunks::<4>().0.iter().position(|p| p[3] != 0)?;
                let last = w
                    - 1
                    - row
                        .as_chunks::<4>()
                        .0
                        .iter()
                        .rev()
                        .position(|p| p[3] != 0)?;
                Some((first, last))
            })
            .collect();
        let y0 = rows.iter().position(Option::is_some)?;
        let y1 = rows.iter().rposition(Option::is_some)?;
        let (mut x0, mut x1) = (usize::MAX, 0);
        for (a, b) in rows[y0..=y1].iter().flatten() {
            x0 = x0.min(*a);
            x1 = x1.max(*b);
        }
        Some((
            x0 as u32,
            y0 as u32,
            (x1 - x0 + 1) as u32,
            (y1 - y0 + 1) as u32,
        ))
    }
}

fn resize_region_bytes(
    src: &[u8],
    sw: u32,
    sh: u32,
    region: (f64, f64, f64, f64),
    dw: u32,
    dh: u32,
) -> Result<Vec<u8>> {
    if dw == 0 || dh == 0 || sw == 0 || sh == 0 {
        bail!("no se puede redimensionar una imagen vacía");
    }
    let (l, t, w, h) = region;
    let l = l.clamp(0.0, sw as f64);
    let t = t.clamp(0.0, sh as f64);
    let w = w.clamp(1e-3, sw as f64 - l).max(1e-3);
    let h = h.clamp(1e-3, sh as f64 - t).max(1e-3);
    let src_view = fr::images::ImageRef::new(sw, sh, src, fr::PixelType::U8x4)
        .map_err(|e| anyhow!("error al redimensionar (origen): {e}"))?;
    let mut dst = fr::images::Image::new(dw, dh, fr::PixelType::U8x4);
    let options = fr::ResizeOptions::new()
        .resize_alg(fr::ResizeAlg::Convolution(fr::FilterType::Bilinear))
        .crop(l, t, w, h);
    fr::Resizer::new()
        .resize(&src_view, &mut dst, &options)
        .map_err(|e| anyhow!("error al redimensionar: {e}"))?;
    Ok(dst.into_vec())
}

/// Resizes a tightly packed pixel buffer of the given type.
pub fn resize_bytes(
    src: &[u8],
    sw: u32,
    sh: u32,
    dw: u32,
    dh: u32,
    pixel_type: fr::PixelType,
    use_alpha: bool,
) -> Result<Vec<u8>> {
    if dw == 0 || dh == 0 || sw == 0 || sh == 0 {
        bail!("no se puede redimensionar una imagen vacía");
    }
    let src_view = fr::images::ImageRef::new(sw, sh, src, pixel_type)
        .map_err(|e| anyhow!("error al redimensionar (origen): {e}"))?;
    let mut dst = fr::images::Image::new(dw, dh, pixel_type);
    // Bilinear with adaptive support: properly antialiased for big reductions and much cheaper
    // than Lanczos, which matters on phones.
    let options = fr::ResizeOptions::new()
        .resize_alg(fr::ResizeAlg::Convolution(fr::FilterType::Bilinear))
        .use_alpha(use_alpha);
    fr::Resizer::new()
        .resize(&src_view, &mut dst, &options)
        .map_err(|e| anyhow!("error al redimensionar: {e}"))?;
    Ok(dst.into_vec())
}
