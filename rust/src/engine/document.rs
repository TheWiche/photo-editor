//! Document model: layers, undo history and the cached preview pipeline.
//!
//! Pixel data is immutable and shared through `Arc<Raster>`: a history entry is a clone of the
//! small `State` (names, settings, Arc pointers), so parameter edits cost no pixel copies and
//! only operations that really produce new pixels (rotate, crop, background removal...) allocate.

use std::collections::{HashMap, HashSet, VecDeque};
use std::io::Cursor;
use std::sync::{Arc, Mutex, Weak};

use anyhow::{anyhow, bail, Context, Result};
use image::codecs::jpeg::JpegEncoder;
use image::codecs::png::{CompressionType, FilterType, PngEncoder};
use image::codecs::webp::WebPEncoder;
use image::{ExtendedColorType, ImageEncoder};
use rayon::prelude::*;

use super::adjust::{self, Compiled};
use super::blend::{self, Pass};
use super::raster::Raster;
use crate::api::editor::{Adjustments, BlendMode, DocInfo, ExportFormat, LayerInfo, PreviewImage};

/// Maximum number of undo steps kept.
pub const MAX_UNDO_STEPS: usize = 50;

/// Pixel memory that history may keep alive beyond what the current state uses.
#[cfg(target_os = "android")]
pub const HISTORY_BYTE_BUDGET: usize = 384 << 20;
#[cfg(not(target_os = "android"))]
pub const HISTORY_BYTE_BUDGET: usize = 1536 << 20;

#[derive(Clone)]
pub struct Layer {
    pub id: u32,
    pub name: String,
    pub visible: bool,
    pub opacity: f32,
    pub blend: BlendMode,
    pub adjustments: Adjustments,
    /// Canvas sized pixels.
    pub pixels: Arc<Raster>,
}

impl Layer {
    fn same(&self, o: &Layer) -> bool {
        self.id == o.id
            && self.name == o.name
            && self.visible == o.visible
            && self.opacity == o.opacity
            && self.blend == o.blend
            && self.adjustments == o.adjustments
            && Arc::ptr_eq(&self.pixels, &o.pixels)
    }

    fn info(&self) -> LayerInfo {
        LayerInfo {
            kind: crate::api::editor::LayerKind::Image,
            x: 0,
            y: 0,
            width: 0,
            height: 0,
            scale: 1.0,
            text: None,
            id: self.id,
            name: self.name.clone(),
            visible: self.visible,
            opacity: self.opacity,
            blend: self.blend,
            adjustments: self.adjustments.clone(),
        }
    }
}

/// Everything undo restores.
#[derive(Clone)]
pub struct State {
    pub width: u32,
    pub height: u32,
    /// Index 0 is the bottom layer.
    pub layers: Vec<Layer>,
    pub active: u32,
}

impl State {
    fn same(&self, o: &State) -> bool {
        self.width == o.width
            && self.height == o.height
            && self.active == o.active
            && self.layers.len() == o.layers.len()
            && self.layers.iter().zip(&o.layers).all(|(a, b)| a.same(b))
    }

    fn index_of(&self, id: u32) -> Result<usize> {
        self.layers
            .iter()
            .position(|l| l.id == id)
            .ok_or_else(|| anyhow!("no layer with id {id}"))
    }

    fn layer_mut(&mut self, id: u32) -> Result<&mut Layer> {
        let i = self.index_of(id)?;
        Ok(&mut self.layers[i])
    }

    /// Applies a pixel transform to every layer in parallel.
    fn map_pixels(&mut self, f: impl Fn(&Raster) -> Raster + Sync) {
        let new: Vec<Arc<Raster>> = self
            .layers
            .par_iter()
            .map(|l| Arc::new(f(&l.pixels)))
            .collect();
        for (layer, px) in self.layers.iter_mut().zip(new) {
            layer.pixels = px;
        }
        if let Some(first) = self.layers.first() {
            self.width = first.pixels.width;
            self.height = first.pixels.height;
        }
    }
}

/// Downscaled copies of layer pixels, keyed by source allocation and size. Holding a `Weak`
/// to the source keeps its address from being reused while the entry exists.
#[derive(Default)]
struct PreviewCache {
    entries: HashMap<(usize, u32, u32), CacheEntry>,
    tick: u64,
}

