//! 每个会话持有自己的软件设备。进程退出时 Windows 自动撤掉屏幕，不停用正在使用的适配器。
use ::windows::{
    core::{w, HRESULT, PCWSTR},
    Win32::Devices::Enumeration::Pnp::{
        SWDeviceCapabilitiesDriverRequired, SWDeviceCapabilitiesRemovable,
        SWDeviceCapabilitiesSilentInstall, SwDeviceClose, SwDeviceCreate, HSWDEVICE,
        SW_DEVICE_CREATE_INFO,
    },
};
use hbb_common::{bail, ResultType};
use std::{
    ffi::c_void,
    fs,
    path::Path,
    sync::atomic::{AtomicI32, Ordering},
    thread,
    time::{Duration, Instant},
};
use winreg::{enums::HKEY_LOCAL_MACHINE, RegKey};

pub(crate) const DEVICE: &str = "Virtual Display Driver\0";
const ROOT: &str = r"C:\Program Files\PrivateDeskVdd";

pub(crate) fn valid((w, h, hz): (u32, u32, u32)) -> bool {
    (640..=7680).contains(&w)
        && (640..=7680).contains(&h)
        && u64::from(w) * u64::from(h) <= 33_177_600
        && (24..=240).contains(&hz)
}

pub(crate) fn available() -> bool {
    let root = Path::new(ROOT);
    root.join("swd.ready").is_file()
        && root.join("defaults.xml").is_file()
        && RegKey::predef(HKEY_LOCAL_MACHINE)
            .open_subkey(r"SOFTWARE\MikeTheTech\VirtualDisplayDriver")
            .and_then(|key| key.get_value::<String, _>("VDDPATH"))
            .is_ok_and(|path| path.eq_ignore_ascii_case(ROOT))
}

pub(crate) fn is_display(name: &str) -> bool {
    super::windows::get_device_names(Some(DEVICE))
        .iter()
        .any(|s| {
            s.trim_end_matches('\0')
                .eq_ignore_ascii_case(name.trim_end_matches('\0'))
        })
}

// 回调可能早于 SwDeviceCreate 返回。上下文在堆上的地址不变，SwDeviceClose 返回后才释放。
unsafe extern "system" fn created(
    _: HSWDEVICE,
    result: HRESULT,
    context: *const c_void,
    _: PCWSTR,
) {
    if let Some(status) = (context as *const AtomicI32).as_ref() {
        status.store(result.0, Ordering::Release);
    }
}

pub(crate) struct Device {
    handle: usize,
    status: Box<AtomicI32>,
}

impl Drop for Device {
    fn drop(&mut self) {
        unsafe {
            SwDeviceClose(HSWDEVICE(self.handle as _));
        }
    }
}

impl Device {
    pub(crate) fn open((w, h, hz): (u32, u32, u32)) -> ResultType<(Self, String)> {
        if !available() {
            bail!("Advanced display driver is not ready. Reinstall PrivateDesk with the display driver selected.");
        }
        if !valid((w, h, hz)) {
            bail!("Unsupported virtual display dimensions or refresh rate.");
        }
        if !super::windows::get_device_names(Some(DEVICE)).is_empty() {
            bail!("Another virtual display from this driver is already active.");
        }
        let root = Path::new(ROOT);
        let defaults = fs::read_to_string(root.join("defaults.xml"))?;
        let Some((before, after)) = defaults.split_once("</resolutions>") else {
            bail!("Invalid driver configuration");
        };
        // 每次从经过校验的默认模板生成，避免长时间使用后积累过期模式。
        let xml=format!("{before}<resolution><width>{w}</width><height>{h}</height><refresh_rate>{hz}</refresh_rate></resolution></resolutions>{after}");
        fs::write(root.join("vdd_settings.xml"), xml)?;
        let info = SW_DEVICE_CREATE_INFO {
            cbSize: std::mem::size_of::<SW_DEVICE_CREATE_INFO>() as _,
            pszInstanceId: w!("Display"),
            pszzHardwareIds: w!("MttVDD\0"),
            pszDeviceDescription: w!("PrivateDesk"),
            CapabilityFlags: (SWDeviceCapabilitiesRemovable.0
                | SWDeviceCapabilitiesSilentInstall.0
                | SWDeviceCapabilitiesDriverRequired.0) as u32,
            ..Default::default()
        };
        let status = Box::new(AtomicI32::new(i32::MIN));
        let handle = unsafe {
            SwDeviceCreate(
                w!("PrivateDesk"),
                w!("HTREE\\ROOT\\0"),
                &info,
                None,
                Some(created),
                Some((&*status as *const AtomicI32).cast()),
            )?
        };
        let device = Self {
            handle: handle.0 as usize,
            status,
        };
        let start = Instant::now();
        while start.elapsed() < Duration::from_secs(12) {
            let result = device.status.load(Ordering::Acquire);
            if result != i32::MIN {
                if result < 0 {
                    bail!("Windows could not create the display (0x{:08X}).", result);
                }
                let names = super::windows::get_device_names(Some(DEVICE));
                if let [name] = names.as_slice() {
                    return Ok((device, name.trim_end_matches('\0').to_owned()));
                }
                if names.len() > 1 {
                    bail!("Cannot identify a unique virtual display.");
                }
            }
            thread::sleep(Duration::from_millis(150));
        }
        bail!("Windows did not activate the virtual monitor. Check the display driver on the host.")
    }

    pub(crate) fn close(self) -> ResultType<()> {
        drop(self);
        // PnP 异步移除旧输出，等名称消失后才允许下一次枚举。
        for _ in 0..40 {
            if super::windows::get_device_names(Some(DEVICE)).is_empty() {
                return Ok(());
            }
            thread::sleep(Duration::from_millis(100));
        }
        bail!("Windows is still releasing the previous display.")
    }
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
