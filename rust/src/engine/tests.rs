use std::sync::Arc;
use std::time::Instant;

use super::adjust::{self, Compiled};
use super::blend::blend_channel;
use super::document::{Document, MAX_UNDO_STEPS};
use super::raster::Raster;
use crate::api::editor::{Adjustments, BlendMode, CurvePoint, Editor, ExportFormat};

fn solid(w: u32, h: u32, c: [u8; 4]) -> Raster {
    Raster::from_rgba(w, h, c.repeat((w * h) as usize)).unwrap()
}

/// Pixel (x, y) = (x*40, y*40, x+y*10, 255): every pixel is unique and identifies its origin.
fn coords(w: u32, h: u32) -> Raster {
    let mut data = Vec::new();
    for y in 0..h {
        for x in 0..w {
            data.extend_from_slice(&[(x * 40) as u8, (y * 40) as u8, (x + y * 10) as u8, 255]);
        }
    }
    Raster::from_rgba(w, h, data).unwrap()
}

fn px(r: &Raster, x: u32, y: u32) -> [u8; 4] {
    let i = ((y * r.width + x) * 4) as usize;
    r.data[i..i + 4].try_into().unwrap()
}

fn two_layers(bottom: [u8; 4], top: [u8; 4]) -> (Document, u32) {
    let mut doc = Document::from_raster(solid(2, 2, bottom), "bottom".into());
    doc.add_layer(solid(2, 2, top), "top".into()).unwrap();
    let top_id = doc.state().active;
    (doc, top_id)
}

fn close(a: [u8; 4], b: [u8; 4], tol: i32) -> bool {
    a.iter()
        .zip(b.iter())
        .all(|(x, y)| (*x as i32 - *y as i32).abs() <= tol)
}

fn neutral() -> Adjustments {
    adjust::neutral()
}

// ---- blending --------------------------------------------------------------------------------

#[test]
fn blend_modes_opaque() {
    let bottom = [200, 100, 50, 255];
    let top = [100, 150, 250, 255];
    let f = |v: u8| v as f32 / 255.0;
    let expected = |func: &dyn Fn(f32, f32) -> f32| -> [u8; 4] {
        let mut out = [0u8; 4];
        for c in 0..3 {
            out[c] = (func(f(bottom[c]), f(top[c])) * 255.0).round() as u8;
        }
        out[3] = 255;
        out
    };
    type Func = Box<dyn Fn(f32, f32) -> f32>;
    let cases: Vec<(BlendMode, Func)> = vec![
        (BlendMode::Normal, Box::new(|_, s| s)),
        (BlendMode::Multiply, Box::new(|b, s| b * s)),
        (
            BlendMode::Screen,
            Box::new(|b, s| 1.0 - (1.0 - b) * (1.0 - s)),
        ),
        (
            BlendMode::Overlay,
            Box::new(|b, s| {
                if b < 0.5 {
                    2.0 * b * s
                } else {
                    1.0 - 2.0 * (1.0 - b) * (1.0 - s)
                }
            }),
        ),
        (BlendMode::Darken, Box::new(|b: f32, s: f32| b.min(s))),
        (BlendMode::Lighten, Box::new(|b: f32, s: f32| b.max(s))),
    ];
    for (mode, func) in cases {
        let (mut doc, top_id) = two_layers(bottom, top);
        doc.set_blend(top_id, mode).unwrap();
        let out = doc.composite_full();
        let want = expected(func.as_ref());
        assert!(
            close(px(&out, 1, 1), want, 1),
            "{mode:?}: got {:?} want {want:?}",
            px(&out, 1, 1)
        );
    }
}

