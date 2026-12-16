//! On-demand AI models: description, download (verified) and local storage.
//!
//! Every file is pinned to a repository commit or release and checked against its size and
//! SHA-256. A model may consist of several files (ONNX graph + external weights, or encoder +
//! decoder); they are downloaded one after the other with one combined progress.
//!
//! * Background removal: ISNet "general use" from DIS (Highly Accurate Dichotomous Image
//!   Segmentation, https://github.com/xuebinqin/DIS), Apache-2.0. ONNX export as published by
//!   the rembg project (GitHub release asset).
//! * Magic eraser: LaMa (https://github.com/advimman/lama, Apache-2.0), 32-bit float ONNX
//!   export from https://huggingface.co/Carve/LaMa-ONNX (Apache-2.0). 512x512, 208 MB. Its
//!   output matches the original PyTorch big-lama; the smaller int8 export (OpenCV Zoo) filled
//!   large holes with dark, discoloured patches, so it is not used.
//! * Smart selection: SAM 2.1 Hiera tiny (https://github.com/facebookresearch/sam2; checkpoints
//!   Apache-2.0), 32-bit float ONNX export by onnx-community (Apache-2.0): image encoder +
//!   prompt encoder/mask decoder, each with external weights. Masks match the PyTorch model
//!   (transformers `Sam2Model`) on real photos (IoU >= 0.995). SlimSAM-77 was smaller but left
//!   striped false positives on grass.
//! * Upscaling: Real-ESRGAN general x4v3 (https://github.com/xinntao/Real-ESRGAN, BSD-3-Clause),
//!   ONNX export (128x128 input tiles, BSD-3-Clause) whose output is identical (max difference
//!   1e-5) to the official `realesr-general-x4v3.pth` release weights.
//! * Depth: Depth Anything V2 Small (https://github.com/DepthAnything/Depth-Anything-V2; the
//!   Small model is Apache-2.0, the larger ones are not), 32-bit float ONNX export by
//!   onnx-community (Apache-2.0); output matches transformers' reference within 5e-5.

use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{anyhow, Context, Result};
use sha2::{Digest, Sha256};

/// One downloadable file. `file` is relative to the models folder and may contain a
/// subfolder: ONNX external weights are found by their original name next to the graph.
pub struct ModelFile {
    pub file: &'static str,
    pub url: &'static str,
    pub size: u64,
    pub sha256: &'static str,
}

pub struct ModelSpec {
    pub name: &'static str,
    pub license: &'static str,
    /// The first file is the one passed to the engine (`installed_path`).
    pub files: &'static [ModelFile],
}

impl ModelSpec {
    /// Total download size.
    pub fn size(&self) -> u64 {
        self.files.iter().map(|f| f.size).sum()
    }
}

pub const BACKGROUND: ModelSpec = ModelSpec {
    name: "ISNet general-use (DIS)",
    license: "Apache-2.0",
    files: &[ModelFile {
        file: "isnet-general-use.onnx",
        url: "https://github.com/danielgatis/rembg/releases/download/v0.0.0/isnet-general-use.onnx",
        size: 178_648_008,
        sha256: "60920e99c45464f2ba57bee2ad08c919a52bbf852739e96947fbb4358c0d964a",
    }],
};

pub const ERASER: ModelSpec = ModelSpec {
    name: "LaMa inpainting",
    license: "Apache-2.0",
    files: &[ModelFile {
        file: "lama_fp32.onnx",
        url: "https://huggingface.co/Carve/LaMa-ONNX/resolve/c3c0c9e468934d62e79c329e35d82dd09ff8c444/lama_fp32.onnx",
        size: 208_044_816,
        sha256: "1faef5301d78db7dda502fe59966957ec4b79dd64e16f03ed96913c7a4eb68d6",
    }],
};

macro_rules! sam2 {
    ($f:literal) => {
        concat!(
            "https://huggingface.co/onnx-community/sam2.1-hiera-tiny-ONNX/resolve/",
            "b9034919d2d898944252ac8984061e0efa48ed21/onnx",
            $f
        )
    };
}

