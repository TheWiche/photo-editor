//! Stress runs of the AI features on real photographs (not part of the normal test run).
//!
//! Photos (CC0, list and URLs in testdata/stress_photos.txt) are read from `target/dl/photos`, results
//! are written to `target/dl/review/<tag>_*.jpg` for visual inspection.
//!
//! ```text
//! ERASER_MODEL=<onnx> BG_MODEL=<onnx> TAG=<name> [FORCE_CPU=1] \
//!   cargo test --release -- --ignored --nocapture --test-threads=1 stress_
//! ```

use std::path::{Path, PathBuf};
use std::time::Instant;

use super::ai;
use super::background;
use super::document::Document;
use super::raster::Raster;
use crate::api::editor::{Point, Rect, SelectionMode, Stroke};

pub(super) fn root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("target")
        .join("dl")
}

pub(super) fn setup() -> (String, bool) {
    if std::env::var_os("ORT_DYLIB_PATH").is_none() {
        std::env::set_var(
            "ORT_DYLIB_PATH",
            root().join("ortbin").join("onnxruntime.dll"),
        );
    }
    let cpu = std::env::var("FORCE_CPU").is_ok_and(|v| v == "1");
    ai::set_force_cpu(cpu);
    (std::env::var("TAG").unwrap_or_else(|_| "run".into()), cpu)
}

pub(super) fn photo(name: &str) -> Raster {
    let bytes = std::fs::read(root().join("photos").join(name)).unwrap();
    Raster::decode(&bytes).unwrap()
}

pub(super) fn model(var: &str) -> PathBuf {
    PathBuf::from(std::env::var(var).unwrap_or_else(|_| panic!("set {var}")))
}

/// Saves `img` (alpha shown over a checkerboard) scaled to fit `max` pixels.
pub(super) fn save(img: &Raster, region: Option<(u32, u32, u32, u32)>, max: u32, file: &str) {
    let img = match region {
        Some((x, y, w, h)) => {
            let x = x.min(img.width - 1);
            let y = y.min(img.height - 1);
            img.crop(x, y, w.min(img.width - x), h.min(img.height - y))
        }
        None => img.clone(),
    };
    let s = (max as f32 / img.width.max(img.height) as f32).min(1.0);
    let (w, h) = (
        ((img.width as f32 * s) as u32).max(1),
        ((img.height as f32 * s) as u32).max(1),
    );
    let small = img.resized(w, h).unwrap();
    let mut rgb = Vec::with_capacity((w * h * 3) as usize);
    for (i, p) in small.data.as_chunks::<4>().0.iter().enumerate() {
        let (x, y) = (i as u32 % w, i as u32 / w);
        let bg = if (x / 12 + y / 12) % 2 == 0 {
            200.0
        } else {
            150.0
        };
        let a = p[3] as f32 / 255.0;
        for &v in &p[..3] {
            rgb.push((v as f32 * a + bg * (1.0 - a)) as u8);
        }
    }
    let path = root().join("review").join(file);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    image::save_buffer(&path, &rgb, w, h, image::ExtendedColorType::Rgb8).unwrap();
}

/// Points given on a 1000 px wide preview, scaled to the photo.
fn stroke(img: &Raster, pts: &[(f32, f32)], size: f32) -> Stroke {
    let k = img.width as f32 / 1000.0;
    Stroke {
        points: pts
            .iter()
            .map(|&(x, y)| Point { x: x * k, y: y * k })
            .collect(),
        size: size * k,
    }
}

fn region(img: &Raster, x: f32, y: f32, w: f32, h: f32) -> Option<(u32, u32, u32, u32)> {
    let k = img.width as f32 / 1000.0;
    Some((
        (x * k) as u32,
        (y * k) as u32,
        (w * k) as u32,
        (h * k) as u32,
    ))
}

fn erase(doc: &mut Document, strokes: &[Stroke], path: &Path, label: &str) -> std::time::Duration {
    let t = Instant::now();
    let r = doc.erase_with_ai(strokes, path);
    let dt = t.elapsed();
    match r {
        Ok(()) => println!(
            "  {label}: {dt:?} ({})",
            ai::current_provider(path).unwrap_or("?")
        ),
        Err(e) => panic!("{label}: {e:#}"),
    }
    dt
}

