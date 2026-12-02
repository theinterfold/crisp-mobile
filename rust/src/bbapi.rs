//! Barretenberg's msgpack command entry point, for the Aztec engine.
//!
//! bb.js talks to every backend the same way: it msgpack-encodes `[[command_name, args]]`, passes the bytes to `backend.call` and
//! decodes the msgpack answer. `bbapi` (barretenberg/cpp/src/barretenberg/bbapi/c_bind.hpp) is that call on the C side. The app's
//! WebView sends the bytes bb.js would give to its WASM module, and the answer goes back unchanged. It is the same Barretenberg,
//! with the same SRS, that proves the ballots ([`crate::prover`]), so a phone loads one copy of both.

use std::os::raw::c_void;

use anyhow::{anyhow, bail, Result};

extern "C" {
    /// Runs one msgpack command. The output buffer is allocated with `malloc`; the caller frees it.
    fn bbapi(input_in: *const u8, input_len_in: usize, output_out: *mut *mut u8, output_len_out: *mut usize);
}

/// Barretenberg expects a normal process stack; a pool thread has a small one.
const STACK_BYTES: usize = 256 << 20;

/// Runs one `bbapi` request and returns the msgpack response.
///
/// Calls are serialized with the ballot prover: `bbapi` keeps process-global state (the SRS, the ClientIVC accumulator), like one
/// `bb` process. The output slots are zeroed before the call: with uninitialised slots `bbapi` crashed in `msgpack_encode_buffer`.
pub(crate) fn call(input: Vec<u8>) -> Result<Vec<u8>> {
    let _guard = crate::prover::bb_lock();
    std::thread::Builder::new()
        .stack_size(STACK_BYTES)
        .spawn(move || -> Result<Vec<u8>> {
            let mut output: *mut u8 = std::ptr::null_mut();
            let mut output_len: usize = 0;
            // SAFETY: `input` is valid for `input.len()` bytes and the two output slots are valid for writes.
            unsafe { bbapi(input.as_ptr(), input.len(), &mut output, &mut output_len) };
            if output.is_null() {
                bail!("bbapi returned no output");
            }
            // SAFETY: bbapi returned `output_len` bytes at `output`, allocated with `malloc`.
            let response = unsafe { std::slice::from_raw_parts(output, output_len) }.to_vec();
            // SAFETY: `output` came from bbapi's `malloc`, and is not used again.
            unsafe { libc::free(output as *mut c_void) };
            Ok(response)
        })
        .map_err(|e| anyhow!("spawning the bbapi thread: {e}"))?
        .join()
        .map_err(|_| anyhow!("the bbapi thread panicked"))?
}
