//! Stress runs of smart selection, upscaling and depth on real photographs (ignored tests).
//!
//! ```text
//! MODELS=<models folder> TAG=<name> [FORCE_CPU=1] \
//!   cargo test --release -- --ignored --nocapture --test-threads=1 stress_ai_
//! ```
//! `MODELS` holds the installed models (as `model::download` lays them out). Results go to
//! `target/dl/review/<tag>_*.jpg`.

use std::path::PathBuf;
use std::time::Instant;

use super::ai;
use super::model;
use super::raster::Raster;
use super::stress::{photo, root, save, setup};
use crate::api::editor::{ai_cancel, ai_progress, Editor, Point, SmartPoint};

fn models() -> PathBuf {
    PathBuf::from(
        std::env::var("MODELS")
            .unwrap_or_else(|_| root().join("all-models").to_string_lossy().into_owned()),
    )
}

fn path_of(spec: &model::ModelSpec) -> String {
    model::installed_path(spec, &models())
        .unwrap_or_else(|| panic!("{} not installed in {}", spec.name, models().display()))
        .to_string_lossy()
        .into_owned()
}

fn editor(img: &Raster) -> Editor {
    let png = super::document::encode(img, crate::api::editor::ExportFormat::Png, 90).unwrap();
    Editor::open(png, "foto".into()).unwrap()
}

fn editor_from(name: &str) -> (Editor, Raster) {
    let img = photo(name);
    let bytes = std::fs::read(root().join("photos").join(name)).unwrap();
    (Editor::open(bytes, name.into()).unwrap(), img)
}

fn pixels(ed: &Editor) -> Raster {
    (*ed.doc().active_image_pixels().unwrap().1).clone()
}

/// The image with the selection tinted, for review.
fn overlay(img: &Raster, mask: &[u8], pts: &[SmartPoint]) -> Raster {
    let mut out = img.clone();
    let w = img.width as usize;
    for (i, p) in out.data.chunks_mut(4).enumerate() {
        let m = mask[i] as f32 / 255.0;
        for c in 0..3 {
            let tint = [0.0, 60.0, 160.0][c];
            p[c] = (p[c] as f32 * (0.35 + 0.65 * m) + tint * (1.0 - m) * 0.5) as u8;
        }
    }
    let r = (img.width.max(img.height) / 150).max(2) as i64;
    for pt in pts {
        for dy in -r..=r {
            for dx in -r..=r {
                let (x, y) = (pt.x as i64 + dx, pt.y as i64 + dy);
                if x >= 0 && y >= 0 && (x as u32) < img.width && (y as u32) < img.height {
                    let p = &mut out.data[(y as usize * w + x as usize) * 4..][..3];
                    p.copy_from_slice(if pt.include {
                        &[0, 255, 0]
                    } else {
                        &[255, 0, 0]
                    });
                }
            }
        }
    }
    out
}

fn sp(x: f32, y: f32, include: bool) -> SmartPoint {
    SmartPoint { x, y, include }
}

fn mask_of(ed: &Editor) -> Vec<u8> {
    (*ed.doc().selection().expect("selection").mask).clone()
}

/// IoU with the reference mask saved by the Python check (`target/dl/ref/<name>.png`, any
/// size; compared at that size).
fn iou_with_reference(mask: &[u8], w: u32, h: u32, name: &str) -> Option<f64> {
    let path = root().join("ref").join(format!("{name}.png"));
    let r = image::open(path).ok()?.to_luma8();
    let small = super::raster::resize_bytes(
        mask,
        w,
        h,
        r.width(),
        r.height(),
        fast_image_resize::PixelType::U8,
        false,
    )
    .ok()?;
    let (mut i, mut u) = (0u64, 0u64);
    for (a, b) in small.iter().zip(r.as_raw()) {
        let (a, b) = (*a > 127, *b > 127);
        i += (a && b) as u64;
        u += (a || b) as u64;
    }
    Some(i as f64 / u.max(1) as f64)
}

