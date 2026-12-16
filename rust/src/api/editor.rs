//! Public contract between Flutter (UI) and Rust (engine). Changing a signature
//! requires re-running `flutter_rust_bridge_codegen generate`.

use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;

use crate::engine::document::Document;
use crate::engine::raster::Raster;
use crate::engine::{ai, background, depth, model, project, segment, upscale};
use crate::frb_generated::StreamSink;
use anyhow::Result;
use flutter_rust_bridge::frb;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BlendMode {
    Normal,
    Multiply,
    Screen,
    Overlay,
    Darken,
    Lighten,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExportFormat {
    Png,
    Jpeg,
    Webp,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LayerKind {
    Image,
    Text,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TextAlignment {
    Left,
    Center,
    Right,
}

/// How a new selection shape combines with the current selection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SelectionMode {
    Replace,
    Add,
    Subtract,
    Intersect,
}

/// A point in document pixels.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Point {
    pub x: f32,
    pub y: f32,
}

/// A rectangle in document pixels.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Clone, PartialEq)]
pub struct TextSpec {
    /// May contain line breaks.
    pub content: String,
    /// Font size in document pixels.
    pub size: f32,
    /// 0xAARRGGBB
    pub color: u32,
    pub bold: bool,
    pub align: TextAlignment,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct BrushSettings {
    /// Diameter in document pixels.
    pub size: f32,
    /// 0 (soft) .. 1 (hard edge)
    pub hardness: f32,
    /// 0 .. 1, applied to the whole stroke (overlapping dabs do not accumulate).
    pub opacity: f32,
    /// 0xAARRGGBB; ignored when erasing.
    pub color: u32,
}

/// Tone curve control point, both axes in 0..1.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CurvePoint {
    pub x: f32,
    pub y: f32,
}

/// Non-destructive per-layer adjustments. Sliders range -100..100, 0 = neutral.
/// An empty curve means identity.
#[derive(Debug, Clone, PartialEq)]
pub struct Adjustments {
    pub brightness: f32,
    pub contrast: f32,
    pub saturation: f32,
    pub curve: Vec<CurvePoint>,
    pub levels: Levels,
    /// Per-colour shifts. Empty means neutral; otherwise exactly 8 entries in the order
    /// red, orange, yellow, green, aqua, blue, purple, magenta.
    pub hsl: Vec<HslShift>,
}

/// Input levels, applied to the three channels. Neutral: black 0, white 1, gamma 1.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Levels {
    pub black: f32,
    pub white: f32,
    /// 0.1..10, values above 1 brighten the midtones.
    pub gamma: f32,
}

/// Each field ranges -100..100, 0 = neutral.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct HslShift {
    pub hue: f32,
    pub saturation: f32,
    pub lightness: f32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RetouchEffect {
    Blur,
    Pixelate,
}

/// A painted path of the given diameter, in document pixels.
#[derive(Debug, Clone, PartialEq)]
pub struct Stroke {
    pub points: Vec<Point>,
    pub size: f32,
}

#[derive(Debug, Clone)]
pub struct LayerInfo {
    pub id: u32,
    pub name: String,
    pub visible: bool,
    /// 0..1
    pub opacity: f32,
    pub blend: BlendMode,
    pub adjustments: Adjustments,
    pub kind: LayerKind,
    /// Top-left corner of the scaled layer, in document pixels.
    pub x: i32,
    pub y: i32,
    /// Unscaled pixel size; on screen the layer covers `width * scale`.
    pub width: u32,
    pub height: u32,
    pub scale: f32,
    /// Present for text layers.
    pub text: Option<TextSpec>,
}

#[derive(Debug, Clone)]
pub struct DocInfo {
    pub width: u32,
    pub height: u32,
    /// Index 0 is the bottom layer.
    pub layers: Vec<LayerInfo>,
    pub active_layer: u32,
    pub can_undo: bool,
    pub can_redo: bool,
    /// Bounds of the current selection, `None` when nothing is selected.
    pub selection: Option<Rect>,
    /// Increases on every change that would alter a saved project.
    pub revision: u32,
}

