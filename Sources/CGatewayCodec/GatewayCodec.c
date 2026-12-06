#include "GatewayCodec.h"
#include <stdlib.h>
#include <limits.h>
#include <string.h>
#include <zlib.h>
#include <zstd.h>

struct GWCodec {
    enum GWFormat format;
    int encode, memberEnded;
    z_stream gzip;
    ZSTD_CCtx *encoder;
    ZSTD_DCtx *decoder;
};

int gw_ws_message(int encode, const uint8_t *src, size_t n, uint8_t *dst, size_t *out) {
    if (n > UINT_MAX || *out > UINT_MAX || !dst) return -1;
    z_stream z = {0};
    static const unsigned char tail[] = {0, 0, 255, 255};
    z.next_out = dst; z.avail_out = (uInt)*out;
    z.next_in = (Bytef *)src; z.avail_in = (uInt)n;
    int ok = 0;
    if (encode) {
        if (deflateInit2(&z, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY) != Z_OK) return -1;
        int rc = deflate(&z, Z_SYNC_FLUSH);
        ok = rc == Z_OK && z.avail_in == 0 && z.avail_out && z.total_out >= 4 && !memcmp(dst + z.total_out - 4, tail, 4);
        if (ok) *out = z.total_out - 4;
        deflateEnd(&z);
    } else {
        if (inflateInit2(&z, -15) != Z_OK) return -1;
        int rc = inflate(&z, Z_SYNC_FLUSH);
        if ((rc == Z_OK || rc == Z_BUF_ERROR) && z.avail_in == 0 && z.avail_out) {
            z.next_in = (Bytef *)tail; z.avail_in = 4;
            rc = inflate(&z, Z_SYNC_FLUSH);
            ok = rc == Z_OK && !z.avail_in && z.avail_out && (z.data_type & 128);
        }
        if (ok) *out = z.total_out;
        inflateEnd(&z);
    }
    return ok ? 0 : -1;
}

GWCodec *gw_codec_create(enum GWFormat format, int encode) {
    GWCodec *c = calloc(1, sizeof(*c));
    if (!c) return NULL;
    c->format = format;
    c->encode = encode;
    if (format == GW_GZIP) {
        int rc = encode ? deflateInit2(&c->gzip, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 31, 8, Z_DEFAULT_STRATEGY)
                        : inflateInit2(&c->gzip, 31);
        if (rc != Z_OK) { free(c); return NULL; }
    } else if (encode) {
        if (!(c->encoder = ZSTD_createCCtx())) { free(c); return NULL; }
    } else if (!(c->decoder = ZSTD_createDCtx())) { free(c); return NULL; }
    return c;
}

void gw_codec_free(GWCodec *c) {
    if (!c) return;
    if (c->format == GW_GZIP) {
        if (c->encode) deflateEnd(&c->gzip); else inflateEnd(&c->gzip);
    }
    ZSTD_freeCCtx(c->encoder);
    ZSTD_freeDCtx(c->decoder);
    free(c);
}

int gw_codec_step(GWCodec *c, enum GWAction action, const uint8_t *src, size_t *srcSize,
                  uint8_t *dst, size_t *dstSize) {
    if (c->format == GW_ZSTD) {
        ZSTD_inBuffer in = { src, *srcSize, 0 };
        ZSTD_outBuffer out = { dst, *dstSize, 0 };
        size_t rc = c->encode ? ZSTD_compressStream2(c->encoder, &out, &in,
            action == GW_END ? ZSTD_e_end : action == GW_FLUSH ? ZSTD_e_flush : ZSTD_e_continue)
                              : ZSTD_decompressStream(c->decoder, &out, &in);
        *srcSize = in.pos;
        *dstSize = out.pos;
        return ZSTD_isError(rc) ? -1 : rc == 0;
    }
    if (c->memberEnded && !c->encode && inflateReset(&c->gzip) != Z_OK) return -1;
    c->memberEnded = 0;
    uInt n = (uInt)(*srcSize > UINT_MAX ? UINT_MAX : *srcSize);
    uInt m = (uInt)(*dstSize > UINT_MAX ? UINT_MAX : *dstSize);
    c->gzip.next_in = (Bytef *)src;
    c->gzip.avail_in = n;
    c->gzip.next_out = dst;
    c->gzip.avail_out = m;
    int rc = c->encode ? deflate(&c->gzip, action == GW_END ? Z_FINISH : action == GW_FLUSH ? Z_SYNC_FLUSH : Z_NO_FLUSH)
                       : inflate(&c->gzip, Z_NO_FLUSH);
    *srcSize = n - c->gzip.avail_in;
    *dstSize = m - c->gzip.avail_out;
    if (rc == Z_STREAM_END) { c->memberEnded = 1; return 1; }
    if (rc != Z_OK && rc != Z_BUF_ERROR) return -1;
    return c->encode && action != GW_END && c->gzip.avail_out && !c->gzip.avail_in;
}
