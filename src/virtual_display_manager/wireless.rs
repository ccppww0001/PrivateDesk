//! 无线副屏只接管本连接新建的唯一一块虚拟显示器。
use super::{amyuni_idd, vdd};
use hbb_common::{bail, log, ResultType};
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, Ordering};

mod dpi;
mod modes;

// 驱动共用显示模式配置，只允许一个无线副屏会话。
static ACTIVE: AtomicBool = AtomicBool::new(false);

pub(crate) fn active() -> bool {
    ACTIVE.load(Ordering::Acquire)
}

pub(crate) struct Lease {
    name: String,
    device: Option<vdd::Device>,
    restore_scale: Option<u32>,
}

impl Lease {
    pub(crate) fn open(target: (u32, u32, u32)) -> ResultType<Self> {
        if ACTIVE
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            bail!("A wireless display is already in use.");
        }
        let mut lease = Self {
            name: String::new(),
            device: None,
            restore_scale: None,
        };
        if crate::privacy_mode::is_in_privacy_mode() || amyuni_idd::get_monitor_count() != 0 {
            bail!("Exit privacy mode and disconnect existing virtual displays first.");
        }
        let (w, h, hz) = target;
        let mode = if w == 0 && h == 0 {
            (1920, 1080, 60)
        } else {
            (w, h, if hz == 0 { 60 } else { hz })
        };
        lease.attach(mode)?;
        Ok(lease)
    }

    fn attach(&mut self, mode: (u32, u32, u32)) -> ResultType<()> {
        let (device, name) = vdd::Device::open(mode)?;
        self.device = Some(device);
        self.name = name;
        if let Err(error) = self.apply_custom(mode) {
            self.detach()?;
            return Err(error);
        }
        Ok(())
    }

    fn apply_custom(&self, (w, h, hz): (u32, u32, u32)) -> ResultType<()> {
        modes::apply(&self.name, w, h, hz)?;
        modes::verify_extended(&self.name)?;
        let actual = modes::describe(&self.name)?;
        if actual["width"] != w || actual["height"] != h || actual["hz"] != hz {
            bail!("Windows did not apply the requested display mode.");
        }
        Ok(())
    }

    pub(crate) fn detached(&self) -> bool {
        self.name.is_empty()
    }

    pub(crate) fn matches(&self, name: &str) -> bool {
        name.trim_end_matches('\0').eq_ignore_ascii_case(&self.name)
    }

    pub(crate) fn describe(&self) -> ResultType<Value> {
        modes::verify_extended(&self.name)?;
        let mut data = modes::describe(&self.name)?;
        let (current, choices) = dpi::options(&self.name).unwrap_or_default();
        data["dpi"] = json!(current);
        data["scales"] = json!(choices);
        Ok(data)
    }

    pub(crate) fn configure(
        &mut self,
        width: u32,
        height: u32,
        hz: u32,
        scale: u32,
    ) -> ResultType<()> {
        let previous = self.describe()?;
        if previous["width"] != width || previous["height"] != height || previous["hz"] != hz {
            let mode = (width, height, hz);
            if !vdd::valid(mode) {
                bail!("Invalid display mode.");
            }
            if previous["modes"]
                .as_array()
                .is_some_and(|all| all.contains(&json!(mode)))
            {
                self.apply_custom(mode)?;
            } else {
                // 释放旧设备后按新参数创建，显示器编号有可能变化。
                self.detach()?;
                self.attach(mode)?;
            }
        }
        if scale > 0 {
            let (before, _) = dpi::options(&self.name)?;
            if before == scale {
                return Ok(());
            }
            self.restore_scale.get_or_insert(before);
            dpi::set(&self.name, scale)?;
        }
        Ok(())
    }

    pub(crate) fn detach(&mut self) -> ResultType<()> {
        if let Some(device) = self.device.take() {
            if let Some(scale) = self.restore_scale.take() {
                if vdd::is_display(&self.name) {
                    if let Err(e) = dpi::set(&self.name, scale) {
                        log::warn!("Display scaling restore: {}", e);
                    }
                }
            }
            self.name.clear();
            device.close()?;
        }
        Ok(())
    }
}

impl Drop for Lease {
    fn drop(&mut self) {
        if let Err(err) = self.detach() {
            log::warn!("Could not release wireless display: {}", err);
        }
        ACTIVE.store(false, Ordering::Release);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    use super::super::windows;

    #[test]
    #[ignore = "Creates a software display on a disposable Windows runner"]
    fn extend_then_restore() -> ResultType<()> {
        if std::env::var("GITHUB_ACTIONS").as_deref() != Ok("true") {
            bail!("Requires a disposable hosted runner");
        }
        let before = windows::get_device_names(None);
        assert!(!before.is_empty());
        assert_eq!(
            vdd::available(),
            std::env::var_os("PD_EXPECT_SWD").is_some()
        );
        if !vdd::available() {
            // 驱动缺失时不再悄悄创建固定 60 Hz 的兼容屏。
            assert!(Lease::open((2560, 1600, 120)).is_err());
            assert_eq!(windows::get_device_names(None), before);
            return Ok(());
        }
        let mut lease = Lease::open((2560, 1600, 120))?;
        assert!(Lease::open((0, 0, 0)).is_err());
        assert!(lease.configure(1, 1, 1, 0).is_err());
        for (w, h, hz) in [
            (2560, 1600, 120),
            (2222, 1334, 100),
            (1080, 2400, 144),
            (1920, 1080, 240),
        ] {
            lease.configure(w, h, hz, 0)?;
            let info = lease.describe()?;
            assert_eq!(info["width"], w);
            assert_eq!(info["height"], h);
            assert_eq!(info["hz"], hz);
            let during = windows::get_device_names(None);
            assert_eq!(during.len(), before.len() + 1);
            assert!(before.iter().all(|name| during.contains(name)));
            println!("Windows applied {w}x{h} @ {hz} Hz");
        }
        drop(lease);
        assert_eq!(windows::get_device_names(None), before);
        Ok(())
    }
}
