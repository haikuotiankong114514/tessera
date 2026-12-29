import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { SlowFrames } from './lib/treemap/slow-frames';
import { encodeLayout, groupId, Kind, NONE, Note, type Rect } from './lib/backend/codec';

// Drive the same entry point as WKWebView, keeping the real codec, engine,
// hit testing, selection and layout scheduling. No WebKit or GPU timing here.
const initial = {
  generation: 1, view: 0, rev: 1, logical: false, ready: true, active: true,
  level: undefined as number | undefined, inLevel: false, colorByAge: false, searchID: 0,
  scanning: false, showStats: false, traceLayouts: false, reduced: true, selection: [] as number[],
  scheme: 'light', accent: '#0066ff', lang: 'en', filter: undefined as number | undefined,
};
type Bridge = {
  update(state: typeof initial): void;
  measure(): { requests: number; layoutBytes: number; layoutTrace: { outcome: string }[];
    pacing?: { intervals: number; over25ms: number; maxIntervalMs: number };
    frameTrace: { phase: string; intervalMs?: number; waitMs?: number }[];
    slowFrameTrace?: unknown[]; longTaskTrace?: unknown[];
    errors: string[]; stats: { rects: number } };
  dispose(): void;
};

function tile(id: number, x: number, name = 'item'): Rect {
  return { id, x, name, parent: 0, target: id, kind: Kind.File, y: 0, w: 100, h: 80,
    count: 0, size: 123, cat: 0, depth: 1, flags: 0, header: 0, hit: 0, age: 0 };
}
const folder = { ...tile(3, 200, 'folder'), kind: Kind.DirLeaf, target: 31 };
const layout = (rects: Rect[], view = 0, search = 0) =>
  encodeLayout({ rects, view, rev: 1, bytesPerPx: 1, search });

async function mount() {
  vi.resetModules();
  vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'performance'] });
  const posts: { action: string; ids?: number[] }[] = [];
  const webkit = { messageHandlers: { tessera: { postMessage: (value: typeof posts[number]) => posts.push(value) } } };
  const page = { webkit, setTimeout, clearTimeout, tessera: undefined as Bridge | undefined };
  vi.stubGlobal('window', page);
  const ctx = {
    clearRect() {}, drawImage() {}, setTransform() {}, save() {}, restore() {}, beginPath() {},
    rect() {}, roundRect() {}, clip() {}, fill() {}, stroke() {},
    font: '', measureText: vi.fn((text: string) => ({ width: text.length * 6 })),
    fillText: vi.fn(),
  };
  const canvas = () => Object.assign(new EventTarget(), {
    width: 0, height: 0, style: {}, focus() {}, getContext: (type: string) => type === '2d' ? ctx : null,
  });
  const map = canvas();
  const message = { textContent: '' };
  const tip = { hidden: true, textContent: '', offsetWidth: 72, offsetHeight: 20, style: {} };
  const nodes = new Map<string, unknown>([['#map', map], ['#gpu', canvas()], ['#message', message], ['#tip', tip]]);
  const doc = Object.assign(new EventTarget(), { hidden: false, documentElement: { style: {} },
    createElement: canvas, querySelector: (selector: string) => nodes.get(selector) });
  vi.stubGlobal('document', doc);
  vi.stubGlobal('Path2D', class { rect() {} roundRect() {} addPath() {} });
  let frameID = 0;
  const frames = new Map<number, FrameRequestCallback>();
  vi.stubGlobal('requestAnimationFrame', (cb: FrameRequestCallback) => {
    frames.set(++frameID, cb);
    return frameID;
  });
  vi.stubGlobal('cancelAnimationFrame', (id: number) => { frames.delete(id); });
  function draw(time: number) {
    // Painter and timing callbacks share a frame. Newly requested work waits
    // for the next frame, and an earlier callback can cancel a later one.
    for (const id of [...frames.keys()]) {
      const callback = frames.get(id);
      frames.delete(id);
      callback?.(time);
    }
  }
  let notifyResize: () => void;
  const disconnect = vi.fn();
  vi.stubGlobal('ResizeObserver', class {
    constructor(cb: () => void) { notifyResize = cb; }
    observe() {}
    disconnect = disconnect;
  });
  const scale = new EventTarget();
  vi.stubGlobal('matchMedia', () => scale);
  vi.stubGlobal('innerWidth', 640);
  vi.stubGlobal('innerHeight', 360);
  vi.stubGlobal('devicePixelRatio', 1);
  const calls: { url: URL; signal?: AbortSignal | null; resolve: (response: Response) => void }[] = [];
  vi.stubGlobal('fetch', (url: string, init?: RequestInit) => new Promise<Response>(resolve => {
    calls.push({ url: new URL(url), signal: init?.signal, resolve });
  }));
  await import('./macos');
  const api = page.tessera!;
  let state = initial;
  function update(changes: Partial<typeof initial> = {}) {
    state = { ...state, ...changes };
    api.update(state);
  }
  function resize(width: number, height = 360) {
    vi.stubGlobal('innerWidth', width);
    vi.stubGlobal('innerHeight', height);
    notifyResize();
  }
  function input(type: string, x: number, extra: Partial<MouseEvent & KeyboardEvent> = {}) {
    const event = Object.assign(new Event(type, { cancelable: true }), { button: 0, clientX: x, clientY: 40 }, extra);
    map.dispatchEvent(event);
    return event;
  }
  async function reply(index: number, body: ArrayBuffer | string | null, status = 200) {
    calls[index].resolve(new Response(body, { status }));
    await vi.advanceTimersByTimeAsync(0);
  }
  const query = (index: number) => Object.fromEntries(calls[index].url.searchParams);
  return { api, update, posts, calls, query, reply, resize, scale, disconnect, map, message, tip, input, draw, frames, doc, ctx };
}

