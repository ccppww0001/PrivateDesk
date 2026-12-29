use super::{win_input, PrivacyMode, PrivacyModeState, INVALID_PRIVACY_MODE_CONN_ID};
use base::platform::windows::is_windows_version_or_greater;
use hbb_common::{allow_err, log, ResultType};

#[path = "win_overlay.rs"]
mod overlay;

pub(super) const PRIVACY_MODE_IMPL: &str = super::PRIVACY_MODE_IMPL_WIN_EXCLUDE_FROM_CAPTURE;

pub(super) fn is_supported() -> bool {
    // https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-setwindowdisplayaffinity
    // https://en.wikipedia.org/wiki/Windows_10_version_history
    is_windows_version_or_greater(10, 0, 19041, 0, 0)
}

// 支持排除捕获的系统可以直接创建本进程窗口，无需额外的窗口注入组件。
pub struct PrivacyModeImpl {
    conn_id: i32,
    overlay: Option<overlay::Overlay>,
}

impl PrivacyModeImpl {
    pub fn new(_: &str) -> Self {
        Self {
            conn_id: INVALID_PRIVACY_MODE_CONN_ID,
            overlay: None,
        }
    }
}

impl PrivacyMode for PrivacyModeImpl {
    fn is_async_privacy_mode(&self) -> bool {
        true
    }
    fn init(&self) -> ResultType<()> {
        Ok(())
    }
    fn pre_conn_id(&self) -> i32 {
        self.conn_id
    }
    fn get_impl_key(&self) -> &str {
        PRIVACY_MODE_IMPL
    }

    fn clear(&mut self) {
        allow_err!(self.turn_off_privacy(self.conn_id, None));
    }

    fn turn_on_privacy(&mut self, conn_id: i32) -> ResultType<bool> {
        if self.check_on_conn_id(conn_id)? {
            return Ok(true);
        }
        let overlay = overlay::Overlay::show()?;
        // 输入保护失败时，局部变量析构会同时关闭遮罩。
        win_input::hook()?;
        self.overlay = Some(overlay);
        self.conn_id = conn_id;
        Ok(true)
    }

    fn turn_off_privacy(
        &mut self,
        conn_id: i32,
        state: Option<PrivacyModeState>,
    ) -> ResultType<()> {
        self.check_off_conn_id(conn_id)?;
        if self.overlay.is_some() {
            let result = win_input::unhook();
            self.overlay = None;
            self.conn_id = INVALID_PRIVACY_MODE_CONN_ID;
            result?;
            if let Some(state) = state {
                super::set_privacy_mode_state(conn_id, state, PRIVACY_MODE_IMPL.to_owned(), 1_000)?;
            }
        }
        Ok(())
    }
}

impl Drop for PrivacyModeImpl {
    fn drop(&mut self) {
        self.clear();
    }
}
