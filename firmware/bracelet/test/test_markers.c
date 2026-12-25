/* Marker queue and EVENTS value, time-off accounting. */
#include <assert.h>
#include <stdio.h>
#include "../src/markers.h"
#include "../src/offtime.h"

static uint32_t le32(const uint8_t *p)
{
	return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24;
}

static void queue(void)
{
	static struct markers m;
	uint8_t v[EVENTS_MAX];

	markers_init(&m, 100);
	assert(markers_events(&m, v, sizeof(v), 3, 1799, 0x01020304) == 9);
	assert(v[0] == 1 && v[1] == 3 && v[2] == 7 && v[3] == 7 && le32(v + 4) == 0x01020304 && !v[8]);
	assert(!markers_ack(&m, 100));
	markers_add(&m, 7, 500);
	assert(markers_events(&m, v, sizeof(v), 1, 0, 0) == 21);
	assert(v[8] == 1 && le32(v + 9) == 100 && le32(v + 13) == 7 && le32(v + 17) == 500);
	assert(!markers_ack(&m, 99) && m.count == 1);
	assert(!markers_ack(&m, 100) && m.count == 0); /* nothing else waits */

	/* 32 places, oldest first, the oldest lost when full */
	for (int i = 0; i < 40; i++) {
		markers_add(&m, 7, i);
	}
	assert(m.count == 32);
	assert(markers_events(&m, v, sizeof(v), 1, 0, 0) == EVENTS_MAX && v[8] == 8);
	assert(le32(v + 17) == 8 && le32(v + 17 + 7 * 12) == 15);
	/* unconfirmed ones come again */
	assert(markers_events(&m, v, sizeof(v), 1, 0, 0) == EVENTS_MAX && le32(v + 17) == 8);
	uint32_t first = le32(v + 9);

	for (int i = 7; i > 0; i--) { /* any order */
		assert(!markers_ack(&m, first + i));
	}
	assert(markers_ack(&m, first)); /* all sent are confirmed and others wait */
	assert(m.count == 24 && !markers_ack(&m, first));
	assert(markers_events(&m, v, sizeof(v), 1, 0, 0) == EVENTS_MAX && le32(v + 17) == 16);
	/* a marker not yet sent may be confirmed without asking for a new value */
	assert(!markers_ack(&m, le32(v + 9) + 20) && m.count == 23);
	/* small values: fewer markers, never a cut one */
	assert(markers_events(&m, v, 20, 1, 0, 0) == 9 && !v[8]);
	assert(markers_events(&m, v, 44, 1, 0, 0) == 33 && v[8] == 2);
	assert(markers_events(&m, v, 8, 1, 0, 0) == 0);
}

static void off(void)
{
	struct offtime o;

	offtime_reset(&o);
	assert(offtime_end(&o, 5000) == 0);
	offtime_begin(&o, 1000000);
	offtime_begin(&o, 9000000); /* already off: the start stays */
	assert(offtime_pending(&o, 1000000 + 100 * FRAME_US) == 100);
	/* one hour off */
	assert(offtime_end(&o, 1000000 + 3600000000LL) == 3600000000LL / FRAME_US);
	assert(!o.off && o.total == 181451 && offtime_pending(&o, 1LL << 40) == 0);
	/* many short periods: the remainders add up instead of being lost */
	offtime_reset(&o);
	int64_t t = 0;

	for (int i = 0; i < 1000; i++) {
		offtime_begin(&o, t);
		t += 30000; /* 1.5 frame */
		offtime_end(&o, t);
		t += 1000000;
	}
	assert(o.total == 1000 * 30000 / FRAME_US);
	/* a first sample dated just before the start does not go backwards */
	offtime_reset(&o);
	offtime_begin(&o, 100000);
	assert(offtime_end(&o, 90000) == 0 && o.carry == -10000);
}

int main(void)
{
	queue();
	off();
	puts("markers, time off: ok");
	return 0;
}