fn layer(doc: &Document) -> Raster {
    (*doc.active_image_pixels().unwrap().1).clone()
}

#[test]
#[ignore]
fn stress_eraser() {
    let (tag, _) = setup();
    let path = model("ERASER_MODEL");
    println!("eraser {} ({tag})", path.display());

    // People in the water, with their reflections.
    let img = photo("couple_beach.jpg");
    let mut doc = Document::from_raster(img.clone(), "a".into());
    let couple = [
        stroke(&img, &[(237.0, 428.0), (237.0, 512.0)], 42.0),
        stroke(&img, &[(318.0, 424.0), (318.0, 512.0)], 46.0),
        stroke(&img, &[(250.0, 466.0), (300.0, 466.0)], 16.0),
        stroke(&img, &[(236.0, 518.0), (236.0, 562.0)], 28.0),
        stroke(&img, &[(318.0, 518.0), (318.0, 562.0)], 28.0),
    ];
    erase(&mut doc, &couple, &path, "couple (5 strokes, 12 MP)");
    save(
        &layer(&doc),
        region(&img, 130.0, 360.0, 320.0, 240.0),
        900,
        &format!("{tag}_couple.jpg"),
    );
    // Many separate small objects in one call.
    let small = [
        stroke(&img, &[(500.0, 85.0)], 22.0),
        stroke(&img, &[(280.0, 352.0)], 20.0),
        stroke(&img, &[(780.0, 551.0)], 44.0),
        stroke(&img, &[(286.0, 181.0)], 12.0),
        stroke(&img, &[(282.0, 210.0)], 12.0),
        stroke(&img, &[(986.0, 262.0), (986.0, 285.0)], 22.0),
    ];
    erase(&mut doc, &small, &path, "6 separate objects");
    save(&layer(&doc), None, 1000, &format!("{tag}_couple_all.jpg"));

    // Stack of loungers on textured sand; then five parasols.
    let img = photo("parasols.jpg");
    let mut doc = Document::from_raster(img.clone(), "a".into());
    let loungers = [
        stroke(&img, &[(450.0, 510.0), (635.0, 510.0)], 46.0),
        stroke(&img, &[(450.0, 545.0), (635.0, 545.0)], 46.0),
        stroke(&img, &[(452.0, 578.0), (635.0, 578.0)], 40.0),
    ];
    erase(&mut doc, &loungers, &path, "loungers (14 MP)");
    save(
        &layer(&doc),
        region(&img, 340.0, 420.0, 400.0, 240.0),
        900,
        &format!("{tag}_loungers.jpg"),
    );
    let mut parasols = Vec::new();
    for (x, y) in [
        (290.0, 393.0),
        (437.0, 393.0),
        (583.0, 391.0),
        (728.0, 395.0),
        (897.0, 393.0),
    ] {
        parasols.push(stroke(&img, &[(x, y)], 88.0));
        parasols.push(stroke(&img, &[(x, y), (x - 2.0, y + 72.0)], 22.0));
    }
    erase(&mut doc, &parasols, &path, "5 parasols (10 strokes)");
    save(&layer(&doc), None, 1000, &format!("{tag}_parasols.jpg"));

    // 96 MP: small flowers, then the whole dog (very large hole).
    let img = photo("dog.jpg");
    let mut doc = Document::from_raster(img.clone(), "a".into());
    erase(
        &mut doc,
        &[stroke(&img, &[(395.0, 106.0), (500.0, 120.0)], 30.0)],
        &path,
        "flowers (96 MP)",
    );
    save(
        &layer(&doc),
        region(&img, 330.0, 50.0, 240.0, 130.0),
        900,
        &format!("{tag}_flowers.jpg"),
    );
    let dog = [
        stroke(
            &img,
            &[(170.0, 250.0), (640.0, 260.0), (790.0, 210.0)],
            200.0,
        ),
        stroke(&img, &[(300.0, 330.0), (620.0, 340.0)], 120.0),
        stroke(&img, &[(230.0, 330.0), (230.0, 580.0)], 90.0),
        stroke(&img, &[(290.0, 350.0), (300.0, 500.0)], 70.0),
        stroke(&img, &[(560.0, 380.0), (570.0, 605.0)], 90.0),
        stroke(&img, &[(600.0, 400.0), (615.0, 525.0)], 70.0),
        stroke(&img, &[(140.0, 220.0), (840.0, 230.0)], 100.0),
        stroke(
            &img,
            &[(700.0, 120.0), (840.0, 140.0), (780.0, 300.0)],
            120.0,
        ),
    ];
    erase(&mut doc, &dog, &path, "whole dog (96 MP, huge hole)");
    save(&layer(&doc), None, 1000, &format!("{tag}_dog.jpg"));

    // 6:1 panorama (49 MP): a sign and a person.
    let img = photo("panorama.jpg");
    let mut doc = Document::from_raster(img.clone(), "a".into());
    let pano = [
        stroke(&img, &[(302.0, 140.0), (368.0, 146.0)], 36.0),
        stroke(&img, &[(301.0, 150.0), (301.0, 160.0)], 6.0),
        stroke(&img, &[(775.0, 96.0)], 7.0),
    ];
    erase(&mut doc, &pano, &path, "panorama sign + person (49 MP)");
    save(
        &layer(&doc),
        region(&img, 250.0, 100.0, 170.0, 60.0),
        900,
        &format!("{tag}_pano_sign.jpg"),
    );

    // Grayscale-encoded input, selection instead of strokes.
    let img = photo("portrait.jpg");
    let gray = image::DynamicImage::ImageRgba8(
        image::RgbaImage::from_raw(img.width, img.height, img.data.clone()).unwrap(),
    )
    .into_luma8();
    let mut png = Vec::new();
    gray.write_to(&mut std::io::Cursor::new(&mut png), image::ImageFormat::Png)
        .unwrap();
    let img = Raster::decode(&png).unwrap();
    let mut doc = Document::from_raster(img.clone(), "a".into());
    let k = img.width as f32 / 1000.0;
    doc.select_ellipse(
        Rect {
            x: (430.0 * k) as i32,
            y: (625.0 * k) as i32,
            width: (115.0 * k) as u32,
            height: (45.0 * k) as u32,
        },
        SelectionMode::Replace,
    )
    .unwrap();
    erase(
        &mut doc,
        &[],
        &path,
        "grayscale PNG, ellipse selection (mouth)",
    );
    save(
        &layer(&doc),
        region(&img, 330.0, 520.0, 320.0, 240.0),
        900,
        &format!("{tag}_gray.jpg"),
    );

    // Scaled, partly off-canvas layer over another photo.
    let base = photo("parasols.jpg");
    let top = photo("couple_beach.jpg");
    let mut doc = Document::from_raster(base, "base".into());
    doc.add_layer(top.clone(), "top".into()).unwrap();
    let id = doc.state().active;
    doc.set_layer_scale(id, 0.6, true).unwrap();
    doc.set_layer_position(id, -900, 400, true).unwrap();
    let to_doc = |s: &Stroke| Stroke {
        points: s
            .points
            .iter()
            .map(|p| Point {
                x: p.x * 0.6 - 900.0,
                y: p.y * 0.6 + 400.0,
            })
            .collect(),
        size: s.size * 0.6,
    };
    let strokes: Vec<Stroke> = couple.iter().map(to_doc).collect();
    erase(&mut doc, &strokes, &path, "scaled 0.6, off-canvas layer");
    save(
        &layer(&doc),
        region(&top, 130.0, 360.0, 320.0, 240.0),
        900,
        &format!("{tag}_scaled.jpg"),
    );
    // A stroke partly outside the canvas and the layer.
    erase(
        &mut doc,
        &[Stroke {
            points: vec![
                Point {
                    x: -100.0,
                    y: 500.0,
                },
                Point { x: 200.0, y: 500.0 },
            ],
            size: 80.0,
        }],
        &path,
        "stroke crossing the canvas edge",
    );

    // Transparent pixels in the layer.
    let mut img = photo("parasols.jpg");
    let w = img.width as usize;
    for (i, p) in img.data.as_chunks_mut::<4>().0.iter_mut().enumerate() {
        if i % w < w / 2 {
            *p = [0, 0, 0, 0];
        }
    }
    let mut doc = Document::from_raster(img.clone(), "a".into());
    erase(&mut doc, &loungers, &path, "half transparent layer");
    let out = layer(&doc);
    assert!(out
        .data
        .as_chunks::<4>()
        .0
        .iter()
        .enumerate()
        .all(|(i, p)| i % w >= w / 2 || p[3] == 0));
    save(
        &out,
        region(&img, 340.0, 420.0, 400.0, 240.0),
        900,
        &format!("{tag}_transparent.jpg"),
    );

    // Tiny and extreme images.
    for (w, h) in [(1u32, 1u32), (3, 3), (40, 7), (4000, 60), (60, 4000)] {
        let mut doc = Document::from_raster(photo_crop(w, h), "t".into());
        let s = Stroke {
            points: vec![Point {
                x: w as f32 / 2.0,
                y: h as f32 / 2.0,
            }],
            size: (w.min(h) as f32 / 2.0).max(1.0),
        };
        erase(&mut doc, &[s], &path, &format!("{w}x{h}"));
    }

    // Whole canvas selected, and nothing to erase.
    let img = photo("couple_beach.jpg");
    let mut doc = Document::from_raster(img.clone(), "a".into());
    doc.select_all().unwrap();
    erase(&mut doc, &[], &path, "select all (whole canvas)");
    doc.deselect().unwrap();
    let e = doc.erase_with_ai(&[], &path).err().unwrap();
    println!("  empty: {e}");
    let e = doc
        .erase_with_ai(
            &[Stroke {
                points: vec![Point { x: -50.0, y: -50.0 }],
                size: 10.0,
            }],
            &path,
        )
        .err()
        .unwrap();
    println!("  outside: {e}");
}

