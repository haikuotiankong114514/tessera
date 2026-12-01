/**
 * Application state and actions. Components read the $state fields; the canvas
 * engine reads the same object as its host (selection, hover, filter, theme).
 */
import { SvelteSet } from 'svelte/reactivity';
import { createBackend } from './backend';
import { contentOf, decodeLayout, Flag, FREE, groupFolder, groupId, isGroupId, isNodeId, Kind, NONE, Note, UNSCANNED, type Layout, type Rect } from './backend/codec';
import type { Backend, CaptionState, CatStat, Crumb, Details, PlatformInfo, ScanProgress, SearchResult, SizeMode, Volume } from './backend/types';
import { AGE_EDGES, ageBand } from './age';
import { makeColoring, type ColorBy, type Coloring } from './coloring';
import { bandName, fmtBytes, fmtSecs } from './format';
import { catName, fmtNum, groupName, joinList, setLang, t, tn } from './i18n.svelte';
import type { IconName } from './icons';
import { applyThemeCss, makeTheme, type Scheme, type Theme } from './theme';
import { TreemapEngine, type ApplyOpts, type EngineHost, type EngineStats, type MotionKind } from './treemap/engine';
import type { GpuMode } from './treemap/gpu';
import { fluentLayout, fluentMotion } from './treemap/motion';
import { fromStored, toStored, type Prefs } from './settings';
import { FluentPainter, layoutSizeFit } from './treemap/paint';

export type Phase = 'boot' | 'pick' | 'map';

export interface ToastAction {
  label: string;
  icon?: IconName;
  run: () => void;
}
export interface ToastData {
  id: number;
  kind: 'info' | 'success' | 'recycle' | 'error';
  title?: string;
  text: string;
  actions: ToastAction[];
}

export type MenuRow =
  | { type: 'head'; label: string }
  | { type: 'sep' }
  | { type: 'note'; label: string; lock?: boolean }
  | { type: 'item'; label: string; icon: IconName; key?: string; danger?: boolean; disabled?: boolean; run: () => void };

export interface MenuData {
  x: number;
  y: number;
  rows: MenuRow[];
}

export interface ConfirmData {
  title: string;
  lead: string;
  size: string;
  body: string;
  ok: string;
  run: () => void;
}

export interface TipData {
  x: number;
  y: number;
  id: number;
  name: string;
  size: number;
  kind: string;
  share: number | null;
}

export interface ScanState {
  running: boolean;
  files: number;
  dirs: number;
  scanned: number;
  used: number;
  elapsedMs: number;
  errors: number;
}

/** the search box */
export interface SearchState {
  text: string;
  /** a search the user started is running (refreshes while things change don't count) */
  busy: boolean;
  /** what the last search found, kept while a newer one runs */
  result: SearchResult | null;
  /** why the query can't be read */
  error: string | null;
}

/**
 * A level of the view (docs/ipc.md rule 9): what a group of the folder holds, opened like a
 * folder of its own. Levels nest: each one is what the group of the one above holds.
 */
export interface Level {
  /** the folder's children it leaves out: what had tiles of their own on the way down */
  hide: number[];
  /** how many items it holds: the group's count when it was opened, then the layout's */
  count: number;
  /** whether they are files, folders or both (Note.Files / Note.Folders), for its name */
  holds: number;
}

/** what the selection card shows */
export interface SelInfo {
  count: number;
  bytes: number;
  lockReason: string | null;
}

const PRIORITY: Record<MotionKind, number> = { instant: 0, update: 1, live: 2, scan: 2, delete: 4, mode: 5, morph: 5, zoom: 6 };
const SCAN_LAYOUT_MS = 250;
/** a search runs this long after the last key press (Enter runs it at once) */
const SEARCH_TYPING_MS = 150;
/** while a scan or the watcher changes the tree, the search runs again at most this often */
const SEARCH_REFRESH_MS = 1500;

let toastSeq = 0;

function lockFromFlags(flags: number): string | null {
  if (flags & Flag.InUse) return t('lock.inUse');
  if (flags & Flag.NoAccess) return t('lock.noAccess');
  // the flag says only that it is locked; the core's details say why (Windows, a personal folder…)
  if (flags & Flag.Protected) return t('lock.protected');
  if (flags & Flag.RecycleBin) return t('lock.bin');
  return null;
}

/** files and folders can be selected; groups, free and unscanned space cannot */
function selectable(r: Rect): boolean {
  return isNodeId(r.id) && (r.kind === Kind.File || r.kind === Kind.Dir || r.kind === Kind.DirLeaf);
}

export class App implements EngineHost {
  backend: Backend | null = null;
  phase = $state<Phase>('boot');
  platform = $state<PlatformInfo | null>(null);
  volumes = $state<Volume[]>([]);
  volume = $state<Volume | null>(null);
  view = $state(0);
  crumbs = $state<Crumb[]>([]);
  up = $state<number | null>(null);
  /** the levels of the view open, outermost first (none: the folder itself); not saved */
  levels = $state.raw<Level[]>([]);
  sizeMode = $state<SizeMode>('disk');
  /** the details pane is wanted (it shows when the window is wide enough) */
  paneWanted = $state(true);
  readonly sel = new SvelteSet<number>();
  hoverId = $state<number | null>(null);
  filter = $state<number | null>(null);
  search = $state<SearchState>({ text: '', busy: false, result: null, error: null });
  /** the map shows the search's hits: what didn't match is dimmed */
  hits = $state(false);
  /** Ctrl+F counts up; the search box takes the focus */
  searchFocus = $state(0);
  scan = $state<ScanState | null>(null);
  rev = $state(0);
  bytesPerPx = $state(0);
  legend = $state<CatStat[]>([]);
  /** what the tiles are coloured by */
  colorBy = $state<ColorBy>('type');
  /** where the age bands split, in days, oldest last */
  ageEdges = $state.raw<readonly number[]>(AGE_EDGES);
  /** bytes per age byte in the view: the legend by age */
  ageHist = $state.raw<number[]>([]);
  details = $state<Details | null>(null);
  selInfo = $state<SelInfo>({ count: 0, bytes: 0, lockReason: null });
  toast = $state<ToastData | null>(null);
  menu = $state<MenuData | null>(null);
  confirm = $state<ConfirmData | null>(null);
  tip = $state<TipData | null>(null);
  scheme = $state<Scheme>('light');
  theme = $state.raw<Theme>(makeTheme('light', null));
  coloring = $state.raw<Coloring>(makeColoring('type', this.theme, AGE_EDGES));
  stats = $state<EngineStats>({ rects: 0, fps: 0, frameMs: 0, busy: false, gpu: false });
  showHud = $state(false);
  error = $state<string | null>(null);
  /** the custom title bar's caption buttons (Windows 11) */
  caption = $state<CaptionState>({ maximized: false, hover: false, pressed: false });
  reduced = false;
  undoToken = $state<number | null>(null);
  /** Windows' menu is open (or about to be): input on the map waits for it */
  shellBusy = false;
  /** where a Shift+click run starts */
  private anchor: number | null = null;

