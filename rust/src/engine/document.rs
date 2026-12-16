//! Document model: layers, undo history, selection and the cached preview pipeline.
//!
//! Pixel data is immutable and shared through `Arc<Raster>`: a history entry is a clone of the
//! small `State` (names, settings, Arc pointers), so parameter edits cost no pixel copies and
//! only operations that really produce new pixels (rotate, paint, background removal...)
//! allocate.
//!
//! Layers keep their own pixel size and sit on the canvas at (`x`, `y`) with a uniform
//! `scale`; they may extend past the canvas edges (crop does not destroy pixels).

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
use super::inpaint;
use super::paint::{self, Coverage};
use super::project;
use super::raster::Raster;
use super::retouch;
use super::selection::{self, Selection};
use super::text;
use crate::api::editor::{
    Adjustments, BlendMode, BrushSettings, DocInfo, ExportFormat, LayerInfo, LayerKind, Point,
    PreviewImage, Rect, RetouchEffect, SelectionMode, Stroke, TextSpec,
};

/// Maximum number of undo steps kept.
pub const MAX_UNDO_STEPS: usize = 50;

/// Pixel memory that history may keep alive beyond what the current state uses.
#[cfg(target_os = "android")]
pub const HISTORY_BYTE_BUDGET: usize = 384 << 20;
#[cfg(not(target_os = "android"))]
pub const HISTORY_BYTE_BUDGET: usize = 1536 << 20;

pub const MIN_SCALE: f32 = 0.05;
pub const MAX_SCALE: f32 = 20.0;

#[inline]
fn to_i32(v: f64) -> i32 {
    v.round().clamp(i32::MIN as f64, i32::MAX as f64) as i32
}

#[derive(Clone)]
pub struct Layer {
    pub id: u32,
    pub name: String,
    pub visible: bool,
    pub opacity: f32,
    pub blend: BlendMode,
    pub adjustments: Adjustments,
    pub kind: LayerKind,
    /// Top-left corner of the scaled layer in document pixels.
    pub x: i32,
    pub y: i32,
    pub scale: f32,
    /// Source of the pixels of text layers.
    pub text: Option<TextSpec>,
    /// Unscaled pixels.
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
            && self.kind == o.kind
            && self.x == o.x
            && self.y == o.y
            && self.scale == o.scale
            && self.text == o.text
            && Arc::ptr_eq(&self.pixels, &o.pixels)
    }

    fn info(&self) -> LayerInfo {
        LayerInfo {
            id: self.id,
            name: self.name.clone(),
            visible: self.visible,
            opacity: self.opacity,
            blend: self.blend,
            adjustments: self.adjustments.clone(),
            kind: self.kind,
            x: self.x,
            y: self.y,
            width: self.pixels.width,
            height: self.pixels.height,
            scale: self.scale,
            text: self.text.clone(),
        }
    }

    /// Size on the canvas.
    fn scaled_size(&self) -> (f64, f64) {
        let s = self.scale as f64;
        (self.pixels.width as f64 * s, self.pixels.height as f64 * s)
    }

    fn centre(&self) -> (f64, f64) {
        let (w, h) = self.scaled_size();
        (self.x as f64 + w / 2.0, self.y as f64 + h / 2.0)
    }

    fn set_centre(&mut self, cx: f64, cy: f64) {
        let (w, h) = self.scaled_size();
        self.x = to_i32(cx - w / 2.0);
        self.y = to_i32(cy - h / 2.0);
    }

    fn placement(&self) -> paint::Placement {
        paint::Placement {
            x: self.x as f64,
            y: self.y as f64,
            scale: self.scale as f64,
        }
    }

    /// Document pixel under the centre of layer pixel (`lx`, `ly`).
    #[inline]
    fn doc_pixel(&self, lx: usize, ly: usize) -> (i64, i64) {
        let s = self.scale as f64;
        (
            (self.x as f64 + (lx as f64 + 0.5) * s).floor() as i64,
            (self.y as f64 + (ly as f64 + 0.5) * s).floor() as i64,
        )
    }

    /// Copy of the pixels with alpha replaced by `f(alpha, selection coverage)`.
    fn masked_pixels(&self, sel: &Selection, f: impl Fn(u8, u8) -> u8 + Sync) -> Raster {
        let mut out = (*self.pixels).clone();
        let w = out.width as usize;
        out.data
            .par_chunks_mut(w * 4)
            .enumerate()
            .for_each(|(ly, row)| {
                for (lx, p) in row.as_chunks_mut::<4>().0.iter_mut().enumerate() {
                    let (dx, dy) = self.doc_pixel(lx, ly);
                    p[3] = f(p[3], sel.at(dx, dy));
                }
            });
        out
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
            .ok_or_else(|| anyhow!("no existe la capa {id}"))
    }

    fn layer(&self, id: u32) -> Result<&Layer> {
        Ok(&self.layers[self.index_of(id)?])
    }

    fn layer_mut(&mut self, id: u32) -> Result<&mut Layer> {
        let i = self.index_of(id)?;
        Ok(&mut self.layers[i])
    }

    fn active_layer(&self) -> Result<&Layer> {
        self.layer(self.active)
    }
}