/// A `w` x `h` piece of a photo.
fn photo_crop(w: u32, h: u32) -> Raster {
    let img = photo("couple_beach.jpg");
    img.crop(100, 1500, 2000, 1000).resized(w, h).unwrap()
}

#[test]
#[ignore]
fn stress_eraser_repeated() {
    let (tag, _) = setup();
    let path = model("ERASER_MODEL");
    let img = photo("couple_beach.jpg");
    let mut doc = Document::from_raster(img.clone(), "a".into());
    let mut times = Vec::new();
    for i in 0..30 {
        let x = 100.0 + (i * 29 % 800) as f32;
        let y = 300.0 + (i * 17 % 300) as f32;
        let t = erase(
            &mut doc,
            &[stroke(&img, &[(x, y), (x + 20.0, y + 5.0)], 18.0)],
            &path,
            &format!("run {i}"),
        );
        times.push(t.as_secs_f64());
        if i % 3 == 2 {
            doc.undo().unwrap();
        }
    }
    times.sort_by(f64::total_cmp);
    println!(
        "{tag}: 30 runs, median {:.3} s, max {:.3} s",
        times[15], times[29]
    );
}

fn cut(doc: &mut Document, path: &Path, label: &str) {
    let t = Instant::now();
    let (id, px) = doc.active_image_pixels().unwrap();
    let r = background::cut_out(&px, path).and_then(|c| doc.replace_pixels(id, c));
    match r {
        Ok(()) => println!(
            "  {label}: {:?} ({})",
            t.elapsed(),
            ai::current_provider(path).unwrap_or("?")
        ),
        Err(e) => println!("  {label}: error {e:#}"),
    }
}

