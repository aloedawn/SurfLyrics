#ifndef SURFLYRICS_SURFCORE_H
#define SURFLYRICS_SURFCORE_H
#include "buffer.h"
#include "cache.h"
#include "matcher.h"
#include "providers.h"

int32_t sl_parse_lrc(const uint8_t *, size_t, void *, SLLineReceiver);
bool sl_instrumental(const uint8_t *, size_t);
int32_t sl_spotify_decode(const uint8_t *, size_t, const uint8_t *, size_t, int64_t,
                          void *, SLLineReceiver);
int32_t sl_next_provider(uint8_t, int32_t);
int64_t sl_progress(int64_t, int64_t, int64_t);
int64_t sl_interval(bool, bool, bool, int64_t, int64_t);
bool sl_position_only(bool, bool, bool, int64_t, int64_t);
#endif
