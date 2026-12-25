/* Runs the gate on raw s16le 16 kHz stdin; prints one line per frame: kept(with 1 s preroll) open level floor. */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include "../src/gate.h"
#include "../src/preroll.h"
int main(void)
{
	static int16_t pcm[GATE_FRAME], back[GATE_FRAME];
	static char keep[400000], open_[400000];
	static int level[400000], floor_[400000];
	static struct preroll p;
	struct gate g;
	int n = 0, candidate_since = -1;
	double err = 0, sig = 0;

	gate_init(&g);
	preroll_reset(&p);
	while (fread(pcm, 2, GATE_FRAME, stdin) == GATE_FRAME && n < 400000) {
		bool opened;
		uint32_t idx;
		open_[n] = gate_process(&g, pcm, &opened);
		if (g.candidate && candidate_since < 0) candidate_since = n;
		if (opened) {
			/* what the delay line holds: 1 s before the sound began, and the confirmation time */
			int from = (candidate_since < 0 ? n : candidate_since) - PREROLL_FRAMES;
			for (int i = from; i < n; i++) if (i >= 0) keep[i] = 1;
		}
		if (!g.candidate) candidate_since = -1;
		keep[n] |= open_[n];
		level[n] = g.level;
		floor_[n] = g.floor;
		/* ADPCM round trip quality on the same audio */
		preroll_push(&p, n, pcm, 1);
		preroll_pop(&p, &idx, back);
		for (int i = 0; i < GATE_FRAME; i++) { sig += (double)pcm[i] * pcm[i]; err += (double)(pcm[i] - back[i]) * (pcm[i] - back[i]); }
		n++;
	}
	for (int i = 0; i < n; i++) printf("%d %d %d %d\n", keep[i], open_[i], level[i], floor_[i]);
	fprintf(stderr, "ADPCM signal/noise ratio %.1f dB\n", 10 * log10(sig / (err + 1)));
	return 0;
}
