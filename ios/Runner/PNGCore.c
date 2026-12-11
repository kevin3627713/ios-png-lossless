#include "PNGCore.h"

#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>

#if defined(PNG_WITH_ZOPFLI) && PNG_WITH_ZOPFLI
#include "vendor/zopfli/zlib_container.h"
#if defined(__APPLE__)
#include <TargetConditionals.h>
#if TARGET_OS_IOS
#include <os/proc.h>
#endif
#endif
/* The unmodified upstream allocator may exit on memory exhaustion.
 * Bound inputs, and on iOS keep this attempt out of low-headroom runs. */
#define ZOPFLI_LIMIT (512u * 1024u)
static int zopfli_has_headroom(void) {
#if defined(__APPLE__) && TARGET_OS_IOS
    if (__builtin_available(iOS 13.0, *))
        return os_proc_available_memory() >= 96u * 1024u * 1024u;
    return 0;
#else
    return 1;
#endif
}
#endif

#define FILE_LIMIT (64u * 1024u * 1024u)
#define PIXEL_LIMIT (48u * 1024u * 1024u)
#define ROW_LIMIT (2u * 1024u * 1024u)
#define REFILTER_LIMIT (20u * 1024u * 1024u)
#define FIXED_FILTER_LIMIT (8u * 1024u * 1024u)

typedef struct { size_t row; size_t rows; uint32_t columns; } png_pass;
typedef struct {
    size_t first, end, stream_size, raw_size, max_row;
    unsigned pass_count, bpp, depth, color, palette_count;
    png_pass passes[7];
} parsed_png;

static const uint8_t signature[] = {137, 80, 78, 71, 13, 10, 26, 10};
static uint32_t read_be(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}
static void write_be(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24); p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8); p[3] = (uint8_t)v;
}
static int is_type(const uint8_t *p, const char *tag) { return memcmp(p, tag, 4) == 0; }
static int lower(uint8_t c) { return c >= 'a' && c <= 'z'; }
static int upper(uint8_t c) { return c >= 'A' && c <= 'Z'; }

static int recognized_ancillary(const uint8_t *p) {
    /* These chunks describe unchanged samples, palette, color, metadata, or
     * rendering characteristics. Unknown unsafe-to-copy chunks are refused. */
    static const char tags[][5] = {
        "bKGD", "cHRM", "cICP", "cLLI", "eXIf", "gAMA", "hIST", "iCCP", "iTXt",
        "mDCV", "oFFs", "pCAL", "pHYs", "sBIT", "sCAL", "sPLT", "sRGB",
        "sTER", "tEXt", "tIME", "tRNS", "zTXt"
    };
    for (size_t i = 0; i < sizeof tags / sizeof tags[0]; ++i)
        if (is_type(p, tags[i])) return 1;
    return 0;
}

static int process_header(const uint8_t *h, parsed_png *p) {
    uint32_t width = read_be(h), height = read_be(h + 4);
    unsigned channels;
    p->depth = h[8];
    p->color = h[9];
    if (!width || !height || width > INT32_MAX || height > INT32_MAX ||
        h[10] || h[11] || h[12] > 1) return PNG_OPT_INVALID;
    switch (p->color) {
        case 0: channels = 1;
            if (!(p->depth == 1 || p->depth == 2 || p->depth == 4 ||
                  p->depth == 8 || p->depth == 16)) return PNG_OPT_INVALID;
            break;
        case 3: channels = 1;
            if (!(p->depth == 1 || p->depth == 2 || p->depth == 4 ||
                  p->depth == 8)) return PNG_OPT_INVALID;
            break;
        case 2: channels = 3; goto high_depth;
        case 4: channels = 2; goto high_depth;
        case 6: channels = 4; goto high_depth;
        high_depth:
            if (p->depth != 8 && p->depth != 16) return PNG_OPT_INVALID;
            break;
        default: return PNG_OPT_INVALID;
    }
    p->bpp = (p->depth * channels + 7u) / 8u;
    const unsigned bits = p->depth * channels;
    static const unsigned x_start[] = {0,4,0,2,0,1,0};
    static const unsigned y_start[] = {0,0,4,0,2,0,1};
    static const unsigned x_step[] = {8,8,4,4,2,2,1};
    static const unsigned y_step[] = {8,8,8,4,4,2,2};
    for (unsigned i = 0; i < (h[12] ? 7u : 1u); ++i) {
        unsigned x0 = h[12] ? x_start[i] : 0, y0 = h[12] ? y_start[i] : 0;
        unsigned dx = h[12] ? x_step[i] : 1, dy = h[12] ? y_step[i] : 1;
        if (width <= x0 || height <= y0) continue;
        uint32_t cols = (width - x0 + dx - 1u) / dx;
        uint32_t rows = (height - y0 + dy - 1u) / dy;
        uint64_t row = ((uint64_t)cols * bits + 7u) / 8u;
        if (row > ROW_LIMIT || rows > (PIXEL_LIMIT - p->raw_size) / (row + 1u))
            return PNG_OPT_LIMIT;
        p->raw_size += (size_t)(row + 1u) * rows;
        if (row > p->max_row) p->max_row = (size_t)row;
        p->passes[p->pass_count++] = (png_pass){(size_t)row, rows, cols};
    }
    return PNG_OPT_UNCHANGED;
}