/// Composited document, straight (non premultiplied) RGBA8.
pub struct PreviewImage {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
}

/// An open document with its layers and undo history.
///
/// Methods with a `commit` flag support slider dragging: calls with `commit = false`
/// update the image without adding history; the following `commit = true` call adds
/// a single undo step that restores the state from before the drag.
#[frb(opaque)]
pub struct Editor {
    doc: Document,
    /// Smart selection: encoder output of the visible image.
    segment: Option<segment::Embedding>,
    /// Depth of a layer's pixels (keyed by layer id and pixel allocation).
    depth: Option<DepthCache>,
    /// A `depth_blur` preview is pending.
    depth_preview: bool,
}

struct DepthCache {
    layer: u32,
    pixels: Arc<Raster>,
    map: depth::DepthMap,
}

impl Editor {
    #[cfg(test)]
    #[frb(ignore)]
    pub(crate) fn doc(&self) -> &Document {
        &self.doc
    }

    fn new(doc: Document) -> Editor {
        Editor {
            doc,
            segment: None,
            depth: None,
            depth_preview: false,
        }
    }

    /// Depth of the given layer pixels, computed once.
    fn depth_of(
        &mut self,
        id: u32,
        pixels: &Arc<Raster>,
        model_path: &str,
    ) -> Result<depth::DepthMap> {
        if let Some(c) = &self.depth {
            if c.layer == id && Arc::ptr_eq(&c.pixels, pixels) {
                return Ok(c.map.clone());
            }
        }
        self.depth = None;
        let map = depth::estimate(pixels, Path::new(model_path))?;
        self.depth = Some(DepthCache {
            layer: id,
            pixels: pixels.clone(),
            map: map.clone(),
        });
        Ok(map)
    }
}

impl Editor {
    /// Decodes PNG, JPEG or WebP bytes (honouring EXIF orientation).
    pub fn open(bytes: Vec<u8>, name: String) -> Result<Editor> {
        Ok(Editor::new(Document::open(&bytes, name)?))
    }

    #[frb(sync)]
    pub fn info(&self) -> DocInfo {
        self.doc.info()
    }

    /// Adds an image as a new top layer, centred on the canvas, and activates it.
    pub fn add_layer(&mut self, bytes: Vec<u8>, name: String) -> Result<()> {
        let raster = Raster::decode(&bytes)?;
        self.doc.add_layer(raster, name)
    }

    pub fn duplicate_layer(&mut self, id: u32) -> Result<()> {
        self.doc.duplicate_layer(id)
    }

    /// Fails when it is the only layer.
    pub fn remove_layer(&mut self, id: u32) -> Result<()> {
        self.doc.remove_layer(id)
    }

    pub fn move_layer(&mut self, id: u32, to_index: u32) -> Result<()> {
        self.doc.move_layer(id, to_index)
    }

    pub fn set_active(&mut self, id: u32) -> Result<()> {
        self.doc.set_active(id)
    }

    pub fn set_visible(&mut self, id: u32, visible: bool) -> Result<()> {
        self.doc.set_visible(id, visible)
    }

    pub fn set_blend(&mut self, id: u32, blend: BlendMode) -> Result<()> {
        self.doc.set_blend(id, blend)
    }

    pub fn set_opacity(&mut self, id: u32, opacity: f32, commit: bool) -> Result<()> {
        self.doc.set_opacity(id, opacity, commit)
    }

    pub fn set_adjustments(
        &mut self,
        id: u32,
        adjustments: Adjustments,
        commit: bool,
    ) -> Result<()> {
        self.doc.set_adjustments(id, adjustments, commit)
    }

    /// Rotates the whole document by 90 degrees.
    pub fn rotate90(&mut self, clockwise: bool) -> Result<()> {
        self.doc.rotate90(clockwise)
    }

