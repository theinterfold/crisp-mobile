//! Process-level measurements for the bench report.

/// Peak resident set size of this process in bytes, when the platform exposes it cheaply.
pub(crate) fn peak_rss_bytes() -> Option<u64> {
    #[cfg(any(target_os = "macos", target_os = "ios"))]
    {
        // `ru_maxrss` is in bytes on Apple platforms.
        let mut usage: libc::rusage = unsafe { std::mem::zeroed() };
        if unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut usage) } == 0 {
            return Some(usage.ru_maxrss as u64);
        }
        None
    }
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        // `VmHWM` is the peak resident set size, in kB.
        let status = std::fs::read_to_string("/proc/self/status").ok()?;
        let line = status.lines().find(|l| l.starts_with("VmHWM:"))?;
        let kb: u64 = line.split_whitespace().nth(1)?.parse().ok()?;
        Some(kb * 1024)
    }
    #[cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux", target_os = "android")))]
    {
        None
    }
}
