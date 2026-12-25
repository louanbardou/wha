/*
 * Adaptive sound gate: opens when the level rises clearly above the ambient
 * noise. It detects SOUND ACTIVITY, not speech. Integer only, one call per
 * 320-sample frame (19.8 ms). Portable, tested on the host.
 *
 * Levels are in centi-dB relative to full scale (after the +18 dB capture gain).
 * Reference: for each of the last 8 seconds, the quietest smoothed level of that
 * second; the reference is the AVERAGE of those 8 values. Speech has short
 * pauses, so one's own voice barely raises it; a new steady noise is absorbed
 * over about 8 s. (A plain average including the voice lost speech in tests.)
 */
#ifndef GATE_H
#define GATE_H
#include <stdbool.h>
#include <stdint.h>

#define GATE_FRAME 320
#ifndef GATE_ON_CDB
#define GATE_ON_CDB 500        /* open: 5 dB above the reference ... */
#endif
#ifndef GATE_ON_COUNT
#define GATE_ON_COUNT 3        /* ... in 3 of the last 10 frames */
#endif
#ifndef GATE_KEEP_CDB
#define GATE_KEEP_CDB 300      /* stay open: 2 dB under the opening threshold, 2 of the last 5 frames */
#endif
#ifndef GATE_HANG_FRAMES
#define GATE_HANG_FRAMES 202   /* 4 s after the last activity */
#endif
#define GATE_MIN_CDB (-6500)   /* never trigger below this */
#define GATE_MAX_CDB (-800)    /* safety ceiling only: the user setting decides */
#define GATE_WINDOWS 8
/*
 * A sound must LAST to be kept: activity has to span min_frames, without a
 * silence of GATE_CANDIDATE_GAP frames. Clicks, claps and knocks are dropped.
 * So is an isolated word shorter than that (while open, short replies are kept).
 */
#ifndef GATE_MIN_FRAMES
#define GATE_MIN_FRAMES 101       /* 2 s */
#endif
#define GATE_MIN_FRAMES_HIGHEST 303 /* 6 s, user setting limit (delay line size) */
#define GATE_CANDIDATE_GAP 50       /* 1 s */
#define GATE_ON_LOWEST_CDB 100  /* user setting limits */
#define GATE_ON_HIGHEST_CDB 4000
#define GATE_WINDOW_FRAMES 50
#define GATE_WARMUP_FRAMES 25 /* microphone start-up transient: ignored (the pre-roll still keeps it) */

struct gate {
	int32_t hp_x, hp_y;
	int32_t smooth;
	int32_t minima[GATE_WINDOWS];
	int32_t current_min;
	uint16_t in_window, window, filled;
	uint16_t on_history, keep_history;
	uint16_t hang;
	bool open, primed;
	bool candidate; /* sound heard, not yet long enough to be kept */
	uint16_t age, quiet, min_frames;
	uint8_t warmup;
	int32_t on_cdb; /* sensitivity: opening margin above the floor (GATE_ON_CDB by default) */
	int32_t fixed_cdb; /* 0: none; otherwise a minimum absolute level on top of the adaptive one (centi-dBFS) */
	int32_t level, floor, threshold; /* last frame, for diagnostics */
};

void gate_init(struct gate *g);
/* Returns true while audio must be kept. *opened is set on the frame that opens it. */
bool gate_process(struct gate *g, const int16_t *pcm, bool *opened);
#endif
