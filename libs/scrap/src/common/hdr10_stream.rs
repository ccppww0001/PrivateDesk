//! 对编码器输出的 HEVC 关键帧做保守的 HDR10 元数据检查。

const MAX_NAL: usize = 16 * 1024 * 1024;

struct Bits<'a> {
    data: &'a [u8],
    pos: usize,
}
impl<'a> Bits<'a> {
    fn bits(&mut self, n: usize) -> Option<u32> {
        if n > 32 || self.pos.checked_add(n)? > self.data.len().checked_mul(8)? {
            return None;
        }
        let mut v = 0;
        for _ in 0..n {
            v = (v << 1) | u32::from((self.data[self.pos / 8] >> (7 - self.pos % 8)) & 1);
            self.pos += 1;
        }
        Some(v)
    }
    fn bit(&mut self) -> Option<bool> {
        Some(self.bits(1)? != 0)
    }
    fn ue(&mut self) -> Option<u32> {
        let mut n = 0;
        while !self.bit()? {
            n += 1;
            if n > 31 {
                return None;
            }
        }
        Some(((1u32 << n) - 1).checked_add(self.bits(n)?)?)
    }
    fn skip(&mut self, mut n: usize) -> Option<()> {
        while n > 0 {
            let k = n.min(32);
            self.bits(k)?;
            n -= k;
        }
        Some(())
    }
}

// RBSP 转换时同时拒绝非法的防竞争字节，避免不同解析器对码流理解不一致。
fn rbsp(data: &[u8]) -> Option<Vec<u8>> {
    if data.len() > MAX_NAL {
        return None;
    }
    let mut out = Vec::with_capacity(data.len());
    let mut zeros = 0;
    let mut i = 0;
    while i < data.len() {
        let b = data[i];
        if zeros >= 2 && b == 3 {
            if i + 1 >= data.len() || data[i + 1] > 3 {
                return None;
            }
            zeros = 0;
            i += 1;
            continue;
        }
        if zeros >= 2 && b < 3 {
            return None;
        }
        out.push(b);
        zeros = if b == 0 { zeros + 1 } else { 0 };
        i += 1;
    }
    Some(out)
}

fn profile_tier(b: &mut Bits<'_>, layers: usize) -> Option<()> {
    b.skip(2)?;
    b.skip(1)?;
    let profile = b.bits(5)?;
    let compatibility = b.bits(32)?;
    if profile != 2 && compatibility & (1 << (31 - 2)) == 0 {
        return None;
    }
    b.skip(48 + 8)?;
    let mut flags = [(false, false); 7];
    for flag in flags.iter_mut().take(layers) {
        *flag = (b.bit()?, b.bit()?);
    }
    if layers > 0 {
        b.skip((8 - layers) * 2)?;
    }
    for (profile_present, level_present) in flags.iter().take(layers) {
        if *profile_present {
            b.skip(88)?;
        }
        if *level_present {
            b.skip(8)?;
        }
    }
    Some(())
}

fn scaling_list(b: &mut Bits<'_>) -> Option<()> {
    for size in 0..4 {
        for matrix in 0..6 {
            if size == 3 && matrix % 3 != 0 {
                continue;
            }
            if !b.bit()? {
                b.ue()?;
            } else {
                if size > 1 {
                    b.ue()?;
                }
                for _ in 0..(1usize << (4 + (size << 1))).min(64) {
                    b.ue()?;
                }
            }
        }
    }
    Some(())
}

fn sps(data: &[u8], sdr: bool) -> Option<(u32, u32)> {
    let mut b = Bits { data, pos: 0 };
    let vps = b.bits(4)?;
    let layers = b.bits(3)? as usize;
    if layers > 6 {
        return None;
    }
    b.skip(1)?;
    profile_tier(&mut b, layers)?;
    let id = b.ue()?;
    if id > 15 || b.ue()? != 1 {
        return None;
    }
    if b.ue()? == 0 || b.ue()? == 0 {
        return None;
    }
    if b.bit()? {
        for _ in 0..4 {
            b.ue()?;
        }
    }
    if b.ue()? != 2 || b.ue()? != 2 {
        return None;
    }
    let poc = b.ue()?;
    if poc > 12 {
        return None;
    }
    let ordering_all = b.bit()?;
    for _ in if ordering_all {
        0..=layers
    } else {
        layers..=layers
    } {
        b.ue()?;
        b.ue()?;
        b.ue()?;
    }
    for _ in 0..6 {
        b.ue()?;
    }
    if b.bit()? && b.bit()? {
        scaling_list(&mut b)?;
    }
    b.skip(2)?;
    if b.bit()? {
        b.skip(8)?;
        b.ue()?;
        b.ue()?;
        b.skip(1)?;
    }
    let count = b.ue()? as usize;
    if count > 64 {
        return None;
    }
    let mut counts = [0usize; 64];
    for i in 0..count {
        let predicted = i != 0 && b.bit()?;
        if predicted {
            b.skip(1)?;
            b.ue()?;
            let mut used = 0;
            for _ in 0..=counts[i - 1] {
                let a = b.bit()?;
                let c = if !a { b.bit()? } else { false };
                if a || c {
                    used += 1;
                }
            }
            if used > 64 {
                return None;
            }
            counts[i] = used;
        } else {
            let neg = b.ue()? as usize;
            let pos = b.ue()? as usize;
            if neg.checked_add(pos)? > 64 {
                return None;
            }
            counts[i] = neg + pos;
            for _ in 0..counts[i] {
                b.ue()?;
                b.bit()?;
            }
        }
    }
    if b.bit()? {
        let n = b.ue()?;
        if n > 32 {
            return None;
        }
        for _ in 0..n {
            b.skip(poc as usize + 4 + 1)?;
        }
    }
    b.skip(2)?;
    if !b.bit()? {
        return None;
    } // vui_parameters_present_flag
    if b.bit()? {
        let aspect = b.bits(8)?;
        if aspect == 255 {
            b.skip(32)?;
        }
    }
    if b.bit()? {
        b.skip(1)?;
    }
    if !b.bit()? {
        return None;
    }
    b.skip(3)?;
    if b.bit()? || !b.bit()? {
        return None;
    }
    if [b.bits(8)?, b.bits(8)?, b.bits(8)?] != (if sdr { [1, 1, 1] } else { [9, 16, 9] }) {
        return None;
    }
    Some((id, vps))
}

