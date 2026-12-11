#ifndef PNG_CORE_H
#define PNG_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Adjusts PNG image data only. Pass 0 (fast), 1 (balanced) or 2 (max).
 * Own output with free() only for PNG_OPT_SMALLER; all other results return
 * a null output pointer. No candidate is returned without verification. */
enum {
    PNG_OPT_UNCHANGED = 0,
    PNG_OPT_SMALLER = 1,
    PNG_OPT_UNSUPPORTED = 2,
    PNG_OPT_LIMIT = 3,
    PNG_OPT_INVALID = -1,
    PNG_OPT_NOMEM = -2,
    PNG_OPT_ERROR = -3
};

int png_optimize(const uint8_t *input, size_t length, int mode,
                 uint8_t **output, size_t *output_length);

#ifdef __cplusplus
}
#endif
#endif
