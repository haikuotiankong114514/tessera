/** Native-shell adapter. Rendering, animation, hit testing, batching, caches and
 * the binary codec are the upstream implementation, not a parallel renderer. */
import { TreemapEngine, type EngineHost, type MotionKind } from './lib/treemap/engine';
import { FluentPainter, paintStyle, sizeFit } from './lib/treemap/paint';
import { fluentMotion, fluentLayout } from './lib/treemap/motion';
import { makeTheme } from './lib/theme';
import { makeColoring } from './lib/coloring';
import { AGE_EDGES } from './lib/age';
import { FramePacing } from './lib/treemap/pacing';
import { SlowFrames, type FramePhase as Phase } from './lib/treemap/slow-frames';
import { decodeLayout, isNodeId, Kind, NONE, Note, type Rect } from './lib/backend/codec';
import { groupName, setLang, t } from './lib/i18n.svelte';

type State = { generation: number; view: number; logical: boolean; scanning: boolean; ready: boolean; rev: number;
  level?: number; inLevel?: boolean; colorByAge?: boolean; searchID?: number;
  scheme: 'light' | 'dark'; accent: string; selection: number[]; reduced: boolean; lang: string; active: boolean; showStats: boolean; traceLayouts?: boolean; filter?: number };
type HostWindow = Window & { webkit?: { messageHandlers: { tessera: { postMessage(value: unknown): void } } }; tessera?: unknown };
const win = window as HostWindow;
const canvas = document.querySelector<HTMLCanvasElement>('#map')!;
const gpu = document.querySelector<HTMLCanvasElement>('#gpu')!;
const message = document.querySelector<HTMLDivElement>('#message')!;
const tip = document.querySelector<HTMLDivElement>('#tip')!;
let state: State | null = null;
const initialTheme = makeTheme('light', null);
const host: EngineHost & { sel: Set<number> } = {
  sel: new Set<number>(), hoverId: null, filter: null, coloring: makeColoring('type', initialTheme, AGE_EDGES),
  hits: false, scanning: false, reduced: false, theme: initialTheme,
};
const font = '-apple-system, system-ui, sans-serif';
const engine = new TreemapEngine(canvas, host, new FluentPainter(font, 0), fluentMotion, fluentLayout.outer, gpu);
let fit: string | undefined;

// A fit opts both Rust and the painter into the band layout. Never render
// bands using classic insets if WebKit cannot measure the active font.
function measureFit() {
  try {
    const { digit, dot, space, units, inset, height } = sizeFit(font);
    const values = [digit, dot, space, ...units, inset, height];
    if (digit > 0 && height > 0 && units.length === 5 && units.every(x => x > 0)
        && values.every(x => Number.isFinite(x) && x >= 0 && x <= 512)) {
      return values.join(',');
    }
  } catch {
    // The additional measurement canvas may be unavailable.
  }
  return undefined;
}
let inFlight = false;
let pending: MotionKind | null = null;
let disposed = false;
let layoutSerial = 0;
let appliedSerial = -1;
// A search changes the hit bytes, not geometry. Keep the current map usable
// while fetching fresh hits, even if the search is cleared before it returns.
let searchEpoch = 0;
let pendingHits = false;
let lastSelected: number | null = null;
const metrics = { requests: 0, layoutBytes: 0, decodedMs: [] as number[], roundTripMs: [] as number[], errors: [] as string[] };
type LayoutTrace = {
  id: number; generation: number; view: number; width: number; height: number; force: boolean;
  status: number; outcome: 'applied' | 'unchanged' | 'stale' | 'error';
  startMs: number; roundTripMs: number; decodedMs: number; applyMs: number; nextFrameMs?: number;
};
const layoutTrace: LayoutTrace[] = [];
let traceId = 0;
let traceSession = 0;
function tracing(s: State) { return s.showStats || !!s.traceLayouts; }

// Observe frames the engine already draws. A new burst has no interval back
// to the previous one, even if the user was idle for only a few milliseconds.
type FrameMark = { phase: Phase; at: number };
type FrameSample = { phase: Phase; waitMs?: number; intervalMs?: number };
const frameTrace: FrameSample[] = [];
let frameHead = 0;
let pacing: FramePacing | undefined;
let frameSession = 0;
let trigger: FrameMark | null = null;
let continuing: { phase?: Phase; at: number; startedMs: number; drawMs: number } | null = null;
let slowFrames: SlowFrames | undefined;

