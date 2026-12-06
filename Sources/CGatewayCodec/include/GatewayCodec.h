#pragma once
#include <stddef.h>
#include <stdint.h>

typedef struct GWCodec GWCodec;
enum GWFormat { GW_GZIP, GW_ZSTD };
enum GWAction { GW_CONTINUE, GW_FLUSH, GW_END };
GWCodec *gw_codec_create(enum GWFormat format, int encode);
void gw_codec_free(GWCodec *codec);
// Returns -1 for invalid input, 1 at the end of a decoded frame or completed
// encoder directive, and 0 when more input/output space is needed.
int gw_codec_step(GWCodec *codec, enum GWAction action,
                  const uint8_t *src, size_t *srcSize, uint8_t *dst, size_t *dstSize);
// RFC 7692, independent messages with no context takeover. Caller supplies
// bounded output space. Returns 0 on success, -1 for an invalid/oversize message.
int gw_ws_message(int encode, const uint8_t *src, size_t n, uint8_t *dst, size_t *out);
