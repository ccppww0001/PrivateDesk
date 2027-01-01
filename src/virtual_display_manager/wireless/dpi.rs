//! Windows 每屏缩放。系统未公开稳定的逐屏写入接口，只有能读回有效范围时才开放选择。
use hbb_common::{bail, ResultType};
use std::{
    mem::{size_of, zeroed},
    ptr::null_mut,
    thread,
    time::Duration,
};
use winapi::um::wingdi::{
    DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME, DISPLAYCONFIG_DEVICE_INFO_HEADER,
    DISPLAYCONFIG_MODE_INFO, DISPLAYCONFIG_PATH_INFO, DISPLAYCONFIG_SOURCE_DEVICE_NAME,
    DISPLAYCONFIG_TOPOLOGY_ID, QDC_ONLY_ACTIVE_PATHS,
};

const LEVELS: [u32; 12] = [100, 125, 150, 175, 200, 225, 250, 300, 350, 400, 450, 500];

#[repr(C)]
struct ScaleRange {
    header: DISPLAYCONFIG_DEVICE_INFO_HEADER,
    min: i32,
    current: i32,
    max: i32,
}

#[repr(C)]
struct ScaleRequest {
    header: DISPLAYCONFIG_DEVICE_INFO_HEADER,
    relative: i32,
}

#[link(name = "user32")]
extern "system" {
    fn GetDisplayConfigBufferSizes(flags: u32, paths: *mut u32, modes: *mut u32) -> i32;
    fn QueryDisplayConfig(
        flags: u32,
        path_count: *mut u32,
        paths: *mut DISPLAYCONFIG_PATH_INFO,
        mode_count: *mut u32,
        modes: *mut DISPLAYCONFIG_MODE_INFO,
        topology: *mut DISPLAYCONFIG_TOPOLOGY_ID,
    ) -> i32;
    fn DisplayConfigGetDeviceInfo(header: *mut DISPLAYCONFIG_DEVICE_INFO_HEADER) -> i32;
    fn DisplayConfigSetDeviceInfo(header: *mut DISPLAYCONFIG_DEVICE_INFO_HEADER) -> i32;
}

fn range(name: &str) -> ResultType<ScaleRange> {
    super::modes::verify_extended(name)?;
    unsafe {
        let (mut count, mut mode_count) = (0, 0);
        if GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &mut count, &mut mode_count) != 0 {
            bail!("Display configuration unavailable");
        }
        let mut paths: Vec<DISPLAYCONFIG_PATH_INFO> = vec![zeroed(); count as usize];
        let mut modes: Vec<DISPLAYCONFIG_MODE_INFO> = vec![zeroed(); mode_count as usize];
        if QueryDisplayConfig(
            QDC_ONLY_ACTIVE_PATHS,
            &mut count,
            paths.as_mut_ptr(),
            &mut mode_count,
            modes.as_mut_ptr(),
            null_mut(),
        ) != 0
        {
            bail!("Display topology changed");
        }
        let active = &paths[..count as usize];
        for path in active {
            let mut source: DISPLAYCONFIG_SOURCE_DEVICE_NAME = zeroed();
            source.header._type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
            source.header.size = size_of::<DISPLAYCONFIG_SOURCE_DEVICE_NAME>() as u32;
            source.header.adapterId = path.sourceInfo.adapterId;
            source.header.id = path.sourceInfo.id;
            if DisplayConfigGetDeviceInfo(&mut source.header) != 0
                || !String::from_utf16_lossy(&source.viewGdiDeviceName)
                    .trim_end_matches('\0')
                    .eq_ignore_ascii_case(name)
            {
                continue;
            }
            // 克隆路径共享显示源。绝不向与物理屏共享的源写入缩放。
            if active
                .iter()
                .filter(|p| {
                    p.sourceInfo.id == source.header.id
                        && p.sourceInfo.adapterId.LowPart == source.header.adapterId.LowPart
                        && p.sourceInfo.adapterId.HighPart == source.header.adapterId.HighPart
                })
                .count()
                != 1
            {
                bail!("Cannot scale a cloned display");
            }
            // -3 和 -4 为 DisplayConfig 的逐显示源相对缩放查询与设置请求。
            let mut range: ScaleRange = zeroed();
            range.header = source.header;
            range.header._type = (-3i32) as u32;
            range.header.size = size_of::<ScaleRange>() as u32;
            if DisplayConfigGetDeviceInfo(&mut range.header) != 0
                || range.min > 0
                || range.max < 0
                || range.current < range.min
                || range.current > range.max
                || i64::from(range.max) - i64::from(range.min) >= LEVELS.len() as i64
            {
                bail!("Windows scaling is not available on this display");
            }
            return Ok(range);
        }
    }
    bail!("Wireless display source not found")
}

pub(super) fn options(name: &str) -> ResultType<(u32, Vec<u32>)> {
    let mut result = range(name);
    for _ in 0..4 {
        if result.is_ok() {
            break;
        }
        thread::sleep(Duration::from_millis(150));
        result = range(name);
    }
    let r = result?;
    Ok((
        LEVELS[(r.current - r.min) as usize],
        LEVELS[..=(r.max - r.min) as usize].to_vec(),
    ))
}

pub(super) fn set(name: &str, percent: u32) -> ResultType<()> {
    let r = range(name)?;
    let Some(index) = LEVELS[..=(r.max - r.min) as usize]
        .iter()
        .position(|p| *p == percent)
    else {
        bail!("Unsupported scaling percentage");
    };
    let mut request = ScaleRequest {
        header: r.header,
        relative: r.min + index as i32,
    };
    request.header._type = (-4i32) as u32;
    request.header.size = size_of::<ScaleRequest>() as u32;
    if unsafe { DisplayConfigSetDeviceInfo(&mut request.header) } != 0 {
        bail!("Windows could not apply the requested display scale");
    }
    for attempt in 0..10 {
        if matches!(options(name), Ok((current, _)) if current == percent) {
            return Ok(());
        }
        if attempt < 9 {
            thread::sleep(Duration::from_millis(150));
        }
    }
    bail!("Windows could not verify the requested display scale")
}
