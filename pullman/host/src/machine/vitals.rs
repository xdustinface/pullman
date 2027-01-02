//! The last ten minutes of the machine's CPU and swap, sampled by the host itself, so the
//! page has a line to draw the moment it opens.

use std::collections::VecDeque;
use std::time::Duration;

use serde::Serialize;

use crate::machine::platform::{self, CpuTicks};

/// How often the host takes a sample. One costs a few system calls and starts no process.
pub(super) const TICK: Duration = Duration::from_secs(10);
const SPAN_SECONDS: f64 = 600.0;
// Samples further apart than this had a sleeping machine between them.
const MAX_GAP_SECONDS: f64 = 60.0;

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
pub(super) struct Sample {
    ts: f64,
    /// The percent of core time spent busy since the sample before.
    cpu: Option<f64>,
    swap_mb: Option<u64>,
}

#[derive(Default)]
pub(super) struct Vitals {
    samples: VecDeque<Sample>,
    before: Option<(f64, CpuTicks)>,
}

impl Vitals {
    pub(super) fn sample(&mut self, now: f64) {
        self.add(now, platform::cpu_ticks(), platform::memory().swap_mb);
    }

    fn add(&mut self, now: f64, ticks: Option<CpuTicks>, swap_mb: Option<u64>) {
        let cpu = self
            .before
            .filter(|(ts, _)| (0.0..=MAX_GAP_SECONDS).contains(&(now - ts)))
            .and_then(|(_, before)| ticks?.busy_since(before));
        self.before = ticks.map(|t| (now, t));
        self.samples.push_back(Sample {
            ts: now,
            cpu,
            swap_mb,
        });
        self.samples
            .retain(|s| (0.0..=SPAN_SECONDS).contains(&(now - s.ts)));
    }

    /// The samples, oldest first.
    pub(super) fn samples(&self) -> Vec<Sample> {
        self.samples.iter().copied().collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ten_minutes_are_kept_and_a_gap_has_no_cpu() {
        let mut v = Vitals::default();
        let at = |busy, idle| Some(CpuTicks { busy, idle });
        v.add(0.0, at(100, 100), Some(5));
        v.add(10.0, at(175, 125), Some(6));
        v.add(200.0, at(300, 300), None);
        v.add(210.0, None, Some(7));
        v.add(220.0, at(400, 400), Some(7));
        let cpu: Vec<_> = v.samples().iter().map(|s| s.cpu).collect();
        assert_eq!(cpu, [None, Some(75.0), None, None, None]);
        assert_eq!(v.samples()[1].swap_mb, Some(6));
        v.add(610.0, at(500, 500), Some(8));
        let kept: Vec<_> = v.samples().iter().map(|s| s.ts).collect();
        assert_eq!(kept, [10.0, 200.0, 210.0, 220.0, 610.0]);
    }
}
