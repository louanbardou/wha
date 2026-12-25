#include <string.h>
#include "gate.h"

/* 10*log10(x) in centi-dB, integer: log2 with a linearly interpolated mantissa. */
static int32_t power_cdb(uint64_t x)
{
	if (x == 0) {
		return -12000;
	}
	int e = 63 - __builtin_clzll(x);
	uint32_t frac = e >= 10 ? (uint32_t)(x >> (e - 10)) & 1023 : (uint32_t)(x << (10 - e)) & 1023;
	/* small correction of the linear mantissa approximation (max error ~0.03 dB) */
	int32_t log2_q10 = (e << 10) + frac + ((352 * (frac * (1024 - frac) >> 10)) >> 10);

	return (log2_q10 * 30103) / 102400; /* 1000*log10(2) = 301.03 */
}

void gate_init(struct gate *g)
{
	memset(g, 0, sizeof(*g));
	g->on_cdb = GATE_ON_CDB;
	g->min_frames = GATE_MIN_FRAMES;
}

static int ones(uint16_t v)
{
	return __builtin_popcount(v);
}

bool gate_process(struct gate *g, const int16_t *pcm, bool *opened)
{
	uint64_t energy = 0;

	*opened = false;
	/* One pole high-pass, about 150 Hz: rubbing, handling and hum count less. */
	for (int i = 0; i < GATE_FRAME; i++) {
		int32_t x = (int32_t)pcm[i] * 16;
		int32_t y = (int32_t)(((int64_t)(g->hp_y + x - g->hp_x) * 30900) >> 15);

		g->hp_x = x;
		g->hp_y = y;
		energy += (int64_t)(y >> 4) * (y >> 4);
	}
	/* full scale sine reference not needed: dB relative to a full scale square */
	int32_t level = power_cdb(energy / GATE_FRAME) - 9031;

	if (g->warmup < GATE_WARMUP_FRAMES) {
		g->warmup++;
		g->level = level;
		return false;
	}
	g->smooth = g->primed ? (g->smooth + level) / 2 : level;
	if (!g->primed) {
		for (int i = 0; i < GATE_WINDOWS; i++) {
			g->minima[i] = g->smooth;
		}
		g->current_min = g->smooth;
		g->primed = true;
	}
	if (g->smooth < g->current_min) {
		g->current_min = g->smooth;
	}
	/*
	 * Average of the quiet level of the seconds actually heard (the one in
	 * progress included): at start-up it cannot be held high by invented history.
	 */
	int64_t total = g->current_min;

	for (int i = 0; i < g->filled; i++) {
		total += g->minima[i];
	}
	int32_t floor = total / (g->filled + 1);
	if (++g->in_window >= GATE_WINDOW_FRAMES) {
		g->minima[g->window] = g->current_min;
		g->window = (g->window + 1) % (GATE_WINDOWS - 1);
		if (g->filled < GATE_WINDOWS - 1) {
			g->filled++;
		}
		g->current_min = g->smooth;
		g->in_window = 0;
	}
	int32_t on = floor + g->on_cdb;

	on = on < GATE_MIN_CDB ? GATE_MIN_CDB : on > GATE_MAX_CDB ? GATE_MAX_CDB : on;
	if (g->fixed_cdb && g->fixed_cdb > on) {
		on = g->fixed_cdb; /* extra constraint: a sound must clear BOTH thresholds */
	}
	int32_t keep = on - (GATE_ON_CDB - GATE_KEEP_CDB); /* stays 2 dB under */

	g->on_history = ((g->on_history << 1) | (level > on)) & 0x3FF;
	g->keep_history = ((g->keep_history << 1) | (level > keep)) & 0x1F;
	if (!g->open) {
		bool active = ones(g->keep_history) >= 2;

		if (!g->candidate && ones(g->on_history) >= GATE_ON_COUNT) {
			g->candidate = true;
			g->age = g->quiet = 0;
		}
		if (g->candidate) {
			g->age++;
			g->quiet = active ? 0 : g->quiet + 1;
			if (g->quiet >= GATE_CANDIDATE_GAP && g->age - g->quiet < g->min_frames) {
				g->candidate = false; /* too short: noise */
				g->on_history = 0;
			} else if (g->age - g->quiet >= g->min_frames) {
				g->candidate = false;
				g->open = true;
				g->hang = GATE_HANG_FRAMES;
				*opened = true;
			}
		}
	} else {
		if (ones(g->keep_history) >= 2) {
			g->hang = GATE_HANG_FRAMES;
		} else if (--g->hang == 0) {
			g->open = false;
			g->on_history = 0;
		}
	}
	g->level = level;
	g->floor = floor;
	g->threshold = on;
	return g->open;
}
