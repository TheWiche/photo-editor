use std::sync::Arc;
use std::time::Instant;

use super::adjust::{self, Compiled};
use super::blend::blend_channel;
use super::document::{Document, MAX_UNDO_STEPS};
use super::raster::Raster;
use super::{project, selection, text};
use crate::api::editor::{
    Adjustments, BlendMode, BrushSettings, CurvePoint, Editor, ExportFormat, LayerKind, Point,
    Rect, SelectionMode, TextAlignment, TextSpec,
};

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
        let out = doc.composite_full().unwrap();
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
        px(&doc.composite_full().unwrap(), 0, 0),
        [128, 128, 128, 255],
        1
    ));

    // Semi transparent over semi transparent: alpha = as + ab(1 - as), colour weighted.
    let (doc, _) = two_layers([255, 0, 0, 128], [0, 0, 255, 128]);
    let out = px(&doc.composite_full().unwrap(), 0, 0);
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
    assert_eq!(px(&doc.composite_full().unwrap(), 0, 0), [10, 20, 30, 255]);

    // Hidden layers do not contribute.
    let (mut doc, top_id) = two_layers([1, 2, 3, 255], [200, 200, 200, 255]);
    doc.set_visible(top_id, false).unwrap();
    assert_eq!(px(&doc.composite_full().unwrap(), 0, 0), [1, 2, 3, 255]);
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
    let before = doc.composite_full().unwrap();
    let strong = Adjustments {
        brightness: 40.0,
        contrast: 30.0,
        saturation: -60.0,
        curve: vec![CurvePoint { x: 0.5, y: 0.7 }],
    };
    doc.set_adjustments(id, strong, true).unwrap();
    assert_ne!(doc.composite_full().unwrap(), before);
    assert!(
        Arc::ptr_eq(&doc.state().layers[0].pixels, &original),
        "pixels must not be rewritten"
    );
    doc.set_adjustments(id, neutral(), true).unwrap();
    assert_eq!(doc.composite_full().unwrap(), before);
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
    // Small layer keeps its size and is centred on the canvas.
    let info = doc.info();
    let small = &info.layers[1];
    assert_eq!((small.x, small.y, small.width, small.height), (2, 1, 2, 2));
    let out = doc.composite_full().unwrap();
    assert_eq!(px(&out, 2, 1), [9, 9, 9, 255]);
    assert_eq!(px(&out, 3, 2), [9, 9, 9, 255]);
    assert_eq!(px(&out, 1, 1), px(&coords(6, 4), 1, 1));

    let before = doc.composite_full().unwrap();
    doc.rotate90(true).unwrap();
    assert_eq!((doc.info().width, doc.info().height), (4, 6));
    // The composite rotates exactly like a plain raster rotation.
    assert_eq!(doc.composite_full().unwrap(), before.rotate90(true));
    doc.flip(true).unwrap();
    assert_eq!(
        doc.composite_full().unwrap(),
        before.rotate90(true).flip(true)
    );
    doc.crop(1, 1, 2, 10).unwrap(); // clipped to the canvas
    assert_eq!((doc.info().width, doc.info().height), (2, 5));
    assert_eq!(
        doc.composite_full().unwrap(),
        before.rotate90(true).flip(true).crop(1, 1, 2, 5)
    );
    assert!(doc.crop(10, 10, 5, 5).is_err());

    doc.undo().unwrap();
    doc.undo().unwrap();
    doc.undo().unwrap();
    assert_eq!((doc.info().width, doc.info().height), (6, 4));
    assert_eq!(doc.composite_full().unwrap(), before);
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
    assert_eq!(full.rgba, doc.composite_full().unwrap().data);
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
    let composite = doc.composite_full().unwrap();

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
        let (id, px) = doc.active_image_pixels().unwrap();
        let cut = background::cut_out(&px, &path).unwrap();
        let first = t.elapsed();
        let provider = background::current_provider().unwrap();
        let t = Instant::now();
        background::cut_out(&px, &path).unwrap();
        let second = t.elapsed();
        println!("{provider}: first call (load + infer, 12 MP) {first:?}, warm call {second:?}");
        doc.replace_pixels(id, cut).unwrap();
        let out = doc.composite_full().unwrap();
        let centre = px_alpha(&out, 2000, 1500);
        let corner = px_alpha(&out, 50, 50);
        println!("{provider}: alpha centre {centre}, corner {corner}");
        assert!(centre > 200, "subject kept");
        assert!(corner < 60, "background removed");
        doc.undo().unwrap();
        assert_eq!(px_alpha(&doc.composite_full().unwrap(), 50, 50), 255);
    }
    background::set_force_cpu(false);
}