static int parse_png(const uint8_t *in, size_t len, parsed_png *p) {
    if (len < sizeof signature || memcmp(in, signature, sizeof signature)) return PNG_OPT_INVALID;
    int saw_trns = 0, completed_idat = 0, unsupported = 0;
    for (size_t pos = sizeof signature; pos < len;) {
        if (len - pos < 12) return PNG_OPT_INVALID;
        size_t n = read_be(in + pos);
        if (n > len - pos - 12) return PNG_OPT_INVALID;
        const uint8_t *type = in + pos + 4;
        const uint8_t *payload = type + 4;
        for (unsigned i = 0; i < 4; ++i)
            if (!lower(type[i]) && !upper(type[i])) return PNG_OPT_INVALID;
        if (!upper(type[2])) unsupported = 1;
        if ((uint32_t)crc32(0, type, (uInt)(n + 4)) != read_be(payload + n))
            return PNG_OPT_INVALID;
        const size_t next = pos + 12 + n;
        if (p->first && !is_type(type, "IDAT")) completed_idat = 1;

        if (is_type(type, "CgBI")) return PNG_OPT_UNSUPPORTED;
        if (pos == sizeof signature) {
            if (!is_type(type, "IHDR") || n != 13) return PNG_OPT_INVALID;
            int status = process_header(payload, p);
            if (status != PNG_OPT_UNCHANGED) return status;
        } else if (is_type(type, "IHDR")) {
            return PNG_OPT_INVALID;
        } else if (is_type(type, "IEND")) {
            if (n || !p->stream_size) return PNG_OPT_INVALID;
            /* Keep trailing non-PNG bytes exactly by declining to rewrite. */
            if (next != len || unsupported) return PNG_OPT_UNSUPPORTED;
            return PNG_OPT_UNCHANGED;
        } else if (is_type(type, "PLTE")) {
            if (p->first || saw_trns || p->palette_count || !n || n > 768 ||
                n % 3 || p->color == 0 || p->color == 4 ||
                (p->color == 3 && n / 3 > (1u << p->depth))) return PNG_OPT_INVALID;
            p->palette_count = (unsigned)(n / 3);
        } else if (is_type(type, "IDAT")) {
            if (completed_idat || (p->color == 3 && !p->palette_count)) return PNG_OPT_INVALID;
            if (!p->first) p->first = pos;
            p->end = next;
            p->stream_size += n;
        } else if (is_type(type, "tRNS")) {
            if (p->first || saw_trns ||
                !((p->color == 0 && n == 2) || (p->color == 2 && n == 6) ||
                  (p->color == 3 && n && n <= p->palette_count))) return PNG_OPT_INVALID;
            saw_trns = 1;
        } else if (is_type(type, "acTL") || is_type(type, "fcTL") ||
                   is_type(type, "fdAT") || is_type(type, "dSIG") ||
                   (!recognized_ancillary(type) && (upper(type[0]) || !lower(type[3])))) {
            unsupported = 1;
        }
        pos = next;
    }
    return PNG_OPT_INVALID;
}

static int inflate_exact(const uint8_t *in, size_t n, uint8_t *out, size_t expected) {
    z_stream zs = {0};
    int rc = inflateInit(&zs);
    if (rc != Z_OK) return rc == Z_MEM_ERROR ? PNG_OPT_NOMEM : PNG_OPT_ERROR;
    zs.next_in = (Bytef *)in;
    zs.avail_in = (uInt)n;
    zs.next_out = out;
    zs.avail_out = (uInt)(expected + 1);
    rc = inflate(&zs, Z_FINISH);
    int status = PNG_OPT_UNCHANGED;
    if (rc == Z_MEM_ERROR) status = PNG_OPT_NOMEM;
    else if (rc != Z_STREAM_END || zs.total_out != expected) status = PNG_OPT_INVALID;
    /* Allow PNG-conformant trailing padding but don't remove it. */
    else if (zs.total_in != n) status = PNG_OPT_UNSUPPORTED;
    inflateEnd(&zs);
    return status;
}

