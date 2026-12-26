use std::time::{Duration, Instant};

pub(crate) struct FrameClock {
    deadline: Instant,
    period: Duration,
}

impl FrameClock {
    pub(crate) fn new(now: Instant, period: Duration) -> Self {
        Self {
            deadline: now + period,
            period,
        }
    }

    pub(crate) fn wait(
        &mut self,
        frame_start: Instant,
        now: Instant,
        period: Duration,
    ) -> Duration {
        if self.period != period {
            self.period = period;
            self.deadline = frame_start + period;
        }
        if now >= self.deadline {
            // 丢弃过期时间点，避免阻塞恢复后连续补帧。
            self.deadline = now + period;
            Duration::ZERO
        } else {
            let wait = self.deadline - now;
            self.deadline += period;
            wait
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn fixed_timeline_corrects_short_work_and_skips_long_stall() {
        let start = Instant::now();
        let period = Duration::from_millis(10);
        let mut clock = FrameClock::new(start, period);
        assert_eq!(
            clock.wait(start, start + Duration::from_millis(3), period),
            Duration::from_millis(7)
        );
        assert_eq!(
            clock.wait(start + period, start + Duration::from_millis(45), period),
            Duration::ZERO
        );
        assert_eq!(
            clock.wait(
                start + Duration::from_millis(45),
                start + Duration::from_millis(48),
                period
            ),
            Duration::from_millis(7)
        );
    }
    #[test]
    fn frame_rate_change_restarts_deadline_from_frame_start() {
        let start = Instant::now();
        let mut clock = FrameClock::new(start, Duration::from_millis(10));
        assert_eq!(
            clock.wait(
                start,
                start + Duration::from_millis(3),
                Duration::from_millis(200)
            ),
            Duration::from_millis(197)
        );
    }
}