struct CacheEntry {
    source: Weak<Raster>,
    scaled: Arc<Raster>,
    last_used: u64,
}

impl PreviewCache {
    fn lookup(&mut self, src: &Arc<Raster>, w: u32, h: u32) -> Option<Arc<Raster>> {
        self.tick += 1;
        let tick = self.tick;
        let e = self.entries.get_mut(&(Arc::as_ptr(src) as usize, w, h))?;
        if e.source.strong_count() == 0 {
            return None;
        }
        e.last_used = tick;
        Some(e.scaled.clone())
    }

    fn insert(&mut self, src: &Arc<Raster>, scaled: Arc<Raster>) {
        self.tick += 1;
        let key = (Arc::as_ptr(src) as usize, scaled.width, scaled.height);
        self.entries.insert(
            key,
            CacheEntry {
                source: Arc::downgrade(src),
                scaled,
                last_used: self.tick,
            },
        );
    }

    /// Drops entries whose source is not part of the current document, then the least
    /// recently used ones beyond a couple of sizes per layer (e.g. main view + thumbnails).
    fn prune(&mut self, live: &HashSet<usize>) {
        self.entries
            .retain(|k, e| live.contains(&k.0) && e.source.strong_count() > 0);
        let cap = live.len() * 2 + 2;
        if self.entries.len() > cap {
            let mut ticks: Vec<u64> = self.entries.values().map(|e| e.last_used).collect();
            ticks.sort_unstable_by(|a, b| b.cmp(a));
            let threshold = ticks[cap - 1];
            self.entries.retain(|_, e| e.last_used >= threshold);
        }
    }
}

pub struct Document {
    state: State,
    next_id: u32,
    undo: VecDeque<State>,
    redo: Vec<State>,
    /// State from before an uncommitted (`commit = false`) change.
    pending: Option<State>,
    cache: Mutex<PreviewCache>,
}

fn new_layer(id: u32, name: String, pixels: Arc<Raster>) -> Layer {
    Layer {
        id,
        name,
        visible: true,
        opacity: 1.0,
        blend: BlendMode::Normal,
        adjustments: adjust::neutral(),
        pixels,
    }
}

impl Document {
    pub fn open(bytes: &[u8], name: String) -> Result<Document> {
        let raster = Raster::decode(bytes)?;
        Ok(Document::from_raster(raster, name))
    }

    pub fn from_raster(raster: Raster, name: String) -> Document {
        let state = State {
            width: raster.width,
            height: raster.height,
            layers: vec![new_layer(1, name, Arc::new(raster))],
            active: 1,
        };
        Document {
            state,
            next_id: 2,
            undo: VecDeque::new(),
            redo: Vec::new(),
            pending: None,
            cache: Mutex::new(PreviewCache::default()),
        }
    }

    #[cfg(test)]
    pub fn state(&self) -> &State {
        &self.state
    }

    #[cfg(test)]
    pub fn undo_len(&self) -> usize {
        self.undo.len() + usize::from(self.pending.is_some())
    }

    pub fn info(&self) -> DocInfo {
        DocInfo {
            selection: None,
            revision: 0,
            width: self.state.width,
            height: self.state.height,
            layers: self.state.layers.iter().map(Layer::info).collect(),
            active_layer: self.state.active,
            can_undo: !self.undo.is_empty() || self.pending.is_some(),
            can_redo: !self.redo.is_empty(),
        }
    }

    // ---- history -------------------------------------------------------------------------

    fn alloc_id(&mut self) -> u32 {
        let id = self.next_id;
        self.next_id += 1;
        id
    }

    /// Turns an unfinished drag into a regular undo step.
    fn flush_pending(&mut self) {
        if let Some(before) = self.pending.take() {
            if !before.same(&self.state) {
                self.push_undo(before);
            }
        }
    }

