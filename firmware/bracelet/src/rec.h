/*
 * "Never stop" rules: recording is the default once a device is paired.
 * A board that has just started does not know the time: its session gets a
 * provisional id, renamed to the real start time as soon as a phone gives the
 * time (command 11). Also the checks that feed the watchdog.
 * Portable, tested on the host (test/test_rec.c).
 */
#ifndef REC_H
#define REC_H
#include <stdbool.h>
#include <stdint.h>

#define SESSION_PROVISIONAL 0x80000000u /* a Unix time stays below it until 2038 */
#define CLOCK_EARLIEST 1700000000u
#define STALL_MS (60 * 1000)     /* one step of a thread lasting this long: stuck */
#define MIC_SILENT_MS (5 * 1000) /* capturing and no audio block: microphone stuck */
#define MIC_RESTARTS 3           /* restarts without a block before a reboot */

static inline bool session_provisional(uint32_t session)
{
	return session & SESSION_PROVISIONAL;
}

static inline bool clock_valid(uint32_t unix_s)
{
	return unix_s >= CLOCK_EARLIEST && !session_provisional(unix_s);
}

/* offset_us: Unix time of the board's time zero; 0 = unknown. */
static inline int64_t clock_offset(uint32_t unix_s, int64_t now_us)
{
	return (int64_t)unix_s * 1000000 - now_us;
}

static inline uint32_t clock_at(int64_t offset_us, int64_t at_us)
{
	return (uint32_t)((offset_us + at_us) / 1000000);
}

/* The microphone may run: never on a charger. */
static inline bool rec_wanted(bool recording, bool charging)
{
	return recording && !charging;
}

/*
 * 5 V on the USB connector stops the microphone (charging), and it resumes
 * when the cable is removed. Exception, "developer mode": a computer that has
 * configured the USB device AND opened the serial port (DTR), e.g. the tools
 * in tools/. A computer that only charges the band does not count.
 */
#define CHARGE_GRACE_MS 2000 /* for a tool to open the port after plugging */

static inline bool rec_charging(bool vbus, bool configured, bool port_open, int64_t plugged_ms)
{
	return vbus && !(configured && port_open) && plugged_ms >= CHARGE_GRACE_MS;
}

static inline bool stalled(int64_t busy_since, int64_t now)
{
	return busy_since && now - busy_since > STALL_MS;
}

enum mic_verdict { MIC_FINE, MIC_RESTART, MIC_REBOOT };

struct micwatch {
	uint32_t blocks;
	int64_t since;
	int restarts;
	bool on;
};

static inline enum mic_verdict micwatch_step(struct micwatch *w, bool capturing, uint32_t blocks,
					     int64_t now)
{
	if (!capturing) {
		w->on = false;
		return MIC_FINE;
	}
	if (!w->on || blocks != w->blocks) {
		if (w->on) {
			w->restarts = 0; /* audio arrives again */
		}
		w->on = true;
		w->blocks = blocks;
		w->since = now;
		return MIC_FINE;
	}
	if (now - w->since < MIC_SILENT_MS) {
		return MIC_FINE;
	}
	w->since = now;
	return ++w->restarts > MIC_RESTARTS ? MIC_REBOOT : MIC_RESTART;
}
#endif
