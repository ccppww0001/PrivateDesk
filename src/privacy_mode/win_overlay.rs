use hbb_common::{bail, log, ResultType};
use std::{
    cell::RefCell,
    ffi::OsString,
    fs::File,
    io::{Error, Read},
    mem::{size_of, zeroed},
    os::windows::ffi::OsStringExt,
    path::PathBuf,
    ptr::null_mut,
    sync::mpsc,
    thread,
    time::Duration,
};
use winapi::{
    shared::{
        minwindef::{BOOL, LPARAM, LRESULT, UINT, WPARAM},
        windef::{HDC, HMONITOR, HWND, RECT},
    },
    um::{
        handleapi::CloseHandle,
        libloaderapi::GetModuleHandleW,
        processthreadsapi::GetCurrentThreadId,
        securitybaseapi::{ImpersonateLoggedOnUser, RevertToSelf},
        shlobj::{SHGetFolderPathW, CSIDL_LOCAL_APPDATA},
        winbase::WTSGetActiveConsoleSessionId,
        wingdi::*,
        winuser::*,
    },
};

const EXCLUDE_FROM_CAPTURE: u32 = 0x11;
const CLASS: &[u8] = b"PrivateDeskPrivacyOverlay\0";

pub(super) struct Overlay {
    id: u32,
    thread: Option<thread::JoinHandle<()>>,
}

impl Overlay {
    pub(super) fn show() -> ResultType<Self> {
        let (tx, rx) = mpsc::sync_channel(0);
        let thread = thread::Builder::new()
            .name("privacy-overlay".into())
            .spawn(move || unsafe {
                WALLPAPER.with(|w| *w.borrow_mut() = load_wallpaper());
                match create_window() {
                    Err(e) => {
                        let _ = tx.send(Err(e));
                    }
                    Ok(hwnd) => {
                        // 超时后接收端已释放，窗口线程直接退出，避免残留黑屏。
                        if tx.send(Ok(GetCurrentThreadId())).is_ok() {
                            let mut msg = zeroed();
                            while GetMessageW(&mut msg, null_mut(), 0, 0) > 0 {
                                DispatchMessageW(&msg);
                            }
                        }
                        DestroyWindow(hwnd);
                    }
                }
            })?;
        let id = rx.recv_timeout(Duration::from_secs(5))??;
        Ok(Self {
            id,
            thread: Some(thread),
        })
    }
}

impl Drop for Overlay {
    fn drop(&mut self) {
        if unsafe { PostThreadMessageW(self.id, WM_QUIT, 0, 0) } == 0 {
            log::error!("Close privacy overlay: {}", Error::last_os_error());
            return;
        }
        if let Some(thread) = self.thread.take() {
            if thread.join().is_err() {
                log::error!("Privacy overlay thread panicked");
            }
        }
    }
}

unsafe fn create_window() -> ResultType<HWND> {
    let mut class: WNDCLASSA = zeroed();
    class.hInstance = GetModuleHandleW(null_mut());
    class.lpszClassName = CLASS.as_ptr().cast();
    class.lpfnWndProc = Some(window_proc);
    class.hbrBackground = GetStockObject(BLACK_BRUSH as _) as _;
    if RegisterClassA(&class) == 0 && Error::last_os_error().raw_os_error() != Some(1410) {
        return Err(Error::last_os_error().into());
    }
    // 分层透明命中测试让远端鼠标穿过遮罩，窗口像素本身完全不透明。
    let hwnd = CreateWindowExA(
        WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED | WS_EX_TRANSPARENT,
        class.lpszClassName,
        class.lpszClassName,
        WS_POPUP,
        0,
        0,
        0,
        0,
        null_mut(),
        null_mut(),
        class.hInstance,
        null_mut(),
    );
    if hwnd.is_null() {
        return Err(Error::last_os_error().into());
    }
    let mut affinity = 0;
    if SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA) == 0
        || SetWindowDisplayAffinity(hwnd, EXCLUDE_FROM_CAPTURE) == 0
        || GetWindowDisplayAffinity(hwnd, &mut affinity) == 0
        || affinity != EXCLUDE_FROM_CAPTURE
        || !cover(hwnd)
    {
        let err = Error::last_os_error();
        DestroyWindow(hwnd);
        bail!("Failed to protect or cover the desktop: {}", err);
    }
    UpdateWindow(hwnd);
    Ok(hwnd)
}

unsafe fn cover(hwnd: HWND) -> bool {
    let x = GetSystemMetrics(SM_XVIRTUALSCREEN);
    let y = GetSystemMetrics(SM_YVIRTUALSCREEN);
    let w = GetSystemMetrics(SM_CXVIRTUALSCREEN);
    let h = GetSystemMetrics(SM_CYVIRTUALSCREEN);
    let mut r = zeroed();
    w > 0
        && h > 0
        && SetWindowPos(
            hwnd,
            HWND_TOPMOST,
            x,
            y,
            w,
            h,
            SWP_SHOWWINDOW | SWP_NOACTIVATE,
        ) != 0
        && IsWindowVisible(hwnd) != 0
        && GetWindowRect(hwnd, &mut r) != 0
        && r.left <= x
        && r.top <= y
        && r.right >= x + w
        && r.bottom >= y + h
}