  engine: TreemapEngine | null = null;
  private ro: ResizeObserver | null = null;
  /** until this time, the next stage resize comes from the details pane (see paneToggled) */
  private paneUntil = 0;
  private pending: { kind: MotionKind; opt: ApplyOpts } | null = null;
  private inFlight = false;
  private scanLayoutTimer: ReturnType<typeof setTimeout> | null = null;
  private lastScanLayout = 0;
  private legendTimer: ReturnType<typeof setTimeout> | null = null;
  private lastLegend = 0;
  private detailsSeq = 0;
  private searchSeq = 0;
  private searchTimer: ReturnType<typeof setTimeout> | null = null;
  private lastSearch = 0;
  private selSeq = 0;
  private scanId = 0;
  private toastTimer: ReturnType<typeof setTimeout> | null = null;
  private nameCache = new Map<number, string>();
  /** bytes shown in the current view (without free space) */
  private viewTotal = 0;
  /** the ids drawn with tiles of their own at the top of the map: a level opened now hides them */
  private shownTop: number[] = [];
  /** the `hide` of the layout on screen: a level opens only from the one shown */
  private shownHide: number[] | undefined;

  get scanning() {
    return !!this.scan?.running;
  }

  /** what the level shown leaves out of the view; undefined: the folder itself is shown */
  get hide(): number[] | undefined {
    return this.levels.at(-1)?.hide;
  }

  /** "up" goes somewhere: out of a level, or to the folder above */
  get canGoUp(): boolean {
    return this.levels.length > 0 || this.up != null;
  }

  /* ------------------------------------------------------------------ boot */

  async init() {
    this.reduced = matchMedia('(prefers-reduced-motion: reduce)').matches;
    try {
      this.showHud = localStorage.getItem('tessera.hud') === '1';
    } catch {
      /* storage can be unavailable */
    }
    const b = await createBackend();
    this.backend = b;
    this.platform = b.platform;
    setLang(b.platform.lang, b.platform.locale);
    document.documentElement.dataset.backdrop = b.platform.backdrop;
    document.documentElement.dataset.host = b.platform.native ? 'native' : 'browser';
    // follow the system theme; a host page may pin one with data-theme on <html>
    const mq = matchMedia('(prefers-color-scheme: dark)');
    const root = document.documentElement;
    const resolve = (): Scheme => {
      const pinned = root.getAttribute('data-theme');
      return pinned === 'dark' || pinned === 'light' ? pinned : mq.matches ? 'dark' : 'light';
    };
    this.setScheme(resolve());
    mq.addEventListener('change', () => this.setScheme(resolve()));
    new MutationObserver(() => this.setScheme(resolve())).observe(root, { attributes: true, attributeFilter: ['data-theme'] });
    await b.on('scan-progress', p => this.onProgress(p));
    await b.on('tree-changed', e => this.onTreeChanged(e.rev, e.bytesDelta));
    if (b.platform.titleBar === 'custom') {
      await b.on('caption', s => (this.caption = s));
      this.caption = await b.captionState();
    }
    await this.loadSettings();
    this.volumes = await b.listVolumes();
    this.phase = 'pick';
    // the browser preview opens on a scan of the sample C: so the map is visible right away
    const benchmarkRoot = b.platform.benchmarkRoot;
    if (benchmarkRoot && this.volumes.some(v => v.root === benchmarkRoot)) {
      void this.startScan(benchmarkRoot);
    } else if (!b.platform.native && this.volumes.length) {
      setTimeout(() => void this.startScan(this.volumes[0].root), 300);
    }
  }

  /* ------------------------------------------------------------------ settings */

  private async loadSettings() {
    try {
      const p = fromStored(await this.backend!.loadSettings());
      this.sizeMode = p.sizeMode;
      this.paneWanted = p.pane;
    } catch (err) {
      console.warn('settings could not be read', err);
    }
  }

  /** remembers one setting for the next run (only what differs from the default is kept) */
  private remember<K extends keyof Prefs>(key: K, v: Prefs[K]) {
    const [name, value] = toStored(key, v);
    this.backend?.saveSetting(name, value).catch(err => console.warn('settings could not be saved', err));
  }

  /**
   * Deletes everything Tessera saved in the registry. No button calls it for now: the ⋯ menu
   * that held it sat next to the details-pane toggle with nothing else in it (user, 2026-11-23);
   * it comes back once the title bar has a menu with more in it.
   */
  async clearSettings() {
    if (!this.backend) return;
    try {
      await this.backend.clearSettings();
      this.showToast('success', t('toast.settingsClearedBody'), [], t('toast.settingsCleared'));
    } catch (err) {
      this.fail(t('toast.settingsFailed'), err);
    }
  }

  togglePane() {
    this.paneToggled();
    this.paneWanted = !this.paneWanted;
    this.remember('pane', this.paneWanted);
  }

  setScheme(s: Scheme) {
    this.scheme = s;
    this.theme = makeTheme(s, this.platform?.accent ?? null);
    applyThemeCss(this.theme);
    this.coloring = makeColoring(this.colorBy, this.theme, this.ageEdges);
    this.engine?.painter.reset();
    this.engine?.kick();
  }

  /** colour the tiles by file type or by age; the legend follows */
  setColorBy(by: ColorBy) {
    if (by === this.colorBy) return;
    this.colorBy = by;
    this.filter = null;
    this.coloring = makeColoring(by, this.theme, this.ageEdges);
    this.refreshLegend(true);
    this.engine?.kick();
  }

  /** move the age bands' edges (days, any order) */
  setAgeEdges(edges: readonly number[]) {
    this.ageEdges = [...new Set(edges)].sort((a, b) => a - b);
    if (this.colorBy === 'age') this.filter = null;
    this.coloring = makeColoring(this.colorBy, this.theme, this.ageEdges);
    this.engine?.kick();
  }

  toggleHud() {
    this.showHud = !this.showHud;
    try {
      localStorage.setItem('tessera.hud', this.showHud ? '1' : '0');
    } catch {
      /* ignore */
    }
  }

  /* ------------------------------------------------------------------ canvas */