#[test]
fn opacity_and_alpha_compositing() {
    // 50% opacity normal: halfway between both colours.
    let (mut doc, top_id) = two_layers([0, 0, 0, 255], [255, 255, 255, 255]);
    doc.set_opacity(top_id, 0.5, true).unwrap();
    assert!(close(
        px(&doc.composite_full(), 0, 0),
        [128, 128, 128, 255],
        1
    ));

    // Semi transparent over semi transparent: alpha = as + ab(1 - as), colour weighted.
    let (doc, _) = two_layers([255, 0, 0, 128], [0, 0, 255, 128]);
    let out = px(&doc.composite_full(), 0, 0);
    let (sa, ba) = (128.0 / 255.0, 128.0 / 255.0);
    let a = sa + ba * (1.0 - sa);
    let red = (ba * (1.0 - sa)) / a;
    let blue = sa / a;
    assert!(
        close(
            out,
            [
                (red * 255.0f32).round() as u8,
                0,
                (blue * 255.0f32).round() as u8,
                (a * 255.0f32).round() as u8
            ],
            1
        ),
        "{out:?}"
    );

    // Multiply over a transparent backdrop behaves like normal (B only applies where both exist).
    let (mut doc, top_id) = two_layers([0, 0, 0, 0], [10, 20, 30, 255]);
    doc.set_blend(top_id, BlendMode::Multiply).unwrap();
    assert_eq!(px(&doc.composite_full(), 0, 0), [10, 20, 30, 255]);

    // Hidden layers do not contribute.
    let (mut doc, top_id) = two_layers([1, 2, 3, 255], [200, 200, 200, 255]);
    doc.set_visible(top_id, false).unwrap();
    assert_eq!(px(&doc.composite_full(), 0, 0), [1, 2, 3, 255]);
}

#[test]
fn blend_channel_identities() {
    for i in 0..=10 {
        let v = i as f32 / 10.0;
        assert!((blend_channel(BlendMode::Multiply, v, 1.0) - v).abs() < 1e-6);
        assert!((blend_channel(BlendMode::Screen, v, 0.0) - v).abs() < 1e-6);
        assert!((blend_channel(BlendMode::Overlay, 0.5, v) - v).abs() < 1e-6);
    }
}

// ---- adjustments -----------------------------------------------------------------------------

#[test]
fn neutral_adjustments_are_exact() {
    let c = Compiled::new(&neutral());
    for i in 0..=255u8 {
        assert_eq!((c.lut[i as usize] * 255.0).round() as u8, i);
    }
    assert!(c.saturation.is_none());
}

#[test]
fn brightness_contrast_saturation_curve() {
    let adj = |b: f32, c: f32, s: f32, curve: Vec<CurvePoint>| {
        Compiled::new(&Adjustments {
            brightness: b,
            contrast: c,
            saturation: s,
            curve,
        })
    };
    let to8 = |v: f32| (v * 255.0).round() as i32;

    let bright = adj(100.0, 0.0, 0.0, vec![]);
    assert_eq!(to8(bright.lut[0]), 128);
    assert_eq!(to8(bright.lut[200]), 255);
    let dark = adj(-50.0, 0.0, 0.0, vec![]);
    assert_eq!(to8(dark.lut[128]), 64);

    let flat = adj(0.0, -100.0, 0.0, vec![]);
    assert!((0..256).all(|i| to8(flat.lut[i]) == 128));
    let strong = adj(0.0, 100.0, 0.0, vec![]);
    assert_eq!(to8(strong.lut[90]), 0);
    assert_eq!(to8(strong.lut[160]), 255);

    let grey = adj(0.0, 0.0, -100.0, vec![]);
    let [r, g, b] = grey.apply(255, 0, 0);
    assert!((r - g).abs() < 1e-6 && (g - b).abs() < 1e-6 && (r - 0.2126).abs() < 1e-3);

    let invert = adj(
        0.0,
        0.0,
        0.0,
        vec![CurvePoint { x: 0.0, y: 1.0 }, CurvePoint { x: 1.0, y: 0.0 }],
    );
    assert!((0..256).all(|i| to8(invert.lut[i]) == 255 - i as i32));

    // One point: end points are implied, and the spline stays monotone.
    let lift = adj(0.0, 0.0, 0.0, vec![CurvePoint { x: 0.25, y: 0.5 }]);
    assert_eq!(to8(lift.lut[0]), 0);
    assert_eq!(to8(lift.lut[255]), 255);
    assert!((to8(lift.lut[64]) - 128).abs() <= 1);
    assert!(lift.lut.windows(2).all(|w| w[1] >= w[0]));
}