#[test]
#[ignore]
fn stress_background() {
    let (tag, _) = setup();
    let path = model("BG_MODEL");
    println!("background {} ({tag})", path.display());
    for name in [
        "dog.jpg",
        "portrait.jpg",
        "pipe.jpg",
        "couple_beach.jpg",
        "panorama.jpg",
        "parasols.jpg",
    ] {
        let img = photo(name);
        let mut doc = Document::from_raster(img, "a".into());
        cut(&mut doc, &path, name);
        let stem = name.trim_end_matches(".jpg");
        save(&layer(&doc), None, 1000, &format!("{tag}_bg_{stem}.jpg"));
    }
    // Detail of the hair.
    let img = photo("portrait.jpg");
    let mut doc = Document::from_raster(img.clone(), "a".into());
    cut(&mut doc, &path, "portrait again (warm)");
    save(
        &layer(&doc),
        region(&img, 0.0, 0.0, 500.0, 500.0),
        1000,
        &format!("{tag}_bg_hair.jpg"),
    );
    // Already cut out (transparent input), scaled and off-canvas layer, tiny images.
    cut(&mut doc, &path, "transparent input");
    let mut doc = Document::from_raster(photo("parasols.jpg"), "base".into());
    doc.add_layer(photo("pipe.jpg"), "top".into()).unwrap();
    let id = doc.state().active;
    doc.set_layer_scale(id, 0.4, true).unwrap();
    doc.set_layer_position(id, -800, -300, true).unwrap();
    cut(&mut doc, &path, "scaled 0.4 off-canvas layer");
    save(
        &doc.composite_full().unwrap(),
        None,
        1000,
        &format!("{tag}_bg_composite.jpg"),
    );
    for (w, h) in [(1u32, 1u32), (3, 3), (4000, 60)] {
        let mut doc = Document::from_raster(photo_crop(w, h), "t".into());
        cut(&mut doc, &path, &format!("{w}x{h}"));
    }
    let mut empty = Document::from_raster(Raster::transparent(50, 50), "e".into());
    cut(&mut empty, &path, "fully transparent");
    // Repeated runs.
    let doc = Document::from_raster(photo("pipe.jpg"), "a".into());
    let t = Instant::now();
    for _ in 0..20 {
        let (_, px) = doc.active_image_pixels().unwrap();
        background::cut_out(&px, &path).unwrap();
    }
    println!("{tag}: 20 runs on 20 MP, {:?} each", t.elapsed() / 20);
}