static unsigned paeth(unsigned a, unsigned b, unsigned c) {
    const int p = (int)a + (int)b - (int)c;
    const int da = abs(p - (int)a), db = abs(p - (int)b), dc = abs(p - (int)c);
    return da <= db && da <= dc ? a : db <= dc ? b : c;
}
static unsigned predictor(unsigned mode, unsigned a, unsigned b, unsigned c) {
    switch (mode) {
        case 1: return a;
        case 2: return b;
        case 3: return (a + b) >> 1;
        case 4: return paeth(a, b, c);
        default: return 0;
    }
}
static void decode_row(uint8_t *dst, const uint8_t *src, const uint8_t *prev,
                       size_t length, unsigned bpp, unsigned filter) {
    if (filter == 0) { memcpy(dst, src, length); return; }
    for (size_t j = 0; j < length; ++j)
        dst[j] = (uint8_t)(src[j] + predictor(filter, j >= bpp ? dst[j-bpp] : 0,
                                               prev[j], j >= bpp ? prev[j-bpp] : 0));
}
static int validate_raw(const uint8_t *raw, const parsed_png *p) {
    uint8_t *rows = NULL;
    if (p->color == 3 && p->palette_count < (1u << p->depth)) {
        rows = malloc(p->max_row * 2);
        if (!rows) return PNG_OPT_NOMEM;
    }
    int result = PNG_OPT_UNCHANGED;
    for (unsigned i = 0; i < p->pass_count && result == PNG_OPT_UNCHANGED; ++i) {
        png_pass pass = p->passes[i];
        uint8_t *prev = rows, *cur = rows ? rows + p->max_row : NULL;
        if (prev) memset(prev, 0, pass.row);
        for (size_t y = 0; y < pass.rows; ++y) {
            if (*raw > 4) { result = PNG_OPT_INVALID; break; }
            if (rows) {
                decode_row(cur, raw + 1, prev, pass.row, p->bpp, *raw);
                const unsigned mask = (1u << p->depth) - 1u;
                for (uint32_t x = 0; x < pass.columns; ++x) {
                    const unsigned packed = (x % (8u / p->depth)) * p->depth;
                    if (((cur[x / (8u / p->depth)] >> (8u - p->depth - packed)) & mask) >= p->palette_count) {
                        result = PNG_OPT_INVALID;
                        break;
                    }
                }
                uint8_t *tmp = prev; prev = cur; cur = tmp;
                if (result != PNG_OPT_UNCHANGED) break;
            }
            raw += pass.row + 1;
        }
    }
    free(rows);
    return result;
}

static int refilter(const uint8_t *raw, uint8_t *result, const parsed_png *p, int fixed_paeth) {
    uint8_t *rows = malloc(p->max_row * 2);
    if (!rows) return 0;
    for (unsigned i = 0; i < p->pass_count; ++i) {
        png_pass pass = p->passes[i];
        uint8_t *prev = rows, *cur = rows + p->max_row;
        memset(prev, 0, pass.row);
        for (size_t y = 0; y < pass.rows; ++y) {
            decode_row(cur, raw + 1, prev, pass.row, p->bpp, *raw);
            unsigned filter = 4;
            if (!fixed_paeth) {
                size_t score[5] = {0};
                for (size_t j = 0; j < pass.row; ++j) {
                    unsigned a = j >= p->bpp ? cur[j - p->bpp] : 0;
                    unsigned b = prev[j];
                    unsigned c = j >= p->bpp ? prev[j - p->bpp] : 0;
                    for (unsigned f = 0; f < 5; ++f) {
                        unsigned v = (uint8_t)(cur[j] - predictor(f, a, b, c));
                        score[f] += v <= 128 ? v : 256 - v;
                    }
                }
                filter = 0;
                for (unsigned f = 1; f < 5; ++f)
                    if (score[f] < score[filter]) filter = f;
            }
            *result++ = (uint8_t)filter;
            for (size_t j = 0; j < pass.row; ++j) {
                unsigned a = j >= p->bpp ? cur[j - p->bpp] : 0;
                unsigned b = prev[j];
                unsigned c = j >= p->bpp ? prev[j - p->bpp] : 0;
                *result++ = (uint8_t)(cur[j] - predictor(filter, a, b, c));
            }
            raw += pass.row + 1;
            uint8_t *tmp = prev; prev = cur; cur = tmp;
        }
    }
    free(rows);
    return 1;
}

