//! One C entry point for the Flutter spike: run a msgpack `bbapi` request on native Barretenberg.
//!
//! bb.js talks to every backend the same way: it msgpack-encodes `[[command_name, args]]`, passes the bytes to
//! `backend.call` and decodes the msgpack answer. `bbapi` (barretenberg/cpp/src/barretenberg/bbapi/c_bind.hpp) is that
//! call on the C side, so the page's request bytes go in unchanged and the response bytes come out unchanged.
use std::os::raw::c_void;
use std::sync::Mutex;

extern "C" {
    /// Runs one msgpack command. The output buffer is allocated with `malloc`; the caller frees it.
    fn bbapi(input_in: *const u8, input_len_in: usize, output_out: *mut *mut u8, output_len_out: *mut usize);
}

/// `bbapi` keeps global state (SRS, the Chonk accumulator), so the spike serialises calls like one `bb` process does.
static GATE: Mutex<()> = Mutex::new(());

/// # Safety
/// `input` must be valid for `input_len` bytes; `output` and `output_len` must be valid for writes.
/// Free `*output` with `spike_free`.
#[no_mangle]
pub unsafe extern "C" fn spike_bbapi(input: *const u8, input_len: usize, output: *mut *mut u8, output_len: *mut usize) {
    let _gate = GATE.lock().unwrap_or_else(|e| e.into_inner());
    *output = std::ptr::null_mut();
    *output_len = 0;
    // Barretenberg expects a normal process stack; a Dart isolate thread has a small one. Run on a thread with 256 MiB.
    let (input, input_len, output, output_len) = (input as usize, input_len, output as usize, output_len as usize);
    std::thread::Builder::new()
        .stack_size(256 << 20)
        .spawn(move || bbapi(input as *const u8, input_len, output as *mut *mut u8, output_len as *mut usize))
        .expect("spawn bbapi thread")
        .join()
        .expect("bbapi thread");
}

/// # Safety
/// `ptr` must come from `spike_bbapi`.
#[no_mangle]
pub unsafe extern "C" fn spike_free(ptr: *mut u8) {
    libc::free(ptr as *mut c_void);
}

/// Keeps the `barretenberg-rs` link directives (libbb-external.a, libc++) in the final link.
#[used]
static LINK_ANCHOR: fn() -> barretenberg_rs::Result<barretenberg_rs::backends::FfiBackend> = barretenberg_rs::backends::FfiBackend::new;
