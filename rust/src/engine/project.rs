//! Project files: a versioned binary container with a SHA-256 checksum.
//!
//! ```text
//! "ESTFOTO\x1a"  magic (8 bytes)
//! u32            format version (little endian, currently 1)
//! u64            body length
//! body           see `write_body`
//! [u8; 32]       SHA-256 of the body
//! ```
//! Image layer pixels are stored as PNG, text layers as their `TextSpec` (re-rendered on load).
//! Every length and size is validated against the remaining input and fixed limits before
//! anything is allocated, so corrupt or hostile files fail cleanly.

use std::io::Cursor;
use std::sync::Arc;

use anyhow::{anyhow, bail, Context, Result};
use image::codecs::png::PngDecoder;
use image::{DynamicImage, ImageDecoder, Limits};
use sha2::{Digest, Sha256};

use super::adjust;
use super::document::{encode, Layer, State};
use super::raster::Raster;
use super::text;
use crate::api::editor::{
    Adjustments, BlendMode, CurvePoint, ExportFormat, HslShift, LayerKind, Levels, TextAlignment,
    TextSpec,
};

const MAGIC: &[u8; 8] = b"ESTFOTO\x1a";
/// 1: stage 2 (no levels/HSL). 2: adds levels and HSL after the curve.
pub const VERSION: u32 = 2;

pub const MAX_DIM: u32 = 32_768;
/// Per raster (canvas or layer): 128 MP.
pub const MAX_PIXELS: u64 = 128 << 20;
/// Sum of all decoded layer pixel bytes.
pub const MAX_TOTAL_BYTES: u64 = 1536 << 20;
pub const MAX_LAYERS: u32 = 1000;
const MAX_NAME: usize = 1 << 20;
const MAX_TEXT: usize = 1 << 20;
const MAX_CURVE: u32 = 256;

// ---- writing -----------------------------------------------------------------------------------

struct W(Vec<u8>);

impl W {
    fn u8(&mut self, v: u8) {
        self.0.push(v);
    }
    fn u32(&mut self, v: u32) {
        self.0.extend_from_slice(&v.to_le_bytes());
    }
    fn i32(&mut self, v: i32) {
        self.0.extend_from_slice(&v.to_le_bytes());
    }
    fn f32(&mut self, v: f32) {
        self.0.extend_from_slice(&v.to_le_bytes());
    }
    fn bytes(&mut self, b: &[u8]) {
        self.u32(b.len() as u32);
        self.0.extend_from_slice(b);
    }
}

fn blend_code(b: BlendMode) -> u8 {
    match b {
        BlendMode::Normal => 0,
        BlendMode::Multiply => 1,
        BlendMode::Screen => 2,
        BlendMode::Overlay => 3,
        BlendMode::Darken => 4,
        BlendMode::Lighten => 5,
    }
}

fn align_code(a: TextAlignment) -> u8 {
    match a {
        TextAlignment::Left => 0,
        TextAlignment::Center => 1,
        TextAlignment::Right => 2,
    }
}

pub fn save(state: &State) -> Result<Vec<u8>> {
    let mut b = W(Vec::new());
    b.u32(state.width);
    b.u32(state.height);
    b.u32(state.layers.len() as u32);
    for l in &state.layers {
        b.bytes(l.name.as_bytes());
        b.u8(l.visible as u8);
        b.f32(l.opacity);
        b.u8(blend_code(l.blend));
        b.f32(l.adjustments.brightness);
        b.f32(l.adjustments.contrast);
        b.f32(l.adjustments.saturation);
        b.u32(l.adjustments.curve.len() as u32);
        for p in &l.adjustments.curve {
            b.f32(p.x);
            b.f32(p.y);
        }
        let lv = l.adjustments.levels;
        b.f32(lv.black);
        b.f32(lv.white);
        b.f32(lv.gamma);
        b.u32(l.adjustments.hsl.len() as u32);
        for h in &l.adjustments.hsl {
            b.f32(h.hue);
            b.f32(h.saturation);
            b.f32(h.lightness);
        }
        b.i32(l.x);
        b.i32(l.y);
        b.f32(l.scale);
        match (&l.kind, &l.text) {
            (LayerKind::Text, Some(t)) => {
                b.u8(1);
                b.bytes(t.content.as_bytes());
                b.f32(t.size);
                b.u32(t.color);
                b.u8(t.bold as u8);
                b.u8(align_code(t.align));
            }
            _ => {
                b.u8(0);
                b.u32(l.pixels.width);
                b.u32(l.pixels.height);
                let png = encode(&l.pixels, ExportFormat::Png, 100)?;
                b.bytes(&png);
            }
        }
    }
    let body = b.0;
    let mut out = Vec::with_capacity(body.len() + 52);
    out.extend_from_slice(MAGIC);
    out.extend_from_slice(&VERSION.to_le_bytes());
    out.extend_from_slice(&(body.len() as u64).to_le_bytes());
    out.extend_from_slice(&body);
    out.extend_from_slice(&Sha256::digest(&body));
    Ok(out)
}