function markFrame(phase: Phase) {
  // Several events can request the same frame. Keep its first trigger.
  if (engine.onFrame && !trigger) trigger = { phase, at: performance.now() };
}
function recordFrame(now: number, continues: boolean, startedMs: number) {
  pacing?.frame(now, continues, engine.lastDrawMs);
  const phase = trigger?.phase ?? continuing?.phase;
  // WebKit can assign a frame timestamp earlier than a same-frame event.
  const wait = trigger && now >= trigger.at ? now - trigger.at : undefined;
  slowFrames?.frame(continuing, now, startedMs, trigger?.phase, wait);
  const interval = continuing && now > continuing.at ? now - continuing.at : undefined;
  if (phase && (wait !== undefined || interval !== undefined)) {
    const sample: FrameSample = { phase };
    if (wait !== undefined) sample.waitMs = wait;
    if (interval !== undefined) sample.intervalMs = interval;
    if (frameTrace.length < 600) frameTrace.push(sample);
    else {
      frameTrace[frameHead] = sample;
      frameHead = (frameHead + 1) % frameTrace.length;
    }
  }
  continuing = continues ? { phase, at: now, startedMs, drawMs: engine.lastDrawMs } : null;
  trigger = null;
}
function observeFrames() {
  const enabled = !disposed && state?.active && state.ready && tracing(state) && !document.hidden;
  if (enabled) {
    pacing ??= new FramePacing();
    if (!slowFrames || !engine.onFrame) (slowFrames ??= new SlowFrames()).resume();
  }
  if (!!engine.onFrame === !!enabled) return;
  frameSession++;
  pacing?.endBurst();
  if (!enabled) slowFrames?.pause();
  trigger = continuing = null;
  engine.onFrame = enabled ? recordFrame : null;
}
document.addEventListener('visibilitychange', observeFrames);

function post(action: string, extra: object = {}) {
  if (!disposed) win.webkit?.messageHandlers.tessera.postMessage({
    action, generation: state?.generation ?? 0,
    ...(state && { view: state.view, logical: state.logical, level: state.level ?? 0 }),
    ...(state?.searchID ? { searchID: state.searchID } : {}), ...extra,
  });
}
function interactive() {
  return !disposed && state?.ready && state.active && appliedSerial === layoutSerial;
}
const holdsMask = Note.Files | Note.Folders;
let levelActionUntil = 0;

// Native also validates the level token. Avoid posting twice from one gesture
// while allowing retry if native rejects the request without changing tokens.
function levelAction(action: 'open-level' | 'level-up', extra?: object) {
  const now = performance.now();
  if (now < levelActionUntil) return;
  levelActionUntil = now + 500;
  post(action, extra);
}

function openGroup(group: Rect, context: boolean) {
  if (!state || !isNodeId(group.target) || !group.count) return;
  if (group.target !== state.view) {
    // Nested groups first enter the folder they belong to. A synthetic
    // tile must never open a deletion menu for the previous selection.
    post(context ? 'folder-context' : 'navigate', { id: group.target });
    return;
  }
  if (group.depth !== 1 || group.parent !== NONE) return;
  // Use this layout only. Removed tiles can outlive their layout while fading.
  const ids = engine.drawList
    .filter(it => !it.rm && it.r.depth === 1 && isNodeId(it.r.id))
    .map(it => it.r.id);
  const payload = { ids, count: group.count, holds: (group.note ?? 0) & holdsMask };
  if (context) post('level-context', payload);
  else levelAction('open-level', payload);
}

function reportLevel(rects: Rect[]) {
  let count = 0, holds = 0;
  for (const r of rects) {
    if (r.depth !== 1) continue;
    if (r.kind === Kind.Group) {
      count += r.count;
      holds |= (r.note ?? 0) & holdsMask;
    } else {
      count++;
      if (r.kind === Kind.File) holds |= Note.Files;
      else if (r.kind === Kind.Dir || r.kind === Kind.DirLeaf) holds |= Note.Folders;
    }
  }
  // Small or transiently empty canvases must not pop a breadcrumb.
  if (count || (!rects.length && engine.W > 60 && engine.H > 60 && !state?.scanning && !pending)) {
    post('level-info', { count, holds });
  }
}
let retriedSerial = -1;
let retryTimer: number | undefined;
function request(kind: MotionKind = 'update') {
  window.clearTimeout(retryTimer);
  pending = kind;
  if (!inFlight) void pump();
}
// A finished scan can return 204 when its last layout is still empty.
function updateMessage() {
  if (!state || engine.stats.rects > 0) {
    message.textContent = '';
    return;
  }
  const zh = state.lang === 'zh-CN';
  if (state.scanning) message.textContent = zh ? '正在发现文件…' : 'Discovering files…';
  else message.textContent = appliedSerial !== layoutSerial ? '' : zh ? '这里没有可显示的文件' : 'No files to display';
}

