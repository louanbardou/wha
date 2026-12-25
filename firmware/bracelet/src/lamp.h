/*
 * The three signals of the simple variant (-DSIMPLE=1): one short blink at a time.
 * Pairing (blue) passes before low battery (red), which passes before listening
 * (green). Nothing while charging. Portable, tested on the host.
 */
#ifndef LAMP_H
#define LAMP_H
#include <stdbool.h>

#define LAMP_LOW_PERCENT 15
/* 0: no listening blink (LED dark while all is well). */
#ifndef LAMP_LISTEN
#define LAMP_LISTEN 1
#endif

enum lamp_color { LAMP_DARK, LAMP_LISTENING, LAMP_LOW, LAMP_PAIRING };

struct lamp {
	enum lamp_color color;
	int on_ms, every_ms; /* every_ms: when to look again */
};

/* percent below 0: not measured yet. */
static inline struct lamp lamp_show(bool paired, bool listening, int percent, bool charging)
{
	if (!paired) {
		return (struct lamp){LAMP_PAIRING, 100, 2000};
	}
	if (charging) {
		return (struct lamp){LAMP_DARK, 0, 10000};
	}
	if (percent >= 0 && percent <= LAMP_LOW_PERCENT) {
		return (struct lamp){LAMP_LOW, 30, 10000};
	}
	if (listening && LAMP_LISTEN) {
		return (struct lamp){LAMP_LISTENING, 10, 10000};
	}
	return (struct lamp){LAMP_DARK, 0, 10000};
}
#endif
