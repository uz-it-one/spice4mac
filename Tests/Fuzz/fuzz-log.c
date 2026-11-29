/* Replaces spice-common's log.c in the fuzzers. spice_error() and failed spice_assert()s
   abort the process in production (a deliberate stop on corrupt input); here they jump back to
   the fuzz entry point, so the fuzzer keeps looking for memory errors behind them. */
#include <config.h>
#include <setjmp.h>
#include "common/log.h"

jmp_buf fuzz_abort;

void spice_log(GLogLevelFlags log_level, const char *strloc, const char *function, const char *format, ...)
{
    (void)strloc; (void)function; (void)format;
    if (log_level & (G_LOG_LEVEL_ERROR | G_LOG_LEVEL_CRITICAL)) longjmp(fuzz_abort, 1);
}
