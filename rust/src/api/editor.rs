//! Public contract between Flutter (UI) and Rust (engine). Changing a signature
//! requires re-running `flutter_rust_bridge_codegen generate`.

use std::path::Path;

use crate::engine::document::Document;
use crate::engine::raster::Raster;
use crate::engine::{background, model};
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
}

impl Editor {
    /// Decodes PNG, JPEG or WebP bytes (honouring EXIF orientation).
    pub fn open(bytes: Vec<u8>, name: String) -> Result<Editor> {
        Ok(Editor {
            doc: Document::open(&bytes, name)?,
        })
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

    /// Removes the background of the active layer using the model at `model_path`.
    pub fn remove_background(&mut self, model_path: String) -> Result<()> {
        let (id, pixels) = self.doc.active_pixels()?;
        let cut = background::cut_out(&pixels, Path::new(&model_path))?;
        self.doc.replace_pixels(id, cut)
    }
}

pub struct ModelInfo {
    pub name: String,
    pub license: String,
    pub size_bytes: u64,
}

pub struct DownloadProgress {
    pub received: u64,
    pub total: u64,
}

#[frb(sync)]
pub fn background_model() -> ModelInfo {
    ModelInfo {
        name: model::MODEL_NAME.to_string(),
        license: model::MODEL_LICENSE.to_string(),
        size_bytes: model::MODEL_SIZE,
    }
}

/// Path of the installed model inside `dir`, or `None` when not downloaded.
#[frb(sync)]
pub fn background_model_path(dir: String) -> Option<String> {
    model::installed_path(Path::new(&dir)).map(|p| p.to_string_lossy().into_owned())
}

/// Downloads the model once into `dir`, reporting progress.
pub fn download_background_model(
    dir: String,
    progress: StreamSink<DownloadProgress>,
) -> Result<()> {
    model::download(Path::new(&dir), |received, total| {
        // A closed stream (screen left) must not abort the download.
        let _ = progress.add(DownloadProgress { received, total });
    })?;
    Ok(())
}

pub fn delete_background_model(dir: String) -> Result<()> {
    model::delete(Path::new(&dir))
}
