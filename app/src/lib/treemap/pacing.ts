// A session may last hours. Two fixed histograms retain the distribution
// without storing a timestamp for every frame. Bin values are upper bounds,
// capped at 250 ms. The exact largest interval is recorded separately.
const scale = 4;
const last = 250 * scale;
const trendWindows = 60;
class Histogram {
  private bins = new Float64Array(last + 1);
  add(ms: number) {
    this.bins[Math.min(last, Math.ceil(ms * scale))]++;
  }
  quantile(count: number, q: number) {
    let rank = Math.ceil(count * q);
    for (let i = 0; i <= last; i++) {
      rank -= this.bins[i];
      if (rank <= 0) return i / scale;
    }
    return 0;
  }
}

/** Intervals between animation callbacks the engine itself scheduled.
 * An isolated repaint or time spent in the background never creates a gap.
 * Draw cost ends at command submission. GPU completion is not observable here. */
export class FramePacing {
  private intervals = new Histogram();
  private draws = new Histogram();
  private previous: number | null = null;
  private burstMs = 0;
  private windowMs = 0;
  private windowFrames = 0;
  private recentFrames = new Float64Array(trendWindows);
  private recentMs = new Float64Array(trendWindows);
  private first60Fps = 0;
  private below55Streak = 0;
  private streak = 0;
  private previousDraw = 0;
  private totals = {
    intervals: 0, activeMs: 0, longestBurstMs: 0, over20ms: 0, over25ms: 0, over50ms: 0,
    longestOver25ms: 0, maxIntervalMs: 0, windows: 0, firstFps: 0, lastFps: 0, worstFps: 0,
    windowsBelow55: 0, longestBelow55: 0,
    slowAfterHeavyDraw: 0, beforeMaxDrawMs: 0,
  };

  endBurst() {
    this.previous = null;
    this.windowFrames = this.windowMs = this.burstMs = this.streak = this.below55Streak = 0;
  }

  // A window includes the entire interval that crossed one second. Weight
  // by its actual duration so a long stall still counts in full.
  private recentFps() {
    let frames = 0, ms = 0;
    for (let i = 0; i < trendWindows; i++) {
      frames += this.recentFrames[i];
      ms += this.recentMs[i];
    }
    return frames * 1000 / ms;
  }

  private finishWindow() {
    const s = this.totals;
    const fps = this.windowFrames * 1000 / this.windowMs;
    if (!s.windows) s.firstFps = s.worstFps = fps;
    s.lastFps = fps;
    s.worstFps = Math.min(s.worstFps, fps);
    if (fps < 55) {
      s.windowsBelow55++;
      s.longestBelow55 = Math.max(s.longestBelow55, ++this.below55Streak);
    } else this.below55Streak = 0;
    const slot = s.windows % trendWindows;
    this.recentFrames[slot] = this.windowFrames;
    this.recentMs[slot] = this.windowMs;
    s.windows++;
    if (s.windows === trendWindows) this.first60Fps = this.recentFps();
    this.windowFrames = this.windowMs = 0;
  }

  frame(now: number, continues: boolean, drawMs: number) {
    if (!Number.isFinite(now) || !Number.isFinite(drawMs) || drawMs < 0) {
      this.endBurst();
      return;
    }
    if (this.previous != null && now < this.previous) this.endBurst();
    if (this.previous != null && now > this.previous) {
      const ms = now - this.previous;
      const s = this.totals;
      s.intervals++;
      s.activeMs += ms;
      this.burstMs += ms;
      s.longestBurstMs = Math.max(s.longestBurstMs, this.burstMs);
      if (ms > s.maxIntervalMs) {
        s.maxIntervalMs = ms;
        s.beforeMaxDrawMs = this.previousDraw;
      }
      this.intervals.add(ms);
      this.draws.add(drawMs);
      if (ms > 20) s.over20ms++;
      if (ms > 25) {
        s.over25ms++;
        if (this.previousDraw > 1000 / 60) s.slowAfterHeavyDraw++;
        s.longestOver25ms = Math.max(s.longestOver25ms, ++this.streak);
      } else this.streak = 0;
      if (ms > 50) s.over50ms++;
      this.windowFrames++;
      this.windowMs += ms;
      if (this.windowMs >= 1000) this.finishWindow();
    }
    this.previousDraw = drawMs;
    if (continues) this.previous = now;
    else this.endBurst();
  }

  get lastWindowFps() { return this.totals.lastFps; }

  snapshot() {
    const n = this.totals.intervals;
    return {
      ...this.totals,
      ...(this.totals.windows >= trendWindows && {
        first60Fps: this.first60Fps, last60Fps: this.recentFps(),
      }),
      p50ms: this.intervals.quantile(n, 0.50),
      p95ms: this.intervals.quantile(n, 0.95),
      p99ms: this.intervals.quantile(n, 0.99),
      drawP95ms: this.draws.quantile(n, 0.95),
      drawP99ms: this.draws.quantile(n, 0.99),
    };
  }
}
