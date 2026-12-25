#include <zephyr/device.h>
#include <zephyr/drivers/gpio.h>
#include <zephyr/drivers/i2c.h>
#include <hal/nrf_gpio.h>
#include "imu.h"
#include "knock.h"

#define ADDR 0x6A
#define WHO_AM_I 0x6A
#define PIN_POWER NRF_GPIO_PIN_MAP(1, 8)
#define PIN_INT1 11 /* on gpio0; uses SENSE, not a GPIOTE channel (app.overlay) */
#define TAP_THS 7   /* 62.5 mg steps: 437 mg, middle of the 260..570 mg range that was error-free on test recordings */
#define TAP_DEAF_MS 100
#define FIFO_EVERY_MS 60
#define WAKE_THS 2  /* 31 mg steps */
#define ODR_416 0x60
#define ODR_12 0x10
/* Events right after a configuration are the sensor settling, not the wearer. */
#define SETTLE_LISTEN_MS 40
#define SETTLE_STILL_MS 250
#define READ_ERRORS 3

static const struct device *const bus = DEVICE_DT_GET(DT_NODELABEL(i2c0));
static const struct device *const port = DEVICE_DT_GET(DT_NODELABEL(gpio0));
static struct gpio_callback callback;
static struct k_sem *waker;
static struct k_spinlock guard; /* events, irq_at */
static struct imu_events pending;
static int64_t irq_at;
static volatile enum imu_rate current_rate;
static volatile bool answering, line_seen, settling;
static volatile uint32_t settle_until, interrupts;
static uint8_t read_errors;
static struct imu_tune tune = {.ths = TAP_THS, .axes = 1, .deaf_ms = TAP_DEAF_MS};
static struct knock knock;
static uint16_t unsettled; /* samples still to ignore */
static volatile bool raw_wanted;
K_MSGQ_DEFINE(raw_samples, 3 * sizeof(int16_t), 128, 2); /* for the raw stream */
static void fifo_read(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(fifo_work, fifo_read);

static int reg(uint8_t r, uint8_t v)
{
	return i2c_reg_write_byte(bus, ADDR, r, v);
}

/* Stops at the first error: a stuck bus costs one timeout, not one per register. */
static int configure(enum imu_rate rate)
{
	uint8_t id = 0;
	bool still = rate == IMU_STILL;
	int err = i2c_reg_read_byte(bus, ADDR, 0x0F, &id);

	if (err || id != WHO_AM_I) {
		return -ENODEV;
	}
	const uint8_t off[][2] = {
		{0x10, 0x00},                     /* accelerometer off while changing */
		{0x11, 0x00},                     /* gyroscope off */
		{0x5E, 0x00},                     /* nothing on INT1 */
		{0x0A, 0x00},                     /* FIFO bypass: emptied */
	};
	const uint8_t on[][2] = {
		{0x12, 0x44},                     /* block update, address increment */
		{0x15, still ? 0x10 : 0x00},      /* low power only when still */
		{0x58, 0x81},                     /* interrupts on, latched sources */
		{0x5B, WAKE_THS},
		{0x5C, 0x00},
		{0x5E, 0x20},                     /* INT1: wake-up only; taps come from the FIFO */
		{0x10, still ? ODR_12 : ODR_416}, /* 2 g */
		{0x08, 0x01},                     /* accelerometer in the FIFO, every sample */
		{0x0A, still ? 0x00 : 0x36},      /* 416 Hz, continuous */
	};

	for (int i = 0; i < ARRAY_SIZE(off) && !err; i++) {
		err = reg(off[i][0], off[i][1]);
	}
	for (int i = 0; i < ARRAY_SIZE(on) && !err && rate != IMU_OFF; i++) {
		err = reg(on[i][0], on[i][1]);
	}
	return err;
}

/* A source left latched keeps INT1 up, hence no further rising edge: read until it falls. */
static void late_read(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(late_work, late_read);
static void late_read(struct k_work *work)
{
	uint8_t src;

	if (current_rate == IMU_OFF || i2c_reg_read_byte(bus, ADDR, 0x1B, &src)) {
		return;
	}
	if (gpio_pin_get_raw(port, PIN_INT1) > 0) {
		k_work_reschedule(&late_work, K_MSEC(40));
	}
}

/* Empties the FIFO every FIFO_EVERY_MS while listening and looks for knocks. */
static void fifo_read(struct k_work *work)
{
	static int16_t s[32][3];
	uint8_t st[4]; /* FIFO_STATUS1..4: words waiting, next axis */
	bool found = false;

	if (current_rate != IMU_LISTEN) {
		return;
	}
	k_work_reschedule(&fifo_work, K_MSEC(FIFO_EVERY_MS));
	if (settling || i2c_burst_read(bus, ADDR, 0x3A, st, sizeof(st))) {
		return;
	}
	int words = st[0] | ((st[1] & 0x07) << 8);
	int skew = st[2] % 3;

	if (skew && words >= 3 - skew) { /* back to the X axis */
		if (i2c_burst_read(bus, ADDR, 0x3E, (uint8_t *)s, 2 * (3 - skew))) {
			return;
		}
		words -= 3 - skew;
	}
	int64_t now = k_uptime_get();

	for (int left = words / 3; left > 0;) {
		int n = MIN(left, ARRAY_SIZE(s));

		if (i2c_burst_read(bus, ADDR, 0x3E, (uint8_t *)s, n * 6)) {
			break;
		}
		for (int i = 0; i < n; i++) {
			int64_t at = now - (int64_t)(left - 1 - i) * 1000 / KNOCK_HZ;

			if (raw_wanted) {
				(void)k_msgq_put(&raw_samples, s[i], K_NO_WAIT);
			}
			bool hit = knock_sample(&knock, s[i], tune.ths, tune.axes, tune.deaf_ms);

			if (unsettled) {
				unsettled--;
				continue;
			}
			if (hit) {
				k_spinlock_key_t key = k_spin_lock(&guard);

				if (pending.taps < IMU_TAPS) {
					pending.tap_at[pending.taps++] = at;
					found = true;
				}
				k_spin_unlock(&guard, key);
			}
		}
		left -= n;
	}
	if (found) {
		k_sem_give(waker);
	}
}

/* On the system workqueue (above the main thread). */
static void read_sources(struct k_work *work)
{
	uint8_t src; /* WAKE_UP_SRC: reading it releases INT1 */
	int err = i2c_reg_read_byte(bus, ADDR, 0x1B, &src);

	if (err) {
		if (++read_errors >= READ_ERRORS) {
			answering = false;
			k_sem_give(waker);
		}
		return;
	}
	read_errors = 0;
	k_work_reschedule(&late_work, K_MSEC(90)); /* also releases INT1 */
	if (settling || current_rate == IMU_OFF ||
	    (int32_t)(k_uptime_get_32() - settle_until) < 0) {
		return;
	}
	k_spinlock_key_t key = k_spin_lock(&guard);

	if (!pending.motion) {
		pending.motion = true;
		pending.motion_at = irq_at;
	}
	k_spin_unlock(&guard, key);
	k_sem_give(waker);
}
static K_WORK_DEFINE(read_work, read_sources);

static void on_int1(const struct device *dev, struct gpio_callback *cb, uint32_t pins)
{
	k_spinlock_key_t key = k_spin_lock(&guard);

	irq_at = k_uptime_get();
	k_spin_unlock(&guard, key);
	interrupts++;
	line_seen = true;
	k_work_submit(&read_work);
}

bool imu_set(enum imu_rate rate)
{
	settling = true;
	current_rate = rate;
	bool ok = device_is_ready(bus) && !configure(rate);

	if (rate == IMU_OFF) {
		k_spinlock_key_t key = k_spin_lock(&guard);

		pending = (struct imu_events){0};
		k_spin_unlock(&guard, key);
	}
	settle_until = k_uptime_get_32() + (rate == IMU_STILL ? SETTLE_STILL_MS : SETTLE_LISTEN_MS);
	read_errors = 0;
	answering = ok;
	knock = (struct knock){0};
	unsettled = KNOCK_HZ / 10;
	settling = false;
	if (ok && rate == IMU_LISTEN) {
		k_work_reschedule(&fifo_work, K_MSEC(FIFO_EVERY_MS));
	}
	return ok;
}

void imu_init(struct k_sem *wake)
{
	waker = wake;
	nrf_gpio_cfg(PIN_POWER, NRF_GPIO_PIN_DIR_OUTPUT, NRF_GPIO_PIN_INPUT_DISCONNECT,
		     NRF_GPIO_PIN_NOPULL, NRF_GPIO_PIN_S0H1, NRF_GPIO_PIN_NOSENSE);
	nrf_gpio_pin_set(PIN_POWER);
	k_msleep(50); /* sensor start-up */
	if (gpio_pin_configure(port, PIN_INT1, GPIO_INPUT | GPIO_PULL_DOWN)) {
		return;
	}
	gpio_init_callback(&callback, on_int1, BIT(PIN_INT1));
	if (gpio_add_callback(port, &callback) ||
	    gpio_pin_interrupt_configure(port, PIN_INT1, GPIO_INT_EDGE_RISING)) {
		return;
	}
	(void)imu_set(IMU_OFF);
}

struct imu_tune imu_tuning(void)
{
	return tune;
}

void imu_retune(struct imu_tune wanted)
{
	tune = wanted; /* read by the next FIFO pass */
}

void imu_raw(bool on)
{
	raw_wanted = on;
	k_msgq_purge(&raw_samples);
}

int imu_raw_read(int16_t out[][3], int max)
{
	int n = 0;

	while (n < max && !k_msgq_get(&raw_samples, out[n], K_NO_WAIT)) {
		n++;
	}
	return n;
}

bool imu_usable(void)
{
	return answering && line_seen;
}

bool imu_answering(void)
{
	return answering;
}

void imu_check(void)
{
	uint8_t odr = 0;

	if (current_rate == IMU_STILL &&
	    (i2c_reg_read_byte(bus, ADDR, 0x10, &odr) || odr != ODR_12)) {
		(void)imu_set(IMU_STILL);
	}
}

void imu_take(struct imu_events *e)
{
	k_spinlock_key_t key = k_spin_lock(&guard);

	*e = pending;
	pending = (struct imu_events){0};
	k_spin_unlock(&guard, key);
}

uint32_t imu_interrupts(void)
{
	return interrupts;
}
