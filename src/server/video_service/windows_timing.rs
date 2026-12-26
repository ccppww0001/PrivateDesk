use hbb_common::log;
use std::{
    cell::Cell,
    time::{Duration, Instant},
};

thread_local! {
    static ENCODE: Cell<(u64, u128)> = const { Cell::new((0, 0)) };
}

pub(crate) fn record_encode(duration: Duration) {
    ENCODE.with(|value| {
        let (count, micros) = value.get();
        value.set((count + 1, micros + duration.as_micros()));
    });
}

pub(crate) struct CaptureStats {
    started: Instant,
    attempts: u64,
    capture_micros: u128,
    frames: u64,
}

impl CaptureStats {
    pub(crate) fn new() -> Self {
        ENCODE.with(|value| value.set((0, 0)));
        Self {
            started: Instant::now(),
            attempts: 0,
            capture_micros: 0,
            frames: 0,
        }
    }
    pub(crate) fn capture(&mut self, elapsed: Duration, frame: bool) {
        self.attempts += 1;
        self.capture_micros += elapsed.as_micros();
        self.frames += u64::from(frame);
    }
    pub(crate) fn report(&mut self, period: Duration) {
        let elapsed = self.started.elapsed();
        if elapsed < Duration::from_secs(5) {
            return;
        }
        let (encodes, encode_micros) = ENCODE.with(|value| value.replace((0, 0)));
        log::info!("video capture stats: target_fps={:.1}, captured_fps={:.1}, capture_avg_ms={:.2}, encode_avg_ms={:.2}, capture_samples={}, encode_samples={}",
            1.0 / period.as_secs_f64(), self.frames as f64 / elapsed.as_secs_f64(),
            self.capture_micros as f64 / self.attempts.max(1) as f64 / 1000.0,
            encode_micros as f64 / encodes.max(1) as f64 / 1000.0, self.attempts, encodes);
        *self = Self::new();
    }
}

pub(crate) struct SendStats {
    started: Instant,
    count: u64,
    queue_micros: u128,
    send_micros: u128,
    max_queue: Duration,
    max_send: Duration,
}
impl SendStats {
    pub(crate) fn new() -> Self {
        Self {
            started: Instant::now(),
            count: 0,
            queue_micros: 0,
            send_micros: 0,
            max_queue: Duration::ZERO,
            max_send: Duration::ZERO,
        }
    }
    pub(crate) fn record(&mut self, queue: Duration, send: Duration, delay: u32) {
        self.count += 1;
        self.queue_micros += queue.as_micros();
        self.send_micros += send.as_micros();
        self.max_queue = self.max_queue.max(queue);
        self.max_send = self.max_send.max(send);
        let elapsed = self.started.elapsed();
        if elapsed >= Duration::from_secs(5) {
            log::info!("video send stats: sent_fps={:.1}, queue_avg_ms={:.2}, send_avg_ms={:.2}, queue_max_ms={}, send_max_ms={}, last_probe_ms={}, samples={}",
                self.count as f64 / elapsed.as_secs_f64(),
                self.queue_micros as f64 / self.count as f64 / 1000.0,
                self.send_micros as f64 / self.count as f64 / 1000.0, self.max_queue.as_millis(), self.max_send.as_millis(), delay, self.count);
            *self = Self::new();
        }
    }
}