// ---- reading -----------------------------------------------------------------------------------

struct R<'a> {
    b: &'a [u8],
    pos: usize,
}

impl<'a> R<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8]> {
        if n > self.b.len() - self.pos {
            bail!("el archivo del proyecto está incompleto");
        }
        let s = &self.b[self.pos..self.pos + n];
        self.pos += n;
        Ok(s)
    }
    fn u8(&mut self) -> Result<u8> {
        Ok(self.take(1)?[0])
    }
    fn u32(&mut self) -> Result<u32> {
        Ok(u32::from_le_bytes(self.take(4)?.try_into()?))
    }
    fn i32(&mut self) -> Result<i32> {
        Ok(i32::from_le_bytes(self.take(4)?.try_into()?))
    }
    fn f32(&mut self) -> Result<f32> {
        let v = f32::from_le_bytes(self.take(4)?.try_into()?);
        if !v.is_finite() {
            bail!("el archivo del proyecto contiene un número no válido");
        }
        Ok(v)
    }
    fn bool(&mut self) -> Result<bool> {
        match self.u8()? {
            0 => Ok(false),
            1 => Ok(true),
            _ => bail!("el archivo del proyecto está dañado (indicador)"),
        }
    }
    fn bytes(&mut self, max: usize) -> Result<&'a [u8]> {
        let n = self.u32()? as usize;
        if n > max {
            bail!("el archivo del proyecto está dañado (campo demasiado largo)");
        }
        self.take(n)
    }
    fn string(&mut self, max: usize) -> Result<String> {
        Ok(std::str::from_utf8(self.bytes(max)?)
            .context("el archivo del proyecto está dañado (texto)")?
            .to_owned())
    }
}

fn check_dims(w: u32, h: u32) -> Result<()> {
    if w == 0 || h == 0 || w > MAX_DIM || h > MAX_DIM || w as u64 * h as u64 > MAX_PIXELS {
        bail!("el archivo del proyecto está dañado o es demasiado grande ({w}x{h})");
    }
    Ok(())
}

fn decode_png(png: &[u8], w: u32, h: u32) -> Result<Raster> {
    let mut decoder =
        PngDecoder::new(Cursor::new(png)).context("una imagen de capa del proyecto está dañada")?;
    let mut limits = Limits::default();
    limits.max_image_width = Some(w);
    limits.max_image_height = Some(h);
    limits.max_alloc = Some(w as u64 * h as u64 * 8 + (1 << 20));
    decoder
        .set_limits(limits)
        .context("una imagen de capa del proyecto es demasiado grande")?;
    if decoder.dimensions() != (w, h) {
        bail!("una imagen de capa del proyecto tiene un tamaño incorrecto");
    }
    let img = DynamicImage::from_decoder(decoder)
        .context("una imagen de capa del proyecto está dañada")?;
    Raster::from_rgba(w, h, img.into_rgba8().into_raw())
}

