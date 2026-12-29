//! C ABI for the native shell. The full tree and layout caches stay in Rust.
//! Calls run on the shell's serial worker queue except cancellation, search clear and release.
#![cfg(target_os = "macos")]
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    ffi::OsStr,
    os::unix::{ffi::OsStrExt, fs::MetadataExt},
    path::Path,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering::Relaxed},
    },
    time::Instant,
};
use tessera_core::{
    NodeFlags, NodeId, SharedTree, Tree, age,
    layout::{self, LayoutEngine, LayoutRequest, RootExtras, SizeFit, SizeMode},
    scan::{
        self, ScanOptions, ScanProgress,
        darwin::{DATE_LIMIT, DateScope},
    },
    search::{self, Hits, Query},
    totals::TotalsCache,
    wtf8,
};

struct Session {
    tree: SharedTree,
    progress: ScanProgress,
    done: AtomicBool,
    rev: AtomicU32,
    elapsed: AtomicU64,
    error: Mutex<Option<String>>,
    previous: Mutex<Vec<u8>>,
    engine: Mutex<LayoutEngine>,
    totals: Mutex<TotalsCache>,
    search_seq: AtomicU32,
    items_seq: AtomicU64,
    search: Mutex<Option<Arc<SearchSnapshot>>>,
    order: Mutex<Option<PageOrder>>,
    started: Instant,
}
impl Session {
    fn new(tree: Tree) -> Self {
        Self {
            tree: tree.into_shared(),
            progress: ScanProgress::new(),
            done: AtomicBool::new(false),
            rev: AtomicU32::new(0),
            elapsed: AtomicU64::new(0),
            previous: Mutex::new(Vec::new()),
            error: Mutex::new(None),
            engine: Mutex::new(LayoutEngine::new()),
            totals: Mutex::new(TotalsCache::new()),
            search_seq: AtomicU32::new(0),
            items_seq: AtomicU64::new(0),
            search: Mutex::new(None),
            order: Mutex::new(None),
            started: Instant::now(),
        }
    }
}

struct Handle(Arc<Session>);
#[repr(C)]
pub struct Buffer {
    pub ptr: *mut u8,
    pub len: usize,
}
impl Buffer {
    fn new(bytes: Vec<u8>) -> Self {
        let boxed = bytes.into_boxed_slice();
        let len = boxed.len();
        Self {
            ptr: Box::into_raw(boxed).cast(),
            len,
        }
    }
    fn json(value: Value) -> Self {
        Self::new(serde_json::to_vec(&value).unwrap_or_default())
    }
}
unsafe fn session<'a>(handle: *const Handle) -> Option<&'a Session> {
    unsafe { handle.as_ref().map(|h| h.0.as_ref()) }
}
unsafe fn bytes<'a>(p: *const u8, n: usize) -> &'a [u8] {
    if p.is_null() || n == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(p, n) }
    }
}
fn mode(logical: bool) -> SizeMode {
    if logical {
        SizeMode::Logical
    } else {
        SizeMode::Disk
    }
}

/// # Safety
/// `path` points to `len` readable bytes for the duration of this call. The returned handle has one owner.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_create(
    path: *const u8,
    len: usize,
    threads: u32,
) -> *mut std::ffi::c_void {
    let path = Path::new(OsStr::from_bytes(unsafe { bytes(path, len) })).to_path_buf();
    let s = Arc::new(Session::new(Tree::for_path(&path)));
    let worker = s.clone();
    if let Err(error) = std::thread::Builder::new()
        .name("tessera-scan".into())
        .spawn(move || {
            if let Err(e) = scan::scan(
                &path,
                &ScanOptions {
                    threads: threads as usize,
                    ..Default::default()
                },
                &worker.tree,
                &worker.progress,
            ) {
                *worker.error.lock().unwrap_or_else(|e| e.into_inner()) =
                    Some(if matches!(e, tessera_core::Error::Cancelled) {
                        "cancelled".into()
                    } else {
                        e.to_string()
                    });
            }
            worker
                .elapsed
                .store(worker.started.elapsed().as_millis() as u64, Relaxed);
            worker.rev.fetch_add(1, Relaxed);
            worker
                .done
                .store(true, std::sync::atomic::Ordering::Release);
        })
    {
        *s.error.lock().unwrap_or_else(|e| e.into_inner()) = Some(error.to_string());
        s.done.store(true, Relaxed);
    }
    Box::into_raw(Box::new(Handle(s))).cast()
}

/// # Safety
/// `h` is null or a live handle returned by `ts_create`, not concurrently released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_cancel(h: *const std::ffi::c_void) {
    if let Some(s) = unsafe { session(h.cast()) } {
        s.progress.cancel();
        s.items_seq.fetch_add(1, Relaxed);
        s.clear_search();
    }
}
/// # Safety
/// `h` is null or an owned handle from `ts_create`; no call may use it after release.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_release(h: *mut std::ffi::c_void) {
    if !h.is_null() {
        let h = unsafe { Box::from_raw(h.cast::<Handle>()) };
        h.0.progress.cancel();
    }
}
/// # Safety
/// `buf` was returned by this ABI and has not already been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_free(buf: Buffer) {
    if !buf.ptr.is_null() {
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(buf.ptr, buf.len)) });
    }
}

/// # Safety
/// `h` is null or a live handle returned by `ts_create`, not concurrently released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_status(h: *const std::ffi::c_void) -> Buffer {
    let Some(s) = (unsafe { session(h.cast()) }) else {
        return Buffer::json(json!({"error":"closed"}));
    };
    let _policy = scan::darwin::NoMaterialize::new().ok();
    let p = s.progress.snapshot();
    let path = s
        .tree
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .path(NodeId::ROOT);
    let volume = if _policy.is_some() {
        scan::volume_info(&path).ok()
    } else {
        None
    };
    let t = s.tree.read().unwrap_or_else(|e| e.into_inner());
    let n = t.node(NodeId::ROOT);
    let done = s.done.load(std::sync::atomic::Ordering::Acquire);
    let totals = if done {
        Some(
            s.totals
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get(&t, NodeId::ROOT),
        )
    } else {
        None
    };
    Buffer::json(
        json!({ "files":totals.map_or(p.files,|v|v.files), "dirs":totals.map_or(p.dirs,|v|v.dirs), "scanned":n.size(), "logical":n.logical(),
        "errors":p.inaccessible, "nodes":t.len(), "treeBytes":if done { t.memory().total() } else { 0 }, "elapsedMs":if done { s.elapsed.load(Relaxed) } else { s.started.elapsed().as_millis() as u64 },
        "done":done, "rev":s.rev.load(Relaxed),
        "error":*s.error.lock().unwrap_or_else(|e| e.into_inner()),
        "capacity":volume.as_ref().map_or(0,|v|v.total_bytes), "free":volume.as_ref().map_or(0,|v|v.free_bytes) }),
    )
}
/// # Safety
/// `h` is null or a live handle returned by `ts_create`, not concurrently released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_layout(
    h: *const std::ffi::c_void,
    view: u32,
    width: f32,
    height: f32,
    logical: bool,
    force: bool,
) -> Buffer {
    unsafe {
        ts_layout_map(
            h,
            view,
            width,
            height,
            logical,
            force,
            std::ptr::null(),
            0,
            false,
            std::ptr::null(),
        )
    }
}

/// Map layout with optional group drill-down and measured folder labels.
/// An empty level still uses the core's group-area cap, unlike a plain view.
///
/// # Safety
/// `h` is null or a live session handle, not concurrently released. Non-null
/// `hide` and `fit` must be readable for `count` u32s and ten f32s respectively
/// for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_layout_map(
    h: *const std::ffi::c_void,
    view: u32,
    width: f32,
    height: f32,
    logical: bool,
    force: bool,
    hide: *const u32,
    count: usize,
    in_level: bool,
    fit: *const f32,
) -> Buffer {
    let Some(s) = (unsafe { session(h.cast()) }) else {
        return Buffer::new(vec![]);
    };
    if !width.is_finite()
        || !height.is_finite()
        || width <= 0.
        || height <= 0.
        || width > 16384.
        || height > 16384.
        || count > 100_000
        || (count > 0 && (!in_level || hide.is_null()))
    {
        return Buffer::new(vec![]);
    }
    let hidden = if count == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(hide, count) }
    };
    // Only live children of this view are considered by layout_level.
    // IDs that moved or vanished during a live refresh are harmless.
    if hidden.first() == Some(&0)
        || hidden
            .last()
            .is_some_and(|&id| id >= layout::ids::GROUP_BIT)
        || !hidden.is_sorted_by(|a, b| a < b)
    {
        return Buffer::new(vec![]);
    }
    let mut req = LayoutRequest::new(NodeId(view), width, height);
    req.size_mode = mode(logical);
    if let Some(metrics) = unsafe { fit.cast::<[f32; 10]>().as_ref() } {
        let [digit, dot, space, bytes, kb, mb, gb, tb, inset, height] = *metrics;
        if digit <= 0.0 || height <= 0.0 || !metrics.iter().all(|v| (0.0..=512.0).contains(v)) {
            return Buffer::new(vec![]);
        }
        // Match fluentLayout in app/src/lib/treemap/motion.ts. All other
        // defaults are shared by the classic and band folder styles.
        req.style.pad = 5.0;
        req.style.header = 24.0;
        req.style.min_height = 33.0;
        req.style.size_fit = Some(SizeFit {
            digit,
            dot,
            space,
            units: [bytes, kb, mb, gb, tb],
            inset,
            height,
        });
    }
    let t = s.tree.read().unwrap_or_else(|e| e.into_inner());
    let current = s.active_search();
    let hits = current
        .as_ref()
        .filter(|r| r.hits.mode == req.size_mode)
        .map(|r| &r.hits);
    let data = s
        .engine
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .layout_level(
            &t,
            &req,
            in_level.then_some(hidden),
            RootExtras::default(),
            s.rev.load(Relaxed),
            hits,
        );
    drop(t);
    let mut previous = s.previous.lock().unwrap_or_else(|e| e.into_inner());
    if !force && layout::same_picture(&previous, &data, 0.5) {
        return Buffer::new(vec![]);
    }
    previous.clear();
    previous.extend_from_slice(&data);
    Buffer::new(data)
}
/// # Safety
/// `h` is null or a live handle returned by `ts_create`, not concurrently released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_tile_name(h: *const std::ffi::c_void, id: u32) -> Buffer {
    let Some(s) = (unsafe { session(h.cast()) }) else {
        return Buffer::new(Vec::new());
    };
    let t = s.tree.read().unwrap_or_else(|e| e.into_inner());
    let id = NodeId(id);
    if id.index() >= t.len() || t.is_deleted(id) {
        return Buffer::new(Vec::new());
    }
    Buffer::new(t.name_lossy(id).into_bytes())
}

