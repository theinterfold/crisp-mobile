// Barretenberg's prebuilt Android library uses the standard LLVM libc++ (std::__1), not the NDK's
// (std::__ndk1). barretenberg-rs links `-lc++`; on Android point it at the libc++.so the app ships
// in jniLibs (from noir_android's release, API 30+), so the library NEEDs that libc++.so.
fn main() {
    let target = std::env::var("TARGET").unwrap_or_default();
    if target.contains("android") {
        let abi = if target.starts_with("aarch64") { "arm64-v8a" } else { "x86_64" };
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../app/android/app/src/main/jniLibs")
            .join(abi);
        println!("cargo:rustc-link-search=native={}", dir.canonicalize().unwrap_or(dir).display());
    }
    println!("cargo:rerun-if-changed=build.rs");
}