#[test]
fn adjustments_are_non_destructive() {
    let mut doc = Document::from_raster(coords(4, 3), "img".into());
    let id = doc.state().active;
    let original = doc.state().layers[0].pixels.clone();
    let before = doc.composite_full();
    let strong = Adjustments {
        brightness: 40.0,
        contrast: 30.0,
        saturation: -60.0,
        curve: vec![CurvePoint { x: 0.5, y: 0.7 }],
    };
    doc.set_adjustments(id, strong, true).unwrap();
    assert_ne!(doc.composite_full(), before);
    assert!(
        Arc::ptr_eq(&doc.state().layers[0].pixels, &original),
        "pixels must not be rewritten"
    );
    doc.set_adjustments(id, neutral(), true).unwrap();
    assert_eq!(doc.composite_full(), before);
    // Out of range values are clamped, NaN ignored.
    doc.set_adjustments(
        id,
        Adjustments {
            brightness: 500.0,
            contrast: f32::NAN,
            saturation: -300.0,
            curve: vec![],
        },
        true,
    )
    .unwrap();
    let a = &doc.info().layers[0].adjustments;
    assert_eq!(
        (a.brightness, a.contrast, a.saturation),
        (100.0, 0.0, -100.0)
    );
}

// ---- geometry --------------------------------------------------------------------------------

#[test]
fn rotate_flip_crop() {
    let src = coords(3, 2);
    let cw = src.rotate90(true);
    assert_eq!((cw.width, cw.height), (2, 3));
    // Clockwise: the bottom-left pixel becomes top-left, top-left becomes top-right.
    assert_eq!(px(&cw, 0, 0), px(&src, 0, 1));
    assert_eq!(px(&cw, 1, 0), px(&src, 0, 0));
    assert_eq!(px(&cw, 1, 2), px(&src, 2, 0));
    let ccw = src.rotate90(false);
    assert_eq!(px(&ccw, 0, 0), px(&src, 2, 0));
    assert_eq!(cw.rotate90(false), src);
    assert_eq!(cw.rotate90(true).rotate90(true).rotate90(true), src);

    let fh = src.flip(true);
    assert_eq!(px(&fh, 0, 0), px(&src, 2, 0));
    assert_eq!(px(&fh, 2, 1), px(&src, 0, 1));
    let fv = src.flip(false);
    assert_eq!(px(&fv, 1, 0), px(&src, 1, 1));
    assert_eq!(fh.flip(true), src);

    let c = coords(5, 4).crop(1, 2, 3, 2);
    assert_eq!((c.width, c.height), (3, 2));
    assert_eq!(px(&c, 0, 0), px(&coords(5, 4), 1, 2));
    assert_eq!(px(&c, 2, 1), px(&coords(5, 4), 3, 3));
}

#[test]
fn document_geometry_applies_to_all_layers_and_undoes() {
    let mut doc = Document::from_raster(coords(6, 4), "a".into());
    doc.add_layer(solid(2, 2, [9, 9, 9, 255]), "small".into())
        .unwrap();
    // Small layer is centred on the canvas.
    let small = doc.state().layers[1].pixels.clone();
    assert_eq!((small.width, small.height), (6, 4));
    assert_eq!(px(&small, 2, 1), [9, 9, 9, 255]);
    assert_eq!(px(&small, 3, 2), [9, 9, 9, 255]);
    assert_eq!(px(&small, 1, 1)[3], 0);

    doc.rotate90(true).unwrap();
    assert_eq!((doc.info().width, doc.info().height), (4, 6));
    assert!(doc
        .state()
        .layers
        .iter()
        .all(|l| l.pixels.width == 4 && l.pixels.height == 6));
    doc.flip(true).unwrap();
    doc.crop(1, 1, 2, 10).unwrap(); // clipped to the canvas
    assert_eq!((doc.info().width, doc.info().height), (2, 5));
    assert!(doc.crop(10, 10, 5, 5).is_err());

    doc.undo().unwrap();
    doc.undo().unwrap();
    doc.undo().unwrap();
    assert_eq!((doc.info().width, doc.info().height), (6, 4));
    assert_eq!(*doc.state().layers[0].pixels, coords(6, 4));
}