fn px_alpha(r: &Raster, x: u32, y: u32) -> u8 {
    px(r, x, y)[3]
}

// ---- stage 2: placement, text, selection, painting, projects ---------------------------------

fn spec(content: &str) -> TextSpec {
    TextSpec {
        content: content.into(),
        size: 40.0,
        color: 0xFFFF0000,
        bold: false,
        align: TextAlignment::Center,
    }
}

fn brush(size: f32, color: u32) -> BrushSettings {
    BrushSettings {
        size,
        hardness: 1.0,
        opacity: 1.0,
        color,
    }
}

#[test]
fn layer_position_and_scale() {
    let mut doc = Document::from_raster(solid(20, 10, [0, 0, 255, 255]), "bg".into());
    doc.add_layer(solid(4, 2, [255, 0, 0, 255]), "red".into())
        .unwrap();
    let id = doc.state().active;
    assert_eq!((doc.info().layers[1].x, doc.info().layers[1].y), (8, 4));

    let rev = doc.info().revision;
    doc.set_layer_position(id, 1, 1, false).unwrap();
    doc.set_layer_position(id, 15, 7, true).unwrap();
    assert!(doc.info().revision > rev);
    let out = doc.composite_full().unwrap();
    assert_eq!(px(&out, 15, 7), [255, 0, 0, 255]);
    assert_eq!(px(&out, 18, 8), [255, 0, 0, 255]);
    assert_eq!(px(&out, 14, 7), [0, 0, 255, 255]);
    // Partly outside the canvas: clipped, no panic.
    doc.set_layer_position(id, 18, 9, true).unwrap();
    assert_eq!(px(&doc.composite_full().unwrap(), 19, 9), [255, 0, 0, 255]);
    doc.set_layer_position(id, -100, -100, true).unwrap();
    assert_eq!(
        doc.composite_full().unwrap(),
        solid(20, 10, [0, 0, 255, 255])
    );

    // Scale around the centre: a 4x2 layer centred at (10, 5) scaled x2 covers 8..12 x 3..7.
    doc.set_layer_position(id, 8, 4, true).unwrap();
    for s in [1.3, 1.7, 2.0] {
        doc.set_layer_scale(id, s, s == 2.0).unwrap();
    }
    let l = &doc.info().layers[1];
    assert_eq!((l.x, l.y, l.width, l.height, l.scale), (6, 3, 4, 2, 2.0));
    let out = doc.composite_full().unwrap();
    assert_eq!(px(&out, 6, 3), [255, 0, 0, 255]);
    assert_eq!(px(&out, 13, 6), [255, 0, 0, 255]);
    assert_eq!(px(&out, 5, 3), [0, 0, 255, 255]);
    assert_eq!(px(&out, 14, 3), [0, 0, 255, 255]);
    doc.set_layer_scale(id, 1000.0, true).unwrap();
    assert_eq!(doc.info().layers[1].scale, 20.0);
    doc.undo().unwrap();
    doc.undo().unwrap();
    assert_eq!(doc.info().layers[1].scale, 1.0);
    assert_eq!((doc.info().layers[1].x, doc.info().layers[1].y), (8, 4));

    // Preview of a scaled layer matches the export (downscaled).
    doc.set_layer_scale(id, 2.0, true).unwrap();
    let p = doc.render_preview(10).unwrap();
    assert_eq!((p.width, p.height), (10, 5));
    let i = ((2 * 10 + 5) * 4) as usize; // preview (5, 2) = doc (10, 4), inside the red layer
    assert_eq!(&p.rgba[i..i + 4], &[255, 0, 0, 255]);
}

