/* replay_taps RECORDING.txt: lines "x y z" at 416 Hz. Prints the series that knock.h
 * and taps.h make of it (the samples of a tools/tap_tuner.py recording, one per line). */
#include <stdio.h>
#include "../src/knock.h"
#include "../src/taps.h"

int main(int argc, char **argv)
{
	FILE *f = fopen(argv[1], "r");
	struct knock k = {0};
	struct taps t = {0};
	int x, y, z, knocks = 0, size[8] = {0};
	long i = 0;

	while (f && fscanf(f, "%d %d %d", &x, &y, &z) == 3) {
		int64_t now = i++ * 1000 / KNOCK_HZ;
		int16_t s[3] = {x, y, z};
		uint8_t had = t.count;

		(void)taps_tick(&t, now);
		if (had && !t.count) {
			size[had]++;
		}
		if (knock_sample(&k, s, 7, 1, TAP_MIN_GAP_MS)) {
			(void)taps_tap(&t, now);
			knocks++;
		}
	}
	size[t.count]++;
	printf("knocks %d | alone %d double %d triple %d four+ %d\n", knocks, size[1], size[2], size[3], size[4]);
	return !f;
}
