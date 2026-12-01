/* Compute-only load: every thread runs AVX2 FMAs on registers until it is killed, with no memory traffic. It is the
 * control for membench-readbw.c's memory load in decode-under-load.sh: the same CPUs busy and the package's power up,
 * without the reads. Each of the eight chains converges to 1.0 (a * 0.9999999 + 1e-7), so no value overflows or goes
 * denormal; a volatile store now and then keeps the loop from being optimized away. */
#include <immintrin.h>
#include <stdint.h>

static volatile double sink;

int main(void)
{
#pragma omp parallel
	{
		const __m256d m = _mm256_set1_pd(0.9999999), c = _mm256_set1_pd(1e-7);
		__m256d a0 = _mm256_set1_pd(1.0), a1 = a0, a2 = a0, a3 = a0, a4 = a0, a5 = a0, a6 = a0, a7 = a0;
		for (uint64_t i = 0;; ++i) {
			a0 = _mm256_fmadd_pd(a0, m, c);
			a1 = _mm256_fmadd_pd(a1, m, c);
			a2 = _mm256_fmadd_pd(a2, m, c);
			a3 = _mm256_fmadd_pd(a3, m, c);
			a4 = _mm256_fmadd_pd(a4, m, c);
			a5 = _mm256_fmadd_pd(a5, m, c);
			a6 = _mm256_fmadd_pd(a6, m, c);
			a7 = _mm256_fmadd_pd(a7, m, c);
			if ((i & ((UINT64_C(1) << 26) - 1)) == 0) {
				double v[4];
				_mm256_storeu_pd(v, _mm256_add_pd(_mm256_add_pd(_mm256_add_pd(a0, a1), _mm256_add_pd(a2, a3)),
				                                  _mm256_add_pd(_mm256_add_pd(a4, a5), _mm256_add_pd(a6, a7))));
				sink = v[0];
			}
		}
	}
	return 0;
}
