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
            .context("cannot read image")?;
        match reader.format() {
            Some(image::ImageFormat::Png | image::ImageFormat::Jpeg | image::ImageFormat::WebP) => {
            }
            Some(other) => bail!("unsupported image format {other:?} (PNG, JPEG or WebP expected)"),
            None => bail!("unrecognised image format (PNG, JPEG or WebP expected)"),
        }
        let mut decoder = reader.into_decoder().context("cannot decode image")?;
        // A broken EXIF block must not prevent opening the photo.
        let orientation = decoder
            .orientation()
            .unwrap_or(image::metadata::Orientation::NoTransforms);
        let mut img = DynamicImage::from_decoder(decoder).context("cannot decode image")?;
        img.apply_orientation(orientation);
        let rgba = img.into_rgba8();
        let (w, h) = rgba.dimensions();
        if w == 0 || h == 0 {
            bail!("image is empty");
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

    /// This image centred on a transparent `width` x `height` canvas (overflow is clipped).
    pub fn centered_on(&self, width: u32, height: u32) -> Raster {
        if self.width == width && self.height == height {
            return self.clone();
        }
        let dx = (width as i64 - self.width as i64).div_euclid(2);
        let dy = (height as i64 - self.height as i64).div_euclid(2);
        let mut out = Raster::transparent(width, height);
        // Overlap in canvas coordinates.
        let x0 = dx.max(0);
        let x1 = (dx + self.width as i64).min(width as i64);
        let y0 = dy.max(0);
        let y1 = (dy + self.height as i64).min(height as i64);
        if x0 >= x1 || y0 >= y1 {
            return out;
        }
        let orb = width as usize * 4;
        let srb = self.row_bytes();
        let span = (x1 - x0) as usize * 4;
        out.data
            .par_chunks_mut(orb)
            .enumerate()
            .for_each(|(y, row)| {
                let y = y as i64;
                if y < y0 || y >= y1 {
                    return;
                }
                let sy = (y - dy) as usize;
                let sx = (x0 - dx) as usize;
                let s = sy * srb + sx * 4;
                let d = x0 as usize * 4;
                row[d..d + span].copy_from_slice(&self.data[s..s + span]);
            });
        out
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
        bail!("cannot resize to or from an empty image");
    }
    let src_view = fr::images::ImageRef::new(sw, sh, src, pixel_type)
        .map_err(|e| anyhow!("resize source: {e}"))?;
    let mut dst = fr::images::Image::new(dw, dh, pixel_type);
    // Bilinear with adaptive support: properly antialiased for big reductions and much cheaper
    // than Lanczos, which matters on phones.
    let options = fr::ResizeOptions::new()
        .resize_alg(fr::ResizeAlg::Convolution(fr::FilterType::Bilinear))
        .use_alpha(use_alpha);
    fr::Resizer::new()
        .resize(&src_view, &mut dst, &options)
        .map_err(|e| anyhow!("resize failed: {e}"))?;
    Ok(dst.into_vec())
}
