import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest';
import { Kind, type Layout, type Rect } from '../backend/codec';
import { makeColoring } from '../coloring';
import { makeTheme } from '../theme';
import { nearlySame, TreemapEngine, type EngineHost, type Painter } from './engine';
import { fluentMotion } from './motion';

const raf = globalThis.requestAnimationFrame;
beforeAll(() => {
  // apply() only schedules a frame; none needs to run here
  globalThis.requestAnimationFrame = () => 1;
});
afterAll(() => {
  globalThis.requestAnimationFrame = raf;
});

function rect(id: number, x: number, y: number, w: number, h: number): Rect {
  return { id, parent: 0, target: 0, count: 0, x, y, w, h, size: 1000, name: '', depth: 1, kind: Kind.File, cat: 0, flags: 0, header: 0, hit: 0, age: 0 };
}

const layout = (rects: Rect[]): Layout => ({ view: 0, rev: 1, bytesPerPx: 1, search: 0, rects });

function engine(scanning = false) {
  const canvas = { getContext: () => ({ setTransform() {}, clearRect() {}, drawImage() {} }) } as unknown as HTMLCanvasElement;
  const theme = makeTheme('light', null);
  const host: EngineHost = { sel: new Set<number>(), hoverId: null, filter: null, coloring: makeColoring('type', theme, []), hits: false, scanning, reduced: false, theme };
  const painter = { scene() {}, overlay() {}, inOverlay: () => false, light: 0, reset() {} } as Painter;
  return new TreemapEngine(canvas, host, painter, fluentMotion, 6);
}

describe('scan scheduling', () => {
  it.each([Kind.File, Kind.Unscanned])('only repaints animated scan overlays (kind %i)', kind => {
    const callbacks: FrameRequestCallback[] = [];
    const ctx = { setTransform() {}, clearRect() {}, drawImage() {} };
    vi.stubGlobal('document', { createElement: () => ({ getContext: () => ctx }) });
    vi.stubGlobal('requestAnimationFrame', (cb: FrameRequestCallback) => callbacks.push(cb));
    try {
      const e = engine(true);
      const observed = vi.fn();
      e.onFrame = observed;
      e.painter.inOverlay = it => it.r.kind === Kind.Unscanned;
      e.apply(layout([{ ...rect(1, 0, 0, 50, 50), kind }]), 'instant');
      callbacks.shift()!(16);
      expect(observed).toHaveBeenCalledWith(16, kind === Kind.Unscanned);
      expect(callbacks).toHaveLength(kind === Kind.Unscanned ? 1 : 0);
      e.apply(layout([]), 'instant');
      expect(callbacks).toHaveLength(1);
      callbacks.shift()!(32);
      expect(observed).toHaveBeenLastCalledWith(32, false);
      expect(observed).toHaveBeenCalledTimes(2);
      expect(callbacks).toHaveLength(0);
    } finally {
      vi.unstubAllGlobals();
    }
  });
});

describe('live layouts', () => {
  it('put sub-pixel moves in place without an animation', () => {
    const e = engine();
    e.apply(layout([rect(1, 10, 10, 200, 100), rect(2, 210, 10, 100, 100)]), 'instant');
    e.apply(layout([rect(1, 10, 10, 200.3, 100), rect(2, 210.3, 10, 99.7, 100)]), 'live');
    for (const id of [1, 2]) {
      const it = e.items.get(id)!;
      expect(it.done).toBe(true);
      expect(it.x + it.w).toBe(it.r.x + it.r.w);
    }
  });

  it('still animate moves you can see', () => {
    const e = engine();
    e.apply(layout([rect(1, 10, 10, 200, 100), rect(2, 210, 10, 100, 100)]), 'instant');
    e.apply(layout([rect(1, 10, 10, 203, 100), rect(2, 213, 10, 97, 100)]), 'live');
    expect(e.items.get(1)!.done).toBe(false);
    expect(e.items.get(2)!.done).toBe(false);
  });

  it('compare every edge', () => {
    const a = { x: 0, y: 0, w: 100, h: 50 };
    expect(nearlySame(a, { x: 0.4, y: -0.4, w: 99.7, h: 50.2 })).toBe(true);
    expect(nearlySame(a, { x: 0, y: 0, w: 100.6, h: 50 })).toBe(false);
    expect(nearlySame(a, { x: 0.3, y: 0, w: 100.3, h: 50 })).toBe(false); // right edge moved 0.6
  });
});

describe('levels', () => {
  it('let a group with the same id leave instead of moving into the new one', () => {
    const e = engine();
    const G = 0x80000000 + 5;
    e.apply(layout([rect(1, 10, 10, 200, 100), rect(G, 210, 10, 100, 100)]), 'instant');
    const old = e.items.get(G)!;
    const cam = () => ({ A: { x: 210, y: 10, w: 100, h: 100 }, B: { x: 0, y: 0, w: 400, h: 300 } });
    e.apply(layout([rect(7, 0, 0, 300, 300), rect(G, 300, 0, 100, 300)]), 'zoom', { cam, renew: [G] });
    const fresh = e.items.get(G)!;
    expect(fresh).not.toBe(old);
    // the old group leaves, growing with the camera to fill the stage
    expect(old.rm).toBe(true);
    expect(old.id).toBeLessThan(0);
    expect(e.items.get(old.id)).toBe(old);
  });
});
