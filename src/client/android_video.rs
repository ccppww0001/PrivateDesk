use super::{video_frame::Union, VideoFrame};
use hbb_common::log;
use scrap::android::ffi::submit_android_video;

pub(super) struct SurfaceDecoder {
    peer: String,
    display: usize,
    pub active: bool,
}

pub(super) fn key_frame(vf: &VideoFrame) -> bool {
    match &vf.union {
        Some(Union::H264s(f) | Union::H265s(f)) => f.frames.first().is_some_and(|f| f.key),
        _ => true,
    }
}

impl SurfaceDecoder {
    pub fn new(peer: String, display: usize) -> Self {
        Self {
            peer,
            display,
            active: false,
        }
    }

    pub fn submit(&mut self, vf: &VideoFrame, enabled: bool) -> bool {
        // 录屏仍使用原处理器，保持录屏尺寸、编码格式和生命周期一致。
        let encoded = match &vf.union {
            Some(Union::H264s(f)) if enabled => Some((264, f)),
            Some(Union::H265s(f)) if enabled => Some((265, f)),
            _ => None,
        };
        if let Some((codec, frames)) = encoded {
            if !self.active && !key_frame(vf) {
                return false;
            }
            for frame in &frames.frames {
                if !self.send(codec, frame.key, &frame.data) {
                    self.active = false;
                    return false;
                }
                self.active = true;
            }
        } else if self.active {
            self.send(0, false, &[]);
            self.active = false;
        }
        self.active
    }

    fn send(&self, codec: i32, key: bool, data: &[u8]) -> bool {
        match submit_android_video(&self.peer, self.display, codec, key, data) {
            Ok(accepted) => accepted,
            Err(error) => {
                log::trace!("Android video output unavailable: {error}");
                false
            }
        }
    }
}
