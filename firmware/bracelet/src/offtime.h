/*
 * Session time spent with the microphone off. The receiver dates a frame as
 * session + index * FRAME_US: the position must advance by that time. The
 * remainder is carried over, so many short stops do not drift.
 * Portable, tested on the host.
 */
#ifndef OFFTIME_H
#define OFFTIME_H
#include <stdbool.h>
#include <stdint.h>

#define FRAME_US 19840 /* 320 samples at 32e6 / 31 / 64 Hz, exactly */
#define SAMPLE_US 62

struct offtime {
	bool off;
	int64_t since, carry; /* microseconds */
	uint32_t total;       /* frames, in this session, ended periods only */
};

static inline void offtime_reset(struct offtime *o)
{
	*o = (struct offtime){0};
}

static inline void offtime_begin(struct offtime *o, int64_t now_us)
{
	if (!o->off) {
		o->off = true;
		o->since = now_us;
	}
}

/* Frames of the period in progress, 0 if the microphone is on. */
static inline uint32_t offtime_pending(const struct offtime *o, int64_t now_us)
{
	int64_t d = o->off ? now_us - o->since + o->carry : 0;

	return d > 0 ? d / FRAME_US : 0;
}

/* now_us: time of the first sample heard again. Returns the frames to skip. */
static inline uint32_t offtime_end(struct offtime *o, int64_t now_us)
{
	if (!o->off) {
		return 0;
	}
	uint32_t n = offtime_pending(o, now_us);
	int64_t rest = now_us - o->since + o->carry - (int64_t)n * FRAME_US;

	o->carry = rest < -FRAME_US ? -FRAME_US : rest;
	o->off = false;
	o->total += n;
	return n;
}
#endif
