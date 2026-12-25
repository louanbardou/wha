#include <string.h>
#include "pdm_chain.h"
#include "resample_table.h"

/* 2nd order Butterworth high-pass, 80 Hz at 16 kHz (as tools/live_all.py), Q30. */
#define B0 1050152231
#define B1 (-2100304461)
#define B2 1050152231
#define A1 (-2099786147)
#define A2 1027080952

static int16_t clip(int64_t v)
{
	return v > INT16_MAX ? INT16_MAX : v < INT16_MIN ? INT16_MIN : v;
}

void pdm_chain_reset(struct pdm_chain *c)
{
	memset(c, 0, sizeof(*c));
}

int16_t pdm_highpass(struct pdm_chain *c, int16_t in)
{
	if (!c->primed) { /* the offset is there from the first sample: no step */
		c->primed = true;
		c->x1 = c->x2 = in;
	}
	int64_t acc = ((int64_t)B0 * in + (int64_t)B1 * c->x1 + (int64_t)B2 * c->x2) * 256 -
		      (int64_t)A1 * c->y1 - (int64_t)A2 * c->y2;
	int64_t y = (acc + (1 << 29)) >> 30;

	c->x2 = c->x1;
	c->x1 = in;
	c->y2 = c->y1;
	c->y1 = y;
	return clip((y + 128) >> 8);
}

unsigned pdm_resample(struct pdm_chain *c, int16_t in, int16_t *out)
{
	unsigned n = 0, phase = c->phase;

	c->line[c->at] = c->line[c->at + PDM_TAPS] = in;
	c->at = (c->at + 1) % PDM_TAPS;
	const int16_t *window = &c->line[c->at]; /* oldest first */

	for (; phase < 125; phase += 124) {
		int32_t acc = 1 << 13;

		for (int i = 0; i < PDM_TAPS; i++) {
			acc += RESAMPLE[phase][i] * window[i];
		}
		out[n++] = clip(acc >> 14);
	}
	c->phase = phase - 125;
	return n;
}

unsigned pdm_chain_run(struct pdm_chain *c, const int16_t *in, unsigned n, int16_t *out)
{
	unsigned made = 0;

	for (unsigned i = 0; i < n; i++) {
		made += pdm_resample(c, pdm_highpass(c, in[i]), out + made);
	}
	return made;
}
