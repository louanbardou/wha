#include <string.h>
#include "preroll.h"

static const int16_t STEPS[89] = {7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66,
	73, 80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658,
	724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428,
	4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385,
	24623, 27086, 29794, 32767};
static const int8_t MOVE[8] = {-1, -1, -1, -1, 2, 4, 6, 8};

static int step_decode(int *predictor, int *index, int code)
{
	int step = STEPS[*index];
	int diff = (step >> 3) + ((code & 4) ? step : 0) + ((code & 2) ? step >> 1 : 0) + ((code & 1) ? step >> 2 : 0);
	int value = *predictor + ((code & 8) ? -diff : diff);

	value = value > 32767 ? 32767 : value < -32768 ? -32768 : value;
	*predictor = value;
	*index += MOVE[code & 7];
	*index = *index < 0 ? 0 : *index > 88 ? 88 : *index;
	return value;
}

void preroll_reset(struct preroll *p)
{
	p->head = p->count = 0;
	p->predictor = p->step = 0;
	p->has_keep = false;
}

void preroll_keep(struct preroll *p, uint32_t index)
{
	p->keep_until = index;
	p->has_keep = true;
}

bool preroll_owes(const struct preroll *p)
{
	return p->count && p->has_keep && p->slot[p->head].index <= p->keep_until;
}

void preroll_drop_rest(struct preroll *p)
{
	unsigned owed = 0;

	while (owed < p->count && p->has_keep &&
	       p->slot[(p->head + owed) % PREROLL_CAPACITY].index <= p->keep_until) {
		owed++;
	}
	p->count = owed;
}

bool preroll_push(struct preroll *p, uint32_t index, const int16_t *pcm, unsigned limit)
{
	bool kept = true;

	while (p->count && p->count >= limit) {
		p->head = (p->head + 1) % PREROLL_CAPACITY;
		p->count--;
	}
	if (p->count == PREROLL_CAPACITY) { /* encoder hopelessly behind */
		p->head = (p->head + 1) % PREROLL_CAPACITY;
		p->count--;
		kept = false;
	}
	struct preroll_slot *s = &p->slot[(p->head + p->count) % PREROLL_CAPACITY];

	s->index = index;
	s->predictor = p->predictor;
	s->step = p->step;
	for (int i = 0; i < PREROLL_FRAME; i++) {
		int step = STEPS[p->step], diff = pcm[i] - p->predictor, code = 0;

		if (diff < 0) {
			code = 8;
			diff = -diff;
		}
		if (diff >= step) { code |= 4; diff -= step; }
		if (diff >= step >> 1) { code |= 2; diff -= step >> 1; }
		if (diff >= step >> 2) { code |= 1; }
		step_decode(&p->predictor, &p->step, code);
		if (i & 1) {
			s->data[i / 2] |= code << 4;
		} else {
			s->data[i / 2] = code;
		}
	}
	p->count++;
	return kept;
}

bool preroll_pop(struct preroll *p, uint32_t *index, int16_t *pcm)
{
	if (!p->count) {
		return false;
	}
	struct preroll_slot *s = &p->slot[p->head];
	int predictor = s->predictor, step = s->step;

	*index = s->index;
	for (int i = 0; i < PREROLL_FRAME; i++) {
		pcm[i] = step_decode(&predictor, &step, (s->data[i / 2] >> ((i & 1) * 4)) & 15);
	}
	p->head = (p->head + 1) % PREROLL_CAPACITY;
	p->count--;
	return true;
}
