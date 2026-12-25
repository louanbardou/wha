/* Random pushes, link cuts, rewinds, late spills; every frame must arrive intact, in order. */
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../src/store.h"

static uint8_t disk[STORE_BLOCKS][STORE_BLOCK];
static int rd(uint32_t b, void *d) { memcpy(d, disk[b], STORE_BLOCK); return 0; }
static int wr(uint32_t b, const void *s) { memcpy(disk[b], s, STORE_BLOCK); return 0; }
static const struct store_flash flash = {rd, wr};

static uint8_t frame_len(uint32_t seq) { return 20 + (seq * 7919u) % 131; }
static uint32_t session_of[4000000];

/* Nobody acknowledges: the store never refuses, and keeps the most recent audio. */
static void overwrite_oldest(void)
{
	uint8_t f[150] = {0}, out[220];
	uint32_t seq = 0, s, index, pblock, n = 400000;
	const void *pdata;
	size_t len;

	store_init(&flash);
	for (uint32_t i = 0; i < n; i++) {
		memcpy(f, &i, sizeof(i));
		assert(store_push(1, i, i, f, 40) == STORE_OK);
		if (store_spill_begin(&pblock, &pdata)) { wr(pblock, pdata); store_spill_end(0); }
	}
	assert(store_blocks_used() == STORE_BLOCKS && store_overwritten() > 0);
	uint32_t first = 0, expected = 0;
	for (int c; (c = store_read(&seq, &s, &index, out, sizeof(out), &len)) > 0; seq += c) {
		uint32_t got;
		memcpy(&got, out + 1, sizeof(got));
		assert(got == seq && index == seq);
		if (!first) first = expected = seq;
		assert(seq == expected);
		expected += c;
	}
	assert(first == store_overwritten() && expected == n);
	puts("overwrite oldest: ok");
}

int main(void)
{
	unsigned long total_lost = 0, total_frames = 0, spills = 0;

	for (int run = 0; run < 60; run++) {
		srand(run + 1);
		store_init(&flash);
		uint32_t next = 0, index = 0, session = 100, saved = 0, cursor = 0, acked = 0;
		int online = 1, pending = 0;
		const void *pdata = NULL;
		uint32_t pblock = 0;
		static uint8_t pcopy[STORE_BLOCK];

		for (int step = 0; step < 300000; step++) {
			if (rand() % (online ? 4000 : (run % 3 ? 3000 : 60000)) == 0) {
				online = !online;
				cursor = acked; /* reconnect: resend what was never acknowledged */
			}
			if (rand() % 3000 == 0) { session++; index = 0; }
			uint8_t f[150], n = frame_len(next);
			for (int i = 0; i < n; i++) f[i] = (uint8_t)(next * 31 + i);
			enum store_push r = store_push(session, next, index, f, n);
			if (r == STORE_OK) { session_of[next] = session; next++; index++; }
			/* flash writer: begins and completes at random moments */
			if (!pending && store_spill_begin(&pblock, &pdata)) {
				pending = 1; memcpy(pcopy, pdata, STORE_BLOCK);
			} else if (pending && rand() % 3 == 0) {
				assert(!memcmp(pcopy, pdata, STORE_BLOCK) && "buffer changed while being written");
				wr(pblock, pdata); store_spill_end(0); pending = 0; spills++;
			}
			for (int k = 0; online && k < 2; k++) {
				uint8_t out[220]; size_t len; uint32_t s = cursor, sess, idx;
				int c = store_read(&s, &sess, &idx, out, sizeof(out), &len);
				assert(c >= 0);
				if (!c) break;
				/* only overwritten audio may be skipped */
				assert(s >= cursor && (s == cursor || store_overwritten()) && "a frame was skipped");
				if (s > cursor) { total_lost += s - cursor; saved = saved < s ? s : saved; cursor = s; }
				uint8_t *p = out;
				for (int j = 0; j < c; j++, s++) {
					assert(p[0] == frame_len(s) && sess == session_of[s]);
					for (int i = 0; i < p[0]; i++) assert(p[1 + i] == (uint8_t)(s * 31 + i));
					p += 1 + p[0];
					if (s == saved) saved++;
					assert(s < saved);
				}
				cursor = s;
				if (rand() % 20 == 0) { acked = cursor; store_ack(session_of[cursor - 1], cursor - 1); }
			}
			if (rand() % 997 == 0) store_ack(999999, acked + 5); /* stale ack: ignored */
		}
		/* final drain */
		if (pending) { wr(pblock, pdata); store_spill_end(0); }
		cursor = acked;
		for (;;) {
			uint8_t out[220]; size_t len; uint32_t s = cursor, sess, idx;
			int c = store_read(&s, &sess, &idx, out, sizeof(out), &len);
			assert(c >= 0);
			if (!c) break;
			assert(s >= cursor && (s == cursor || store_overwritten()));
			cursor = s + c;
			if (cursor > saved) saved = cursor;
			store_ack(sess, cursor - 1); acked = cursor;
		}
		assert(saved == next && "recent frames lost");
		assert(store_blocks_used() <= 1 && store_flash_errors() == 0);
		total_frames += next;
	}
	printf("OK: 60 scenarios, %lu frames received intact and in order, %lu flash writes, %lu skipped (overwritten)\n",
	       total_frames, spills, total_lost);
	assert(total_lost > 0);
	overwrite_oldest();
	return 0;
}
