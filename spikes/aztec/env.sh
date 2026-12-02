# Source this file: environment for building the spike.
export PATH="$HOME/.cargo/bin:$HOME/development/flutter/bin:$HOME/.foundry/bin:$HOME/Library/Android/sdk/platform-tools:$PATH"
export JAVA_HOME=/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home
export ANDROID_HOME=$HOME/Library/Android/sdk
export ANDROID_NDK_HOME=$HOME/Library/Android/sdk/ndk/28.2.13676358
# Cross-compile the native crate for Android arm64 (API 30).
NDK_BIN="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/darwin-x86_64/bin"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$NDK_BIN/aarch64-linux-android30-clang"
export CC_aarch64_linux_android="$NDK_BIN/aarch64-linux-android30-clang"
export AR_aarch64_linux_android="$NDK_BIN/llvm-ar"
