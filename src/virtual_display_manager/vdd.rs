//! 高级虚拟显示驱动的受限调用入口。
use hbb_common::{bail, ResultType};
use std::{
    os::windows::process::CommandExt,
    path::PathBuf,
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

pub(crate) const DEVICE: &str = "Virtual Display Driver\0";
const ROOT: &str = r"C:\Program Files\PrivateDeskVdd";

pub(crate) fn valid((w, h, hz): (u32, u32, u32)) -> bool {
    (640..=7680).contains(&w)
        && (640..=7680).contains(&h)
        && u64::from(w) * u64::from(h) <= 33_177_600
        && (24..=240).contains(&hz)
}

pub(crate) fn available() -> bool {
    PathBuf::from(ROOT).join("device.txt").is_file()
        && PathBuf::from(ROOT).join("control.ps1").is_file()
}

fn run(action: &str, target: Option<(u32, u32, u32)>) -> ResultType<()> {
    if !available() {
        bail!("Advanced virtual display driver is not installed.");
    }
    let mut cmd = Command::new(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe");
    cmd.creation_flags(0x08000000)
        .args(["-NoProfile", "-NonInteractive", "-File"])
        .arg(PathBuf::from(ROOT).join("control.ps1"))
        .args(["-Action", action])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    if let Some((w, h, hz)) = target {
        cmd.args([
            "-Width",
            &w.to_string(),
            "-Height",
            &h.to_string(),
            "-Hz",
            &hz.to_string(),
        ]);
    }
    let mut child = cmd.spawn()?;
    let start = Instant::now();
    loop {
        if let Some(status) = child.try_wait()? {
            if !status.success() {
                bail!("Virtual display driver operation failed: {status}");
            }
            return Ok(());
        }
        if start.elapsed() >= Duration::from_secs(8) {
            child.kill()?;
            let _ = child.wait();
            bail!("Virtual display driver operation timed out.");
        }
        thread::sleep(Duration::from_millis(100));
    }
}

pub(crate) fn is_display(name: &str) -> bool {
    super::windows::get_device_names(Some(DEVICE))
        .iter()
        .any(|s| {
            s.trim_end_matches('\0')
                .eq_ignore_ascii_case(name.trim_end_matches('\0'))
        })
}

pub(crate) fn enable(target: (u32, u32, u32)) -> ResultType<String> {
    if !valid(target) {
        bail!("Unsupported virtual display dimensions or refresh rate.");
    }
    let previous = super::windows::get_device_names(Some(DEVICE));
    if !previous.is_empty() {
        bail!("A virtual display from this driver is already active.");
    }
    run("Enable", Some(target))?;
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(8) {
        let names = super::windows::get_device_names(Some(DEVICE));
        if let [name] = names.as_slice() {
            return Ok(name.trim_end_matches('\0').to_owned());
        }
        if names.len() > 1 {
            bail!("Cannot identify a unique virtual display.");
        }
        thread::sleep(Duration::from_millis(250));
    }
    if let Err(e) = disable() {
        hbb_common::log::warn!("Virtual display cleanup failed: {e}");
    }
    bail!("Virtual display did not become active.")
}

pub(crate) fn disable() -> ResultType<()> {
    run("Disable", None)?;
    for _ in 0..20 {
        if super::windows::get_device_names(Some(DEVICE)).is_empty() {
            return Ok(());
        }
        thread::sleep(Duration::from_millis(150));
    }
    bail!("Virtual display is still active.");
}

#[cfg(test)]
mod tests {
    use super::valid;
    #[test]
    fn accepts_custom_modes_within_bounds() {
        assert!(valid((2222, 1334, 100)));
        assert!(valid((1080, 2400, 120)));
        assert!(!valid((7680, 7680, 120)));
        assert!(!valid((1920, 1080, 241)));
    }
}