#[test]
#[ignore]
fn stress_ai_segment() {
    let (tag, _) = setup();
    let enc = path_of(&model::SEGMENT);
    println!("segment ({tag})");
    let cases: &[(&str, &str, Vec<SmartPoint>)] = &[
        ("dog", "dog.jpg", vec![sp(5000.0, 3500.0, true)]),
        ("couple", "couple_beach.jpg", vec![sp(1368.0, 1966.0, true)]),
        (
            "couple_2",
            "couple_beach.jpg",
            vec![sp(1368.0, 1966.0, true), sp(1013.0, 1987.0, true)],
        ),
        ("parasols", "parasols.jpg", vec![sp(2480.0, 2480.0, true)]),
        ("portrait", "portrait.jpg", vec![sp(1950.0, 2000.0, true)]),
        (
            "portrait_neg",
            "portrait.jpg",
            vec![sp(1950.0, 2000.0, true), sp(2000.0, 4300.0, false)],
        ),
        ("pipe", "pipe.jpg", vec![sp(3850.0, 2585.0, true)]),
        ("panorama", "panorama.jpg", vec![sp(5400.0, 2000.0, true)]),
    ];
    let mut last: Option<(String, Editor)> = None;
    for (label, file, pts) in cases {
        let (mut ed, img) = match last.take() {
            Some((f, ed)) if f == *file => {
                let img = pixels(&ed);
                (ed, img)
            }
            _ => editor_from(file),
        };
        let t = Instant::now();
        ed.smart_select(pts.clone(), enc.clone())
            .unwrap_or_else(|e| panic!("{label}: {e:#}"));
        let first = t.elapsed();
        // Same image again: only the decoder runs.
        let t = Instant::now();
        ed.smart_select(pts.clone(), enc.clone()).unwrap();
        let again = t.elapsed();
        let mask = mask_of(&ed);
        let area = mask.iter().filter(|&&v| v > 127).count() as f64 / mask.len() as f64;
        let iou = iou_with_reference(&mask, img.width, img.height, &format!("sam2_{label}"));
        println!(
            "  {label}: {first:?} first, {again:?} next click ({}), area {area:.3}, IoU vs PyTorch {iou:?}",
            ai::current_provider(std::path::Path::new(&enc)).unwrap_or("?")
        );
        save(
            &overlay(&img, &mask, pts),
            None,
            1000,
            &format!("{tag}_seg_{label}.jpg"),
        );
        last = Some((file.to_string(), ed));
    }

    // Many clicks in one session (decoder only).
    let (mut ed, img) = editor_from("parasols.jpg");
    let mut pts = Vec::new();
    let t = Instant::now();
    for i in 0..20 {
        pts.push(sp(
            500.0 + i as f32 * 180.0,
            1500.0 + (i % 3) as f32 * 200.0,
            i % 4 != 3,
        ));
        ed.smart_select(pts.clone(), enc.clone()).unwrap();
    }
    println!("  20 growing clicks: {:?}", t.elapsed());
    save(
        &overlay(&img, &mask_of(&ed), &pts),
        None,
        1000,
        &format!("{tag}_seg_many.jpg"),
    );

    // Errors and odd inputs.
    let msg = |r: anyhow::Result<()>| r.unwrap_err().to_string();
    println!("  no points: {}", msg(ed.smart_select(vec![], enc.clone())));
    println!(
        "  only exclude: {}",
        msg(ed.smart_select(vec![sp(10.0, 10.0, false)], enc.clone()))
    );
    println!(
        "  outside: {}",
        msg(ed.smart_select(vec![sp(-5.0, 10.0, true)], enc.clone()))
    );
    println!(
        "  NaN: {}",
        msg(ed.smart_select(vec![sp(f32::NAN, 10.0, true)], enc.clone()))
    );
    println!(
        "  missing model: {}",
        msg(ed.smart_select(vec![sp(10.0, 10.0, true)], "nada.onnx".into()))
    );
    for (w, h) in [(1u32, 1u32), (3, 3), (4000, 60)] {
        let mut ed = editor(&img.crop(0, 0, w, h));
        let r = ed.smart_select(vec![sp(w as f32 / 2.0, h as f32 / 2.0, true)], enc.clone());
        println!("  {w}x{h}: {:?}", r.map_err(|e| e.to_string()));
    }
    // Transparent and scaled layers: the visible image is what counts.
    let mut ed = editor(&img.resized(1200, 800).unwrap());
    ed.add_empty_layer().unwrap();
    let small = super::document::encode(
        &photo("dog.jpg").resized(600, 400).unwrap(),
        crate::api::editor::ExportFormat::Png,
        90,
    )
    .unwrap();
    ed.add_layer(small, "perro".into()).unwrap();
    let id = ed.info().active_layer;
    ed.set_layer_scale(id, 0.8, true).unwrap();
    ed.smart_select(vec![sp(600.0, 400.0, true)], enc.clone())
        .unwrap();
    let comp = ed.doc().composite_full().unwrap();
    save(
        &overlay(&comp, &mask_of(&ed), &[sp(600.0, 400.0, true)]),
        None,
        1000,
        &format!("{tag}_seg_layers.jpg"),
    );
    println!("  layered document: ok");
}

