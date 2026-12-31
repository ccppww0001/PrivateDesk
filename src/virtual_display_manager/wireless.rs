//! 无线副屏只接管本连接新建的唯一一块虚拟显示器。
use super::{amyuni_idd, vdd, windows, AMYUNI_IDD_DEVICE_STRING};
use hbb_common::{bail, log, ResultType};
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, Ordering};

mod dpi;
mod modes;

// 驱动只提供“移除一块屏幕”，没有按设备名拔出的接口。
static ACTIVE: AtomicBool = AtomicBool::new(false);

pub(crate) fn active() -> bool {
    ACTIVE.load(Ordering::Acquire)
}

pub(crate) struct Lease {
    name: String,
    advanced: bool,
    restore_scale: Option<u32>,
}

// 只在驱动枚举的真实组合中匹配，优先宽高比、像素尺寸，最后选择最接近的刷新率。
fn select_mode((w, h, hz): (u32, u32, u32), modes: &Value) -> (u32, u32, u32) {
    if w == 0 || h == 0 {
        return (1920, 1080, 0);
    }
    let available: Vec<(u32, u32, u32)> = serde_json::from_value(modes.clone()).unwrap_or_default();
    available
        .into_iter()
        .filter(|&(x, y, _)| x > 0 && y > 0)
        .min_by_key(|&(x, y, r)| {
            let ratio =
                ((x as f64 * h as f64 / (y as f64 * w as f64)).ln().abs() * 1000.).round() as u64;
            (
                ratio,
                u64::from(x.abs_diff(w)) + u64::from(y.abs_diff(h)),
                r.abs_diff(hz),
                r > hz,
            )
        })
        .unwrap_or((1920, 1080, 0))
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
            advanced: vdd::available(),
            restore_scale: None,
        };
        if crate::privacy_mode::is_in_privacy_mode() || amyuni_idd::get_monitor_count() != 0 {
            bail!("Exit privacy mode and disconnect existing virtual displays first.");
        }
        if lease.advanced {
            let (w, h, hz) = target;
            let mode = if w == 0 || h == 0 {
                (1920, 1080, 60)
            } else {
                (w, h, if hz == 0 { 60 } else { hz })
            };
            lease.name = vdd::enable(mode)?;
            lease.apply_custom(mode)?;
            return Ok(lease);
        }
        // 复用已签名驱动的安装和首帧稳定检查，不执行隐私模式的主屏切换和物理屏禁用。
        if amyuni_idd::prepare_privacy_monitor(|| false)?.is_none() {
            bail!("Another virtual display is already attached.");
        }
        let names = windows::get_device_names(Some(AMYUNI_IDD_DEVICE_STRING));
        let [device] = names.as_slice() else {
            bail!("Cannot identify a single new wireless display.");
        };
        lease.name = device.trim_end_matches('\0').to_owned();
        modes::verify_extended(&lease.name)?;
        let current = modes::describe(&lease.name)?;
        let (w, h, hz) = select_mode(target, &current["modes"]);
        if current["width"] != w || current["height"] != h || (hz != 0 && current["hz"] != hz) {
            modes::apply(&lease.name, w, h, hz)?;
        }
        modes::verify_extended(&lease.name)?;
        Ok(lease)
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
        data["custom"] = json!(self.advanced);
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
            if self.advanced {
                let mode = (width, height, hz);
                if !vdd::valid(mode) {
                    bail!("Invalid display mode.");
                }
                // 新模式需要重新枚举驱动，不能复用之前的 DISPLAY 编号。
                if !previous["modes"]
                    .as_array()
                    .is_some_and(|all| all.contains(&json!(mode)))
                {
                    self.detach()?;
                    self.name = vdd::enable(mode)?;
                }
                self.apply_custom(mode)?;
            } else {
                modes::apply(&self.name, width, height, hz)?;
                modes::verify_extended(&self.name)?;
            }
        }
        if scale > 0 && (self.advanced || previous["dpi"] != scale) {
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
        if self.advanced && !self.name.is_empty() {
            if vdd::is_display(&self.name) {
                modes::verify_extended(&self.name)?;
                if let Some(scale) = self.restore_scale.take() {
                    if let Err(e) = dpi::set(&self.name, scale) {
                        log::warn!("Display scaling restore: {}", e);
                    }
                }
            }
            vdd::disable()?;
            self.name.clear();
            return Ok(());
        }
        if self.name.is_empty() || !amyuni_idd::is_my_display(&self.name) {
            self.name.clear();
            return Ok(());
        }
        if windows::get_device_names(None).len() < 2 || amyuni_idd::get_monitor_count() != 1 {
            bail!("The wireless display cannot be removed safely after a topology change.");
        }
        if let Some(scale) = self.restore_scale.take() {
            if let Err(e) = dpi::set(&self.name, scale) {
                log::warn!("Could not restore wireless display scaling: {}", e);
            }
        }
        amyuni_idd::recover_privacy_monitor(&self.name)?;
        self.name.clear();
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

    #[test]
    fn wireless_screen_matches_aspect_size_and_real_refresh() {
        let list = json!([
            [1920, 1080, 60],
            [1920, 1200, 60],
            [2560, 1600, 120],
            [2560, 1600, 60]
        ]);
        assert_eq!(select_mode((2560, 1600, 120), &list), (2560, 1600, 120));
        assert_eq!(select_mode((2000, 1250, 90), &list), (1920, 1200, 60));
        assert_eq!(select_mode((0, 0, 0), &list), (1920, 1080, 0));
    }

    #[test]
    #[ignore = "Installs the signed Amyuni driver on a disposable Windows runner"]
    fn extend_then_restore() -> ResultType<()> {
        if std::env::var("GITHUB_ACTIONS").as_deref() != Ok("true") {
            bail!("Requires a disposable hosted runner");
        }
        let before = windows::get_device_names(None);
        assert!(!before.is_empty());
        assert_eq!(amyuni_idd::get_monitor_count(), 0);
        let mut lease = Lease::open((0, 0, 0))?;
        assert!(Lease::open((0, 0, 0)).is_err());
        let during = windows::get_device_names(None);
        assert_eq!(during.len(), before.len() + 1);
        assert!(before.iter().all(|name| during.contains(name)));
        let info = lease.describe()?;
        assert_eq!(info["width"], 1920);
        assert_eq!(info["height"], 1080);
        assert!(lease.configure(1, 1, 1, 0).is_err());
        if lease.advanced {
            assert_eq!(info["custom"], true);
            lease.configure(2222, 1334, 100, 0)?;
            let now = lease.describe()?;
            assert_eq!(now["width"], 2222);
            assert_eq!(now["hz"], 100);
        }
        lease.configure(1600, 900, if lease.advanced { 60 } else { 0 }, 0)?;
        let info = lease.describe()?;
        assert_eq!(info["width"], 1600);
        assert_eq!(info["height"], 900);
        println!(
            "Extended desktop verified. Mode count {}, scale count {}",
            info["modes"].as_array().map_or(0, Vec::len),
            info["scales"].as_array().map_or(0, Vec::len)
        );
        drop(lease);
        assert_eq!(amyuni_idd::get_monitor_count(), 0);
        assert_eq!(windows::get_device_names(None), before);
        Ok(())
    }
}
