/*
 * "Forget the paired device" without a computer: unplug and replug the charging
 * cable 5 times within 30 s in total, at any pace.
 * Portable, tested on the host.
 */
#ifndef GESTURE_H
#define GESTURE_H
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#define GESTURE_REPLUGS 5
#define GESTURE_TOTAL_MS 30000

struct gesture {
	bool plugged;
	uint8_t unplugs; /* remembered removals, oldest first */
	int64_t at[GESTURE_REPLUGS];
};

/* Call on every look at the cable. True once, at the fifth replug in time. */
static inline bool gesture_feed(struct gesture *g, bool plugged, int64_t now)
{
	if (plugged == g->plugged) {
		return false;
	}
	g->plugged = plugged;
	if (!plugged) {
		if (g->unplugs == GESTURE_REPLUGS) {
			memmove(g->at, g->at + 1, sizeof(g->at) - sizeof(g->at[0]));
			g->unplugs--;
		}
		g->at[g->unplugs++] = now;
		return false;
	}
	if (g->unplugs < GESTURE_REPLUGS || now - g->at[0] > GESTURE_TOTAL_MS) {
		return false;
	}
	g->unplugs = 0;
	return true;
}
#endif