struct SearchSnapshot {
    hits: Hits,
    ids: Vec<NodeId>,
    rev: u32,
}

impl Session {
    // Neither mutex is held while scanning, ranking or probing file metadata.
    // Main-thread cancellation can also invalidate a result about to publish.
    fn clear_search(&self) -> u32 {
        let mut slot = self.search.lock().unwrap_or_else(|e| e.into_inner());
        let id = self.search_seq.load(Relaxed).wrapping_add(1).max(1);
        self.search_seq.store(id, Relaxed);
        let previous = slot.take();
        drop(slot);
        drop(previous);
        let order = self.order.lock().unwrap_or_else(|e| e.into_inner()).take();
        drop(order);
        id
    }

    fn active_search(&self) -> Option<Arc<SearchSnapshot>> {
        self.search
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .filter(|r| r.rev == self.rev.load(Relaxed))
            .cloned()
    }

    fn publish_search(&self, result: SearchSnapshot) -> bool {
        let mut slot = self.search.lock().unwrap_or_else(|e| e.into_inner());
        if self.search_seq.load(Relaxed) != result.hits.id || self.rev.load(Relaxed) != result.rev {
            return false;
        }
        *slot = Some(Arc::new(result));
        true
    }
}

/// # Safety
/// `h` is null or a live session handle, not concurrently released.
/// A non-null `query` must point to `len` readable UTF-8 bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_search(
    h: *const std::ffi::c_void,
    query: *const u8,
    len: usize,
    logical: bool,
) -> Buffer {
    let Some(s) = (unsafe { session(h.cast()) }) else {
        return Buffer::json(json!({"id":0,"count":0,"bytes":0,"rev":0,"error":"closed"}));
    };
    let id = s.clear_search();
    let rev = s.rev.load(Relaxed);
    let failure =
        |error: &str| Buffer::json(json!({"id":0,"count":0,"bytes":0,"rev":rev,"error":error}));
    if query.is_null() && len != 0 {
        return failure("badQuery");
    }
    let Ok(text) = std::str::from_utf8(unsafe { bytes(query, len) }) else {
        return failure("badQuery");
    };
    let q = match Query::parse(text) {
        Ok(Some(q)) => q,
        Ok(None) => return Buffer::json(json!({"id":0,"count":0,"bytes":0,"rev":rev})),
        Err(search::QueryError::BadSize(word)) => {
            return Buffer::json(json!({
                "id":0,"count":0,"bytes":0,"rev":rev,"error":"badSize","word":word
            }));
        }
    };
    if !s.done.load(std::sync::atomic::Ordering::Acquire) {
        return failure("scanning");
    }
    let mut ids = Vec::new();
    let tree = s.tree.read().unwrap_or_else(|e| e.into_inner());
    let result = search::search_with_matches(
        &tree,
        &q,
        mode(logical),
        id,
        &|| s.search_seq.load(Relaxed) != id,
        |node| ids.push(node),
    );
    drop(tree);
    let Some(hits) = result else {
        return failure("staleSearch");
    };
    let (count, bytes) = (hits.count, hits.bytes);
    if !s.publish_search(SearchSnapshot { hits, ids, rev }) {
        return failure("staleSearch");
    }
    Buffer::json(json!({"id":id,"count":count,"bytes":bytes,"rev":rev}))
}

/// Can run concurrently with a search or page request.
/// # Safety
/// `h` is null or a live session handle, not concurrently released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_search_clear(h: *const std::ffi::c_void) {
    if let Some(s) = unsafe { session(h.cast()) } {
        s.clear_search();
    }
}

/// # Safety
/// `h` is null or a live session handle, not concurrently released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_age_bands(
    h: *const std::ffi::c_void,
    view: u32,
    logical: bool,
) -> Buffer {
    let Some(s) = (unsafe { session(h.cast()) }) else {
        return Buffer::json(json!([]));
    };
    let t = s.tree.read().unwrap_or_else(|e| e.into_inner());
    let dir = NodeId(view);
    if dir.index() >= t.len() || !t.node(dir).is_dir() || t.is_deleted(dir) {
        return Buffer::json(json!([]));
    }
    let totals = s
        .totals
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&t, dir);
    let bins = totals.age_bytes(mode(logical));
    let mut bands = [0u64; 6];
    bands[0] = bins[0];
    // Sum the age.ts legend bins according to the default AGE_EDGES.
    for (i, &size) in bins.iter().enumerate().skip(1) {
        let from = if i == 1 { 0 } else { age::EDGE_CHOICES[i - 2] };
        let band = 1 + [7, 30, 365, 1095].partition_point(|&edge| edge <= from);
        bands[band] += size;
    }
    Buffer::json(json!(bands))
}

/// Filter a selection against the entire tree, including items outside the loaded pages.
/// # Safety
/// `h` is null or a live handle, not concurrently released. `ids` is null or
/// uniquely writable for `count` initialized u32s for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_live_ids(
    h: *const std::ffi::c_void,
    ids: *mut u32,
    count: usize,
) -> usize {
    let Some(s) = (unsafe { session(h.cast()) }) else {
        return 0;
    };
    if ids.is_null() || count == 0 {
        return 0;
    }
    let ids = unsafe { std::slice::from_raw_parts_mut(ids, count) };
    let tree = s.tree.read().unwrap_or_else(|e| e.into_inner());
    let mut kept = 0;
    for i in 0..ids.len() {
        let id = NodeId(ids[i]);
        if id.index() < tree.len() && !tree.is_deleted(id) {
            ids[kept] = id.0;
            kept += 1;
        }
    }
    kept
}

fn modified_ms(path: &Path, identity: Option<(i32, u64)>) -> Option<i64> {
    let meta = std::fs::symlink_metadata(path).ok()?;
    if identity != Some((meta.dev() as i32, meta.ino())) {
        return None;
    }
    meta.mtime()
        .checked_mul(1_000)?
        .checked_add(meta.mtime_nsec() / 1_000_000)
}

fn details(s: &Session, id: NodeId, include_modified: bool) -> Value {
    let Ok(_policy) = scan::darwin::NoMaterialize::new() else {
        return Value::Null;
    };
    let t = s.tree.read().unwrap_or_else(|e| e.into_inner());
    if id.index() >= t.len() || t.is_deleted(id) {
        return Value::Null;
    }
    let n = t.node(id);
    let path = t.path(id);
    let name = t.name_lossy(id);
    let display = t.path_lossy(id);
    let identity = t.native_identity(id);
    let totals = if n.is_dir() {
        Some(
            s.totals
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get(&t, id),
        )
    } else {
        None
    };
    drop(t);
    let protection = scan::darwin::lock_reason(&path);
    // The packed tree stores an age band. Read the precise date on demand
    // for the inspector while the no-materialization policy is still active.
    let modified = include_modified
        .then(|| modified_ms(&path, identity))
        .flatten();
    let flags = n.flags.0 & !NodeFlags::NAME_CAT.0;
    json!({ "id":id.0, "name":name, "path":display, "pathBytes":path.as_os_str().as_bytes(),
        "disk":n.size(), "logical":n.logical(), "dir":n.is_dir(), "flags":flags,
        "modified":modified, "lockReason":protection,
        "files":totals.map_or(1,|v|v.files), "dirs":totals.map_or(0,|v|v.dirs),
        "parent":if id == NodeId::ROOT { None } else { Some(n.parent.0) }, "identity":identity.map(|(dev,ino)|json!({"device":dev,"inode":ino})) })
}
/// # Safety
/// `h` is null or a live handle returned by `ts_create`, not concurrently released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_details(h: *const std::ffi::c_void, id: u32) -> Buffer {
    Buffer::json(unsafe { session(h.cast()) }.map_or(Value::Null, |s| details(s, NodeId(id), true)))
}
/// # Safety
/// `h` is null or a live handle returned by `ts_create`, not concurrently released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_nav(h: *const std::ffi::c_void, id: u32, logical: bool) -> Buffer {
    let Some(s) = (unsafe { session(h.cast()) }) else {
        return Buffer::json(Value::Null);
    };
    let t = s.tree.read().unwrap_or_else(|e| e.into_inner());
    // Removed subtrees keep their arena slots, so a surviving parent can
    // still be found even when several levels disappeared at once.
    let id = NodeId(id);
    let view = if id.index() < t.len() {
        std::iter::once(id)
            .chain(t.ancestors(id))
            .find(|&n| t.node(n).is_dir() && !t.is_deleted(n))
            .unwrap_or(NodeId::ROOT)
    } else {
        NodeId::ROOT
    };
    let nav = layout::nav(&t, view, mode(logical));
    Buffer::json(
        json!({"up":nav.up.map(|id|id.0), "crumbs":nav.crumbs.iter().map(|(id,name)| json!({"id":id.0,"name":name})).collect::<Vec<_>>() }),
    )
}
/// # Safety
/// `h` is null or a live handle returned by `ts_create`, not concurrently released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_children(
    h: *const std::ffi::c_void,
    id: u32,
    offset: u32,
    logical: bool,
) -> Buffer {
    let Some(s) = (unsafe { session(h.cast()) }) else {
        return Buffer::json(json!([]));
    };
    let ids = {
        let t = s.tree.read().unwrap_or_else(|e| e.into_inner());
        ranked_children(&t, NodeId(id), offset as usize, 100, mode(logical)).0
    };
    Buffer::json(Value::Array(
        ids.into_iter().map(|id| details(s, id, false)).collect(),
    ))
}
fn ranked_children(
    t: &Tree,
    dir: NodeId,
    offset: usize,
    limit: usize,
    mode: SizeMode,
) -> (Vec<NodeId>, usize) {
    ranked_children_until(t, dir, offset, limit, mode, || false).unwrap_or_default()
}

