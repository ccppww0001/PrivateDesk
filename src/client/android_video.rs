use super::{video_frame::Union, VideoFrame};
use hbb_common::log;
use scrap::android::ffi::submit_android_video;

pub(super) struct SurfaceDecoder {
    peer: String,
    display: usize,
    pub active: bool,
    main10: Option<bool>,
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
            main10: None,
        }
    }

    pub fn submit(&mut self, vf: &VideoFrame, enabled: bool) -> bool {
        if vf.private_desk_hdr10 || vf.private_desk_sdr10 {
            return self.submit_hdr10(vf, enabled);
        }
        self.main10 = None;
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

    fn submit_hdr10(&mut self, vf: &VideoFrame, enabled: bool) -> bool {
        use scrap::{android::ffi, hdr10_stream::verify_main10};
        let sdr = vf.private_desk_sdr10;
        if enabled && ffi::hdr10_ready(&self.peer) {
            if let Some(Union::H265s(frames)) = &vf.union {
                // 每个 HDR 消息对应一个访问单元，切换时先验证独立解码帧。
                if let [frame] = frames.frames.as_slice() {
                    let valid = if frame.key { verify_main10(&frame.data, sdr) } else { self.main10 == Some(sdr) };
                    if valid && self.send(if sdr { 26511 } else { 26510 }, frame.key, &frame.data) {
                        self.active = true;
                        self.main10 = Some(sdr);
                        return true;
                    }
                }
            }
            ffi::disable_hdr10(&self.peer);
        }
        if self.active {
            self.send(0, false, &[]);
        }
        self.active = false;
        self.main10 = None;
        false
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
