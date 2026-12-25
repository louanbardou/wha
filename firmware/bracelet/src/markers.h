/*
 * Marked moments (2 taps) waiting for the receiver to confirm them, and the
 * value of the EVENTS characteristic. In RAM: a reboot
 * empties the queue, like the audio backlog. Not thread safe: the caller holds
 * a lock. Portable, tested on the host.
 */
#ifndef MARKERS_H
#define MARKERS_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define MARKERS_MAX 32
#define EVENTS_MARKERS 8 /* per value */
#define EVENTS_HEADER 9
#define EVENTS_MAX (EVENTS_HEADER + EVENTS_MARKERS * 12)

struct marker {
	uint32_t id, session, index;
};

struct markers {
	struct marker q[MARKERS_MAX]; /* oldest first from head */
	uint8_t head, count;
	uint8_t shown; /* how many of the oldest were in the last value */
	uint32_t next_id;
};

void markers_init(struct markers *m, uint32_t first_id);
/* Full: the oldest one is lost. */
void markers_add(struct markers *m, uint32_t session, uint32_t index);
/* Removes a confirmed marker. True: all those last sent are confirmed and others
 * wait, so a new value should be sent. */
bool markers_ack(struct markers *m, uint32_t id);
/* Writes the EVENTS value (as many markers as fit in cap, at most 8, oldest
 * first). Returns its length, 0 if cap is below the header. */
size_t markers_events(struct markers *m, uint8_t *out, size_t cap, uint8_t state,
		      uint16_t pause_s, uint32_t off_frames);
#endif
