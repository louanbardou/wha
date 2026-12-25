/*
 * What the bracelet does. Priority: pause > still > mark.
 * OFF: not asked to record, or charging. LISTEN: microphone on, taps counted.
 * STILL: no motion for 10 min, microphone off. PAUSE: 30 min after exactly 3 taps,
 * microphone off, taps still counted: 3 taps again end that pause. A reboot forgets
 * the pause.
 * Portable, tested on the host.
 */
#ifndef MODE_H
#define MODE_H
#include <stdbool.h>
#include <stdint.h>
#include "taps.h"

#ifndef MODE_STILL_MS
#define MODE_STILL_MS (10 * 60 * 1000)
#endif
#ifndef MODE_PAUSE_MS
#define MODE_PAUSE_MS (30 * 60 * 1000)
#endif
#define MODE_PAUSE_MAX_S (4 * 3600) /* asked by the app */

enum mode_state { MODE_OFF, MODE_LISTEN, MODE_STILL, MODE_PAUSE };

struct mode {
	enum mode_state state;
	struct taps taps;
	int64_t moved, pause_end; /* pause_end 0: no pause */
	int64_t mark_at;          /* set when mode_step returns true */
	bool by_taps;             /* the running pause was started by taps */
};

struct mode_input {
	bool wanted;      /* recording asked for and not charging */
	bool motion, tap; /* from the sensor since the last call */
};

/* Pause asked by the app: seconds from now, 0 ends the pause (taps cannot end this one).
 * Takes effect at the next mode_step. */
static inline void mode_pause(struct mode *m, uint32_t seconds, int64_t now)
{
#ifdef MODE_SIMPLE
	(void)m, (void)seconds, (void)now; /* no pause in the simple variant */
	return;
#endif
	if (!seconds && !m->pause_end) {
		return;
	}
	if (seconds > MODE_PAUSE_MAX_S) {
		seconds = MODE_PAUSE_MAX_S;
	}
	m->pause_end = seconds ? now + (int64_t)seconds * 1000 : 0;
	m->by_taps = false;
	taps_reset(&m->taps);
}

/* Call on every sensor event and at least every 100 ms while a series or a delay runs.
 * Returns true when a moment is to be marked (at mark_at). */
static inline bool mode_step(struct mode *m, struct mode_input in, int64_t now)
{
	bool mark = false;

#ifdef MODE_SIMPLE
	/* A tap is only a movement: nothing is counted, marked or paused. */
	in.motion = in.motion || in.tap;
	in.tap = false;
#endif
	if (m->pause_end && now >= m->pause_end) {
		m->pause_end = 0;
		m->state = MODE_OFF; /* recording resumes below, with a fresh still delay */
	}
	if (m->pause_end) {
		m->state = in.wanted ? MODE_PAUSE : MODE_OFF; /* the delay runs either way */
		if (!in.wanted || !m->by_taps) {
			taps_reset(&m->taps);
			return false;
		}
		if ((in.tap ? taps_tap(&m->taps, now) : taps_tick(&m->taps, now)) == TAP_PAUSE) {
			m->pause_end = 0; /* second triple tap: recording again */
			m->state = MODE_LISTEN;
			m->moved = now;
			taps_reset(&m->taps);
		}
		return false;
	}
	if (!in.wanted) {
		m->state = MODE_OFF;
		taps_reset(&m->taps);
		return false;
	}
	if (m->state == MODE_OFF || m->state == MODE_PAUSE) {
		m->state = MODE_LISTEN;
		m->moved = now;
		return false;
	}
	if (m->state == MODE_STILL) {
		if (!in.motion && !in.tap) {
			return false;
		}
		/* Taps are not detected while still: the movement that wakes may be
		 * the first one. Alone it counts for nothing. */
		m->state = MODE_LISTEN;
		m->moved = now;
		taps_reset(&m->taps);
#ifndef MODE_SIMPLE
		(void)taps_tap(&m->taps, now);
#endif
		return false;
	}
	enum tap_event e = in.tap ? taps_tap(&m->taps, now) : taps_tick(&m->taps, now);

	if (e == TAP_MARK) {
		mark = true;
		m->mark_at = m->taps.second;
	} else if (e == TAP_PAUSE) {
		m->pause_end = now + MODE_PAUSE_MS;
		m->by_taps = true;
		m->state = MODE_PAUSE;
		taps_reset(&m->taps);
		return false;
	}
	if (in.motion || in.tap) {
		m->moved = now;
	} else if (now - m->moved >= MODE_STILL_MS) {
		m->state = MODE_STILL;
		taps_reset(&m->taps);
	}
	return mark;
}
#endif