let web: Awaited<ReturnType<typeof mount>>;
beforeEach(async () => { web = await mount(); });
afterEach(() => {
  web?.api.dispose();
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

describe('macOS layout bridge', () => {
  it('moves wrapping tooltips without a synchronous layout read', async () => {
    const { update, reply, input, tip } = web;
    const label = '很长的文件名'.repeat(50);
    update();
    await reply(0, layout([tile(1, 0), { ...tile(2, 540, label), h: 360 }]));
    const read = vi.fn(() => 42);
    Object.defineProperties(tip, { offsetWidth: { get: read }, offsetHeight: { get: read } });
    input('pointermove', 10);
    input('pointermove', 635, { clientY: 355 });
    expect(tip.hidden).toBe(false);
    expect(tip.textContent).toBe(label);
    expect(tip.style).toMatchObject({
      transform: 'translate(clamp(0px, 647px, 100vw - 100% - 8px), clamp(0px, 371px, 100vh - 100% - 8px))',
    });
    expect(read).not.toHaveBeenCalled();
    input('pointerleave', 635);
    expect(tip.hidden).toBe(true);
  });

  it('keeps a visible tooltip across labeled tiles and hides it during a deferred lookup', async () => {
    const { update, reply, input, tip, calls } = web;
    update();
    await reply(0, layout([tile(1, 0, 'first'), tile(2, 100, 'second'), tile(3, 200, '')]));
    const changes: boolean[] = [];
    let hidden = true;
    Object.defineProperty(tip, 'hidden', {
      get: () => hidden,
      set: (value: boolean) => { changes.push(value); hidden = value; },
    });
    input('pointermove', 10);
    input('pointermove', 110);
    expect(changes).toEqual([false]);
    expect(tip.textContent).toBe('second');
    input('pointermove', 210);
    expect(tip.hidden).toBe(true);
    expect(tip.textContent).toBe('');
    await vi.advanceTimersByTimeAsync(60);
    expect(calls[1].url.pathname).toBe('/tile-name');
    input('pointermove', 10);
    await reply(1, 'stale');
    expect(tip.textContent).toBe('first');
    expect(changes).toEqual([false, true, false]);
    input('pointermove', 410);
    expect(tip.hidden).toBe(true);
  });

  it('caches repeated labels by font weight without reading Canvas font back', async () => {
    const { update, reply, draw, ctx } = web;
    update();
    const font = vi.fn(() => '');
    Object.defineProperty(ctx, 'font', { get: font, set: () => {} });
    const file = { ...tile(1, 0, '1 KB'), size: 1024 };
    await reply(0, layout([file, { ...file, id: 2, x: 100 }]));
    ctx.measureText.mockClear();
    draw(10);
    expect(ctx.measureText.mock.calls.filter(([s]) => s === '1 KB')).toHaveLength(2);
    expect(font).not.toHaveBeenCalled();
    update({ scheme: 'dark' });
    draw(20);
    expect(ctx.measureText.mock.calls.filter(([s]) => s === '1 KB')).toHaveLength(4);
  });

  it('waits for a ready active scan and nonzero size, then requests only the newest view', async () => {
    const { update, calls, posts, query, resize, reply } = web;
    expect(posts).toMatchObject([{ action: 'ready' }]);
    update({ ready: false });
    update({ ready: true, active: false });
    update({ view: 4, rev: 2 });
    resize(0);
    update({ active: true });
    expect(calls).toHaveLength(0);
    resize(800);
    expect(calls).toHaveLength(1);
    expect(query(0)).toMatchObject({ generation: '1', view: '4', force: 'true', width: '800', height: '360' });
    await reply(0, layout([], 4));
    update({ active: false });
    update({ rev: 3 });
    update({ rev: 4 });
    expect(calls).toHaveLength(1);
    update({ active: true });
    expect(query(1).force).toBe('false');
    await reply(1, null, 204);
  });

  it('coalesces resizes, drops the old geometry and re-requests on a scale change', async () => {
    const { api, calls, query, reply, resize, scale, map } = web;
    web.update();
    resize(720);
    resize(800);
    expect(calls).toHaveLength(1);
    await reply(0, layout([folder]));
    expect(api.measure().stats.rects).toBe(0);
    expect(query(1)).toMatchObject({ width: '800', force: 'true' });
    await reply(1, layout([tile(1, 0), folder]));
    expect(api.measure()).toMatchObject({ requests: 1, stats: { rects: 2 } });
    resize(800);
    expect(calls).toHaveLength(2);
    vi.stubGlobal('devicePixelRatio', 2);
    scale.dispatchEvent(new Event('change'));
    expect(map.width).toBe(1600);
    expect(query(2)).toMatchObject({ width: '800', force: 'true' });
    await reply(2, layout([]));
  });

  it('rejects stale layouts and errors across navigation, size mode changes and rescans', async () => {
    const { api, calls, query, reply, update, input, posts } = web;
    update();
    await reply(0, layout([folder]));
    update({ view: 31 });
    update({ view: 40 });
    update({ logical: true });
    input('pointerdown', 250);
    input('dblclick', 250);
    input('contextmenu', 250);
    input('keydown', 0, { key: 'ArrowRight' });
    expect(posts).toHaveLength(1);
    expect(calls).toHaveLength(2);
    await reply(1, layout([tile(42, 0)], 31));
    expect(query(2)).toMatchObject({ view: '40', logical: 'true', force: 'true' });
    update({ generation: 2, view: 0 });
    expect(api.measure().stats.rects).toBe(0);
    await reply(2, null, 409);
    expect(query(3)).toMatchObject({ generation: '2', view: '0' });
    await reply(3, layout([tile(99, 0)]));
    expect(api.measure()).toMatchObject({ requests: 2, errors: [] });
    input('pointerdown', 50);
    expect(posts.at(-1)).toMatchObject({ action: 'select', ids: [99], generation: 2, view: 0, logical: true });
  });

  it('refreshes empty-state text after a 200 then a 204, including language changes', async () => {
    const { update, message, reply, query, calls, api } = web;
    update({ scanning: true });
    expect(query(0)).not.toHaveProperty('trace');
    await reply(0, layout([]));
    expect(message.textContent).toBe('Discovering files…');
    update({ scanning: false });
    expect(query(1).force).toBe('false');
    await reply(1, null, 204);
    expect(message.textContent).toBe('No files to display');
    update({ lang: 'zh-CN' });
    expect(query(2).force).toBe('true');
    await reply(2, layout([]));
    expect(message.textContent).toBe('这里没有可显示的文件');
    expect(calls).toHaveLength(3);
    update({ rev: 2 });
    await reply(3, layout([folder]));
    expect(message.textContent).toBe('');
    expect(api.measure().errors).toEqual([]);
    expect(api.measure().layoutTrace).toEqual([]);
  });

  it('reports malformed layout bytes and permits a clean retry on the next revision', async () => {
    const { api, posts, reply, update, query } = web;
    update();
    await reply(0, new ArrayBuffer(3));
    expect(posts.at(-1)).toMatchObject({ action: 'error', message: expect.stringContaining('too short') });
    update({ rev: 2 });
    expect(query(1).force).toBe('true');
    const bytes = layout([folder]);
    await reply(1, bytes);
    expect(api.measure()).toMatchObject({ requests: 1, layoutBytes: bytes.byteLength, stats: { rects: 1 } });
  });

  it('retries a failed forced request once and restores interaction on success', async () => {
    const { update, reply, input, calls, posts, query } = web;
    update();
    await reply(0, null, 503);
    await vi.advanceTimersByTimeAsync(249);
    expect(calls).toHaveLength(1);
    await vi.advanceTimersByTimeAsync(1);
    expect(query(1).force).toBe('true');
    await reply(1, layout([folder]));
    input('pointerdown', 250);
    expect(posts.at(-1)).toMatchObject({ action: 'select', ids: [3] });
    update({ view: 7 });
    await reply(2, null, 500);
    await vi.advanceTimersByTimeAsync(250);
    await reply(3, null, 500);
    await vi.advanceTimersByTimeAsync(2000);
    expect(calls).toHaveLength(4);
  });

  it('cancels a delayed retry on newer geometry or disposal', async () => {
    const { update, reply, resize, calls, api } = web;
    update();
    await reply(0, null, 500);
    resize(801);
    await vi.advanceTimersByTimeAsync(500);
    await reply(1, null, 500);
    expect(calls).toHaveLength(2);
    api.dispose();
    await vi.advanceTimersByTimeAsync(500);
    expect(calls).toHaveLength(2);
  });

  it('sends statistics only while diagnostics are enabled, including an immediate snapshot', async () => {
    const { update, posts, reply, draw, calls } = web;
    update();
    await reply(0, layout([]));
    draw(10);
    expect(posts).toHaveLength(1);
    update({ showStats: true });
    expect(posts.at(-1)).toMatchObject({ action: 'render-status', stats: { rects: 0 } });
    draw(310);
    expect(posts.filter(p => p.action === 'render-status')).toHaveLength(2);
    update({ showStats: false });
    draw(610);
    expect(posts.filter(p => p.action === 'render-status')).toHaveLength(2);
    expect(calls).toHaveLength(1);
  });

  it.each(['traceLayouts', 'showStats'] as const)('traces accepted and unchanged layouts with %s', async key => {
    const { api, update, reply, query, posts } = web;
    update({ [key]: true, view: 12 });
    await reply(0, layout([tile(4, 0)], 12));
    update({ rev: 2 });
    await reply(1, null, 204);
    expect(query(0).trace).toMatch(/^\d+$/);
    expect(query(1).trace).toMatch(/^\d+$/);
    expect(query(0).trace).not.toEqual(query(1).trace);
    const details = { generation: 1, view: 12, width: 640, height: 360, roundTripMs: expect.any(Number) };
    expect(api.measure().layoutTrace).toMatchObject([
      { ...details, id: Number(query(0).trace), force: true, status: 200, outcome: 'applied',
        decodedMs: expect.any(Number), applyMs: expect.any(Number) },
      { ...details, id: Number(query(1).trace), force: false, status: 204, outcome: 'unchanged' },
    ]);
    expect(api.measure().requests).toBe(1);
    expect(posts.some(p => p.action === 'render-status')).toBe(key === 'showStats');
    update({ [key]: false, rev: 3 });
    expect(query(2)).not.toHaveProperty('trace');
    await reply(2, null, 204);
    expect(api.measure().layoutTrace).toEqual([]);
  });

  it('times the first callback after apply independently of request latency, only for a 200', async () => {
    const { api, update, reply, draw, frames, posts } = web;
    update({ showStats: true });
    await vi.advanceTimersByTimeAsync(40);
    await reply(0, layout([]));
    expect(api.measure().layoutTrace[0]).not.toHaveProperty('nextFrameMs');
    expect(frames.size).toBe(2);
    await vi.advanceTimersByTimeAsync(12);
    draw(52);
    expect(api.measure().layoutTrace[0]).toMatchObject({ roundTripMs: 40, nextFrameMs: 12 });
    expect(posts.filter(p => p.action === 'render-status')).toHaveLength(2);
    update({ rev: 2 });
    await reply(1, null, 204);
    await vi.advanceTimersByTimeAsync(8);
    draw(60);
    expect(api.measure().layoutTrace[1]).not.toHaveProperty('nextFrameMs');
  });

  it('isolates late frame callbacks and in-flight responses when tracing is closed and reopened', async () => {
    const { api, update, reply, draw, query } = web;
    update({ showStats: true });
    await reply(0, layout([]));
    const oldSample = api.measure().layoutTrace[0];
    update({ rev: 2 });
    update({ showStats: false });
    update({ showStats: true, rev: 3 });
    await reply(1, layout([]));
    expect(api.measure().layoutTrace).toEqual([]);
    await reply(2, layout([]));
    await vi.advanceTimersByTimeAsync(15);
    draw(15);
    expect(oldSample).not.toHaveProperty('nextFrameMs');
    expect(api.measure().layoutTrace).toMatchObject([{ id: Number(query(2).trace), nextFrameMs: 15 }]);
  });

  it('does not publish delayed timings, statistics or new work after disposal', async () => {
    const { api, update, reply, draw, calls, posts, resize } = web;
    update({ showStats: true });
    await reply(0, layout([]));
    const sample = api.measure().layoutTrace[0];
    const count = posts.length;
    api.dispose();
    update({ rev: 2 });
    resize(710);
    await vi.advanceTimersByTimeAsync(20);
    draw(20);
    expect(sample).not.toHaveProperty('nextFrameMs');
    expect(calls).toHaveLength(1);
    expect(posts).toHaveLength(count);
  });

  it('keeps a bounded trace and excludes late samples after a scan change or opt-out', async () => {
    const { api, update, reply, query } = web;
    update({ traceLayouts: true });
    await reply(0, layout([]));
    for (let i = 1; i <= 120; i++) {
      update({ rev: i + 1 });
      await reply(i, null, 204);
    }
    const trace = api.measure().layoutTrace;
    expect(trace).toHaveLength(120);
    expect(trace[0]).toMatchObject({ id: Number(query(1).trace), outcome: 'unchanged' });
    update({ rev: 122 });
    update({ generation: 2 });
    await reply(121, null, 204);
    expect(api.measure().layoutTrace).toEqual([]);
    expect(query(122).generation).toBe('2');
    update({ traceLayouts: false });
    await reply(122, layout([folder]));
    expect(api.measure().layoutTrace).toEqual([]);
    expect(api.measure().stats.rects).toBe(1);
  });

  it('attributes discarded and failed responses to their original view and dimensions', async () => {
    const { api, resize, reply, update } = web;
    update({ traceLayouts: true });
    resize(900);
    update({ view: 8 });
    await reply(0, layout([folder]));
    await reply(1, null, 500);
    expect(api.measure().layoutTrace).toMatchObject([
      { view: 0, width: 640, status: 200, outcome: 'stale' },
      { view: 8, width: 900, status: 500, outcome: 'error' },
    ]);
    expect(api.measure().requests).toBe(0);
    expect(api.measure().errors).toHaveLength(1);
  });

  it('drops an in-flight response and pending navigation on disposal', async () => {
    const { update, calls, disconnect, reply, api } = web;
    update();
    update({ view: 10 });
    api.dispose();
    await reply(0, layout([folder]));
    expect(disconnect).toHaveBeenCalled();
    expect(calls).toHaveLength(1);
    expect(api.measure().requests).toBe(0);
  });
});

describe('macOS engine frame diagnostics', () => {
  const small = { ...tile(4, 0, 'private-name'), w: 22, h: 15, y: 32 };
  async function tick(ms: number) {
    await vi.advanceTimersByTimeAsync(ms);
    web.draw(performance.now());
  }

  it('reports the first nonempty static layout even after a recent empty paint', async () => {
    const { update, reply, posts, frames } = web;
    update({ showStats: true });
    await tick(16);
    expect(posts.at(-1)).toMatchObject({ action: 'render-status', stats: { rects: 0, busy: false } });
    await vi.advanceTimersByTimeAsync(100);
    await reply(0, layout([small]));
    await tick(16);
    expect(posts.at(-1)).toMatchObject({ action: 'render-status', stats: { rects: 1, busy: false } });
    expect(frames.size).toBe(0);
  });

  it('publishes a pacing second completed by the final frame without scheduling more work', async () => {
    const { update, reply, posts, frames } = web;
    update({ showStats: true, reduced: false });
    await reply(0, layout([small]));
    await tick(10);
    for (let i = 0; i < 50; i++) {
      if (i % 10 === 0) update({ filter: i % 20 === 0 ? 2 : undefined });
      await tick(20);
    }
    update({ reduced: true });
    await tick(20);
    expect(posts.at(-1)).toMatchObject({ action: 'render-status', stats: { busy: false, lastWindowFps: 50 } });
    expect(frames.size).toBe(0);
  });

  it('leaves diagnostics off by default and does not schedule idle callbacks when enabled', async () => {
    const { api, update, reply, frames, input } = web;
    update();
    await reply(0, layout([small]));
    await tick(16);
    expect(api.measure().frameTrace).toEqual([]);
    expect(api.measure().slowFrameTrace).toBeUndefined();
    update({ showStats: true });
    await tick(16);
    expect(frames.size).toBe(0);
    await vi.advanceTimersByTimeAsync(5000);
    input('pointermove', 10);
    await tick(12);
    expect(api.measure().frameTrace).toEqual([{ phase: 'hover', waitMs: 12 }]);
    expect(frames.size).toBe(0);
  });

  it('separates event waits from continuous animation intervals and keeps long gaps', async () => {
    const { api, update, reply, input, resize } = web;
    update({ traceLayouts: true, reduced: false });
    await reply(0, layout([small]));
    await tick(8);
    input('pointermove', 10);
    await tick(6);
    await tick(16);
    await tick(44);
    input('pointerdown', 10);
    await tick(12);
    update({ selection: [4], filter: 2 });
    await tick(10);
    resize(720);
    await tick(18);
    expect(api.measure().frameTrace).toEqual([
      { phase: 'layout', waitMs: 8 }, { phase: 'hover', waitMs: 6 },
      { phase: 'hover', intervalMs: 16 }, { phase: 'hover', intervalMs: 44 },
      { phase: 'selection', waitMs: 12, intervalMs: 12 },
      { phase: 'filter', waitMs: 10, intervalMs: 10 },
      { phase: 'resize', waitMs: 18, intervalMs: 18 },
    ]);
    expect(api.measure().pacing).toMatchObject({ intervals: 5, over25ms: 1, maxIntervalMs: 44 });
    expect(api.measure().slowFrameTrace).toMatchObject([{ phase: 'hover', trigger: 'none', intervalMs: 44 }]);
    await reply(1, layout([]));
  });

  it('uses actual callback entry times for layout correlation and the prior phase for a gap', async () => {
    vi.stubGlobal('PerformanceObserver', undefined);
    const { api, update, reply, input, draw } = web;
    update({ traceLayouts: true, reduced: false });
    await reply(0, layout([small]));
    await tick(8);
    input('pointermove', 10);
    await tick(6);
    update({ rev: 2 });
    await vi.advanceTimersByTimeAsync(40);
    await reply(1, null, 204);
    input('pointerdown', 10);
    await vi.advanceTimersByTimeAsync(41);
    draw(75); // Assigned rAF stamp is 20 ms behind actual callback entry.
    const report = api.measure();
    expect(report.layoutTrace[1]).toMatchObject({ startMs: 14, roundTripMs: 40 });
    expect(report.slowFrameTrace).toEqual([
      { phase: 'hover', trigger: 'selection', waitMs: 21, startMs: 14, endMs: 95, intervalMs: 61,
        previousDrawMs: 0, layoutWorkMs: 0 },
    ]);
    expect(report.longTaskTrace).toBeUndefined();
    update({ generation: 2 });
    expect(api.measure().slowFrameTrace).toEqual([]);
    update({ traceLayouts: false });
    expect(api.measure().slowFrameTrace).toBeUndefined();
  });

  it('records only the first new trigger and omits waits for earlier rAF timestamps', async () => {
    const { api, update, reply, input, draw } = web;
    update({ traceLayouts: true, reduced: false });
    await reply(0, layout([small]));
    await tick(8);
    input('pointermove', 10);
    await tick(6);
    await vi.advanceTimersByTimeAsync(40);
    update({ filter: 2 });
    input('pointerdown', 10);
    draw(50); // First trigger at 54, after the rAF timestamp.
    const report = api.measure();
    expect(report.frameTrace.at(-1)).toEqual({ phase: 'filter', intervalMs: 36 });
    expect(report.slowFrameTrace).toEqual([
      { phase: 'hover', trigger: 'filter', startMs: 14, endMs: 54, intervalMs: 36,
        previousDrawMs: 0, layoutWorkMs: 0 },
    ]);
  });

  it('retains only slow intervals, with preceding draw and synchronous layout work', () => {
    const trace = new SlowFrames();
    trace.layout(7);
    trace.frame(null, 1, 1);
    trace.frame({ at: 1, startedMs: 1, drawMs: 10 }, 26, 26); // Exactly 25 ms.
    expect(trace.snapshot().slowFrameTrace).toEqual([]);
    for (let i = 0; i < 121; i++) {
      const at = 26 + i * 40;
      trace.layout(2);
      trace.layout(16);
      trace.frame({ at, startedMs: at, drawMs: 17 }, at + 40, at + 40);
    }
    const gaps = trace.snapshot().slowFrameTrace;
    expect(gaps).toHaveLength(120);
    expect(gaps[0]).toEqual({ phase: 'unknown', trigger: 'none', startMs: 66, endMs: 106, intervalMs: 40,
      previousDrawMs: 17, layoutWorkMs: 18 });
    expect(gaps.at(-1)?.layoutWorkMs).toBe(18);
  });

  it('collects only bounded task timings during active diagnostics and ignores late observers', () => {
    const { api, update } = web;
    const callbacks: ((list: { getEntries(): unknown[] }) => void)[] = [];
    const observe = vi.fn(), disconnect = vi.fn();
    const queued: unknown[] = [];
    vi.stubGlobal('PerformanceObserver', class {
      static supportedEntryTypes = ['longtask'];
      constructor(cb: typeof callbacks[number]) { callbacks.push(cb); }
      observe = observe;
      disconnect = disconnect;
      takeRecords() { return queued.splice(0); }
    });
    update();
    expect(observe).not.toHaveBeenCalled();
    update({ showStats: true });
    update({ rev: 2 });
    expect(observe).toHaveBeenCalledTimes(1);
    const entry = { entryType: 'longtask', name: 'private', startTime: 4, duration: 55 };
    callbacks[0]({ getEntries: () => Array(120).fill(entry) });
    queued.push({ ...entry, startTime: 100 });
    const trace = api.measure().longTaskTrace;
    expect(trace).toHaveLength(120);
    expect(trace?.at(-1)).toEqual({ startMs: 100, durationMs: 55 });
    update({ active: false });
    expect(disconnect).toHaveBeenCalledTimes(1);
    update({ active: true });
    update({ generation: 2 });
    callbacks[0]({ getEntries: () => [entry] });
    callbacks[1]({ getEntries: () => [entry] });
    expect(api.measure().longTaskTrace).toEqual([]);
    api.dispose();
    expect(disconnect).toHaveBeenCalledTimes(3);
  });

  it.each(['native', 'document'])('does not count time across %s backgrounding', async reason => {
    const { api, update, reply, input, doc } = web;
    update({ traceLayouts: true, reduced: false });
    await reply(0, layout([small]));
    await tick(6);
    input('pointermove', 10);
    await tick(10);
    const before = api.measure().frameTrace;
    if (reason === 'native') update({ active: false });
    else { doc.hidden = true; doc.dispatchEvent(new Event('visibilitychange')); }
    await tick(1000);
    if (reason === 'native') update({ active: true });
    else { doc.hidden = false; doc.dispatchEvent(new Event('visibilitychange')); }
    input('pointerdown', 10);
    await tick(8);
    expect(api.measure().frameTrace).toEqual([...before, { phase: 'selection', waitMs: 8 }]);
    expect(api.measure().pacing?.intervals).toBe(0);
    expect(api.measure().slowFrameTrace).toEqual([]);
    if (reason === 'native') await reply(1, null, 204);
  });

  it('bounds the sample window, clears on opt-out or rescan and ignores late callbacks', async () => {
    const { api, update, reply, draw, input, frames } = web;
    update({ traceLayouts: true });
    await reply(0, layout([]));
    draw(2);
    for (let i = 1; i <= 601; i++) {
      input('pointerdown', 10);
      draw(i + 2);
    }
    const samples = api.measure().frameTrace;
    expect(samples).toHaveLength(600);
    expect(samples[0]).toEqual({ phase: 'selection', waitMs: 4 });
    expect(frames.size).toBe(0);
    input('pointerdown', 10);
    update({ traceLayouts: false });
    expect(api.measure().pacing).toBeUndefined();
    update({ traceLayouts: true });
    draw(604);
    expect(api.measure().frameTrace).toEqual([]);
    input('pointerdown', 10);
    draw(605);
    expect(api.measure().frameTrace).toHaveLength(1);
    update({ generation: 10 });
    expect(api.measure().frameTrace).toEqual([]);
    await reply(1, layout([]));
    api.dispose();
    draw(606);
    expect(api.measure().frameTrace).toEqual([]);
  });
});

describe('macOS map interaction', () => {
  it('reuses a large ordered native selection on revision-only updates without scheduling a repaint', async () => {
    const { update, reply, draw, frames, api } = web;
    const ids = Array.from({ length: 30_000 }, (_, i) => i + 1);
    update({ selection: ids, traceLayouts: true });
    await reply(0, layout([]));
    draw(10);
    const copy = ids.slice();
    // Constructing another Set from the array would consume its iterator.
    const iterate = vi.spyOn(copy, Symbol.iterator);
    update({ rev: 2, selection: copy });
    expect(iterate).not.toHaveBeenCalled();
    await reply(1, null, 204);
    expect(frames.size).toBe(0);
    expect(api.measure().frameTrace.map(sample => sample.phase)).toEqual(['layout']);
  });

  it('honors a native order change for Enter even when the selected IDs are identical', async () => {
    const { update, reply, posts, input } = web;
    update({ selection: [1, 3] });
    await reply(0, layout([tile(1, 0), folder]));
    input('keydown', 0, { key: 'Enter' });
    expect(posts).toHaveLength(1);
    update({ selection: [3, 1] });
    input('keydown', 0, { key: 'Enter' });
    expect(posts.at(-1)).toMatchObject({ action: 'navigate', id: 31 });
  });

  it('anchors Shift-click at the latest arrow-key selection after the native acknowledgement', async () => {
    const { update, reply, posts, input } = web;
    update();
    await reply(0, layout([tile(1, 0), tile(2, 100), folder]));
    input('pointerdown', 50);
    input('keydown', 0, { key: 'ArrowRight' });
    expect(posts.at(-1)).toMatchObject({ action: 'select', ids: [2] });
    update({ selection: [2] });
    input('pointerdown', 250, { shiftKey: true });
    expect(posts.at(-1)).toMatchObject({ action: 'select', ids: [2, 3] });
  });

  it('corrects an optimistic click when native repeats the original selection with a 204', async () => {
    const { update, input, reply, draw, frames, posts, api } = web;
    const items = [tile(1, 0), folder].map(r => ({ ...r, y: 32, h: 15 }));
    update({ selection: [3], traceLayouts: true });
    await reply(0, layout(items));
    draw(10);
    input('pointerdown', 50);
    expect(posts.at(-1)).toMatchObject({ action: 'select', ids: [1] });
    draw(20);
    update({ selection: [3], rev: 2 });
    await reply(1, null, 204);
    expect(frames.size).toBe(1);
    draw(30);
    expect(api.measure().frameTrace.at(-1)).toEqual({ phase: 'selection', waitMs: 30 });
    input('keydown', 0, { key: 'Enter' });
    expect(posts.at(-1)).toMatchObject({ action: 'navigate', id: 31 });
  });

  it('accepts an optimistic selection in order without allocating the same Set again', async () => {
    const { update, input, reply } = web;
    update({ selection: [1] });
    await reply(0, layout([tile(1, 0), folder]));
    input('pointerdown', 250, { metaKey: true });
    const acknowledgement = [1, 3];
    const iterate = vi.spyOn(acknowledgement, Symbol.iterator);
    update({ selection: acknowledgement, rev: 2 });
    expect(iterate).not.toHaveBeenCalled();
    await reply(1, null, 204);
  });

  it.each([204, 500])('repaints a changed filter even when a simultaneous layout returns %i', async status => {
    const { update, reply, frames, draw, api } = web;
    update({ traceLayouts: true });
    await reply(0, layout([]));
    draw(10);
    update({ rev: 2, filter: 3 });
    await reply(1, null, status);
    expect(frames.size).toBe(1);
    draw(20);
    expect(api.measure().frameTrace.at(-1)).toEqual({ phase: 'filter', waitMs: 20 });
  });

  it('excludes a departing folder from Enter and Shift selection while animating a live removal', async () => {
    const { input, reply, posts, update } = web;
    update({ reduced: false });
    await reply(0, layout([tile(1, 0), tile(2, 100), folder]));
    input('pointerdown', 250);
    update({ rev: 2, selection: [3] });
    await reply(1, layout([tile(1, 0), tile(2, 100)]));
    // No frame has run yet. The old folder is still present for the exit animation.
    input('keydown', 0, { key: 'Enter' });
    input('pointerdown', 50, { shiftKey: true });
    expect(posts.slice(1)).toMatchObject([
      { action: 'select', ids: [3] },
      { action: 'select', ids: [1] },
    ]);
  });

  it.each(['resize', 'inactive', 'not ready', 'dispose'])('invalidates hover and input on %s', async state => {
    const { api, update, reply, input, tip, resize, posts } = web;
    update({ view: 17 });
    await reply(0, layout([folder], 17));
    input('pointermove', 250);
    expect(tip.textContent).toBe('folder');
    if (state === 'resize') resize(720);
    else if (state === 'inactive') update({ active: false });
    else if (state === 'not ready') update({ ready: false });
    else api.dispose();
    expect(tip.hidden).toBe(true);
    input('pointermove', 250);
    input('pointerdown', 250);
    input('contextmenu', 250);
    input('dblclick', 250);
    input('keydown', 0, { key: 'ArrowLeft' });
    expect(tip.hidden).toBe(true);
    expect(posts).toHaveLength(1);
    if (state === 'resize') await reply(1, layout([], 17));
  });

  it('uses real hit testing, sibling ranges, command toggles, keyboard navigation and context selection', async () => {
    const { input, reply, posts } = web;
    web.update();
    await reply(0, layout([tile(1, 0), tile(2, 100), folder]));
    input('pointerdown', 50);
    input('pointerdown', 250, { shiftKey: true });
    input('pointerdown', 150, { metaKey: true });
    input('contextmenu', 150);
    input('keydown', 0, { key: 'ArrowRight' });
    input('keydown', 0, { key: 'Enter' });
    input('dblclick', 50);
    input('dblclick', 250);
    input('keydown', 0, { key: 'Escape' });
    expect(posts.slice(1)).toMatchObject([
      { action: 'select', ids: [1] }, { action: 'select', ids: [1, 2, 3] },
      { action: 'select', ids: [1, 3] }, { action: 'select', ids: [2] }, { action: 'context' },
      { action: 'select', ids: [3] }, { action: 'navigate', id: 31 }, { action: 'navigate', id: 31 },
      { action: 'select', ids: [] },
    ]);
  });

  it('keeps the whole selection if a command toggle would exceed the bridge limit', async () => {
    const { update, reply, input, posts } = web;
    update({ selection: Array.from({ length: 100_000 }, (_, i) => i + 4), lang: 'zh-CN' });
    await reply(0, layout([folder, tile(4, 0)]));
    input('pointerdown', 250, { metaKey: true });
    expect(posts.at(-1)).toMatchObject({ action: 'error', message: expect.stringContaining('100,000') });
    expect(posts.some(p => p.action === 'select')).toBe(false);
    input('pointerdown', 50, { metaKey: true });
    expect(posts.at(-1)?.ids).toHaveLength(99_999);
    expect(posts.at(-1)?.ids?.at(-1)).toBe(100_003);
  });

  it('replaces a large list selection and clears the Shift anchor on Escape', async () => {
    const { input, reply, posts } = web;
    web.update({ selection: Array.from({ length: 10000 }, (_, i) => i + 100) });
    await reply(0, layout([tile(1, 0), tile(2, 100), folder]));
    input('pointerdown', 50);
    input('keydown', 0, { key: 'Escape' });
    input('pointerdown', 250, { shiftKey: true });
    expect(posts.slice(1)).toMatchObject([
      { action: 'select', ids: [1] }, { action: 'select', ids: [] }, { action: 'select', ids: [3] },
    ]);
  });

  it('aborts a deferred name lookup when the pointer leaves and ignores its late response', async () => {
    const { calls, input, reply, tip } = web;
    web.update();
    await reply(0, layout([tile(1, 0, '')]));
    input('pointermove', 50);
    await vi.advanceTimersByTimeAsync(59);
    expect(calls).toHaveLength(1);
    await vi.advanceTimersByTimeAsync(1);
    expect(calls[1].url.pathname).toBe('/tile-name');
    input('pointerleave', 50);
    expect(calls[1].signal?.aborted).toBe(true);
    await reply(1, 'late name');
    expect(tip.hidden).toBe(true);
  });
});

describe('macOS measured folder bands', () => {
  it('uses the active painter font, measures once per language and forces a new localized layout', async () => {
    const { update, ctx, query, reply, draw } = web;
    const { sizeFit, paintStyle } = await import('./lib/treemap/paint');
    update();
    const fit = query(0).fit.split(',').map(Number);
    expect(fit).toEqual([6, 6, 6, 30, 12, 12, 12, 12, 16, 45]);
    expect(ctx.font).toBe('400 12px -apple-system, system-ui, sans-serif');
    expect(paintStyle.folders).toBe('band');
    await reply(0, layout([folder]));
    draw(16);
    expect(ctx.fillText.mock.calls.some(([text]) => text === 'folder')).toBe(true);
    ctx.measureText.mockClear();
    update({ rev: 2 });
    expect(query(1).fit).toBe(query(0).fit);
    expect(ctx.measureText).not.toHaveBeenCalled();
    await reply(1, null, 204);
    update({ lang: 'zh-CN' });
    expect(query(2).force).toBe('true');
    expect(query(2).fit.split(',').map(Number)[3]).toBe(12);
    expect(ctx.measureText).toHaveBeenCalled();
    ctx.measureText.mockClear();
    sizeFit();
    expect(ctx.measureText).toHaveBeenCalled(); // Shared default font has its own metrics.
    expect(ctx.font).not.toBe('400 12px -apple-system, system-ui, sans-serif');
  });

  it.each([0, NaN, Infinity, -1, 513])('falls back to classic for invalid font widths (%s)', async width => {
    const { paintStyle } = await import('./lib/treemap/paint');
    web.ctx.measureText.mockReturnValue({ width });
    web.update();
    expect(web.query(0)).not.toHaveProperty('fit');
    expect(paintStyle.folders).toBe('classic');
  });

  it('does not opt into bands if only one unit has zero width', () => {
    web.ctx.measureText.mockImplementation(text => ({ width: text === 'MB' ? 0 : text.length * 6 }));
    web.update();
    expect(web.query(0)).not.toHaveProperty('fit');
  });

  it('recovers from a failed measurement when the language changes', async () => {
    const { paintStyle } = await import('./lib/treemap/paint');
    web.ctx.measureText.mockImplementationOnce(() => { throw new Error('no font'); });
    web.update();
    expect(web.query(0)).not.toHaveProperty('fit');
    await web.reply(0, layout([]));
    web.update({ lang: 'zh-CN' });
    expect(web.query(1).fit.split(',')).toHaveLength(10);
    expect(paintStyle.folders).toBe('band');
    expect(web.api.measure().errors).toEqual([]);
  });
});

function group(view = 0): Rect {
  return { ...tile(groupId(view), 100, ''), kind: Kind.Group, target: view, parent: NONE,
    count: 8, note: Note.Files | Note.NotToScale };
}

describe('macOS smaller-item levels', () => {
  it('posts only current top-level nodes, masks notes and clears selection once on left click', async () => {
    const { update, reply, input, posts, query } = web;
    update({ selection: [1], reduced: false });
    expect(query(0).level).toBe('0');
    const items = [tile(1, 0), group(), folder, { ...tile(4, 300), parent: 3, depth: 2 }];
    await reply(0, layout([...items, tile(5, 400)]));
    update({ rev: 2 });
    await reply(1, layout(items)); // ID 5 is still fading out.
    input('pointerdown', 150, { button: 2 });
    input('pointerdown', 150, { ctrlKey: true });
    input('contextmenu', 150);
    input('pointerdown', 150);
    input('pointerdown', 150);
    input('dblclick', 150);
    input('dblclick', 150);
    const payload = { level: 0, view: 0, ids: [1, 3], count: 8, holds: Note.Files };
    expect(posts.slice(1)).toMatchObject([
      { action: 'level-context', ...payload }, { action: 'select', ids: [] }, { action: 'open-level', ...payload },
    ]);
    await vi.advanceTimersByTimeAsync(501);
    input('dblclick', 150);
    expect(posts).toHaveLength(5); // Native may have rejected the first action.
  });

  it('accepts a lone group and reports the combined child count and kinds inside the level', async () => {
    const { update, reply, input, posts, query } = web;
    update({ view: 7 });
    await reply(0, layout([group(7)], 7));
    input('dblclick', 150);
    expect(posts.at(-1)).toMatchObject({ action: 'open-level', ids: [], count: 8, holds: Note.Files });
    update({ level: 1, inLevel: true });
    expect(query(1)).toMatchObject({ view: '7', level: '1', force: 'true' });
    input('dblclick', 150);
    input('keydown', 0, { key: 'Backspace' });
    expect(posts).toHaveLength(2);
    await reply(1, layout([tile(1, 0), group(7), folder, { ...tile(4, 300), parent: 3, depth: 2 }], 7));
    expect(posts.at(-1)).toMatchObject({ action: 'level-info', level: 1, view: 7,
      count: 10, holds: Note.Files | Note.Folders });
    for (const extra of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }, { shiftKey: true }, { repeat: true }])
      input('keydown', 0, { key: 'Backspace', ...extra });
    expect(posts).toHaveLength(3);
    expect(input('keydown', 0, { key: 'Backspace' }).defaultPrevented).toBe(true);
    expect(posts.at(-1)).toMatchObject({ action: 'level-up', level: 1 });
    update({ level: 2, inLevel: false });
    await reply(2, layout([group(7)], 7));
    expect(input('keydown', 0, { key: 'Backspace' }).defaultPrevented).toBe(false);
    expect(posts).toHaveLength(4);
  });

  it('uses a folder action for nested groups without targeting a previous selection', async () => {
    const { update, reply, input, posts } = web;
    update({ selection: [1] });
    await reply(0, layout([tile(1, 0), { ...group(3), depth: 2, parent: 3 }]));
    input('contextmenu', 150);
    input('dblclick', 150);
    expect(posts.slice(1)).toMatchObject([{ action: 'folder-context', id: 3 }, { action: 'navigate', id: 3 }]);
  });

  it('ignores stale layouts, delayed names and range anchors from an earlier level', async () => {
    const { update, reply, input, posts, calls, query, tip } = web;
    update({ level: 3, inLevel: true });
    await reply(0, layout([tile(1, 0, ''), group()]));
    input('pointerdown', 50);
    input('pointermove', 50);
    await vi.advanceTimersByTimeAsync(60);
    update({ rev: 2, selection: [1] });
    update({ level: 4, selection: [] });
    expect(calls[1].signal?.aborted).toBe(true);
    await reply(1, 'late name');
    await reply(2, layout([]));
    expect(query(3)).toMatchObject({ level: '4', force: 'true' });
    expect(tip.hidden).toBe(true);
    input('contextmenu', 150);
    expect(posts).toHaveLength(3);
    await reply(3, layout([tile(1, 0), tile(2, 100), folder]));
    expect(posts.at(-1)).toMatchObject({ action: 'level-info', level: 4, count: 3, holds: 6 });
    input('pointerdown', 250, { shiftKey: true });
    expect(posts.at(-1)).toMatchObject({ action: 'select', level: 4, ids: [3] });
  });

  it('never pops a level on missing geometry or a fallback layout for a deleted directory', async () => {
    const { update, reply, input, posts, query, api } = web;
    update({ view: 9, level: 1, inLevel: true, traceLayouts: true });
    await reply(0, layout([folder], 0));
    expect(api.measure().layoutTrace[0].outcome).toBe('stale');
    input('dblclick', 250);
    update({ rev: 2 });
    expect(query(1).force).toBe('true');
    await reply(1, null, 204);
    expect(posts).toHaveLength(1);
  });

  it('waits for a usable canvas and accepts 204 after a scan confirmed an empty level', async () => {
    const { resize, update, reply, posts, query } = web;
    resize(60, 100);
    update({ level: 2, inLevel: true });
    await reply(0, layout([]));
    resize(100, 60);
    await reply(1, layout([]));
    update({ scanning: true });
    await reply(2, null, 204);
    resize(100, 100);
    await reply(3, layout([]));
    expect(posts).toHaveLength(1);
    update({ scanning: false });
    expect(query(4).force).toBe('false');
    await reply(4, null, 204);
    expect(posts.slice(1)).toMatchObject([{ action: 'level-info', level: 2, count: 0, holds: 0 }]);
  });

  it('defers empty level reports until the newest requested layout is applied', async () => {
    const { update, reply, posts } = web;
    update({ level: 8, inLevel: true });
    update({ rev: 2 });
    await reply(0, layout([]));
    expect(posts).toHaveLength(1);
    await reply(1, layout([folder]));
    expect(posts.at(-1)).toMatchObject({ action: 'level-info', level: 8, count: 1, holds: Note.Folders });
    update({ rev: 3 });
    await reply(2, layout([]));
    expect(posts.at(-1)).toMatchObject({ action: 'level-info', level: 8, count: 0, holds: 0 });
  });

  it('refreshes group names and scale warnings on live updates and delayed names', async () => {
    const { update, reply, input, tip } = web;
    update();
    await reply(0, layout([group()]));
    input('pointermove', 150);
    expect(tip.textContent).toBe('8 small files · not to scale');
    update({ rev: 2 });
    const folders = { ...group(), count: 3, note: Note.Folders };
    await reply(1, layout([folders]));
    expect(tip.textContent).toBe('3 small folders');
    update({ lang: 'zh-CN' });
    await reply(2, layout([{ ...folders, note: Note.Folders | Note.NotToScale },
      { ...tile(2, 0, ''), note: Note.NotToScale }]));
    expect(tip.textContent).toBe('3 个小文件夹 · 未按比例');
    input('pointermove', 50);
    await vi.advanceTimersByTimeAsync(60);
    await reply(3, '文件');
    expect(tip.textContent).toBe('文件 · 未按比例');
  });
});

