//! Image engine behind `crate::api::editor`. Everything here is private to the crate; the
//! public FFI contract lives in `api/editor.rs` and only delegates to these modules.

pub mod adjust;
pub mod background;
pub mod blend;
pub mod document;
pub mod model;
pub mod raster;

#[cfg(test)]
mod tests;
