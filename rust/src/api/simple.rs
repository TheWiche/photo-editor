#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
    // The default Android logger lets everything through, including ureq's hex dumps of
    // every downloaded chunk, which slowed model downloads to ~100 KB/s on an emulator.
    log::set_max_level(log::LevelFilter::Warn);
}