    /// Mirrors the whole document.
    pub fn flip(&mut self, horizontal: bool) -> Result<()> {
        self.doc.flip(horizontal)
    }

    /// Crops the canvas; coordinates in document pixels.
    pub fn crop(&mut self, x: u32, y: u32, width: u32, height: u32) -> Result<()> {
        self.doc.crop(x, y, width, height)
    }

    pub fn undo(&mut self) -> Result<()> {
        self.doc.undo()
    }

    pub fn redo(&mut self) -> Result<()> {
        self.doc.redo()
    }

    /// Composite scaled so that its longest side is at most `max_side`.
    pub fn render_preview(&self, max_side: u32) -> Result<PreviewImage> {
        self.doc.render_preview(max_side)
    }

    /// Encodes the full resolution composite. `quality` (1..100) applies to JPEG.
    pub fn export(&self, format: ExportFormat, quality: u8) -> Result<Vec<u8>> {
        self.doc.export(format, quality)
    }

    // ----- Layer placement (all coordinates in document pixels) -----

    pub fn set_layer_position(&mut self, id: u32, x: i32, y: i32, commit: bool) -> Result<()> {
        self.doc.set_layer_position(id, x, y, commit)
    }

    /// Scales around the layer centre. `scale` is clamped to 0.05..20.
    pub fn set_layer_scale(&mut self, id: u32, scale: f32, commit: bool) -> Result<()> {
        self.doc.set_layer_scale(id, scale, commit)
    }

    /// Adds a transparent canvas-sized image layer on top and activates it.
    pub fn add_empty_layer(&mut self) -> Result<()> {
        self.doc.add_empty_layer()
    }

    // ----- Text -----

    /// Adds a text layer centred on the canvas and activates it.
    pub fn add_text_layer(&mut self, spec: TextSpec) -> Result<()> {
        self.doc.add_text_layer(spec)
    }

    /// Re-renders a text layer, keeping its centre.
    pub fn set_text(&mut self, id: u32, spec: TextSpec, commit: bool) -> Result<()> {
        self.doc.set_text(id, spec, commit)
    }

    // ----- Selection (not part of undo history; cleared by rotate, flip and crop) -----

    pub fn select_rect(&mut self, rect: Rect, mode: SelectionMode) -> Result<()> {
        self.doc.select_rect(rect, mode)
    }

    /// Ellipse inscribed in `rect`.
    pub fn select_ellipse(&mut self, rect: Rect, mode: SelectionMode) -> Result<()> {
        self.doc.select_ellipse(rect, mode)
    }

    /// Closed polygon, used for the lasso.
    pub fn select_polygon(&mut self, points: Vec<Point>, mode: SelectionMode) -> Result<()> {
        self.doc.select_polygon(&points, mode)
    }

    /// Magic wand over the composite starting at (`x`, `y`).
    pub fn select_wand(
        &mut self,
        x: i32,
        y: i32,
        tolerance: u8,
        contiguous: bool,
        mode: SelectionMode,
    ) -> Result<()> {
        self.doc.select_wand(x, y, tolerance, contiguous, mode)
    }

    pub fn select_all(&mut self) -> Result<()> {
        self.doc.select_all()
    }

    pub fn invert_selection(&mut self) -> Result<()> {
        self.doc.invert_selection()
    }

    pub fn feather_selection(&mut self, radius: f32) -> Result<()> {
        self.doc.feather_selection(radius)
    }

    pub fn deselect(&mut self) -> Result<()> {
        self.doc.deselect()
    }

    /// Selection coverage for drawing an overlay: white RGB, alpha = coverage,
    /// scaled like `render_preview`. `None` when nothing is selected.
    pub fn selection_mask(&self, max_side: u32) -> Result<Option<PreviewImage>> {
        self.doc.selection_mask(max_side)
    }

    /// Makes the selected pixels of the active image layer transparent.
    pub fn delete_selection(&mut self) -> Result<()> {
        self.doc.delete_selection()
    }