#[test]
fn empty_layer_and_rotation_of_positioned_layers() {
    let mut doc = Document::from_raster(coords(7, 5), "a".into());
    doc.add_layer(coords(3, 2).flip(true), "b".into()).unwrap();
    let b = doc.state().active;
    doc.set_layer_position(b, 3, 1, true).unwrap();
    doc.add_empty_layer().unwrap();
    let info = doc.info();
    assert_eq!(info.layers.len(), 3);
    assert_eq!((info.layers[2].width, info.layers[2].height), (7, 5));
    let before = doc.composite_full().unwrap();
    assert_eq!(doc.composite_full().unwrap(), before);
    for cw in [true, false] {
        doc.rotate90(cw).unwrap();
        assert_eq!(doc.composite_full().unwrap(), before.rotate90(cw));
        doc.undo().unwrap();
    }
    for h in [true, false] {
        doc.flip(h).unwrap();
        assert_eq!(doc.composite_full().unwrap(), before.flip(h));
        doc.undo().unwrap();
    }
    assert_eq!(doc.composite_full().unwrap(), before);
}

#[test]
fn text_layers_render_spanish_and_keep_centre() {
    let all = "ñÑáéíóúÁÉÍÓÚüÜ¿¡ çÇ€ «»";
    assert!(text::covers(all, false) && text::covers(all, true));
    let mut doc = Document::from_raster(solid(400, 200, [255, 255, 255, 255]), "bg".into());
    doc.add_text_layer(spec("¡Hola, España!\n¿Qué tal? ñandú"))
        .unwrap();
    let info = doc.info();
    let t = &info.layers[1];
    assert_eq!(t.kind, LayerKind::Text);
    assert_eq!(t.name, "¡Hola, España!");
    assert_eq!(
        t.text.as_ref().unwrap().content,
        "¡Hola, España!\n¿Qué tal? ñandú"
    );
    assert!(t.width > 100 && t.height > 80);
    let centre = |l: &crate::api::editor::LayerInfo| {
        (
            l.x as f32 + l.width as f32 * l.scale / 2.0,
            l.y as f32 + l.height as f32 * l.scale / 2.0,
        )
    };
    let (cx, cy) = centre(t);
    assert!((cx - 200.0).abs() <= 1.0 && (cy - 100.0).abs() <= 1.0);
    // Red text pixels on the white background.
    let out = doc.composite_full().unwrap();
    let red = out
        .data
        .chunks(4)
        .filter(|p| p[0] > 200 && p[1] < 60 && p[2] < 60)
        .count();
    assert!(red > 500, "text drawn ({red} red pixels)");

    let id = t.id;
    let mut longer = spec("Una línea mucho más larga que antes");
    longer.bold = true;
    longer.align = TextAlignment::Right;
    doc.set_text(id, longer.clone(), false).unwrap();
    doc.set_text(id, longer, true).unwrap();
    let t2 = doc.info().layers[1].clone();
    assert!(t2.width > t.width);
    let (cx2, cy2) = centre(&t2);
    assert!((cx2 - cx).abs() <= 1.0 && (cy2 - cy).abs() <= 1.0);
    assert!(doc
        .paint_stroke(&[Point { x: 1.0, y: 1.0 }], &brush(5.0, 0xFF000000), false)
        .is_err());
    let bg = doc.info().layers[0].id;
    assert!(doc.set_text(bg, spec("x"), true).is_err());
    doc.undo().unwrap();
    assert_eq!(doc.info().layers[1].width, t.width);
    // Empty text is allowed (transparent layer).
    doc.set_text(id, spec(""), true).unwrap();
}

