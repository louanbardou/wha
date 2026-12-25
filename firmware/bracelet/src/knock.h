/*
 * A knock, seen in the raw acceleration (416 Hz, 2 g full scale): the change
 * between two samples, halved (the sensor's own slope filter), reaches the
 * threshold on a listened axis. Then deaf for a while: one knock rings.
 * Used instead of the sensor's own tap engine, which misses clear knocks.
 * Portable, tested on the host.
 */
#ifndef KNOCK_H
#define KNOCK_H
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

#define KNOCK_HZ 416

struct knock {
	int16_t before[3];
	bool started;
	uint16_t deaf; /* samples left */
};

/* ths in 62.5 mg steps; axes 4 X, 2 Y, 1 Z. */
static inline bool knock_sample(struct knock *k, const int16_t s[3], uint8_t ths, uint8_t axes,
				uint16_t deaf_ms)
{
	bool over = false;

	for (int i = 0; i < 3; i++) {
		/* 0.061 mg per step: |difference| / 2 >= ths * 62.5 mg */
		if (k->started && (axes & (4 >> i)) &&
		    (int32_t)abs(s[i] - k->before[i]) * 61 >= (int32_t)ths * 125000) {
			over = true;
		}
		k->before[i] = s[i];
	}
	k->started = true;
	if (k->deaf) {
		k->deaf--;
		return false;
	}
	if (over) {
		k->deaf = (uint32_t)deaf_ms * KNOCK_HZ / 1000; /* with this one: >= deaf_ms apart */
	}
	return over;
}
#endif