    /// Copies the selected pixels of the active layer into a new layer on top.
    pub fn copy_selection_to_layer(&mut self) -> Result<()> {
        self.doc.copy_selection_to_layer()
    }

    // ----- Painting -----

    /// Paints (or erases) one stroke on the active image layer, limited to the
    /// selection when there is one. One undo step per call. Fails on text layers.
    pub fn paint_stroke(
        &mut self,
        points: Vec<Point>,
        brush: BrushSettings,
        erase: bool,
    ) -> Result<()> {
        self.doc.paint_stroke(&points, &brush, erase)
    }

    // ----- Retouch (image layers only, limited to the selection, one undo step per call) -----

    /// Clone stamp: every painted pixel is copied from the position offset by
    /// (`source_dx`, `source_dy`) in the layer as it was before the stroke.
    pub fn clone_stroke(
        &mut self,
        points: Vec<Point>,
        brush: BrushSettings,
        source_dx: f32,
        source_dy: f32,
    ) -> Result<()> {
        self.doc.clone_stroke(&points, &brush, source_dx, source_dy)
    }

    /// Healing brush: like `clone_stroke`, but blends the copied texture with the
    /// colour and light of the destination.
    pub fn heal_stroke(
        &mut self,
        points: Vec<Point>,
        brush: BrushSettings,
        source_dx: f32,
        source_dy: f32,
    ) -> Result<()> {
        self.doc.heal_stroke(&points, &brush, source_dx, source_dy)
    }

    /// Paints blur or pixelation. `strength` is 0..1.
    pub fn effect_stroke(
        &mut self,
        points: Vec<Point>,
        brush: BrushSettings,
        effect: RetouchEffect,
        strength: f32,
    ) -> Result<()> {
        self.doc.effect_stroke(&points, &brush, effect, strength)
    }

    /// Blurs or pixelates the selected area of the active layer.
    pub fn apply_effect_to_selection(
        &mut self,
        effect: RetouchEffect,
        strength: f32,
    ) -> Result<()> {
        self.doc.apply_effect_to_selection(effect, strength)
    }

    /// 256 luminance bins of the layer's source pixels (before adjustments).
    pub fn histogram(&self, id: u32) -> Result<Vec<u32>> {
        self.doc.histogram(id)
    }

    // ----- Projects -----

    /// Serialises the whole document (layers, pixels, text, adjustments).
    /// Undo history and selection are not saved.
    pub fn save_project(&self) -> Result<Vec<u8>> {
        self.doc.save_project()
    }

    pub fn open_project(bytes: Vec<u8>) -> Result<Editor> {
        Ok(Editor::new(Document::open_project(&bytes)?))
    }

    /// Small PNG of the composite for project lists.
    pub fn thumbnail(&self, max_side: u32) -> Result<Vec<u8>> {
        self.doc.thumbnail(max_side)
    }

    // ----- AI -----

    /// Magic eraser: fills the area covered by `strokes` (or, when `strokes` is empty,
    /// the current selection) of the active image layer with plausible background.
    pub fn erase_with_ai(&mut self, strokes: Vec<Stroke>, model_path: String) -> Result<()> {
        self.doc.erase_with_ai(&strokes, Path::new(&model_path))
    }

    /// Removes the background of the active image layer using the model at `model_path`.
    pub fn remove_background(&mut self, model_path: String) -> Result<()> {
        let (id, pixels) = self.doc.active_image_pixels()?;
        let cut = background::cut_out(&pixels, Path::new(&model_path))?;
        self.doc.replace_pixels(id, cut)
    }

    /// Smart selection: selects the object indicated by `points` (document coordinates) on the
    /// visible image and replaces the current selection with it. The UI sends every point of the
    /// session on each call. `model_path` is `ai_model_path(AiKind::Segment, ..)`.
    pub fn smart_select(&mut self, points: Vec<SmartPoint>, model_path: String) -> Result<()> {
        let (w, h) = self.doc.size();
        let rgba = self.doc.render_stretched(1024, 1024)?;
        let rgb = segment::to_rgb(&rgba);
        drop(rgba);
        let mask = segment::select(
            &rgb,
            &mut self.segment,
            &points,
            w,
            h,
            Path::new(&model_path),
        )?;
        self.doc.set_selection_mask(mask);
        Ok(())
    }