#[test]
#[ignore]
fn stress_both_models() {
    let (tag, _) = setup();
    let eraser = model("ERASER_MODEL");
    let bg = model("BG_MODEL");
    let img = photo("couple_beach.jpg");
    let mut doc = Document::from_raster(img.clone(), "a".into());
    for i in 0..6 {
        erase(
            &mut doc,
            &[stroke(&img, &[(500.0, 85.0)], 22.0)],
            &eraser,
            &format!("eraser {i}"),
        );
        cut(&mut doc, &bg, &format!("background {i}"));
        doc.undo().unwrap();
    }
    println!("{tag}: both models alternated 6 times");
}

#[test]
#[ignore]
fn stress_eraser_sand() {
    let (tag, _) = setup();
    let path = model("ERASER_MODEL");
    let img = photo("parasols.jpg");
    let mut doc = Document::from_raster(img.clone(), "a".into());
    let loungers = [
        stroke(&img, &[(450.0, 510.0), (635.0, 510.0)], 46.0),
        stroke(&img, &[(450.0, 545.0), (635.0, 545.0)], 46.0),
        stroke(&img, &[(452.0, 578.0), (635.0, 578.0)], 40.0),
    ];
    erase(&mut doc, &loungers, &path, "loungers");
    save(
        &layer(&doc),
        region(&img, 340.0, 420.0, 400.0, 240.0),
        700,
        &format!("{tag}_sand.jpg"),
    );
}

