//! App lifecycle hooks for flutter_rust_bridge.

/// Runs once when Dart calls `RustLib.init()`: panics and logs go to the Dart side.
#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
}
