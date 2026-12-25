#include <assert.h>
#include <stdio.h>
#include "../src/mode.h"

static struct mode m;
static int64_t now;
static int marks;

static void run(int64_t ms, bool wanted)
{
	for (int64_t end = now + ms; now < end;) {
		now += 50;
		marks += mode_step(&m, (struct mode_input){.wanted = wanted}, now);
	}
}

static void tap(int64_t after)
{
	run(after - 50, true);
	now += 50;
	marks += mode_step(&m, (struct mode_input){.wanted = true, .motion = true, .tap = true}, now);
}

/* A tap exactly `after` ms later: run() only steps by 50 ms. */
static void knock(int64_t after)
{
	now += after;
	marks += mode_step(&m, (struct mode_input){.wanted = true, .motion = true, .tap = true}, now);
}

static void move(void)
{
	now += 50;
	marks += mode_step(&m, (struct mode_input){.wanted = true, .motion = true}, now);
}

static void start(void)
{
	m = (struct mode){0};
	now = 1000;
	marks = 0;
	run(1000, true);
	assert(m.state == MODE_LISTEN);
}

int main(void)
{
	/* 1 tap: nothing */
	start(); tap(100); run(1000, true); assert(!marks && m.state == MODE_LISTEN);
	/* 2 taps: one mark, only after 400 ms, dated at the 2nd */
	start(); tap(100); tap(300); int64_t second = now; run(350, true); assert(!marks);
	run(200, true); assert(marks == 1 && m.mark_at == second);
	/* taps 450 ms apart are two single taps */
	start(); tap(100); tap(450); run(1000, true); assert(!marks && m.state == MODE_LISTEN);
	/* 400 ms exactly still joins */
	start(); tap(100); tap(400); run(1000, true); assert(marks == 1);
	/* one knock that rings or bounces counts once */
	start(); tap(100); knock(20); knock(40); run(6000, true); assert(!marks && m.state == MODE_LISTEN);
	start(); tap(100); knock(99); run(1000, true); assert(!marks);
	start(); tap(100); knock(100); run(1000, true); assert(marks == 1);
	start(); tap(100); knock(30); tap(200); run(1000, true); assert(marks == 1);
	start(); tap(100); knock(20); tap(200); knock(20); run(1000, true); assert(marks == 1);
	/* 3 taps: pause only after TAP_CONFIRM_MS without a 4th, no mark */
	start(); tap(100); tap(200); tap(200); run(TAP_CONFIRM_MS - 50, true); assert(m.state == MODE_LISTEN);
	run(200, true); assert(m.state == MODE_PAUSE && !marks);
	/* a 4th tap, quick or up to TAP_CONFIRM_MS after the 3rd: rejected, no pause, no mark */
	start(); tap(100); tap(200); tap(200); tap(200); run(8000, true); assert(m.state == MODE_LISTEN && !marks);
	start(); tap(100); tap(200); tap(200); tap(TAP_CONFIRM_MS); run(8000, true); assert(m.state == MODE_LISTEN && !marks);
	/* applause, even with irregular gaps: nothing */
	start(); for (int i = 0; i < 30; i++) { tap(i % 5 ? 150 : 4000); } run(8000, true);
	assert(m.state == MODE_LISTEN && !marks);
	/* during the pause, 1, 2 or 4 taps change nothing */
	start(); tap(100); tap(200); tap(200); run(TAP_CONFIRM_MS + 200, true); assert(m.state == MODE_PAUSE);
	int64_t end = m.pause_end; tap(1000); run(8000, true); tap(100); tap(200); run(8000, true);
	tap(100); tap(200); tap(200); tap(200); run(8000, true);
	assert(m.state == MODE_PAUSE && m.pause_end == end && !marks);
	/* 3 taps again: the pause is cancelled, listening at once after the confirm time, no mark */
	tap(100); tap(200); tap(200); run(TAP_CONFIRM_MS + 200, true); assert(m.state == MODE_LISTEN && !m.pause_end && !marks);
	/* and a third triple tap pauses again */
	tap(1000); tap(200); tap(200); run(TAP_CONFIRM_MS + 200, true); assert(m.state == MODE_PAUSE && m.pause_end);
	/* a pause asked by the app is not ended by 3 taps */
	start(); run(100, true); mode_pause(&m, 1800, now); run(100, true);
	tap(100); tap(200); tap(200); run(TAP_CONFIRM_MS + 200, true); assert(m.state == MODE_PAUSE && m.pause_end);
	/* after a rejection, TAP_REJECTED_MS of quiet are needed */
	start(); for (int i = 0; i < 17; i++) { tap(150); } tap(TAP_REJECTED_MS - 100); tap(200); tap(200); run(8000, true);
	assert(m.state == MODE_LISTEN && !marks);
	start(); for (int i = 0; i < 17; i++) { tap(150); } tap(TAP_REJECTED_MS + 100); tap(200); tap(200); run(TAP_CONFIRM_MS + 200, true);
	assert(m.state == MODE_PAUSE);
	start(); for (int i = 0; i < 6; i++) { tap(150); } run(TAP_REJECTED_MS + 200, true); tap(100); tap(200); run(600, true); assert(marks == 1);
	start(); tap(100); tap(200); tap(200); run(TAP_CONFIRM_MS + 200, true); end = m.pause_end; assert(end);
	/* after 30 min: listening again, even without any motion, then still 10 min later */
	run(end - now + 100, true); assert(m.state == MODE_LISTEN);
	run(MODE_STILL_MS - 1000, true); assert(m.state == MODE_LISTEN);
	run(2000, true); assert(m.state == MODE_STILL);
	/* still, wake by a movement alone: listening, no mark */
	move(); run(1000, true); assert(m.state == MODE_LISTEN && !marks);
	/* still, triple tap whose first tap only woke the sensor */
	run(MODE_STILL_MS + 1000, true); move(); tap(200); tap(200); run(TAP_CONFIRM_MS + 200, true); assert(m.state == MODE_PAUSE);
	/* still, double tap likewise */
	start(); run(MODE_STILL_MS + 1000, true); move(); tap(200); run(1000, true); assert(marks == 1);
	/* motion keeps it listening */
	start(); for (int i = 0; i < 5; i++) { run(MODE_STILL_MS - 5000, true); move(); } assert(m.state == MODE_LISTEN);
	/* pause runs during charge or stop, and survives them */
	start(); tap(100); tap(200); tap(200); run(TAP_CONFIRM_MS + 200, true); end = m.pause_end;
	run(60000, false); assert(m.state == MODE_OFF); run(1000, true); assert(m.state == MODE_PAUSE && m.pause_end == end);
	run(MODE_PAUSE_MS, false); assert(m.state == MODE_OFF); run(100, true); assert(m.state == MODE_LISTEN);
	/* taps while off are ignored */
	start(); run(100, false); mode_step(&m, (struct mode_input){.tap = true}, now); run(1000, true); assert(!marks);
	/* pause asked by the app: starts, extends, ends; taps stay unable to end it */
	start(); run(100, true); mode_pause(&m, 1800, now); run(100, true); assert(m.state == MODE_PAUSE);
	tap(100); tap(200); run(1000, true); assert(m.state == MODE_PAUSE && !marks);
	mode_pause(&m, 3240, now); end = m.pause_end; assert(end == now + 3240000);
	mode_pause(&m, 0, now); run(200, true); assert(m.state == MODE_LISTEN && !m.pause_end);
	/* ends a pause started by taps */
	start(); tap(100); tap(200); tap(200); run(TAP_CONFIRM_MS + 200, true); mode_pause(&m, 0, now); run(200, true); assert(m.state == MODE_LISTEN);
	/* from still; capped; resuming when not paused changes nothing */
	start(); run(MODE_STILL_MS + 1000, true); mode_pause(&m, 0, now); run(100, true); assert(m.state == MODE_STILL);
	mode_pause(&m, 99999, now); assert(m.pause_end == now + MODE_PAUSE_MAX_S * 1000LL); run(100, true); assert(m.state == MODE_PAUSE);
	/* by itself it ends and listens again */
	start(); mode_pause(&m, 60, now); run(30000, true); assert(m.state == MODE_PAUSE); run(31000, true); assert(m.state == MODE_LISTEN);
	puts("modes: ok");
	return 0;
}
