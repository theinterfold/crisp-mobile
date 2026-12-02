//! Host-side replay of recorded `bbapi` requests: `replay <request.bin>...`.
//! Prints the command, the wall time and the decoded response variant of each request.
use std::time::Instant;

fn main() {
    for path in std::env::args().skip(1) {
        let input = std::fs::read(&path).expect("read request");
        let mut out: *mut u8 = std::ptr::null_mut();
        let mut out_len = 0usize;
        let t = Instant::now();
        unsafe { bbspike::spike_bbapi(input.as_ptr(), input.len(), &mut out, &mut out_len) };
        let ms = t.elapsed().as_secs_f64() * 1000.0;
        let bytes = unsafe { std::slice::from_raw_parts(out, out_len) }.to_vec();
        let value = rmpv::decode::read_value(&mut &bytes[..]).expect("decode response");
        let name = value.as_array().and_then(|a| a.first()).and_then(|v| v.as_str()).unwrap_or("?").to_string();
        let detail = if name == "ErrorResponse" { format!("{value}") } else { String::new() };
        println!("{path}: {name} in {ms:.1} ms, {} B {detail}", bytes.len());
        unsafe { bbspike::spike_free(out) };
    }
}