#[test]
fn exif_orientation_is_applied() {
    use image::ImageEncoder;
    // Big endian TIFF with one IFD entry: Orientation (0x0112) = 6 (rotate 90 CW).
    let exif: Vec<u8> = vec![
        b'M', b'M', 0, 42, 0, 0, 0, 8, // header, IFD at 8
        0, 1, // one entry
        0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, 6, 0, 0, // tag, SHORT, count 1, value 6
        0, 0, 0, 0, // no next IFD
    ];
    let src = coords(4, 2);
    let rgb: Vec<u8> = src
        .data
        .chunks(4)
        .flat_map(|p| [p[0], p[1], p[2]])
        .collect();
    let mut jpeg = Vec::new();
    let mut enc = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpeg, 95);
    enc.set_exif_metadata(exif).unwrap();
    enc.write_image(&rgb, 4, 2, image::ExtendedColorType::Rgb8)
        .unwrap();
    let decoded = Raster::decode(&jpeg).unwrap();
    assert_eq!((decoded.width, decoded.height), (2, 4));

    assert!(Raster::decode(b"not an image").is_err());
}

// ---- history ---------------------------------------------------------------------------------

#[test]
fn drag_commits_a_single_step() {
    let (mut doc, top) = two_layers([0, 0, 0, 255], [255, 255, 255, 255]);
    let base = doc.undo_len();
    for v in [0.9, 0.8, 0.7] {
        doc.set_opacity(top, v, false).unwrap();
    }
    assert!(doc.info().can_undo);
    doc.set_opacity(top, 0.6, true).unwrap();
    assert_eq!(doc.undo_len(), base + 1);
    assert_eq!(doc.info().layers[1].opacity, 0.6);
    doc.undo().unwrap();
    assert_eq!(doc.info().layers[1].opacity, 1.0);
    assert!(doc.info().can_redo);
    doc.redo().unwrap();
    assert_eq!(doc.info().layers[1].opacity, 0.6);

    // A commit without a preceding drag is one step too; an unchanged commit is none.
    doc.set_opacity(top, 0.3, true).unwrap();
    assert_eq!(doc.undo_len(), base + 2);
    doc.set_opacity(top, 0.3, true).unwrap();
    assert_eq!(doc.undo_len(), base + 2);

    // Undo in the middle of a drag returns to the state before the drag.
    doc.set_adjustments(
        top,
        Adjustments {
            brightness: 10.0,
            ..neutral()
        },
        false,
    )
    .unwrap();
    doc.set_adjustments(
        top,
        Adjustments {
            brightness: 20.0,
            ..neutral()
        },
        false,
    )
    .unwrap();
    doc.undo().unwrap();
    assert_eq!(doc.info().layers[1].adjustments.brightness, 0.0);
    assert_eq!(doc.info().layers[1].opacity, 0.3);

    // A new edit clears redo.
    doc.set_visible(top, false).unwrap();
    assert!(!doc.info().can_redo);
}