    fn push_undo(&mut self, before: State) {
        self.undo.push_back(before);
        self.redo.clear();
        while self.undo.len() > MAX_UNDO_STEPS {
            self.undo.pop_front();
        }
        // Bound the pixel memory retained only by history (pixels are shared, so count each
        // allocation once and ignore those the current state uses anyway).
        loop {
            let current: HashSet<usize> = self
                .state
                .layers
                .iter()
                .map(|l| Arc::as_ptr(&l.pixels) as usize)
                .collect();
            let mut seen = HashSet::new();
            let mut bytes = 0usize;
            for s in &self.undo {
                for l in &s.layers {
                    let p = Arc::as_ptr(&l.pixels) as usize;
                    if !current.contains(&p) && seen.insert(p) {
                        bytes += l.pixels.byte_len();
                    }
                }
            }
            if bytes <= HISTORY_BYTE_BUDGET || self.undo.len() <= 1 {
                break;
            }
            self.undo.pop_front();
        }
    }

    /// Discrete edit: runs `f` on a copy of the state and records one undo step on success.
    /// On error nothing changes.
    fn edit(&mut self, f: impl FnOnce(&mut State) -> Result<()>) -> Result<()> {
        self.flush_pending();
        let mut next = self.state.clone();
        f(&mut next)?;
        if next.same(&self.state) {
            return Ok(());
        }
        let before = std::mem::replace(&mut self.state, next);
        self.push_undo(before);
        Ok(())
    }

    /// Continuous edit (slider drag): `commit = false` changes the state without history; the
    /// next `commit = true` records a single step going back to the state before the drag.
    fn edit_continuous(
        &mut self,
        commit: bool,
        f: impl FnOnce(&mut State) -> Result<()>,
    ) -> Result<()> {
        let mut next = self.state.clone();
        f(&mut next)?;
        let before = std::mem::replace(&mut self.state, next);
        if self.pending.is_none() {
            self.pending = Some(before);
        }
        if commit {
            self.flush_pending();
        }
        Ok(())
    }

    pub fn undo(&mut self) -> Result<()> {
        self.flush_pending();
        if let Some(prev) = self.undo.pop_back() {
            let cur = std::mem::replace(&mut self.state, prev);
            self.redo.push(cur);
        }
        Ok(())
    }

    pub fn redo(&mut self) -> Result<()> {
        self.flush_pending();
        if let Some(next) = self.redo.pop() {
            let cur = std::mem::replace(&mut self.state, next);
            self.undo.push_back(cur);
        }
        Ok(())
    }

    // ---- layers --------------------------------------------------------------------------

    pub fn add_layer(&mut self, raster: Raster, name: String) -> Result<()> {
        let id = self.alloc_id();
        self.edit(|s| {
            let pixels = Arc::new(raster.centered_on(s.width, s.height));
            s.layers.push(new_layer(id, name, pixels));
            s.active = id;
            Ok(())
        })
    }

    pub fn duplicate_layer(&mut self, id: u32) -> Result<()> {
        let new_id = self.alloc_id();
        self.edit(|s| {
            let i = s.index_of(id)?;
            let mut copy = s.layers[i].clone();
            copy.id = new_id;
            copy.name = format!("{} copy", copy.name);
            s.layers.insert(i + 1, copy);
            s.active = new_id;
            Ok(())
        })
    }

    pub fn remove_layer(&mut self, id: u32) -> Result<()> {
        self.edit(|s| {
            let i = s.index_of(id)?;
            if s.layers.len() == 1 {
                bail!("cannot remove the only layer");
            }
            s.layers.remove(i);
            if s.active == id {
                s.active = s.layers[i.saturating_sub(1)].id;
            }
            Ok(())
        })
    }

    pub fn move_layer(&mut self, id: u32, to_index: u32) -> Result<()> {
        self.edit(|s| {
            let i = s.index_of(id)?;
            let layer = s.layers.remove(i);
            let to = (to_index as usize).min(s.layers.len());
            s.layers.insert(to, layer);
            Ok(())
        })
    }

    /// Selection is not an edit: no history entry.
    pub fn set_active(&mut self, id: u32) -> Result<()> {
        self.state.index_of(id)?;
        self.state.active = id;
        Ok(())
    }

    pub fn set_visible(&mut self, id: u32, visible: bool) -> Result<()> {
        self.edit(|s| {
            s.layer_mut(id)?.visible = visible;
            Ok(())
        })
    }