#[test]
fn selection_shapes_and_modes() {
    let mut doc = Document::from_raster(solid(100, 80, [10, 20, 30, 255]), "a".into());
    assert!(doc.info().selection.is_none());
    let rev = doc.info().revision;
    doc.select_rect(
        Rect {
            x: 10,
            y: 10,
            width: 30,
            height: 20,
        },
        SelectionMode::Replace,
    )
    .unwrap();
    assert_eq!(
        doc.info().selection,
        Some(Rect {
            x: 10,
            y: 10,
            width: 30,
            height: 20
        })
    );
    assert_eq!(
        doc.info().revision,
        rev,
        "selection does not change the project"
    );
    doc.select_rect(
        Rect {
            x: 50,
            y: 50,
            width: 10,
            height: 10,
        },
        SelectionMode::Add,
    )
    .unwrap();
    assert_eq!(
        doc.info().selection,
        Some(Rect {
            x: 10,
            y: 10,
            width: 50,
            height: 50
        })
    );
    doc.select_rect(
        Rect {
            x: 50,
            y: 50,
            width: 10,
            height: 10,
        },
        SelectionMode::Subtract,
    )
    .unwrap();
    assert_eq!(
        doc.info().selection,
        Some(Rect {
            x: 10,
            y: 10,
            width: 30,
            height: 20
        })
    );
    doc.select_rect(
        Rect {
            x: 30,
            y: 0,
            width: 100,
            height: 15,
        },
        SelectionMode::Intersect,
    )
    .unwrap();
    assert_eq!(
        doc.info().selection,
        Some(Rect {
            x: 30,
            y: 10,
            width: 10,
            height: 5
        })
    );
    doc.select_rect(
        Rect {
            x: 500,
            y: 500,
            width: 5,
            height: 5,
        },
        SelectionMode::Replace,
    )
    .unwrap();
    assert!(
        doc.info().selection.is_none(),
        "empty selection is no selection"
    );

    doc.select_ellipse(
        Rect {
            x: 0,
            y: 0,
            width: 40,
            height: 40,
        },
        SelectionMode::Replace,
    )
    .unwrap();
    let sel = doc.selection().unwrap();
    assert_eq!(sel.at(20, 20), 255);
    assert_eq!(sel.at(1, 1), 0);
    assert!(sel.at(20, 0) > 0 && sel.at(20, 0) < 255, "antialiased edge");

    let tri = [
        Point { x: 0.0, y: 0.0 },
        Point { x: 60.0, y: 0.0 },
        Point { x: 0.0, y: 60.0 },
    ];
    doc.select_polygon(&tri, SelectionMode::Replace).unwrap();
    let sel = doc.selection().unwrap();
    assert_eq!(sel.at(5, 5), 255);
    assert_eq!(sel.at(50, 50), 0);
    assert_eq!(
        sel.bounds,
        Rect {
            x: 0,
            y: 0,
            width: 60,
            height: 60
        }
    );

    doc.invert_selection().unwrap();
    assert_eq!(doc.selection().unwrap().at(5, 5), 0);
    assert_eq!(doc.selection().unwrap().at(99, 79), 255);
    doc.deselect().unwrap();
    doc.invert_selection().unwrap();
    assert_eq!(
        doc.info().selection,
        Some(Rect {
            x: 0,
            y: 0,
            width: 100,
            height: 80
        })
    );
    doc.select_all().unwrap();
    assert_eq!(
        doc.info().selection,
        Some(Rect {
            x: 0,
            y: 0,
            width: 100,
            height: 80
        })
    );

    doc.select_rect(
        Rect {
            x: 40,
            y: 30,
            width: 20,
            height: 20,
        },
        SelectionMode::Replace,
    )
    .unwrap();
    doc.feather_selection(6.0).unwrap();
    let sel = doc.selection().unwrap();
    assert!(sel.at(50, 40) > 240);
    assert!(
        sel.at(40, 40) > 60 && sel.at(40, 40) < 200,
        "soft edge {}",
        sel.at(40, 40)
    );
    assert!(sel.bounds.width > 20);

    let mask = doc.selection_mask(50).unwrap().unwrap();
    assert_eq!((mask.width, mask.height), (50, 40));
    assert_eq!(&mask.rgba[..3], &[255, 255, 255]);
    doc.deselect().unwrap();
    assert!(doc.selection_mask(50).unwrap().is_none());

    // Canvas changes clear the selection.
    doc.select_all().unwrap();
    doc.rotate90(true).unwrap();
    assert!(doc.info().selection.is_none());
}