// Observe the actual scene passed to the shared painter, including the engine's
// per-item dimming. The tests do not depend on a rasterizer or WebKit timing.
async function watchScene() {
  const { FluentPainter } = await import('./lib/treemap/paint');
  const scene = vi.spyOn(FluentPainter.prototype, 'scene');
  return (time: number) => {
    web.draw(time);
    const [, items, { coloring }] = scene.mock.calls.at(-1)!;
    return { by: coloring.by, keys: items.map(it => coloring.key(it.r)), dim: items.map(it => it.dm) };
  };
}

describe('macOS search and age coloring', () => {
  it('changes color and filter keys without a layout, including unknown ages and theme changes', async () => {
    const { update, reply, calls } = web;
    const draw = await watchScene();
    const { ageByte } = await import('./lib/age');
    const items = [0, 3, 18, 120, 810, 2000].map((days, i) => ({
      ...tile(i + 1, i * 100), cat: 2, age: days ? ageByte(days) : 0,
    }));
    update({ filter: 2 });
    await reply(0, layout(items));
    expect(draw(16)).toMatchObject({ by: 'type', dim: [0, 0, 0, 0, 0, 0] });
    update({ colorByAge: true });
    expect(draw(32)).toEqual({ by: 'age', keys: [-1, 0, 1, 2, 3, 4], dim: [1, 1, 1, 0, 1, 1] });
    update({ filter: -1, scheme: 'dark' });
    expect(draw(48)).toMatchObject({ by: 'age', dim: [0, 1, 1, 1, 1, 1] });
    update({ colorByAge: false, filter: undefined });
    expect(draw(64)).toMatchObject({ by: 'type', dim: [0, 0, 0, 0, 0, 0] });
    expect(calls).toHaveLength(1);
  });

  it('combines full, partial and missing hits with the active age filter and clears hits immediately', async () => {
    const { update, reply, query, calls, input, posts } = web;
    const draw = await watchScene();
    const items = [{ ...tile(1, 0), hit: 255, age: 1 }, { ...tile(2, 100), hit: 0, age: 1 },
      { ...folder, hit: 64, age: 255 }];
    update({ searchID: 4294967295, colorByAge: true });
    expect(query(0)).toMatchObject({ search: '4294967295', force: 'true' });
    await reply(0, layout(items, 0, 4294967295));
    const { dim } = draw(16);
    expect(dim.slice(0, 2)).toEqual([0, 1]);
    expect(dim[2]).toBeCloseTo(0.2 + 0.6 * (1 - Math.sqrt(64 / 255)));
    update({ filter: 0 });
    expect(draw(32).dim).toEqual([0, 1, 1]);
    expect(calls).toHaveLength(1);
    input('pointerdown', 50);
    update({ searchID: 0, selection: [1] });
    expect(query(1)).toMatchObject({ search: '0', force: 'true' });
    expect(draw(48).dim).toEqual([0, 0, 1]);
    input('pointerdown', 250, { shiftKey: true });
    expect(posts.at(-1)).toMatchObject({ action: 'select', ids: [1, 2, 3] });
    await reply(1, layout(items));
    expect(draw(64).dim).toEqual([0, 0, 1]);
  });

  it('coalesces a clear and subsequent search without applying a late response', async () => {
    const { update, reply, calls, query, api } = web;
    const draw = await watchScene();
    update({ searchID: 1, traceLayouts: true });
    update({ searchID: 0 });
    update({ searchID: 2 });
    await reply(0, layout([tile(1, 0)], 0, 1));
    expect(api.measure().stats.rects).toBe(0);
    expect(calls).toHaveLength(2);
    expect(query(1)).toMatchObject({ search: '2', force: 'true' });
    await reply(1, layout([tile(2, 100)], 0, 2));
    expect(draw(16).dim).toEqual([1]);
    update({ rev: 2 });
    expect(query(2).force).toBe('false');
    await reply(2, null, 204);
    expect(api.measure().layoutTrace.map(x => x.outcome)).toEqual(['stale', 'applied', 'unchanged']);
    expect(api.measure().errors).toEqual([]);
  });

  it.each([200, 204, 412])('rejects mismatched or missing hits and forces one retry (%s)', async status => {
    const { update, reply, calls, query, api, posts } = web;
    update({ searchID: 42, traceLayouts: true, inLevel: true, level: 3 });
    await reply(0, status === 200 ? layout([], 0, 41) : null, status);
    expect(posts).toHaveLength(1); // A stale empty response cannot pop a level.
    expect(api.measure().layoutTrace[0].outcome).toBe('stale');
    await vi.advanceTimersByTimeAsync(250);
    expect(query(1)).toMatchObject({ search: '42', force: 'true' });
    await reply(1, layout([], 0, 41));
    await vi.advanceTimersByTimeAsync(1000);
    expect(calls).toHaveLength(2);
    expect(api.measure().errors).toEqual([]);
    update({ searchID: 43 });
    await reply(2, layout([folder], 0, 43));
    expect(api.measure().requests).toBe(1);
    expect(posts.at(-1)).toMatchObject({ action: 'level-info', count: 1 });
  });
});