  attach(canvas: HTMLCanvasElement, stage: HTMLElement, gpuCanvas: HTMLCanvasElement | null = null) {
    // 'tessera.gpu' = 'off' keeps the treemap on the 2D canvas, 'force' takes even a software WebGL
    let gpuMode: GpuMode = 'auto';
    try {
      const v = localStorage.getItem('tessera.gpu');
      if (v === 'off' || v === 'force') gpuMode = v;
    } catch {
      /* storage can be unavailable */
    }
    this.engine = new TreemapEngine(canvas, this, new FluentPainter(), fluentMotion, fluentLayout.outer, gpuCanvas, gpuMode);
    this.engine.onStats = s => (this.stats = { ...s });
    let first = true;
    const measure = () => {
      const r = stage.getBoundingClientRect();
      const changed = this.engine!.resize(Math.max(50, Math.floor(r.width)), Math.max(50, Math.floor(r.height)), Math.min(3, window.devicePixelRatio || 1));
      if (changed) {
        this.engine!.drawNow();
        // dragging the window edge snaps; the details pane opening or closing glides
        const pane = performance.now() < this.paneUntil;
        this.paneUntil = 0;
        this.requestLayout(first ? 'instant' : this.scanning ? 'scan' : pane ? 'update' : 'instant');
        first = false;
      }
    };
    this.ro = new ResizeObserver(measure);
    this.ro.observe(stage);
    // moving the window to a monitor with another scale does not resize the element
    const watchDpr = () => {
      const mq = matchMedia(`(resolution: ${window.devicePixelRatio}dppx)`);
      mq.addEventListener('change', () => {
        measure();
        watchDpr();
      }, { once: true });
    };
    watchDpr();
    measure();
  }

  /**
   * The details pane is about to open or close. The stage changes width once (at once when
   * it opens, after the pane has slid out when it closes), and that resize animates the map
   * into its new size instead of snapping.
   */
  paneToggled() {
    this.paneUntil = performance.now() + 1000;
  }

  detach() {
    this.ro?.disconnect();
    this.engine?.destroy();
    this.engine = null;
  }

  rectOf(id: number): Rect | null {
    return this.engine?.items.get(id)?.r ?? null;
  }

  /**
   * The folder a tile's path means: the deepest folder of a folded chain `a › b › c`, so
   * copying, showing in Explorer and the details card all land where the files are.
   * Deleting and Windows' own menu still take the whole tile (`a`).
   */
  private contentId(id: number): number {
    const r = this.rectOf(id);
    return r && isNodeId(id) ? contentOf(r) : id;
  }

  /* ------------------------------------------------------------------ layout */

  /** at most one layout request in flight; later requests merge, the stronger motion wins */
  requestLayout(kind: MotionKind = 'update', opt: ApplyOpts = {}) {
    if (!this.backend || !this.engine || !this.volume) return;
    if (!this.pending || PRIORITY[kind] >= PRIORITY[this.pending.kind]) this.pending = { kind, opt };
    if (!this.inFlight) void this.pump();
  }

  private async pump() {
    this.inFlight = true;
    try {
      while (this.pending && this.engine && this.backend) {
        const { kind, opt } = this.pending;
        this.pending = null;
        const e = this.engine;
        const view = this.view;
        const hide = this.hide;
        const buf = await this.backend.layout({ view, width: e.W, height: e.H, sizeMode: this.sizeMode, style: { ...fluentLayout, sizeFit: layoutSizeFit() }, hide });
        let L: Layout;
        try {
          L = decodeLayout(buf);
        } catch (err) {
          this.fail(t('err.layoutData'), err);
          break;
        }
        // the user moved on while we waited: the newer request is already pending
        if (view !== this.view || hide !== this.hide) continue;
        if (L.view !== view) {
          // the folder vanished (deleted outside Tessera); the core fell back to another view
          this.view = L.view;
          this.levels = [];
          void this.refreshNav();
          this.refreshLegend(true);
        } else if (hide && e.W > 60 && e.H > 60 && !L.rects.length) {
          // everything in the level is gone (deleted): back to the one above
          this.backToLevel(this.levels.length - 1);
          continue;
        }
        for (const r of L.rects) if (r.name && isNodeId(r.id)) this.nameCache.set(r.id, r.name);
        this.shownHide = this.hide;
        e.apply(L, kind, opt);
        this.bytesPerPx = L.bytesPerPx;
        this.afterLayout(L);
      }
    } catch (err) {
      this.fail(t('err.layout'), err);
    } finally {
      this.inFlight = false;
    }
  }

  private afterLayout(L: Layout) {
    const ids = new Set<number>();
    let total = 0;
    let count = 0;
    let holds = 0;
    const top: number[] = [];
    for (const r of L.rects) {
      ids.add(r.id);
      if (r.depth !== 1) continue;
      if (r.kind !== Kind.Free) total += r.size;
      if (isNodeId(r.id)) top.push(r.id);
      count += r.kind === Kind.Group ? r.count : 1;
      holds |= r.kind === Kind.Group ? (r.note ?? 0) & (Note.Files | Note.Folders) : r.kind === Kind.File ? Note.Files : r.kind === Kind.Dir || r.kind === Kind.DirLeaf ? Note.Folders : 0;
    }
    this.viewTotal = total;
    this.shownTop = top;
    // a level's crumb says how many items it holds now, and of what kind (deletes and live
    // changes move it)
    const lv = this.levels.at(-1);
    if (lv && (lv.count !== count || lv.holds !== holds) && count > 0) this.levels = [...this.levels.slice(0, -1), { ...lv, count, holds }];
    let selChanged = false;
    for (const id of [...this.sel]) if (!ids.has(id)) {
      this.sel.delete(id);
      selChanged = true;
    }
    if (selChanged) void this.refreshSel();
    if (this.hoverId != null && !ids.has(this.hoverId)) this.hover(null);
    if (L.rev !== this.rev) this.rev = L.rev;
    // a layout asked for before the box was cleared can still carry the old hits
    const hits = L.search !== 0 && this.searchOn;
    if (hits !== this.hits) this.hits = hits;
    void this.refreshDetails();
  }

  /* ------------------------------------------------------------------ scanning */

  async startScan(root: string) {
    const b = this.backend;
    if (!b) return;
    const vol = this.volumes.find(v => v.root === root) ?? null;
    this.closeOverlays();
    this.sel.clear();
    this.filter = null;
    this.undoToken = null;
    this.volume = vol;
    this.view = 0;
    this.levels = [];
    this.phase = 'map';
    this.legend = [];
    this.ageHist = [];
    this.hits = false;
    this.search = { ...this.search, busy: false, result: null };
    this.nameCache.clear();
    this.engine?.items.clear();
    this.scan = { running: true, files: 0, dirs: 0, scanned: 0, used: vol ? vol.capacity - vol.free : 0, elapsedMs: 0, errors: 0 };
    try {
      const s = await b.scanStart(root);
      this.scanId = s.scanId;
      this.view = s.rootId;
      await this.refreshNav();
      this.requestLayout('instant');
    } catch (err) {
      this.scan = null;
      this.fail(t('err.scanStart'), err);
    }
  }

  async rescan() {
    if (this.volume) await this.startScan(this.volume.root);
  }

  async cancelScan() {
    await this.backend?.scanCancel();
    if (this.scan) this.scan = { ...this.scan, running: false };
    this.requestLayout('update');
  }