async function pump() {
  if (inFlight || !state || !pending || disposed || !state.active || !state.ready || !engine.W || !engine.H) return;
  const kind = pending;
  pending = null;
  inFlight = true;
  const capture = state;
  const session = traceSession;
  const frameEpoch = frameSession;
  const serial = layoutSerial;
  const search = capture.searchID ?? 0;
  const epoch = searchEpoch;
  const force = appliedSerial !== serial || pendingHits;
  const started = performance.now();
  const trace: LayoutTrace | null = tracing(capture) ? {
    id: ++traceId, generation: capture.generation, view: capture.view,
    width: engine.W, height: engine.H, force, status: 0, outcome: 'error',
    startMs: started, roundTripMs: 0, decodedMs: 0, applyMs: 0,
  } : null;
  // Serial covers generation, directory, level, size mode, language, viewport and disposal.
  const stale = () => serial !== layoutSerial || epoch !== searchEpoch;
  // Retry once on a quiet viewport. Any newer request cancels this timer.
  function retry() {
    if (pending || retriedSerial === serial || !state?.active || !state.ready) return;
    retriedSerial = serial;
    retryTimer = window.setTimeout(() => {
      if (!stale() && state?.active && state.ready) request('instant');
    }, 250);
  }
  function staleSearch() {
    if (trace) trace.outcome = 'stale';
    pendingHits = true;
    retry();
  }
  try {
    const query = new URLSearchParams({
      generation: String(capture.generation), view: String(capture.view),
      level: String(capture.level ?? 0), search: String(search),
      width: String(engine.W), height: String(engine.H),
      logical: String(capture.logical), force: String(force),
    });
    if (fit) query.set('fit', fit);
    if (trace) query.set('trace', String(trace.id));
    const response = await fetch(`tessera://app/layout?${query}`);
    if (trace) trace.status = response.status;
    if (stale()) return;
    if (response.status === 412 || (response.status === 204 && pendingHits)) return staleSearch();
    if (response.status === 204) {
      if (trace) trace.outcome = 'unchanged';
      // A scan can finish with 204 after applying an empty 200 while
      // scanning. Only trust geometry accepted for this same level and size.
      if (!force && capture.inLevel && interactive() && !engine.stats.rects) reportLevel([]);
      return;
    }
    if (!response.ok) throw new Error(`layout ${response.status}`);
    const bytes = await response.arrayBuffer();
    if (stale()) return;
    const received = performance.now();
    const layout = decodeLayout(bytes);
    if (layout.view !== capture.view) {
      // The current folder disappeared. Wait for native navigation before
      // showing its ancestor, reporting counts or accepting further input.
      if (trace) trace.outcome = 'stale';
      appliedSerial = -1;
      clearHover();
      return;
    }
    // Rust can finish a newer search before the main thread publishes it.
    if (layout.search !== search) return staleSearch();
    const decoded = performance.now();
    const observe = trace && session === traceSession && frameEpoch === frameSession && engine.onFrame;
    if (observe) markFrame('layout');
    engine.apply(layout, kind);
    host.hits = search !== 0;
    pendingHits = false;
    if (trace) {
      trace.roundTripMs = received - started;
      trace.decodedMs = decoded - received;
      const applied = performance.now();
      trace.applyMs = applied - decoded;
      if (observe) slowFrames?.layout(applied - received);
      // A callback opportunity, not a compositor presentation timestamp.
      if (observe) requestAnimationFrame(() => {
        if (!stale() && session === traceSession && frameEpoch === frameSession)
          trace.nextFrameMs = performance.now() - applied;
      });
      trace.outcome = 'applied';
    }
    // Keep historical metrics scoped to accepted 200 responses.
    metrics.requests++;
    metrics.layoutBytes += bytes.byteLength;
    metrics.decodedMs.push(decoded - received);
    metrics.roundTripMs.push(received - started);
    if (metrics.decodedMs.length > 1000) { metrics.decodedMs.shift(); metrics.roundTripMs.shift(); }
    appliedSerial = serial;
    if (capture.inLevel && interactive()) reportLevel(layout.rects);
    syncHover();
    updateMessage();
  } catch (error) {
    if (stale()) return;
    const text = String(error);
    if (metrics.errors.length >= 100) metrics.errors.shift();
    metrics.errors.push(text);
    post('error', { message: text });
    if (force) retry();
  } finally {
    if (trace && !disposed && session === traceSession) {
      if (stale()) trace.outcome = 'stale';
      if (trace.outcome !== 'applied') trace.roundTripMs = performance.now() - started;
      if (layoutTrace.length >= 120) layoutTrace.shift();
      layoutTrace.push(trace);
    }
    inFlight = false;
    if (pending) void pump();
  }
}
function resize() {
  if (disposed) return;
  if (engine.resize(innerWidth, innerHeight, devicePixelRatio)) {
    markFrame('resize');
    layoutSerial++;
    clearHover();
    request('instant');
  }
}
const observer = new ResizeObserver(resize);
observer.observe(document.documentElement);
function watchScale() {
  matchMedia(`(resolution: ${devicePixelRatio}dppx)`).addEventListener('change', () => { if (!disposed) { resize(); watchScale(); } }, { once: true });
}
// Enter and the arrow keys use insertion order. Compare the native arrays
// directly on status updates. After a local edit, compare the optimistic Set
// instead, so a rejected click is corrected even if native IDs never changed.
let optimisticSelection = false;
function sameSelection(previous: number[], next: number[]) {
  if (optimisticSelection) {
    if (host.sel.size !== next.length) return false;
    let i = 0;
    for (const id of host.sel) if (id !== next[i++]) return false;
    return true;
  }
  if (previous === next) return true;
  if (previous.length !== next.length) return false;
  for (let i = 0; i < next.length; i++) if (previous[i] !== next[i]) return false;
  return true;
}
function select(ids: Set<number>, anchor?: number) {
  // The native bridge limits map-originated changes. Never send a prefix of
  // an existing large selection as if it were the whole selection.
  if (ids.size > 100_000) {
    post('error', { message: state?.lang === 'zh-CN'
      ? '树图最多可回传 100,000 项，原选区已保留。请在文件列表中调整。'
      : 'The map can send up to 100,000 items. Selection unchanged. Adjust it in the file list.' });
    return;
  }
  host.sel = ids;
  optimisticSelection = true;
  if (!ids.size) lastSelected = null;
  else if (anchor !== undefined) lastSelected = anchor;
  markFrame('selection');
  engine.kick();
  post('select', { ids: [...ids] });
}
let hoverRequest: AbortController | null = null;
let hoverRect: Rect | undefined;
let hoverTimer: number | undefined;