#[test]
#[ignore]
fn stress_ai_upscale() {
    let (tag, cpu) = setup();
    let model = path_of(&model::UPSCALE);
    println!("upscale ({tag})");
    // Crops at 1:1 and a downscaled photo.
    type Crop = (u32, u32, u32, u32);
    let crops: &[(&str, &str, Crop)] = &[
        ("dog_face", "dog.jpg", (8800, 1000, 600, 450)),
        ("portrait_eyes", "portrait.jpg", (1300, 1500, 600, 450)),
        ("couple", "couple_beach.jpg", (900, 1600, 600, 450)),
        ("parasols", "parasols.jpg", (1700, 2100, 600, 450)),
    ];
    for (label, file, (x, y, w, h)) in crops {
        let src = photo(file);
        let small = src.crop(*x, *y, *w, *h);
        for factor in [2u32, 4] {
            let mut ed = editor(&small);
            let t = Instant::now();
            ed.upscale(factor, model.clone())
                .unwrap_or_else(|e| panic!("{label}: {e:#}"));
            let dt = t.elapsed();
            let out = pixels(&ed);
            assert_eq!((out.width, out.height), (w * factor, h * factor));
            assert_eq!(ed.info().width, w * factor);
            println!(
                "  {label} x{factor}: {dt:?} ({})",
                ai::current_provider(std::path::Path::new(&model)).unwrap_or("?")
            );
            save(&out, None, 2400, &format!("{tag}_up_{label}_x{factor}.png"));
            if factor == 4 {
                // For the Python seam check: input and output at full size.
                let dir = root().join("ref");
                std::fs::create_dir_all(&dir).unwrap();
                image::save_buffer(
                    dir.join(format!("up_in_{label}.png")),
                    &small.data,
                    small.width,
                    small.height,
                    image::ExtendedColorType::Rgba8,
                )
                .unwrap();
                image::save_buffer(
                    dir.join(format!("up_out_{label}.png")),
                    &out.data,
                    out.width,
                    out.height,
                    image::ExtendedColorType::Rgba8,
                )
                .unwrap();
            }
        }
        // Bicubic for comparison.
        save(
            &small.resized(w * 4, h * 4).unwrap(),
            None,
            2400,
            &format!("{tag}_up_{label}_plain.png"),
        );
    }

    // A whole photo: 12 MP x2 on the GPU, 3 MP on the CPU.
    let src = photo("couple_beach.jpg");
    let src = if cpu {
        src.resized(2137, 1413).unwrap()
    } else {
        src.resized(4000, 3000).unwrap()
    };
    let mut ed = editor(&src);
    let t = Instant::now();
    ed.upscale(2, model.clone()).unwrap();
    println!("  {}x{} x2: {:?}", src.width, src.height, t.elapsed());

    // Cancel half way: error, document unchanged; progress grows.
    let mut ed = editor(&src.resized(1200, 900).unwrap());
    let before = pixels(&ed);
    let rev = ed.info().revision;
    let watcher = std::thread::spawn(|| {
        let mut seen = vec![];
        for _ in 0..400 {
            std::thread::sleep(std::time::Duration::from_millis(10));
            let p = ai_progress();
            seen.push(p);
            if p > 0.3 {
                ai_cancel();
                break;
            }
        }
        seen
    });
    let err = ed.upscale(4, model.clone()).unwrap_err().to_string();
    let seen = watcher.join().unwrap();
    println!(
        "  cancel: {err} (progress samples {:?}..)",
        &seen[..seen.len().min(5)]
    );
    assert!(err.contains("cancelada"), "{err}");
    assert!(seen.windows(2).all(|w| w[0] <= w[1]));
    assert_eq!(pixels(&ed), before);
    assert_eq!(ed.info().revision, rev);
    assert!(!ed.info().can_undo);
    // After a cancel the next run works.
    ed.upscale(2, model.clone()).unwrap();
    assert_eq!(ai_progress(), 1.0);
    ed.undo().unwrap();
    assert_eq!(pixels(&ed), before);

    // Layers, text, transparency and limits.
    let mut ed = editor(&src.resized(800, 600).unwrap());
    ed.add_text_layer(crate::api::editor::TextSpec {
        content: "Hola".into(),
        size: 60.0,
        color: 0xFFFFFFFF,
        bold: true,
        align: crate::api::editor::TextAlignment::Center,
    })
    .unwrap();
    let small = super::document::encode(
        &photo("dog.jpg").resized(300, 200).unwrap(),
        crate::api::editor::ExportFormat::Png,
        90,
    )
    .unwrap();
    ed.add_layer(small, "perro".into()).unwrap();
    let id = ed.info().active_layer;
    ed.set_layer_position(id, -100, 450, true).unwrap();
    ed.set_layer_scale(id, 0.5, true).unwrap();
    let before = ed.doc().composite_full().unwrap();
    ed.upscale(2, model.clone()).unwrap();
    let after = ed.doc().composite_full().unwrap();
    let text = ed
        .info()
        .layers
        .iter()
        .find(|l| l.text.is_some())
        .unwrap()
        .clone();
    println!(
        "  layers: {}x{}, text size {}",
        after.width,
        after.height,
        text.text.unwrap().size
    );
    save(&before, None, 1600, &format!("{tag}_up_layers_before.jpg"));
    save(&after, None, 1600, &format!("{tag}_up_layers_after.jpg"));
    let mut ed = editor(
        &Raster::from_rgba(
            64,
            48,
            (0..64 * 48 * 4)
                .map(|i| if i % 4 == 3 { (i / 4 % 256) as u8 } else { 200 })
                .collect(),
        )
        .unwrap(),
    );
    ed.upscale(4, model.clone()).unwrap();
    println!("  transparent 64x48 x4: ok");
    for (w, h) in [(1u32, 1u32), (3, 3), (2000, 5)] {
        let mut ed = editor(&src.crop(0, 0, w, h));
        ed.upscale(4, model.clone()).unwrap();
        println!("  {w}x{h} x4: {:?}", (ed.info().width, ed.info().height));
    }
    let mut ed = editor(&photo("dog.jpg"));
    let rev = ed.info().revision;
    for (factor, path) in [
        (2, model.as_str()),
        (4, model.as_str()),
        (3, model.as_str()),
        (2, "nada.onnx"),
    ] {
        let err = ed.upscale(factor, path.into()).unwrap_err().to_string();
        println!("  96 MP x{factor} ({path}): {err}");
        assert!(!err.contains("prueba con x2") || factor == 4, "{err}");
    }
    assert_eq!(ed.info().revision, rev);
}