  private onProgress(p: ScanProgress) {
    if (p.scanId !== this.scanId && this.scanId !== 0) return;
    this.scan = { running: !p.done, files: p.files, dirs: p.dirs, scanned: p.scanned, used: p.used, elapsedMs: p.elapsedMs, errors: p.errors };
    if (this.phase !== 'map') return;
    const now = performance.now();
    if (p.done) {
      if (this.scanLayoutTimer) clearTimeout(this.scanLayoutTimer);
      this.scanLayoutTimer = null;
      this.requestLayout('scan');
      this.refreshLegend(true);
      this.refreshSearch(true);
      void this.refreshVolumes();
      return;
    }
    const wait = SCAN_LAYOUT_MS - (now - this.lastScanLayout);
    if (wait <= 0) {
      this.lastScanLayout = now;
      this.requestLayout('scan');
    } else if (!this.scanLayoutTimer) {
      this.scanLayoutTimer = setTimeout(() => {
        this.scanLayoutTimer = null;
        this.lastScanLayout = performance.now();
        this.requestLayout('scan');
      }, wait);
    }
    this.refreshLegend(false);
    this.refreshSearch(false);
  }

  private onTreeChanged(rev: number, bytesDelta: number) {
    this.rev = rev;
    if (this.volume && bytesDelta) this.volume = { ...this.volume, free: this.volume.free - bytesDelta };
    this.requestLayout('live');
    this.refreshLegend(false);
    this.refreshSearch(false);
  }

  private async refreshVolumes() {
    if (!this.backend) return;
    this.volumes = await this.backend.listVolumes();
    if (this.volume) this.volume = this.volumes.find(v => v.root === this.volume!.root) ?? this.volume;
  }

  /* ------------------------------------------------------------------ side data */

  async refreshNav() {
    if (!this.backend) return;
    const v = this.view;
    const n = await this.backend.nav(v);
    if (v !== this.view) return;
    this.crumbs = n.crumbs;
    this.up = n.up;
  }

  /** the legend (by type or by age): immediately on view changes, at most once a second while things change */
  refreshLegend(now: boolean) {
    const run = async () => {
      this.legendTimer = null;
      this.lastLegend = performance.now();
      if (!this.backend || !this.volume) return;
      const v = this.view;
      const hide = this.hide;
      const same = () => v === this.view && hide === this.hide;
      if (this.colorBy === 'age') {
        const h = await this.backend.ageStats(v, this.sizeMode, hide);
        if (same()) this.ageHist = h;
        return;
      }
      const st = await this.backend.catStats(v, this.sizeMode, hide);
      if (same()) this.legend = st;
    };
    if (now) {
      if (this.legendTimer) clearTimeout(this.legendTimer);
      void run();
      return;
    }
    if (this.legendTimer) return;
    this.legendTimer = setTimeout(run, Math.max(0, 1000 - (performance.now() - this.lastLegend)));
  }

  /** the details card follows hover, else a single selection, else the current folder */
  get focusId(): number {
    if (this.hoverId != null) return this.hoverId;
    if (this.sel.size === 1) return [...this.sel][0];
    return this.view;
  }

  async refreshDetails() {
    if (!this.backend || !this.volume) return;
    const id = this.focusId;
    const inner = this.contentId(id);
    const seq = ++this.detailsSeq;
    const [d, di] = await Promise.all([
      this.backend.details(id, this.view, this.sizeMode),
      inner !== id ? this.backend.details(inner, this.view, this.sizeMode) : null,
    ]);
    if (seq !== this.detailsSeq) return;
    const lv = this.levels.at(-1);
    if (d && lv && id === this.view) {
      // in a level the card is the level's: "160 small items · 118 MB · in Temp"
      const size = this.viewTotal;
      this.details = { ...d, id: groupId(this.view), kind: 'level', name: groupName(lv.count, lv.holds), size, share: d.size > 0 ? size / d.size : 0, files: 0, dirs: 0, modified: null, cat: 255, flags: 0, lockReason: null, hint: null };
      return;
    }
    if (d && isGroupId(id)) {
      // named as the tile is: "723 small files"
      const r = this.rectOf(id);
      d.size = r?.size ?? 0;
      if (r) d.name = groupName(r.count, r.note);
    }
    if (d && di) {
      // a folded chain: name it as the tile does, and show what is inside its deepest
      // folder; size, share and the lock stay the whole tile's, since delete takes it all
      d.name = this.rectOf(id)?.name || d.name;
      d.path = di.path;
      d.files = di.files;
      d.dirs = di.dirs;
    }
    this.details = d;
  }

  async refreshSel() {
    const ids = [...this.sel];
    const seq = ++this.selSeq;
    let bytes = 0;
    let lock: string | null = null;
    for (const id of ids) {
      const r = this.rectOf(id);
      if (r) {
        bytes += r.size;
        lock ??= lockFromFlags(r.flags);
      }
    }
    this.selInfo = { count: ids.length, bytes, lockReason: lock };
    if (!this.backend || ids.length > 24) return;
    // the core knows reasons the flags do not carry (files in use, ACLs) and says why a
    // protected folder is locked, which the flag alone cannot
    const ds = await Promise.all(ids.map(id => this.backend!.details(id, this.view, this.sizeMode)));
    if (seq !== this.selSeq) return;
    const why = ds.map(d => d?.lockReason).find(Boolean) ?? null;
    if (why) this.selInfo = { ...this.selInfo, lockReason: why };
  }

  /* ------------------------------------------------------------------ pointer */

  hover(id: number | null, x = 0, y = 0) {
    if (id !== this.hoverId) {
      this.hoverId = id;
      void this.refreshDetails();
    }
    if (id == null || this.menu || this.confirm) {
      this.tip = null;
      return;
    }
    const r = this.rectOf(id);
    if (!r) {
      this.tip = null;
      return;
    }
    const parent = r.parent !== NONE ? this.rectOf(r.parent) : null;
    const viewSize = this.viewTotal || null;
    const byAge = this.colorBy === 'age';
    const mostly = r.kind === Kind.DirLeaf && !byAge ? catName(r.cat) : undefined;
    const plain = mostly
      ? t('kind.folderMostly', { cat: mostly })
      : r.kind === Kind.Dir || r.kind === Kind.DirLeaf
        ? t('folder')
        : r.kind === Kind.Group
          ? t('kind.group')
          : r.kind === Kind.Free
            ? t('free')
            : r.kind === Kind.Unscanned
              ? t('scanning')
              : (catName(r.cat) ?? t('file'));
    // a level's group, or the one item it left over, drawn bigger or smaller than its size
    const what = (r.note ?? 0) & Note.NotToScale ? `${plain} · ${t('kind.notToScale')}` : plain;
    // coloured by age, the tip names the band too: the colours alone don't say it
    const kind = byAge && r.kind !== Kind.Free && r.kind !== Kind.Unscanned ? `${what} · ${bandName(ageBand(r.age, this.ageEdges), this.ageEdges)}` : what;
    const name =
      r.kind === Kind.Group ? groupName(r.count, r.note) : r.kind === Kind.Free ? t('free') : r.kind === Kind.Unscanned ? t('unscanned') : r.name || this.nameCache.get(id) || '';
    this.tip = { x, y, id, name, size: r.size, kind, share: parent ? r.size / Math.max(1, parent.size) : r.kind === Kind.Free ? null : viewSize ? r.size / viewSize : null };
    if (!name && isNodeId(id)) {
      void this.backend?.details(id, this.view, this.sizeMode).then(d => {
        if (!d) return;
        this.nameCache.set(id, d.name);
        if (this.tip && this.tip.id === id) this.tip = { ...this.tip, name: d.name };
      });
    }
  }

