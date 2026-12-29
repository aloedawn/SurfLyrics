#ifndef SURFLYRICS_MATCHER_H
#define SURFLYRICS_MATCHER_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// UTF-8 JSON array [expected, candidate0, ...]. Each record contains title,
// artist, optional album and duration_ms. Returns a candidate index or -1.
// The caller owns the buffer, which is borrowed only for the duration of the call.
intptr_t sl_best_match(const uint8_t *data, size_t length, double threshold, double margin);

#ifdef __cplusplus
}
#endif
#endif