#[test]
fn magic_wand() {
    let mut img = solid(30, 20, [200, 0, 0, 255]);
    // Two blue squares separated by red, one slightly different shade.
    for y in 2..8 {
        for x in 2..8 {
            img.data[((y * 30 + x) * 4) as usize..][..4].copy_from_slice(&[0, 0, 250, 255]);
            img.data[((y * 30 + x + 15) * 4) as usize..][..4].copy_from_slice(&[0, 0, 240, 255]);
        }
    }
    let mut doc = Document::from_raster(img, "a".into());
    doc.select_wand(3, 3, 5, true, SelectionMode::Replace)
        .unwrap();
    assert_eq!(
        doc.info().selection,
        Some(Rect {
            x: 2,
            y: 2,
            width: 6,
            height: 6
        })
    );
    doc.select_wand(3, 3, 20, false, SelectionMode::Replace)
        .unwrap();
    assert_eq!(
        doc.info().selection,
        Some(Rect {
            x: 2,
            y: 2,
            width: 21,
            height: 6
        })
    );
    doc.select_wand(3, 3, 5, false, SelectionMode::Replace)
        .unwrap();
    assert_eq!(
        doc.info().selection,
        Some(Rect {
            x: 2,
            y: 2,
            width: 6,
            height: 6
        })
    );
    doc.select_wand(0, 0, 0, true, SelectionMode::Replace)
        .unwrap();
    assert_eq!(
        doc.info().selection,
        Some(Rect {
            x: 0,
            y: 0,
            width: 30,
            height: 20
        })
    );
    assert_eq!(doc.selection().unwrap().at(3, 3), 0);
    assert!(doc
        .select_wand(30, 0, 0, true, SelectionMode::Replace)
        .is_err());
}

#[test]
fn delete_and_copy_selection() {
    let mut doc = Document::from_raster(coords(20, 10), "photo".into());
    assert!(doc.delete_selection().is_err(), "needs a selection");
    doc.select_rect(
        Rect {
            x: 5,
            y: 2,
            width: 4,
            height: 3,
        },
        SelectionMode::Replace,
    )
    .unwrap();
    doc.copy_selection_to_layer().unwrap();
    let info = doc.info();
    assert_eq!(info.layers.len(), 2);
    let copy = &info.layers[1];
    assert_eq!(info.active_layer, copy.id);
    assert_eq!((copy.x, copy.y, copy.width, copy.height), (5, 2, 4, 3));
    assert_eq!(doc.composite_full().unwrap(), coords(20, 10));

    let base = info.layers[0].id;
    doc.set_active(base).unwrap();
    doc.delete_selection().unwrap();
    let base_px = doc.state().layers[0].pixels.clone();
    assert_eq!(px(&base_px, 6, 3)[3], 0);
    assert_eq!(px(&base_px, 4, 3)[3], 255);
    // The copy still shows the deleted area.
    assert_eq!(doc.composite_full().unwrap(), coords(20, 10));
    doc.undo().unwrap();
    assert_eq!(px(&doc.state().layers[0].pixels, 6, 3)[3], 255);
}