fn collect_ids(
    ids: impl Iterator<Item = NodeId>,
    cancelled: &impl Fn() -> bool,
) -> Option<Vec<NodeId>> {
    let mut rows = Vec::with_capacity(ids.size_hint().0);
    for id in ids {
        if rows.len() & 255 == 0 && cancelled() {
            return None;
        }
        rows.push(id);
    }
    (!cancelled()).then_some(rows)
}

fn ranked_children_until(
    t: &Tree,
    dir: NodeId,
    offset: usize,
    limit: usize,
    mode: SizeMode,
    cancelled: impl Fn() -> bool,
) -> Option<(Vec<NodeId>, usize)> {
    if dir.index() >= t.len() || !t.node(dir).is_dir() || t.is_deleted(dir) {
        return Some((Vec::new(), 0));
    }
    let mut ids = collect_ids(t.children(dir), &cancelled)?;
    let total = ids.len();
    if offset >= total || limit == 0 {
        return Some((Vec::new(), total));
    }
    let end = offset.saturating_add(limit).min(total);
    // A total order keeps equal-sized entries on consistent pages. Cut off
    // the larger unused side first so the second partition stays small.
    let key = |&id: &NodeId| (std::cmp::Reverse(mode.of(&t.node(id))), id);
    if offset < total - end {
        ids.select_nth_unstable_by_key(end, key);
        if offset != 0 {
            ids[..end].select_nth_unstable_by_key(offset, key);
        }
    } else {
        if offset != 0 {
            ids.select_nth_unstable_by_key(offset, key);
        }
        if end < total {
            ids[offset..].select_nth_unstable_by_key(end - offset, key);
        }
    }
    if cancelled() {
        return None;
    }
    let page = &mut ids[offset..end];
    page.sort_unstable_by_key(key);
    (!cancelled()).then(|| (page.to_vec(), total))
}

#[derive(serde::Serialize)]
struct ListEntry {
    id: u32,
    name: String,
    disk: u64,
    logical: u64,
    dir: bool,
}

#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
struct ListPage {
    entries: Vec<ListEntry>,
    total: usize,
    has_more: bool,
    rev: u32,
}

fn page_failure(rev: u32, search: u32, error: &str) -> Buffer {
    Buffer::json(json!({
        "entries":[], "total":0, "hasMore":false, "rev":rev, "search":search, "error":error,
    }))
}