  moveTip(x: number, y: number) {
    if (this.tip) this.tip = { ...this.tip, x, y };
  }

  /**
   * Explorer-style selection. Ctrl toggles one tile. Shift selects the run of siblings
   * between the anchor (the last plain or Ctrl click) and this tile, in the order they are
   * laid out, which is by size; Ctrl+Shift adds that run to the selection. When the two
   * tiles are not siblings there is no run, so Shift just adds the tile.
   */
  click(id: number | null, mods: { ctrl?: boolean; shift?: boolean } = {}) {
    this.menu = null;
    const r = id != null ? this.rectOf(id) : null;
    if (!r || !selectable(r)) {
      if (this.sel.size && !mods.ctrl && !mods.shift) this.sel.clear();
    } else if (mods.shift) {
      const run = this.anchor != null ? this.siblingRun(this.anchor, r.id) : null;
      if (run) {
        if (!mods.ctrl) this.sel.clear();
        for (const x of run) this.sel.add(x);
      } else {
        this.sel.add(r.id);
        this.anchor ??= r.id;
      }
    } else if (mods.ctrl) {
      if (this.sel.has(r.id)) this.sel.delete(r.id);
      else this.sel.add(r.id);
      this.anchor = r.id;
    } else {
      this.selectOnly(r.id);
    }
    void this.refreshSel();
    void this.refreshDetails();
    this.engine?.kick();
  }

  private selectOnly(id: number) {
    this.sel.clear();
    this.sel.add(id);
    this.anchor = id;
  }

  /** the tiles from a to b (inclusive) among their siblings in layout order, or null */
  private siblingRun(a: number, b: number): number[] | null {
    const items = this.engine?.items;
    const A = items?.get(a);
    const B = items?.get(b);
    if (!items || !A || !B || A.rm || B.rm || A.r.parent !== B.r.parent) return null;
    const lo = Math.min(A.ord, B.ord);
    const hi = Math.max(A.ord, B.ord);
    const run: { id: number; ord: number }[] = [];
    for (const it of items.values())
      if (!it.rm && it.r.parent === A.r.parent && it.ord >= lo && it.ord <= hi && selectable(it.r)) run.push(it);
    return run.sort((x, y) => x.ord - y.ord).map(it => it.id);
  }

  /* ------------------------------------------------------------------ navigation */

  zoomInto(id: number | null) {
    if (id == null) return;
    if (isGroupId(id)) {
      // the view's own group opens as a level; another folder's group opens that folder
      // first, one step at a time, so a level's crumb always says what the tile said
      if (groupFolder(id) === this.view && this.rectOf(id)?.parent === NONE) return this.openLevel(id);
      return void this.zoomTo(groupFolder(id));
    }
    if (!isNodeId(id)) return;
    const r = this.rectOf(id);
    if (!r) return;
    if (r.kind === Kind.Dir || r.kind === Kind.DirLeaf) return void this.zoomTo(r.target, id);
    // a file: open its folder if that is not the current view
    if (r.parent !== NONE) this.zoomTo(this.rectOf(r.parent)?.target ?? r.parent, r.parent);
  }

  /**
   * Camera move. Zooming in grows the clicked tile to fill the stage; zooming out
   * shrinks the stage back into the old folder's tile in the parent's layout.
   */
  async zoomTo(target: number, viaTile?: number) {
    if (!this.backend) return;
    if (target === this.view) {
      // the folder's own crumb, from a level: back to the folder itself
      if (this.levels.length) this.backToLevel(0);
      return;
    }
    this.closeOverlays();
    const prev = this.view;
    const e = this.engine;
    const tile = viaTile ?? target;
    const A = e?.items.get(tile);
    const prevCrumbs = this.crumbs;
    const isAncestor = prevCrumbs.some(c => c.id === target);
    let cam: ApplyOpts['cam'];
    if (A && !A.rm && e && !isAncestor) {
      const box = { x: A.x, y: A.y, w: Math.max(1, A.w), h: Math.max(1, A.h) };
      cam = () => ({ A: box, B: e.stageBox() });
    } else if (isAncestor && e) {
      // the folder we leave, or its nearest ancestor that is drawn in the new layout
      const chain = [prev, ...prevCrumbs.map(c => c.id).reverse()];
      cam = rects => {
        for (const id of chain) {
          if (id === target) return null;
          const r = rects.find(q => q.id === id);
          if (r) return { A: e.stageBox(), B: r };
        }
        return null;
      };
    }
    this.view = target;
    this.levels = [];
    this.clearFocus();
    this.requestLayout(cam ? 'zoom' : 'morph', { cam });
    await this.refreshNav();
    this.refreshLegend(true);
  }

  /** after a move to another folder or level nothing is selected or pointed at */
  private clearFocus() {
    this.sel.clear();
    this.selInfo = { count: 0, bytes: 0, lockReason: null };
    this.hoverId = null;
    this.tip = null;
  }

  /**
   * Opens the view's group as a level (docs/ipc.md rule 9): the camera grows the group's tile
   * to fill the stage, and what had tiles of its own here stays out of the level.
   */
  private openLevel(gid: number) {
    const e = this.engine;
    const g = e?.items.get(gid);
    // (a second double-click before the level is drawn would open the same level again)
    if (!e || !g || g.rm || this.shownHide !== this.hide) return;
    this.closeOverlays();
    const box = { x: g.x, y: g.y, w: Math.max(1, g.w), h: Math.max(1, g.h) };
    const hide = [...new Set([...(this.hide ?? []), ...this.shownTop])].sort((a, b) => a - b);
    this.levels = [...this.levels, { hide, count: g.r.count, holds: (g.r.note ?? 0) & (Note.Files | Note.Folders) }];
    this.clearFocus();
    // the new level's group has the same id: the old one leaves with the camera instead
    this.requestLayout('zoom', { cam: () => ({ A: box, B: e.stageBox() }), renew: [gid] });
    this.refreshLegend(true);
  }

