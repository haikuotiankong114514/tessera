#ifndef TESSERA_CORE_H
#define TESSERA_CORE_H
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
typedef struct { uint8_t *ptr; size_t len; } TSBuffer;
void *ts_create(const uint8_t *path, size_t len, uint32_t threads);
void ts_cancel(const void *session);
void ts_release(void *session);
void ts_free(TSBuffer buffer);
TSBuffer ts_status(const void *session);
TSBuffer ts_layout(const void *session, uint32_t view, float width, float height, bool logical, bool force);
// A level hides up to 100,000 sorted, unique real child IDs. Empty levels
// use in_level=true, count=0. Pass NULL for the classic look, or ten CSS
// pixel measurements: digit, dot, space, bytes, KB, MB, GB, TB, inset, height.
TSBuffer ts_layout_map(const void *session, uint32_t view, float width, float height,
                       bool logical, bool force, const uint32_t *hide, size_t count,
                       bool in_level, const float *fit);
TSBuffer ts_tile_name(const void *session, uint32_t id);
// Compact the surviving IDs in place and return their count.
size_t ts_live_ids(const void *session, uint32_t *ids, size_t count);
TSBuffer ts_details(const void *session, uint32_t id);
TSBuffer ts_nav(const void *session, uint32_t id, bool logical);
TSBuffer ts_categories(const void *session, uint32_t id, bool logical);
TSBuffer ts_children(const void *session, uint32_t id, uint32_t offset, bool logical);
TSBuffer ts_list_page(const void *session, uint32_t id, uint32_t offset, uint32_t limit, bool logical);
// A UTF-8 query returns {id,count,bytes,rev,error?}. Empty clears the search.
// ts_layout[_map] automatically applies the current search in its size mode.
TSBuffer ts_search(const void *session, const uint8_t *query, size_t len, bool logical);
// May be called from the main thread while a worker is searching.
void ts_search_clear(const void *session);
// Atomically cancel a running ts_items_page without clearing map highlights.
void ts_cancel_items(const void *session);
// search=0 lists view children, otherwise use the id returned by ts_search.
// sort: 0 disk, 1 logical, 2 name (case-insensitive), 3 modified (Unix ms).
// Unknown timestamps sort last. Ties always use increasing node ID.
TSBuffer ts_items_page(const void *session, uint32_t view, uint32_t search,
                       uint32_t offset, uint32_t limit, uint32_t sort, bool ascending);
// Bytes in [unknown, <7 days, 7..<30, 30..<365, 365..<1095, >=1095].
TSBuffer ts_age_bands(const void *session, uint32_t view, bool logical);
TSBuffer ts_refresh(const void *session, const uint8_t *path, size_t len);
TSBuffer ts_validate(const void *session, uint32_t id);
void *ts_watch_create(const uint8_t *path, size_t len, void (*callback)(const uint8_t *, size_t, uint32_t, void *), void *context);
void ts_watch_release(void *stream);
#endif