/// The list needs only tree data. Leave filesystem probes, paths and
/// recursive totals to the inspector and operation validation.
/// # Safety
/// `h` is null or a live handle returned by `ts_create`, not concurrently released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_list_page(
    h: *const std::ffi::c_void,
    id: u32,
    offset: u32,
    limit: u32,
    logical: bool,
) -> Buffer {
    let Some(s) = (unsafe { session(h.cast()) }) else {
        return Buffer::json(Value::Null);
    };
    // Claim the same ticket as custom sorts before waiting on a tree writer.
    let ticket = s.items_seq.fetch_add(1, Relaxed).wrapping_add(1);
    let cancelled = || s.items_seq.load(Relaxed) != ticket;
    let t = s.tree.read().unwrap_or_else(|e| e.into_inner());
    let done = s.done.load(std::sync::atomic::Ordering::Acquire);
    let rev = s.rev.load(Relaxed);
    let interrupted = || page_failure(rev, 0, "cancelled");
    let key = PageKey {
        view: NodeId(id),
        search: 0,
        rev,
        sort: u32::from(logical),
        ascending: false,
    };
    let (offset, limit) = (offset as usize, limit as usize);
    let cached = {
        let mut slot = s.order.lock().unwrap_or_else(|e| e.into_inner());
        if cancelled() {
            return interrupted();
        }
        slot.take()
    };
    let cached = cached.filter(|o| o.key == key);
    let mut save = None;
    // Share the same growing prefix as custom sorts on sequential loads.
    // Keep the two-partition path for random access: a request for the last
    // 100 rows must not sort all preceding rows. Never cache a partial scan.
    let (ids, total) = if !done
        || limit == 0
        || offset > cached.as_ref().map_or(0, |o| o.sorted)
        || key.view.index() >= t.len()
        || !t.node(key.view).is_dir()
        || t.is_deleted(key.view)
    {
        let Some(page) =
            ranked_children_until(&t, key.view, offset, limit, mode(logical), cancelled)
        else {
            return interrupted();
        };
        page
    } else {
        let Some(mut order) =
            cached.or_else(|| PageOrder::from_ids(key, t.children(key.view), &cancelled))
        else {
            return interrupted();
        };
        if cancelled() {
            return interrupted();
        }
        let total = order.len();
        let end = offset.saturating_add(limit).min(total);
        order.rank_through(&t, end);
        if cancelled() {
            return interrupted();
        }
        let OrderedRows::Ids(ids) = &order.rows else {
            unreachable!()
        };
        let page = ids[offset..end].to_vec();
        if total > limit {
            save = Some(order);
        }
        (page, total)
    };
    let has_more = offset.saturating_add(ids.len()) < total;
    let mut entries = Vec::with_capacity(ids.len());
    for id in ids {
        if cancelled() {
            return interrupted();
        }
        let n = t.node(id);
        entries.push(ListEntry {
            id: id.0,
            name: t.name_lossy(id),
            disk: n.size(),
            logical: n.logical(),
            dir: n.is_dir(),
        });
    }
    drop(t);
    if cancelled() {
        return interrupted();
    }
    let data = serde_json::to_vec(&ListPage {
        entries,
        total,
        has_more,
        rev,
    })
    .unwrap_or_default();
    if let Some(order) = save {
        let mut slot = s.order.lock().unwrap_or_else(|e| e.into_inner());
        if cancelled() {
            return interrupted();
        }
        if s.rev.load(Relaxed) == rev {
            *slot = Some(order);
        }
    }
    if cancelled() {
        return interrupted();
    }
    Buffer::new(data)
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct PageKey {
    view: NodeId,
    search: u32,
    rev: u32,
    sort: u32,
    ascending: bool,
}

// One 16-byte key per node for date sorting, including its ID. Keep unknown
// separate from the signed timestamp: dates before 1970 are valid too.
struct DatedId {
    id: NodeId,
    known: bool,
    ms: i64,
}

impl DatedId {
    fn time(&self) -> Option<i64> {
        self.known.then_some(self.ms)
    }
}

enum OrderedRows {
    Ids(Vec<NodeId>),
    Dates(Vec<DatedId>),
}

struct PageOrder {
    key: PageKey,
    rows: OrderedRows,
    sorted: usize,
    // Searches not sorted by date only stat the rows delivered to the UI.
    shown_dates: HashMap<NodeId, Option<i64>>,
}

fn directed(order: std::cmp::Ordering, ascending: bool) -> std::cmp::Ordering {
    if ascending { order } else { order.reverse() }
}

fn item_modified(tree: &Tree, id: NodeId, can_stat: bool) -> Option<i64> {
    if !can_stat {
        return None;
    }
    let identity = tree.native_identity(id)?;
    modified_ms(&tree.path(id), Some(identity))
}

// A directory date sort needs every child's timestamp. Index the rows
// temporarily by inode to avoid a path reconstruction and lstat per file.
// Unmatched entries (partial reads, hard links, replacements, missing
// attributes and oversized directories) keep the checked per-row fallback.
fn bulk_dates(tree: &Tree, dir: NodeId, rows: &mut [DatedId], cancelled: &impl Fn() -> bool) {
    let mut index = HashMap::with_capacity(rows.len().min(DATE_LIMIT));
    for (i, row) in rows.iter().take(DATE_LIMIT).enumerate() {
        if cancelled() {
            return;
        }
        if let Some((_, ino)) = tree.native_identity(row.id) {
            index.insert(ino, i);
        }
    }
    if !index.is_empty() {
        let _ = scan::darwin::visit_modified(&tree.path(dir), |name, identity, ms| {
            if cancelled() {
                return false;
            }
            if let Some(&i) = index.get(&identity.1) {
                let row = &mut rows[i];
                if tree.native_identity(row.id) == Some(identity) && tree.name(row.id) == name {
                    row.known = true;
                    row.ms = ms;
                }
            }
            true
        });
    }
}

fn rank_prefix<T>(
    rows: &mut [T],
    count: usize,
    mut compare: impl FnMut(&T, &T) -> std::cmp::Ordering,
) {
    if count < rows.len() {
        rows.select_nth_unstable_by(count, &mut compare);
    }
    rows[..count].sort_unstable_by(compare);
}

impl PageOrder {
    fn from_ids(
        key: PageKey,
        ids: impl Iterator<Item = NodeId>,
        cancelled: &impl Fn() -> bool,
    ) -> Option<Self> {
        Some(Self {
            key,
            rows: OrderedRows::Ids(collect_ids(ids, cancelled)?),
            sorted: 0,
            shown_dates: HashMap::new(),
        })
    }

    fn build(
        key: PageKey,
        tree: &Tree,
        ids: impl Iterator<Item = NodeId>,
        can_stat: bool,
        cancelled: impl Fn() -> bool,
    ) -> Option<Self> {
        if cancelled() {
            return None;
        }
        if key.sort != 3 {
            return Self::from_ids(key, ids, &cancelled);
        }
        let mut dates = Vec::with_capacity(ids.size_hint().0);
        for id in ids {
            if cancelled() {
                return None;
            }
            dates.push(DatedId {
                id,
                known: false,
                ms: 0,
            });
        }
        if can_stat {
            if key.search == 0 && dates.len() >= 256 {
                bulk_dates(tree, key.view, &mut dates, &cancelled);
            }
            for row in &mut dates {
                if cancelled() {
                    return None;
                }
                if row.known {
                    continue;
                }
                if let Some(time) = item_modified(tree, row.id, true) {
                    row.known = true;
                    row.ms = time;
                }
            }
        }
        Some(Self {
            key,
            rows: OrderedRows::Dates(dates),
            sorted: 0,
            shown_dates: HashMap::new(),
        })
    }

    fn len(&self) -> usize {
        match &self.rows {
            OrderedRows::Ids(ids) => ids.len(),
            OrderedRows::Dates(dates) => dates.len(),
        }
    }

    // Grow the ordered prefix geometrically. Compare names in two reusable
    // buffers rather than retaining a folded duplicate of the name pool.
    fn rank_through(&mut self, tree: &Tree, end: usize) {
        if end <= self.sorted {
            return;
        }
        let ascending = self.key.ascending;
        let target = end.max(self.sorted.saturating_mul(2)).min(self.len());
        let count = target - self.sorted;
        match &mut self.rows {
            OrderedRows::Dates(dates) => {
                rank_prefix(&mut dates[self.sorted..], count, |a, b| {
                    b.known
                        .cmp(&a.known)
                        .then_with(|| directed(a.ms.cmp(&b.ms), ascending))
                        .then_with(|| a.id.cmp(&b.id))
                });
            }
            OrderedRows::Ids(ids) if self.key.sort == 2 => {
                let (mut left, mut right) = (Vec::new(), Vec::new());
                rank_prefix(&mut ids[self.sorted..], count, |&a, &b| {
                    left.clear();
                    right.clear();
                    wtf8::push_folded(&mut left, &tree.name(a));
                    wtf8::push_folded(&mut right, &tree.name(b));
                    directed(left.cmp(&right), ascending).then_with(|| a.cmp(&b))
                });
            }
            OrderedRows::Ids(ids) => {
                let size = mode(self.key.sort == 1);
                rank_prefix(&mut ids[self.sorted..], count, |&a, &b| {
                    directed(
                        size.of(&tree.node(a)).cmp(&size.of(&tree.node(b))),
                        ascending,
                    )
                    .then_with(|| a.cmp(&b))
                });
            }
        }
        self.sorted = target;
    }

    fn row(&mut self, tree: &Tree, index: usize, can_stat: bool) -> (NodeId, Option<i64>) {
        match &self.rows {
            OrderedRows::Dates(rows) => (rows[index].id, rows[index].time()),
            OrderedRows::Ids(ids) => {
                let id = ids[index];
                let time = item_modified(tree, id, can_stat);
                if self.key.search != 0 {
                    self.shown_dates.insert(id, time);
                }
                (id, time)
            }
        }
    }

    // An FSEvent can update mtime without crossing a compact age bucket.
    // Check only precise times affected by this directory's refresh.
    fn dates_changed(&self, tree: &Tree, path: &Path, dates: &HashMap<NodeId, i64>) -> bool {
        if self.key.sort != 3 && self.shown_dates.is_empty() {
            return false;
        }
        let root = tree.path(NodeId::ROOT);
        let directory = path
            .strip_prefix(root)
            .ok()
            .and_then(|rel| tree.lookup_relative(rel.as_os_str().as_bytes()))
            .map(|id| {
                if tree.node(id).is_dir() {
                    id
                } else {
                    tree.node(id).parent
                }
            });
        // A sibling event with no aliases cannot affect this folder's order.
        if self.key.search == 0
            && dates.is_empty()
            && directory
                .is_some_and(|dir| dir != self.key.view && tree.node(dir).parent != self.key.view)
        {
            return false;
        }
        let Ok(_policy) = scan::darwin::NoMaterialize::new() else {
            return false;
        };
        let changed = |id: NodeId, time: Option<i64>| {
            // An alias may be outside the notified folder. At the memory
            // cap, check any missing rows individually so no alias is lost.
            if let Some(&ms) = dates.get(&id) {
                return Some(ms) != time;
            }
            (dates.len() == DATE_LIMIT
                || directory.is_none_or(|dir| dir == id || dir == tree.node(id).parent))
                && item_modified(tree, id, true) != time
        };
        match &self.rows {
            OrderedRows::Dates(rows) => rows.iter().any(|r| changed(r.id, r.time())),
            OrderedRows::Ids(_) => self
                .shown_dates
                .iter()
                .any(|(&id, &time)| changed(id, time)),
        }
    }
}

impl Session {
    fn page_dates_changed(&self, path: &Path, dates: &HashMap<NodeId, i64>) -> bool {
        // Never hold the cache mutex while reading filesystem metadata: a
        // concurrent search clear must not block on disk.
        let Some(order) = self.order.lock().unwrap_or_else(|e| e.into_inner()).take() else {
            return false;
        };
        let tree = self.tree.read().unwrap_or_else(|e| e.into_inner());
        let changed = order.dates_changed(&tree, path, dates);
        drop(tree);
        if !changed {
            let mut slot = self.order.lock().unwrap_or_else(|e| e.into_inner());
            if order.key.search == 0 || self.search_seq.load(Relaxed) == order.key.search {
                *slot = Some(order);
            }
        }
        changed
    }
}

/// Atomically invalidate a page in progress without clearing search hits.
/// # Safety
/// `h` is null or a live session handle, not concurrently released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_cancel_items(h: *const std::ffi::c_void) {
    if let Some(s) = unsafe { session(h.cast()) } {
        s.items_seq.fetch_add(1, Relaxed);
    }
}

#[derive(serde::Serialize)]
struct ItemRow {
    #[serde(flatten)]
    item: ListEntry,
    parent: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    path: Option<String>,
    flags: u16,
    age: u8,
    modified: Option<i64>,
}

#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
struct ItemPage {
    entries: Vec<ItemRow>,
    total: usize,
    has_more: bool,
    rev: u32,
    search: u32,
}

/// One cached order per session. A positive search ID selects the global
/// search snapshot independently of the currently displayed map folder.
/// # Safety
/// `h` is null or a live session handle, not concurrently released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_items_page(
    h: *const std::ffi::c_void,
    view: u32,
    search: u32,
    offset: u32,
    limit: u32,
    sort: u32,
    ascending: bool,
) -> Buffer {
    let session = unsafe { session(h.cast()) };
    let rev = session.map_or(0, |s| s.rev.load(Relaxed));
    let failure = |error: &str| page_failure(rev, search, error);
    let Some(s) = session else {
        return failure("closed");
    };
    let ticket = s.items_seq.fetch_add(1, Relaxed).wrapping_add(1);
    if sort > 3 {
        return failure("badSort");
    }
    let view = if search == 0 {
        NodeId(view)
    } else {
        NodeId::ROOT
    };
    let key = PageKey {
        view,
        search,
        rev,
        sort,
        ascending,
    };
    let active = if search == 0 {
        None
    } else {
        let Some(current) = s.active_search().filter(|r| r.hits.id == search) else {
            return failure("staleSearch");
        };
        Some(current)
    };
    let stale = || search != 0 && s.search_seq.load(Relaxed) != search;
    let cancelled = || s.items_seq.load(Relaxed) != ticket || stale();
    let interrupted = || failure(if stale() { "staleSearch" } else { "cancelled" });
    let policy = (sort == 3 || search != 0)
        .then(scan::darwin::NoMaterialize::new)
        .and_then(Result::ok);
    let tree = s.tree.read().unwrap_or_else(|e| e.into_inner());
    if view.index() >= tree.len() || !tree.node(view).is_dir() || tree.is_deleted(view) {
        return failure("invalidView");
    }
    let cached = s.order.lock().unwrap_or_else(|e| e.into_inner()).take();
    let mut order = match cached.filter(|o| o.key == key) {
        Some(order) => order,
        None => {
            let fresh = match active.as_deref() {
                Some(snapshot) => PageOrder::build(
                    key,
                    &tree,
                    snapshot.ids.iter().copied(),
                    policy.is_some(),
                    cancelled,
                ),
                None => {
                    PageOrder::build(key, &tree, tree.children(view), policy.is_some(), cancelled)
                }
            };
            let Some(order) = fresh else {
                return interrupted();
            };
            order
        }
    };
    if cancelled() {
        return interrupted();
    }
    let total = order.len();
    let start = (offset as usize).min(total);
    let end = start.saturating_add(limit as usize).min(total);
    let mut entries = Vec::with_capacity(end - start);
    if start < end {
        order.rank_through(&tree, end);
        for index in start..end {
            if cancelled() {
                return interrupted();
            }
            let (id, modified) = order.row(&tree, index, policy.is_some());
            let n = tree.node(id);
            entries.push(ItemRow {
                item: ListEntry {
                    id: id.0,
                    name: tree.name_lossy(id),
                    disk: n.size(),
                    logical: n.logical(),
                    dir: n.is_dir(),
                },
                parent: n.parent.0,
                path: (search != 0).then(|| tree.path_lossy(id)),
                flags: n.flags.0 & !NodeFlags::NAME_CAT.0,
                age: tree.age(id),
                modified,
            });
        }
    }
    drop(tree);
    if s.done.load(std::sync::atomic::Ordering::Acquire) && s.rev.load(Relaxed) == rev {
        let mut slot = s.order.lock().unwrap_or_else(|e| e.into_inner());
        if cancelled() {
            return interrupted();
        }
        *slot = Some(order);
    }
    let data = serde_json::to_vec(&ItemPage {
        entries,
        total,
        has_more: end < total,
        rev,
        search,
    })
    .unwrap_or_default();
    if cancelled() {
        return interrupted();
    }
    Buffer::new(data)
}