function positionTip() {
  if (tip.hidden) return;
  const { x, y } = engine.mouse;
  // Percentages inside translate refer to the tooltip's own box. Let
  // WebKit clamp it after layout, even when a newly loaded name wraps.
  tip.style.transform = `translate(clamp(0px, ${x + 12}px, 100vw - 100% - 8px), ` +
    `clamp(0px, ${y + 16}px, 100vh - 100% - 8px))`;
}

function showTip(name: string) {
  if (tip.textContent !== name) tip.textContent = name;
  if (tip.hidden !== !name) tip.hidden = !name;
  if (name) positionTip();
}

function cancelHoverLookup() {
  if (!hoverRequest) return;
  window.clearTimeout(hoverTimer);
  hoverRequest.abort();
  hoverRequest = null;
}

function clearHover() {
  cancelHoverLookup();
  hoverRect = undefined;
  host.hoverId = null;
  showTip('');
}

function syncHover() {
  const hit = engine.mouse.in && interactive()
    ? engine.hit(engine.mouse.x, engine.mouse.y) : null;
  const id = hit?.id ?? null;
  if (id === host.hoverId && hit?.r.count === hoverRect?.count && hit?.r.note === hoverRect?.note
      && hit?.r.name === hoverRect?.name && hit?.r.kind === hoverRect?.kind) {
    positionTip();
    return;
  }
  // Replace a known label in place. Only hide the tooltip when leaving
  // a tile or when the next tile still needs its name from the bridge.
  cancelHoverLookup();
  host.hoverId = id;
  hoverRect = hit?.r;
  markFrame('hover');
  engine.kick();
  if (!hit || !state) return showTip('');
  const rect = hit.r;
  const label = (name: string) => showTip(name && ((rect.note ?? 0) & Note.NotToScale)
    ? `${name} · ${t('kind.notToScale')}` : name);
  if (rect.kind === Kind.Group) label(groupName(rect.count, rect.note));
  else if (rect.kind === Kind.Free) showTip(t('free'));
  else if (rect.kind === Kind.Unscanned) showTip(t('unscanned'));
  else if (rect.name) label(rect.name);
  else {
    showTip('');
    if (!isNodeId(rect.id)) return;
    const generation = state.generation;
    const request = new AbortController();
    hoverRequest = request;
    hoverTimer = window.setTimeout(async () => {
      try {
        const query = new URLSearchParams({ generation: String(generation), id: String(rect.id) });
        const response = await fetch(`tessera://app/tile-name?${query}`, { signal: request.signal });
        if (!response.ok) return;
        const name = await response.text();
        if (!request.signal.aborted && state?.generation === generation && host.hoverId === rect.id) {
          label(name);
        }
      } catch {
        // Hover is best effort and aborted when the pointer moves to another tile.
      }
    }, 60);
  }
}