#[test]
#[ignore]
fn stress_ai_depth() {
    let (tag, _) = setup();
    let model = path_of(&model::DEPTH);
    println!("depth ({tag})");
    for (label, file, focus) in [
        ("portrait", "portrait.jpg", None),
        (
            "couple",
            "couple_beach.jpg",
            Some(Point {
                x: 1368.0,
                y: 1966.0,
            }),
        ),
        ("dog", "dog.jpg", None),
        ("pipe", "pipe.jpg", None),
        (
            "parasols",
            "parasols.jpg",
            Some(Point {
                x: 2480.0,
                y: 2480.0,
            }),
        ),
        ("panorama", "panorama.jpg", None),
    ] {
        let (mut ed, img) = editor_from(file);
        let t = Instant::now();
        ed.add_depth_layer(model.clone())
            .unwrap_or_else(|e| panic!("{label}: {e:#}"));
        let first = t.elapsed();
        save(
            &pixels(&ed),
            None,
            1000,
            &format!("{tag}_depth_{label}_map.jpg"),
        );
        ed.undo().unwrap();
        ed.set_active(ed.info().layers[0].id).unwrap();
        // Slider drag: previews, then commit; the depth map is reused.
        let mut times = vec![];
        for s in [0.3f32, 0.6, 0.8] {
            let t = Instant::now();
            ed.depth_blur(s, focus, false, model.clone()).unwrap();
            times.push(t.elapsed());
        }
        let t = Instant::now();
        ed.depth_blur(0.8, focus, true, model.clone()).unwrap();
        times.push(t.elapsed());
        println!(
            "  {label} {}x{}: depth layer {first:?}; blur previews/commit {times:?} ({})",
            img.width,
            img.height,
            ai::current_provider(std::path::Path::new(&model)).unwrap_or("?")
        );
        let out = pixels(&ed);
        save(&out, None, 1400, &format!("{tag}_depth_{label}_blur.jpg"));
        ed.undo().unwrap();
        assert!(
            pixels(&ed) == img,
            "{label}: undo did not restore the photo"
        );
    }

    // Preview then cancel: unchanged, no history.
    let (mut ed, img) = editor_from("couple_beach.jpg");
    ed.depth_blur(0.7, None, false, model.clone()).unwrap();
    assert!(pixels(&ed) != img);
    ed.cancel_depth_blur().unwrap();
    assert!(pixels(&ed) == img);
    assert!(!ed.info().can_undo);
    ed.cancel_depth_blur().unwrap();
    // Strength 0 commit: no change.
    ed.depth_blur(0.0, None, true, model.clone()).unwrap();
    assert!(pixels(&ed) == img);

    // Odd inputs.
    for (w, h) in [(1u32, 1u32), (3, 3), (4000, 40)] {
        let mut ed = editor(&img.crop(0, 0, w, h));
        ed.depth_blur(1.0, None, true, model.clone()).unwrap();
        ed.add_depth_layer(model.clone()).unwrap();
        println!("  {w}x{h}: ok");
    }
    let mut ed = editor(&img.resized(800, 600).unwrap());
    ed.add_empty_layer().unwrap();
    println!(
        "  empty layer: {:?}",
        ed.depth_blur(0.5, None, true, model.clone())
            .map_err(|e| e.to_string())
    );
    println!(
        "  NaN: {}",
        ed.depth_blur(f32::NAN, None, true, model.clone())
            .unwrap_err()
    );
    println!(
        "  missing model: {}",
        editor(&img.resized(80, 60).unwrap())
            .add_depth_layer("nada.onnx".into())
            .unwrap_err()
    );
}