/// # Safety
/// `h` is a live session and `path` points to `len` readable filesystem bytes during this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_refresh(
    h: *const std::ffi::c_void,
    path: *const u8,
    len: usize,
) -> Buffer {
    let Some(s) = (unsafe { session(h.cast()) }) else {
        return Buffer::json(json!({"error":"closed"}));
    };
    if !s.done.load(std::sync::atomic::Ordering::Acquire) {
        return Buffer::json(json!({"error":"scanning"}));
    }
    let path = Path::new(OsStr::from_bytes(unsafe { bytes(path, len) }));
    let dates_for = s
        .order
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .as_ref()
        .filter(|o| o.key.sort == 3 || !o.shown_dates.is_empty())
        .map(|o| {
            if o.key.search == 0 {
                DateScope::Directory(o.key.view)
            } else {
                DateScope::Search
            }
        });
    match scan::darwin::refresh_with_dates(&s.tree, path, dates_for) {
        Ok((changed, dates)) => {
            // The compact tree may keep the same age byte after an mtime
            // change. A page displaying exact dates still needs a fresh read.
            let changed = changed || s.page_dates_changed(path, &dates);
            if changed {
                s.rev.fetch_add(1, Relaxed);
                s.clear_search();
            }
            Buffer::json(json!({"changed":changed,"rev":s.rev.load(Relaxed)}))
        }
        Err(e) => Buffer::json(json!({"error":e.to_string()})),
    }
}
/// Revalidate the identity recorded during enumeration, outside the tree lock.
/// # Safety
/// `h` is null or a live handle returned by `ts_create`, not concurrently released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_validate(h: *const std::ffi::c_void, id: u32) -> Buffer {
    let Some(s) = (unsafe { session(h.cast()) }) else {
        return Buffer::json(json!({"error":"closed"}));
    };
    if !s.done.load(std::sync::atomic::Ordering::Acquire) {
        return Buffer::json(json!({"error":"scanning"}));
    }
    let Ok(_policy) = scan::darwin::NoMaterialize::new() else {
        return Buffer::json(json!({"error":"staleTarget"}));
    };
    let value = details(s, NodeId(id), false);
    let Some(bytes) = value["pathBytes"].as_array() else {
        return Buffer::json(json!({"error":"staleTarget"}));
    };
    if !value["lockReason"].is_null() {
        return Buffer::json(json!({"error":value["lockReason"]}));
    }
    let path_bytes = bytes
        .iter()
        .filter_map(|v| v.as_u64().map(|x| x as u8))
        .collect::<Vec<_>>();
    let path = Path::new(OsStr::from_bytes(&path_bytes));
    let check = std::fs::symlink_metadata(path);
    match check {
        Ok(meta)
            if value["identity"]["device"].as_i64() == Some(meta.dev() as i32 as i64)
                && value["identity"]["inode"].as_u64() == Some(meta.ino()) =>
        {
            Buffer::json(value)
        }
        _ => Buffer::json(json!({"error":"staleTarget"})),
    }
}

/// # Safety
/// `path` has `len` readable bytes. `callback` and its context must remain valid until `ts_watch_release` completes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_watch_create(
    path: *const u8,
    len: usize,
    callback: unsafe extern "C" fn(*const u8, usize, u32, *mut std::ffi::c_void),
    context: *mut std::ffi::c_void,
) -> *mut std::ffi::c_void {
    let logical_root = Path::new(OsStr::from_bytes(unsafe { bytes(path, len) })).to_path_buf();
    let Ok(root) = std::fs::canonicalize(&logical_root) else {
        return std::ptr::null_mut();
    };
    let physical_root = root.clone();
    let context = context as usize;
    match tessera_core::watch::darwin::Stream::new(&root, move |path, flags| {
        let logical_path;
        let path = if physical_root != logical_root {
            match path.strip_prefix(&physical_root) {
                Ok(relative) => {
                    logical_path = logical_root.join(relative);
                    &logical_path
                }
                Err(_) => path,
            }
        } else {
            path
        };
        let bytes = path.as_os_str().as_bytes();
        unsafe {
            callback(
                bytes.as_ptr(),
                bytes.len(),
                flags,
                context as *mut std::ffi::c_void,
            )
        }
    }) {
        Ok(stream) => Box::into_raw(Box::new(stream)).cast(),
        Err(_) => std::ptr::null_mut(),
    }
}
/// # Safety
/// `stream` is null or a live owned stream. Do not call this from its event callback.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_watch_release(stream: *mut std::ffi::c_void) {
    if !stream.is_null() {
        drop(unsafe { Box::from_raw(stream.cast::<tessera_core::watch::darwin::Stream>()) })
    }
}

