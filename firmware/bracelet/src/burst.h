/*
 * When to send audio: frames are gathered, then the whole backlog is sent in one
 * go so that the radio can sleep in between. Portable, tested on the host.
 */
#ifndef BURST_H
#define BURST_H
#include <stdbool.h>
#include <stdint.h>

#define BURST_TAIL 4 /* about one packet: left for the next burst */

/* True: keep gathering. False: send now (and keep sending until drained). */
static inline bool burst_hold(bool *draining, uint32_t pending, int64_t since_ms,
			      uint32_t batch_frames, int64_t batch_ms)
{
	if (*draining && (pending == 0 || (pending < BURST_TAIL && since_ms < batch_ms))) {
		*draining = false;
	}
	if (!*draining && pending && (pending >= batch_frames || since_ms >= batch_ms)) {
		*draining = true;
	}
	return !*draining;
}
#endif