/// Scaled copies of layer pixels, keyed by source allocation and size. Holding a `Weak`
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
    /// recently used ones beyond a few sizes per layer (main view, thumbnails, scaling).
    fn prune(&mut self, live: &HashSet<usize>) {
        self.entries
            .retain(|k, e| live.contains(&k.0) && e.source.strong_count() > 0);
        let cap = live.len() * 3 + 2;
        if self.entries.len() > cap {
            let mut ticks: Vec<u64> = self.entries.values().map(|e| e.last_used).collect();
            ticks.sort_unstable_by(|a, b| b.cmp(a));
            let threshold = ticks[cap - 1];
            self.entries.retain(|_, e| e.last_used >= threshold);
        }
    }
}

/// A layer resolved onto an output grid: which part of which raster goes where.
struct Placed {
    raster: Arc<Raster>,
    src_x: u32,
    src_y: u32,
    dst_x: u32,
    dst_y: u32,
    width: u32,
    height: u32,
}

/// Resolves `layer` onto an `out_w` x `out_h` grid that is the document scaled by
/// (`fx`, `fy`). With a cache (previews), the whole scaled layer is kept so moving it is
/// free; otherwise (export) only the visible part is resampled.
fn place(
    layer: &Layer,
    fx: f64,
    fy: f64,
    out_w: u32,
    out_h: u32,
    cache: Option<&Mutex<PreviewCache>>,
) -> Result<Option<Placed>> {
    let (pw, ph) = (layer.pixels.width as i64, layer.pixels.height as i64);
    let (ix0, iy0, iw, ih) = if layer.scale == 1.0 && fx == 1.0 && fy == 1.0 {
        (layer.x as i64, layer.y as i64, pw, ph)
    } else {
        let s = layer.scale as f64;
        (
            (layer.x as f64 * fx).round() as i64,
            (layer.y as f64 * fy).round() as i64,
            ((pw as f64 * s * fx).round() as i64).max(1),
            ((ph as f64 * s * fy).round() as i64).max(1),
        )
    };
    let cx0 = ix0.max(0);
    let cy0 = iy0.max(0);
    let cx1 = (ix0 + iw).min(out_w as i64);
    let cy1 = (iy0 + ih).min(out_h as i64);
    if cx0 >= cx1 || cy0 >= cy1 {
        return Ok(None);
    }
    let (cw, ch) = ((cx1 - cx0) as u32, (cy1 - cy0) as u32);
    let whole = |raster: Arc<Raster>| Placed {
        raster,
        src_x: (cx0 - ix0) as u32,
        src_y: (cy0 - iy0) as u32,
        dst_x: cx0 as u32,
        dst_y: cy0 as u32,
        width: cw,
        height: ch,
    };
    if iw == pw && ih == ph {
        return Ok(Some(whole(layer.pixels.clone())));
    }
    if let Some(cache) = cache {
        if (iw * ih) as u64 <= 4 * out_w as u64 * out_h as u64 {
            let (iw, ih) = (iw as u32, ih as u32);
            let hit = cache
                .lock()
                .map_err(|_| anyhow!("error interno (caché bloqueada)"))?
                .lookup(&layer.pixels, iw, ih);
            let scaled = match hit {
                Some(s) => s,
                None => {
                    let s = Arc::new(layer.pixels.resized(iw, ih)?);
                    cache
                        .lock()
                        .map_err(|_| anyhow!("error interno (caché bloqueada)"))?
                        .insert(&layer.pixels, s.clone());
                    s
                }
            };
            return Ok(Some(whole(scaled)));
        }
    }
    let kx = pw as f64 / iw as f64;
    let ky = ph as f64 / ih as f64;
    let region = (
        (cx0 - ix0) as f64 * kx,
        (cy0 - iy0) as f64 * ky,
        cw as f64 * kx,
        ch as f64 * ky,
    );
    let raster = Arc::new(layer.pixels.resized_region(region, cw, ch)?);
    Ok(Some(Placed {
        raster,
        src_x: 0,
        src_y: 0,
        dst_x: cx0 as u32,
        dst_y: cy0 as u32,
        width: cw,
        height: ch,
    }))
}

pub struct Document {
    state: State,
    next_id: u32,
    undo: VecDeque<State>,
    redo: Vec<State>,
    /// State from before an uncommitted (`commit = false`) change.
    pending: Option<State>,
    /// Not part of the history.
    selection: Option<Selection>,
    revision: u32,
    cache: Mutex<PreviewCache>,
}

fn image_layer(id: u32, name: String, pixels: Arc<Raster>, x: i32, y: i32) -> Layer {
    Layer {
        id,
        name,
        visible: true,
        opacity: 1.0,
        blend: BlendMode::Normal,
        adjustments: adjust::neutral(),
        kind: LayerKind::Image,
        x,
        y,
        scale: 1.0,
        text: None,
        pixels,
    }
}

