//! On-demand AI models: description, download (verified) and local storage.
//!
//! * Background removal: ISNet "general use" from DIS (Highly Accurate Dichotomous Image
//!   Segmentation, https://github.com/xuebinqin/DIS), Apache-2.0. ONNX export as published by
//!   the rembg project. Size and SHA-256 checked against the GitHub release asset.
//! * Magic eraser: LaMa (https://github.com/advimman/lama, Apache-2.0), ONNX export from the
//!   OpenCV model zoo (https://huggingface.co/opencv/inpainting_lama, Apache-2.0 LICENSE file;
//!   derived from Carve/LaMa-ONNX, also Apache-2.0). 512x512, 92.6 MB. URL pinned to the
//!   repository commit; size and SHA-256 match the Hugging Face LFS metadata.

use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{bail, Context, Result};
use sha2::{Digest, Sha256};

pub struct ModelSpec {
    pub name: &'static str,
    pub license: &'static str,
    pub file: &'static str,
    pub url: &'static str,
    pub size: u64,
    pub sha256: &'static str,
}

pub const BACKGROUND: ModelSpec = ModelSpec {
    name: "ISNet general-use (DIS)",
    license: "Apache-2.0",
    file: "isnet-general-use.onnx",
    url: "https://github.com/danielgatis/rembg/releases/download/v0.0.0/isnet-general-use.onnx",
    size: 178_648_008,
    sha256: "60920e99c45464f2ba57bee2ad08c919a52bbf852739e96947fbb4358c0d964a",
};

pub const ERASER: ModelSpec = ModelSpec {
    name: "LaMa inpainting (OpenCV Zoo ONNX)",
    license: "Apache-2.0",
    file: "inpainting_lama_2025jan.onnx",
    url: "https://huggingface.co/opencv/inpainting_lama/resolve/aee6d22f0a13e5e35af1c9a1c3afd62841fc6f3f/inpainting_lama_2025jan.onnx",
    size: 92_591_623,
    sha256: "7df918ac3921d3daf0aae1d219776cf0dc4e4935f035af81841b40adcf74fdf2",
};

/// Only one download at a time (per process).
static DOWNLOAD_LOCK: Mutex<()> = Mutex::new(());

pub fn model_file(spec: &ModelSpec, dir: &Path) -> PathBuf {
    dir.join(spec.file)
}

fn part_file(spec: &ModelSpec, dir: &Path) -> PathBuf {
    dir.join(format!("{}.part", spec.file))
}

/// Path of the installed model, `None` when missing or incomplete. Cheap (size check only):
/// the hash is verified when the download finishes, before the file gets its final name.
pub fn installed_path(spec: &ModelSpec, dir: &Path) -> Option<PathBuf> {
    let path = model_file(spec, dir);
    let meta = fs::metadata(&path).ok()?;
    (meta.is_file() && meta.len() == spec.size).then_some(path)
}

// ring is deprecated in rustls only for lacking post-quantum key exchange; that is irrelevant
// for fetching a public, hash-verified file and avoids aws-lc-rs (cmake/NASM) on Android.
#[allow(deprecated)]
fn agent() -> ureq::Agent {
    let tls = ureq::tls::TlsConfig::builder()
        .provider(ureq::tls::TlsProvider::Rustls)
        .root_certs(ureq::tls::RootCerts::WebPki)
        .unversioned_rustls_crypto_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .build();
    ureq::Agent::config_builder()
        .tls_config(tls)
        .timeout_connect(Some(Duration::from_secs(30)))
        // Per read, so slow mobile links are fine as long as data keeps flowing.
        .timeout_recv_body(Some(Duration::from_secs(60)))
        .user_agent("estudio-foto")
        .build()
        .into()
}

/// Downloads the model into `dir` unless already installed. The data goes to a temporary
/// file that is renamed into place only after its size and SHA-256 match, so an interrupted
/// or corrupted download never looks installed. `progress(received, total)` is called often
/// enough for a progress bar (every ~256 KiB) and once at the end.
pub fn download(
    spec: &ModelSpec,
    dir: &Path,
    mut progress: impl FnMut(u64, u64),
) -> Result<PathBuf> {
    let _guard = DOWNLOAD_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(path) = installed_path(spec, dir) {
        progress(spec.size, spec.size);
        return Ok(path);
    }
    fs::create_dir_all(dir).with_context(|| format!("cannot create {}", dir.display()))?;
    let part = part_file(spec, dir);
    let result = fetch_to(spec, &part, &mut progress);
    if result.is_err() {
        let _ = fs::remove_file(&part);
    }
    result?;
    let path = model_file(spec, dir);
    fs::rename(&part, &path).context("cannot move the downloaded model into place")?;
    Ok(path)
}

fn fetch_to(spec: &ModelSpec, part: &Path, progress: &mut impl FnMut(u64, u64)) -> Result<()> {
    let expected = spec.size;
    let response = agent()
        .get(spec.url)
        .call()
        .context("model download failed")?;
    let total = response
        .headers()
        .get("content-length")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(expected);
    if total != expected {
        bail!("unexpected model size {total} (expected {expected})");
    }
    let mut reader = response
        .into_body()
        .into_with_config()
        .limit(expected + 1)
        .reader();
    let mut file =
        File::create(part).with_context(|| format!("cannot create {}", part.display()))?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 256 * 1024];
    let mut received = 0u64;
    let mut reported = 0u64;
    progress(0, total);
    loop {
        let n = reader
            .read(&mut buf)
            .context("model download interrupted")?;
        if n == 0 {
            break;
        }
        received += n as u64;
        if received > expected {
            bail!("model download is larger than expected");
        }
        hasher.update(&buf[..n]);
        file.write_all(&buf[..n])
            .context("cannot write the model file")?;
        if received - reported >= 256 * 1024 || received == total {
            reported = received;
            progress(received, total);
        }
    }
    file.sync_all().context("cannot write the model file")?;
    drop(file);
    if received != expected {
        bail!("model download incomplete ({received} of {expected} bytes)");
    }
    let digest = hex(&hasher.finalize());
    if digest != spec.sha256 {
        bail!("model checksum mismatch ({digest})");
    }
    Ok(())
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// SHA-256 of a file, lowercase hex.
#[cfg(test)]
pub fn sha256_file(path: &Path) -> Result<String> {
    let mut f = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 1 << 20];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex(&hasher.finalize()))
}

pub fn delete(spec: &ModelSpec, dir: &Path) -> Result<()> {
    let _guard = DOWNLOAD_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let path = model_file(spec, dir);
    super::ai::unload(&path);
    for p in [path, part_file(spec, dir)] {
        match fs::remove_file(&p) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e).with_context(|| format!("cannot delete {}", p.display())),
        }
    }
    Ok(())
}