  /** back out to the level `depth` levels deep (0: the folder itself), the map shrinking into its group */
  backToLevel(depth: number) {
    if (depth < 0 || depth >= this.levels.length) return;
    this.closeOverlays();
    const e = this.engine;
    const gid = groupId(this.view);
    this.levels = this.levels.slice(0, depth);
    this.clearFocus();
    const cam = e
      ? (rects: Rect[]) => {
          const r = rects.find(q => q.id === gid && q.parent === NONE);
          return r ? { A: e.stageBox(), B: r } : null;
        }
      : undefined;
    this.requestLayout('zoom', { cam, renew: [gid] });
    this.refreshLegend(true);
  }

  zoomOut() {
    if (this.levels.length) return this.backToLevel(this.levels.length - 1);
    if (this.up != null) void this.zoomTo(this.up);
  }

  setSizeMode(m: SizeMode) {
    if (m === this.sizeMode) return;
    this.sizeMode = m;
    this.remember('sizeMode', m);
    this.requestLayout('mode');
    this.refreshLegend(true);
    this.refreshSearch(true);
    this.showToast('info', m === 'disk' ? t('toast.diskMode') : t('toast.logicalMode'));
  }

  /** dim everything but one legend entry (a category or an age band); again to undo */
  setFilter(key: number | null) {
    this.filter = this.filter === key ? null : key;
    this.engine?.kick();
  }

  /* ------------------------------------------------------------------ search */

  /** a query is in the box and can be read */
  get searchOn(): boolean {
    return this.search.text.trim() !== '' && !this.search.error;
  }

  /** the box's text changed: search once typing pauses */
  setSearch(text: string) {
    this.search.text = text;
    if (this.searchTimer) clearTimeout(this.searchTimer);
    this.searchTimer = null;
    if (!text.trim()) {
      void this.dropSearch();
      return;
    }
    this.searchTimer = setTimeout(() => {
      this.searchTimer = null;
      void this.runSearch(true);
    }, SEARCH_TYPING_MS);
  }

  /** Enter: search now */
  searchNow() {
    if (this.searchTimer) clearTimeout(this.searchTimer);
    this.searchTimer = null;
    if (this.search.text.trim()) void this.runSearch(true);
  }

  /** empties the box; the whole map is bright again */
  clearSearch() {
    if (this.searchTimer) clearTimeout(this.searchTimer);
    this.searchTimer = null;
    this.search.text = '';
    void this.dropSearch();
  }

  /** the tree or the size mode changed: the hits change with it (`now`, or at most every 1.5 s) */
  private refreshSearch(now: boolean) {
    if (!this.searchOn || this.searchTimer) return;
    if (now) {
      void this.runSearch(false);
      return;
    }
    const wait = SEARCH_REFRESH_MS - (performance.now() - this.lastSearch);
    if (wait <= 0) void this.runSearch(false);
    else
      this.searchTimer = setTimeout(() => {
        this.searchTimer = null;
        void this.runSearch(false);
      }, wait);
  }

  private async runSearch(typed: boolean) {
    const b = this.backend;
    const text = this.search.text;
    if (!b || !this.volume || !text.trim()) return;
    const seq = ++this.searchSeq;
    this.lastSearch = performance.now();
    if (typed) this.search.busy = true;
    let res: SearchResult | null;
    try {
      res = await b.search(text, this.sizeMode);
    } catch (err) {
      if (seq !== this.searchSeq) return;
      this.search.busy = false;
      this.search.result = null;
      this.search.error = String(err instanceof Error ? err.message : err);
      this.hits = false;
      this.engine?.kick();
      void b.searchClear();
      return;
    }
    // a newer search or a clear came in meanwhile
    if (seq !== this.searchSeq || !res) return;
    this.search.busy = false;
    this.search.result = res;
    this.search.error = null;
    this.requestLayout('update');
  }

  private async dropSearch() {
    this.searchSeq++;
    this.search.busy = false;
    this.search.result = null;
    this.search.error = null;
    if (this.hits) {
      this.hits = false;
      this.engine?.kick();
    }
    await this.backend?.searchClear();
    this.requestLayout('update');
  }

  /* ------------------------------------------------------------------ deleting */

  targets(id?: number | null): number[] {
    if (id != null && this.sel.has(id) && this.sel.size > 1) return [...this.sel];
    if (id != null) return [id];
    return [...this.sel];
  }

  private deletable(ids: number[]) {
    return ids.filter(id => isNodeId(id) && !lockFromFlags(this.rectOf(id)?.flags ?? 0));
  }

  private nameOf(id: number) {
    return this.rectOf(id)?.name || this.nameCache.get(id) || '';
  }

  async recycle(ids: number[]) {
    ids = this.deletable(ids);
    if (!ids.length || !this.backend) return;
    this.closeOverlays();
    const names = ids.map(id => this.nameOf(id));
    const res = await this.backend.recycle(ids);
    this.sel.clear();
    this.selInfo = { count: 0, bytes: 0, lockReason: null };
    if (res.ok.length) {
      this.undoToken = res.undo;
      this.requestLayout('delete', { reflow: true });
      this.refreshLegend(true);
      this.refreshSearch(true);
      const what = res.ok.length > 1 ? tn('items', res.ok.length) : names[ids.indexOf(res.ok[0])] || tn('items', 1);
      const actions: ToastAction[] = [];
      if (res.undo != null) actions.push({ label: t('toast.undo'), icon: 'undo', run: () => void this.undo() });
      actions.push({ label: t('emptyBin'), icon: 'sweep', run: () => this.confirmEmptyBin() });
      this.showToast('recycle', t('toast.recycledBody'), actions, t('toast.recycled', { what, size: fmtBytes(res.bytes) }));
    }
    if (res.failed.length) this.showToast('error', this.failedLines(res.failed).join('\n'), [], t('toast.notDeleted'));
  }

  async undo() {
    const tok = this.undoToken;
    if (tok == null || !this.backend) return;
    this.undoToken = null;
    const res = await this.backend.restore(tok);
    this.requestLayout('delete', { reflow: true });
    this.refreshLegend(true);
    this.refreshSearch(true);
    for (const id of res.ok) this.sel.add(id);
    void this.refreshSel();
    this.showToast('info', t('toast.undone'));
  }

  confirmPurge(ids: number[]) {
    ids = this.deletable(ids);
    if (!ids.length) return;
    const rs = ids.map(id => this.rectOf(id)!).filter(Boolean);
    const total = rs.reduce((a, r) => a + r.size, 0);
    const first = this.nameOf(ids[0]) || t('confirm.selection');
    const names = joinList(ids.slice(0, 3).map(id => this.nameOf(id)).filter(Boolean));
    this.openConfirm({
      title: t('confirm.purgeTitle'),
      lead: ids.length > 1 ? tn('items', ids.length) : first,
      size: fmtBytes(total),
      body: (ids.length > 1 ? t(ids.length > 3 ? 'confirm.namesMore' : 'confirm.names', { names }) : '') + t('confirm.purgeBody', { size: fmtBytes(total) }),
      ok: t('purge'),
      run: () => void this.purge(ids),
    });
  }

