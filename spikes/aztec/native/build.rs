// Barretenberg's prebuilt Android library uses the standard LLVM libc++ (std::__1), not the NDK's. barretenberg-rs links
// `-lc++`; on Android this points the linker at the libc++.so that the app ships in jniLibs (same approach as crisp_core).
fn main() {
    let target = std::env::var("TARGET").unwrap_or_default();
    if target.contains("android") {
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../app/android/app/src/main/jniLibs/arm64-v8a");
        println!("cargo:rustc-link-search=native={}", dir.canonicalize().unwrap_or(dir).display());
    }
    println!("cargo:rerun-if-changed=build.rs");
}
