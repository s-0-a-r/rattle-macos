#include <immintrin.h>
#include <stdio.h>
#include <stdint.h>

int main(void) {
    int avx2 = __builtin_cpu_supports("avx2");
    int bmi2 = __builtin_cpu_supports("bmi2");
    int fma = __builtin_cpu_supports("fma");
    printf("cpu_supports avx2=%d bmi2=%d fma=%d\n", avx2, bmi2, fma);

    int32_t a[8] = {1, 2, 3, 4, 5, 6, 7, 8};
    int32_t b[8] = {10, 20, 30, 40, 50, 60, 70, 80};
    int32_t out[8] = {0};

    __m256i va = _mm256_loadu_si256((const __m256i *)a);
    __m256i vb = _mm256_loadu_si256((const __m256i *)b);
    __m256i vc = _mm256_add_epi32(va, vb);
    _mm256_storeu_si256((__m256i *)out, vc);

    for (int i = 0; i < 8; i++) {
        int32_t expected = a[i] + b[i];
        if (out[i] != expected) {
            fprintf(stderr, "mismatch at %d: got %d expected %d\n", i, out[i], expected);
            return 1;
        }
    }
    printf("avx2 _mm256_add_epi32 ok:");
    for (int i = 0; i < 8; i++) {
        printf(" %d", out[i]);
    }
    printf("\n");
    return 0;
}