/// # Safety
/// `h` is null or a live session handle, not concurrently released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ts_categories(
    h: *const std::ffi::c_void,
    id: u32,
    logical: bool,
) -> Buffer {
    let Some(s) = (unsafe { session(h.cast()) }) else {
        return Buffer::json(json!([]));
    };
    let t = s.tree.read().unwrap_or_else(|e| e.into_inner());
    let id = NodeId(id);
    if id.index() >= t.len() || t.is_deleted(id) {
        return Buffer::json(json!([]));
    }
    let total = s
        .totals
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&t, id);
    let mut categories = total
        .bytes(mode(logical))
        .iter()
        .copied()
        .enumerate()
        .filter(|&(_, bytes)| bytes > 0)
        .collect::<Vec<_>>();
    categories.sort_unstable_by_key(|&(_, bytes)| std::cmp::Reverse(bytes));
    Buffer::json(Value::Array(
        categories
            .into_iter()
            .map(|(id, bytes)| json!({"id":id,"bytes":bytes}))
            .collect(),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    const FIT: [f32; 10] = [7., 3., 3., 30., 14., 17., 15., 13., 16., 45.];

    fn unpack_layout(buf: Buffer) -> Option<layout::Decoded> {
        let decoded = (buf.len != 0)
            .then(|| layout::decode(unsafe { std::slice::from_raw_parts(buf.ptr, buf.len) }));
        unsafe { ts_free(buf) };
        decoded.map(Result::unwrap)
    }

    fn map(
        handle: &Handle,
        view: NodeId,
        logical: bool,
        force: bool,
        level: Option<&[u32]>,
        fit: Option<&[f32; 10]>,
    ) -> Option<layout::Decoded> {
        let ids = level.unwrap_or_default();
        let hide = if ids.is_empty() {
            std::ptr::null()
        } else {
            ids.as_ptr()
        };
        unpack_layout(unsafe {
            ts_layout_map(
                std::ptr::from_ref(handle).cast(),
                view.0,
                800.,
                600.,
                logical,
                force,
                hide,
                ids.len(),
                level.is_some(),
                fit.map_or(std::ptr::null(), |f| f.as_ptr()),
            )
        })
    }

    #[test]
    fn empty_and_nested_levels_reveal_every_group_member_once() {
        let mut tree = Tree::new(b"root");
        let dir = tree.add_child(NodeId::ROOT, b"photos", 0, 0, NodeFlags::DIR);
        let ids: Vec<_> = (0..1300)
            .map(|_| {
                tree.add_child(dir, b"shot.png", 4096, 4096, NodeFlags::NONE)
                    .0
            })
            .collect();
        let handle = Handle(Arc::new(Session::new(tree)));
        let plain = map(&handle, dir, false, true, None, Some(&FIT)).unwrap();
        assert_eq!(plain.records.len(), 1);
        assert_eq!(plain.records[0].kind, layout::kind::GROUP);
        assert_eq!(plain.records[0].count as usize, ids.len());

        // The first level has an explicitly empty hide list. Each subsequent
        // level hides the union of top-level IDs from every previous one.
        let mut hidden = Vec::new();
        let mut depth = 0;
        while hidden.len() < ids.len() {
            let page = map(&handle, dir, false, false, Some(&hidden), Some(&FIT)).unwrap();
            assert_eq!(page.view, dir.0);
            let before = hidden.len();
            let mut remaining = 0;
            for r in page.records {
                if r.kind == layout::kind::GROUP {
                    assert_eq!(r.target, dir.0);
                    remaining = r.count as usize;
                } else {
                    assert_eq!(r.kind, layout::kind::FILE);
                    hidden.push(r.id);
                }
            }
            assert!(hidden.len() > before);
            hidden.sort_unstable();
            assert!(hidden.is_sorted_by(|a, b| a < b));
            assert_eq!(hidden.len() + remaining, ids.len());
            depth += 1;
        }
        assert!(depth >= 2);
        assert_eq!(hidden, ids);
        let empty = map(&handle, dir, false, true, Some(&hidden), Some(&FIT)).unwrap();
        assert!(empty.records.is_empty());
    }

    #[test]
    fn band_measures_the_displayed_unit_and_preserves_the_classic_api() {
        let mut tree = Tree::new(b"root");
        let root = NodeId::ROOT;
        for _ in 0..24 {
            let d = tree.add_child(root, b"folder", 0, 0, NodeFlags::DIR);
            for _ in 0..2 {
                tree.add_child(d, b"data", 768 << 10, 768 << 20, NodeFlags::NONE);
            }
        }
        let handle = Handle(Arc::new(Session::new(tree)));
        let old = unpack_layout(unsafe {
            ts_layout(
                std::ptr::from_ref(&handle).cast(),
                root.0,
                800.,
                600.,
                false,
                true,
            )
        })
        .unwrap();
        assert!(old.records.iter().any(|r| r.header == 21));
        assert!(map(&handle, root, false, false, None, None).is_none());
        assert_eq!(map(&handle, root, false, true, None, None).unwrap(), old);

        let band = map(&handle, root, false, false, None, Some(&FIT)).unwrap();
        assert!(band.records.iter().any(|r| r.header == 24));
        assert!(map(&handle, root, false, false, None, Some(&FIT)).is_none());
        let mut wide = FIT;
        wide[5] = 400.; // Only the MB unit changes. Logical sizes use GB.
        let disk = map(&handle, root, false, false, None, Some(&wide)).unwrap();
        let logical = map(&handle, root, true, false, None, Some(&wide)).unwrap();
        let folders = |page: &layout::Decoded| {
            page.records
                .iter()
                .filter(|r| matches!(r.kind, layout::kind::DIR | layout::kind::DIR_LEAF))
                .count()
        };
        assert!(folders(&disk) < folders(&band));
        assert_eq!(folders(&logical), folders(&band));
    }

    #[test]
    fn rejects_malformed_inputs_without_poisoning_the_last_picture() {
        let mut tree = Tree::new(b"root");
        let root = NodeId::ROOT;
        let gone = tree.add_child(root, b"gone", 1, 1, NodeFlags::NONE);
        assert!(tree.mark_deleted(gone));
        let live = tree.add_child(root, b"live", 1, 1, NodeFlags::NONE);
        let handle = Handle(Arc::new(Session::new(tree)));
        let level = map(&handle, root, false, true, Some(&[gone.0, 999]), Some(&FIT)).unwrap();
        assert_eq!(level.records.len(), 1);
        assert_eq!(level.records[0].id, live.0);

        for invalid in [&[0][..], &[1, 1], &[2, 1], &[layout::ids::GROUP_BIT]] {
            assert!(map(&handle, root, false, true, Some(invalid), None).is_none());
        }
        let oversized: Vec<_> = (1..=100_001).collect();
        assert!(map(&handle, root, false, true, Some(&oversized), None).is_none());
        for (index, value) in [
            (0, 0.),
            (1, -1.),
            (4, f32::NAN),
            (7, f32::INFINITY),
            (8, 513.),
            (9, 0.),
        ] {
            let mut bad = FIT;
            bad[index] = value;
            assert!(map(&handle, root, false, true, None, Some(&bad)).is_none());
        }
        let missing = unsafe {
            ts_layout_map(
                std::ptr::from_ref(&handle).cast(),
                root.0,
                800.,
                600.,
                false,
                true,
                std::ptr::null(),
                1,
                true,
                std::ptr::null(),
            )
        };
        assert!(unpack_layout(missing).is_none());
        assert!(map(&handle, root, false, false, Some(&[]), Some(&FIT)).is_none());
    }

    fn read_json(buf: Buffer) -> Value {
        let decoded =
            serde_json::from_slice(unsafe { std::slice::from_raw_parts(buf.ptr, buf.len) });
        unsafe { ts_free(buf) };
        decoded.unwrap()
    }

    fn ready(tree: Tree) -> Handle {
        let handle = Handle(Arc::new(Session::new(tree)));
        handle.0.done.store(true, Relaxed);
        handle
    }

    impl Handle {
        fn raw(&self) -> *const std::ffi::c_void {
            std::ptr::from_ref(self).cast()
        }

        fn query(&self, text: &str, logical: bool) -> Value {
            read_json(unsafe { ts_search(self.raw(), text.as_ptr(), text.len(), logical) })
        }

        fn page(&self, search: u32, offset: u32, limit: u32, sort: u32, ascending: bool) -> Value {
            read_json(unsafe {
                ts_items_page(self.raw(), 0, search, offset, limit, sort, ascending)
            })
        }
    }

    fn row_ids(page: &Value) -> Vec<u32> {
        page["entries"]
            .as_array()
            .unwrap()
            .iter()
            .map(|row| row["id"].as_u64().unwrap() as u32)
            .collect()
    }

    #[test]
    fn search_pages_count_own_matches_not_every_fully_highlighted_node() {
        let mut t = Tree::new(b"root");
        let selected = t.add_child(NodeId::ROOT, b"Package", 0, 0, NodeFlags::DIR);
        t.add_child(selected, b"package.txt", 6, 60, NodeFlags::NONE);
        let other = t.add_child(NodeId::ROOT, b"other", 0, 0, NodeFlags::DIR);
        let own = t.add_child(other, b"PACKAGE.txt", 5, 50, NodeFlags::NONE);
        let empty = t.add_child(other, b"package.empty", 0, 0, NodeFlags::NONE);
        let deleted = t.add_child(other, b"package.old", 10, 100, NodeFlags::NONE);
        t.mark_deleted(deleted);
        t.add_child(NodeId::ROOT, b"unrelated", 20, 200, NodeFlags::NONE);
        let h = ready(t);
        let result = h.query("package", false);
        let id = result["id"].as_u64().unwrap() as u32;
        assert_ne!(id, 0);
        assert_eq!(result["count"], 3);
        assert_eq!(result["bytes"], 11);
        let page = h.page(id, 0, 100, 0, false);
        assert_eq!(row_ids(&page), [selected.0, own.0, empty.0]);
        assert_eq!(page["entries"][1]["parent"], other.0);
        assert!(
            page["entries"][1]["path"]
                .as_str()
                .unwrap()
                .ends_with("PACKAGE.txt")
        );
        let picture = map(&h, NodeId::ROOT, false, true, None, None).unwrap();
        assert_eq!(picture.search, id);
        assert!(
            picture
                .records
                .iter()
                .any(|r| r.id == other.0 && r.hit == 255)
        );
        assert!(picture.records.iter().any(|r| r.hit == 0));
        assert_eq!(
            map(&h, NodeId::ROOT, true, true, None, None)
                .unwrap()
                .search,
            0
        );
        let none = h.query(".absent", false);
        let next = none["id"].as_u64().unwrap() as u32;
        assert_ne!(id, next);
        assert_ne!(next, 0);
        assert_eq!(none["count"], 0);
        assert_eq!(h.page(next, 0, 100, 0, false)["total"], 0);
        assert_eq!(h.page(id, 0, 100, 0, false)["error"], "staleSearch");
        assert_eq!(h.query("  ", false)["id"], 0);
        assert_eq!(
            map(&h, NodeId::ROOT, false, false, None, None)
                .unwrap()
                .search,
            0
        );
    }

    #[test]
    fn query_uses_core_units_and_default_age_bands() {
        let mut t = Tree::new(b"root");
        let dir = t.add_child(NodeId::ROOT, b"archive", 0, 0, NodeFlags::DIR);
        for (i, days) in [0u64, 2, 15, 90, 600, 1800].into_iter().enumerate() {
            let id = t.add_child(
                dir,
                b"sample.ZIP",
                1 << i,
                (100 + i as u64 * 100) << 20,
                NodeFlags::NONE,
            );
            if days != 0 {
                assert!(t.set_modified(id, age::now_filetime() - days * 864_000_000_000));
            }
        }
        let h = ready(t);
        assert_eq!(
            read_json(unsafe { ts_age_bands(h.raw(), dir.0, false) }),
            json!([1, 2, 4, 8, 16, 32])
        );
        assert_eq!(
            read_json(unsafe { ts_age_bands(h.raw(), 0, true) }),
            json!([
                100 << 20,
                200 << 20,
                300 << 20,
                400 << 20,
                500 << 20,
                600 << 20
            ])
        );
        assert_eq!(h.query(".zip >500MB", false)["count"], 0);
        assert_eq!(h.query("*.zip >500MB", true)["count"], 1);
        assert_eq!(h.query(">6mo", true)["count"], 2);
        assert_eq!(h.query(".zip >6个月", true)["count"], 2);
        let bad = h.query(">5wrong", true);
        assert_eq!(bad["error"], "badSize");
        assert_eq!(bad["word"], ">5wrong");
        assert_eq!(
            map(&h, NodeId::ROOT, true, true, None, None)
                .unwrap()
                .search,
            0
        );
    }

    #[test]
    fn sorted_pages_keep_one_order_across_ties_and_incremental_ranking() {
        let mut t = Tree::new(b"root");
        let mut all = Vec::new();
        for i in 0..10_003u64 {
            let name = format!("{}-{}.zip", if i % 2 == 0 { "Ab" } else { "aB" }, i % 31);
            let id = t.add_child(
                NodeId::ROOT,
                name.as_bytes(),
                i % 7,
                i % 17,
                NodeFlags::NONE,
            );
            all.push((id.0, i % 7, i % 17, name.to_uppercase()));
        }
        let h = ready(t);
        for search in [0, h.query(".zip", false)["id"].as_u64().unwrap() as u32] {
            for sort in 0..=3 {
                for ascending in [false, true] {
                    all.sort_unstable_by(|a, b| {
                        let cmp = match sort {
                            0 => a.1.cmp(&b.1),
                            1 => a.2.cmp(&b.2),
                            2 => a.3.cmp(&b.3),
                            _ => std::cmp::Ordering::Equal, // No native timestamps on an in-memory tree.
                        };
                        (if ascending { cmp } else { cmp.reverse() }).then_with(|| a.0.cmp(&b.0))
                    });
                    let mut allocation = None;
                    for offset in [0, 100, 200, 5000, 10000, 9999, 0, 10003] {
                        let page = h.page(search, offset, 100, sort, ascending);
                        let expected: Vec<_> = all
                            .iter()
                            .skip(offset as usize)
                            .take(100)
                            .map(|v| v.0)
                            .collect();
                        assert_eq!(page["total"], all.len());
                        assert_eq!(page["hasMore"], offset + 100 < all.len() as u32);
                        assert_eq!(row_ids(&page), expected);
                        let cached = h.0.order.lock().unwrap();
                        let order = cached.as_ref().unwrap();
                        let ptr = match &order.rows {
                            OrderedRows::Ids(rows) => rows.as_ptr().cast::<u8>(),
                            OrderedRows::Dates(rows) => rows.as_ptr().cast::<u8>(),
                        };
                        assert_eq!(*allocation.get_or_insert(ptr), ptr);
                        if offset == 200 {
                            assert_eq!(order.sorted, 400);
                        }
                    }
                }
            }
        }
        assert_eq!(h.page(0, 0, 5, 99, false)["error"], "badSort");
    }

    #[test]
    fn cancelled_default_page_keeps_previous_order_and_allows_retry() {
        let mut tree = Tree::new(b"root");
        for i in 0..1_003 {
            tree.add_child(NodeId::ROOT, b"item", i % 29, i % 41, NodeFlags::NONE);
        }
        let h = ready(tree);
        let page = |offset| read_json(unsafe { ts_list_page(h.raw(), 0, offset, 100, false) });
        assert_eq!(row_ids(&page(0)).len(), 100);
        for offset in [100, 900] {
            let ticket = h.0.items_seq.load(Relaxed);
            let barrier = h.0.tree.write().unwrap();
            std::thread::scope(|scope| {
                let reader = scope.spawn(|| page(offset));
                while h.0.items_seq.load(Relaxed) == ticket {
                    std::thread::yield_now();
                }
                unsafe { ts_cancel_items(h.raw()) };
                drop(barrier);
                let cancelled = reader.join().unwrap();
                assert_eq!(cancelled["error"], "cancelled");
                assert_eq!(cancelled["search"], 0);
                assert!(row_ids(&cancelled).is_empty());
            });
            assert!(h.0.order.lock().unwrap().is_some());
            assert_eq!(row_ids(&page(offset)).len(), 100);
        }
        let consumed = std::cell::Cell::new(0);
        let ids = (0..10_000)
            .map(NodeId)
            .inspect(|_| consumed.set(consumed.get() + 1));
        assert!(collect_ids(ids, &|| consumed.get() >= 300).is_none());
        assert!(consumed.get() < 600);
    }

    #[test]
    fn default_size_pages_reuse_prefix_but_never_stale_or_partial_scans() {
        let mut t = Tree::new(b"root");
        for i in 0..1_003 {
            t.add_child(NodeId::ROOT, b"item", i % 29, i % 41, NodeFlags::NONE);
        }
        let h = Handle(Arc::new(Session::new(t)));
        let page = |offset, logical| {
            let page = read_json(unsafe { ts_list_page(h.raw(), 0, offset, 100, logical) });
            let tree = h.0.tree.read().unwrap();
            let (expected, total) =
                ranked_children(&tree, NodeId::ROOT, offset as usize, 100, mode(logical));
            assert_eq!(
                row_ids(&page),
                expected.iter().map(|id| id.0).collect::<Vec<_>>()
            );
            assert_eq!(page["total"], total);
            assert_eq!(page["hasMore"], offset as usize + expected.len() < total);
        };
        page(0, true);
        assert!(h.0.order.lock().unwrap().is_none());
        h.0.done.store(true, Relaxed);
        page(950, false);
        assert!(h.0.order.lock().unwrap().is_none());
        for logical in [false, true] {
            let mut allocation = None;
            for offset in [0, 100, 200, 300, 400, 500, 600, 700, 800, 900, 1000] {
                page(offset, logical);
                let cached = h.0.order.lock().unwrap();
                let order = cached.as_ref().unwrap();
                let OrderedRows::Ids(rows) = &order.rows else {
                    panic!()
                };
                assert_eq!(*allocation.get_or_insert(rows.as_ptr()), rows.as_ptr());
                if offset == 200 {
                    assert_eq!(order.sorted, 400);
                }
            }
        }
        h.0.tree
            .write()
            .unwrap()
            .add_child(NodeId::ROOT, b"big", 10_000, 10_000, NodeFlags::NONE);
        h.0.rev.fetch_add(1, Relaxed);
        page(0, true);
    }

    struct Fixture(std::path::PathBuf);

    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn fixture() -> Fixture {
        use std::time::{SystemTime, UNIX_EPOCH};
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path =
            std::env::temp_dir().join(format!("tessera-time-{}-{nonce}", std::process::id()));
        std::fs::create_dir(&path).unwrap();
        Fixture(path.canonicalize().unwrap())
    }

    fn scanned(path: &Path) -> Handle {
        let h = Handle(Arc::new(Session::new(Tree::for_path(path))));
        scan::scan(
            path,
            &ScanOptions {
                threads: 1,
                ..Default::default()
            },
            &h.0.tree,
            &h.0.progress,
        )
        .unwrap();
        h.0.done.store(true, Relaxed);
        h
    }

    #[test]
    fn bulk_dates_are_path_checked_and_unchanged_age_edits_still_rerank() {
        use std::{
            fs,
            time::{Duration, UNIX_EPOCH},
        };
        let fixture = fixture();
        let path = &fixture.0;
        let base = 1_700_000_000_000;
        let write = |name: &str, offset| {
            fs::File::create(path.join(name))
                .unwrap()
                .set_modified(UNIX_EPOCH + Duration::from_millis(base + offset))
                .unwrap();
        };
        for i in 0..300 {
            write(&format!("item-{i}"), i);
        }
        let h = scanned(path);
        let page = h.page(0, 0, 1, 3, false);
        assert_eq!(page["entries"][0]["modified"], base + 299);
        let refresh = || {
            let raw = path.as_os_str().as_bytes();
            read_json(unsafe { ts_refresh(h.raw(), raw.as_ptr(), raw.len()) })
        };
        assert_eq!(refresh()["changed"], false);
        write("item-0", 512);
        assert_eq!(refresh()["changed"], true);
        let page = h.page(0, 0, 1, 3, false);
        assert_eq!(page["entries"][0]["name"], "item-0");
        assert_eq!(page["entries"][0]["modified"], base + 512);
        // The same inode under a different name must not be accepted.
        fs::rename(path.join("item-0"), path.join("moved")).unwrap();
        write("item-0", 513);
        let page = h.page(0, 0, 300, 3, true);
        for (i, row) in page["entries"].as_array().unwrap().iter().enumerate() {
            if i == 299 {
                assert_eq!(row["name"], "item-0");
                assert_eq!(row["modified"], Value::Null);
            } else {
                assert_eq!(row["modified"], base + i as u64 + 1);
            }
        }
    }

    #[test]
    fn date_batches_preserve_hard_link_rows_and_never_follow_symlinks() {
        use std::{
            fs,
            os::unix::fs::symlink,
            time::{Duration, UNIX_EPOCH},
        };
        let fixture = fixture();
        let path = &fixture.0;
        let original = path.join("original");
        let ms = 1_700_000_000_321;
        fs::File::create(&original)
            .unwrap()
            .set_modified(UNIX_EPOCH + Duration::from_millis(ms))
            .unwrap();
        fs::hard_link(&original, path.join("alias")).unwrap();
        symlink("original", path.join("symlink")).unwrap();
        // Long names force multiple 64 KiB batches.
        for i in 0..256 {
            fs::File::create(path.join(format!("{i:0190}"))).unwrap();
        }
        let h = scanned(path);
        let page = h.page(0, 0, 300, 3, true);
        let rows = page["entries"].as_array().unwrap();
        assert_eq!(rows.len(), 259);
        let tree = h.0.tree.read().unwrap();
        let mut links = 0;
        for row in rows {
            let id = NodeId(row["id"].as_u64().unwrap() as u32);
            assert_eq!(row["modified"], item_modified(&tree, id, true).unwrap());
            match row["name"].as_str().unwrap() {
                "original" | "alias" => {
                    assert_eq!(row["modified"], ms);
                    links += 1;
                }
                "symlink" => assert_ne!(row["modified"], ms),
                _ => {}
            }
        }
        assert_eq!(links, 2);
        drop(tree);
        let (changed, dates) = scan::darwin::refresh_with_dates(
            &h.0.tree,
            path,
            Some(DateScope::Directory(NodeId::ROOT)),
        )
        .unwrap();
        assert!(!changed);
        // A filesystem without bulk support may legitimately return no dates.
        for row in rows {
            let id = NodeId(row["id"].as_u64().unwrap() as u32);
            if let Some(ms) = dates.get(&id) {
                assert_eq!(row["modified"], *ms);
            }
        }
    }

    #[test]
    fn writes_to_a_hard_link_invalidate_exact_dates_in_another_directory() {
        use std::{
            fs,
            time::{Duration, UNIX_EPOCH},
        };
        let fixture = fixture();
        let root = &fixture.0;
        let a = root.join("a");
        let b = root.join("b");
        fs::create_dir(&a).unwrap();
        fs::create_dir(&b).unwrap();
        let base = 1_700_000_000_000u64;
        fs::File::create(a.join("first.txt"))
            .unwrap()
            .set_modified(UNIX_EPOCH + Duration::from_millis(base))
            .unwrap();
        fs::hard_link(a.join("first.txt"), b.join("second.txt")).unwrap();
        let h = scanned(root);
        let (owner, other, alias, name, age) = {
            let tree = h.0.tree.read().unwrap();
            let first = tree.lookup_relative(b"a/first.txt").unwrap();
            let second = tree.lookup_relative(b"b/second.txt").unwrap();
            let (owner, alias) = if tree.node(first).flags.contains(NodeFlags::HARDLINK) {
                (second, first)
            } else {
                (first, second)
            };
            (
                tree.path(owner),
                tree.node(alias).parent,
                alias,
                tree.name_lossy(alias),
                tree.age(alias),
            )
        };
        let file = fs::File::open(&owner).unwrap();
        let touch = |ms: u64| {
            file.set_modified(UNIX_EPOCH + Duration::from_millis(base + ms))
                .unwrap()
        };
        let refresh = || {
            let raw = owner.parent().unwrap().as_os_str().as_bytes();
            read_json(unsafe { ts_refresh(h.raw(), raw.as_ptr(), raw.len()) })
        };
        let folder = || read_json(unsafe { ts_items_page(h.raw(), other.0, 0, 0, 100, 3, false) });
        assert_eq!(folder()["entries"][0]["modified"], base);
        assert_eq!(refresh()["changed"], false);
        touch(111);
        assert_eq!(refresh()["changed"], true);
        assert_eq!(folder()["entries"][0]["modified"], base + 111);
        for (sort, ms) in [(3, 222), (2, 333)] {
            let search = h.query(&name, false)["id"].as_u64().unwrap() as u32;
            let page = h.page(search, 0, 100, sort, false);
            assert_eq!(row_ids(&page), [alias.0]);
            assert_eq!(page["entries"][0]["modified"], base + ms - 111);
            assert_eq!(refresh()["changed"], false);
            touch(ms);
            assert_eq!(refresh()["changed"], true);
            assert_eq!(h.page(search, 0, 100, sort, false)["error"], "staleSearch");
            assert_eq!(h.0.tree.read().unwrap().age(alias), age);
        }
    }

    #[test]
    fn modified_sort_uses_identity_checked_milliseconds_and_refreshes_within_an_age_bin() {
        use std::{
            fs,
            time::{Duration, UNIX_EPOCH},
        };
        let fixture = fixture();
        let path = fixture.0.clone();
        let a = path.join("a.txt");
        let b = path.join("b.txt");
        let base = 1_700_000_000_000u64;
        let write = |file: &Path, ms| {
            fs::write(file, b"data").unwrap();
            let time = UNIX_EPOCH + Duration::from_millis(base + ms);
            fs::File::open(file).unwrap().set_modified(time).unwrap();
        };
        write(&a, 111);
        write(&b, 222);
        let unrelated = path.join("unrelated");
        fs::create_dir(&unrelated).unwrap();
        let h = scanned(&path);
        let refresh = |directory: &Path| {
            let raw = directory.as_os_str().as_bytes();
            read_json(unsafe { ts_refresh(h.raw(), raw.as_ptr(), raw.len()) })
        };
        let page = h.page(0, 0, 2, 3, true);
        assert_eq!(page["entries"][0]["modified"], base + 111);
        assert_eq!(page["entries"][1]["modified"], base + 222);
        assert_eq!(page["entries"][0]["age"], page["entries"][1]["age"]);
        let search = h.query(".txt", false)["id"].as_u64().unwrap() as u32;
        let _ = h.page(search, 0, 2, 2, false);
        assert_eq!(refresh(&path)["changed"], false);
        let date = h.page(search, 0, 1, 3, false);
        assert_eq!(date["entries"][0]["name"], "b.txt");
        assert_eq!(date["entries"][0]["modified"], base + 222);
        assert_eq!(refresh(&path)["changed"], false);
        write(&a, 333);
        // A sibling event must not discard this snapshot or force a global
        // re-query. The matching event must re-rank even a previously unseen row.
        assert_eq!(refresh(&unrelated)["changed"], false);
        assert_eq!(h.0.active_search().unwrap().hits.id, search);
        assert_eq!(refresh(&path)["changed"], true);
        assert_eq!(h.page(search, 0, 1, 3, false)["error"], "staleSearch");
        assert_eq!(
            map(&h, NodeId::ROOT, false, true, None, None)
                .unwrap()
                .search,
            0
        );
        let search = h.query(".txt", false)["id"].as_u64().unwrap() as u32;
        let newer = h.page(search, 0, 1, 3, false);
        assert_eq!(newer["entries"][0]["name"], "a.txt");
        assert_eq!(newer["entries"][0]["modified"], base + 333);
        // Replace the path without refreshing the tree. The new file's
        // timestamp must not be attributed to the old ID, in either order.
        let replacement = path.join("replacement");
        write(&replacement, 444);
        fs::rename(replacement, &a).unwrap();
        let search = h.query(".txt", false)["id"].as_u64().unwrap() as u32;
        for ascending in [true, false] {
            let page = h.page(search, 0, 2, 3, ascending);
            assert_eq!(page["entries"][0]["name"], "b.txt");
            assert_eq!(page["entries"][1]["name"], "a.txt");
            assert_eq!(page["entries"][1]["modified"], Value::Null);
        }
        fs::remove_file(&b).unwrap();
        assert_eq!(refresh(&path)["changed"], true);
        assert_eq!(h.query(".txt", false)["count"], 1);
    }

    #[test]
    fn cancelling_either_kind_of_page_preserves_search_hits_and_allows_retry() {
        let mut t = Tree::new(b"root");
        let item = t.add_child(NodeId::ROOT, b"file.zip", 10, 10, NodeFlags::NONE);
        let h = ready(t);
        let id = h.query(".zip", false)["id"].as_u64().unwrap() as u32;
        for search in [0, id] {
            let ticket = h.0.items_seq.load(Relaxed);
            let barrier = h.0.tree.write().unwrap();
            std::thread::scope(|scope| {
                let reader = scope.spawn(|| h.page(search, 0, 1, 3, true));
                while h.0.items_seq.load(Relaxed) == ticket {
                    std::thread::yield_now();
                }
                unsafe { ts_cancel_items(h.raw()) };
                drop(barrier);
                assert_eq!(reader.join().unwrap()["error"], "cancelled");
            });
            assert_eq!(h.0.active_search().unwrap().hits.id, id);
            assert_eq!(row_ids(&h.page(search, 0, 1, 3, true)), [item.0]);
        }
        assert!(h.0.order.lock().unwrap().is_some());
        let _ = read_json(unsafe { ts_list_page(h.raw(), 0, 0, 100, false) });
        assert!(h.0.order.lock().unwrap().is_none());
    }

    #[test]
    fn cancellation_does_not_wait_for_a_tree_reader_or_publish_stale_hits() {
        let mut t = Tree::new(b"root");
        t.add_child(NodeId::ROOT, b"match", 10, 10, NodeFlags::NONE);
        let h = ready(t);
        let barrier = h.0.tree.write().unwrap();
        std::thread::scope(|scope| {
            let reader = scope.spawn(|| h.query("match", false));
            while h.0.search_seq.load(Relaxed) == 0 {
                std::thread::yield_now()
            }
            unsafe { ts_search_clear(h.raw()) };
            drop(barrier);
            assert_eq!(reader.join().unwrap()["error"], "staleSearch");
        });
        assert!(h.0.active_search().is_none());
        let stale = h.0.clear_search();
        let q = Query::parse("match").unwrap().unwrap();
        let hits = search::search(
            &h.0.tree.read().unwrap(),
            &q,
            SizeMode::Disk,
            stale,
            &|| false,
        )
        .unwrap();
        h.0.rev.fetch_add(1, Relaxed);
        assert!(!h.0.publish_search(SearchSnapshot {
            hits,
            ids: vec![NodeId(1)],
            rev: 0
        }));
        assert!(h.0.active_search().is_none());
    }

    #[test]
    fn pages_match_full_sort_and_report_the_live_total() {
        let mut tree = Tree::new(b"root");
        let dir = NodeId::ROOT;
        let mut children = Vec::new();
        for i in 0..257 {
            children.push(tree.add_child(dir, b"item", i % 9, i % 13, NodeFlags(0)));
        }
        let deleted = children[42];
        assert!(tree.mark_deleted(deleted));
        for mode in [SizeMode::Disk, SizeMode::Logical] {
            let mut all: Vec<_> = tree.children(dir).collect();
            assert_eq!(all.len(), 256);
            all.sort_unstable_by_key(|&id| (std::cmp::Reverse(mode.of(&tree.node(id))), id));
            for offset in [0, 1, 10, 100, 128, 200, 255, 256, 300] {
                for limit in [0, 1, 23, 100, 128, 256, usize::MAX] {
                    let (ids, total) = ranked_children(&tree, dir, offset, limit, mode);
                    let want: Vec<_> = all.iter().copied().skip(offset).take(limit).collect();
                    assert_eq!(total, all.len());
                    assert_eq!(ids, want);
                }
            }
            for invalid in [children[0], deleted, NodeId(u32::MAX)] {
                assert_eq!(ranked_children(&tree, invalid, 0, 100, mode), (vec![], 0));
            }
        }
    }
}