unsafe extern "system" fn window_proc(hwnd: HWND, msg: UINT, w: WPARAM, l: LPARAM) -> LRESULT {
    match msg {
        WM_DISPLAYCHANGE | WM_DPICHANGED => {
            if !cover(hwnd) {
                log::error!("Privacy overlay resize failed");
            }
            InvalidateRect(hwnd, null_mut(), 1);
        }
        WM_PAINT => {
            let mut ps = zeroed();
            let dc = BeginPaint(hwnd, &mut ps);
            FillRect(dc, &ps.rcPaint, GetStockObject(BLACK_BRUSH as _) as _);
            WALLPAPER.with(|image| {
                if image.borrow().is_some() {
                    EnumDisplayMonitors(null_mut(), null_mut(), Some(paint_monitor), dc as LPARAM);
                }
            });
            EnumDisplayMonitors(null_mut(), null_mut(), Some(paint_exit_hint), dc as LPARAM);
            EndPaint(hwnd, &ps);
        }
        WM_CLOSE => {}
        _ => return DefWindowProcA(hwnd, msg, w, l),
    }
    0
}

struct Wallpaper {
    width: i32,
    height: i32,
    pixels: Vec<u8>,
}
thread_local! { static WALLPAPER: RefCell<Option<Wallpaper>> = RefCell::new(None); }

unsafe extern "system" fn paint_exit_hint(
    _: HMONITOR,
    _: HDC,
    rect: *mut RECT,
    data: LPARAM,
) -> BOOL {
    let dc = data as HDC;
    let monitor = &*rect;
    let x = GetSystemMetrics(SM_XVIRTUALSCREEN);
    let y = GetSystemMetrics(SM_YVIRTUALSCREEN);
    let mut bounds = RECT {
        left: (monitor.right - x - 500).max(monitor.left - x),
        top: (monitor.bottom - y - 45).max(monitor.top - y),
        right: monitor.right - x - 12,
        bottom: monitor.bottom - y - 12,
    };
    // 在壁纸上保留深色底，保证提示文字在浅色图片上也能辨认。
    let text: Vec<u16> = "按 Ctrl + P 退出隐私模式\0".encode_utf16().collect();
    let mut measured = bounds;
    DrawTextW(
        dc,
        text.as_ptr(),
        -1,
        &mut measured,
        DT_CALCRECT | DT_SINGLELINE,
    );
    bounds.left = (bounds.right - (measured.right - measured.left) - 16).max(bounds.left);
    FillRect(dc, &bounds, GetStockObject(BLACK_BRUSH as _) as _);
    SetBkMode(dc, TRANSPARENT as i32);
    SetTextColor(dc, 0x00ffffff);
    bounds.right -= 8;
    DrawTextW(
        dc,
        text.as_ptr(),
        -1,
        &mut bounds,
        DT_RIGHT | DT_VCENTER | DT_SINGLELINE,
    );
    1
}

unsafe extern "system" fn paint_monitor(
    _: HMONITOR,
    _: HDC,
    rect: *mut RECT,
    data: LPARAM,
) -> BOOL {
    WALLPAPER.with(|image| {
        let image = image.borrow();
        let Some(img) = image.as_ref() else { return };
        let r = &*rect;
        let (w, h) = (r.right - r.left, r.bottom - r.top);
        let scale = (w as f64 / img.width as f64).min(h as f64 / img.height as f64);
        let (dw, dh) = (
            (img.width as f64 * scale).round() as i32,
            (img.height as f64 * scale).round() as i32,
        );
        let mut info: BITMAPINFO = zeroed();
        info.bmiHeader.biSize = size_of::<BITMAPINFOHEADER>() as _;
        info.bmiHeader.biWidth = img.width;
        info.bmiHeader.biHeight = -img.height;
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        StretchDIBits(
            data as HDC,
            r.left - GetSystemMetrics(SM_XVIRTUALSCREEN) + (w - dw) / 2,
            r.top - GetSystemMetrics(SM_YVIRTUALSCREEN) + (h - dh) / 2,
            dw,
            dh,
            0,
            0,
            img.width,
            img.height,
            img.pixels.as_ptr().cast(),
            &info,
            DIB_RGB_COLORS,
            SRCCOPY,
        );
    });
    1
}

