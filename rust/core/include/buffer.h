#pragma once
#include <stddef.h>
#include <stdint.h>
typedef struct { const uint8_t *ptr; size_t len; } SLBuffer;
void sl_free(SLBuffer buffer);

// Line producers return the number of emitted lines, zero for a miss, or -1
// on transient failure. They borrow the context until the call returns. Text
// bytes are valid only while the receiver runs. Copy them before returning.
typedef void (*SLLineReceiver)(void *context, int64_t time_ms, const uint8_t *text,
                               size_t text_len, size_t total_lines);
