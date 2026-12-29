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
    expect(s.p95ms).toBe(16.75);
    expect(s.drawP99ms).toBe(2.25);
    expect(s.over20ms).toBe(0);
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
