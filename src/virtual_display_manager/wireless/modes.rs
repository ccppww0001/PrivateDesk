use std::{mem, ptr};

use hbb_common::{anyhow::bail, ResultType};
use serde_json::{json, Value};
use winapi::um::{
    wingdi::{
        DEVMODEW, DISPLAY_DEVICEW, DISPLAY_DEVICE_ACTIVE, DISPLAY_DEVICE_ATTACHED_TO_DESKTOP,
        DISPLAY_DEVICE_MIRRORING_DRIVER, DISPLAY_DEVICE_PRIMARY_DEVICE, DM_DISPLAYFREQUENCY,
        DM_PELSHEIGHT, DM_PELSWIDTH,
    },
    winuser::{
        ChangeDisplaySettingsExW, EnumDisplayDevicesW, EnumDisplaySettingsW, CDS_TEST,
        DISP_CHANGE_SUCCESSFUL, ENUM_CURRENT_SETTINGS,
    },
};

fn wide_name(name: &str) -> ResultType<Vec<u16>> {
    if name.is_empty()
        || name.contains('\0')
        || !(super::super::amyuni_idd::is_my_display(name) || super::vdd::is_display(name))
    {
        bail!("Display is not an active virtual display");
    }
    Ok(name.encode_utf16().chain(Some(0)).collect())
}

fn mode(name: &[u16], index: u32) -> Option<DEVMODEW> {
    let mut value: DEVMODEW = unsafe { mem::zeroed() };
    value.dmSize = mem::size_of::<DEVMODEW>() as _;
    if unsafe { EnumDisplaySettingsW(name.as_ptr(), index, &mut value) } == 0 {
        None
    } else {
        Some(value)
    }
}

fn current(name: &[u16]) -> ResultType<DEVMODEW> {
    match mode(name, ENUM_CURRENT_SETTINGS) {
        Some(value) if value.dmPelsWidth > 0 && value.dmPelsHeight > 0 => Ok(value),
        _ => bail!("Failed to read current display mode"),
    }
}

fn modes(name: &[u16]) -> Vec<(u32, u32, u32)> {
    let mut result = Vec::new();
    let mut index = 0;
    while let Some(value) = mode(name, index) {
        let entry = (
            value.dmPelsWidth,
            value.dmPelsHeight,
            value.dmDisplayFrequency,
        );
        if entry.0 > 0 && entry.1 > 0 && !result.contains(&entry) {
            result.push(entry);
        }
        index += 1;
    }
    result
}

pub(super) fn describe(name: &str) -> ResultType<Value> {
    let name = wide_name(name)?;
    let current = current(&name)?;
    let modes: Vec<[u32; 3]> = modes(&name)
        .into_iter()
        .map(|(width, height, hz)| [width, height, hz])
        .collect();
    Ok(json!({
        "width": current.dmPelsWidth,
        "height": current.dmPelsHeight,
        "hz": current.dmDisplayFrequency,
        "modes": modes,
    }))
}

pub(super) fn apply(name: &str, width: u32, height: u32, hz: u32) -> ResultType<()> {
    verify_extended(name)?;
    let device = wide_name(name)?;
    let available = modes(&device);
    let current = current(&device)?;
    let selected = if hz == 0 {
        available
            .iter()
            .find(|&&(w, h, frequency)| {
                w == width && h == height && frequency == current.dmDisplayFrequency
            })
            .or_else(|| {
                available
                    .iter()
                    .find(|&&(w, h, _)| w == width && h == height)
            })
    } else {
        available
            .iter()
            .find(|&&(w, h, frequency)| w == width && h == height && frequency == hz)
    };
    let &(_, _, frequency) = match selected {
        Some(value) => value,
        None => bail!("Requested display mode is unavailable"),
    };
    let mut requested: DEVMODEW = unsafe { mem::zeroed() };
    requested.dmSize = mem::size_of::<DEVMODEW>() as _;
    requested.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
    requested.dmPelsWidth = width;
    requested.dmPelsHeight = height;
    requested.dmDisplayFrequency = frequency;
    let test = unsafe {
        ChangeDisplaySettingsExW(
            device.as_ptr(),
            &mut requested,
            ptr::null_mut(),
            CDS_TEST,
            ptr::null_mut(),
        )
    };
    if test != DISP_CHANGE_SUCCESSFUL {
        bail!("Display mode test failed: {}", test);
    }
    // 再次确认目标仍为扩展屏，避免测试期间显示拓扑发生变化。
    verify_extended(name)?;
    let result = unsafe {
        ChangeDisplaySettingsExW(
            device.as_ptr(),
            &mut requested,
            ptr::null_mut(),
            0,
            ptr::null_mut(),
        )
    };
    if result != DISP_CHANGE_SUCCESSFUL {
        bail!("Display mode change failed: {}", result);
    }
    Ok(())
}

pub(super) fn verify_extended(name: &str) -> ResultType<()> {
    let target = wide_name(name)?;
    let target_mode = current(&target)?;
    let target_pos = unsafe { target_mode.u1.s2().dmPosition };
    let target_rect = (
        i64::from(target_pos.x),
        i64::from(target_pos.y),
        i64::from(target_pos.x) + i64::from(target_mode.dmPelsWidth),
        i64::from(target_pos.y) + i64::from(target_mode.dmPelsHeight),
    );
    let mut found = false;
    let mut index = 0;
    loop {
        let mut display: DISPLAY_DEVICEW = unsafe { mem::zeroed() };
        display.cb = mem::size_of::<DISPLAY_DEVICEW>() as _;
        if unsafe { EnumDisplayDevicesW(ptr::null(), index, &mut display, 0) } == 0 {
            break;
        }
        index += 1;
        let end = display
            .DeviceName
            .iter()
            .position(|&c| c == 0)
            .unwrap_or(display.DeviceName.len());
        let display_name = &display.DeviceName[..end];
        let is_target = display_name == &target[..target.len() - 1];
        if is_target {
            found = true;
            if display.StateFlags & (DISPLAY_DEVICE_ACTIVE | DISPLAY_DEVICE_ATTACHED_TO_DESKTOP)
                != DISPLAY_DEVICE_ACTIVE | DISPLAY_DEVICE_ATTACHED_TO_DESKTOP
                || display.StateFlags
                    & (DISPLAY_DEVICE_PRIMARY_DEVICE | DISPLAY_DEVICE_MIRRORING_DRIVER)
                    != 0
            {
                bail!("Display is not an active secondary display");
            }
            continue;
        }
        if display.StateFlags & (DISPLAY_DEVICE_ACTIVE | DISPLAY_DEVICE_ATTACHED_TO_DESKTOP)
            != DISPLAY_DEVICE_ACTIVE | DISPLAY_DEVICE_ATTACHED_TO_DESKTOP
        {
            continue;
        }
        let mut other_name = display_name.to_vec();
        other_name.push(0);
        let other = current(&other_name)?;
        let pos = unsafe { other.u1.s2().dmPosition };
        let rect = (
            i64::from(pos.x),
            i64::from(pos.y),
            i64::from(pos.x) + i64::from(other.dmPelsWidth),
            i64::from(pos.y) + i64::from(other.dmPelsHeight),
        );
        if target_rect.0 < rect.2
            && rect.0 < target_rect.2
            && target_rect.1 < rect.3
            && rect.1 < target_rect.3
        {
            bail!("Display overlaps another active display");
        }
    }
    if !found {
        bail!("Display is no longer present");
    }
    Ok(())
}