    pub fn set_blend(&mut self, id: u32, blend: BlendMode) -> Result<()> {
        self.edit(|s| {
            s.layer_mut(id)?.blend = blend;
            Ok(())
        })
    }

    pub fn set_opacity(&mut self, id: u32, opacity: f32, commit: bool) -> Result<()> {
        let opacity = if opacity.is_finite() {
            opacity.clamp(0.0, 1.0)
        } else {
            bail!("opacity must be a number")
        };
        self.edit_continuous(commit, |s| {
            s.layer_mut(id)?.opacity = opacity;
            Ok(())
        })
    }

    pub fn set_adjustments(
        &mut self,
        id: u32,
        adjustments: Adjustments,
        commit: bool,
    ) -> Result<()> {
        let adjustments = adjust::sanitize(&adjustments);
        self.edit_continuous(commit, |s| {
            s.layer_mut(id)?.adjustments = adjustments;
            Ok(())
        })
    }

    /// Replaces the pixels of one layer (same canvas size) as an undoable step.
    pub fn replace_pixels(&mut self, id: u32, pixels: Raster) -> Result<()> {
        self.edit(|s| {
            if pixels.width != s.width || pixels.height != s.height {
                bail!("layer pixels must match the canvas size");
            }
            s.layer_mut(id)?.pixels = Arc::new(pixels);
            Ok(())
        })
    }

    pub fn active_pixels(&self) -> Result<(u32, Arc<Raster>)> {
        let i = self.state.index_of(self.state.active)?;
        Ok((self.state.active, self.state.layers[i].pixels.clone()))
    }

    // ---- canvas --------------------------------------------------------------------------

    pub fn rotate90(&mut self, clockwise: bool) -> Result<()> {
        self.edit(|s| {
            s.map_pixels(|r| r.rotate90(clockwise));
            Ok(())
        })
    }

    pub fn flip(&mut self, horizontal: bool) -> Result<()> {
        self.edit(|s| {
            s.map_pixels(|r| r.flip(horizontal));
            Ok(())
        })
    }

    /// The rectangle is clipped to the canvas; an empty result is an error.
    pub fn crop(&mut self, x: u32, y: u32, width: u32, height: u32) -> Result<()> {
        let (cw, ch) = (self.state.width, self.state.height);
        let x0 = x.min(cw);
        let y0 = y.min(ch);
        let x1 = x.saturating_add(width).min(cw);
        let y1 = y.saturating_add(height).min(ch);
        if x1 <= x0 || y1 <= y0 {
            bail!("crop rectangle is outside the image");
        }
        if x0 == 0 && y0 == 0 && x1 == cw && y1 == ch {
            return Ok(());
        }
        self.edit(|s| {
            s.map_pixels(|r| r.crop(x0, y0, x1 - x0, y1 - y0));
            Ok(())
        })
    }

    // ---- rendering -----------------------------------------------------------------------

    fn passes<'a>(layers: impl Iterator<Item = (&'a Layer, &'a Raster)>) -> Vec<Pass<'a>> {
        layers
            .filter(|(l, _)| l.visible && l.opacity > 0.0)
            .map(|(l, px)| Pass {
                pixels: px,
                opacity: l.opacity,
                blend: l.blend,
                adjust: Compiled::new(&l.adjustments),
                neutral: adjust::is_identity(&l.adjustments),
            })
            .collect()
    }

    /// Size of a preview whose longest side is at most `max_side` (never upscaled).
    pub fn preview_size(&self, max_side: u32) -> (u32, u32) {
        let (w, h) = (self.state.width, self.state.height);
        let longest = w.max(h);
        if max_side == 0 || longest <= max_side {
            return (w, h);
        }
        let scale = max_side as f64 / longest as f64;
        let pw = ((w as f64 * scale).round() as u32).clamp(1, max_side);
        let ph = ((h as f64 * scale).round() as u32).clamp(1, max_side);
        (pw, ph)
    }

