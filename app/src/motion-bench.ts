// Standalone stress page. No scan, native bridge, pictures of the user's
// disk, or network reporting. The shipping entries never import this file.
import { Kind, type Layout, type Rect } from './lib/backend/codec';
import { makeColoring } from './lib/coloring';
import { AGE_EDGES } from './lib/age';
import { makeTheme } from './lib/theme';
import { TreemapEngine, type EngineHost } from './lib/treemap/engine';
import { FluentPainter } from './lib/treemap/paint';
import { fluentMotion, fluentLayout } from './lib/treemap/motion';
import { FramePacing } from './lib/treemap/pacing';

const query = new URLSearchParams(location.search);
const duration = Math.max(5, Math.min(3600, Number(query.get('seconds')) || 180)) * 1000;
const count = Math.round(Math.max(4, Math.min(5000, Number(query.get('tiles')) || 400)));
const output = document.querySelector('output')!;
const progress = document.querySelector('progress')!;
const theme = makeTheme('light', null);
const host: EngineHost = {
  theme, coloring: makeColoring('age', theme, AGE_EDGES), hoverId: null, hits: false,
  sel: new Set(), scanning: false, reduced: false, filter: null,
};
const engine = new TreemapEngine(document.querySelector('#map')!, host,
  new FluentPainter('-apple-system, system-ui, sans-serif', 0), fluentMotion, fluentLayout.outer,
  query.has('canvas') ? null : document.querySelector<HTMLCanvasElement>('#gpu'));
const pacing = new FramePacing();
const phases = ['reflow', 'filter', 'hover'] as const;
const samples = phases.map(() => new FramePacing());
const viewport = document.querySelector('main')!;
const uhd = query.has('uhd');
const width = uhd ? 1920 : viewport.clientWidth;
const height = uhd ? 1080 : viewport.clientHeight;
const dpr = uhd ? 2 : devicePixelRatio;
engine.resize(width, height, dpr);
// Fix both backing stores at 3840 x 2160 while fitting the preview to
// the window. Resizing the preview must not change the rendering workload.
if (uhd) {
  const fit = () => {
    const scale = Math.min(1, viewport.clientWidth / width, viewport.clientHeight / height);
    for (const canvas of viewport.querySelectorAll('canvas')) {
      canvas.style.transformOrigin = 'top left';
      canvas.style.transform = 'scale(' + scale + ')';
    }
  };
  new ResizeObserver(fit).observe(viewport);
  fit();
}
const cols = Math.max(1, Math.round(Math.sqrt(count * width / Math.max(1, height))));
const rows = Math.ceil(count / cols);

function layout(side: number): Layout {
  const rects: Rect[] = [];
  const edge = (x: number) => x * (width - 12) / cols + 6 +
    (x % 2 && x < cols ? side * 0.18 * (width - 12) / cols : 0);
  for (let i = 0; i < count; i++) {
    const x = i % cols, y = Math.floor(i / cols);
    const h = (height - 12) / rows;
    rects.push({ id: i + 1, target: i + 1, parent: 0, count: 1, depth: 1, kind: Kind.File,
      name: 'Clip ' + i + '.mov', size: 1024 * (i + 1), flags: 0, cat: i % 12, age: 1 + i % 255,
      hit: 0, header: 0, x: edge(x), y: 6 + y * h, w: edge(x + 1) - edge(x) - 2, h: h - 2 });
  }
  return { view: 0, rev: side + 1, search: 0, rects, bytesPerPx: 1 };
}

const layouts = [layout(-1), layout(1)];
let active = 0, last: number | undefined, updated = -1000, step = -1, phase = -1;
let finished = false;
function summary(p: FramePacing) {
  const s = p.snapshot();
  const trend = s.first60Fps !== undefined && s.last60Fps !== undefined
    ? 'first / last 60 windows ' + s.first60Fps.toFixed(2) + ' / ' + s.last60Fps.toFixed(2) + ' fps' +
      (s.windows < 120 ? ' (overlap)' : '')
    : 'first / last 60 windows pending';
  return [s.intervals + ' gaps', (s.activeMs / 1000).toFixed(1) + ' s',
    (s.intervals * 1000 / (s.activeMs || 1)).toFixed(1) + ' fps',
    'P95 ' + s.p95ms, 'P99 ' + s.p99ms, 'draw P95 ' + s.drawP95ms,
    '>25 ms ' + s.over25ms, 'longest run ' + s.longestOver25ms,
    'max ' + s.maxIntervalMs.toFixed(1), 'worst 1s ' + s.worstFps.toFixed(1) + ' fps',
    'after heavy draw ' + s.slowAfterHeavyDraw, 'before max ' + s.beforeMaxDrawMs.toFixed(1),
    ...(p === pacing ? [trend, 'below 55 fps ' + s.windowsBelow55 + ' / ' + s.windows +
      ' windows (longest ' + s.longestBelow55 + ')'] : [])].join(' · ');
}
function report() {
  const title = (finished ? 'Complete' : document.hidden ? 'Paused' : phases[phase] ?? 'Ready') +
    ' · ' + count + ' tiles · ' + width + ' × ' + height + ' @' + dpr +
    ' · ' + (engine.stats.gpu ? 'WebGL2' : 'Canvas 2D') + ' · ' + Math.floor(active / 1000) +
    ' / ' + duration / 1000 + ' s';
  output.textContent = [title, 'Total   ' + summary(pacing),
    ...phases.map((name, i) => name + '   ' + summary(samples[i]))].join('\n');
  progress.value = active / duration;
}

engine.onFrame = (now, continues) => {
  if (document.hidden || finished) return;
  pacing.frame(now, continues, engine.lastDrawMs);
  if (phase >= 0) samples[phase].frame(now, continues, engine.lastDrawMs);
};
function tick(now: number) {
  if (finished || document.hidden) return;
  if (last !== undefined) active += Math.max(0, now - last);
  last = now;
  if (active >= duration) {
    finished = true;
    report();
    engine.onFrame = null;
    return;
  }
  const next = Math.floor(active / 10000) % phases.length;
  if (next !== phase) {
    if (phase >= 0) samples[phase].endBurst();
    phase = next;
    host.filter = host.hoverId = null;
    step = -1;
  }
  const index = Math.floor(active / (phase === 2 ? 90 : 370));
  if (index !== step) {
    step = index;
    if (phase === 0) engine.apply(layouts[step % 2], 'live');
    if (phase === 1) host.filter = step % 5;
    if (phase === 2) host.hoverId = (step * 17) % count + 1;
    engine.kick();
  }
  if (active - updated >= 1000) { updated = active; report(); }
  raf = requestAnimationFrame(tick);
}
let raf = 0;
function start() {
  cancelAnimationFrame(raf);
  last = undefined;
  pacing.endBurst();
  for (const p of samples) p.endBurst();
  report();
  if (!document.hidden && !finished) raf = requestAnimationFrame(tick);
}
document.addEventListener('visibilitychange', start);
engine.apply(layouts[0], 'instant');
start();