pub const SEGMENT: ModelSpec = ModelSpec {
    name: "SAM 2.1 Hiera tiny",
    license: "Apache-2.0",
    files: &[
        ModelFile {
            file: "sam2.1-hiera-tiny/vision_encoder.onnx",
            url: sam2!("/vision_encoder.onnx"),
            size: 354_238,
            sha256: "4f30aacd3aaefbca81a0b7fe4c1fc96345570ea0a6f80ced599493d1b3be2e8c",
        },
        ModelFile {
            file: "sam2.1-hiera-tiny/vision_encoder.onnx_data",
            url: sam2!("/vision_encoder.onnx_data"),
            size: 134_084_864,
            sha256: "e83df9866a5afe68ea7f0f721f18f65137fc3acbf0da1c74e946d363e09c69cc",
        },
        ModelFile {
            file: "sam2.1-hiera-tiny/prompt_encoder_mask_decoder.onnx",
            url: sam2!("/prompt_encoder_mask_decoder.onnx"),
            size: 213_114,
            sha256: "874414704c5d686db7d206a35f6e15d26563d50c8c4468fccc6739bd7e491dcf",
        },
        ModelFile {
            file: "sam2.1-hiera-tiny/prompt_encoder_mask_decoder.onnx_data",
            url: sam2!("/prompt_encoder_mask_decoder.onnx_data"),
            size: 20_958_208,
            sha256: "e9874d900dd4134ed60eab1e97910327c2419e0b2954485d8fd6e7f1a1470f47",
        },
    ],
};

/// Second session of the smart selection, next to the encoder (`SEGMENT.files[0]`).
pub const SEGMENT_DECODER: &str = "prompt_encoder_mask_decoder.onnx";

macro_rules! esrgan {
    ($f:literal) => {
        concat!(
            "https://huggingface.co/TheGuy444/Real-ESRGAN-ONNX/resolve/",
            "4c80f3da1a8a85f0757a9e7f79e08d0307220eb5/onnx",
            $f
        )
    };
}

pub const UPSCALE: ModelSpec = ModelSpec {
    name: "Real-ESRGAN general x4v3",
    license: "BSD-3-Clause",
    files: &[
        ModelFile {
            file: "realesr-general-x4v3/model.onnx",
            url: esrgan!("/model.onnx"),
            size: 42_443,
            sha256: "2d1810f8b75c6a899487decf933697241eafbe6327d7b723674ba6df73a08fda",
        },
        ModelFile {
            file: "realesr-general-x4v3/model.data",
            url: esrgan!("/model.data"),
            size: 4_836_096,
            sha256: "512d0ec9940c2e9d85d27f2952f12a0b77b7841dc22df4ce9f3ea458bc98f37f",
        },
    ],
};

pub const DEPTH: ModelSpec = ModelSpec {
    name: "Depth Anything V2 Small",
    license: "Apache-2.0",
    files: &[ModelFile {
        file: "depth-anything-v2-small.onnx",
        url: "https://huggingface.co/onnx-community/depth-anything-v2-small/resolve/4472b7362082ad9968fee890ca0f1e5aca36b93d/onnx/model.onnx",
        size: 99_060_839,
        sha256: "afb6a5c28f3b6bf1618c6e43f02073ef9dfdc70e937502d51603e57b0a1df10c",
    }],
};

/// Only one download at a time (per process).
static DOWNLOAD_LOCK: Mutex<()> = Mutex::new(());

/// Automatic resumes of an interrupted transfer within one `download` call.
const RETRIES: usize = 3;
const RETRY_DELAY: Duration = if cfg!(test) {
    Duration::from_millis(20)
} else {
    Duration::from_secs(1)
};

pub fn model_file(file: &ModelFile, dir: &Path) -> PathBuf {
    dir.join(file.file)
}

fn part_file(file: &ModelFile, dir: &Path) -> PathBuf {
    dir.join(format!("{}.part", file.file))
}

/// Written next to the file once its SHA-256 has been checked.
fn marker_file(file: &ModelFile, dir: &Path) -> PathBuf {
    dir.join(format!("{}.sha256", file.file))
}