/// Parses a project; returns the state with fresh layer ids 1..=n and the next free id.
pub fn load(bytes: &[u8]) -> Result<(State, u32)> {
    if bytes.len() < 20 + 32 || &bytes[..8] != MAGIC {
        bail!("no es un archivo de proyecto");
    }
    let version = u32::from_le_bytes(bytes[8..12].try_into()?);
    if version == 0 || version > VERSION {
        bail!("versión de proyecto {version} no compatible (esta aplicación lee hasta la {VERSION}); actualiza la aplicación");
    }
    let body_len = u64::from_le_bytes(bytes[12..20].try_into()?);
    if body_len != (bytes.len() - 20 - 32) as u64 {
        bail!("el archivo del proyecto está incompleto o dañado");
    }
    let body = &bytes[20..bytes.len() - 32];
    if Sha256::digest(body).as_slice() != &bytes[bytes.len() - 32..] {
        bail!("el archivo del proyecto está dañado (suma de comprobación)");
    }

    let mut r = R { b: body, pos: 0 };
    let width = r.u32()?;
    let height = r.u32()?;
    check_dims(width, height)?;
    let count = r.u32()?;
    if count == 0 || count > MAX_LAYERS {
        bail!("el archivo del proyecto tiene un número de capas no válido");
    }
    let mut total_bytes = 0u64;
    let mut layers = Vec::with_capacity(count as usize);
    for i in 0..count {
        let name = r.string(MAX_NAME)?;
        let visible = r.bool()?;
        let opacity = r.f32()?.clamp(0.0, 1.0);
        let blend = match r.u8()? {
            0 => BlendMode::Normal,
            1 => BlendMode::Multiply,
            2 => BlendMode::Screen,
            3 => BlendMode::Overlay,
            4 => BlendMode::Darken,
            5 => BlendMode::Lighten,
            _ => bail!("el archivo del proyecto está dañado (modo de fusión)"),
        };
        let brightness = r.f32()?;
        let contrast = r.f32()?;
        let saturation = r.f32()?;
        let n = r.u32()?;
        if n > MAX_CURVE {
            bail!("el archivo del proyecto está dañado (curva)");
        }
        let mut curve = Vec::with_capacity(n as usize);
        for _ in 0..n {
            curve.push(CurvePoint {
                x: r.f32()?,
                y: r.f32()?,
            });
        }
        let (levels, hsl) = if version >= 2 {
            let levels = Levels {
                black: r.f32()?,
                white: r.f32()?,
                gamma: r.f32()?,
            };
            let n = r.u32()?;
            if n != 0 && n as usize != adjust::HSL_BANDS {
                bail!("el archivo del proyecto está dañado (HSL)");
            }
            let mut hsl = Vec::with_capacity(n as usize);
            for _ in 0..n {
                hsl.push(HslShift {
                    hue: r.f32()?,
                    saturation: r.f32()?,
                    lightness: r.f32()?,
                });
            }
            (levels, hsl)
        } else {
            (adjust::neutral_levels(), Vec::new())
        };
        let adjustments = adjust::sanitize(&Adjustments {
            brightness,
            contrast,
            saturation,
            curve,
            levels,
            hsl,
        });
        let x = r.i32()?;
        let y = r.i32()?;
        let scale = r.f32()?;
        if !(0.05..=20.0).contains(&scale) {
            bail!("el archivo del proyecto está dañado (escala)");
        }
        let (kind, text, pixels) = match r.u8()? {
            1 => {
                let content = r.string(MAX_TEXT)?;
                let size = r.f32()?;
                let color = r.u32()?;
                let bold = r.bool()?;
                let align = match r.u8()? {
                    0 => TextAlignment::Left,
                    1 => TextAlignment::Center,
                    2 => TextAlignment::Right,
                    _ => bail!("el archivo del proyecto está dañado (alineación)"),
                };
                let spec = text::sanitize(&TextSpec {
                    content,
                    size,
                    color,
                    bold,
                    align,
                })?;
                let px = text::render(&spec)?;
                (LayerKind::Text, Some(spec), px)
            }
            0 => {
                let w = r.u32()?;
                let h = r.u32()?;
                check_dims(w, h)?;
                total_bytes += w as u64 * h as u64 * 4;
                if total_bytes > MAX_TOTAL_BYTES {
                    bail!("el proyecto es demasiado grande para abrirlo");
                }
                let png = r.bytes(usize::MAX)?;
                (LayerKind::Image, None, decode_png(png, w, h)?)
            }
            _ => bail!("el archivo del proyecto está dañado (tipo de capa)"),
        };
        layers.push(Layer {
            id: i + 1,
            name,
            visible,
            opacity,
            blend,
            adjustments,
            kind,
            x,
            y,
            scale,
            text,
            pixels: Arc::new(pixels),
        });
    }
    if r.pos != body.len() {
        bail!("el archivo del proyecto tiene datos sobrantes");
    }
    let active = layers
        .last()
        .map(|l| l.id)
        .ok_or_else(|| anyhow!("el proyecto no tiene capas"))?;
    Ok((
        State {
            width,
            height,
            layers,
            active,
        },
        count + 1,
    ))
}