/// Every model in one session, alternating (session cache swaps).
#[test]
#[ignore]
fn stress_ai_all_models() {
    let (tag, _) = setup();
    let (mut ed, _) = editor_from("couple_beach.jpg");
    let img = pixels(&ed).resized(2137, 1413).unwrap();
    let mut ed2 = editor(&img);
    std::mem::swap(&mut ed, &mut ed2);
    drop(ed2);
    for round in 0..3 {
        let t = Instant::now();
        ed.smart_select(vec![sp(684.0, 983.0, true)], path_of(&model::SEGMENT))
            .unwrap();
        let a = t.elapsed();
        let t = Instant::now();
        ed.erase_with_ai(vec![], path_of(&model::ERASER)).unwrap();
        let b = t.elapsed();
        let t = Instant::now();
        ed.remove_background(path_of(&model::BACKGROUND)).unwrap();
        let c = t.elapsed();
        ed.undo().unwrap();
        let t = Instant::now();
        ed.depth_blur(0.6, None, true, path_of(&model::DEPTH))
            .unwrap();
        let d = t.elapsed();
        let t = Instant::now();
        let mut small = editor(&img.resized(400, 300).unwrap());
        small.upscale(2, path_of(&model::UPSCALE)).unwrap();
        let e = t.elapsed();
        println!("  round {round}: select {a:?}, erase {b:?}, background {c:?}, depth blur {d:?}, upscale {e:?}");
    }
    save(&pixels(&ed), None, 1000, &format!("{tag}_all_models.jpg"));
}
