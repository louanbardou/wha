/* A quieter burst opens a sensitive gate and not an insensitive one. */
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include "../src/gate.h"
static int kept(int32_t margin)
{
	struct gate g;
	int16_t pcm[GATE_FRAME];
	bool opened;
	int n = 0;

	gate_init(&g);
	g.on_cdb = margin;
	srand(7);
	for (int f = 0; f < 700; f++) {
		/* noise of amplitude 30; from frame 300 a square wave about 11 dB stronger */
		for (int i = 0; i < GATE_FRAME; i++) {
			pcm[i] = rand() % 61 - 30;
			if (f >= 300 && f < 500) {
				pcm[i] += (i / 20) % 2 ? 60 : -60;
			}
		}
		bool open = gate_process(&g, pcm, &opened);
		if (f >= 300 && f < 500) {
			n += open;
		}
	}
	return n;
}
int main(void)
{
	int sensitive = kept(500), normal = kept(800), deaf = kept(1800);

	printf("frames open out of 200: 5 dB=%d, 8 dB=%d, 18 dB=%d\n", sensitive, normal, deaf);
	assert(sensitive > 80 && deaf == 0);
	puts("OK");
	return 0;
}
