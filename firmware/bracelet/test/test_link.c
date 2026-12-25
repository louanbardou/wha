#include <assert.h>
#include <stdio.h>
#include "../src/burst.h"
#include "../src/gesture.h"

/* 60 s of continuous audio, one frame per 20 ms; the radio takes up to 4 frames every 10 ms. */
static void bursts(void)
{
	bool draining = false;
	unsigned pending = 0, sent = 0, made = 0, groups = 0, worst = 0;
	int64_t last = 0;
	bool was = false;

	for (int64_t t = 10; t <= 60000; t += 10) {
		if (t % 20 == 0) { pending++; made++; }
		bool send = !burst_hold(&draining, pending, t - last, 100, 2000);

		if (send) {
			unsigned n = pending < 4 ? pending : 4;

			pending -= n; sent += n; last = t;
			groups += !was;
		}
		was = send;
		if (pending > worst) worst = pending;
	}
	printf("bursts: %u in 60 s, largest backlog %u frames\n", groups, worst);
	assert(sent + pending == made && groups >= 25 && groups <= 32 && worst <= 101);
	/* a lone short remainder still leaves after the delay */
	draining = false;
	assert(burst_hold(&draining, 2, 100, 100, 2000));
	assert(!burst_hold(&draining, 2, 2000, 100, 2000));
}

/* '+' cable plugged, '-' removed, one change every step_ms; returns how often it fired */
static int play(const char *steps, int64_t step_ms)
{
	struct gesture g = {0};
	int64_t t = 1000;
	int hits = 0;

	for (; *steps; steps++, t += step_ms) {
		hits += gesture_feed(&g, *steps == '+', t);
	}
	return hits;
}

int main(void)
{
	bursts();
	assert(play("+-+-+-+-+-+", 2000) == 1);   /* five times, quickly */
	assert(play("+-+-+-+-+-+", 50) == 1);     /* no minimum duration */
	assert(play("+-+-+-+-+-+", 3300) == 1);   /* first removal to last replug under 30 s */
	assert(play("+-+-+-+-+-+", 3400) == 0);   /* too slow */
	assert(play("+-+-+-+-+", 1000) == 0);     /* only four times */
	assert(play("+-+-+-+", 1000) == 0);       /* the old three no longer erase */
	assert(play("+++---+++", 1000) == 0);     /* repeated looks are not changes */
	assert(play("+-+-+-+-+-+-+", 3600000) == 0); /* ordinary recharges */
	/* a slow start does not spoil five quick ones afterwards */
	struct gesture g = {0};
	gesture_feed(&g, true, 0);
	gesture_feed(&g, false, 1000);
	assert(!gesture_feed(&g, true, 100000));
	int hits = 0;
	for (int i = 0; i < 10; i++) hits += gesture_feed(&g, i & 1, 101000 + i * 1000);
	assert(hits == 1);
	puts("gesture: ok");
	return 0;
}