#[test]
fn layer_operations_and_history() {
    let mut doc = Document::from_raster(solid(2, 2, [1, 1, 1, 255]), "base".into());
    let base = doc.state().active;
    assert!(
        doc.remove_layer(base).is_err(),
        "the only layer cannot be removed"
    );
    doc.add_layer(solid(2, 2, [2, 2, 2, 255]), "two".into())
        .unwrap();
    let two = doc.state().active;
    doc.duplicate_layer(two).unwrap();
    let info = doc.info();
    assert_eq!(info.layers.len(), 3);
    assert_eq!(info.layers[2].name, "two copy");
    assert_eq!(info.active_layer, info.layers[2].id);
    // Duplicates share pixels.
    assert!(Arc::ptr_eq(
        &doc.state().layers[1].pixels,
        &doc.state().layers[2].pixels
    ));

    doc.move_layer(two, 0).unwrap();
    assert_eq!(doc.info().layers[0].id, two);
    doc.move_layer(two, 99).unwrap();
    assert_eq!(doc.info().layers[2].id, two);

    let steps = doc.undo_len();
    doc.set_active(base).unwrap();
    assert_eq!(doc.undo_len(), steps, "selection is not an undo step");
    assert!(doc.set_active(999).is_err());
    assert!(doc.set_opacity(999, 0.5, true).is_err());

    doc.remove_layer(two).unwrap();
    assert_eq!(doc.info().layers.len(), 2);
    doc.undo().unwrap();
    assert_eq!(doc.info().layers.len(), 3);
    doc.redo().unwrap();
    assert_eq!(doc.info().layers.len(), 2);
    // Undo with nothing left is a no-op.
    for _ in 0..20 {
        doc.undo().unwrap();
    }
    assert_eq!(doc.info().layers.len(), 1);
    assert!(!doc.info().can_undo);
}

#[test]
fn history_is_bounded_and_shares_pixels() {
    let mut doc = Document::from_raster(coords(64, 64), "a".into());
    let id = doc.state().active;
    let pixels = doc.state().layers[0].pixels.clone();
    for i in 0..(MAX_UNDO_STEPS + 20) {
        doc.set_opacity(id, (i % 10) as f32 / 10.0 + 0.05, true)
            .unwrap();
    }
    assert_eq!(doc.undo_len(), MAX_UNDO_STEPS);
    // Parameter edits never copy pixels: history + current = one allocation (+ our handle).
    assert_eq!(Arc::strong_count(&pixels), MAX_UNDO_STEPS + 2);
}

// ---- preview and export ----------------------------------------------------------------------

#[test]
fn preview_scales_and_matches_full_render() {
    let mut doc = Document::from_raster(coords(40, 20), "a".into());
    let p = doc.render_preview(10).unwrap();
    assert_eq!((p.width, p.height), (10, 5));
    assert_eq!(p.rgba.len(), 10 * 5 * 4);
    let full = doc.render_preview(1000).unwrap();
    assert_eq!((full.width, full.height), (40, 20), "never upscaled");
    assert_eq!(full.rgba, doc.composite_full().data);
    assert!(doc.render_preview(0).is_err());

    // Adjusting after a cached preview is reflected immediately.
    let id = doc.state().active;
    doc.set_adjustments(
        id,
        Adjustments {
            curve: vec![CurvePoint { x: 0.0, y: 0.0 }, CurvePoint { x: 1.0, y: 0.0 }],
            ..neutral()
        },
        false,
    )
    .unwrap();
    let p2 = doc.render_preview(10).unwrap();
    assert!(p2
        .rgba
        .chunks(4)
        .all(|c| c[0] == 0 && c[1] == 0 && c[2] == 0));
}

