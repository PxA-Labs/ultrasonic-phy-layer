// soundwave-cli WAV reader: headers that lie about sizes, RIFF pad bytes.
// Explicit checks (not assert) so they also run in Release builds.

#include "wav_util.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0;
#define CHECK(c) do { if (!(c)) { printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #c); failures++; } } while (0)

static void put32(FILE* f, uint32_t v) { fwrite(&v, 4, 1, f); }
static void put16(FILE* f, uint16_t v) { fwrite(&v, 2, 1, f); }

// Mono 16-bit WAV: optional odd-sized LIST chunk, a data header claiming
// data_claim bytes, then n_real samples.
static void write_wav(const char* path, int odd_list, uint32_t data_claim, int n_real) {
    FILE* f = fopen(path, "wb");
    fwrite("RIFF", 1, 4, f); put32(f, 0); fwrite("WAVE", 1, 4, f);
    fwrite("fmt ", 1, 4, f); put32(f, 16);
    put16(f, 1); put16(f, 1); put32(f, 44100); put32(f, 88200); put16(f, 2); put16(f, 16);
    if (odd_list) { fwrite("LIST", 1, 4, f); put32(f, 3); fwrite("abc\0", 1, 4, f); }
    fwrite("data", 1, 4, f); put32(f, data_claim);
    for (int i = 0; i < n_real; i++) put16(f, (uint16_t)(i * 1000));
    fclose(f);
}

int main(void) {
    const char* path = "test_cli_wav.tmp.wav";
    float* s = NULL; size_t n = 0; uint32_t rate = 0;

    // Header claims 2,000,000 bytes, file holds 10 samples.
    write_wav(path, 0, 2000000, 10);
    CHECK(wav_read_mono(path, &s, &n, &rate) == 0);
    CHECK(n == 10);
    CHECK(rate == 44100);
    free(s); s = NULL;

    // Odd-sized chunk before data is followed by a pad byte.
    write_wav(path, 1, 20, 10);
    CHECK(wav_read_mono(path, &s, &n, &rate) == 0);
    CHECK(n == 10);
    if (s && n == 10) CHECK(s[1] > 0.0f && s[9] > 0.0f);
    free(s);

    remove(path);
    if (failures) return 1;
    printf("PASS: soundwave-cli WAV reader\n");
    return 0;
}