fn file_installed(file: &ModelFile, dir: &Path) -> bool {
    let path = model_file(file, dir);
    fs::metadata(&path).is_ok_and(|m| m.is_file() && m.len() == file.size)
        && fs::read_to_string(marker_file(file, dir)).is_ok_and(|m| m.trim() == file.sha256)
}

/// Path of the installed model (its first file), `None` when any file is missing, incomplete
/// or not verified. Cheap (no hashing): each hash is checked once, before the verification
/// marker is written.
pub fn installed_path(spec: &ModelSpec, dir: &Path) -> Option<PathBuf> {
    spec.files
        .iter()
        .all(|f| file_installed(f, dir))
        .then(|| model_file(&spec.files[0], dir))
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
        .user_agent("vora")
        .build()
        .into()
}

/// Downloads the model into `dir` unless already installed. Each file goes to a `.part` file
/// that is renamed into place only after its size and SHA-256 match. An interrupted transfer
/// is resumed (HTTP range request) automatically a few times, and again on the next call;
/// data that fails verification is deleted. `progress(received, total)` covers all files and
/// is called every ~256 KiB and once at the end.
pub fn download(
    spec: &ModelSpec,
    dir: &Path,
    mut progress: impl FnMut(u64, u64),
) -> Result<PathBuf> {
    let _guard = DOWNLOAD_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let total = spec.size();
    let mut done = 0;
    for file in spec.files {
        let offset = done;
        download_file(file, dir, |received| progress(offset + received, total))?;
        done += file.size;
    }
    progress(total, total);
    Ok(model_file(&spec.files[0], dir))
}

fn download_file(file: &ModelFile, dir: &Path, mut progress: impl FnMut(u64)) -> Result<()> {
    if file_installed(file, dir) {
        progress(file.size);
        return Ok(());
    }
    let path = model_file(file, dir);
    let folder = path.parent().unwrap_or(dir);
    fs::create_dir_all(folder).context("no se pudo crear la carpeta de modelos")?;
    let marker = marker_file(file, dir);
    // A complete file without a valid marker (older version, or damaged): check it.
    if fs::metadata(&path).is_ok_and(|m| m.len() == file.size)
        && sha256_file(&path).is_ok_and(|h| h == file.sha256)
    {
        fs::write(&marker, file.sha256).context("no se pudo guardar el modelo")?;
        progress(file.size);
        return Ok(());
    }
    let _ = fs::remove_file(&marker);
    let _ = fs::remove_file(&path);

    let part = part_file(file, dir);
    let mut attempt = 0;
    loop {
        match fetch_to(file, &part, &mut progress) {
            Ok(()) => break,
            Err(Fetch::Interrupted(_)) if attempt < RETRIES => {
                attempt += 1;
                std::thread::sleep(RETRY_DELAY * attempt as u32);
            }
            Err(Fetch::Interrupted(e)) => {
                // The partial file is kept: the next attempt resumes from it.
                return Err(e.context(
                    "la descarga del modelo se interrumpió; vuelve a intentarlo para continuar",
                ));
            }
            Err(Fetch::Failed(e)) => {
                let _ = fs::remove_file(&part);
                return Err(e);
            }
        }
    }
    fs::rename(&part, &path).context("no se pudo guardar el modelo")?;
    fs::write(&marker, file.sha256).context("no se pudo guardar el modelo")?;
    Ok(())
}

enum Fetch {
    /// Network trouble: the partial data is valid and can be resumed.
    Interrupted(anyhow::Error),
    /// Bad data or a local problem: start again from scratch.
    Failed(anyhow::Error),
}

fn interrupted(e: impl Into<anyhow::Error>) -> Fetch {
    Fetch::Interrupted(e.into().context("sin conexión o servidor no disponible"))
}

fn failed(msg: &str) -> Fetch {
    Fetch::Failed(anyhow!("{msg}"))
}

