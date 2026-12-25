#include <assert.h>
#include <stdio.h>
#include "../src/battery.h"
int main(void)
{
	int last = 0;
	for (int mv = 2500; mv <= 4500; mv++) {
		int p = battery_percent(mv);
		assert(p >= last && p <= 100 && p - last <= 2);
		last = p;
	}
	assert(battery_percent(3000) == 0 && battery_percent(4200) == 100 && battery_percent(3800) == 45);
	puts("OK: battery curve increasing, bounded to 0..100");
	return 0;
}
