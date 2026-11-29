/* Generated demarshallers for every server -> client SPICE message, the first parser that
   untrusted network data reaches. Input: [channel][message type, 2 bytes LE][payload]. */
#include <config.h>
#include "common/demarshallers.h"
#include <setjmp.h>
#include <stdlib.h>
#include <string.h>

extern jmp_buf fuzz_abort;

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    if (size < 3) return 0;
    uint8_t channel = data[0] % 16;
    uint16_t type = (uint16_t)(data[1] | data[2] << 8);
    size_t length = size - 3;
    /* A separate heap copy, so ASan catches reads past the message. */
    uint8_t *message = malloc(length ? length : 1);
    memcpy(message, data + 3, length);
    spice_parse_channel_func_t parse = spice_get_server_channel_parser(channel, NULL);
    if (setjmp(fuzz_abort)) { free(message); return 0; }
    if (parse) {
        message_destructor_t release = NULL;
        size_t parsed_size = 0;
        uint8_t *parsed = parse(message, message + length, type, 0, &parsed_size, &release);
        if (parsed && release) release(parsed);
    }
    free(message);
    return 0;
}
