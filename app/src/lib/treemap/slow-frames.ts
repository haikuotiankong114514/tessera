// No polling or extra animation frames. Retain only slow intervals, so a short
// stall can survive thousands of healthy frames in a long diagnostics session.
const limit = 120;
export type FramePhase = 'resize' | 'hover' | 'selection' | 'filter' | 'layout';
type Gap = {
  // The previous frame's phase can be inherited over many callbacks.
  // Only a fresh mark for the callback ending the gap counts as a trigger.
  phase: FramePhase | 'unknown'; intervalMs: number;
  trigger: FramePhase | 'none'; waitMs?: number;
  startMs: number; endMs: number; previousDrawMs: number; layoutWorkMs: number;
};
type Task = { startMs: number; durationMs: number };

export class SlowFrames {
  private gaps: Gap[] = [];
  private observer?: PerformanceObserver;
  private tasks?: Task[];
  private layoutWorkMs = 0;

  resume() {
    // Some WebKit versions have PerformanceObserver but no Long Tasks API.
    // Missing observations must be distinguishable from an empty collection.
    if (typeof PerformanceObserver === 'undefined'
        || !PerformanceObserver.supportedEntryTypes?.includes('longtask')) return;
    try {
      const observer = new PerformanceObserver(list => {
        if (this.observer === observer) this.collect(list.getEntries());
      });
      observer.observe({ entryTypes: ['longtask'] });
      this.observer = observer;
      this.tasks ??= [];
    } catch {
      // Recording frame and layout timing does not depend on this API.
    }
  }

  private collect(entries: PerformanceEntry[]) {
    for (const entry of entries) {
      if (!this.tasks || entry.entryType !== 'longtask') continue;
      if (this.tasks.length === limit) this.tasks.shift();
      // Never retain task names, attribution, URLs or DOM nodes.
      this.tasks.push({ startMs: entry.startTime, durationMs: entry.duration });
    }
  }

  pause() {
    this.layoutWorkMs = 0;
    if (!this.observer) return;
    this.collect(this.observer.takeRecords());
    this.observer.disconnect();
    this.observer = undefined;
  }

  // Only synchronous decode and apply on the renderer thread, never fetch.
  // Keep this even after the corresponding layoutTrace record rolls off.
  layout(ms: number) { this.layoutWorkMs += ms; }

  frame(previous: { phase?: FramePhase; at: number; startedMs: number; drawMs: number } | null,
        now: number, startedMs: number, trigger?: FramePhase, waitMs?: number) {
    if (previous && now - previous.at > 25) {
      if (this.gaps.length === limit) this.gaps.shift();
      const gap: Gap = {
        phase: previous.phase ?? 'unknown', intervalMs: now - previous.at,
        trigger: trigger ?? 'none',
        startMs: previous.startedMs, endMs: startedMs,
        previousDrawMs: previous.drawMs, layoutWorkMs: this.layoutWorkMs,
      };
      if (trigger && waitMs !== undefined) gap.waitMs = waitMs;
      this.gaps.push(gap);
    }
    this.layoutWorkMs = 0;
  }

  snapshot() {
    // Entries can arrive asynchronously, before or after their rAF interval.
    // Correlate on the shared performance.now() clock in the offline reader.
    if (this.observer) this.collect(this.observer.takeRecords());
    return {
      slowFrameTrace: this.gaps.slice(),
      ...(this.tasks && { longTaskTrace: this.tasks.slice() }),
    };
  }
}
