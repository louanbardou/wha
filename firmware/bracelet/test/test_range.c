/* The user margin must keep working far above 20 dB (no low ceiling). */
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include "../src/gate.h"
static int gap(int32_t margin, int amplitude)
{
	struct gate g;
	int16_t pcm[GATE_FRAME];
	bool opened;

	gate_init(&g);
	g.on_cdb = margin;
	srand(3);
	for (int f = 0; f < 600; f++) {
		for (int i = 0; i < GATE_FRAME; i++) {
			pcm[i] = rand() % (2 * amplitude + 1) - amplitude;
		}
		gate_process(&g, pcm, &opened);
	}
	return g.threshold - g.floor;
}
int main(void)
{
	for (int db = 5; db <= 40; db += 5) {
		printf("%d dB -> actual gap %.1f dB (quiet room), %.1f dB (loud noise)\n", db,
		       gap(db * 100, 40) / 100.0, gap(db * 100, 600) / 100.0);
		assert(gap(db * 100, 40) == db * 100);
	}
	/* minimum level: ADDED to the adaptive threshold, the higher of the two applies */
	{
		const int amplitudes[] = {40, 600};
		const int minimums[] = {0, 50, 75};

		for (int k = 0; k < 2; k++) {
			int adaptive = 0;

			for (int m = 0; m < 3; m++) {
				struct gate g;
				int16_t pcm[GATE_FRAME];
				bool opened;

				gate_init(&g);
				g.fixed_cdb = minimums[m] ? (minimums[m] - 102) * 100 : 0;
				srand(3);
				for (int f = 0; f < 600; f++) {
					for (int i = 0; i < GATE_FRAME; i++) {
						pcm[i] = rand() % (2 * amplitudes[k] + 1) - amplitudes[k];
					}
					gate_process(&g, pcm, &opened);
				}
				if (!m) {
					adaptive = g.threshold;
				}
				int expected = minimums[m] && g.fixed_cdb > adaptive ? g.fixed_cdb : adaptive;

				printf("noise %.0f dB, minimum %d: applied threshold %.0f dB (adaptive alone %.0f)\n",
				       g.level / 100.0 + 102, minimums[m], g.threshold / 100.0 + 102, adaptive / 100.0 + 102);
				assert(g.threshold == expected && !g.open); /* steady noise never opens */
			}
		}
	}
	puts("OK");
	return 0;
}