static int compare_samples(const uint8_t *a, const uint8_t *b, const parsed_png *p) {
    if (!memcmp(a, b, p->raw_size)) return PNG_OPT_UNCHANGED;
    uint8_t *rows = malloc(p->max_row * 4);
    if (!rows) return PNG_OPT_NOMEM;
    int result = PNG_OPT_UNCHANGED;
    for (unsigned i = 0; i < p->pass_count && result == PNG_OPT_UNCHANGED; ++i) {
        png_pass pass = p->passes[i];
        uint8_t *prev_a = rows, *cur_a = rows + p->max_row;
        uint8_t *prev_b = rows + 2 * p->max_row, *cur_b = rows + 3 * p->max_row;
        memset(prev_a, 0, pass.row);
        memset(prev_b, 0, pass.row);
        for (size_t y = 0; y < pass.rows; ++y) {
            if (*a > 4 || *b > 4) { result = PNG_OPT_ERROR; break; }
            decode_row(cur_a, a + 1, prev_a, pass.row, p->bpp, *a);
            decode_row(cur_b, b + 1, prev_b, pass.row, p->bpp, *b);
            if (memcmp(cur_a, cur_b, pass.row)) { result = PNG_OPT_ERROR; break; }
            uint8_t *tmp = cur_a; cur_a = prev_a; prev_a = tmp;
            tmp = cur_b; cur_b = prev_b; prev_b = tmp;
            a += pass.row + 1;
            b += pass.row + 1;
        }
    }
    free(rows);
    return result;
}

static int encode_candidate(const uint8_t *raw, size_t n, uint8_t *out, size_t capacity,
                            int level, int memory, int strategy, size_t *out_size) {
    if (!capacity) return PNG_OPT_UNCHANGED;
    z_stream zs = {0};
    int rc = deflateInit2(&zs, level, Z_DEFLATED, 15, memory, strategy);
    if (rc != Z_OK) return rc == Z_MEM_ERROR ? PNG_OPT_NOMEM : PNG_OPT_ERROR;
    zs.next_in = (Bytef *)raw;
    zs.avail_in = (uInt)n;
    zs.next_out = out;
    zs.avail_out = (uInt)capacity;
    rc = deflate(&zs, Z_FINISH);
    if (rc == Z_STREAM_END) *out_size = (size_t)zs.total_out;
    deflateEnd(&zs);
    if (rc == Z_STREAM_END) return PNG_OPT_SMALLER;
    if (rc == Z_OK || rc == Z_BUF_ERROR) return PNG_OPT_UNCHANGED;
    return rc == Z_MEM_ERROR ? PNG_OPT_NOMEM : PNG_OPT_ERROR;
}
static int consider(const uint8_t *raw, size_t n, uint8_t **best, uint8_t **scratch,
                    size_t *capacity, int level, int memory, int strategy) {
    size_t actual = 0;
    int status = encode_candidate(raw, n, *scratch, *capacity, level, memory, strategy, &actual);
    if (status == PNG_OPT_SMALLER) {
        uint8_t *tmp = *best;
        *best = *scratch;
        *scratch = tmp;
        *capacity = actual - 1;
    }
    return status;
}