    /// Upscales the whole document (canvas and every layer) by `factor` (2 or 4) as one undo
    /// step. Fails with a readable message when the result would exceed the size limits.
    pub fn upscale(&mut self, factor: u32, model_path: String) -> Result<()> {
        ai::begin_long();
        let result = self.upscale_inner(factor, &model_path);
        ai::set_progress(1.0);
        result
    }

    /// Portrait mode on the active image layer: blurs according to the depth distance from
    /// `focus` (document coordinates; `None` focuses the nearest subject). `strength` 0..1.
    /// `commit: false` previews without history; `commit: true` adds one undo step. The depth
    /// map is computed once and reused while only `strength` or `focus` change.
    pub fn depth_blur(
        &mut self,
        strength: f32,
        focus: Option<Point>,
        commit: bool,
        model_path: String,
    ) -> Result<()> {
        let (id, _) = self.doc.active_image_pixels()?;
        if !strength.is_finite() || focus.is_some_and(|p| !(p.x.is_finite() && p.y.is_finite())) {
            anyhow::bail!("valor no válido para el desenfoque");
        }
        // The source is the layer as it was before the preview.
        let source = self.doc.reference_pixels(id)?;
        let map = self.depth_of(id, &source, &model_path)?;
        let focus = match focus {
            Some(p) => {
                let (x, y, scale) = self.doc.layer_placement(id)?;
                Some(((p.x - x as f32) / scale, (p.y - y as f32) / scale))
            }
            None => None,
        };
        let result = if strength <= 0.0 {
            source.clone()
        } else {
            Arc::new(depth::blur(&source, &map, strength, focus)?)
        };
        self.doc.set_pixels_continuous(id, result, commit)?;
        self.depth_preview = !commit;
        Ok(())
    }

    /// Drops an uncommitted `depth_blur` preview. No-op when there is none.
    pub fn cancel_depth_blur(&mut self) -> Result<()> {
        if std::mem::take(&mut self.depth_preview) {
            self.doc.cancel_pending();
        }
        Ok(())
    }

    /// Adds the depth map of the active image layer as a new greyscale layer (white = near).
    pub fn add_depth_layer(&mut self, model_path: String) -> Result<()> {
        let (id, pixels) = self.doc.active_image_pixels()?;
        let map = self.depth_of(id, &pixels, &model_path)?;
        let raster = depth::depth_raster(&map, pixels.width, pixels.height);
        self.doc
            .add_layer_over(id, raster, "Profundidad".to_string())
    }

    fn upscale_inner(&mut self, factor: u32, model_path: &str) -> Result<()> {
        if factor != 2 && factor != 4 {
            anyhow::bail!("solo se puede ampliar x2 o x4");
        }
        let model_path = Path::new(model_path);
        if !model_path.is_file() {
            anyhow::bail!("no se encuentra el modelo de ampliación; descárgalo de nuevo");
        }
        let (w, h) = self.doc.size();
        let layers = self.doc.image_layers();
        let f = factor as u64;
        let too_big = |w: u32, h: u32| {
            let (w, h) = (w as u64 * f, h as u64 * f);
            w > project::MAX_DIM as u64 || h > project::MAX_DIM as u64 || w * h > UPSCALE_MAX_PIXELS
        };
        let total_bytes: u64 = layers
            .iter()
            .map(|(_, p)| p.width as u64 * p.height as u64 * 4 * f * f)
            .sum();
        if too_big(w, h)
            || layers.iter().any(|(_, p)| too_big(p.width, p.height))
            || total_bytes > project::MAX_TOTAL_BYTES
        {
            if factor == 4 {
                anyhow::bail!(
                    "la imagen ampliada x4 sería demasiado grande; recórtala o prueba con x2"
                );
            }
            anyhow::bail!("la imagen ampliada x2 sería demasiado grande; recórtala primero");
        }
        let total: usize = layers
            .iter()
            .map(|(_, p)| upscale::tiles(p.width, p.height))
            .sum::<usize>()
            .max(1);
        let mut done = 0usize;
        let mut new = HashMap::new();
        for (id, pixels) in &layers {
            let mut tick = || {
                ai::check_cancel()?;
                ai::set_progress(done as f32 / total as f32);
                done += 1;
                Ok(())
            };
            let big = upscale::upscale(pixels, factor, model_path, &mut tick)?;
            new.insert(*id, Arc::new(big));
        }
        ai::check_cancel()?;
        self.doc.apply_upscale(factor, &new)
    }
}

