//! ONNX Runtime plumbing shared by the AI features (background removal, magic eraser).
//!
//! ONNX Runtime is loaded dynamically: `onnxruntime.dll` (DirectML build) + `DirectML.dll`
//! next to the executable on Windows, `libonnxruntime.so` from the onnxruntime-android AAR
//! on Android. `ORT_DYLIB_PATH` overrides the location (used by the tests).
//! Execution providers: DirectML on Windows, XNNPACK on Android; if the accelerated session
//! cannot be created or fails at run time, inference falls back to the CPU provider.
//! Sessions are cached per model file: two on desktop, one on Android (memory).

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Mutex, MutexGuard, OnceLock};

use anyhow::{anyhow, bail, Context, Result};
use ort::environment::Environment;
use ort::session::builder::{GraphOptimizationLevel, SessionBuilder};
use ort::session::Session;

/// Phones: lean memory settings (see `cpu_provider`).
const LOW_MEMORY: bool = cfg!(target_os = "android");

#[cfg(target_os = "android")]
const MAX_SESSIONS: usize = 1;
#[cfg(not(target_os = "android"))]
const MAX_SESSIONS: usize = 2;

struct Loaded {
    path: PathBuf,
    session: Session,
    provider: &'static str,
}

/// Most recently used last.
static SESSIONS: Mutex<Vec<Loaded>> = Mutex::new(Vec::new());
static FORCE_CPU: AtomicBool = AtomicBool::new(false);

fn lock() -> MutexGuard<'static, Vec<Loaded>> {
    SESSIONS.lock().unwrap_or_else(|e| e.into_inner())
}

/// Progress (f32 bits) and cancel request of the running long operation (upscale).
static PROGRESS: AtomicU32 = AtomicU32::new(0);
static CANCEL: AtomicBool = AtomicBool::new(false);

/// Starts a long operation: progress 0, no cancel request.
pub fn begin_long() {
    CANCEL.store(false, Ordering::SeqCst);
    set_progress(0.0);
}

pub fn set_progress(p: f32) {
    PROGRESS.store(p.clamp(0.0, 1.0).to_bits(), Ordering::SeqCst);
}

pub fn progress() -> f32 {
    f32::from_bits(PROGRESS.load(Ordering::SeqCst))
}

pub fn request_cancel() {
    CANCEL.store(true, Ordering::SeqCst);
}

/// Error when the user asked to stop the running operation.
pub fn check_cancel() -> Result<()> {
    if CANCEL.load(Ordering::SeqCst) {
        bail!("operación cancelada");
    }
    Ok(())
}

/// Test hook: skip the accelerated execution provider.
#[allow(dead_code)]
pub fn set_force_cpu(force: bool) {
    FORCE_CPU.store(force, Ordering::SeqCst);
    lock().clear();
}

/// Execution provider of the session loaded from `path`.
#[allow(dead_code)]
pub fn current_provider(path: &Path) -> Option<&'static str> {
    lock().iter().find(|l| l.path == path).map(|l| l.provider)
}

/// Releases the session created from `path` (before deleting the file).
pub fn unload(path: &Path) {
    lock().retain(|l| l.path != path);
}

/// Runs `f` with the (cached) session for `model_path`, on the accelerated provider when
/// `accelerate` is set. If an accelerated session fails, the model is reloaded on the CPU
/// provider and `f` is retried once.
pub fn with_session<T>(
    model_path: &Path,
    accelerate: bool,
    f: impl Fn(&mut Session) -> Result<T>,
) -> Result<T> {
    if !model_path.is_file() {
        bail!("no se encuentra el modelo; descárgalo de nuevo");
    }
    let mut sessions = lock();
    let pos = match sessions.iter().position(|l| l.path == model_path) {
        Some(i) => i,
        None => {
            while sessions.len() >= MAX_SESSIONS {
                sessions.remove(0);
            }
            sessions.push(load(model_path, accelerate)?);
            sessions.len() - 1
        }
    };
    let mut loaded = sessions.remove(pos);
    let result = match f(&mut loaded.session) {
        Err(_) if loaded.provider != "CPU" => {
            // GPU/accelerator failure at run time (driver, unsupported op...): retry on CPU
            // and keep the CPU session for the next calls.
            drop(loaded);
            loaded = load(model_path, false)?;
            f(&mut loaded.session)
        }
        other => other,
    };
    sessions.push(loaded);
    result
}

pub fn ort_err<E: std::fmt::Display>(e: E) -> anyhow::Error {
    anyhow!("error de ONNX Runtime: {e}")
}

fn dylib_path() -> Result<PathBuf> {
    if let Some(p) = std::env::var_os("ORT_DYLIB_PATH") {
        return Ok(PathBuf::from(p));
    }
    #[cfg(windows)]
    {
        // Never fall back to a bare name: Windows ships an old onnxruntime.dll in System32.
        let exe = std::env::current_exe().context("no se encuentra el ejecutable")?;
        let path = exe
            .parent()
            .map(|d| d.join("onnxruntime.dll"))
            .ok_or_else(|| anyhow!("no se encuentra la carpeta del ejecutable"))?;
        if !path.is_file() {
            bail!(
                "falta onnxruntime.dll junto al programa ({}); reinstala la aplicación",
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
            .map_err(|e| format!("no se pudo cargar ONNX Runtime ({}): {e}", path.display()))?
            .with_name("vora")
            .build()
            .map_err(|e| format!("no se pudo iniciar ONNX Runtime: {e}"))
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
        .map_err(ort_err)?
        .with_memory_pattern(!LOW_MEMORY)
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
            .with_execution_providers([
                XNNPACK::default()
                    .with_intra_op_num_threads(n)
                    .build()
                    .error_on_failure(),
                cpu_provider(),
            ])
            .map_err(ort_err)?
            .commit_from_file(path)
            .map_err(ort_err)?;
        Ok((session, "XNNPACK"))
    }
    #[cfg(not(any(windows, target_os = "android")))]
    {
        bail!("sin aceleración en esta plataforma")
    }
}

/// The CPU provider. On Android without the memory arena and memory pattern: activations
/// are freed as soon as possible, which cuts the peak memory to about a third (ISNet 2.3 GB
/// -> 0.65 GB, LaMa 0.95 -> 0.45 GB measured on desktop) for some speed.
fn cpu_provider() -> ort::ep::ExecutionProviderDispatch {
    ort::ep::CPU::default()
        .with_arena_allocator(!LOW_MEMORY)
        .build()
}

fn cpu_session(env: &Environment, path: &Path) -> Result<(Session, &'static str)> {
    let session = base_builder(env)?
        .with_execution_providers([cpu_provider()])
        .map_err(ort_err)?
        .commit_from_file(path)
        .map_err(|e| anyhow!("no se pudo cargar el modelo (archivo dañado o incompatible; bórralo y descárgalo de nuevo): {e}"))?;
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