int png_optimize(const uint8_t *in, size_t len, int mode, uint8_t **output, size_t *output_len) {
    if (!output || !output_len) return PNG_OPT_ERROR;
    *output = NULL;
    *output_len = 0;
    if (!in) return PNG_OPT_INVALID;
    if (len > FILE_LIMIT) return PNG_OPT_LIMIT;

    parsed_png p = {0};
    int status = parse_png(in, len, &p);
    if (status != PNG_OPT_UNCHANGED) return status;
    uint8_t *stream = NULL, *raw = NULL, *best = NULL, *scratch = NULL, *alt = NULL;
    stream = malloc(p.stream_size);
    raw = malloc(p.raw_size + 1);
    if (!stream || !raw) { status = PNG_OPT_NOMEM; goto cleanup; }
    for (size_t pos = p.first, stream_pos = 0; pos < p.end;) {
        size_t n = read_be(in + pos);
        memcpy(stream + stream_pos, in + pos + 8, n);
        pos += n + 12;
        stream_pos += n;
    }
    status = inflate_exact(stream, p.stream_size, raw, p.raw_size);
    free(stream); stream = NULL;
    if (status != PNG_OPT_UNCHANGED) goto cleanup;
    status = validate_raw(raw, &p);
    if (status != PNG_OPT_UNCHANGED) goto cleanup;

    size_t capacity = p.end - p.first - 13;
    if (!capacity) goto cleanup;
    best = malloc(capacity);
    scratch = malloc(capacity);
    if (!best || !scratch) { status = PNG_OPT_NOMEM; goto cleanup; }
    int found = 0;
    /* Higher presets are supersets of lower presets. Every buffer has the
     * original capacity; subsequent trials may only shrink the best result. */
#define TRY(data, level, memory, strategy) do { \
    status = consider((data), p.raw_size, &best, &scratch, &capacity, (level), (memory), (strategy)); \
    if (status < 0) goto cleanup; \
    if (status == PNG_OPT_SMALLER) found = 1; \
} while (0)
    TRY(raw, 3, 8, Z_DEFAULT_STRATEGY);
    if (mode >= 1) {
        TRY(raw, 7, 8, Z_DEFAULT_STRATEGY);
        if (p.raw_size <= REFILTER_LIMIT) {
            alt = malloc(p.raw_size + 1);
            if (!alt || !refilter(raw, alt, &p, 0)) { status = PNG_OPT_NOMEM; goto cleanup; }
            TRY(alt, 7, 8, Z_DEFAULT_STRATEGY);
        }
    }
    if (mode >= 2) {
        TRY(raw, 9, 9, Z_DEFAULT_STRATEGY);
        TRY(raw, 9, 9, Z_FILTERED);
        if (alt) {
            TRY(alt, 9, 9, Z_DEFAULT_STRATEGY);
            TRY(alt, 9, 9, Z_FILTERED);
            TRY(alt, 9, 9, Z_RLE);
            if (p.raw_size <= FIXED_FILTER_LIMIT) {
                if (!refilter(raw, alt, &p, 1)) { status = PNG_OPT_NOMEM; goto cleanup; }
                TRY(alt, 9, 9, Z_DEFAULT_STRATEGY);
                TRY(alt, 9, 9, Z_FILTERED);
            }
        }
    }
#undef TRY
#if defined(PNG_WITH_ZOPFLI) && PNG_WITH_ZOPFLI
    if (mode >= 2 && capacity && p.raw_size <= ZOPFLI_LIMIT && zopfli_has_headroom()) {
        const uint8_t *zopfli_input = raw;
        if (found && alt) {
            /* Reuse the winning filtering strategy, not an arbitrary
             * variant. The final independent inflate/compare still runs. */
            if (inflate_exact(best, capacity + 1, alt, p.raw_size) != PNG_OPT_UNCHANGED) {
                status = PNG_OPT_ERROR;
                goto cleanup;
            }
            zopfli_input = alt;
        }
        ZopfliOptions options;
        ZopfliInitOptions(&options);
        options.numiterations = 10;
        uint8_t *zopfli_output = NULL;
        size_t zopfli_size = 0;
        ZopfliZlibCompress(&options, zopfli_input, p.raw_size, &zopfli_output, &zopfli_size);
        if (zopfli_output && zopfli_size && zopfli_size <= capacity) {
            memcpy(best, zopfli_output, zopfli_size);
            capacity = zopfli_size - 1;
            found = 1;
        }
        free(zopfli_output);
    }
#endif
    free(alt); alt = NULL;
    free(scratch); scratch = NULL;
    status = PNG_OPT_UNCHANGED;
    if (!found) goto cleanup;
    const size_t best_size = capacity + 1;
    alt = malloc(p.raw_size + 1);
    if (!alt) { status = PNG_OPT_NOMEM; goto cleanup; }
    status = inflate_exact(best, best_size, alt, p.raw_size);
    if (status != PNG_OPT_UNCHANGED) { status = PNG_OPT_ERROR; goto cleanup; }
    status = compare_samples(raw, alt, &p);
    if (status != PNG_OPT_UNCHANGED) goto cleanup;
    free(raw); raw = NULL;
    free(alt); alt = NULL;
    size_t written_size = p.first + 12 + best_size + len - p.end;
    if (written_size >= len) { status = PNG_OPT_ERROR; goto cleanup; }
    uint8_t *result = malloc(written_size);
    if (!result) { status = PNG_OPT_NOMEM; goto cleanup; }
    memcpy(result, in, p.first);
    uint8_t *chunk = result + p.first;
    write_be(chunk, (uint32_t)best_size);
    memcpy(chunk + 4, "IDAT", 4);
    memcpy(chunk + 8, best, best_size);
    write_be(chunk + 8 + best_size, (uint32_t)crc32(0, chunk + 4, (uInt)(best_size + 4)));
    memcpy(chunk + 12 + best_size, in + p.end, len - p.end);
    *output = result;
    *output_len = written_size;
    status = PNG_OPT_SMALLER;

cleanup:
    free(stream);
    free(raw);
    free(best);
    free(scratch);
    free(alt);
    return status;
}
