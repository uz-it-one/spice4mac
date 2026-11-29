/* QUIC image decoder, driven the way canvas_get_quic() drives it for server images. */
#include <config.h>
#include <stdarg.h>
#include "common/quic.h"
#include "fuzz-support.h"

static SPICE_GNUC_NORETURN void usr_error(QuicUsrContext *usr, const char *fmt, ...) { (void)usr; (void)fmt; longjmp(fuzz_abort, 1); }
static void usr_warn(QuicUsrContext *usr, const char *fmt, ...) { (void)usr; (void)fmt; }
static void *usr_malloc(QuicUsrContext *usr, int size) { (void)usr; return size < 0 ? NULL : fuzz_malloc((size_t)size); }
static void usr_free(QuicUsrContext *usr, void *p) { (void)usr; fuzz_free(p); }
/* All data is passed up front, as in the client. */
static int usr_more_space(QuicUsrContext *usr, uint32_t **io, int rows) { (void)usr; (void)io; (void)rows; return 0; }
static int usr_more_lines(QuicUsrContext *usr, uint8_t **lines) { (void)usr; (void)lines; return 0; }

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    if (size < 8 || size > (4u << 20)) return 0;
    QuicUsrContext usr = { usr_error, usr_warn, usr_warn, usr_malloc, usr_free, usr_more_space, usr_more_lines };
    uint32_t *words = malloc(size / 4 * 4);
    memcpy(words, data, size / 4 * 4);
    if (setjmp(fuzz_abort)) { fuzz_free_all(); free(words); return 0; }
    QuicContext *quic = quic_create(&usr);
    QuicImageType type; int width, height;
    if (quic && quic_decode_begin(quic, words, (unsigned)(size / 4), &type, &width, &height) == QUIC_OK
        && width > 0 && height > 0 && (int64_t)width * height <= FUZZ_MAX_PIXELS) {
        QuicImageType as = QUIC_IMAGE_TYPE_INVALID; int bpp = 4;
        switch (type) {
        case QUIC_IMAGE_TYPE_RGBA: as = QUIC_IMAGE_TYPE_RGBA; break;
        case QUIC_IMAGE_TYPE_RGB32: case QUIC_IMAGE_TYPE_RGB24: as = QUIC_IMAGE_TYPE_RGB32; break;
        /* The client expands 16-bit images for 32-bit surfaces and keeps them otherwise. */
        case QUIC_IMAGE_TYPE_RGB16: if (width & 1) { as = QUIC_IMAGE_TYPE_RGB16; bpp = 2; } else as = QUIC_IMAGE_TYPE_RGB32; break;
        default: break;
        }
        if (as != QUIC_IMAGE_TYPE_INVALID) {
            int stride = (width * bpp + 3) & ~3;
            uint8_t *dest = fuzz_malloc((size_t)stride * height);
            quic_decode(quic, as, dest, stride);
        }
    }
    fuzz_free_all();
    free(words);
    return 0;
}
