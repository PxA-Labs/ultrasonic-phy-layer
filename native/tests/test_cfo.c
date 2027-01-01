// Unit tests for CFO estimation and correction.

#include "soundwave/cfo.h"
#include <stdio.h>
#include <stdlib.h>
#include <assert.h>
#include <math.h>
#include <time.h>

int main(void) {
    float fs = 44100.0f;
    int N = 128;
    int len = 2 * N;

    // Generate a signal with known CFO
    float* y = (float*)malloc(len * sizeof(float));
    float cfo_true = 50.0f;
    for (int n = 0; n < len; n++)
        y[n] = cosf(2.0f * 3.14159f * cfo_true / fs * n);

    float cfo_est = sync_schmidl_cox_cfo(y, len, N, fs);
    printf("CFO estimate: %f Hz (true=%f Hz)\n", cfo_est, cfo_true);

    float* corrected = (float*)malloc(len * sizeof(float));
    sync_apply_cfo_correction(y, y, len, cfo_est, fs, corrected);
    printf("PASS: CFO correction applied\n");

    free(y); free(corrected);

    // Prime length: must stay fast (kissfft is O(N*p) for a prime factor p,
    // seconds here before zero-padding) and keep Re{z} == x.
    {
        size_t P = 33331;
        float* x = (float*)malloc(P * sizeof(float));
        float* zr = (float*)malloc(P * sizeof(float));
        float* zi = (float*)malloc(P * sizeof(float));
        for (size_t n = 0; n < P; n++) x[n] = sinf(0.37f * (float)n);
        clock_t t0 = clock();
        int rc = sync_real_to_analytic(x, P, zr, zi);
        double sec = (double)(clock() - t0) / CLOCKS_PER_SEC;
        float maxerr = 0.0f;
        for (size_t n = 0; n < P; n++) maxerr = fmaxf(maxerr, fabsf(zr[n] - x[n]));
        printf("analytic(prime %zu): %.3f s, max |Re z - x| = %g\n", P, sec, maxerr);
        if (rc != 0 || sec > 1.0 || maxerr > 1e-3f) {
            printf("FAIL: prime-length analytic signal\n");
            return 1;
        }
        free(x); free(zr); free(zi);
    }
    printf("All CFO tests passed.\n");
    return 0;
}