    pub fn render_preview(&self, max_side: u32) -> Result<PreviewImage> {
        if max_side == 0 {
            bail!("max_side must be positive");
        }
        let (pw, ph) = self.preview_size(max_side);
        let full = pw == self.state.width && ph == self.state.height;
        let visible: Vec<&Layer> = self
            .state
            .layers
            .iter()
            .filter(|l| l.visible && l.opacity > 0.0)
            .collect();

        let scaled: Vec<Arc<Raster>> = if full {
            visible.iter().map(|l| l.pixels.clone()).collect()
        } else {
            let mut cache = self
                .cache
                .lock()
                .map_err(|_| anyhow!("preview cache poisoned"))?;
            let hits: Vec<Option<Arc<Raster>>> = visible
                .iter()
                .map(|l| cache.lookup(&l.pixels, pw, ph))
                .collect();
            // Misses (new or changed pixels) are resized in parallel; this is the only
            // expensive part and happens once per pixel change, not per slider tick.
            let missing: Vec<Result<Arc<Raster>>> = visible
                .par_iter()
                .zip(hits.par_iter())
                .map(|(l, hit)| match hit {
                    Some(h) => Ok(h.clone()),
                    None => l.pixels.resized(pw, ph).map(Arc::new),
                })
                .collect();
            let mut out = Vec::with_capacity(visible.len());
            for ((l, hit), res) in visible.iter().zip(&hits).zip(missing) {
                let r = res?;
                if hit.is_none() {
                    cache.insert(&l.pixels, r.clone());
                }
                out.push(r);
            }
            let live: HashSet<usize> = self
                .state
                .layers
                .iter()
                .map(|l| Arc::as_ptr(&l.pixels) as usize)
                .collect();
            cache.prune(&live);
            out
        };

        let passes = Self::passes(
            visible
                .iter()
                .copied()
                .zip(scaled.iter().map(|r| r.as_ref())),
        );
        let rgba = blend::composite(pw, ph, &passes);
        Ok(PreviewImage {
            width: pw,
            height: ph,
            rgba,
        })
    }

    /// Full resolution composite, straight RGBA8.
    pub fn composite_full(&self) -> Raster {
        let passes = Self::passes(self.state.layers.iter().map(|l| (l, l.pixels.as_ref())));
        let data = blend::composite(self.state.width, self.state.height, &passes);
        Raster {
            width: self.state.width,
            height: self.state.height,
            data,
        }
    }

    pub fn export(&self, format: ExportFormat, quality: u8) -> Result<Vec<u8>> {
        let img = self.composite_full();
        encode(&img, format, quality)
    }
}

/// Encodes straight RGBA8. JPEG has no alpha, so it is flattened onto white.
pub fn encode(img: &Raster, format: ExportFormat, quality: u8) -> Result<Vec<u8>> {
    let mut out = Vec::new();
    let (w, h) = (img.width, img.height);
    match format {
        ExportFormat::Png => {
            PngEncoder::new_with_quality(
                Cursor::new(&mut out),
                CompressionType::Fast,
                FilterType::Adaptive,
            )
            .write_image(&img.data, w, h, ExtendedColorType::Rgba8)
            .context("PNG encoding failed")?;
        }
        ExportFormat::Jpeg => {
            let mut rgb = vec![0u8; w as usize * h as usize * 3];
            rgb.par_chunks_mut(3)
                .zip(img.data.par_chunks(4))
                .for_each(|(d, s)| {
                    let a = s[3] as u32;
                    for c in 0..3 {
                        // s*a + 255*(1-a), rounded
                        d[c] = ((s[c] as u32 * a + 255 * (255 - a) + 127) / 255) as u8;
                    }
                });
            JpegEncoder::new_with_quality(Cursor::new(&mut out), quality.clamp(1, 100))
                .write_image(&rgb, w, h, ExtendedColorType::Rgb8)
                .context("JPEG encoding failed")?;
        }
        ExportFormat::Webp => {
            // The image crate only has a lossless WebP encoder; `quality` applies to JPEG only.
            WebPEncoder::new_lossless(Cursor::new(&mut out))
                .write_image(&img.data, w, h, ExtendedColorType::Rgba8)
                .context("WebP encoding failed")?;
        }
    }
    Ok(out)
}
