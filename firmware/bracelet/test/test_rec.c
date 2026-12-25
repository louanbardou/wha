/* cc -I../src -o /tmp/test_rec test_rec.c ../src/store.c */
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "../src/rec.h"
#include "../src/store.h"

static uint8_t disk[STORE_BLOCKS][STORE_BLOCK];
static int rd(uint32_t b, void *d) { memcpy(d, disk[b], STORE_BLOCK); return 0; }
static int wr(uint32_t b, const void *s) { memcpy(disk[b], s, STORE_BLOCK); return 0; }

int main(void)
{
	assert(rec_wanted(true, false));
	assert(!rec_wanted(true, true) && !rec_wanted(false, false));

	/* B2: 5 V cuts the mic after the grace, a tool with the port open is developer mode */
	assert(!rec_charging(false, false, false, 99999));
	assert(!rec_charging(true, false, false, CHARGE_GRACE_MS - 1));
	assert(rec_charging(true, false, false, CHARGE_GRACE_MS));
	assert(rec_charging(true, true, false, 5000));  /* computer that only charges */
	assert(rec_charging(true, false, true, 5000));  /* not configured: a charger */
	assert(!rec_charging(true, true, true, 99999)); /* developer mode */
	assert(rec_wanted(true, rec_charging(false, false, false, 0))); /* unplugged: resumes */

	/* started 3 s after boot, time received 100 s after boot */
	int64_t off = clock_offset(1800000100, 100000000);
	assert(clock_at(off, 3000000) == 1800000003);
	assert(!clock_valid(0) && !clock_valid(SESSION_PROVISIONAL | 5) && clock_valid(1800000000));

	assert(!stalled(0, 1000000) && !stalled(1000, 1000 + STALL_MS) && stalled(1000, 1001 + STALL_MS));

	struct micwatch w = {0};
	assert(micwatch_step(&w, true, 10, 1000) == MIC_FINE);
	assert(micwatch_step(&w, true, 11, 9000) == MIC_FINE);
	assert(micwatch_step(&w, true, 11, 14000) == MIC_RESTART);
	assert(micwatch_step(&w, true, 11, 19000) == MIC_RESTART);
	assert(micwatch_step(&w, true, 11, 24000) == MIC_RESTART);
	assert(micwatch_step(&w, true, 11, 29000) == MIC_REBOOT);
	assert(micwatch_step(&w, true, 12, 30000) == MIC_FINE && w.restarts == 0);
	assert(micwatch_step(&w, false, 12, 90000) == MIC_FINE);
	assert(micwatch_step(&w, true, 12, 99000) == MIC_FINE); /* a fresh delay after a pause */

	/* audio kept before the time was known takes the real session id */
	static const struct store_flash f = {rd, wr};
	uint8_t frame[20] = {7}, out[300];
	uint32_t seq = 0, s, index;
	size_t len;

	store_init(&f);
	for (int i = 0; i < 5; i++) {
		assert(store_push(SESSION_PROVISIONAL | 9, i, i, frame, sizeof(frame)) == STORE_OK);
	}
	store_rename(SESSION_PROVISIONAL | 9, 1800000003);
	assert(store_read(&seq, &s, &index, out, sizeof(out), &len) == 5 && s == 1800000003);
	assert(store_push(1800000003, 5, 5, frame, sizeof(frame)) == STORE_OK && store_blocks_used() == 1);
	assert(store_ack(1800000003, 5));
	puts("rec: ok");
	return 0;
}