  async purge(ids: number[]) {
    if (!this.backend) return;
    const res = await this.backend.purge(ids);
    this.sel.clear();
    this.selInfo = { count: 0, bytes: 0, lockReason: null };
    this.undoToken = null;
    this.requestLayout('delete', { reflow: true });
    this.refreshLegend(true);
    this.refreshSearch(true);
    if (this.volume) this.volume = { ...this.volume, free: this.volume.free + res.bytes };
    if (res.ok.length) this.showToast('success', t('toast.freeNow', { size: fmtBytes(this.volume?.free ?? 0) }), [], t('toast.purged', { size: fmtBytes(res.bytes) }));
    if (res.failed.length) this.showToast('error', this.failedLines(res.failed).join('\n'), [], t('toast.notDeleted'));
  }

  confirmEmptyBin() {
    this.closeOverlays();
    this.openConfirm({
      title: t('confirm.binTitle'),
      lead: t('confirm.binLead', { drive: this.volume?.root.slice(0, 2) ?? '' }),
      size: '',
      body: t('confirm.binBody'),
      ok: t('emptyBin'),
      run: () => void this.emptyBin(),
    });
  }

  async emptyBin() {
    if (!this.backend || !this.volume) return;
    const res = await this.backend.emptyRecycleBin(this.volume.root);
    this.undoToken = null;
    this.requestLayout('delete', { reflow: true });
    this.refreshLegend(true);
    this.refreshSearch(true);
    this.volume = { ...this.volume, free: this.volume.free + res.bytes };
    if (!res.failed.length) {
      this.showToast('success', t('toast.freeNow', { size: fmtBytes(this.volume.free) }), [], t('toast.binEmptied', { size: fmtBytes(res.bytes) }));
      return;
    }
    const lines = this.failedLines(res.failed.slice(0, 5));
    if (res.failed.length > 5) lines.push(tn('toast.more', res.failed.length - 5));
    this.showToast('error', t('toast.binLeft', { size: fmtBytes(res.bytes), lines: lines.join('\n') }), [], t('toast.binPartly'));
  }

  private failedLines(failed: { id: number; reason: string }[]) {
    return failed.map(f => t('failedLine', { name: this.nameOf(f.id) || f.id, reason: f.reason }));
  }

  async copyPath(ids: number[]) {
    if (!this.backend) return;
    const ds = await Promise.all(ids.filter(isNodeId).map(id => this.backend!.details(this.contentId(id), this.view, this.sizeMode)));
    const text = ds.map(d => d?.path).filter(Boolean).join('\r\n');
    try {
      await navigator.clipboard.writeText(text);
      this.showToast('info', ids.length > 1 ? tn('toast.copiedMany', ids.length) : t('toast.copiedOne'));
    } catch {
      this.showToast('info', text, [], t('toast.path'));
    }
  }

  async reveal(id: number) {
    if (!this.backend || !isNodeId(id)) return;
    id = this.contentId(id);
    if (!this.platform?.core) {
      const d = await this.backend.details(id, this.view, this.sizeMode);
      this.showToast('info', t('preview.revealBody', { path: d?.path ?? '' }), [], t('preview.reveal'));
      return;
    }
    await this.backend.reveal(id);
  }

  async relaunchElevated() {
    if (!this.platform?.native) {
      this.showToast('info', t('preview.adminBody'), [], t('preview.admin'));
      return;
    }
    await this.backend?.relaunchElevated();
  }

  demoDownload() {
    if (this.backend?.demo?.startDownload()) this.showToast('info', t('preview.liveBody'), [], t('preview.live'));
  }

  /* ------------------------------------------------------------------ overlays */

  openMenu(x: number, y: number, id: number | null) {
    this.tip = null;
    if (id == null || id === UNSCANNED) return void (this.menu = null);
    const r = this.rectOf(id);
    if (!r) return;
    if (isNodeId(id) && !this.sel.has(id)) {
      this.selectOnly(id);
      void this.refreshSel();
      this.engine?.kick();
    }
    const ids = this.targets(id);
    const rows: MenuRow[] = [];
    if (id === FREE) {
      rows.push({ type: 'head', label: `${t('free')} · ${fmtBytes(r.size)}` });
      rows.push({ type: 'note', label: t('menu.freeNote') });
    } else if (isGroupId(id)) {
      rows.push({ type: 'head', label: `${groupName(r.count, r.note)} · ${fmtBytes(r.size)}` });
      rows.push({ type: 'item', icon: 'zoom', label: t('menu.zoomGroup'), key: 'Enter', run: () => this.zoomInto(id) });
    } else {
      const multi = ids.length > 1;
      const total = ids.reduce((a, x) => a + (this.rectOf(x)?.size ?? 0), 0);
      const isDir = r.kind === Kind.Dir || r.kind === Kind.DirLeaf;
      rows.push({ type: 'head', label: multi ? tn('selected', ids.length, { size: fmtBytes(total) }) : `${this.nameOf(id) || (isDir ? t('folder') : t('file'))} · ${fmtBytes(r.size)}` });
      if (!multi && isDir) rows.push({ type: 'item', icon: 'zoom', label: t('menu.zoomFolder'), key: 'Enter', run: () => this.zoomInto(id) });
      rows.push({ type: 'item', icon: 'reveal', label: t('menu.reveal'), run: () => void this.reveal(id) });
      rows.push({ type: 'item', icon: 'copy', label: multi ? tn('menu.copyPaths', ids.length) : t('menu.copyPath'), key: 'Ctrl+C', run: () => void this.copyPath(ids) });
      rows.push({ type: 'sep' });
      if (r.flags & Flag.RecycleBin) {
        rows.push({ type: 'item', icon: 'sweep', label: t('menu.emptyBin'), danger: true, run: () => this.confirmEmptyBin() });
      } else {
        const why = this.lockWhy(ids);
        rows.push({ type: 'item', icon: 'trash', label: t('recycle'), key: 'Del', disabled: !!why, run: () => void this.recycle(ids) });
        rows.push({ type: 'item', icon: 'purge', label: t('menu.purge'), key: 'Shift+Del', danger: true, disabled: !!why, run: () => this.confirmPurge(ids) });
        if (why) rows.push({ type: 'note', label: why, lock: true });
      }
      // last, as in Windows 11's own menu: the full classic menu, opened where this one was
      const mixed = new Set(ids.map(x => this.rectOf(x)?.parent).filter(p => p != null)).size > 1;
      rows.push({ type: 'sep' });
      rows.push({ type: 'item', icon: 'more', label: t('menu.more'), key: 'Shift+F10', disabled: mixed, run: () => void this.shellMenu(ids, x, y, false) });
      if (mixed) rows.push({ type: 'note', label: t('menu.moreMixed') });
    }
    this.menu = { x, y, rows };
  }

