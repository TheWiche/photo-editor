//! Text layer rendering with the bundled Noto Sans (SIL Open Font License 1.1, see
//! `assets/fonts/OFL.txt`). Covers Latin incl. Spanish (ñ, á, ¿, ¡...), Greek and Cyrillic.

use std::sync::OnceLock;

use ab_glyph::{point, Font, FontRef, PxScale, ScaleFont};
use anyhow::{anyhow, bail, Result};

use super::raster::Raster;
use crate::api::editor::{TextAlignment, TextSpec};

static REGULAR_TTF: &[u8] = include_bytes!("../../assets/fonts/NotoSans-Regular.ttf");
static BOLD_TTF: &[u8] = include_bytes!("../../assets/fonts/NotoSans-Bold.ttf");
/// Must travel with the fonts (OFL condition); exposed for an about/licences screen.
#[allow(dead_code)]
pub static FONT_LICENSE: &str = include_str!("../../assets/fonts/OFL.txt");

pub const MIN_SIZE: f32 = 1.0;
pub const MAX_SIZE: f32 = 2000.0;
const MAX_CHARS: usize = 20_000;
const MAX_PIXELS: u64 = 64_000_000;

fn font(bold: bool) -> Result<&'static FontRef<'static>> {
    static FONTS: OnceLock<Option<(FontRef<'static>, FontRef<'static>)>> = OnceLock::new();
    let fonts = FONTS
        .get_or_init(|| {
            Some((
                FontRef::try_from_slice(REGULAR_TTF).ok()?,
                FontRef::try_from_slice(BOLD_TTF).ok()?,
            ))
        })
        .as_ref()
        .ok_or_else(|| anyhow!("la fuente incluida no es válida"))?;
    Ok(if bold { &fonts.1 } else { &fonts.0 })
}

/// Clamps the size, validates the content length.
pub fn sanitize(spec: &TextSpec) -> Result<TextSpec> {
    if spec.content.chars().count() > MAX_CHARS {
        bail!("el texto es demasiado largo (máximo {MAX_CHARS} caracteres)");
    }
    let size = if spec.size.is_finite() {
        spec.size.clamp(MIN_SIZE, MAX_SIZE)
    } else {
        48.0
    };
    Ok(TextSpec {
        content: spec.content.replace("\r\n", "\n"),
        size,
        ..spec.clone()
    })
}

/// Renders the text tightly (plus a small margin for glyph overhangs) into straight RGBA.
pub fn render(spec: &TextSpec) -> Result<Raster> {
    let spec = sanitize(spec)?;
    let font = font(spec.bold)?;
    let upem = font.units_per_em().unwrap_or(1000.0);
    let scale = PxScale::from(spec.size * font.height_unscaled() / upem);
    let sf = font.as_scaled(scale);
    let line_h = sf.ascent() - sf.descent() + sf.line_gap();

    // Layout: per line, glyph ids with x offsets, and the line width.
    let lines: Vec<(Vec<(ab_glyph::GlyphId, f32)>, f32)> = spec
        .content
        .split('\n')
        .map(|line| {
            let mut caret = 0.0f32;
            let mut prev = None;
            let mut glyphs = Vec::new();
            for c in line.chars().filter(|c| !c.is_control()) {
                let id = sf.glyph_id(c);
                if let Some(p) = prev {
                    caret += sf.kern(p, id);
                }
                glyphs.push((id, caret));
                caret += sf.h_advance(id);
                prev = Some(id);
            }
            (glyphs, caret)
        })
        .collect();

    let pad = (spec.size * 0.15).ceil() + 1.0;
    let max_w = lines.iter().map(|l| l.1).fold(0.0f32, f32::max);
    let width = (max_w + 2.0 * pad).ceil().max(1.0) as u64;
    let height = (line_h * lines.len() as f32 + 2.0 * pad).ceil().max(1.0) as u64;
    if width * height > MAX_PIXELS {
        bail!("el texto es demasiado grande para dibujarlo");
    }
    let (width, height) = (width as u32, height as u32);
    let mut coverage = vec![0f32; width as usize * height as usize];

    for (i, (glyphs, line_w)) in lines.iter().enumerate() {
        let offset = match spec.align {
            TextAlignment::Left => 0.0,
            TextAlignment::Center => (max_w - line_w) / 2.0,
            TextAlignment::Right => max_w - line_w,
        };
        let baseline = pad + i as f32 * line_h + sf.ascent();
        for &(id, x) in glyphs {
            let glyph = id.with_scale_and_position(scale, point(pad + offset + x, baseline));
            let Some(outlined) = font.outline_glyph(glyph) else {
                continue;
            };
            let b = outlined.px_bounds();
            outlined.draw(|gx, gy, c| {
                let px = b.min.x as i64 + gx as i64;
                let py = b.min.y as i64 + gy as i64;
                if px >= 0 && py >= 0 && (px as u32) < width && (py as u32) < height {
                    let cell = &mut coverage[py as usize * width as usize + px as usize];
                    *cell = cell.max(c);
                }
            });
        }
    }

    let [a, r, g, bl] = spec.color.to_be_bytes();
    let alpha = a as f32 / 255.0;
    let mut data = vec![0u8; coverage.len() * 4];
    for (p, &c) in data.as_chunks_mut::<4>().0.iter_mut().zip(&coverage) {
        let v = (c.clamp(0.0, 1.0) * alpha * 255.0 + 0.5) as u8;
        if v > 0 {
            *p = [r, g, bl, v];
        }
    }
    Raster::from_rgba(width, height, data)
}

/// True when every character of `s` has a glyph in the bundled font.
#[allow(dead_code)]
pub fn covers(s: &str, bold: bool) -> bool {
    font(bold).is_ok_and(|f| {
        s.chars()
            .filter(|c| !c.is_whitespace())
            .all(|c| f.glyph_id(c).0 != 0)
    })
}
