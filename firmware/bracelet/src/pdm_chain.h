/*
 * What the PDM samples go through: the nRF52840 PDM at its 1.280 MHz / 80 clock
 * gives 16000 Hz; the protocol dates frames at 32e6 / 31 / 64 = 500000 / 31 Hz.
 * The ratio is exactly 125 / 124. A 80 Hz high-pass (offset and slow drift of
 * the microphone) is followed by a polyphase interpolator (resample_table.h,
 * made by gen_resample.py). Integer only. Portable, tested on the host.
 */
#ifndef PDM_CHAIN_H
#define PDM_CHAIN_H
#include <stdbool.h>
#include <stdint.h>

#define PDM_TAPS 12
/* Largest output for n input samples. */
#define PDM_CHAIN_OUT(n) ((n) + (n) / 124 + 2)

struct pdm_chain {
	bool primed;
	int32_t x1, x2;
	int64_t y1, y2;             /* high-pass state, 8 fractional bits */
	int16_t line[2 * PDM_TAPS]; /* every sample twice: the window is contiguous */
	uint8_t at;
	uint8_t phase;              /* next output, in 1/125 of an input period */
};

void pdm_chain_reset(struct pdm_chain *c);
int16_t pdm_highpass(struct pdm_chain *c, int16_t in);
/* One input sample, 1 or 2 output samples. */
unsigned pdm_resample(struct pdm_chain *c, int16_t in, int16_t *out);
unsigned pdm_chain_run(struct pdm_chain *c, const int16_t *in, unsigned n, int16_t *out);
#endif