fn fetch_to(file: &ModelFile, part: &Path, progress: &mut impl FnMut(u64)) -> Result<(), Fetch> {
    let spec = file;
    let expected = spec.size;
    let mut have = fs::metadata(part).map(|m| m.len()).unwrap_or(0);
    if have > expected {
        let _ = fs::remove_file(part);
        have = 0;
    }
    let mut hasher = Sha256::new();
    if have == expected {
        // Fully downloaded earlier, only the check is missing.
        hash_into(part, &mut hasher).map_err(|_| failed("no se pudo leer el modelo descargado"))?;
    } else {
        let mut request = agent().get(spec.url);
        if have > 0 {
            request = request.header("Range", format!("bytes={have}-"));
        }
        let response = match request.call() {
            Ok(r) => r,
            // Range not accepted (file changed on the server?): start again.
            Err(ureq::Error::StatusCode(416)) => {
                let _ = fs::remove_file(part);
                return Err(Fetch::Interrupted(anyhow!("rango no válido")));
            }
            Err(ureq::Error::StatusCode(code)) if code >= 500 => {
                return Err(interrupted(anyhow!("error {code} del servidor")))
            }
            Err(ureq::Error::StatusCode(code)) => {
                return Err(failed(&format!(
                    "el servidor de descarga respondió con el error {code}"
                )))
            }
            Err(e) => return Err(interrupted(e)),
        };
        let resumed = have > 0 && response.status().as_u16() == 206;
        let length = response
            .headers()
            .get("content-length")
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.parse::<u64>().ok());
        let (mut out, mut received);
        if resumed {
            let start = response
                .headers()
                .get("content-range")
                .and_then(|v| v.to_str().ok())
                .and_then(|v| v.strip_prefix("bytes "))
                .and_then(|v| v.split('-').next())
                .and_then(|v| v.parse::<u64>().ok());
            if start != Some(have) {
                let _ = fs::remove_file(part);
                return Err(Fetch::Interrupted(anyhow!("respuesta parcial inesperada")));
            }
            hash_into(part, &mut hasher)
                .map_err(|_| failed("no se pudo leer el modelo descargado"))?;
            out = fs::OpenOptions::new()
                .append(true)
                .open(part)
                .map_err(|_| failed("no se pudo escribir el modelo"))?;
            received = have;
        } else {
            out = File::create(part)
                .map_err(|_| failed("no se pudo escribir el modelo (¿falta espacio?)"))?;
            received = 0;
        }
        if length.is_some_and(|l| received + l != expected) {
            return Err(failed(
                "el archivo del servidor no tiene el tamaño esperado",
            ));
        }
        let mut reader = response
            .into_body()
            .into_with_config()
            .limit(expected + 1)
            .reader();
        let mut buf = vec![0u8; 256 * 1024];
        let mut reported = received;
        progress(received);
        loop {
            let n = match reader.read(&mut buf) {
                Ok(n) => n,
                Err(e) => {
                    let _ = out.sync_all();
                    return Err(interrupted(e));
                }
            };
            if n == 0 {
                break;
            }
            received += n as u64;
            if received > expected {
                return Err(failed(
                    "el archivo del servidor es más grande de lo esperado",
                ));
            }
            hasher.update(&buf[..n]);
            out.write_all(&buf[..n])
                .map_err(|_| failed("no se pudo escribir el modelo (¿falta espacio?)"))?;
            if received - reported >= 256 * 1024 || received == expected {
                reported = received;
                progress(received);
            }
        }
        out.sync_all()
            .map_err(|_| failed("no se pudo escribir el modelo (¿falta espacio?)"))?;
        drop(out);
        if received != expected {
            return Err(interrupted(anyhow!(
                "descarga incompleta ({received} de {expected} bytes)"
            )));
        }
    }
    let digest = hex(&hasher.finalize());
    if digest != spec.sha256 {
        return Err(failed(
            "el modelo descargado está dañado (la verificación SHA-256 no coincide); se ha borrado, vuelve a descargarlo",
        ));
    }
    progress(expected);
    Ok(())
}

