/*
 * Motion sensor of the XIAO Sense (LSM6DS3TR-C, ST AN5130) over registers: knocks (from
 * its FIFO, knock.h) and motion at 416 Hz while listening, motion only at
 * 12.5 Hz low power while still, accelerometer and gyroscope off otherwise.
 * Motion interrupts on INT1 (P0.11); the FIFO is read every 60 ms while listening.
 */
#ifndef IMU_H
#define IMU_H
#include <stdbool.h>
#include <stdint.h>
#include <zephyr/kernel.h>

#define IMU_TAPS 8

enum imu_rate { IMU_OFF, IMU_LISTEN, IMU_STILL };

struct imu_events {
	int64_t tap_at[IMU_TAPS], motion_at; /* uptime ms; motion_at: the first one */
	uint8_t taps;
	bool motion;
};

/* Knock detection (knock.h): threshold in 62.5 mg steps, axes (4 X, 2 Y, 1 Z),
 * deaf time after a knock. */
struct imu_tune {
	uint8_t ths, axes;
	uint16_t deaf_ms;
};
struct imu_tune imu_tuning(void);
void imu_retune(struct imu_tune wanted); /* main thread only */

/* Raw acceleration for tap studies, while listening (416 Hz). */
void imu_raw(bool on);
int imu_raw_read(int16_t out[][3], int max); /* samples read, oldest first */

/* wake is given on every sensor event and on a sensor failure. */
void imu_init(struct k_sem *wake);
/* False: the sensor did not take the configuration. */
bool imu_set(enum imu_rate rate);
/* True only while the sensor answers AND its interrupt line has worked once:
 * otherwise nobody may rely on it to wake the bracelet. */
bool imu_usable(void);
bool imu_answering(void); /* last exchange with the sensor succeeded */
/* While still: makes sure the sensor has kept its configuration. */
void imu_check(void);
void imu_take(struct imu_events *e);
uint32_t imu_interrupts(void);
#endif