#[test]
fn export_round_trip() {
    let mut doc = Document::from_raster(coords(17, 9), "a".into());
    doc.add_layer(solid(5, 5, [255, 0, 0, 128]), "red".into())
        .unwrap();
    let composite = doc.composite_full();

    for format in [ExportFormat::Png, ExportFormat::Webp] {
        let bytes = doc.export(format, 90).unwrap();
        let back = image::load_from_memory(&bytes).unwrap().into_rgba8();
        assert_eq!(back.dimensions(), (17, 9));
        assert_eq!(
            back.into_raw(),
            composite.data,
            "{format:?} must be lossless"
        );
    }

    let jpeg = doc.export(ExportFormat::Jpeg, 95).unwrap();
    assert_eq!(&jpeg[..2], &[0xFF, 0xD8]);
    let back = Raster::decode(&jpeg).unwrap();
    assert_eq!((back.width, back.height), (17, 9));
    assert!(close(px(&back, 0, 0), px(&composite, 0, 0), 12));

    // Transparent areas become white in JPEG.
    let empty = Document::from_raster(solid(8, 8, [0, 0, 0, 0]), "t".into());
    let back = Raster::decode(&empty.export(ExportFormat::Jpeg, 80).unwrap()).unwrap();
    assert!(close(px(&back, 4, 4), [255, 255, 255, 255], 2));
}

#[test]
fn api_editor_end_to_end() {
    let mut png = Vec::new();
    image::RgbaImage::from_raw(8, 6, coords(8, 6).data)
        .unwrap()
        .write_to(&mut std::io::Cursor::new(&mut png), image::ImageFormat::Png)
        .unwrap();
    let mut ed = Editor::open(png.clone(), "photo".into()).unwrap();
    let info = ed.info();
    assert_eq!((info.width, info.height, info.layers.len()), (8, 6, 1));
    assert!(!info.can_undo && !info.can_redo);
    ed.add_layer(png, "copy".into()).unwrap();
    ed.rotate90(true).unwrap();
    let p = ed.render_preview(4).unwrap();
    assert_eq!((p.width, p.height), (3, 4));
    let out = ed.export(ExportFormat::Png, 100).unwrap();
    let reopened = Editor::open(out, "re".into()).unwrap();
    assert_eq!((reopened.info().width, reopened.info().height), (6, 8));
    assert!(Editor::open(vec![1, 2, 3], "bad".into()).is_err());
}

/// Synthetic 12 MP photo-like layer (smooth gradients plus noise, fully opaque).
fn photo(w: u32, h: u32) -> Raster {
    let mut data = vec![0u8; (w * h * 4) as usize];
    use rayon::prelude::*;
    data.par_chunks_mut((w * 4) as usize)
        .enumerate()
        .for_each(|(y, row)| {
            for (x, p) in row.as_chunks_mut::<4>().0.iter_mut().enumerate() {
                let n = ((x * 7919 + y * 104729) % 23) as u8;
                p.copy_from_slice(&[
                    (x * 255 / w as usize) as u8 ^ n,
                    (y * 255 / h as usize) as u8,
                    ((x + y) % 256) as u8,
                    255,
                ]);
            }
        });
    Raster::from_rgba(w, h, data).unwrap()
}

/// Timing of the slider path on a 12 MP document. Run with
/// `cargo test --release -- --ignored --nocapture bench_preview_12mp`.
#[test]
#[ignore]
fn bench_preview_12mp() {
    let mut doc = Document::from_raster(photo(4000, 3000), "photo".into());
    doc.add_layer(photo(4000, 3000).flip(true), "second".into())
        .unwrap();
    let top = doc.state().active;
    doc.set_blend(top, BlendMode::Overlay).unwrap();
    doc.set_opacity(top, 0.7, true).unwrap();
    let t = Instant::now();
    doc.render_preview(2048).unwrap();
    println!(
        "first preview (downscale 2 layers + composite): {:?}",
        t.elapsed()
    );
    let frames = 30;
    let t = Instant::now();
    for i in 0..frames {
        let adj = Adjustments {
            brightness: i as f32,
            contrast: 10.0,
            saturation: -(i as f32),
            curve: vec![
                CurvePoint { x: 0.3, y: 0.25 },
                CurvePoint { x: 0.7, y: 0.8 },
            ],
        };
        doc.set_adjustments(top, adj, i == frames - 1).unwrap();
        let p = doc.render_preview(2048).unwrap();
        assert_eq!(p.width, 2048);
    }
    println!(
        "slider frame (adjust + composite 2 layers at 2048x1536): {:?}",
        t.elapsed() / frames
    );
    let t = Instant::now();
    doc.rotate90(true).unwrap();
    println!("rotate 2 x 12 MP layers: {:?}", t.elapsed());
    let t = Instant::now();
    doc.undo().unwrap();
    println!("undo: {:?}", t.elapsed());
    let t = Instant::now();
    let jpg = doc.export(ExportFormat::Jpeg, 90).unwrap();
    println!(
        "export JPEG 12 MP: {:?} ({} KB)",
        t.elapsed(),
        jpg.len() / 1024
    );
    let t = Instant::now();
    let png = doc.export(ExportFormat::Png, 90).unwrap();
    println!(
        "export PNG 12 MP: {:?} ({} KB)",
        t.elapsed(),
        png.len() / 1024
    );
    let t = Instant::now();
    Document::open(&jpg, "x".into()).unwrap();
    println!("decode JPEG 12 MP: {:?}", t.elapsed());
}

