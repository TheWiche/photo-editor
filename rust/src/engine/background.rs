//! Background removal with ONNX Runtime (ISNet, see `model.rs`).
//!
//! ONNX Runtime is loaded dynamically: `onnxruntime.dll` (DirectML build) + `DirectML.dll`
//! next to the executable on Windows, `libonnxruntime.so` from the onnxruntime-android AAR
//! on Android. `ORT_DYLIB_PATH` overrides the location (used by the tests).
//! Execution providers: DirectML on Windows, XNNPACK on Android; if the accelerated session
//! cannot be created or fails at run time, inference falls back to the CPU provider.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};

use anyhow::{anyhow, bail, Context, Result};
use fast_image_resize::PixelType;
use ort::environment::Environment;
use ort::session::builder::{GraphOptimizationLevel, SessionBuilder};
use ort::session::Session;
use ort::value::Tensor;
use rayon::prelude::*;

use super::raster::{resize_bytes, Raster};

/// ISNet input resolution.
const SIZE: usize = 1024;

struct Loaded {
    path: PathBuf,
    session: Session,
    provider: &'static str,
}

static SESSION: Mutex<Option<Loaded>> = Mutex::new(None);
static FORCE_CPU: AtomicBool = AtomicBool::new(false);

/// Test hook: skip the accelerated execution provider.
#[allow(dead_code)]
pub fn set_force_cpu(force: bool) {
    FORCE_CPU.store(force, Ordering::SeqCst);
    *lock_session() = None;
}

/// Execution provider of the currently loaded session.
#[allow(dead_code)]
pub fn current_provider() -> Option<&'static str> {
    lock_session().as_ref().map(|l| l.provider)
}

fn lock_session() -> std::sync::MutexGuard<'static, Option<Loaded>> {
    SESSION.lock().unwrap_or_else(|e| e.into_inner())
}

/// Releases the session if it was created from `path` (before deleting the file).
pub fn unload(path: &Path) {
    let mut guard = lock_session();
    if guard.as_ref().is_some_and(|l| l.path == path) {
        *guard = None;
    }
}

fn ort_err<E: std::fmt::Display>(e: E) -> anyhow::Error {
    anyhow!("ONNX Runtime: {e}")
}

fn dylib_path() -> Result<PathBuf> {
    if let Some(p) = std::env::var_os("ORT_DYLIB_PATH") {
        return Ok(PathBuf::from(p));
    }
    #[cfg(windows)]
    {
        // Never fall back to a bare name: Windows ships an old onnxruntime.dll in System32.
        let exe = std::env::current_exe().context("cannot locate the executable")?;
        let path = exe
            .parent()
            .map(|d| d.join("onnxruntime.dll"))
            .ok_or_else(|| anyhow!("no exe dir"))?;
        if !path.is_file() {
            bail!(
                "onnxruntime.dll is missing next to the executable ({})",
                path.display()
            );
        }
        Ok(path)
    }
    #[cfg(target_os = "macos")]
    {
        Ok(PathBuf::from("libonnxruntime.dylib"))
    }
    #[cfg(not(any(windows, target_os = "macos")))]
    {
        // Android: packaged in the APK by the onnxruntime-android AAR, found by the linker.
        Ok(PathBuf::from("libonnxruntime.so"))
    }
}

fn environment() -> Result<&'static Environment> {
    static ENV: OnceLock<std::result::Result<Environment, String>> = OnceLock::new();
    ENV.get_or_init(|| {
        let path = dylib_path().map_err(|e| e.to_string())?;
        #[cfg(windows)]
        preload_directml(&path);
        ort::init_from(&path)
            .map_err(|e| format!("cannot load ONNX Runtime from {}: {e}", path.display()))?
            .with_name("estudio_foto")
            .build()
            .map_err(|e| format!("cannot start ONNX Runtime: {e}"))
    })
    .as_ref()
    .map_err(|e| anyhow!("{e}"))
}