fn sei(data: &[u8]) -> bool {
    let mut p = 0usize;
    while p < data.len() {
        if data[p] == 0x80 && p + 1 == data.len() {
            break;
        }
        let mut typ = 0usize;
        loop {
            if p >= data.len() {
                return false;
            }
            let v = data[p] as usize;
            p += 1;
            typ = match typ.checked_add(v) {
                Some(x) => x,
                None => return false,
            };
            if v != 255 {
                break;
            }
        }
        let mut len = 0usize;
        loop {
            if p >= data.len() {
                return false;
            }
            let v = data[p] as usize;
            p += 1;
            len = match len.checked_add(v) {
                Some(x) => x,
                None => return false,
            };
            if v != 255 {
                break;
            }
        }
        let end = match p.checked_add(len) {
            Some(x) if x <= data.len() => x,
            _ => return false,
        };
        if typ == 137 && len == 24 {
            let d = &data[p..end];
            let coords_ok = d[..16]
                .chunks_exact(2)
                .all(|v| u16::from_be_bytes([v[0], v[1]]) <= 50000);
            let max = u32::from_be_bytes([d[16], d[17], d[18], d[19]]);
            let min = u32::from_be_bytes([d[20], d[21], d[22], d[23]]);
            if coords_ok && d[..16].iter().any(|v| *v != 0) && max > min {
                return true;
            }
        }
        p = end;
    }
    false
}

/// 检查 Annex B 关键帧中可关联的参数集、HDR10 元数据和首个 IDR 切片。
/// 这是保守的元数据检查，不替代解码器对完整码流和图像内容的验证。
pub fn verify_keyframe(data: &[u8]) -> bool {
    verify_main10(data, false)
}

