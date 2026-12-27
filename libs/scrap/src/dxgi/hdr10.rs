use super::{Capturer, DXGI_MODE_ROTATION_IDENTITY, DXGI_MODE_ROTATION_UNSPECIFIED};
use crate::{
    codec::{Encoder, EncoderApi, EncoderCfg},
    hdr10_stream::verify_keyframe,
    hwcodec::HwRamEncoder,
    EncodeInput, EncodeYuvFormat, Pixfmt,
};
use base::message_proto::{EncodedVideoFrame, EncodedVideoFrames, VideoFrame};
use hbb_common::{bail, bytes::Bytes, log, ResultType};
use std::{ffi::c_void, ptr, slice};

extern "C" {
    fn pd_hdr_create(
        device: *mut c_void,
        output: *mut c_void,
        width: u32,
        height: u32,
        kbps: u32,
        fps: u32,
    ) -> *mut c_void;
    fn pd_hdr_source(session: *mut c_void) -> *mut super::ID3D11Texture2D;
    fn pd_hdr_encode(
        session: *mut c_void,
        texture: *mut c_void,
        data: *mut *const u8,
        len: *mut usize,
    ) -> i32;
    fn pd_hdr_bitrate(session: *mut c_void, kbps: u32) -> bool;
    fn pd_hdr_destroy(session: *mut c_void);
}

struct Main10 {
    session: *mut c_void,
    width: usize,
    height: usize,
    kbps: u32,
    started: bool,
}

fn bitrate(width: usize, height: usize, quality: f32) -> u32 {
    HwRamEncoder::calc_bitrate(width, height, quality, false).clamp(256, 200_000)
}

impl Capturer {
    pub(crate) fn try_hdr10(&mut self, quality: f32, fps: u32) -> Option<Encoder> {
        if self.is_gdi()
            || self.duplication.is_null()
            || self.adapter_desc1.VendorId != 0x10de
            || !matches!(
                self.display.rotation(),
                DXGI_MODE_ROTATION_IDENTITY | DXGI_MODE_ROTATION_UNSPECIFIED
            )
        {
            return None;
        }
        let kbps = bitrate(self.width, self.height, quality);
        // 原生会话持有显示器和设备上下文的独立引用，失败时采集器继续做普通色调映射。
        let session = unsafe {
            pd_hdr_create(
                self.device.0.cast(),
                self.display.inner.0.cast(),
                self.width as _,
                self.height as _,
                kbps,
                fps,
            )
        };
        if session.is_null() {
            log::debug!("HDR10 capture or Main10 encoding unavailable");
            return None;
        }
        self.scrgb_input = Some(super::ComPtr(unsafe { pd_hdr_source(session) }));
        Some(Encoder {
            codec: Box::new(Main10 {
                session,
                width: self.width,
                height: self.height,
                kbps,
                started: false,
            }),
        })
    }
}

impl Drop for Main10 {
    fn drop(&mut self) {
        unsafe { pd_hdr_destroy(self.session) };
    }
}

impl EncoderApi for Main10 {
    fn new(_: EncoderCfg, _: bool) -> ResultType<Self> {
        bail!("Main10 requires a DXGI output")
    }

    fn encode_to_message(&mut self, frame: EncodeInput, ms: i64) -> ResultType<VideoFrame> {
        let texture = match frame {
            EncodeInput::Texture((p, 0)) if !p.is_null() => p,
            EncodeInput::Repeat if self.started => ptr::null_mut(),
            _ => bail!("expected an unrotated scRGB texture"),
        };
        let mut data = ptr::null();
        let mut len = 0;
        let status = unsafe { pd_hdr_encode(self.session, texture, &mut data, &mut len) };
        if status < 0 || data.is_null() || len == 0 || len > 16 * 1024 * 1024 {
            self.disable();
            bail!("Main10 encoder failed: {status}");
        }
        // 编码器拥有这段缓冲区，下一次调用前复制进网络消息。
        let packet = unsafe { slice::from_raw_parts(data, len) };
        let key = status == 1;
        if (key && !verify_keyframe(packet)) || (!key && !self.started) {
            self.disable();
            bail!("missing or inconsistent HEVC Main10 HDR10 headers");
        }
        if !self.started {
            log::info!("HDR10 Main10 keyframe verified: BT.2020 PQ limited, 4:2:0");
            self.started = true;
        }
        let mut vf = VideoFrame::new();
        vf.private_desk_hdr10 = true;
        vf.set_h265s(EncodedVideoFrames {
            frames: vec![EncodedVideoFrame {
                data: Bytes::copy_from_slice(packet),
                key,
                pts: ms,
                ..Default::default()
            }],
            ..Default::default()
        });
        Ok(vf)
    }

    fn yuvfmt(&self) -> EncodeYuvFormat {
        // Frame::Texture 不经过 CPU 像素转换，此结构仅提供画面尺寸。
        EncodeYuvFormat {
            pixfmt: Pixfmt::BGRA,
            w: self.width,
            h: self.height,
            stride: vec![],
            u: 0,
            v: 0,
        }
    }

    fn input_texture(&self) -> bool {
        true
    }
    fn set_quality(&mut self, ratio: f32) -> ResultType<()> {
        let kbps = bitrate(self.width, self.height, ratio);
        if !unsafe { pd_hdr_bitrate(self.session, kbps) } {
            self.disable();
            bail!("Main10 bitrate change failed");
        }
        self.kbps = kbps;
        Ok(())
    }
    fn bitrate(&self) -> u32 {
        self.kbps
    }
    fn support_changing_quality(&self) -> bool {
        true
    }
    fn latency_free(&self) -> bool {
        true
    }
    fn is_hardware(&self) -> bool {
        true
    }
    fn disable(&self) {
        Encoder::fallback_hdr10();
    }
}
