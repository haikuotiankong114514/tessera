//! C ABI for the native shell. The full tree and layout caches stay in Rust.
//! All calls except cancel/release run on the shell's serial worker queue.
#![cfg(target_os = "macos")]
use serde_json::{Value, json};
use std::{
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
    NodeFlags, NodeId, SharedTree, Tree,
    layout::{self, LayoutEngine, LayoutRequest, RootExtras, SizeFit, SizeMode},
    scan::{self, ScanOptions, ScanProgress},
    totals::TotalsCache,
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
            None,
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
    if dir.index() >= t.len() || !t.node(dir).is_dir() || t.is_deleted(dir) {
        return (Vec::new(), 0);
    }
    let mut ids = t.children(dir).collect::<Vec<_>>();
    let total = ids.len();
    if offset >= total || limit == 0 {
        return (Vec::new(), total);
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
    let page = &mut ids[offset..end];
    page.sort_unstable_by_key(key);
    (page.to_vec(), total)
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
    let t = s.tree.read().unwrap_or_else(|e| e.into_inner());
    let (ids, total) = ranked_children(
        &t,
        NodeId(id),
        offset as usize,
        limit as usize,
        mode(logical),
    );
    let has_more = (offset as usize).saturating_add(ids.len()) < total;
    let entries = ids
        .into_iter()
        .map(|id| {
            let n = t.node(id);
            ListEntry {
                id: id.0,
                name: t.name_lossy(id),
                disk: n.size(),
                logical: n.logical(),
                dir: n.is_dir(),
            }
        })
        .collect();
    let rev = s.rev.load(Relaxed);
    drop(t);
    Buffer::new(
        serde_json::to_vec(&ListPage {
            entries,
            total,
            has_more,
            rev,
        })
        .unwrap_or_default(),
    )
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
    match scan::darwin::refresh(&s.tree, path) {
        Ok(changed) => {
            if changed {
                s.rev.fetch_add(1, Relaxed);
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
