#pragma once

#include "buffer.h"
#include <stdbool.h>

// Input bytes are borrowed only for the call. Consume the output with sl_free.
// Steps 0, 1 and 2 return a JSON lookup request or null. Step 3 returns the album string.
SLBuffer sl_lrclib_query(uint8_t step, const uint8_t *track, size_t track_len);

SLBuffer sl_musixmatch_token(const uint8_t *bytes, size_t len);

// Sources 0/1 are LRCLIB exact/search and 2 is Musixmatch.
// refresh may be null. Otherwise it must point to one writable boolean.
int32_t sl_provider_decode(uint8_t source, const uint8_t *bytes, size_t len,
                           const uint8_t *track, size_t track_len, bool *refresh,
                           void *context, SLLineReceiver receiver);