pub fn verify_main10(data: &[u8], sdr: bool) -> bool {
    if data.len() > MAX_NAL {
        return false;
    }
    let mut starts = Vec::new();
    let mut i = 0;
    while i + 3 <= data.len() {
        if starts.len() >= 256 {
            return false;
        }
        if data[i..].starts_with(&[0, 0, 1]) {
            starts.push((i, i + 3));
            i += 3;
        } else if data[i..].starts_with(&[0, 0, 0, 1]) {
            starts.push((i, i + 4));
            i += 4;
        } else {
            i += 1;
        }
    }
    if starts.is_empty() || data[..starts[0].0].iter().any(|b| *b != 0) {
        return false;
    }
    let mut vps = [false; 16];
    let mut sps_ids = [None; 16];
    let mut pps = [None; 64];
    let mut hdr = false;
    for (idx, &(_, start)) in starts.iter().enumerate() {
        let mut end = starts.get(idx + 1).map_or(data.len(), |x| x.0);
        while end > start && data[end - 1] == 0 {
            end -= 1;
        }
        if end < start + 3 {
            return false;
        }
        let h = &data[start..end];
        if h[0] & 0x80 != 0 || h[0] & 1 != 0 || h[1] >> 3 != 0 || h[1] & 7 == 0 {
            return false;
        }
        let ty = (h[0] >> 1) & 63;
        let r = match rbsp(&h[2..]) {
            Some(r) => r,
            None => return false,
        };
        match ty {
            32 => {
                let mut b = Bits { data: &r, pos: 0 };
                let id = match b.bits(4) {
                    Some(x) => x,
                    None => return false,
                };
                vps[id as usize] = true;
            }
            33 => {
                if let Some((id, v)) = sps(&r, sdr) {
                    sps_ids[id as usize] = Some(v as usize);
                } else {
                    return false;
                }
            }
            34 => {
                let mut b = Bits { data: &r, pos: 0 };
                let (id, s) = match (b.ue(), b.ue()) {
                    (Some(a), Some(c)) if a < 64 && c < 16 => (a, c),
                    _ => return false,
                };
                pps[id as usize] = Some(s as usize);
            }
            39 => {
                hdr |= sei(&r);
            }
            19 | 20 => {
                let mut b = Bits { data: &r, pos: 0 };
                if b.bit() != Some(true) || b.bit().is_none() {
                    return false;
                }
                let p = match b.ue() {
                    Some(p) if p < 64 => p as usize,
                    _ => return false,
                };
                return hdr != sdr && pps[p].and_then(|s| sps_ids[s]).map_or(false, |v| vps[v]);
            }
            0..=31 => return false,
            _ => {}
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    struct Writer {
        bits: Vec<bool>,
    }
    impl Writer {
        fn new() -> Self {
            Self { bits: Vec::new() }
        }
        fn n(&mut self, v: u32, n: usize) {
            for i in (0..n).rev() {
                self.bits.push(v & (1 << i) != 0);
            }
        }
        fn ue(&mut self, v: u32) {
            let x = v + 1;
            let n = 32 - x.leading_zeros() as usize;
            for _ in 1..n {
                self.bits.push(false);
            }
            self.n(x, n);
        }
        fn finish(mut self) -> Vec<u8> {
            self.bits.push(true);
            while self.bits.len() % 8 != 0 {
                self.bits.push(false);
            }
            self.bits
                .chunks(8)
                .map(|x| x.iter().fold(0, |v, b| (v << 1) | u8::from(*b)))
                .collect()
        }
    }
    fn nal(out: &mut Vec<u8>, ty: u8, data: &[u8]) {
        out.extend_from_slice(&[0, 0, 0, 1, ty << 1, 1]);
        let mut zeros = 0;
        for &x in data {
            if zeros >= 2 && x <= 3 {
                out.push(3);
                zeros = 0;
            }
            out.push(x);
            zeros = if x == 0 { zeros + 1 } else { 0 };
        }
    }
    fn stream(depth: u32, primaries: u32, include_hdr: bool) -> Vec<u8> {
        let mut out = Vec::new();
        nal(&mut out, 32, &[0x08]);
        let mut b = Writer::new();
        b.n(0, 4);
        b.n(0, 3);
        b.n(1, 1);
        b.n(0, 2);
        b.n(0, 1);
        b.n(2, 5);
        b.n(0, 32);
        b.n(0, 24);
        b.n(0, 24);
        b.n(120, 8);
        b.ue(0);
        b.ue(1);
        b.ue(1920);
        b.ue(1080);
        b.n(0, 1);
        b.ue(depth);
        b.ue(depth);
        b.ue(4);
        b.n(0, 1);
        b.ue(4);
        b.ue(0);
        b.ue(0);
        for _ in 0..6 {
            b.ue(0);
        }
        b.n(0, 1);
        b.n(0, 2);
        b.n(0, 1);
        b.ue(0);
        b.n(0, 1);
        b.n(0, 2);
        b.n(1, 1);
        b.n(0, 1);
        b.n(0, 1);
        b.n(1, 1);
        b.n(5, 3);
        b.n(0, 1);
        b.n(1, 1);
        b.n(primaries, 8);
        b.n(if primaries == 1 { 1 } else { 16 }, 8);
        b.n(primaries, 8);
        nal(&mut out, 33, &b.finish());
        let mut p = Writer::new();
        p.ue(0);
        p.ue(0);
        nal(&mut out, 34, &p.finish());
        if include_hdr {
            let mut s = vec![137, 24];
            for _ in 0..8 {
                s.extend_from_slice(&10000u16.to_be_bytes());
            }
            s.extend_from_slice(&10000000u32.to_be_bytes());
            s.extend_from_slice(&50u32.to_be_bytes());
            s.push(128);
            nal(&mut out, 39, &s);
        }
        let mut slice = Writer::new();
        slice.n(1, 1);
        slice.n(0, 1);
        slice.ue(0);
        nal(&mut out, 19, &slice.finish());
        out
    }
    #[test]
    fn requires_main10_hdr_metadata() {
        assert!(verify_keyframe(&stream(2, 9, true)));
        assert!(!verify_keyframe(&stream(0, 9, true)));
        assert!(!verify_keyframe(&stream(2, 1, true)));
        assert!(!verify_keyframe(&stream(2, 9, false)));
    }
    #[test]
    fn sdr_requires_bt709_without_mastering_metadata() {
        assert!(verify_main10(&stream(2, 1, false), true));
        assert!(!verify_main10(&stream(2, 1, true), true));
        assert!(!verify_main10(&stream(2, 9, false), true));
        assert!(!verify_main10(&stream(0, 1, false), true));
    }
    #[test]
    fn truncated_streams_fail_cleanly() {
        let s = stream(2, 9, true);
        for i in 0..s.len() {
            assert!(!verify_keyframe(&s[..i]), "length {}", i);
        }
        assert!(!verify_keyframe(&[0, 0, 1, 0xff, 0, 0]));
    }
}
