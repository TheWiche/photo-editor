//! Image engine behind `crate::api::editor`. Everything here is private to the crate; the
//! public FFI contract lives in `api/editor.rs` and only delegates to these modules.

pub mod adjust;
pub mod ai;
pub mod background;
pub mod blend;
pub mod depth;
pub mod document;
pub mod inpaint;
pub mod model;
pub mod paint;
pub mod project;
pub mod raster;
pub mod retouch;
pub mod segment;
pub mod selection;
pub mod text;
pub mod upscale;

#[cfg(test)]
mod stress;
#[cfg(test)]
mod stress_ai;
#[cfg(test)]
mod tests;
