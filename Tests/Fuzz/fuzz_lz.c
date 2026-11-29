/* LZ / LZ_PLT image decoder, driven the way canvas_get_lz() drives it for server images.
   Input: [palette entry count n][n * 4 palette bytes][LZ stream]. */
#include <config.h>
#include <stdarg.h>
#include "common/lz.h"
#include "common/draw.h"
#include "fuzz-support.h"

static SPICE_GNUC_NORETURN void usr_error(LzUsrContext *usr, const char *fmt, ...) { (void)usr; (void)fmt; longjmp(fuzz_abort, 1); }
static void usr_warn(LzUsrContext *usr, const char *fmt, ...) { (void)usr; (void)fmt; }
static void *usr_malloc(LzUsrContext *usr, int size) { (void)usr; return size < 0 ? NULL : fuzz_malloc((size_t)size); }
static void usr_free(LzUsrContext *usr, void *p) { (void)usr; fuzz_free(p); }
static int usr_more_space(LzUsrContext *usr, uint8_t **io) { (void)usr; (void)io; return 0; }
static int usr_more_lines(LzUsrContext *usr, uint8_t **lines) { (void)usr; (void)lines; return 0; }

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    if (size < 2 || size > (4u << 20)) return 0;
    size_t entries = data[0], palette_bytes = entries * 4;
    if (size < 1 + palette_bytes + 1) return 0;
    LzUsrContext usr = { usr_error, usr_warn, usr_warn, usr_malloc, usr_free, usr_more_space, usr_more_lines };
    SpicePalette *palette = malloc(sizeof(SpicePalette) + palette_bytes);
    palette->unique = 0; palette->num_ents = (uint16_t)entries;
    memcpy(palette->ents, data + 1, palette_bytes);
    size_t length = size - 1 - palette_bytes;
    uint8_t *stream = malloc(length);
    memcpy(stream, data + 1 + palette_bytes, length);
    if (setjmp(fuzz_abort)) { fuzz_free_all(); free(stream); free(palette); return 0; }
    LzContext *lz = lz_create(&usr);
    LzImageType type; int width, height, pixels, top_down;
    if (lz) {
        lz_decode_begin(lz, stream, (unsigned)length, &type, &width, &height, &pixels, &top_down, palette);
        LzImageType as = LZ_IMAGE_TYPE_INVALID; int bpp = 4;
        switch (type) {
        case LZ_IMAGE_TYPE_RGBA: as = LZ_IMAGE_TYPE_RGBA; break;
        case LZ_IMAGE_TYPE_RGB32: case LZ_IMAGE_TYPE_RGB24: case LZ_IMAGE_TYPE_PLT1_LE: case LZ_IMAGE_TYPE_PLT1_BE:
        case LZ_IMAGE_TYPE_PLT4_LE: case LZ_IMAGE_TYPE_PLT4_BE: case LZ_IMAGE_TYPE_PLT8: as = LZ_IMAGE_TYPE_RGB32; break;
        case LZ_IMAGE_TYPE_A8: as = LZ_IMAGE_TYPE_A8; bpp = 1; break;
        case LZ_IMAGE_TYPE_RGB16: if (width & 1) { as = LZ_IMAGE_TYPE_RGB16; bpp = 2; } else as = LZ_IMAGE_TYPE_RGB32; break;
        default: break;
        }
        /* The client's checks before allocating: plain LZ must have exactly width*height pixels. */
        int palette_type = type >= LZ_IMAGE_TYPE_PLT1_LE && type <= LZ_IMAGE_TYPE_PLT8;
        if (as != LZ_IMAGE_TYPE_INVALID && width > 0 && height > 0 && pixels > 0
            && (int64_t)width * height <= FUZZ_MAX_PIXELS && pixels <= 4 * FUZZ_MAX_PIXELS
            && (palette_type || pixels == width * height)) {
            /* Same layout as alloc_lz_image_surface(): stride from gross pixels, 4-byte aligned. */
            int stride = ((pixels / height) * bpp + 3) & ~3;
            uint8_t *dest = fuzz_malloc((size_t)stride * height);
            lz_decode(lz, as, dest);
        }
    }
    fuzz_free_all();
    free(stream); free(palette);
    return 0;
}