#[test]
fn paint_and_erase_strokes() {
    let mut doc = Document::from_raster(solid(40, 20, [255, 255, 255, 255]), "bg".into());
    doc.add_empty_layer().unwrap();
    let steps = doc.undo_len();
    let line = [Point { x: 5.0, y: 10.0 }, Point { x: 35.0, y: 10.0 }];
    doc.paint_stroke(&line, &brush(6.0, 0xFF000000), false)
        .unwrap();
    assert_eq!(doc.undo_len(), steps + 1, "one undo step per stroke");
    let layer = doc.state().layers[1].pixels.clone();
    assert_eq!(px(&layer, 20, 10), [0, 0, 0, 255]);
    assert_eq!(px(&layer, 20, 3)[3], 0);
    assert_eq!(px(&layer, 1, 10)[3], 0);

    // Opacity applies to the whole stroke: a stroke crossing itself stays at 50 %.
    let zigzag = [
        Point { x: 5.0, y: 5.0 },
        Point { x: 30.0, y: 5.0 },
        Point { x: 5.0, y: 5.5 },
        Point { x: 30.0, y: 6.0 },
    ];
    doc.add_empty_layer().unwrap();
    doc.paint_stroke(
        &zigzag,
        &BrushSettings {
            opacity: 0.5,
            ..brush(4.0, 0xFFFF0000)
        },
        false,
    )
    .unwrap();
    let a = px(&doc.state().layers[2].pixels, 15, 5)[3];
    assert!((a as i32 - 128).abs() <= 1, "alpha {a}");

    // Soft brush: fades towards the edge.
    doc.add_empty_layer().unwrap();
    doc.paint_stroke(
        &[Point { x: 20.0, y: 10.0 }],
        &BrushSettings {
            hardness: 0.0,
            ..brush(16.0, 0xFF00FF00)
        },
        false,
    )
    .unwrap();
    let l = doc.state().layers[3].pixels.clone();
    assert!(px(&l, 20, 10)[3] > 240 && px(&l, 26, 10)[3] < 120 && px(&l, 26, 10)[3] > 0);

    // Erase limited to the selection.
    let id = doc.state().layers[1].id;
    doc.set_active(id).unwrap();
    doc.select_rect(
        Rect {
            x: 0,
            y: 0,
            width: 20,
            height: 20,
        },
        SelectionMode::Replace,
    )
    .unwrap();
    doc.paint_stroke(&line, &brush(10.0, 0), true).unwrap();
    let layer = doc.state().layers[1].pixels.clone();
    assert_eq!(px(&layer, 10, 10)[3], 0);
    assert_eq!(px(&layer, 30, 10), [0, 0, 0, 255]);

    // Painting respects the layer position and scale (document coordinates).
    doc.deselect().unwrap();
    doc.add_layer(solid(10, 10, [0, 0, 0, 0]), "small".into())
        .unwrap();
    let small = doc.state().active;
    doc.set_layer_position(small, 0, 0, true).unwrap();
    doc.set_layer_scale(small, 2.0, true).unwrap(); // centre stays at (5, 5): covers -5..15
    let at = doc.info().layers.last().unwrap().clone();
    assert_eq!((at.x, at.y), (-5, -5));
    doc.paint_stroke(&[Point { x: 10.0, y: 10.0 }], &brush(2.0, 0xFF0000FF), false)
        .unwrap();
    let l = doc.state().layers.last().unwrap().pixels.clone();
    assert_eq!(px(&l, 7, 7), [0, 0, 255, 255]); // (10 + 5) / 2 = 7.5, centre of pixel 7
                                                // Outside the layer: nothing to do, no undo step.
    let steps = doc.undo_len();
    doc.paint_stroke(
        &[Point { x: 39.0, y: 19.0 }],
        &brush(2.0, 0xFF0000FF),
        false,
    )
    .unwrap();
    assert_eq!(doc.undo_len(), steps);
}

#[test]
fn revision_tracks_project_changes() {
    let mut doc = Document::from_raster(solid(4, 4, [1, 1, 1, 255]), "a".into());
    let r0 = doc.info().revision;
    doc.add_empty_layer().unwrap();
    let r1 = doc.info().revision;
    assert!(r1 > r0);
    let id = doc.info().layers[0].id;
    doc.set_active(id).unwrap();
    doc.select_all().unwrap();
    assert_eq!(
        doc.info().revision,
        r1,
        "selection and active layer are not saved"
    );
    doc.set_opacity(id, 0.5, false).unwrap();
    let r2 = doc.info().revision;
    assert!(r2 > r1);
    doc.set_opacity(id, 0.5, true).unwrap();
    assert_eq!(doc.info().revision, r2, "no change, no new revision");
    doc.undo().unwrap();
    let r3 = doc.info().revision;
    assert!(r3 > r2);
    doc.redo().unwrap();
    assert!(doc.info().revision > r3);
    doc.undo().unwrap();
    doc.undo().unwrap();
    let r4 = doc.info().revision;
    doc.undo().unwrap(); // nothing left
    assert_eq!(doc.info().revision, r4);
}