/// Largest upscaled canvas or layer, in pixels (phones have less memory).
#[cfg(target_os = "android")]
const UPSCALE_MAX_PIXELS: u64 = 64 << 20;
#[cfg(not(target_os = "android"))]
const UPSCALE_MAX_PIXELS: u64 = project::MAX_PIXELS;

pub struct ModelInfo {
    pub name: String,
    pub license: String,
    pub size_bytes: u64,
}

pub struct DownloadProgress {
    pub received: u64,
    pub total: u64,
}

fn model_info(spec: &model::ModelSpec) -> ModelInfo {
    ModelInfo {
        name: spec.name.to_string(),
        license: spec.license.to_string(),
        size_bytes: spec.size(),
    }
}

fn model_path(spec: &model::ModelSpec, dir: &str) -> Option<String> {
    model::installed_path(spec, Path::new(dir)).map(|p| p.to_string_lossy().into_owned())
}

fn download_model(
    spec: &model::ModelSpec,
    dir: &str,
    progress: StreamSink<DownloadProgress>,
) -> Result<()> {
    model::download(spec, Path::new(dir), |received, total| {
        // A closed stream (screen left) must not abort the download.
        let _ = progress.add(DownloadProgress { received, total });
    })?;
    Ok(())
}

/// Every downloadable model.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AiKind {
    Background,
    Eraser,
    Segment,
    Upscale,
    Depth,
}

/// A click for the smart selection, in document coordinates. `include: false` marks a part that
/// must stay out of the selection.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct SmartPoint {
    pub x: f32,
    pub y: f32,
    pub include: bool,
}

/// Name, licence and total download size (all files of the model).
#[frb(sync)]
pub fn ai_model(kind: AiKind) -> ModelInfo {
    model_info(spec(kind))
}

fn spec(kind: AiKind) -> &'static model::ModelSpec {
    match kind {
        AiKind::Background => &model::BACKGROUND,
        AiKind::Eraser => &model::ERASER,
        AiKind::Segment => &model::SEGMENT,
        AiKind::Upscale => &model::UPSCALE,
        AiKind::Depth => &model::DEPTH,
    }
}

/// Path of the installed model inside `dir` (its main file when it has several), or `None`
/// when it is missing or incomplete.
#[frb(sync)]
pub fn ai_model_path(kind: AiKind, dir: String) -> Option<String> {
    model_path(spec(kind), &dir)
}

/// Downloads the model once into `dir`, reporting progress over all its files.
pub fn download_ai_model(
    kind: AiKind,
    dir: String,
    progress: StreamSink<DownloadProgress>,
) -> Result<()> {
    download_model(spec(kind), &dir, progress)
}

pub fn delete_ai_model(kind: AiKind, dir: String) -> Result<()> {
    model::delete(spec(kind), Path::new(&dir))
}

/// Progress (0..1) of the running long AI operation (upscale), readable while it runs.
#[frb(sync)]
pub fn ai_progress() -> f32 {
    ai::progress()
}

/// Asks the running long AI operation to stop. It then returns an error and leaves the
/// document unchanged.
#[frb(sync)]
pub fn ai_cancel() {
    ai::request_cancel()
}