/// Windows resolves `DirectML.dll` from the exe directory and then System32, which has an
/// older copy. Loading the one shipped beside onnxruntime.dll first pins the right version.
#[cfg(windows)]
fn preload_directml(ort_path: &Path) {
    if let Some(dml) = ort_path
        .parent()
        .map(|d| d.join("DirectML.dll"))
        .filter(|p| p.is_file())
    {
        // SAFETY: plain DLL load, kept loaded for the lifetime of the process.
        if let Ok(lib) = unsafe { libloading::Library::new(&dml) } {
            std::mem::forget(lib);
        }
    }
}

fn threads() -> usize {
    std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4)
}

fn base_builder(env: &Environment) -> Result<SessionBuilder> {
    Session::builder(env)
        .map_err(ort_err)?
        .with_optimization_level(GraphOptimizationLevel::Level3)
        .map_err(ort_err)?
        .with_intra_threads(threads())
        .map_err(ort_err)
}

/// Session with the platform's accelerated execution provider; errors if it is unavailable.
#[allow(unused_variables)]
fn accelerated_session(env: &Environment, path: &Path) -> Result<(Session, &'static str)> {
    #[cfg(windows)]
    {
        use ort::ep::DirectML;
        // DirectML requires sequential execution and no memory patterns.
        let session = base_builder(env)?
            .with_memory_pattern(false)
            .map_err(ort_err)?
            .with_parallel_execution(false)
            .map_err(ort_err)?
            .with_execution_providers([DirectML::default().build().error_on_failure()])
            .map_err(ort_err)?
            .commit_from_file(path)
            .map_err(ort_err)?;
        Ok((session, "DirectML"))
    }
    #[cfg(target_os = "android")]
    {
        use ort::ep::XNNPACK;
        let n = std::num::NonZeroUsize::new(threads()).unwrap_or(std::num::NonZeroUsize::MIN);
        let session = base_builder(env)?
            .with_intra_op_spinning(false)
            .map_err(ort_err)?
            .with_execution_providers([XNNPACK::default()
                .with_intra_op_num_threads(n)
                .build()
                .error_on_failure()])
            .map_err(ort_err)?
            .commit_from_file(path)
            .map_err(ort_err)?;
        Ok((session, "XNNPACK"))
    }
    #[cfg(not(any(windows, target_os = "android")))]
    {
        bail!("no accelerated execution provider on this platform")
    }
}

fn cpu_session(env: &Environment, path: &Path) -> Result<(Session, &'static str)> {
    let session = base_builder(env)?.commit_from_file(path).map_err(ort_err)?;
    Ok((session, "CPU"))
}

fn load(path: &Path, allow_accel: bool) -> Result<Loaded> {
    let env = environment()?;
    let (session, provider) = if allow_accel && !FORCE_CPU.load(Ordering::SeqCst) {
        accelerated_session(env, path).or_else(|_| cpu_session(env, path))?
    } else {
        cpu_session(env, path)?
    };
    Ok(Loaded {
        path: path.to_path_buf(),
        session,
        provider,
    })
}

fn run(session: &mut Session, input: &[f32]) -> Result<Vec<f32>> {
    let tensor = Tensor::from_array((vec![1i64, 3, SIZE as i64, SIZE as i64], input.to_vec()))
        .map_err(ort_err)?;
    let outputs = session.run(ort::inputs![tensor]).map_err(ort_err)?;
    let (shape, data) = outputs[0].try_extract_tensor::<f32>().map_err(ort_err)?;
    if data.len() < SIZE * SIZE {
        bail!("unexpected model output shape {shape:?}");
    }
    Ok(data[..SIZE * SIZE].to_vec())
}

