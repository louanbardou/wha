/*
 * Tap series: 100 to 400 ms between two taps. 2 taps then 400 ms of quiet:
 * mark. 3 taps then 0.9 s without a 4th: pause. A 4th tap within that time
 * rejects the series (applause), which then lasts until 3 s of quiet.
 * Portable, tested on the host.
 */
#ifndef TAPS_H
#define TAPS_H
#include <stdint.h>

#define TAP_GAP_MS 400
#define TAP_MIN_GAP_MS 100 /* closer than this to the last one: the same knock */
#define TAP_CONFIRM_MS 900
#define TAP_REJECTED_MS 3000

/* The four delays, adjustable over USB until the next reboot (tools/tap_tuner.py). */
static int32_t taps_min_gap = TAP_MIN_GAP_MS, taps_max_gap = TAP_GAP_MS,
	       taps_confirm = TAP_CONFIRM_MS, taps_rejected = TAP_REJECTED_MS;

enum tap_event { TAP_NONE, TAP_MARK, TAP_PAUSE };

struct taps {
	int64_t last, second; /* last tap; time of the 2nd, which dates a mark */
	uint8_t count;        /* of the current series; 4: rejected */
};

static inline void taps_reset(struct taps *t)
{
	t->count = 0;
}

/* Ends a series that has been quiet long enough. */
static inline enum tap_event taps_tick(struct taps *t, int64_t now)
{
	int64_t gap = t->count >= 4 ? taps_rejected : t->count == 3 ? taps_confirm : taps_max_gap;

	if (!t->count || now - t->last <= gap) {
		return TAP_NONE;
	}
	enum tap_event e = t->count == 2 ? TAP_MARK : t->count == 3 ? TAP_PAUSE : TAP_NONE;

	t->count = 0;
	return e;
}

/* An event here is that of the previous series, ended before this tap. */
static inline enum tap_event taps_tap(struct taps *t, int64_t now)
{
	enum tap_event e = taps_tick(t, now);

	if (t->count && now - t->last < taps_min_gap) {
		return e;
	}
	t->last = now;
	if (t->count < 4 && ++t->count == 2) {
		t->second = now;
	}
	return e;
}
#endif
