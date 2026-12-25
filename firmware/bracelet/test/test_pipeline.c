/*
 * Gate + delay line as wired in main.c, with an encoder only slightly faster than
 * real time: every frame from 1 s before the sound until the gate closes must be
 * encoded, whatever the minimum duration, even if the sound stops right after.
 */
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../src/gate.h"
#include "../src/preroll.h"
#define N 3500
static char encoded[N], opened_[N];

static int run(int min_frames, int sound_frames, double spare)
{
	static struct preroll p;
	struct gate g;
	int16_t pcm[GATE_FRAME], out[GATE_FRAME];
	const int start = 600;
	double budget = 0;
	int lost = 0, first_open = -1, last_open = -1;

	gate_init(&g);
	g.min_frames = min_frames;
	preroll_reset(&p);
	memset(encoded, 0, sizeof(encoded));
	memset(opened_, 0, sizeof(opened_));
	srand(11);
	for (int f = 0; f < N; f++) {
		bool opened;
		uint32_t index;

		for (int i = 0; i < GATE_FRAME; i++) {
			pcm[i] = rand() % 61 - 30;
			if (f >= start && f < start + sound_frames && (f - start) % 15 < 11) {
				pcm[i] += (i / 20) % 2 ? 900 : -900;
			}
		}
		bool open = gate_process(&g, pcm, &opened);

		opened_[f] = open;
		if (open && !p.count) {
			encoded[f] = 1;
		} else {
			if (open) {
				preroll_keep(&p, f);
			}
			bool room = open || g.candidate || preroll_owes(&p);

			assert(preroll_push(&p, f, pcm, room ? PREROLL_CAPACITY : PREROLL_FRAMES));
		}
		/* encoder time left in this frame period, in frames */
		for (budget += spare; budget >= 1 && preroll_owes(&p); budget -= 1) {
			assert(preroll_pop(&p, &index, out));
			encoded[index] = 1;
		}
		if (budget > 1) {
			budget = 1;
		}
	}
	for (int f = 0; f < N; f++) {
		if (opened_[f]) {
			if (first_open < 0) first_open = f;
			last_open = f;
		}
	}
	if (first_open < 0) {
		return -1; /* sound ignored */
	}
	for (int f = start - PREROLL_FRAMES + 3; f <= last_open; f++) {
		lost += !encoded[f];
	}
	return lost;
}

/* Microphone going off: only what is still owed to the encoder stays. */
static void drop_rest(void)
{
	static struct preroll p;
	static int16_t pcm[PREROLL_FRAME];
	uint32_t index;

	preroll_reset(&p);
	for (int i = 0; i < 10; i++) {
		assert(preroll_push(&p, i, pcm, PREROLL_CAPACITY));
	}
	preroll_drop_rest(&p); /* nothing was ever kept */
	assert(!p.count);
	for (int i = 0; i < 10; i++) {
		assert(preroll_push(&p, i, pcm, PREROLL_CAPACITY));
		if (i == 5) {
			preroll_keep(&p, i);
		}
	}
	preroll_drop_rest(&p);
	for (int i = 0; i <= 5; i++) {
		assert(preroll_owes(&p) && preroll_pop(&p, &index, pcm) && index == (uint32_t)i);
	}
	assert(!p.count);
	/* frames after the resume queue behind owed ones */
	preroll_push(&p, 7, pcm, PREROLL_CAPACITY);
	preroll_keep(&p, 7);
	preroll_push(&p, 5000, pcm, PREROLL_CAPACITY);
	assert(preroll_owes(&p) && preroll_pop(&p, &index, pcm) && index == 7 && !preroll_owes(&p));
}

int main(void)
{
	drop_rest();
	const double rates[] = {1.15, 1.2, 1.45}; /* total encodes per frame period */

	for (int min = 0; min <= GATE_MIN_FRAMES_HIGHEST; min += 101) {
		for (int r = 0; r < 3; r++) {
			/* sound barely longer than the minimum: the worst case */
			int lost = run(min, min + 25, rates[r]);

			printf("min duration %.2f s, speed x%.2f: frames lost %d\n", min * 0.01984, rates[r], lost);
			assert(lost == 0);
		}
		if (min > 60) {
			assert(run(min, min - 40, 1.2) == -1); /* shorter than the minimum: ignored */
		}
	}
	puts("OK");
	return 0;
}
