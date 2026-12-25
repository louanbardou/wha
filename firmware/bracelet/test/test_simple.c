/* cc -DMODE_SIMPLE -I../src -o <tmp>/x test_simple.c */
#include <assert.h>
#include <stdio.h>
#include "../src/lamp.h"
#include "../src/mode.h"

static struct mode m;
static int64_t now = 1000;

static void step(int64_t ms, bool wanted, bool tap)
{
	for (int64_t end = now + ms; now < end;) {
		now += 50;
		assert(!mode_step(&m, (struct mode_input){.wanted = wanted, .tap = tap}, now));
		assert(!m.pause_end && m.state != MODE_PAUSE && !m.taps.count);
	}
}

int main(void)
{
	step(1000, true, false);
	assert(m.state == MODE_LISTEN);
	step(200, true, true); /* taps mark and pause nothing */
	mode_pause(&m, 1800, now); /* the app's pause is ignored */
	step(1000, true, false);
	assert(m.state == MODE_LISTEN);
	step(MODE_STILL_MS + 1000, true, false);
	assert(m.state == MODE_STILL);
	step(100, true, true); /* a knock is a movement: listening again */
	assert(m.state == MODE_LISTEN);
	step(100, false, false);
	assert(m.state == MODE_OFF);

	assert(lamp_show(false, true, 5, true).color == LAMP_PAIRING);
	assert(lamp_show(true, true, 5, true).color == LAMP_DARK);
	assert(lamp_show(true, true, 15, false).color == LAMP_LOW);
	assert(lamp_show(true, true, 16, false).color == LAMP_LISTENING);
	assert(lamp_show(true, true, -1, false).color == LAMP_LISTENING);
	assert(lamp_show(true, false, 80, false).color == LAMP_DARK);
	puts("OK test_simple");
	return 0;
}