  /** why `ids` can't be deleted, or null; the same rule as the menu's delete items */
  private lockWhy(ids: number[]): string | null {
    const flagged = ids.find(x => lockFromFlags(this.rectOf(x)?.flags ?? 0));
    if (flagged == null) return null;
    // the details card usually already holds the core's reason for the item under the pointer
    const d = this.details;
    return (d?.id === flagged && d.lockReason) || lockFromFlags(this.rectOf(flagged)?.flags ?? 0);
  }

  /**
   * Shift+right-click and Shift+F10: Windows' menu right away, as in Explorer. Free space and
   * groups have no Windows menu and get Tessera's.
   */
  openShellMenu(x: number, y: number, id: number | null) {
    if (this.shellBusy) return;
    if (id == null || !isNodeId(id)) return this.openMenu(x, y, id);
    this.tip = null;
    this.menu = null;
    if (!this.sel.has(id)) {
      this.selectOnly(id);
      void this.refreshSel();
      this.engine?.kick();
    }
    void this.shellMenu(this.targets(id), x, y, true);
  }

  /** Windows' own context menu for `ids` at client point x, y (see app/src-tauri/src/shell_menu.rs) */
  async shellMenu(ids: number[], x: number, y: number, extended: boolean) {
    ids = ids.filter(isNodeId);
    if (this.shellBusy || !ids.length || !this.backend) return;
    if (!this.platform?.core) {
      this.showToast('info', t('preview.shellBody'), [], t('preview.reveal'));
      return;
    }
    this.shellBusy = true;
    try {
      const action = await this.backend.shellMenu(ids, x, y, extended);
      // "Delete" goes through Tessera's own delete: protected folders, undo, the animation
      if (action === 'recycle' || action === 'purge') {
        const why = this.lockWhy(ids);
        if (why) this.showToast('error', why, [], t('toast.notDeleted'));
        else if (action === 'purge') this.confirmPurge(ids);
        else void this.recycle(ids);
      }
    } catch (err) {
      this.fail(t('toast.shellFailed'), err);
    } finally {
      this.shellBusy = false;
      if (!this.confirm) this.focusMap();
    }
  }

  /** a point on a tile near its label, in client coordinates, for menus opened from the keyboard */
  private anchorOf(id: number): { x: number; y: number } | null {
    const it = this.engine?.items.get(id);
    const c = this.engine?.canvas.getBoundingClientRect();
    if (!it || !c) return null;
    return { x: c.left + it.x + Math.min(it.w / 2, 24), y: c.top + it.y + Math.min(it.h / 2, 24) };
  }

  openConfirm(c: ConfirmData) {
    this.menu = null;
    this.tip = null;
    this.confirm = c;
  }

  /** give keyboard focus back to the map */
  focusMap() {
    this.engine?.canvas.focus({ preventScroll: true });
  }

  closeConfirm(ok: boolean) {
    const c = this.confirm;
    this.confirm = null;
    if (ok && c) c.run();
  }

  closeOverlays() {
    this.menu = null;
    this.confirm = null;
    this.tip = null;
  }

  showToast(kind: ToastData['kind'], text: string, actions: ToastAction[] = [], title?: string) {
    if (this.toastTimer) clearTimeout(this.toastTimer);
    this.toast = { id: ++toastSeq, kind, title, text, actions };
    this.toastTimer = setTimeout(() => (this.toast = null), actions.length ? 10000 : kind === 'error' ? 9000 : 5200);
  }

  hideToast() {
    if (this.toastTimer) clearTimeout(this.toastTimer);
    this.toast = null;
  }

  private fail(msg: string, err: unknown) {
    console.error(msg, err);
    this.showToast('error', String(err instanceof Error ? err.message : err), [], msg);
  }

  /* ------------------------------------------------------------------ keyboard */

  onKey(e: KeyboardEvent) {
    const ctrlF = (e.ctrlKey || e.metaKey) && !e.shiftKey && !e.altKey && e.key.toLowerCase() === 'f';
    // never the WebView's own find bar
    if (ctrlF) e.preventDefault();
    if (this.phase !== 'map') return;
    const typing = e.target instanceof HTMLElement && e.target.matches('input, textarea, select');
    if (this.confirm) {
      if (e.key === 'Escape') {
        e.preventDefault();
        this.closeConfirm(false);
      }
      return;
    }
    if (this.menu) {
      if (e.key === 'Escape') {
        e.preventDefault();
        this.menu = null;
      }
      return;
    }
    if (ctrlF) {
      this.searchFocus++;
      return;
    }
    if (typing) return;
    const sel = [...this.sel];
    const ctrl = e.ctrlKey || e.metaKey;
    if (e.key === 'Delete') {
      e.preventDefault();
      if (e.shiftKey) this.confirmPurge(sel);
      else void this.recycle(sel);
    } else if (e.key === 'Enter' && sel.length === 1) {
      e.preventDefault();
      this.zoomInto(sel[0]);
    } else if (e.key === 'Backspace' || (e.altKey && e.key === 'ArrowLeft') || e.key === 'BrowserBack') {
      e.preventDefault();
      this.zoomOut();
    } else if (e.key === 'Escape') {
      this.sel.clear();
      this.filter = null;
      this.hideToast();
      void this.refreshSel();
      void this.refreshDetails();
      this.engine?.kick();
    } else if (e.key.startsWith('Arrow') && !e.altKey) {
      e.preventDefault();
      const next = this.engine?.neighbor(sel[sel.length - 1], e.key as 'ArrowLeft', selectable);
      if (next) {
        this.selectOnly(next.id);
        void this.refreshSel();
        void this.refreshDetails();
        this.engine?.kick();
      }
    } else if (ctrl && e.key.toLowerCase() === 'z') {
      e.preventDefault();
      void this.undo();
    } else if (ctrl && e.key.toLowerCase() === 'c' && sel.length) {
      e.preventDefault();
      void this.copyPath(sel);
    } else if (e.key === 'F10' && e.shiftKey) {
      // Explorer's shortcut for its full menu; always taken, so the WebView opens no menu of its own
      e.preventDefault();
      const last = sel[sel.length - 1];
      const at = last != null ? this.anchorOf(last) : null;
      if (at) this.openShellMenu(at.x, at.y, last);
    } else if (e.key === 'F5') {
      e.preventDefault();
      void this.rescan();
    } else if (ctrl && e.shiftKey && e.key.toLowerCase() === 'f') {
      e.preventDefault();
      this.toggleHud();
    }
  }

  get scanText(): string {
    const s = this.scan;
    if (!s) return '';
    if (s.running) return t('scan.running', { pct: fmtNum(s.used ? Math.min(100, Math.round((s.scanned / s.used) * 100)) : 0), files: tn('files', s.files) });
    return t('scan.done', { files: tn('files', s.files), folders: tn('folders', s.dirs), time: fmtSecs(s.elapsedMs) });
  }
}

export const app = new App();