fn hash_into(path: &Path, hasher: &mut Sha256) -> std::io::Result<()> {
    let mut f = File::open(path)?;
    let mut buf = vec![0u8; 1 << 20];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            return Ok(());
        }
        hasher.update(&buf[..n]);
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// SHA-256 of a file, lowercase hex.
pub fn sha256_file(path: &Path) -> std::io::Result<String> {
    let mut hasher = Sha256::new();
    hash_into(path, &mut hasher)?;
    Ok(hex(&hasher.finalize()))
}

pub fn delete(spec: &ModelSpec, dir: &Path) -> Result<()> {
    let _guard = DOWNLOAD_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    for file in spec.files {
        let path = model_file(file, dir);
        super::ai::unload(&path);
        for p in [path, part_file(file, dir), marker_file(file, dir)] {
            match fs::remove_file(&p) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e).context("no se pudo borrar el modelo"),
            }
        }
    }
    // Subfolders of multi-file models; ignored when something else is still inside.
    for file in spec.files {
        if let Some(parent) = Path::new(file.file)
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
        {
            let _ = fs::remove_dir(dir.join(parent));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::BufRead;
    use std::net::TcpListener;
    use std::sync::atomic::{AtomicUsize, Ordering};

    /// What the fake server does with request number `n` (0-based) for `data`.
    #[derive(Clone, Copy)]
    enum Serve {
        /// Honour `Range`, send everything.
        Ok,
        /// Honour `Range`, drop the connection after this many bytes.
        Cut(usize),
        /// Ignore `Range`, always send the whole file with 200.
        NoRange,
        Status(u16),
    }

    struct Server {
        url: String,
        requests: Arc<Mutex<Vec<Option<u64>>>>,
    }

    /// Minimal HTTP/1.1 server on localhost; `plan(n)` decides how request `n` is served.
    fn server(data: Vec<u8>, plan: impl Fn(usize) -> Serve + Send + 'static) -> Server {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/model.onnx", listener.local_addr().unwrap());
        let requests: Arc<Mutex<Vec<Option<u64>>>> = Arc::default();
        let log = requests.clone();
        std::thread::spawn(move || {
            let count = AtomicUsize::new(0);
            for stream in listener.incoming() {
                let Ok(mut stream) = stream else { return };
                let mut reader = std::io::BufReader::new(stream.try_clone().unwrap());
                let mut start = None;
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).unwrap_or(0) == 0 || line == "\r\n" {
                        break;
                    }
                    let lower = line.to_ascii_lowercase();
                    if let Some(r) = lower.strip_prefix("range: bytes=") {
                        start = r.trim().trim_end_matches('-').parse::<u64>().ok();
                    }
                }
                log.lock().unwrap().push(start);
                let n = count.fetch_add(1, Ordering::SeqCst);
                let total = data.len();
                let (status, from, cut) = match plan(n) {
                    Serve::Status(code) => {
                        let _ = write!(stream, "HTTP/1.1 {code} Nope\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                        continue;
                    }
                    Serve::NoRange => (200, 0, total),
                    Serve::Ok => (
                        if start.is_some() { 206 } else { 200 },
                        start.unwrap_or(0) as usize,
                        total,
                    ),
                    Serve::Cut(k) => (
                        if start.is_some() { 206 } else { 200 },
                        start.unwrap_or(0) as usize,
                        k,
                    ),
                };
                let body = &data[from..];
                let mut head = format!(
                    "HTTP/1.1 {status} OK\r\nContent-Length: {}\r\nConnection: close\r\n",
                    body.len()
                );
                if status == 206 {
                    head += &format!("Content-Range: bytes {from}-{}/{total}\r\n", total - 1);
                }
                head += "\r\n";
                let _ = stream.write_all(head.as_bytes());
                let _ = stream.write_all(&body[..cut.min(body.len())]);
                let _ = stream.flush();
                // Dropping the stream closes the connection (early, for `Cut`).
            }
        });
        Server { url, requests }
    }

    fn data(len: usize, seed: u32) -> Vec<u8> {
        let mut x = seed.wrapping_mul(2654435761).max(1);
        (0..len)
            .map(|_| {
                x ^= x << 13;
                x ^= x >> 17;
                x ^= x << 5;
                x as u8
            })
            .collect()
    }

    fn file_for(name: &str, url: &str, content: &[u8]) -> ModelFile {
        let mut hasher = Sha256::new();
        hasher.update(content);
        ModelFile {
            file: Box::leak(name.to_string().into_boxed_str()),
            url: Box::leak(url.to_string().into_boxed_str()),
            size: content.len() as u64,
            sha256: Box::leak(hex(&hasher.finalize()).into_boxed_str()),
        }
    }

    fn spec_for(url: &str, content: &[u8]) -> &'static ModelSpec {
        let files = vec![file_for("model.onnx", url, content)];
        Box::leak(Box::new(ModelSpec {
            name: "test",
            license: "MIT",
            files: Box::leak(files.into_boxed_slice()),
        }))
    }

    fn fresh_dir(name: &str) -> PathBuf {
        let dir = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("target")
            .join("test-download")
            .join(name);
        let _ = fs::remove_dir_all(&dir);
        dir
    }

    const LEN: usize = 3 * 1024 * 1024 + 123;

    #[test]
    fn download_into_a_fresh_directory() {
        let content = data(LEN, 1);
        let srv = server(content.clone(), |_| Serve::Ok);
        let spec = spec_for(&srv.url, &content);
        let dir = fresh_dir("fresh").join("nested");
        let mut last = (0, 0);
        let path = download(spec, &dir, |r, t| last = (r, t)).unwrap();
        assert_eq!(last, (LEN as u64, LEN as u64));
        assert_eq!(fs::read(&path).unwrap(), content);
        assert_eq!(installed_path(spec, &dir), Some(path.clone()));
        assert!(!part_file(&spec.files[0], &dir).exists());
        // Installed: no new request.
        download(spec, &dir, |_, _| {}).unwrap();
        assert_eq!(srv.requests.lock().unwrap().len(), 1);
        delete(spec, &dir).unwrap();
        assert!(installed_path(spec, &dir).is_none());
        assert!(!marker_file(&spec.files[0], &dir).exists());
        delete(spec, &dir).unwrap();
    }

    #[test]
    fn interrupted_download_resumes_automatically() {
        let content = data(LEN, 2);
        let srv = server(content.clone(), |n| {
            if n < 2 {
                Serve::Cut(1_000_000)
            } else {
                Serve::Ok
            }
        });
        let spec = spec_for(&srv.url, &content);
        let dir = fresh_dir("resume");
        let path = download(spec, &dir, |_, _| {}).unwrap();
        assert_eq!(fs::read(&path).unwrap(), content);
        assert_eq!(
            *srv.requests.lock().unwrap(),
            vec![None, Some(1_000_000), Some(2_000_000)]
        );
    }

    #[test]
    fn download_that_keeps_failing_is_resumed_on_the_next_call() {
        let content = data(LEN, 3);
        let srv = server(content.clone(), |n| {
            if n <= RETRIES {
                Serve::Cut(500_000)
            } else {
                Serve::Ok
            }
        });
        let spec = spec_for(&srv.url, &content);
        let dir = fresh_dir("retry");
        let err = download(spec, &dir, |_, _| {}).unwrap_err().to_string();
        assert!(err.contains("se interrumpió"), "{err}");
        let kept = fs::metadata(part_file(&spec.files[0], &dir)).unwrap().len();
        assert_eq!(kept, 500_000 * (RETRIES as u64 + 1));
        assert!(installed_path(spec, &dir).is_none());
        let path = download(spec, &dir, |_, _| {}).unwrap();
        assert_eq!(fs::read(&path).unwrap(), content);
        assert_eq!(srv.requests.lock().unwrap().last(), Some(&Some(kept)));
    }

    #[test]
    fn server_ignoring_the_range_starts_over() {
        let content = data(LEN, 4);
        let srv = server(content.clone(), |n| {
            if n == 0 {
                Serve::Cut(700_000)
            } else {
                Serve::NoRange
            }
        });
        let spec = spec_for(&srv.url, &content);
        let dir = fresh_dir("norange");
        let path = download(spec, &dir, |_, _| {}).unwrap();
        assert_eq!(fs::read(&path).unwrap(), content);
    }

    #[test]
    fn corrupt_download_is_deleted() {
        let content = data(LEN, 5);
        let other = data(LEN, 6);
        let srv = server(other, |_| Serve::Ok);
        let spec = spec_for(&srv.url, &content);
        let dir = fresh_dir("corrupt");
        let err = download(spec, &dir, |_, _| {}).unwrap_err().to_string();
        assert!(err.contains("SHA-256"), "{err}");
        assert!(!part_file(&spec.files[0], &dir).exists());
        assert!(!model_file(&spec.files[0], &dir).exists());
        // Wrong size announced by the server.
        let srv = server(data(LEN - 10, 5), |_| Serve::Ok);
        let spec = spec_for(&srv.url, &content);
        let err = download(spec, &dir, |_, _| {}).unwrap_err().to_string();
        assert!(err.contains("tamaño"), "{err}");
        assert!(!part_file(&spec.files[0], &dir).exists());
    }

    #[test]
    fn http_errors_are_reported() {
        let content = data(1000, 7);
        let srv = server(content.clone(), |_| Serve::Status(404));
        let spec = spec_for(&srv.url, &content);
        let dir = fresh_dir("http404");
        let err = download(spec, &dir, |_, _| {}).unwrap_err().to_string();
        assert!(err.contains("404"), "{err}");
        // Server errors are retried, then reported as an interruption.
        let srv = server(content.clone(), |n| {
            if n < 2 {
                Serve::Status(503)
            } else {
                Serve::Ok
            }
        });
        let spec = spec_for(&srv.url, &content);
        download(spec, &dir, |_, _| {}).unwrap();
        // Nobody listening.
        let port = TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap();
        let spec = spec_for(&format!("http://{port}/x"), &content);
        let err = download(spec, &fresh_dir("offline"), |_, _| {})
            .unwrap_err()
            .to_string();
        assert!(err.contains("se interrumpió"), "{err}");
    }

    #[test]
    fn damaged_installed_files_are_detected() {
        let content = data(LEN, 8);
        let srv = server(content.clone(), |_| Serve::Ok);
        let spec = spec_for(&srv.url, &content);
        let dir = fresh_dir("damaged");
        let path = download(spec, &dir, |_, _| {}).unwrap();
        // Truncated: not installed, downloaded again.
        fs::write(&path, &content[..1000]).unwrap();
        assert!(installed_path(spec, &dir).is_none());
        download(spec, &dir, |_, _| {}).unwrap();
        assert_eq!(fs::read(&path).unwrap(), content);
        // Same size, different bytes, no marker (e.g. copied by hand): checked and replaced.
        fs::write(&path, data(LEN, 9)).unwrap();
        fs::remove_file(marker_file(&spec.files[0], &dir)).unwrap();
        assert!(installed_path(spec, &dir).is_none());
        download(spec, &dir, |_, _| {}).unwrap();
        assert_eq!(fs::read(&path).unwrap(), content);
        // A good file without marker (older app version) is accepted without downloading.
        fs::remove_file(marker_file(&spec.files[0], &dir)).unwrap();
        let before = srv.requests.lock().unwrap().len();
        download(spec, &dir, |_, _| {}).unwrap();
        assert_eq!(srv.requests.lock().unwrap().len(), before);
        assert!(installed_path(spec, &dir).is_some());
        // A complete .part left by a crash before the rename.
        fs::rename(&path, part_file(&spec.files[0], &dir)).unwrap();
        fs::remove_file(marker_file(&spec.files[0], &dir)).unwrap();
        download(spec, &dir, |_, _| {}).unwrap();
        assert_eq!(srv.requests.lock().unwrap().len(), before);
        assert_eq!(fs::read(&path).unwrap(), content);
    }

    #[test]
    fn multi_file_models_download_with_one_progress() {
        let (a, b) = (data(LEN, 11), data(2 * LEN, 12));
        let sa = server(a.clone(), |_| Serve::Ok);
        let sb = server(b.clone(), |n| {
            if n == 0 {
                Serve::Cut(800_000)
            } else {
                Serve::Ok
            }
        });
        let files = vec![
            file_for("multi/graph.onnx", &sa.url, &a),
            file_for("multi/graph.onnx_data", &sb.url, &b),
        ];
        let spec: &'static ModelSpec = Box::leak(Box::new(ModelSpec {
            name: "test",
            license: "MIT",
            files: Box::leak(files.into_boxed_slice()),
        }));
        assert_eq!(spec.size(), 3 * LEN as u64);
        let dir = fresh_dir("multi");
        let mut seen = Vec::new();
        let path = download(spec, &dir, |r, t| seen.push((r, t))).unwrap();
        assert_eq!(path, dir.join("multi").join("graph.onnx"));
        assert!(
            seen.windows(2).all(|w| w[0].0 <= w[1].0),
            "progress goes back"
        );
        assert!(seen.iter().all(|&(_, t)| t == spec.size()));
        assert_eq!(seen.last(), Some(&(spec.size(), spec.size())));
        assert_eq!(fs::read(dir.join("multi/graph.onnx_data")).unwrap(), b);
        assert_eq!(installed_path(spec, &dir), Some(path.clone()));
        // The second file was resumed after the cut.
        assert_eq!(*sb.requests.lock().unwrap(), vec![None, Some(800_000)]);
        // One file missing: the model is not installed; only that file is fetched again.
        fs::remove_file(dir.join("multi/graph.onnx_data")).unwrap();
        assert!(installed_path(spec, &dir).is_none());
        download(spec, &dir, |_, _| {}).unwrap();
        assert_eq!(sa.requests.lock().unwrap().len(), 1);
        delete(spec, &dir).unwrap();
        assert!(!dir.join("multi").exists());
    }

    /// Real servers: fresh download of every shipped model, then a resume from half the file.
    /// `cargo test --release -- --ignored --nocapture real_model_downloads`
    #[test]
    #[ignore]
    fn real_model_downloads() {
        for spec in [&ERASER, &BACKGROUND, &SEGMENT, &UPSCALE, &DEPTH] {
            let dir = fresh_dir(spec.name);
            let t = std::time::Instant::now();
            download(spec, &dir, |_, _| {}).unwrap();
            println!("{}: fresh download {:?}", spec.name, t.elapsed());
            for f in spec.files {
                assert_eq!(sha256_file(&model_file(f, &dir)).unwrap(), f.sha256);
            }
            // The biggest file interrupted at half: resumed with a range request.
            let (i, f) = spec
                .files
                .iter()
                .enumerate()
                .max_by_key(|(_, f)| f.size)
                .unwrap();
            let offset: u64 = spec.files[..i].iter().map(|f| f.size).sum();
            fs::remove_file(marker_file(f, &dir)).unwrap();
            fs::rename(model_file(f, &dir), part_file(f, &dir)).unwrap();
            let half = f.size / 2;
            File::options()
                .write(true)
                .open(part_file(f, &dir))
                .unwrap()
                .set_len(half)
                .unwrap();
            let mut seen = Vec::new();
            let t = std::time::Instant::now();
            let path = download(spec, &dir, |r, _| seen.push(r)).unwrap();
            println!("{}: resumed in {:?}", spec.name, t.elapsed());
            assert!(seen.contains(&(offset + half)), "{seen:?}");
            assert_eq!(installed_path(spec, &dir), Some(path));
            fs::remove_dir_all(&dir).unwrap();
        }
    }

    /// A damaged model file gives a readable error instead of a crash.
    #[test]
    #[ignore]
    fn damaged_model_file_is_reported() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("target")
            .join("dl");
        if std::env::var_os("ORT_DYLIB_PATH").is_none() {
            std::env::set_var(
                "ORT_DYLIB_PATH",
                root.join("ortbin").join("onnxruntime.dll"),
            );
        }
        let dir = fresh_dir("bad-model");
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("bad.onnx");
        fs::write(&path, data(100_000, 10)).unwrap();
        for accelerate in [true, false] {
            let err = super::super::ai::with_session(&path, accelerate, |_| Ok(()))
                .unwrap_err()
                .to_string();
            assert!(err.contains("dañado"), "{err}");
        }
    }
}