// ---- background removal ----------------------------------------------------------------------

/// Downloads the model (if needed) and runs a real inference. Needs network and the ONNX
/// Runtime DLLs; `ORT_DYLIB_PATH` defaults to `target/dl/ortbin/onnxruntime.dll`.
/// `cargo test --release -- --ignored --nocapture background_removal_real_model`
#[test]
#[ignore]
fn background_removal_real_model() {
    use super::{background, model};
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("target")
        .join("dl");
    if std::env::var_os("ORT_DYLIB_PATH").is_none() {
        std::env::set_var(
            "ORT_DYLIB_PATH",
            root.join("ortbin").join("onnxruntime.dll"),
        );
    }
    let dir = root.join("model-test");
    let t = Instant::now();
    let mut last = (0, 0);
    let mut calls = 0;
    let path = model::download(&dir, |r, total| {
        last = (r, total);
        calls += 1;
    })
    .unwrap();
    println!(
        "download/verify: {:?} ({calls} progress events, last {last:?})",
        t.elapsed()
    );
    assert_eq!(last, (model::MODEL_SIZE, model::MODEL_SIZE));
    assert_eq!(model::installed_path(&dir).as_deref(), Some(path.as_path()));
    assert_eq!(model::sha256_file(&path).unwrap(), model::MODEL_SHA256);

    // A disc (foreground) on a textured background, 12 MP.
    let (w, h) = (4000u32, 3000u32);
    let mut img = photo(w, h);
    for y in 0..h {
        for x in 0..w {
            let (dx, dy) = (x as f32 - 2000.0, y as f32 - 1500.0);
            if dx * dx + dy * dy < 900.0 * 900.0 {
                let i = ((y * w + x) * 4) as usize;
                img.data[i..i + 3].copy_from_slice(&[230, 40, 30]);
            }
        }
    }

    for force_cpu in [false, true] {
        background::set_force_cpu(force_cpu);
        let mut doc = Document::from_raster(img.clone(), "photo".into());
        let t = Instant::now();
        let (id, px) = doc.active_pixels().unwrap();
        let cut = background::cut_out(&px, &path).unwrap();
        let first = t.elapsed();
        let provider = background::current_provider().unwrap();
        let t = Instant::now();
        background::cut_out(&px, &path).unwrap();
        let second = t.elapsed();
        println!("{provider}: first call (load + infer, 12 MP) {first:?}, warm call {second:?}");
        doc.replace_pixels(id, cut).unwrap();
        let out = doc.composite_full();
        let centre = px_alpha(&out, 2000, 1500);
        let corner = px_alpha(&out, 50, 50);
        println!("{provider}: alpha centre {centre}, corner {corner}");
        assert!(centre > 200, "subject kept");
        assert!(corner < 60, "background removed");
        doc.undo().unwrap();
        assert_eq!(px_alpha(&doc.composite_full(), 50, 50), 255);
    }
    background::set_force_cpu(false);
}

fn px_alpha(r: &Raster, x: u32, y: u32) -> u8 {
    px(r, x, y)[3]
}