fn text_layer_name(spec: &TextSpec) -> String {
    let first = spec
        .content
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .unwrap_or("");
    if first.is_empty() {
        "Text".to_string()
    } else if first.chars().count() > 30 {
        format!("{}…", first.chars().take(30).collect::<String>())
    } else {
        first.to_string()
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
            layers: vec![image_layer(1, name, Arc::new(raster), 0, 0)],
            active: 1,
        };
        Document::from_state(state, 2)
    }

    fn from_state(state: State, next_id: u32) -> Document {
        Document {
            state,
            next_id,
            undo: VecDeque::new(),
            redo: Vec::new(),
            pending: None,
            selection: None,
            revision: 0,
            cache: Mutex::new(PreviewCache::default()),
        }
    }

    pub fn open_project(bytes: &[u8]) -> Result<Document> {
        let (state, next_id) = project::load(bytes)?;
        Ok(Document::from_state(state, next_id))
    }

    pub fn save_project(&self) -> Result<Vec<u8>> {
        project::save(&self.state)
    }

    #[cfg(test)]
    pub fn state(&self) -> &State {
        &self.state
    }

    #[cfg(test)]
    pub fn undo_len(&self) -> usize {
        self.undo.len() + usize::from(self.pending.is_some())
    }

    #[cfg(test)]
    pub fn selection(&self) -> Option<&Selection> {
        self.selection.as_ref()
    }

    pub fn info(&self) -> DocInfo {
        DocInfo {
            width: self.state.width,
            height: self.state.height,
            layers: self.state.layers.iter().map(Layer::info).collect(),
            active_layer: self.state.active,
            can_undo: !self.undo.is_empty() || self.pending.is_some(),
            can_redo: !self.redo.is_empty(),
            selection: self.selection.as_ref().map(|s| s.bounds),
            revision: self.revision,
        }
    }

    // ---- history -------------------------------------------------------------------------

    fn alloc_id(&mut self) -> u32 {
        let id = self.next_id;
        self.next_id += 1;
        id
    }

    fn bump(&mut self) {
        self.revision = self.revision.wrapping_add(1);
    }

    /// A selection only makes sense on a canvas of its own size.
    fn fix_selection(&mut self) {
        if self
            .selection
            .as_ref()
            .is_some_and(|s| s.width != self.state.width || s.height != self.state.height)
        {
            self.selection = None;
        }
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
        self.bump();
        self.fix_selection();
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
        if !next.same(&self.state) {
            self.bump();
        }
        let before = std::mem::replace(&mut self.state, next);
        if self.pending.is_none() {
            self.pending = Some(before);
        }
        if commit {
            self.flush_pending();
        }
        Ok(())
    }

    /// The layer as it was before the current drag (stable reference for centring).
    fn reference_layer(&self, id: u32) -> Result<Layer> {
        if let Some(l) = self.pending.as_ref().and_then(|p| p.layer(id).ok()) {
            return Ok(l.clone());
        }
        self.state.layer(id).cloned()
    }

    pub fn undo(&mut self) -> Result<()> {
        self.flush_pending();
        if let Some(prev) = self.undo.pop_back() {
            let cur = std::mem::replace(&mut self.state, prev);
            self.redo.push(cur);
            self.bump();
            self.fix_selection();
        }
        Ok(())
    }

    pub fn redo(&mut self) -> Result<()> {
        self.flush_pending();
        if let Some(next) = self.redo.pop() {
            let cur = std::mem::replace(&mut self.state, next);
            self.undo.push_back(cur);
            self.bump();
            self.fix_selection();
        }
        Ok(())
    }

    // ---- layers --------------------------------------------------------------------------

    /// New image layer at its own size, centred on the canvas.
    pub fn add_layer(&mut self, raster: Raster, name: String) -> Result<()> {
        let id = self.alloc_id();
        self.edit(|s| {
            let x = (s.width as i64 - raster.width as i64).div_euclid(2) as i32;
            let y = (s.height as i64 - raster.height as i64).div_euclid(2) as i32;
            s.layers.push(image_layer(id, name, Arc::new(raster), x, y));
            s.active = id;
            Ok(())
        })
    }

    pub fn add_empty_layer(&mut self) -> Result<()> {
        let id = self.alloc_id();
        let name = format!("Layer {}", self.state.layers.len() + 1);
        self.edit(|s| {
            let px = Arc::new(Raster::transparent(s.width, s.height));
            s.layers.push(image_layer(id, name, px, 0, 0));
            s.active = id;
            Ok(())
        })
    }

    pub fn add_text_layer(&mut self, spec: TextSpec) -> Result<()> {
        let spec = text::sanitize(&spec)?;
        let raster = text::render(&spec)?;
        let id = self.alloc_id();
        self.edit(|s| {
            let mut layer = image_layer(id, text_layer_name(&spec), Arc::new(raster), 0, 0);
            layer.kind = LayerKind::Text;
            layer.text = Some(spec);
            layer.set_centre(s.width as f64 / 2.0, s.height as f64 / 2.0);
            s.layers.push(layer);
            s.active = id;
            Ok(())
        })
    }

    pub fn set_text(&mut self, id: u32, spec: TextSpec, commit: bool) -> Result<()> {
        let reference = self.reference_layer(id)?;
        if reference.kind != LayerKind::Text {
            bail!("la capa {id} no es de texto");
        }
        let spec = text::sanitize(&spec)?;
        let unchanged = self.state.layer(id)?.text.as_ref() == Some(&spec);
        let raster = if unchanged {
            None
        } else {
            Some(Arc::new(text::render(&spec)?))
        };
        let (cx, cy) = reference.centre();
        self.edit_continuous(commit, |s| {
            let l = s.layer_mut(id)?;
            if let Some(px) = raster {
                l.pixels = px;
                l.set_centre(cx, cy);
            }
            l.text = Some(spec);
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
                bail!("no se puede borrar la única capa");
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

    /// Selection is not an edit: no history entry, no revision change.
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
        if !opacity.is_finite() {
            bail!("la opacidad debe ser un número");
        }
        let opacity = opacity.clamp(0.0, 1.0);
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
        adjust::validate(&adjustments)?;
        let adjustments = adjust::sanitize(&adjustments);
        self.edit_continuous(commit, |s| {
            s.layer_mut(id)?.adjustments = adjustments;
            Ok(())
        })
    }

    pub fn set_layer_position(&mut self, id: u32, x: i32, y: i32, commit: bool) -> Result<()> {
        self.edit_continuous(commit, |s| {
            let l = s.layer_mut(id)?;
            l.x = x;
            l.y = y;
            Ok(())
        })
    }

    /// Scales around the layer centre (as it was before the current drag, so repeated calls
    /// do not drift through rounding).
    pub fn set_layer_scale(&mut self, id: u32, scale: f32, commit: bool) -> Result<()> {
        if !scale.is_finite() {
            bail!("la escala debe ser un número");
        }
        let scale = scale.clamp(MIN_SCALE, MAX_SCALE);
        let reference = self.reference_layer(id)?;
        let (cx, cy) = reference.centre();
        self.edit_continuous(commit, |s| {
            let l = s.layer_mut(id)?;
            l.scale = scale;
            l.set_centre(cx, cy);
            Ok(())
        })
    }

    /// Replaces the pixels of an image layer (same size) as an undoable step.
    pub fn replace_pixels(&mut self, id: u32, pixels: Raster) -> Result<()> {
        self.edit(|s| {
            let l = s.layer_mut(id)?;
            if pixels.width != l.pixels.width || pixels.height != l.pixels.height {
                bail!("los píxeles nuevos deben tener el tamaño de la capa");
            }
            l.pixels = Arc::new(pixels);
            Ok(())
        })
    }

    /// Pixels of an image layer as they were before the current uncommitted change (the
    /// stable source for previews).
    pub fn reference_pixels(&self, id: u32) -> Result<Arc<Raster>> {
        let l = self.reference_layer(id)?;
        if l.kind != LayerKind::Image {
            bail!("la capa activa es de texto; rasterízala o elige otra capa");
        }
        Ok(l.pixels)
    }

    /// Replaces the pixels of an image layer (same size) as a continuous edit: `commit =
    /// false` previews without history, `commit = true` records one step.
    pub fn set_pixels_continuous(
        &mut self,
        id: u32,
        pixels: Arc<Raster>,
        commit: bool,
    ) -> Result<()> {
        self.edit_continuous(commit, |s| {
            let l = s.layer_mut(id)?;
            if pixels.width != l.pixels.width || pixels.height != l.pixels.height {
                bail!("los píxeles nuevos deben tener el tamaño de la capa");
            }
            l.pixels = pixels;
            Ok(())
        })
    }

    /// Drops an uncommitted change, going back to the state before it.
    pub fn cancel_pending(&mut self) {
        if let Some(before) = self.pending.take() {
            if !before.same(&self.state) {
                self.state = before;
                self.bump();
                self.fix_selection();
            }
        }
    }

    /// Placement `(x, y, scale)` of a layer on the canvas.
    pub fn layer_placement(&self, id: u32) -> Result<(i32, i32, f32)> {
        let l = self.state.layer(id)?;
        Ok((l.x, l.y, l.scale))
    }

    /// New image layer right above `over`, with its placement, and activates it.
    pub fn add_layer_over(&mut self, over: u32, raster: Raster, name: String) -> Result<()> {
        let id = self.alloc_id();
        self.edit(|s| {
            let i = s.index_of(over)?;
            let base = &s.layers[i];
            let mut layer = image_layer(id, name, Arc::new(raster), base.x, base.y);
            layer.scale = base.scale;
            s.layers.insert(i + 1, layer);
            s.active = id;
            Ok(())
        })
    }

    /// Image layers (id and pixels), bottom first.
    pub fn image_layers(&self) -> Vec<(u32, Arc<Raster>)> {
        self.state
            .layers
            .iter()
            .filter(|l| l.kind == LayerKind::Image)
            .map(|l| (l.id, l.pixels.clone()))
            .collect()
    }

    /// Enlarges the whole document by `factor`: the canvas, layer positions, the image layers
    /// (`pixels` holds their new pixels by id, `factor` times larger) and text (re-rendered at
    /// the new size; scaled instead when that is not possible). One undo step.
    pub fn apply_upscale(&mut self, factor: u32, pixels: &HashMap<u32, Arc<Raster>>) -> Result<()> {
        let f = factor as f64;
        self.edit(|s| {
            s.width *= factor;
            s.height *= factor;
            for l in &mut s.layers {
                if l.kind == LayerKind::Image {
                    let px = pixels
                        .get(&l.id)
                        .ok_or_else(|| anyhow!("el documento cambió durante la ampliación"))?;
                    if px.width != l.pixels.width * factor || px.height != l.pixels.height * factor
                    {
                        bail!("el documento cambió durante la ampliación");
                    }
                    l.pixels = px.clone();
                    l.x = to_i32(l.x as f64 * f);
                    l.y = to_i32(l.y as f64 * f);
                } else {
                    let (cx, cy) = l.centre();
                    let bigger = l.text.as_ref().and_then(|t| {
                        let mut t = t.clone();
                        t.size *= factor as f32;
                        let t = text::sanitize(&t).ok()?;
                        (t.size == l.text.as_ref()?.size * factor as f32).then_some(())?;
                        Some((text::render(&t).ok()?, t))
                    });
                    match bigger {
                        Some((raster, spec)) => {
                            l.pixels = Arc::new(raster);
                            l.text = Some(spec);
                        }
                        None => l.scale = (l.scale * factor as f32).min(MAX_SCALE),
                    }
                    l.set_centre(cx * f, cy * f);
                }
            }
            Ok(())
        })?;
        self.selection = None;
        Ok(())
    }

    /// Canvas size.
    pub fn size(&self) -> (u32, u32) {
        (self.state.width, self.state.height)
    }

    /// Composite stretched to exactly `w` x `h` (straight RGBA8).
    pub fn render_stretched(&self, w: u32, h: u32) -> Result<Vec<u8>> {
        self.render(w, h, false)
    }

    /// Replaces the selection with `mask` (canvas sized coverage).
    pub fn set_selection_mask(&mut self, mask: Vec<u8>) {
        let (w, h) = (self.state.width, self.state.height);
        self.selection = selection::combine(None, mask, SelectionMode::Replace, w, h);
    }

    /// Active layer id and pixels; text layers are refused (their pixels come from the text).
    pub fn active_image_pixels(&self) -> Result<(u32, Arc<Raster>)> {
        let l = self.state.active_layer()?;
        if l.kind != LayerKind::Image {
            bail!("la capa activa es de texto; rasterízala o elige otra capa");
        }
        Ok((l.id, l.pixels.clone()))
    }

    // ---- canvas --------------------------------------------------------------------------

    /// Image layers are rotated; text layers move with the canvas but stay upright.
    pub fn rotate90(&mut self, clockwise: bool) -> Result<()> {
        self.edit(|s| {
            let (w, h) = (s.width as f64, s.height as f64);
            s.layers = s
                .layers
                .par_iter()
                .map(|l| {
                    let mut n = l.clone();
                    let rot = |px: f64, py: f64| {
                        if clockwise {
                            (h - py, px)
                        } else {
                            (py, w - px)
                        }
                    };
                    if l.kind == LayerKind::Text {
                        let (cx, cy) = l.centre();
                        let (nx, ny) = rot(cx, cy);
                        n.set_centre(nx, ny);
                    } else {
                        let (sw, sh) = l.scaled_size();
                        let (x, y) = (l.x as f64, l.y as f64);
                        let (nx, ny) = if clockwise {
                            (h - (y + sh), x)
                        } else {
                            (y, w - (x + sw))
                        };
                        n.pixels = Arc::new(l.pixels.rotate90(clockwise));
                        n.x = to_i32(nx);
                        n.y = to_i32(ny);
                    }
                    n
                })
                .collect();
            std::mem::swap(&mut s.width, &mut s.height);
            Ok(())
        })?;
        self.selection = None;
        Ok(())
    }

    /// Image layers are mirrored; text layers move but are not mirrored.
    pub fn flip(&mut self, horizontal: bool) -> Result<()> {
        self.edit(|s| {
            let (w, h) = (s.width as f64, s.height as f64);
            s.layers = s
                .layers
                .par_iter()
                .map(|l| {
                    let mut n = l.clone();
                    if l.kind == LayerKind::Text {
                        let (cx, cy) = l.centre();
                        if horizontal {
                            n.set_centre(w - cx, cy);
                        } else {
                            n.set_centre(cx, h - cy);
                        }
                    } else {
                        let (sw, sh) = l.scaled_size();
                        n.pixels = Arc::new(l.pixels.flip(horizontal));
                        if horizontal {
                            n.x = to_i32(w - (l.x as f64 + sw));
                        } else {
                            n.y = to_i32(h - (l.y as f64 + sh));
                        }
                    }
                    n
                })
                .collect();
            Ok(())
        })?;
        self.selection = None;
        Ok(())
    }

    /// Shrinks the canvas; the rectangle is clipped to it and an empty result is an error.
    /// Layers keep their pixels (parts outside the new canvas stay available for moving).
    pub fn crop(&mut self, x: u32, y: u32, width: u32, height: u32) -> Result<()> {
        let (cw, ch) = (self.state.width, self.state.height);
        let x0 = x.min(cw);
        let y0 = y.min(ch);
        let x1 = x.saturating_add(width).min(cw);
        let y1 = y.saturating_add(height).min(ch);
        if x1 <= x0 || y1 <= y0 {
            bail!("el recorte queda fuera de la imagen");
        }
        if x0 == 0 && y0 == 0 && x1 == cw && y1 == ch {
            return Ok(());
        }
        self.edit(|s| {
            for l in &mut s.layers {
                l.x = l.x.saturating_sub(x0 as i32);
                l.y = l.y.saturating_sub(y0 as i32);
            }
            s.width = x1 - x0;
            s.height = y1 - y0;
            Ok(())
        })?;
        self.selection = None;
        Ok(())
    }

    // ---- selection -----------------------------------------------------------------------

    fn select_shape(&mut self, shape: Vec<u8>, mode: SelectionMode) {
        let (w, h) = (self.state.width, self.state.height);
        self.selection = selection::combine(self.selection.as_ref(), shape, mode, w, h);
    }

    pub fn select_rect(&mut self, rect: Rect, mode: SelectionMode) -> Result<()> {
        let shape = selection::rect_mask(self.state.width, self.state.height, &rect);
        self.select_shape(shape, mode);
        Ok(())
    }

    pub fn select_ellipse(&mut self, rect: Rect, mode: SelectionMode) -> Result<()> {
        let shape = selection::ellipse_mask(self.state.width, self.state.height, &rect);
        self.select_shape(shape, mode);
        Ok(())
    }

    pub fn select_polygon(&mut self, points: &[Point], mode: SelectionMode) -> Result<()> {
        let shape = selection::polygon_mask(self.state.width, self.state.height, points);
        self.select_shape(shape, mode);
        Ok(())
    }

    pub fn select_wand(
        &mut self,
        x: i32,
        y: i32,
        tolerance: u8,
        contiguous: bool,
        mode: SelectionMode,
    ) -> Result<()> {
        let composite = self.composite_full()?;
        let shape = selection::wand_mask(&composite, x, y, tolerance, contiguous)?;
        self.select_shape(shape, mode);
        Ok(())
    }

    pub fn select_all(&mut self) -> Result<()> {
        self.selection = selection::select_all(self.state.width, self.state.height);
        Ok(())
    }

    pub fn invert_selection(&mut self) -> Result<()> {
        let (w, h) = (self.state.width, self.state.height);
        self.selection = selection::invert(self.selection.as_ref(), w, h);
        Ok(())
    }

    pub fn feather_selection(&mut self, radius: f32) -> Result<()> {
        if let Some(sel) = &self.selection {
            self.selection = selection::feather(sel, radius);
        }
        Ok(())
    }

    pub fn deselect(&mut self) -> Result<()> {
        self.selection = None;
        Ok(())
    }

    pub fn selection_mask(&self, max_side: u32) -> Result<Option<PreviewImage>> {
        if max_side == 0 {
            bail!("el tamaño máximo debe ser positivo");
        }
        let Some(sel) = &self.selection else {
            return Ok(None);
        };
        let (pw, ph) = self.preview_size(max_side);
        let rgba = selection::overlay(sel, pw, ph)?;
        Ok(Some(PreviewImage {
            width: pw,
            height: ph,
            rgba,
        }))
    }

    fn require_selection(&self) -> Result<&Selection> {
        self.selection
            .as_ref()
            .ok_or_else(|| anyhow!("no hay nada seleccionado"))
    }

    pub fn delete_selection(&mut self) -> Result<()> {
        let sel = self.require_selection()?.clone();
        let layer = self.state.active_layer()?.clone();
        if layer.kind != LayerKind::Image {
            bail!("la capa activa es de texto; rasterízala o elige otra capa");
        }
        let cut = layer.masked_pixels(&sel, |a, m| {
            ((a as u32 * (255 - m as u32) + 127) / 255) as u8
        });
        if cut.data == layer.pixels.data {
            return Ok(());
        }
        self.replace_pixels(layer.id, cut)
    }

    pub fn copy_selection_to_layer(&mut self) -> Result<()> {
        let sel = self.require_selection()?.clone();
        let layer = self.state.active_layer()?.clone();
        let copied = layer.masked_pixels(&sel, |a, m| ((a as u32 * m as u32 + 127) / 255) as u8);
        let (bx, by, bw, bh) = copied
            .opaque_bounds()
            .ok_or_else(|| anyhow!("la selección no contiene píxeles de esta capa"))?;
        let pixels = Arc::new(copied.crop(bx, by, bw, bh));
        let s = layer.scale as f64;
        let x = to_i32(layer.x as f64 + bx as f64 * s);
        let y = to_i32(layer.y as f64 + by as f64 * s);
        let id = self.alloc_id();
        let name = format!("{} selection", layer.name);
        self.edit(|st| {
            let mut l = image_layer(id, name, pixels, x, y);
            l.scale = layer.scale;
            st.layers.push(l);
            st.active = id;
            Ok(())
        })
    }

    // ---- painting ------------------------------------------------------------------------

    pub fn paint_stroke(
        &mut self,
        points: &[Point],
        brush: &BrushSettings,
        erase: bool,
    ) -> Result<()> {
        let layer = self.state.active_layer()?.clone();
        if layer.kind != LayerKind::Image {
            bail!("no se puede pintar sobre una capa de texto");
        }
        let painted = paint::stroke(
            &layer.pixels,
            layer.placement(),
            points,
            brush,
            erase,
            self.selection.as_ref(),
        )?;
        match painted {
            Some(px) => self.replace_pixels(layer.id, px),
            None => Ok(()),
        }
    }

    // ---- retouch -------------------------------------------------------------------------

    fn active_image(&self) -> Result<Layer> {
        let layer = self.state.active_layer()?.clone();
        if layer.kind != LayerKind::Image {
            bail!("la capa activa es de texto; rasterízala o elige otra capa");
        }
        Ok(layer)
    }

    fn commit_pixels(&mut self, id: u32, pixels: Option<Raster>) -> Result<()> {
        match pixels {
            Some(px) => self.replace_pixels(id, px),
            None => Ok(()),
        }
    }

    /// Raw stroke coverage on `layer` (before opacity and selection).
    fn brush_coverage(
        layer: &Layer,
        points: &[Point],
        brush: &BrushSettings,
    ) -> Result<Option<Coverage>> {
        paint::stroke_coverage(
            layer.pixels.width,
            layer.pixels.height,
            layer.placement(),
            points,
            brush.size,
            brush.hardness,
        )
    }

    fn brush_opacity(brush: &BrushSettings) -> f32 {
        if brush.opacity.is_finite() {
            brush.opacity.clamp(0.0, 1.0)
        } else {
            1.0
        }
    }

    /// Source offset in layer pixels.
    fn layer_offset(layer: &Layer, dx: f32, dy: f32) -> Result<(f32, f32)> {
        if !(dx.is_finite() && dy.is_finite()) {
            bail!("origen de clonado no válido");
        }
        Ok((dx / layer.scale, dy / layer.scale))
    }

    pub fn clone_stroke(
        &mut self,
        points: &[Point],
        brush: &BrushSettings,
        dx: f32,
        dy: f32,
    ) -> Result<()> {
        let layer = self.active_image()?;
        let (sx, sy) = Self::layer_offset(&layer, dx, dy)?;
        let Some(cov) = Self::brush_coverage(&layer, points, brush)? else {
            return Ok(());
        };
        let Some(cov) = cov.finish(
            Self::brush_opacity(brush),
            layer.placement(),
            self.selection.as_ref(),
        ) else {
            return Ok(());
        };
        let out = retouch::clone(&layer.pixels, &cov, sx, sy);
        self.commit_pixels(layer.id, out)
    }

    pub fn heal_stroke(
        &mut self,
        points: &[Point],
        brush: &BrushSettings,
        dx: f32,
        dy: f32,
    ) -> Result<()> {
        let layer = self.active_image()?;
        let (sx, sy) = Self::layer_offset(&layer, dx, dy)?;
        let Some(cov) = Self::brush_coverage(&layer, points, brush)? else {
            return Ok(());
        };
        // A ring of untouched pixels around the stroke carries the destination colour.
        let cov = cov.expanded(4, layer.pixels.width as usize, layer.pixels.height as usize);
        let hole: Vec<bool> = cov.k.iter().map(|&k| k > 0.0).collect();
        let Some(cov) = cov.finish(
            Self::brush_opacity(brush),
            layer.placement(),
            self.selection.as_ref(),
        ) else {
            return Ok(());
        };
        let out = retouch::heal(&layer.pixels, &cov, &hole, sx, sy);
        self.commit_pixels(layer.id, out)
    }

    pub fn effect_stroke(
        &mut self,
        points: &[Point],
        brush: &BrushSettings,
        effect: RetouchEffect,
        strength: f32,
    ) -> Result<()> {
        let layer = self.active_image()?;
        if !strength.is_finite() || strength <= 0.0 {
            return Ok(());
        }
        let strength = strength.min(1.0);
        let Some(cov) = Self::brush_coverage(&layer, points, brush)? else {
            return Ok(());
        };
        let Some(cov) = cov.finish(
            Self::brush_opacity(brush),
            layer.placement(),
            self.selection.as_ref(),
        ) else {
            return Ok(());
        };
        let size = brush.size / layer.scale;
        let amount = match effect {
            RetouchEffect::Blur => 0.5 + strength * size / 4.0,
            RetouchEffect::Pixelate => (strength * size / 2.0).max(2.0),
        };
        let out = retouch::effect(&layer.pixels, &cov, effect, amount.min(1000.0))?;
        self.commit_pixels(layer.id, out)
    }

    pub fn apply_effect_to_selection(
        &mut self,
        effect: RetouchEffect,
        strength: f32,
    ) -> Result<()> {
        let sel = self.require_selection()?;
        let layer = self.active_image()?;
        if !strength.is_finite() || strength <= 0.0 {
            return Ok(());
        }
        let strength = strength.min(1.0);
        let Some(cov) = Coverage::from_selection(
            sel,
            layer.pixels.width,
            layer.pixels.height,
            layer.placement(),
        ) else {
            return Ok(());
        };
        let longest = cov.w.max(cov.h) as f32;
        let amount = match effect {
            RetouchEffect::Blur => 0.5 + strength * 0.05 * longest,
            RetouchEffect::Pixelate => (strength * 0.1 * longest).max(2.0),
        };
        let out = retouch::effect(&layer.pixels, &cov, effect, amount.min(1000.0))?;
        self.commit_pixels(layer.id, out)
    }

    pub fn histogram(&self, id: u32) -> Result<Vec<u32>> {
        Ok(retouch::histogram(&self.state.layer(id)?.pixels))
    }

    /// Magic eraser on the active image layer: the strokes (limited to the selection), or
    /// the selection when there are no strokes.
    pub fn erase_with_ai(
        &mut self,
        strokes: &[Stroke],
        model_path: &std::path::Path,
    ) -> Result<()> {
        let layer = self.active_image()?;
        let (lw, lh) = (layer.pixels.width, layer.pixels.height);
        let at = layer.placement();
        let hole = if strokes.is_empty() {
            let sel = self.selection.as_ref().ok_or_else(|| {
                anyhow!("pinta sobre la zona que quieres borrar o selecciónala primero")
            })?;
            Coverage::from_selection(sel, lw, lh, at)
        } else {
            let mut covs = Vec::with_capacity(strokes.len());
            for s in strokes {
                if let Some(c) = paint::stroke_coverage(lw, lh, at, &s.points, s.size, 1.0)? {
                    covs.push(c);
                }
            }
            Coverage::union(covs).and_then(|c| c.finish(1.0, at, self.selection.as_ref()))
        };
        let hole = hole.ok_or_else(|| anyhow!("la zona a borrar no está sobre la capa activa"))?;
        let out = inpaint::erase(&layer.pixels, &hole, model_path)?;
        self.commit_pixels(layer.id, out)
    }

    // ---- rendering -----------------------------------------------------------------------

    fn passes<'a>(placed: &'a [(&'a Layer, Placed)]) -> Vec<Pass<'a>> {
        placed
            .iter()
            .map(|(l, p)| Pass {
                pixels: p.raster.as_ref(),
                src_x: p.src_x,
                src_y: p.src_y,
                dst_x: p.dst_x,
                dst_y: p.dst_y,
                width: p.width,
                height: p.height,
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

    fn render(&self, out_w: u32, out_h: u32, cached: bool) -> Result<Vec<u8>> {
        let fx = out_w as f64 / self.state.width as f64;
        let fy = out_h as f64 / self.state.height as f64;
        let cache = cached.then_some(&self.cache);
        let visible: Vec<&Layer> = self
            .state
            .layers
            .iter()
            .filter(|l| l.visible && l.opacity > 0.0)
            .collect();
        // Resampling (cache misses, scaled layers) runs in parallel across layers.
        let placed: Vec<Option<Placed>> = visible
            .par_iter()
            .map(|l| place(l, fx, fy, out_w, out_h, cache))
            .collect::<Result<_>>()?;
        let placed: Vec<(&Layer, Placed)> = visible
            .into_iter()
            .zip(placed)
            .filter_map(|(l, p)| Some((l, p?)))
            .collect();
        if cached {
            let live: HashSet<usize> = self
                .state
                .layers
                .iter()
                .map(|l| Arc::as_ptr(&l.pixels) as usize)
                .collect();
            self.cache
                .lock()
                .map_err(|_| anyhow!("error interno (caché bloqueada)"))?
                .prune(&live);
        }
        let passes = Self::passes(&placed);
        Ok(blend::composite(out_w, out_h, &passes))
    }

    pub fn render_preview(&self, max_side: u32) -> Result<PreviewImage> {
        if max_side == 0 {
            bail!("el tamaño máximo debe ser positivo");
        }
        let (pw, ph) = self.preview_size(max_side);
        let rgba = self.render(pw, ph, true)?;
        Ok(PreviewImage {
            width: pw,
            height: ph,
            rgba,
        })
    }

    /// Full resolution composite, straight RGBA8.
    pub fn composite_full(&self) -> Result<Raster> {
        let (w, h) = (self.state.width, self.state.height);
        let data = self.render(w, h, false)?;
        Raster::from_rgba(w, h, data)
    }

    pub fn export(&self, format: ExportFormat, quality: u8) -> Result<Vec<u8>> {
        let img = self.composite_full()?;
        encode(&img, format, quality)
    }

    pub fn thumbnail(&self, max_side: u32) -> Result<Vec<u8>> {
        let p = self.render_preview(max_side)?;
        let img = Raster::from_rgba(p.width, p.height, p.rgba)?;
        encode(&img, ExportFormat::Png, 100)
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
            .context("no se pudo codificar el PNG")?;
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
                .context("no se pudo codificar el JPEG")?;
        }
        ExportFormat::Webp => {
            // The image crate only has a lossless WebP encoder; `quality` applies to JPEG only.
            WebPEncoder::new_lossless(Cursor::new(&mut out))
                .write_image(&img.data, w, h, ExtendedColorType::Rgba8)
                .context("no se pudo codificar el WebP")?;
        }
    }
    Ok(out)
}
