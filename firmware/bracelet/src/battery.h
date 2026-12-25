/*
 * Battery estimate on XIAO nRF52840: VBAT through 1M/510k to P0.31 (AIN7),
 * divider enabled by P0.14 LOW. P0.14 is kept low and never driven high (that
 * would expose P0.31 to more than 3.6 V while charging).
 */
#ifndef BATTERY_H
#define BATTERY_H
#include <stdint.h>
/* Resting Li-ion/LiPo voltage to percent: an estimate, not a fuel gauge. */
static inline uint8_t battery_percent(int millivolts)
{
	static const int16_t curve[][2] = {{3450, 0}, {3600, 8}, {3700, 18}, {3750, 30}, {3800, 45},
					   {3850, 55}, {3950, 75}, {4050, 90}, {4150, 100}};
	const int n = sizeof(curve) / sizeof(curve[0]);

	if (millivolts <= curve[0][0]) {
		return 0;
	}
	for (int i = 1; i < n; i++) {
		if (millivolts <= curve[i][0]) {
			return curve[i - 1][1] + (millivolts - curve[i - 1][0]) *
				(curve[i][1] - curve[i - 1][1]) / (curve[i][0] - curve[i - 1][0]);
		}
	}
	return 100;
}
#endif
