#ifndef SURFLYRICS_CACHE_H
#define SURFLYRICS_CACHE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// All calls on one handle are serialized by LyricsCache's MainActor.
// UTF-8 fields are borrowed for the call. A found NULL value is a negative hit.
typedef struct SLLyricsCache SLLyricsCache;
typedef struct {
    const uint8_t *ptr;
    size_t len;
} SLCacheText;
typedef struct {
    SLCacheText player, source_id, title, artist, album;
    int64_t duration_ms;
} SLCacheTrack;
typedef struct {
    void *value; // Borrowed until the next call on this cache.
    bool found;
} SLCacheHit;

SLLyricsCache *sl_cache_new(size_t capacity, uint64_t negative_ttl_ms);
void sl_cache_free(SLLyricsCache *cache);
SLCacheHit sl_cache_get(SLLyricsCache *cache, uint8_t provider, SLCacheTrack key, uint64_t now_ms);
// Takes ownership of one retain for non-NULL lyrics, including on failure.
void sl_cache_put(SLLyricsCache *cache, uint8_t provider, SLCacheTrack key,
                  uint64_t now_ms, uint64_t generation, void *lyrics,
                  void (*release)(void *));
void sl_cache_invalidate(SLLyricsCache *cache, SLCacheTrack key);

#ifdef __cplusplus
}
#endif
#endif
