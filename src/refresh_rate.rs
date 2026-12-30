pub const LEGACY: u32 = 120;

// 旧端没有刷新率字段，零值只关闭扩展档位。
pub fn limit(viewer: u32, source: u32) -> u32 {
    viewer.min(source).max(LEGACY)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slower_display_sets_the_extension_limit() {
        assert_eq!(limit(144, 240), 144);
        assert_eq!(limit(360, 165), 165);
        assert_eq!(limit(360, 360), 360);
    }

    #[test]
    fn legacy_range_survives_missing_or_slow_displays() {
        assert_eq!(limit(0, 240), 120);
        assert_eq!(limit(240, 0), 120);
        assert_eq!(limit(60, 165), 120);
    }
}