// macos.html pins the canvas to the viewport origin at 1:1 CSS scale.
// Client coordinates need no target-relative layout query after tip changes.
canvas.addEventListener('pointermove', event => {
  if (disposed) return;
  engine.mouse.x = event.clientX;
  engine.mouse.y = event.clientY;
  engine.mouse.in = true;
  syncHover();
});
canvas.addEventListener('pointerleave', () => {
  if (disposed) return;
  engine.mouse.in = false;
  if (host.hoverId !== null) markFrame('hover');
  clearHover();
  engine.kick();
});
canvas.addEventListener('pointerdown', event => {
  if (event.button !== 0 || !interactive()) return;
  canvas.focus();
  const hit = engine.hit(event.clientX, event.clientY);
  if (hit?.r.kind === Kind.Group) {
    if (!event.ctrlKey && host.sel.size) select(new Set()); // Control-click is a secondary click.
    return;
  }
  if (!hit || !isNodeId(hit.id)) {
    select(new Set());
    return;
  }
  // Replacing a selection shouldn't first copy every ID in a large native list.
  const ids = event.metaKey ? new Set(host.sel) : new Set<number>();
  if (event.shiftKey && lastSelected !== null) {
    const siblings = engine.drawList.filter(it => !it.rm && it.r.parent === hit.r.parent && isNodeId(it.id));
    const a = siblings.findIndex(it => it.id === lastSelected);
    const b = siblings.findIndex(it => it.id === hit.id);
    if (a >= 0 && b >= 0) {
      for (let i = Math.min(a, b); i <= Math.max(a, b); i++) ids.add(siblings[i].id);
    } else ids.add(hit.id);
  } else if (ids.has(hit.id)) ids.delete(hit.id);
  else ids.add(hit.id);
  select(ids, hit.id);
});
canvas.addEventListener('dblclick', event => {
  if (!interactive()) return;
  const hit = engine.hit(event.clientX, event.clientY);
  if (hit?.r.kind === Kind.Group) openGroup(hit.r, false);
  else if (hit && (hit.r.kind === Kind.Dir || hit.r.kind === Kind.DirLeaf)) post('navigate', { id: hit.r.target });
});
canvas.addEventListener('contextmenu', event => {
  event.preventDefault();
  if (!interactive()) return;
  const hit = engine.hit(event.clientX, event.clientY);
  if (hit?.r.kind === Kind.Group) return openGroup(hit.r, true);
  if (!hit || !isNodeId(hit.id)) return;
  if (!host.sel.has(hit.id)) select(new Set([hit.id]));
  post('context');
});
canvas.addEventListener('keydown', event => {
  if (event.metaKey || event.ctrlKey || event.altKey || !interactive()) return;
  if (event.key === 'Backspace' && state?.inLevel && !event.shiftKey) {
    event.preventDefault();
    if (!event.repeat) levelAction('level-up');
  } else if (event.key === 'Enter') {
    const [first] = host.sel;
    const it = first === undefined ? undefined : engine.items.get(first);
    if (it && !it.rm && it.r.kind !== Kind.File) {
      post('navigate', { id: it.r.target });
      event.preventDefault();
    }
  } else if (event.key.startsWith('Arrow')) {
    let last: number | undefined;
    for (const id of host.sel) last = id;
    const next = engine.neighbor(last, event.key as 'ArrowLeft', r => isNodeId(r.id));
    if (next) select(new Set([next.id]), next.id);
    event.preventDefault();
  } else if (event.key === 'Escape') select(new Set());
});
function appearance() {
  if (!state) return;
  host.theme = makeTheme(state.scheme, { light: state.accent, dark: state.accent });
  host.coloring = makeColoring(state.colorByAge ? 'age' : 'type', host.theme, AGE_EDGES);
  host.reduced = state.reduced;
  document.documentElement.style.colorScheme = state.scheme;
  engine.painter.reset();
  engine.invalidate();
}
win.tessera={
  update(next: State) {
    if (disposed) return;
    const old = state;
    state = next;
    if (old?.generation !== next.generation || (old && tracing(old) && !tracing(next))) {
      traceSession++;
      layoutTrace.length = 0;
      frameTrace.length = 0;
      frameHead = 0;
      pacing = undefined;
      slowFrames?.pause();
      slowFrames = undefined;
      trigger = continuing = null;
    }
    observeFrames();
    const languageChanged = old?.lang !== next.lang;
    const levelChanged = (old?.level ?? 0) !== (next.level ?? 0) || !!old?.inLevel !== !!next.inLevel;
    const changed = !old || old.generation !== next.generation || levelChanged || languageChanged ||
      old.view !== next.view || old.logical !== next.logical;
    const selectionChanged = !old || !sameSelection(old.selection, next.selection);
    const colorChanged = !!old?.colorByAge !== !!next.colorByAge;
    const searchChanged = (old?.searchID ?? 0) !== (next.searchID ?? 0);
    const filterChanged = old?.filter !== next.filter || colorChanged || (searchChanged && host.hits);
    if (searchChanged) {
      searchEpoch++;
      retriedSerial = -1;
      pendingHits = true;
      host.hits = false;
    }
    const overlayChanged = !changed && (selectionChanged || filterChanged);
    if (overlayChanged) markFrame(filterChanged ? 'filter' : 'selection');
    if (selectionChanged) {
      host.sel = new Set(next.selection);
      if (lastSelected !== null && !host.sel.has(lastSelected)) lastSelected = null;
    }
    optimisticSelection = false;
    if (!next.active || !next.ready) clearHover();
    host.scanning = next.scanning && next.active;
    host.filter = next.filter ?? null;
    if (next.showStats && !old?.showStats) post('render-status', { stats: { ...engine.stats } });
    if (languageChanged) {
      setLang(next.lang);
      fit = measureFit();
      paintStyle.folders = fit ? 'band' : 'classic';
    }
    if (changed) {
      layoutSerial++;
      levelActionUntil = 0;
      clearHover();
      lastSelected = null;
    }
    if (!old || old.generation !== next.generation || levelChanged) {
      engine.apply({ view: next.view, rev: next.rev, bytesPerPx: 0, search: 0, rects: [] }, 'instant');
    }
    if (changed || old?.scanning !== next.scanning) updateMessage();
    if (!old || languageChanged || colorChanged || old.scheme !== next.scheme
        || old.accent !== next.accent || old.reduced !== next.reduced) appearance();
    const needsLayout = changed || searchChanged || old.rev !== next.rev || old.scanning !== next.scanning ||
      (!old.ready && next.ready) || (!old.active && next.active);
    if (needsLayout) request(changed ? 'instant' : 'live');
    // An unchanged or failed layout never calls engine.apply(). Paint the
    // new selection/filter independently, without redrawing on rev alone.
    if (!needsLayout || overlayChanged) engine.kick();
  },
  // The native soak test polls only bounded counters between full exports.
  measurePacing() { return pacing?.snapshot() ?? {}; },
  measure() {
    return {
      ...metrics, layoutTrace: layoutTrace.slice(),
      frameTrace: frameTrace.slice(frameHead).concat(frameTrace.slice(0, frameHead)),
      ...(pacing && { pacing: pacing.snapshot() }),
      ...slowFrames?.snapshot(),
      stats: { ...engine.stats }, webgl: engine.stats.gpu, width: innerWidth, height: innerHeight,
      dpr: devicePixelRatio, userAgent: navigator.userAgent,
    };
  },
  dispose() {
    disposed = true;
    document.removeEventListener('visibilitychange', observeFrames);
    observeFrames();
    layoutSerial++;
    window.clearTimeout(retryTimer);
    clearHover();
    observer.disconnect();
    engine.destroy();
  },
};
engine.onStats = stats => {
  if (state?.showStats) post('render-status', {
    stats: { ...stats, lastWindowFps: pacing?.lastWindowFps ?? 0 },
  });
};
watchScale();
resize();
post('ready');
