/* Shared libFuzzer support for spice-common decoders.
   The decoders report corrupt input through a noreturn error callback; the harness jumps back
   to the fuzz entry point and frees every allocation the decoder made for that input. */
#pragma once
#include <setjmp.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* Defined in fuzz-log.c: spice_error()/spice_assert() failures jump here as well, so the
   decoders' own abort-on-corrupt-input checks reject an input instead of ending the run. */
extern jmp_buf fuzz_abort;
enum { FUZZ_MAX_ALLOCS = 4096 };
static void *fuzz_allocs[FUZZ_MAX_ALLOCS];
static int fuzz_nallocs;

static void *fuzz_malloc(size_t size)
{
    if (fuzz_nallocs == FUZZ_MAX_ALLOCS || size > (64u << 20)) longjmp(fuzz_abort, 1);
    void *p = malloc(size ? size : 1);
    if (!p) longjmp(fuzz_abort, 1);
    fuzz_allocs[fuzz_nallocs++] = p;
    return p;
}

static void fuzz_free(void *p)
{
    for (int i = 0; i < fuzz_nallocs; i++) {
        if (fuzz_allocs[i] == p) { fuzz_allocs[i] = fuzz_allocs[--fuzz_nallocs]; free(p); return; }
    }
    abort(); /* freeing memory the decoder never allocated */
}

static void fuzz_free_all(void)
{
    while (fuzz_nallocs) free(fuzz_allocs[--fuzz_nallocs]);
}

/* Largest decoded image accepted, in pixels (keeps one input under the RSS limit). */
#define FUZZ_MAX_PIXELS (2048 * 2048)
