/*
 * PDM chain: 16000 Hz in, 32e6 / 31 / 64 Hz out (125 for 124), offset removed,
 * speech band unchanged.
 */
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include "../src/pdm_chain.h"

#define N (124 * 400)

static int16_t in[N], out[PDM_CHAIN_OUT(N)];

/* Resampler alone against the exact sine: returns signal / error in dB. */
static double resample_snr(double hz, double *gain_db)
{
	struct pdm_chain c;
	unsigned made = 0;
	double signal = 0, error = 0, power = 0;

	pdm_chain_reset(&c);
	for (int i = 0; i < N; i++) {
		made += pdm_resample(&c, lrint(10000 * sin(2 * M_PI * hz * i / 16000)), out + made);
	}
	assert(made == N / 124 * 125);
	for (unsigned k = 100; k < made; k++) {
		double t = k * 124.0 / 125 - PDM_TAPS / 2; /* instant, in input samples */
		double want = 10000 * sin(2 * M_PI * hz * t / 16000);

		signal += want * want;
		power += (double)out[k] * out[k];
		error += (out[k] - want) * (out[k] - want);
	}
	*gain_db = 10 * log10(power / signal);
	return 10 * log10(signal / error);
}

/* Whole chain, block by block as the interrupt does: RMS of the AC part in dB re input. */
static double chain_db(double hz, int offset)
{
	struct pdm_chain c;
	unsigned made = 0;
	double sum = 0, square = 0;

	pdm_chain_reset(&c);
	for (int i = 0; i < N; i++) {
		in[i] = offset + (hz ? lrint(8000 * sin(2 * M_PI * hz * i / 16000)) : 0);
	}
	for (int i = 0; i < N; i += 256) {
		int n = N - i < 256 ? N - i : 256;
		unsigned got = pdm_chain_run(&c, in + i, n, out + made);

		assert(got <= PDM_CHAIN_OUT(256));
		made += got;
	}
	assert(made == N / 124 * 125);
	for (unsigned k = made / 2; k < made; k++) {
		sum += out[k];
	}
	double mean = sum / (made - made / 2);

	assert(fabs(mean) < 3);
	for (unsigned k = made / 2; k < made; k++) {
		square += (out[k] - mean) * (out[k] - mean);
	}
	return 10 * log10(square / (made - made / 2) / (8000.0 * 8000 / 2) + 1e-12);
}

int main(void)
{
	const double hz[] = {200, 1000, 3000, 4000, 6000};
	const double least_snr[] = {50, 50, 40, 30, 12};

	for (int i = 0; i < 5; i++) {
		double gain, snr = resample_snr(hz[i], &gain);

		printf("resample %4.0f Hz: gain %+.2f dB, error %.1f dB below\n", hz[i], gain, snr);
		assert(snr > least_snr[i] && gain < 0.1 && gain > (hz[i] <= 4000 ? -0.5 : -2.5));
	}
	assert(chain_db(0, 1300) < -60);          /* constant offset: silence from the first sample */
	assert(out[0] == 0 && out[50] == 0);
	assert(fabs(chain_db(1000, 1300)) < 0.1); /* offset gone, voice intact */
	assert(fabs(chain_db(80, 0) + 3) < 0.3);  /* corner */
	assert(chain_db(20, 0) < -22);
	/* full scale input does not wrap around */
	struct pdm_chain c;
	int16_t two[2];

	pdm_chain_reset(&c);
	for (int i = 0; i < 4000; i++) {
		unsigned n = pdm_chain_run(&c, &(int16_t){(i / 40) % 2 ? 32767 : -32768}, 1, two);

		for (unsigned k = 0; k < n; k++) {
			int phase = (i + 40 - 20) % 40; /* middle of a half period, after the delay */

			if (i > 400 && phase > 5 && phase < 10) {
				assert(abs(two[k]) > 15000);
			}
		}
	}
	puts("pdm chain: ok");
	return 0;
}