#[test]
fn project_round_trip() {
    let mut doc = Document::from_raster(coords(30, 20), "Fondo".into());
    doc.add_layer(solid(6, 4, [255, 0, 0, 128]), "capa ñ".into())
        .unwrap();
    let id = doc.state().active;
    doc.set_layer_position(id, -2, 17, true).unwrap();
    doc.set_layer_scale(id, 1.5, true).unwrap();
    doc.set_blend(id, BlendMode::Screen).unwrap();
    doc.set_opacity(id, 0.7, true).unwrap();
    let adj = Adjustments {
        brightness: 12.0,
        contrast: -30.0,
        saturation: 40.0,
        curve: vec![CurvePoint { x: 0.3, y: 0.4 }],
    };
    doc.set_adjustments(id, adj.clone(), true).unwrap();
    doc.add_text_layer(TextSpec {
        bold: true,
        ..spec("Año 2026 ¿sí?")
    })
    .unwrap();
    let t = doc.state().active;
    doc.set_layer_position(t, 3, 4, true).unwrap();
    doc.set_visible(t, false).unwrap();

    let bytes = doc.save_project().unwrap();
    let back = Document::open_project(&bytes).unwrap();
    let (a, b) = (doc.info(), back.info());
    assert_eq!((a.width, a.height), (b.width, b.height));
    assert_eq!(a.layers.len(), b.layers.len());
    for (x, y) in a.layers.iter().zip(&b.layers) {
        assert_eq!(x.name, y.name);
        assert_eq!(
            (x.visible, x.opacity, x.blend, x.kind),
            (y.visible, y.opacity, y.blend, y.kind)
        );
        assert_eq!(x.adjustments, y.adjustments);
        assert_eq!(
            (x.x, x.y, x.width, x.height, x.scale),
            (y.x, y.y, y.width, y.height, y.scale)
        );
        assert_eq!(x.text, y.text);
    }
    assert_eq!(
        doc.composite_full().unwrap(),
        back.composite_full().unwrap()
    );
    assert_eq!(b.revision, 0);
    assert!(!b.can_undo);

    // Through the public API too, plus a thumbnail.
    let ed = Editor::open_project(bytes.clone()).unwrap();
    let thumb = image::load_from_memory(&ed.thumbnail(16).unwrap()).unwrap();
    assert_eq!((thumb.width(), thumb.height()), (16, 11));
}

#[test]
fn corrupt_projects_are_rejected() {
    let mut doc = Document::from_raster(coords(8, 8), "a".into());
    doc.add_text_layer(spec("hola")).unwrap();
    let good = doc.save_project().unwrap();
    assert!(Document::open_project(&good).is_ok());
    assert!(Document::open_project(&[]).is_err());
    assert!(Document::open_project(b"ESTFOTO").is_err());
    assert!(Document::open_project(&good[..good.len() - 1]).is_err());
    // Every truncation and single byte flip fails cleanly.
    for cut in (0..good.len()).step_by(7) {
        assert!(Document::open_project(&good[..cut]).is_err());
    }
    for i in (0..good.len()).step_by(3) {
        let mut bad = good.clone();
        bad[i] ^= 0x5A;
        assert!(Document::open_project(&bad).is_err(), "flip at {i}");
    }
    // Future version.
    let mut v2 = good.clone();
    v2[8..12].copy_from_slice(&99u32.to_le_bytes());
    assert!(Document::open_project(&v2)
        .err().unwrap()
        .to_string()
        .contains("version"));

    // Hostile but correctly checksummed bodies: huge sizes and counts are refused before
    // allocating.
    use sha2::{Digest, Sha256};
    let wrap = |body: &[u8]| {
        let mut out = b"ESTFOTO\x1a".to_vec();
        out.extend_from_slice(&project::VERSION.to_le_bytes());
        out.extend_from_slice(&(body.len() as u64).to_le_bytes());
        out.extend_from_slice(body);
        out.extend_from_slice(&Sha256::digest(body));
        out
    };
    let mut huge_canvas = Vec::new();
    for v in [100_000u32, 100_000, 1] {
        huge_canvas.extend_from_slice(&v.to_le_bytes());
    }
    assert!(Document::open_project(&wrap(&huge_canvas)).is_err());
    let mut many_layers = Vec::new();
    for v in [10u32, 10, u32::MAX] {
        many_layers.extend_from_slice(&v.to_le_bytes());
    }
    assert!(Document::open_project(&wrap(&many_layers)).is_err());
    let mut long_name = Vec::new();
    for v in [10u32, 10, 1, u32::MAX] {
        long_name.extend_from_slice(&v.to_le_bytes());
    }
    assert!(Document::open_project(&wrap(&long_name)).is_err());
    // A tiny PNG that claims to be 30000 x 30000 must not be decoded.
    let mut bomb = Vec::new();
    for v in [10u32, 10, 1, 1] {
        bomb.extend_from_slice(&v.to_le_bytes());
    }
    bomb.extend_from_slice(b"a");
    bomb.push(1);
    bomb.extend_from_slice(&1f32.to_le_bytes());
    bomb.push(0);
    for _ in 0..3 {
        bomb.extend_from_slice(&0f32.to_le_bytes());
    }
    bomb.extend_from_slice(&0u32.to_le_bytes()); // curve
    bomb.extend_from_slice(&0i32.to_le_bytes());
    bomb.extend_from_slice(&0i32.to_le_bytes());
    bomb.extend_from_slice(&1f32.to_le_bytes());
    bomb.push(0); // image
    bomb.extend_from_slice(&30_000u32.to_le_bytes());
    bomb.extend_from_slice(&30_000u32.to_le_bytes());
    let png = super::document::encode(&solid(2, 2, [0, 0, 0, 0]), ExportFormat::Png, 100).unwrap();
    bomb.extend_from_slice(&(png.len() as u32).to_le_bytes());
    bomb.extend_from_slice(&png);
    let err = Document::open_project(&wrap(&bomb))
        .err().unwrap()
        .to_string();
    assert!(err.contains("too large") || err.contains("size"), "{err}");
}

