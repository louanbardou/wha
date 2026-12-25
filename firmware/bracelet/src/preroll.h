/*
 * Delay line of recent frames, kept as IMA ADPCM (4:1). While the gate is
 * closed it holds the last PREROLL_FRAMES; when it opens, they are encoded
 * first so that the beginning of the first word is not lost. Each frame carries
 * its own decoder state, so dropping the oldest ones is safe.
 */
#ifndef PREROLL_H
#define PREROLL_H
#include <stdbool.h>
#include <stdint.h>

#define PREROLL_FRAME 320
#define PREROLL_FRAMES 50   /* about 1 s kept while closed */
/* 1 s pre-roll + up to 6 s while a sound is being confirmed + a little room */
#define PREROLL_CAPACITY 372

struct preroll_slot {
	uint32_t index;
	int16_t predictor;
	uint8_t step, unused;
	uint8_t data[PREROLL_FRAME / 2];
};

struct preroll {
	struct preroll_slot slot[PREROLL_CAPACITY];
	uint16_t head, count;
	int predictor, step; /* running encoder state */
	uint32_t keep_until; /* capture position of the last frame the gate decided to keep */
	bool has_keep;
};

void preroll_reset(struct preroll *p);
/* limit: oldest frames beyond it are discarded. Returns false if a frame had to be lost. */
bool preroll_push(struct preroll *p, uint32_t index, const int16_t *pcm, unsigned limit);
bool preroll_pop(struct preroll *p, uint32_t *index, int16_t *pcm);
/* Everything up to this position must be encoded, even after the gate has closed. */
void preroll_keep(struct preroll *p, uint32_t index);
/* The microphone goes off: forgets every frame that does not have to be encoded. */
void preroll_drop_rest(struct preroll *p);
/* True while the oldest frame is one that must be encoded. */
bool preroll_owes(const struct preroll *p);
#endif