/// Holes over plain background, where the original is the ground truth: mean absolute error
/// (0..255) in the hole and detail kept (mean |Laplacian| after / before, 1 = as sharp).
#[test]
#[ignore]
fn stress_eraser_metric() {
    let (tag, _) = setup();
    let path = model("ERASER_MODEL");
    type Case = (&'static str, &'static [(f32, f32)], f32);
    let cases: [(&str, &[Case]); 5] = [
        (
            "couple_beach.jpg",
            &[
                ("sky", &[(600.0, 100.0)], 60.0),
                ("water", &[(650.0, 450.0), (800.0, 470.0)], 40.0),
                ("sand", &[(400.0, 600.0), (600.0, 610.0)], 50.0),
            ],
        ),
        (
            "parasols.jpg",
            &[
                ("sea", &[(300.0, 60.0), (500.0, 80.0)], 50.0),
                ("sand", &[(150.0, 520.0), (300.0, 560.0)], 60.0),
                ("sand small", &[(850.0, 600.0)], 25.0),
            ],
        ),
        (
            "dog.jpg",
            &[
                ("grass", &[(100.0, 600.0), (300.0, 620.0)], 60.0),
                ("grass small", &[(850.0, 450.0)], 40.0),
                ("grass big", &[(800.0, 560.0), (950.0, 600.0)], 90.0),
            ],
        ),
        (
            "panorama.jpg",
            &[
                ("sea", &[(600.0, 90.0), (700.0, 95.0)], 15.0),
                ("sand", &[(500.0, 130.0), (600.0, 140.0)], 20.0),
                ("sky", &[(500.0, 30.0), (650.0, 30.0)], 15.0),
            ],
        ),
        (
            "pipe.jpg",
            &[
                ("dark bg", &[(750.0, 150.0), (900.0, 250.0)], 70.0),
                ("dark bg small", &[(120.0, 150.0)], 40.0),
                ("cloth", &[(80.0, 560.0), (150.0, 600.0)], 35.0),
            ],
        ),
    ];
    let (mut sum_mae, mut sum_detail, mut n) = (0.0, 0.0, 0.0);
    for (name, list) in cases {
        let img = photo(name);
        for &(label, pts, size) in list {
            let mut doc = Document::from_raster(img.clone(), "a".into());
            let s = stroke(&img, pts, size);
            let t = Instant::now();
            doc.erase_with_ai(std::slice::from_ref(&s), &path).unwrap();
            let dt = t.elapsed();
            let out = layer(&doc);
            // Hole pixels: inside the stroke capsule.
            let r = s.size / 2.0;
            let inside = |x: f32, y: f32| {
                s.points.windows(2).any(|w| seg_dist(x, y, w[0], w[1]) <= r)
                    || (s.points.len() == 1 && (x - s.points[0].x).hypot(y - s.points[0].y) <= r)
            };
            let (w, h) = (img.width as usize, img.height as usize);
            let (mut err, mut lap_a, mut lap_b, mut cnt) = (0f64, 0f64, 0f64, 0f64);
            let x0 = (s.points.iter().map(|p| p.x).fold(f32::MAX, f32::min) - r).max(1.0) as usize;
            let x1 = (s.points.iter().map(|p| p.x).fold(f32::MIN, f32::max) + r).min(w as f32 - 2.0)
                as usize;
            let y0 = (s.points.iter().map(|p| p.y).fold(f32::MAX, f32::min) - r).max(1.0) as usize;
            let y1 = (s.points.iter().map(|p| p.y).fold(f32::MIN, f32::max) + r).min(h as f32 - 2.0)
                as usize;
            let lum = |d: &[u8], i: usize| {
                d[i * 4] as f64 * 0.3 + d[i * 4 + 1] as f64 * 0.59 + d[i * 4 + 2] as f64 * 0.11
            };
            for y in y0..y1 {
                for x in x0..x1 {
                    if !inside(x as f32 + 0.5, y as f32 + 0.5) {
                        continue;
                    }
                    let i = y * w + x;
                    for c in 0..3 {
                        err += (img.data[i * 4 + c] as f64 - out.data[i * 4 + c] as f64).abs();
                    }
                    let lap = |d: &[u8]| {
                        (4.0 * lum(d, i)
                            - lum(d, i - 1)
                            - lum(d, i + 1)
                            - lum(d, i - w)
                            - lum(d, i + w))
                        .abs()
                    };
                    lap_a += lap(&img.data);
                    lap_b += lap(&out.data);
                    cnt += 1.0;
                }
            }
            let mae = err / cnt / 3.0;
            let detail = lap_b / lap_a.max(1e-9);
            println!(
                "  {name:16} {label:14} hole {:>7} px  MAE {mae:5.1}  detail {detail:4.2}  {dt:?}",
                cnt as u64
            );
            sum_mae += mae;
            sum_detail += detail;
            n += 1.0;
            let stem = name.trim_end_matches(".jpg");
            let pad = r * 2.5;
            let k = 1000.0 / img.width as f32;
            save(
                &out,
                region(
                    &img,
                    (x0 as f32 - pad) * k,
                    (y0 as f32 - pad) * k,
                    (x1 - x0) as f32 * k + 2.0 * pad * k,
                    (y1 - y0) as f32 * k + 2.0 * pad * k,
                ),
                400,
                &format!("m_{tag}_{stem}_{}.jpg", label.replace(' ', "_")),
            );
        }
    }
    println!(
        "{tag}: mean MAE {:.2}, mean detail {:.2}",
        sum_mae / n,
        sum_detail / n
    );
}

fn seg_dist(x: f32, y: f32, a: Point, b: Point) -> f32 {
    let (dx, dy) = (b.x - a.x, b.y - a.y);
    let len2 = dx * dx + dy * dy;
    let t = if len2 > 0.0 {
        (((x - a.x) * dx + (y - a.y) * dy) / len2).clamp(0.0, 1.0)
    } else {
        0.0
    };
    (x - (a.x + t * dx)).hypot(y - (a.y + t * dy))
}
