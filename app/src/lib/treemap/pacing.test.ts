import { describe, expect, it } from 'vitest';
import { FramePacing } from './pacing';
import { AGE_EDGES, ageBand } from '../age';
import { makeColoring } from '../coloring';
import { makeTheme } from '../theme';
import type { Rect } from '../backend/codec';

it('precomputes every age byte and takes a snapshot of the chosen edges', () => {
  const edges = [...AGE_EDGES];
  const coloring = makeColoring('age', makeTheme('light', null), edges);
  edges.length = 0;
  for (let age = 0; age <= 255; age++) {
    expect(coloring.key({ age } as Rect)).toBe(ageBand(age, AGE_EDGES));
  }
});

describe('session animation pacing', () => {
  it('correlates long intervals with the preceding draw, never the following one', () => {
    const p = new FramePacing();
    p.frame(0, true, 18);
    p.frame(34, true, 1);
    p.frame(418, false, 22);
    expect(p.snapshot()).toMatchObject({ longestOver25ms: 2, slowAfterHeavyDraw: 1, beforeMaxDrawMs: 1 });
  });
  it('keeps half an hour of sustained 60 Hz in bounded counters', () => {
    const p = new FramePacing();
    const n = 60 * 60 * 30;
    for (let i = 0; i <= n; i++) p.frame(i * 1000 / 60, i < n, 2.08);
    const s = p.snapshot();
    expect(s.intervals).toBe(n);
    expect(s.activeMs).toBeCloseTo(1800000);
    expect(s.longestBurstMs).toBeCloseTo(1800000);
    expect(s.worstFps).toBeCloseTo(60);
    expect(s.first60Fps).toBeCloseTo(60);
    expect(s.last60Fps).toBeCloseTo(60);
    expect(s.windowsBelow55).toBe(0);
    expect(s.longestBelow55).toBe(0);
    expect(s.p95ms).toBe(16.75);
    expect(s.drawP99ms).toBe(2.25);
    expect(s.over20ms).toBe(0);
  });

  it('weights the first and rolling last 60 full windows by their actual durations', () => {
    const p = new FramePacing();
    let now = 0;
    p.frame(now, true, 1);
    function second(frames: number) {
      for (let i = 1; i <= frames; i++) p.frame(now + Math.floor(i * 1000 / frames), true, 1);
      now += 1000;
    }
    for (let i = 0; i < 59; i++) second(60);
    expect(p.snapshot()).not.toHaveProperty('first60Fps');
    expect(p.snapshot()).not.toHaveProperty('last60Fps');
    p.frame(now += 2000, true, 1); // One complete window containing a two-second stall.
    const first = (59 * 60 + 1) / 61;
    expect(p.snapshot()).toMatchObject({ windows: 60, first60Fps: first, last60Fps: first });
    second(55);
    expect(p.snapshot()).toMatchObject({
      windows: 61, first60Fps: first, last60Fps: (58 * 60 + 1 + 55) / 61,
    });
    for (let i = 0; i < 59; i++) second(55);
    expect(p.snapshot()).toMatchObject({
      windows: 120, first60Fps: first, last60Fps: 55, windowsBelow55: 1, longestBelow55: 1,
    });
    p.frame(now += 3000, true, 1);
    for (let i = 0; i < 59; i++) second(50);
    expect(p.snapshot()).toMatchObject({
      windows: 180, first60Fps: first, last60Fps: (59 * 50 + 1) / 62,
      windowsBelow55: 61, longestBelow55: 60,
    });
    second(50);
    p.frame(now + 700, false, 1); // Partial final window still contributes to interval totals.
    expect(p.snapshot()).toMatchObject({
      windows: 181, first60Fps: first, last60Fps: 50, longestBelow55: 61, activeMs: now + 700,
    });
  });

  it('retains completed windows across pauses but breaks streaks and restarts partial windows', () => {
    const p = new FramePacing();
    p.frame(0, true, 1);
    for (let i = 1; i <= 30; i++) p.frame(i * 1000, true, 1);
    p.frame(30500, true, 1);
    p.endBurst();
    p.frame(50000, true, 1);
    p.frame(50500, true, 1);
    expect(p.snapshot()).toMatchObject({ windows: 30, activeMs: 31000 });
    for (let i = 1; i <= 30; i++) p.frame(50000 + i * 1000, i < 30, 1);
    expect(p.snapshot()).toMatchObject({
      windows: 60, windowsBelow55: 60, longestBelow55: 30, first60Fps: 61 / 60, last60Fps: 61 / 60,
    });
    p.frame(90000, true, 1);
    p.frame(91000, false, 1);
    expect(p.snapshot()).toMatchObject({ windows: 61, windowsBelow55: 61, longestBelow55: 30 });
  });

  it('does not join slow windows across invalid samples or a clock reset', () => {
    const p = new FramePacing();
    for (const [time, draw] of [[NaN, 1], [Infinity, 1], [1800, -1], [1800, NaN], [0, 1]]) {
      p.frame(0, true, 1);
      p.frame(1000, true, 1);
      p.frame(1500, true, 1);
      p.frame(time, true, draw);
    }
    p.frame(1000, false, 1); // Last backwards timestamp began another valid burst at zero.
    expect(p.snapshot()).toMatchObject({
      intervals: 11, activeMs: 8500, windows: 6, windowsBelow55: 6, longestBelow55: 1,
    });
  });

  it('counts uninterrupted gaps, but never bridges idle frames or visibility changes', () => {
    const p = new FramePacing();
    p.frame(0, false, 1);
    p.frame(9000, true, 1);
    p.frame(9025, true, 2);
    p.frame(9051, true, 3);
    p.frame(9101, false, 4);
    p.frame(30000, true, 2);
    p.endBurst();
    p.frame(45000, true, 2);
    p.frame(45051, false, 5);
    expect(p.snapshot()).toMatchObject({
      intervals: 4, activeMs: 152, longestBurstMs: 101, windows: 0, worstFps: 0,
      over20ms: 4, over25ms: 3, over50ms: 1, longestOver25ms: 2, maxIntervalMs: 51,
    });
  });

  it('keeps exact long pauses and distinguishes a slower last window', () => {
    const p = new FramePacing();
    for (let i = 0; i <= 50; i++) p.frame(20 * i, true, 4);
    p.frame(2000, true, 1);
    for (let i = 1; i <= 40; i++) p.frame(2000 + i * 25, i < 40, 6);
    expect(p.snapshot()).toMatchObject({
      windows: 3, firstFps: 50, lastFps: 40, worstFps: 1, maxIntervalMs: 1000, p99ms: 250,
    });
  });
});