#[test]
fn selection_helpers() {
    // Polygon coverage is exact for an axis aligned square with fractional edges.
    let m = selection::polygon_mask(
        10,
        10,
        &[
            Point { x: 2.5, y: 2.0 },
            Point { x: 6.0, y: 2.0 },
            Point { x: 6.0, y: 5.0 },
            Point { x: 2.5, y: 5.0 },
        ],
    );
    assert_eq!(m[3 * 10 + 2], 128);
    assert_eq!(m[3 * 10 + 3], 255);
    assert_eq!(m[3 * 10 + 6], 0);
    assert_eq!(m[5 * 10 + 3], 0);
}

/// Brush and move interaction on a 12 MP document. Run with
/// `cargo test --release -- --ignored --nocapture bench_stage2_12mp`.
#[test]
#[ignore]
fn bench_stage2_12mp() {
    let mut doc = Document::from_raster(photo(4000, 3000), "photo".into());
    doc.add_layer(photo(2000, 1500), "overlay".into()).unwrap();
    let top = doc.state().active;
    doc.render_preview(2048).unwrap();
    let t = Instant::now();
    for i in 0..30 {
        doc.set_layer_position(top, 100 + i * 10, 200, i == 29)
            .unwrap();
        doc.render_preview(2048).unwrap();
    }
    println!(
        "move frame (2 layers, 2048 preview): {:?}",
        t.elapsed() / 30
    );
    let t = Instant::now();
    for i in 0..30 {
        doc.set_layer_scale(top, 1.0 + i as f32 * 0.05, i == 29)
            .unwrap();
        doc.render_preview(2048).unwrap();
    }
    println!("scale frame: {:?}", t.elapsed() / 30);
    let base = doc.info().layers[0].id;
    doc.set_active(base).unwrap();
    let pts: Vec<Point> = (0..400)
        .map(|i| Point {
            x: 200.0 + i as f32 * 9.0,
            y: 1500.0 + (i as f32 * 0.05).sin() * 800.0,
        })
        .collect();
    let t = Instant::now();
    doc.paint_stroke(
        &pts,
        &BrushSettings {
            size: 80.0,
            hardness: 0.5,
            opacity: 0.8,
            color: 0xFF2040FF,
        },
        false,
    )
    .unwrap();
    println!(
        "paint stroke 3600 px long, 80 px brush, 12 MP layer: {:?}",
        t.elapsed()
    );
    let t = Instant::now();
    doc.render_preview(2048).unwrap();
    println!("preview after stroke (re-downscale): {:?}", t.elapsed());
    let t = Instant::now();
    doc.select_wand(10, 10, 30, true, SelectionMode::Replace)
        .unwrap();
    println!("magic wand 12 MP: {:?}", t.elapsed());
    let t = Instant::now();
    doc.select_ellipse(
        Rect {
            x: 500,
            y: 500,
            width: 2000,
            height: 1500,
        },
        SelectionMode::Replace,
    )
    .unwrap();
    doc.feather_selection(30.0).unwrap();
    println!("ellipse + feather 30 px: {:?}", t.elapsed());
    let t = Instant::now();
    let bytes = doc.save_project().unwrap();
    println!("save project: {:?} ({} MB)", t.elapsed(), bytes.len() >> 20);
    let t = Instant::now();
    Document::open_project(&bytes).unwrap();
    println!("open project: {:?}", t.elapsed());
}