// 服务进程只以交互用户的权限读取固定文件。原始像素由设置页生成，避免在服务内解析图片格式。
unsafe fn load_wallpaper() -> Option<Wallpaper> {
    let token = crate::platform::windows::get_user_token(WTSGetActiveConsoleSessionId(), true);
    if !token.is_null() && ImpersonateLoggedOnUser(token) == 0 {
        CloseHandle(token);
        return None;
    }
    let mut path = [0u16; 260];
    let mut image = None;
    if SHGetFolderPathW(null_mut(), CSIDL_LOCAL_APPDATA, token, 0, path.as_mut_ptr()) == 0 {
        let len = path.iter().position(|c| *c == 0).unwrap_or(path.len());
        let file =
            PathBuf::from(OsString::from_wide(&path[..len])).join(r"PrivateDesk\privacy.rgba");
        if let Ok(file) = File::open(file) {
            image = read_wallpaper(file);
        }
    }
    if !token.is_null() {
        CloseHandle(token);
        if RevertToSelf() == 0 {
            log::error!("Failed to restore privacy thread token");
        }
    }
    image
}

fn read_wallpaper(mut input: impl Read) -> Option<Wallpaper> {
    let mut header = [0; 8];
    input.read_exact(&mut header).ok()?;
    let width = i32::from_le_bytes(header[..4].try_into().ok()?);
    let height = i32::from_le_bytes(header[4..].try_into().ok()?);
    if !(1..=3840).contains(&width) || !(1..=3840).contains(&height) {
        return None;
    }
    let mut pixels = vec![0; (width * height * 4) as usize];
    input.read_exact(&mut pixels).ok()?;
    for p in pixels.chunks_exact_mut(4) {
        p.swap(0, 2);
    }
    Some(Wallpaper {
        width,
        height,
        pixels,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "Requires an interactive Windows desktop and briefly covers the monitors"]
    fn mode_one_covers_the_desktop_without_a_broker() {
        if !super::super::is_supported() {
            return;
        }
        unsafe {
            let hwnd = create_window().unwrap();
            let dc = GetDC(hwnd);
            let color = GetPixel(
                dc,
                GetSystemMetrics(SM_CXVIRTUALSCREEN) / 2,
                GetSystemMetrics(SM_CYVIRTUALSCREEN) / 2,
            );
            // 只检查遮罩自身，排除捕获的窗口不会出现在远端截图中。
            let right = GetSystemMetrics(SM_CXVIRTUALSCREEN);
            let bottom = GetSystemMetrics(SM_CYVIRTUALSCREEN);
            let visible = (bottom - 45..bottom - 12).any(|y| {
                (right - 200..right - 12).any(|x| GetPixel(dc, x, y) == 0xffffff)
            });
            ReleaseDC(hwnd, dc);
            let mut affinity = 0;
            let protected = GetWindowDisplayAffinity(hwnd, &mut affinity);
            DestroyWindow(hwnd);
            assert_ne!(protected, 0);
            assert_eq!(affinity, EXCLUDE_FROM_CAPTURE);
            assert_eq!(color, 0);
            assert!(visible, "Missing right-bottom privacy hint");
        }
    }

    #[test]
    #[ignore = "Only send keyboard input on the disposable Windows desktop"]
    fn mode_one_covers_and_exits_with_local_ctrl_p() {
        use crate::privacy_mode as privacy;
        assert_eq!(std::env::var("GITHUB_ACTIONS").as_deref(), Ok("true"));
        let key = privacy::PRIVACY_MODE_IMPL_WIN_EXCLUDE_FROM_CAPTURE;
        assert!(privacy::turn_on_privacy_sync(key, 55, None).unwrap().unwrap());
        assert!(privacy::is_in_privacy_mode());
        unsafe {
            keybd_event(VK_LCONTROL as u8, 0, 0, 0);
            thread::sleep(Duration::from_millis(120));
            keybd_event(b'P', 0, 0, 0);
            keybd_event(b'P', 0, KEYEVENTF_KEYUP, 0);
            keybd_event(VK_LCONTROL as u8, 0, KEYEVENTF_KEYUP, 0);
        }
        for _ in 0..30 {
            thread::sleep(Duration::from_millis(100));
            if !privacy::is_in_privacy_mode() {
                return;
            }
        }
        privacy::clear();
        panic!("Local Ctrl + P did not exit privacy mode");
    }

    #[test]
    fn invalid_wallpaper_falls_back_to_black() {
        assert!(read_wallpaper(&[0xff; 8][..]).is_none());
        assert!(read_wallpaper(&[1, 0, 0, 0, 1, 0, 0, 0, 42][..]).is_none());
    }

    #[test]
    fn wallpaper_keeps_red_and_blue_channels() {
        let data = [1, 0, 0, 0, 1, 0, 0, 0, 255, 64, 32, 255];
        assert_eq!(
            read_wallpaper(&data[..]).unwrap().pixels,
            [32, 64, 255, 255]
        );
    }
}