/// Foreground probability (0..1) at `SIZE` x `SIZE` for a `SIZE` x `SIZE` RGBA image.
fn predict(model_path: &Path, rgba: &[u8]) -> Result<Vec<f32>> {
    if !model_path.is_file() {
        bail!("background model not found at {}", model_path.display());
    }
    // ISNet preprocessing (as in DIS / rembg): x / max(x) - 0.5, NCHW.
    let max = rgba
        .par_chunks(4)
        .map(|p| p[0].max(p[1]).max(p[2]))
        .max()
        .unwrap_or(255)
        .max(1) as f32;
    let plane = SIZE * SIZE;
    let mut input = vec![0f32; 3 * plane];
    let (r, rest) = input.split_at_mut(plane);
    let (g, b) = rest.split_at_mut(plane);
    r.par_iter_mut()
        .zip(g.par_iter_mut())
        .zip(b.par_iter_mut())
        .zip(rgba.par_chunks(4))
        .for_each(|(((r, g), b), p)| {
            *r = p[0] as f32 / max - 0.5;
            *g = p[1] as f32 / max - 0.5;
            *b = p[2] as f32 / max - 0.5;
        });

    let mut guard = lock_session();
    if guard.as_ref().is_some_and(|l| l.path != model_path) {
        *guard = None;
    }
    if guard.is_none() {
        *guard = Some(load(model_path, true)?);
    }
    let loaded = guard.as_mut().expect("session loaded above");
    match run(&mut loaded.session, &input) {
        Ok(out) => Ok(out),
        Err(e) if loaded.provider != "CPU" => {
            // GPU/accelerator failure at run time (driver, unsupported op...): retry on CPU
            // and keep the CPU session for the next calls.
            *guard = None;
            let mut cpu = load(model_path, false)
                .with_context(|| format!("accelerated inference failed: {e}"))?;
            let out = run(&mut cpu.session, &input)?;
            *guard = Some(cpu);
            Ok(out)
        }
        Err(e) => Err(e),
    }
}

/// Returns a copy of `layer` whose alpha is multiplied by the predicted foreground mask.
/// Only the non transparent bounding box is analysed, so a small layer placed on a big
/// canvas gets the full model resolution.
pub fn cut_out(layer: &Raster, model_path: &Path) -> Result<Raster> {
    let (bx, by, bw, bh) = layer
        .opaque_bounds()
        .ok_or_else(|| anyhow!("the layer is empty"))?;
    let region = layer.crop(bx, by, bw, bh);
    let small = resize_bytes(
        &region.data,
        bw,
        bh,
        SIZE as u32,
        SIZE as u32,
        PixelType::U8x4,
        false,
    )?;
    let pred = predict(model_path, &small)?;

    // Normalise to 0..1 like the reference implementation.
    let (lo, hi) = pred
        .par_iter()
        .fold(
            || (f32::MAX, f32::MIN),
            |(lo, hi), &v| (lo.min(v), hi.max(v)),
        )
        .reduce(|| (f32::MAX, f32::MIN), |a, b| (a.0.min(b.0), a.1.max(b.1)));
    let range = (hi - lo).max(1e-6);
    let mask_small: Vec<u8> = pred
        .par_iter()
        .map(|&v| (((v - lo) / range) * 255.0 + 0.5).clamp(0.0, 255.0) as u8)
        .collect();
    let mask = resize_bytes(
        &mask_small,
        SIZE as u32,
        SIZE as u32,
        bw,
        bh,
        PixelType::U8,
        false,
    )?;

    let mut out = layer.clone();
    let w = layer.width as usize;
    let (bx, by, bw) = (bx as usize, by as usize, bw as usize);
    out.data
        .par_chunks_mut(w * 4)
        .enumerate()
        .skip(by)
        .take(bh as usize)
        .for_each(|(y, row)| {
            let mrow = &mask[(y - by) * bw..(y - by + 1) * bw];
            for (px, &m) in row[bx * 4..(bx + bw) * 4]
                .as_chunks_mut::<4>()
                .0
                .iter_mut()
                .zip(mrow)
            {
                px[3] = ((px[3] as u32 * m as u32 + 127) / 255) as u8;
            }
        });
    Ok(out)
}
