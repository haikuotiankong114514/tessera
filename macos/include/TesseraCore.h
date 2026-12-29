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
TSBuffer ts_refresh(const void *session, const uint8_t *path, size_t len);
TSBuffer ts_validate(const void *session, uint32_t id);
void *ts_watch_create(const uint8_t *path, size_t len, void (*callback)(const uint8_t *, size_t, uint32_t, void *), void *context);
void ts_watch_release(void *stream);
#endif
