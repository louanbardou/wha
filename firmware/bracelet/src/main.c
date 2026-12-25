/*
 * Bracelet firmware: Opus over BLE with an offline backlog.
 *
 * - Recording is the default as soon as a device is paired (rec.h): it starts by
 *   itself after any start-up (crash, flat battery, reset) and goes on after a
 *   charge or a full backlog, with or without the phone. START only picks the
 *   session; STOP holds until the next START or start-up (forgetting the band).
 * - Watchdog: a stuck thread, a stuck Bluetooth stack or a silent microphone
 *   restarts the board.
 * - Frames go to a backlog (RAM, then the 2 MB QSPI flash) and are freed only
 *   when the receiver acknowledges them. Backlog full: capture goes on and the
 *   oldest audio is overwritten (flag 2, and a gap in seq). A board reboot or
 *   power loss empties the backlog.
 * - The LED stays off, also while capturing (saves power).
 * - Gestures (mode.h, taps.h): 2 taps mark a moment, 3 taps
 *   pause 30 min. No motion for 10 min: still. In pause and still the microphone,
 *   the crystal and the encoder are off, recording stays asked for, and the
 *   capture position advances by the time off (offtime.h).
 * - Encrypted link, ONE paired device. While none is paired, the first one that
 *   asks is accepted, with no time limit; afterwards every other is refused.
 *   Forgetting it: charging cable gesture (gesture.h) or USB at 2400 baud. Both
 *   reboot, so the backlog is never handed to the next device.
 *
 * Microphone: on-board PDM (mic_pdm.c), or external I2S with -DMIC=i2s (mic.h).
 * Advertising: 100-150 ms for 30 s after start-up or a disconnection, then 1 s.
 * Notification (little endian): session u32, seq u32, index u32, flags u8,
 *   count u8, encode_us u16, dropped u16, misaligned u16, backlog u32,
 *   then count x [len u8, Opus]. count 0 = status heartbeat: every 5 s while
 *   listening (1 s with the live level), every 10 min with the microphone off,
 *   and at once on a change, a START / STOP or a subscription.
 *   flags: 1 recording, 2 backlog full, 4 flash error, 8 USB powered,
 *   16 charging (USB power without a computer): the mic is off.
 *   32 sound gate open (audio is being kept), 64 gate active, 128 three level
 *   bytes follow the header (-dBFS: peak level, noise floor, threshold), only
 *   while the receiver displays them (op 5). No extra packet is ever sent.
 * Sound gate (gate.c): silence is not encoded, stored or sent. seq stays
 * contiguous over skipped silence while index (capture position) jumps, so
 * silence and loss are different things. 1 s of pre-roll is kept (preroll.c).
 * Battery level: standard Battery Service, every 5 min, meaningful only without USB power.
 * Control write: op u8 (1 START, 2 STOP, 3 ACK, 4 GATE with session = 0 off / 1 on,
 * 5 LEVEL VIEW likewise, 6 SENSITIVITY with session = dB above the reference, 1..40,
 * 7 MINIMUM SOUND DURATION in tenths of a second, 0..60, 8 MINIMUM LEVEL in
 * displayed dB (dBFS + 102), 20..80, on top of the adaptive one, 0 = none,
 * 9 MARKER CONFIRMED with session = marker id,
 *   10 PAUSE with session = seconds from now, 0 to listen again,
 *   11 TIME with session = Unix time now,
 *   12 UPDATE (-DOTA=1) with session = 0x0DF0CAFE), session u32, seq u32.
 * -DSIMPLE=1: no taps, no pause, three LED signals (lamp.h).
 * -DOTA=1: op 12, or the USB port opened at 4800 baud, restarts into the
 *   bootloader's Bluetooth update mode (Adafruit, legacy DFU).
 * While the time is unknown (after a start-up), status packets carry a session
 * with the top bit set and no audio is sent until TIME (or a START).
 * EVENTS (read, notify): mode, pause left, time off, waiting markers (markers.h).
 * P0.13 is never touched. P0.14 is only ever driven low (see battery.h).
 */
#include <stdlib.h>
#include <string.h>
#include <zephyr/kernel.h>
#include <zephyr/device.h>
#include <zephyr/drivers/gpio.h>
#include <zephyr/drivers/uart.h>
#include <zephyr/drivers/flash.h>
#include <zephyr/drivers/watchdog.h>
#include <zephyr/drivers/clock_control.h>
#include <zephyr/drivers/clock_control/nrf_clock_control.h>
#include <zephyr/sys/ring_buffer.h>
#include <zephyr/sys/reboot.h>
#include <zephyr/sys/byteorder.h>
#include <zephyr/random/random.h>
#include <zephyr/usb/usb_device.h>
#include <zephyr/bluetooth/bluetooth.h>
#include <zephyr/bluetooth/conn.h>
#include <zephyr/bluetooth/gatt.h>
#include <zephyr/bluetooth/uuid.h>
#include <zephyr/bluetooth/services/bas.h>
#include <zephyr/settings/settings.h>
#include <hal/nrf_gpio.h>
#include <soc.h>
#include "opus.h"
#include "store.h"
#include "battery.h"
#include "gate.h"
#include "preroll.h"
#include "burst.h"
#include "gesture.h"
#include "mode.h"
#include "offtime.h"
#include "markers.h"
#include "imu.h"
#include "mic.h"
#include "rec.h"
#ifdef SIMPLE
#include "lamp.h"
#endif

#define FRAME 320
#define HEADER 24
#define MAX_NOTIFY 244
#define FLAG_RECORDING 1
#define FLAG_FULL 2
#define FLAG_FLASH_ERROR 4
#define FLAG_USB 8
#define FLAG_CHARGING 16
#define FLAG_GATE_OPEN 32
#define FLAG_GATING 64

static volatile uint32_t dropped, mic_blocks;
static int64_t delivered_us; /* last block; read only once the microphone is stopped */
RING_BUF_DECLARE(pcm_ring, 16 * FRAME * 2); /* 320 ms: covers flash stalls */
K_SEM_DEFINE(pcm_ready, 0, 1);
K_SEM_DEFINE(send_work, 0, 1);
K_SEM_DEFINE(spill_work, 0, 1);
/* Set when recording, gate or power state changes: a status packet is sent at once. */
static volatile bool status_changed;
/*
 * Power: threads sleep until there is work. Status heartbeat every 5 s (1 s while
 * the live level is displayed); audio is sent in bursts of about 2 s.
 */
#define HEARTBEAT_MS 5000
#define HEARTBEAT_VIEWING_MS 1000
#define HEARTBEAT_OFF_MS (10 * 60 * 1000) /* still, pause or not recording */
#define BATCH_FRAMES 100
#define BATCH_MS 2000
#define BATTERY_MS (5 * 60 * 1000)
#define SECURE_WITHIN_S 30
#define ADV_FAST_MS 30000
#define ADV_SLOW_INTERVAL 1636 /* 1022.5 ms, in 0.625 ms units */
#define MARK_FORCE_FRAMES (30 * 1000000 / FRAME_US + 1) /* 30 s kept after a mark */
#define IMU_CHECK_MS (5 * 60 * 1000)
K_MUTEX_DEFINE(lock); /* protects the store and the fields below */
static uint8_t encoder_mem[28000] __aligned(8); /* mono fixed-point needs < 24.7 KB */

static bool recording, full;
static bool stopped; /* STOP received: until the next START or start-up */
static int64_t clock_us;    /* Unix time of uptime zero, 0 unknown (rec.h) */
static int64_t started_us;  /* uptime at the start of a provisional session */
/* What the watchdog watches: when each thread's current step began, 0 = waiting. */
static volatile int64_t sender_busy, spiller_busy, pulse_at;
static const struct device *const wdt = DEVICE_DT_GET(DT_NODELABEL(wdt0));
static int wdt_channel = -1;
static uint32_t session, frame_index, next_seq, acked_next, cursor;
static volatile uint16_t last_encode_us;
static volatile bool gating = true, gate_open;
static struct gate sound_gate;
static struct preroll delay_line;
static int32_t level_peak = -12000;
static volatile bool viewing_level;
static volatile int32_t gate_margin_cdb = GATE_ON_CDB;
static volatile uint16_t gate_min_frames = GATE_MIN_FRAMES;
static volatile int32_t gate_fixed_cdb; /* 0 = no minimum level */
/* Latest start/stop request from the receiver, applied by the main thread. */
static volatile uint8_t request;
static uint32_t request_session;
static bool pause_asked; /* command 10, applied by the main loop */
static uint32_t pause_asked_s;
/* Gestures. mode and force_end belong to the main thread; the others are under lock. */
static struct mode mode;
static uint32_t force_end; /* positions below it are kept whatever the gate says */
static struct offtime off_time;
static struct markers marks;
static uint8_t shown_state;
static int64_t shown_pause_end;
static volatile bool mic_on, events_subscribed, events_changed;
static uint32_t taps_seen, marks_made;

static int64_t now_us(void)
{
	return k_ticks_to_us_floor64(k_uptime_ticks());
}

static const struct device *const cdc = DEVICE_DT_GET(DT_NODELABEL(cdc_test));
static const struct device *const qspi = DEVICE_DT_GET(DT_NODELABEL(p25q16h));
static const struct gpio_dt_spec led = GPIO_DT_SPEC_GET(DT_ALIAS(led1), gpios);

/* Developer mode (rec.h, rec_charging): a computer that configured the USB device
 * and opened the serial port is not "a charger". */
static volatile bool usb_host, usb_dtr;
static volatile bool usb_powered, charging;
static volatile bool cable_changed; /* look at the cable at once */

static void usb_status(enum usb_dc_status_code status, const uint8_t *param)
{
	if (status == USB_DC_CONFIGURED) {
		usb_host = true;
	} else if (status == USB_DC_DISCONNECTED) {
		usb_host = false;
	}
	/* Cable plugged or removed (also on a plain charger): wake the main loop. */
	if (status == USB_DC_CONNECTED || status == USB_DC_DISCONNECTED) {
		cable_changed = true;
		k_sem_give(&pcm_ready);
	}
}

static void power_poll(void)
{
	static int64_t plugged_at = -1;
	bool vbus = NRF_POWER->USBREGSTATUS & POWER_USBREGSTATUS_VBUSDETECT_Msk;

	if (!vbus) {
		plugged_at = -1;
		usb_host = false;
		usb_dtr = false;
	} else if (plugged_at < 0) {
		plugged_at = k_uptime_get();
	}
	usb_powered = vbus;
	charging = rec_charging(vbus, usb_host, usb_dtr, vbus ? k_uptime_get() - plugged_at : 0);
}

static int battery_millivolts(void)
{
	static volatile int16_t sample;
	int32_t sum = 0;

	NRF_SAADC->RESOLUTION = SAADC_RESOLUTION_VAL_12bit;
	NRF_SAADC->CH[0].PSELP = SAADC_CH_PSELP_PSELP_AnalogInput7;
	NRF_SAADC->CH[0].PSELN = SAADC_CH_PSELN_PSELN_NC;
	/* gain 1/6, 0.6 V reference: 3.6 V full scale; long acquisition (high impedance). */
	NRF_SAADC->CH[0].CONFIG = (SAADC_CH_CONFIG_GAIN_Gain1_6 << SAADC_CH_CONFIG_GAIN_Pos) |
		(SAADC_CH_CONFIG_REFSEL_Internal << SAADC_CH_CONFIG_REFSEL_Pos) |
		(SAADC_CH_CONFIG_TACQ_40us << SAADC_CH_CONFIG_TACQ_Pos);
	NRF_SAADC->ENABLE = 1;
	for (int i = 0; i < 8; i++) {
		NRF_SAADC->RESULT.PTR = (uint32_t)&sample;
		NRF_SAADC->RESULT.MAXCNT = 1;
		NRF_SAADC->EVENTS_STARTED = 0;
		NRF_SAADC->TASKS_START = 1;
		for (int t = 0; t < 100 && !NRF_SAADC->EVENTS_STARTED; t++) {
			k_busy_wait(2);
		}
		NRF_SAADC->EVENTS_END = 0;
		NRF_SAADC->TASKS_SAMPLE = 1;
		for (int t = 0; t < 100 && !NRF_SAADC->EVENTS_END; t++) {
			k_busy_wait(2);
		}
		sum += MAX(sample, 0);
	}
	NRF_SAADC->EVENTS_STOPPED = 0;
	NRF_SAADC->TASKS_STOP = 1;
	for (int t = 0; t < 100 && !NRF_SAADC->EVENTS_STOPPED; t++) {
		k_busy_wait(2);
	}
	NRF_SAADC->ENABLE = 0;
	return (int64_t)(sum / 8) * 3600 * 1510 / (4096 * 510);
}

#if defined(SIMPLE) || defined(OTA)
static volatile int battery_level = -1; /* percent, -1 not measured */
#endif

#ifdef OTA
#define OTA_MAGIC 0x0DF0CAFE
#define OTA_LOWEST_PERCENT 30
/* The bootloader never gives up once in update mode: not on a low battery. */
static void ota_restart(struct k_work *work)
{
	NRF_POWER->GPREGRET = 0xA8; /* DFU_MAGIC_OTA_RESET */
	NVIC_SystemReset();
}
static K_WORK_DELAYABLE_DEFINE(ota_work, ota_restart);

static void ota_ask(void)
{
	if (usb_powered || battery_level >= OTA_LOWEST_PERCENT) {
		k_work_reschedule(&ota_work, K_SECONDS(1)); /* the answer leaves first */
	}
}
#endif

/* Every 5 min, smoothed. First value as soon as the cable is removed. */
static void battery_poll(void)
{
	static int64_t next;
	static int smooth;

	if (usb_powered) {
		smooth = 0; /* the charger voltage says nothing about the level */
		next = 0;
		return;
	}
	if (k_uptime_get() < next) {
		return;
	}
	next = k_uptime_get() + BATTERY_MS;
	int mv = battery_millivolts();

	smooth = smooth ? (smooth + mv) / 2 : mv;
#if defined(SIMPLE) || defined(OTA)
	battery_level = battery_percent(smooth);
#endif
	bt_bas_set_battery_level(battery_percent(smooth));
}

static int block_read(uint32_t block, void *dst)
{
	return flash_read(qspi, block * STORE_BLOCK, dst, STORE_BLOCK);
}

static int block_write(uint32_t block, const void *source)
{
	int err = flash_erase(qspi, block * STORE_BLOCK, STORE_BLOCK);

	return err ? err : flash_write(qspi, block * STORE_BLOCK, source, STORE_BLOCK);
}

static const struct store_flash flash_io = {block_read, block_write};

void mic_deliver(const int16_t *pcm, unsigned samples)
{
	mic_blocks++;
	delivered_us = k_ticks_to_us_floor64(k_uptime_ticks());
	if (ring_buf_space_get(&pcm_ring) >= samples * 2) {
		ring_buf_put(&pcm_ring, (const uint8_t *)pcm, samples * 2);
		k_sem_give(&pcm_ready);
	} else {
		dropped++;
	}
}

/*
 * The 32 MHz crystal is needed for an accurate audio rate: requested only while
 * capturing (the radio and USB drivers request it themselves when they need it).
 */
static struct onoff_client clock_client;

static void crystal(bool on)
{
	struct onoff_manager *mgr = z_nrf_clock_control_get_onoff(CLOCK_CONTROL_NRF_SUBSYS_HF);

	if (!on) {
		(void)onoff_cancel_or_release(mgr, &clock_client);
		return;
	}
	int result;

	sys_notify_init_spinwait(&clock_client.notify);
	if (onoff_request(mgr, &clock_client) < 0) {
		return;
	}
	for (int i = 0; i < 100 && sys_notify_fetch_result(&clock_client.notify, &result) == -EAGAIN; i++) {
		k_busy_wait(100);
	}
}

static void capture_start(void)
{
	crystal(true);
	ring_buf_reset(&pcm_ring);
	mic_start();
}

static void capture_stop(void)
{
	mic_stop();
	crystal(false);
}

#define UUID_SERVICE BT_UUID_128_ENCODE(0x73af9c72, 0x93fd, 0x4c1d, 0x9084, 0x67e9297d4ce6)
#define UUID_AUDIO BT_UUID_128_ENCODE(0x2c7a5e10, 0x6b1f, 0x4f0e, 0x9a43, 0x5d1c8e7b2a01)
#define UUID_CONTROL BT_UUID_128_ENCODE(0x2c7a5e10, 0x6b1f, 0x4f0e, 0x9a43, 0x5d1c8e7b2a02)
static struct bt_uuid_128 service_uuid = BT_UUID_INIT_128(UUID_SERVICE);
static struct bt_uuid_128 audio_uuid = BT_UUID_INIT_128(UUID_AUDIO);
static struct bt_uuid_128 control_uuid = BT_UUID_INIT_128(UUID_CONTROL);
#define UUID_LINK BT_UUID_128_ENCODE(0x2c7a5e10, 0x6b1f, 0x4f0e, 0x9a43, 0x5d1c8e7b2a03)
static struct bt_uuid_128 link_uuid = BT_UUID_INIT_128(UUID_LINK);
#define UUID_EVENTS BT_UUID_128_ENCODE(0x2c7a5e10, 0x6b1f, 0x4f0e, 0x9a43, 0x5d1c8e7b2a04)
static struct bt_uuid_128 events_uuid = BT_UUID_INIT_128(UUID_EVENTS);
static struct bt_conn *current;
static volatile bool subscribed;

/* Radio settings actually in use (decided by the phone): interval in 1.25 ms
 * units, skipped events allowed, supervision timeout in 10 ms units. */
static volatile uint16_t link_interval, link_latency, link_timeout;

static void param_updated(struct bt_conn *conn, uint16_t interval, uint16_t latency, uint16_t timeout)
{
	link_interval = interval;
	link_latency = latency;
	link_timeout = timeout;
}

static ssize_t link_read(struct bt_conn *conn, const struct bt_gatt_attr *attr, void *buf,
			 uint16_t len, uint16_t offset)
{
	uint8_t value[6];

	sys_put_le16(link_interval, value);
	sys_put_le16(link_latency, value + 2);
	sys_put_le16(link_timeout, value + 4);
	return bt_gatt_attr_read(conn, attr, buf, len, offset, value, sizeof(value));
}

/* Explicit writes only: a restored subscription must not start the flow. */
static ssize_t ccc_write(struct bt_conn *conn, const struct bt_gatt_attr *attr, uint16_t value)
{
	k_mutex_lock(&lock, K_FOREVER);
	subscribed = value == BT_GATT_CCC_NOTIFY;
	cursor = acked_next; /* resend everything not acknowledged */
	status_changed = true;
	k_mutex_unlock(&lock);
	k_sem_give(&send_work);
	return sizeof(value);
}

static ssize_t events_ccc_write(struct bt_conn *conn, const struct bt_gatt_attr *attr, uint16_t value)
{
	k_mutex_lock(&lock, K_FOREVER);
	events_subscribed = value == BT_GATT_CCC_NOTIFY;
	events_changed = true;
	k_mutex_unlock(&lock);
	k_sem_give(&send_work);
	return sizeof(value);
}

/* The EVENTS value; the lock is held. */
static size_t events_value(uint8_t *out, size_t cap)
{
	int64_t left = shown_pause_end ? shown_pause_end - k_uptime_get() : 0;

	return markers_events(&marks, out, cap, shown_state,
			      left > 0 ? MIN((left + 999) / 1000, UINT16_MAX) : 0,
			      off_time.total + offtime_pending(&off_time, now_us()));
}

static ssize_t events_read(struct bt_conn *conn, const struct bt_gatt_attr *attr, void *buf,
			   uint16_t len, uint16_t offset)
{
	uint8_t value[EVENTS_MAX];

	k_mutex_lock(&lock, K_FOREVER);
	size_t n = events_value(value, sizeof(value));

	k_mutex_unlock(&lock);
	return bt_gatt_attr_read(conn, attr, buf, len, offset, value, n);
}

/* The time, from the phone; the lock is held. A provisional session takes its real start time. */
static void set_clock(uint32_t unix_s)
{
	if (!clock_valid(unix_s)) {
		return;
	}
	bool first = !clock_us;

	clock_us = clock_offset(unix_s, now_us());
	if (!first || !session_provisional(session)) {
		return;
	}
	uint32_t real = clock_at(clock_us, started_us);

	store_rename(session, real);
	for (int i = 0; i < MARKERS_MAX; i++) {
		if (marks.q[i].session == session) {
			marks.q[i].session = real;
		}
	}
	session = real;
	status_changed = events_changed = true;
	k_sem_give(&send_work);
}

static ssize_t control_write(struct bt_conn *conn, const struct bt_gatt_attr *attr,
			     const void *buf, uint16_t len, uint16_t offset, uint8_t flags)
{
	const uint8_t *p = buf;

	if (offset || len != 9) {
		return BT_GATT_ERR(BT_ATT_ERR_INVALID_ATTRIBUTE_LEN);
	}
	uint32_t s = sys_get_le32(p + 1), seq = sys_get_le32(p + 5);

	k_mutex_lock(&lock, K_FOREVER);
	if (p[0] == 5) {
		status_changed = true;
		k_sem_give(&send_work);
	}
	if (p[0] == 8) {
		/* same scale as the app: displayed dB = dBFS + 102 */
		gate_fixed_cdb = s ? ((int32_t)CLAMP(s, 20, 80) - 102) * 100 : 0;
	}
	if (p[0] == 7) {
		/* tenths of a second -> 19.84 ms frames */
		gate_min_frames = MIN(MIN(s, 100) * 1000 / 198, GATE_MIN_FRAMES_HIGHEST); /* 60 -> 303 */
	} else if (p[0] == 6) {
		gate_margin_cdb = CLAMP(MIN(s, 100) * 100, GATE_ON_LOWEST_CDB, GATE_ON_HIGHEST_CDB);
	} else if (p[0] == 5) {
		viewing_level = s != 0;
	} else if (p[0] == 4) {
		gating = s != 0;
	} else if (p[0] == 11) {
		set_clock(s);
	} else if (p[0] == 1 || p[0] == 2) {
		if (p[0] == 1 && !clock_us) {
			set_clock(s); /* a receiver that never sends TIME: its session is the time */
		}
		request = p[0];
		request_session = s;
	} else if (p[0] == 3 && seq < next_seq && store_ack(s, seq)) {
		acked_next = MAX(acked_next, seq + 1);
#ifdef OTA
	} else if (p[0] == 12 && s == OTA_MAGIC) {
		ota_ask();
#endif
	} else if (p[0] == 10) {
		pause_asked = true;
		pause_asked_s = s;
	} else if (p[0] == 9 && markers_ack(&marks, s)) {
		events_changed = true; /* more markers than one value holds */
		k_sem_give(&send_work);
	}
	k_mutex_unlock(&lock);
	k_sem_give(&pcm_ready);
	return len;
}

static struct _bt_gatt_ccc audio_ccc = BT_GATT_CCC_INITIALIZER(NULL, ccc_write, NULL);
static struct _bt_gatt_ccc events_ccc = BT_GATT_CCC_INITIALIZER(NULL, events_ccc_write, NULL);
#define ATTR_AUDIO 2
#define ATTR_EVENTS 9

BT_GATT_SERVICE_DEFINE(audio_svc,
	BT_GATT_PRIMARY_SERVICE(&service_uuid),
	BT_GATT_CHARACTERISTIC(&audio_uuid.uuid, BT_GATT_CHRC_NOTIFY, BT_GATT_PERM_NONE,
			       NULL, NULL, NULL),
	BT_GATT_CCC_MANAGED(&audio_ccc, BT_GATT_PERM_READ_ENCRYPT | BT_GATT_PERM_WRITE_ENCRYPT),
	BT_GATT_CHARACTERISTIC(&control_uuid.uuid, BT_GATT_CHRC_WRITE,
			       BT_GATT_PERM_WRITE_ENCRYPT, NULL, control_write, NULL),
	BT_GATT_CHARACTERISTIC(&link_uuid.uuid, BT_GATT_CHRC_READ,
			       BT_GATT_PERM_READ_ENCRYPT, link_read, NULL, NULL),
	BT_GATT_CHARACTERISTIC(&events_uuid.uuid, BT_GATT_CHRC_READ | BT_GATT_CHRC_NOTIFY,
			       BT_GATT_PERM_READ_ENCRYPT, events_read, NULL, NULL),
	BT_GATT_CCC_MANAGED(&events_ccc, BT_GATT_PERM_READ_ENCRYPT | BT_GATT_PERM_WRITE_ENCRYPT),
);

static void count_bond(const struct bt_bond_info *info, void *count)
{
	(*(int *)count)++;
}

static int bonds(void)
{
	int n = 0;

	bt_foreach_bond(BT_ID_DEFAULT, count_bond, &n);
	return n;
}

/* One paired device: a new one is accepted only while there is none. */
static enum bt_security_err pairing_accept(struct bt_conn *conn,
					   const struct bt_conn_pairing_feat *const feat)
{
	return bonds() ? BT_SECURITY_ERR_PAIR_NOT_ALLOWED : BT_SECURITY_ERR_SUCCESS;
}

static struct bt_conn_auth_cb auth_cb = {.pairing_accept = pairing_accept};

/* There is a single connection: nobody keeps it without securing it, so the
 * board stays visible (also to a new device after the old one was forgotten). */
static void drop_unsecured(struct k_work *work)
{
	struct bt_conn *conn = NULL;

	k_mutex_lock(&lock, K_FOREVER);
	if (current) {
		conn = bt_conn_ref(current);
	}
	k_mutex_unlock(&lock);
	if (!conn) {
		return;
	}
	if (bt_conn_get_security(conn) < BT_SECURITY_L2) {
		(void)bt_conn_disconnect(conn, BT_HCI_ERR_AUTH_FAIL);
	}
	bt_conn_unref(conn);
}
static K_WORK_DELAYABLE_DEFINE(secure_check, drop_unsecured);

/* Erases the pairing; the reboot also empties the backlog. */
static void forget_device(void)
{
	(void)bt_unpair(BT_ID_DEFAULT, BT_ADDR_LE_ANY);
	k_msleep(300); /* lets the disconnection leave; visible again right after */
	sys_reboot(SYS_REBOOT_COLD);
}

static const struct bt_data ad[] = {
	BT_DATA_BYTES(BT_DATA_FLAGS, (BT_LE_AD_GENERAL | BT_LE_AD_NO_BREDR)),
	BT_DATA_BYTES(BT_DATA_UUID128_ALL, UUID_SERVICE),
};
static const struct bt_data sd[] = {
	BT_DATA(BT_DATA_NAME_COMPLETE, CONFIG_BT_DEVICE_NAME, sizeof(CONFIG_BT_DEVICE_NAME) - 1),
};

/*
 * Advertising is started here only (ONE_TIME: the stack never resumes it by
 * itself, with other parameters than wanted). Fast for a while after start-up or
 * a disconnection, then slow, with no time limit. Runs on the system workqueue.
 */
static int64_t adv_fast_until;

static int advertise(bool fast)
{
	return bt_le_adv_start(BT_LE_ADV_PARAM(BT_LE_ADV_OPT_CONNECTABLE | BT_LE_ADV_OPT_ONE_TIME,
					       fast ? BT_GAP_ADV_FAST_INT_MIN_2 : ADV_SLOW_INTERVAL,
					       fast ? BT_GAP_ADV_FAST_INT_MAX_2 : ADV_SLOW_INTERVAL,
					       NULL),
			       ad, ARRAY_SIZE(ad), sd, ARRAY_SIZE(sd));
}

static void advertise_work(struct k_work *work)
{
	struct k_work_delayable *self = k_work_delayable_from_work(work);

	if (current) {
		return; /* the single slot is taken */
	}
	(void)bt_le_adv_stop();
	int64_t fast_left = adv_fast_until - k_uptime_get();

	if (advertise(fast_left > 0)) {
		k_work_reschedule(self, K_SECONDS(1)); /* e.g. the old connection not yet freed */
	} else if (fast_left > 0) {
		k_work_reschedule(self, K_MSEC(fast_left));
	}
}
static K_WORK_DELAYABLE_DEFINE(adv_work, advertise_work);

static void connected(struct bt_conn *conn, uint8_t err)
{
	if (!err) {
		k_mutex_lock(&lock, K_FOREVER);
		current = bt_conn_ref(conn);
		k_mutex_unlock(&lock);
		k_work_cancel_delayable(&adv_work);
		k_work_reschedule(&secure_check, K_SECONDS(SECURE_WITHIN_S));
		/*
		 * 30-45 ms; with nothing to send the board may skip 30 events (about
		 * 1 s asleep). Data does not wait: the board answers the next event.
		 * Within Apple's QA1931 limits: 45 ms x 31 = 1.4 s, timeout 6 s.
		 */
		struct bt_conn_info info;

		if (!bt_conn_get_info(conn, &info)) {
			link_interval = info.le.interval;
			link_latency = info.le.latency;
			link_timeout = info.le.timeout;
		}
		bt_conn_le_param_update(conn, BT_LE_CONN_PARAM(24, 36, 30, 600));
	} else {
		k_work_reschedule(&adv_work, K_MSEC(100));
	}
}

static void disconnected(struct bt_conn *conn, uint8_t reason)
{
	k_mutex_lock(&lock, K_FOREVER);
	subscribed = false;
	events_subscribed = false;
	viewing_level = false;
	if (current) {
		bt_conn_unref(current);
		current = NULL;
	}
	k_mutex_unlock(&lock);
	adv_fast_until = k_uptime_get() + ADV_FAST_MS;
	k_work_reschedule(&adv_work, K_MSEC(100));
}

BT_CONN_CB_DEFINE(conn_cb) = {.connected = connected, .disconnected = disconnected,
			      .le_param_updated = param_updated};

static void sender(void)
{
	static uint8_t packet[MAX_NOTIFY];
	int64_t last_send = 0;
	k_timeout_t nap = K_FOREVER;
	bool draining = false;

	while (1) {
		sender_busy = 0;
		k_sem_take(&send_work, nap);
		nap = K_FOREVER; /* nobody subscribed: woken by the subscription */
		while (1) {
			sender_busy = k_uptime_get();
			struct bt_conn *conn = NULL;
			uint32_t seq = 0, s = 0, index = 0;
			size_t len = 0;
			int count = 0;
			int64_t now = k_uptime_get();

			k_mutex_lock(&lock, K_FOREVER);
			if (current && bt_conn_get_security(current) >= BT_SECURITY_L2) {
				conn = bt_conn_ref(current);
			}
			if (conn && events_subscribed && events_changed) {
				static uint8_t value[EVENTS_MAX];
				size_t n = events_value(value, MIN(bt_gatt_get_mtu(conn) - 3, EVENTS_MAX));

				events_changed = false;
				k_mutex_unlock(&lock);
				int err = bt_gatt_notify(conn, &audio_svc.attrs[ATTR_EVENTS], value, n);

				bt_conn_unref(conn);
				if (err && err != -EINVAL) {
					events_changed = true;
					nap = K_MSEC(20);
					break;
				}
				continue;
			}
			if (!conn || !subscribed) {
				k_mutex_unlock(&lock);
				if (conn) {
					bt_conn_unref(conn);
				}
				break;
			}
			int cap = MIN(bt_gatt_get_mtu(conn) - 3, MAX_NOTIFY) - HEADER;

			cursor = MAX(cursor, acked_next);
			seq = cursor;
			bool viewing = viewing_level && mic_on;
			int extra = viewing ? 3 : 0;

			cap -= extra;
			/* Live: gather a burst so the radio can sleep in between. */
			int batch_ms = viewing ? 80 : BATCH_MS;
			bool wait = burst_hold(&draining, next_seq - cursor, now - last_send,
					       viewing ? 3 : BATCH_FRAMES, batch_ms) && recording;
			int heartbeat_ms = !mic_on ? HEARTBEAT_OFF_MS :
					   viewing ? HEARTBEAT_VIEWING_MS : HEARTBEAT_MS;

			/* A change is announced by a packet without frames, ahead of the
			 * backlog (whose packets may belong to an older session). */
			/* Without the time, audio cannot be dated: it waits. */
			if (!status_changed && !wait && clock_us && cap >= 1 + STORE_MAX_FRAME) {
				count = store_read(&seq, &s, &index, packet + HEADER + extra, cap, &len);
			}
			if (count <= 0 && !status_changed && now - last_send < heartbeat_ms) {
				/* Audio waiting but not readable (small MTU, flash error): retry soon. */
				int64_t due = last_send + (next_seq == cursor ? heartbeat_ms :
							   wait ? batch_ms : MIN(heartbeat_ms, HEARTBEAT_MS)) - now;

				nap = K_MSEC(MAX(due, 10));
				k_mutex_unlock(&lock);
				bt_conn_unref(conn);
				break;
			}
			if (count <= 0) { /* heartbeat */
				count = 0;
				len = 0;
				s = session;
				seq = cursor;
				index = frame_index + offtime_pending(&off_time, now_us());
			}
			bool announcing = status_changed;

			status_changed = false;
			sys_put_le32(s, packet);
			sys_put_le32(seq, packet + 4);
			sys_put_le32(index, packet + 8);
			packet[12] = (recording ? FLAG_RECORDING : 0) | (full ? FLAG_FULL : 0) |
				     (store_flash_errors() ? FLAG_FLASH_ERROR : 0) |
				     (usb_powered ? FLAG_USB : 0) | (charging ? FLAG_CHARGING : 0) |
				     (mic_on && (gate_open || !gating) ? FLAG_GATE_OPEN : 0) |
				     (gating ? FLAG_GATING : 0);
			if (extra) {
				packet[12] |= 128;
				packet[HEADER] = CLAMP(-level_peak / 100, 0, 255);
				packet[HEADER + 1] = CLAMP(-sound_gate.floor / 100, 0, 255);
				packet[HEADER + 2] = CLAMP(-sound_gate.threshold / 100, 0, 255);
				level_peak = -12000;
			}
			packet[13] = count;
			sys_put_le16(last_encode_us, packet + 14);
			sys_put_le16(MIN(dropped, UINT16_MAX), packet + 16);
			sys_put_le16(MIN(mic_misaligned, UINT16_MAX), packet + 18);
			sys_put_le32(next_seq - acked_next, packet + 20);
			uint32_t expected_cursor = cursor;

			k_mutex_unlock(&lock);
			/* May block for a radio buffer: never under the lock. */
			int err = bt_gatt_notify(conn, &audio_svc.attrs[ATTR_AUDIO], packet, HEADER + extra + len);

			bt_conn_unref(conn);
			if (err) {
				if (announcing) {
					status_changed = true; /* the next one may be 10 min away */
				}
				k_msleep(10);
				nap = K_MSEC(20); /* radio busy: try again soon */
				break;
			}
			last_send = now;
			k_mutex_lock(&lock, K_FOREVER);
			if (count && cursor == expected_cursor) { /* not rewound meanwhile */
				cursor = seq + count;
			}
			k_mutex_unlock(&lock);
			if (!count && !announcing) {
				nap = K_MSEC(viewing ? 80 : BATCH_MS);
				break;
			}
		}
	}
}
K_THREAD_DEFINE(sender_id, 3072, sender, NULL, NULL, NULL, 5, 0, 0);

static void spiller(void)
{
	while (1) {
		uint32_t block;
		const void *data;

		k_mutex_lock(&lock, K_FOREVER);
		bool work = store_spill_begin(&block, &data);

		k_mutex_unlock(&lock);
		if (!work) {
			spiller_busy = 0;
			k_sem_take(&spill_work, K_FOREVER);
			continue;
		}
		spiller_busy = k_uptime_get();
		int err = device_is_ready(qspi) ? block_write(block, data) : -ENODEV;

		k_mutex_lock(&lock, K_FOREVER);
		store_spill_end(err);
		k_mutex_unlock(&lock);
		if (err) {
			k_msleep(500);
		}
	}
}
K_THREAD_DEFINE(spiller_id, 3072, spiller, NULL, NULL, NULL, 6, 0, 0);

/*
 * USB commands, by baud rate at port opening: 1200 UF2 disk, 2400 forgets the
 * paired device.
 */
static void check_usb_command(void)
{
	static uint32_t previous_dtr;
	uint32_t baud = 0, dtr = 0;

	if (uart_line_ctrl_get(cdc, UART_LINE_CTRL_BAUD_RATE, &baud) ||
	    uart_line_ctrl_get(cdc, UART_LINE_CTRL_DTR, &dtr)) {
		return;
	}
	bool opened = dtr && !previous_dtr;

	usb_dtr = dtr;
	previous_dtr = dtr;
	if (baud == 1200) {
		NRF_POWER->GPREGRET = 0x57;
		NVIC_SystemReset();
	}
	if (opened && baud == 2400) {
		forget_device();
	}
#ifdef OTA
	if (opened && baud == 4800) {
		ota_ask();
	}
#endif
}

static OpusEncoder *const encoder = (OpusEncoder *)encoder_mem;

/* Encodes one kept frame; index is its capture position in the session. */
static void encode_frame(const int16_t *pcm, uint32_t index)
{
	static uint8_t opus[STORE_MAX_FRAME];
	uint32_t t0 = DWT->CYCCNT;
	int32_t n = opus_encode(encoder, pcm, FRAME, opus, sizeof(opus));

	last_encode_us = MIN((DWT->CYCCNT - t0) / 64, UINT16_MAX);
	k_mutex_lock(&lock, K_FOREVER);
	enum store_push r = n > 0 ? store_push(session, next_seq, index, opus, n) : STORE_BUSY;

	if (r != STORE_OK) {
		dropped++; /* seq still advances: the loss stays visible */
	}
	next_seq++;
	static unsigned lost;

	if (store_overwritten() != lost) {
		lost = store_overwritten();
		full = true; /* until some room comes back */
	}
	k_mutex_unlock(&lock);
	k_sem_give(&send_work);
	k_sem_give(&spill_work);
}

/* One captured frame: through the gate, then encoded now or held in the delay line. */
static void take_frame(void)
{
	static int16_t pcm[FRAME];
	bool opened;

	k_mutex_lock(&lock, K_FOREVER);
	if (off_time.off) { /* first frame heard again: skip the time off */
		int64_t first = now_us() - (int64_t)(ring_buf_size_get(&pcm_ring) / 2) * SAMPLE_US;

		frame_index += offtime_end(&off_time, first);
	}
	k_mutex_unlock(&lock);
	ring_buf_get(&pcm_ring, (uint8_t *)pcm, sizeof(pcm));
	uint32_t index = frame_index++;
	/* Always run, so the noise floor is known when gating is switched on. */
	sound_gate.on_cdb = gate_margin_cdb;
	sound_gate.min_frames = gate_min_frames;
	sound_gate.fixed_cdb = gate_fixed_cdb;
	bool open = gate_process(&sound_gate, pcm, &opened) || index < force_end;
	bool keep = open || !gating;

	if (open && !gate_open && gating) {
		opus_encoder_ctl(encoder, OPUS_RESET_STATE); /* new episode after silence */
	}
	gate_open = open;
	level_peak = MAX(level_peak, sound_gate.level); /* since the last report */
	if (keep && !delay_line.count) {
		encode_frame(pcm, index);
		return;
	}
	if (keep) {
		preroll_keep(&delay_line, index);
	}
	/* Frames still owed to the encoder are never trimmed to the pre-roll length. */
	bool room = keep || sound_gate.candidate || preroll_owes(&delay_line);

	if (!preroll_push(&delay_line, index, pcm, room ? PREROLL_CAPACITY : PREROLL_FRAMES)) {
		dropped++;
	}
}

/* While audio is being kept, empties the delay line (faster than it fills). */
static bool drain_one(void)
{
	static int16_t pcm[FRAME];
	uint32_t index;

	if ((gating && !preroll_owes(&delay_line)) || !preroll_pop(&delay_line, &index, pcm)) {
		return false;
	}
	encode_frame(pcm, index);
	return true;
}

/* A moment to remember: the position of the capture at time at (ms). */
static void mark(int64_t at)
{
	k_mutex_lock(&lock, K_FOREVER);
	uint32_t position = frame_index + (off_time.off ? offtime_pending(&off_time, now_us()) :
					   ring_buf_size_get(&pcm_ring) / (FRAME * 2));
	uint32_t back = (k_uptime_get() - at) * 1000 / FRAME_US;
	uint32_t index = position > back ? position - back : 0;

	markers_add(&marks, session, index);
	marks_made++;
	force_end = index + MARK_FORCE_FRAMES;
	events_changed = true;
	k_mutex_unlock(&lock);
	k_sem_give(&send_work);
}

static void feed(struct mode_input in, int64_t when)
{
	if (mode_step(&mode, in, when)) {
		mark(mode.mark_at);
	}
}

static void usb_say(const char *text, int n);

/*
 * Tap tuning over USB (tools/tap_tuner.py). The line
 * "SET ths axes shock quiet min max confirm rejected try" changes the settings
 * until the next reboot. With try=1, taps are only reported: no mark, no pause.
 * try lapses 5 s after the last line, so a closed screen cannot leave it on.
 */
static struct taps shown; /* a second detector, for the report only */
static int64_t try_until;

static bool trying(void)
{
	return k_uptime_get() < try_until;
}

static int64_t raw_until; /* "RAW" lines keep the raw stream on for 3 s */

/* "A <index of first sample> <12 hex digits per sample: x y z>" */
static void raw_poll(void)
{
	static int16_t s[20][3];
	static char text[16 + 20 * 12 + 2];
	static uint32_t index;
	static bool on;
	bool wanted = k_uptime_get() < raw_until;

	if (wanted != on) {
		on = wanted;
		index = 0;
		imu_raw(on);
	}
	for (int round = 0; on && round < 3; round++) {
		int n = imu_raw_read(s, 20);

		if (!n) {
			return;
		}
		int at = snprintk(text, sizeof(text), "A %u ", index);

		for (int i = 0; i < n; i++) {
			at += snprintk(text + at, sizeof(text) - at, "%04x%04x%04x", (uint16_t)s[i][0],
				       (uint16_t)s[i][1], (uint16_t)s[i][2]);
		}
		text[at++] = '\n';
		usb_say(text, at);
		index += n;
		if (n < 20) {
			return;
		}
	}
}

static void tap_report(enum tap_event e)
{
	if (e != TAP_NONE) {
		usb_say(e == TAP_MARK ? "SERIES double\n" : "SERIES triple\n", 14);
	}
}

static void show_tap(int64_t at)
{
	char text[48];
	int64_t gap = shown.count ? at - shown.last : -1;

	tap_report(taps_tick(&shown, at));
	gap = shown.count ? gap : -1;
	bool ignored = shown.count && at - shown.last < taps_min_gap;

	(void)taps_tap(&shown, at);
	usb_say(text, snprintk(text, sizeof(text), "TAP gap=%d n=%u ignored=%d\n",
			       (int)gap, shown.count, ignored));
}

static void tune_line(char *line)
{
	static const int32_t low[] = {1, 1, 0, 0, 0, 150, 200, 200, 0};
	static const int32_t high[] = {31, 7, 3, 3, 300, 1500, 8000, 8000, 1};
	int32_t v[9];
	char *at = line + 4;

	if (!strcmp(line, "RAW")) {
		raw_until = k_uptime_get() + 3000;
		return;
	}
	if (strncmp(line, "SET ", 4)) {
		return;
	}
	for (int i = 0; i < 9; i++) {
		char *end;

		v[i] = strtol(at, &end, 10);
		if (end == at || v[i] < low[i] || v[i] > high[i]) {
			return;
		}
		at = end;
	}
	imu_retune((struct imu_tune){.ths = v[0], .axes = v[1], .deaf_ms = MAX(v[4], 40)});
	taps_min_gap = v[4];
	taps_max_gap = v[5];
	taps_confirm = v[6];
	taps_rejected = v[7];
	try_until = v[8] ? k_uptime_get() + 5000 : 0;
}

static void tune_poll(void)
{
	static char line[64];
	static uint8_t n;
	unsigned char c;

	while (!uart_poll_in(cdc, &c)) {
		if (c == '\n') {
			line[n] = 0;
			n = 0;
			tune_line(line);
		} else if (n < sizeof(line) - 1) {
			line[n++] = c;
		}
	}
}

/* Gives mode.h what the sensor saw since the last call, then the present time,
 * and sets the sensor for the resulting state. */
static void mode_run(bool wanted)
{
	static enum imu_rate rate = IMU_OFF;
	static int64_t checked;
	struct imu_events seen;

	k_mutex_lock(&lock, K_FOREVER);
	bool asked = pause_asked;
	uint32_t asked_s = pause_asked_s;

	pause_asked = false;
	k_mutex_unlock(&lock);
	if (asked) {
		mode_pause(&mode, asked_s, k_uptime_get());
		k_mutex_lock(&lock, K_FOREVER);
		events_changed = true; /* also when only the end moves */
		k_mutex_unlock(&lock);
		k_sem_give(&send_work);
	}
	imu_take(&seen);
	if (mode.state == MODE_STILL && seen.motion) {
		feed((struct mode_input){.wanted = wanted, .motion = true}, seen.motion_at);
	}
	for (int i = 0; i < seen.taps; i++) {
		taps_seen += wanted;
		show_tap(seen.tap_at[i]);
		feed((struct mode_input){.wanted = wanted, .motion = true, .tap = !trying()},
		     seen.tap_at[i]);
	}
	tap_report(taps_tick(&shown, k_uptime_get()));
	/* A sensor that cannot be relied on counts as constant motion: never still. */
	feed((struct mode_input){.wanted = wanted, .motion = seen.motion || !imu_usable()},
	     k_uptime_get());

	/* A pause started by taps keeps counting them: 3 taps end it. */
	enum imu_rate needed = mode.state == MODE_LISTEN ||
			       (mode.state == MODE_PAUSE && mode.by_taps) ? IMU_LISTEN :
			       mode.state == MODE_STILL ? IMU_STILL : IMU_OFF;

	if (needed != rate) {
		rate = needed;
		checked = k_uptime_get();
		(void)imu_set(rate); /* a failure shows in imu_usable() */
	} else if (rate == IMU_STILL && k_uptime_get() - checked >= IMU_CHECK_MS) {
		checked = k_uptime_get();
		imu_check();
	}
}

static void usb_say(const char *text, int n)
{
	for (int i = 0; i < n; i++) {
		uart_poll_out(cdc, text[i]);
	}
}

/* Once a second while a computer holds the port open. */
static void usb_report(void)
{
	static const char *const names[] = {"OFF", "LISTEN", "STILL", "PAUSE"};
	static int64_t said;
	uint32_t listening = 0;
	char text[160];

	if (k_uptime_get() - said < 1000 ||
	    uart_line_ctrl_get(cdc, UART_LINE_CTRL_DTR, &listening) || !listening) {
		return;
	}
	said = k_uptime_get();
	usb_say(text, snprintk(text, sizeof(text), "LINK connected=%d interval=%u latency=%u timeout=%u\n",
			       current != NULL, link_interval, link_latency, link_timeout));
	usb_say(text, snprintk(text, sizeof(text),
			       "MODE %s rec=%d mic=%d imu=%d usable=%d irq=%u taps=%u marks=%u waiting=%u frame=%u off=%u\n",
			       names[mode.state], recording, mic_on, imu_answering(), imu_usable(),
			       imu_interrupts(),
			       taps_seen, marks_made, marks.count, frame_index, off_time.total));
	struct imu_tune t = imu_tuning();

	usb_say(text, snprintk(text, sizeof(text), "CFG %u %u 0 0 %d %d %d %d %d\n", t.ths, t.axes,
			       taps_min_gap, taps_max_gap, taps_confirm,
			       taps_rejected, trying()));
	usb_say(text, snprintk(text, sizeof(text), "MIC blocks=%u dc=%d clipped=%u dropped=%u gate=%d level=%d\n",
			       mic_blocks, mic_raw_dc, mic_raw_clipped, dropped, gate_open,
			       sound_gate.level / 100));
}

/* Starts a new session; the lock is held. */
static void start_session(uint32_t id, bool capturing)
{
	session = id;
	frame_index = 0;
	force_end = 0;
	offtime_reset(&off_time);
	offtime_begin(&off_time, now_us()); /* until the first frame */
	recording = true;
	full = false;
	opus_encoder_ctl(encoder, OPUS_RESET_STATE);
	gate_init(&sound_gate);
	preroll_reset(&delay_line);
	gate_open = false;
	if (capturing) {
		ring_buf_reset(&pcm_ring);
	}
	status_changed = true;
	k_sem_give(&send_work);
}

/* Every few seconds on the system workqueue, where Bluetooth work also runs. */
static void pulse(struct k_work *work)
{
	static int beats;

	pulse_at = k_uptime_get();
	/* Advertising is renewed now and then while nobody is connected. */
	if (++beats >= 75) { /* 5 min */
		beats = 0;
		if (!current) {
			k_work_reschedule(&adv_work, K_NO_WAIT);
		}
	}
	k_work_reschedule(k_work_delayable_from_work(work), K_SECONDS(4));
}
static K_WORK_DELAYABLE_DEFINE(pulse_work, pulse);

static void watchdog_start(void)
{
	struct wdt_timeout_cfg timeout = {.window.max = 16000, .flags = WDT_FLAG_RESET_SOC};

	pulse_at = k_uptime_get();
	k_work_reschedule(&pulse_work, K_SECONDS(4));
	if (device_is_ready(wdt)) {
		wdt_channel = wdt_install_timeout(wdt, &timeout);
		if (wdt_channel >= 0 && wdt_setup(wdt, WDT_OPT_PAUSE_HALTED_BY_DBG)) {
			wdt_channel = -1;
		}
	}
}

/* Fed by the main loop only while every part still moves: otherwise the board restarts. */
static void watchdog_feed(void)
{
	int64_t now = k_uptime_get();

	if (wdt_channel >= 0 && !stalled(sender_busy, now) && !stalled(spiller_busy, now) &&
	    !stalled(pulse_at, now)) {
		(void)wdt_feed(wdt, wdt_channel);
	}
}

#ifdef SIMPLE
/* One blink, then dark: the LED is on a few milliseconds every 10 s at most. */
static const struct gpio_dt_spec lamps[] = {
	[LAMP_LISTENING] = GPIO_DT_SPEC_GET(DT_ALIAS(led1), gpios), /* green */
	[LAMP_LOW] = GPIO_DT_SPEC_GET(DT_ALIAS(led0), gpios),       /* red */
	[LAMP_PAIRING] = GPIO_DT_SPEC_GET(DT_ALIAS(led2), gpios),   /* blue */
};

static void blink(struct k_work *work)
{
	static struct lamp now;
	static bool lit;
	struct k_work_delayable *self = k_work_delayable_from_work(work);

	if (lit) {
		lit = false;
		gpio_pin_set_dt(&lamps[now.color], 0);
		k_work_reschedule(self, K_MSEC(now.every_ms - now.on_ms));
		return;
	}
	now = lamp_show(bonds() > 0, mic_on, battery_level, charging);
	if (now.color == LAMP_DARK) {
		k_work_reschedule(self, K_MSEC(now.every_ms));
		return;
	}
	lit = true;
	gpio_pin_set_dt(&lamps[now.color], 1);
	k_work_reschedule(self, K_MSEC(now.on_ms));
}
static K_WORK_DELAYABLE_DEFINE(blink_work, blink);
#endif

int main(void)
{
	bool capturing = false;

	gpio_pin_configure_dt(&led, GPIO_OUTPUT_INACTIVE);
	mic_init();
	store_init(&flash_io);
	nrf_gpio_pin_clear(NRF_GPIO_PIN_MAP(0, 14));
	nrf_gpio_cfg_output(NRF_GPIO_PIN_MAP(0, 14));
	if (usb_enable(usb_status)) {
		return -1;
	}
	/* Each start-up step has a number, printed on USB if it fails. */
	int step = 1, err = opus_encoder_get_size(1) <= sizeof(encoder_mem) ? 0 : -ENOMEM;

	if (!err) { step = 2; err = opus_encoder_init(encoder, 16000, 1, OPUS_APPLICATION_VOIP); }
	if (!err) { step = 3; err = bt_conn_auth_cb_register(&auth_cb); }
	if (!err) { step = 4; err = bt_enable(NULL); }
	if (!err) { step = 5; err = settings_load(); }
	if (!err) {
		markers_init(&marks, sys_rand32_get()); /* an old confirmation must not match */
		step = 6;
		adv_fast_until = k_uptime_get() + ADV_FAST_MS;
		err = advertise(true);
	}
	if (!err) {
		k_work_reschedule(&adv_work, K_MSEC(ADV_FAST_MS));
	}
	while (err) { /* stay reachable over USB for reflashing */
		char text[40];

		if (!usb_host && k_uptime_get() > 60000) {
			sys_reboot(SYS_REBOOT_COLD); /* without a computer: try again */
		}

		usb_say(text, snprintk(text, sizeof(text), "BOOT step %d err %d\n", step, err));
		for (int i = 0; i < 10; i++) {
			check_usb_command();
			k_msleep(100);
		}
	}
	opus_encoder_ctl(encoder, OPUS_SET_BITRATE(16000));
	opus_encoder_ctl(encoder, OPUS_SET_VBR(1));
	opus_encoder_ctl(encoder, OPUS_SET_COMPLEXITY(1));
	opus_encoder_ctl(encoder, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));
	opus_encoder_ctl(encoder, OPUS_SET_LSB_DEPTH(16));
	opus_encoder_ctl(encoder, OPUS_SET_DTX(0));
	CoreDebug->DEMCR |= CoreDebug_DEMCR_TRCENA_Msk;
	DWT->CTRL |= DWT_CTRL_CYCCNTENA_Msk;
	imu_init(&pcm_ready);
	watchdog_start();
#ifdef SIMPLE
	for (int i = LAMP_LISTENING; i <= LAMP_PAIRING; i++) {
		gpio_pin_configure_dt(&lamps[i], GPIO_OUTPUT_INACTIVE);
	}
	k_work_reschedule(&blink_work, K_SECONDS(2));
#endif

	int64_t usb_check = 0;
	bool wanted = false;

	while (1) {
		/* With the microphone off, the delay line is emptied of what it owes. */
		bool backlog_to_encode = delay_line.count &&
					 (!capturing || !gating || preroll_owes(&delay_line));

		/*
		 * Capturing: woken by the audio interrupt. Otherwise: woken by a command,
		 * the motion sensor or the USB cable (usb_status), by the end of a pause
		 * or of a tap series, else every 5 min for the battery. With a cable:
		 * 100 ms, for the USB commands and the charger.
		 */
		int64_t idle_ms = capturing ? 50 : usb_powered ? 100 : BATTERY_MS;

		if (mode.taps.count || (mode.state == MODE_STILL && !imu_usable())) {
			idle_ms = MIN(idle_ms, 50);
		}
		if (mode.pause_end) {
			idle_ms = CLAMP(mode.pause_end - k_uptime_get(), 1, idle_ms);
		}
		if (ring_buf_size_get(&pcm_ring) < FRAME * 2 && !backlog_to_encode &&
		    wanted == rec_wanted(recording, charging)) {
			k_sem_take(&pcm_ready, K_MSEC(MIN(idle_ms, 4000))); /* the watchdog */
		}
		/* A new session: what the old one still owes is encoded under its name. */
		if (request == 1 && !capturing) {
			while (drain_one()) {
			}
		}
		/* A charge ends the session once the time is known: sessions stay short. */
		static bool was_charging;
		bool unplugged = was_charging && !charging;

		was_charging = charging;
		if (unplugged && !capturing) {
			while (drain_one()) {
			}
		}
		bool paired = recording || stopped || bonds() > 0;

		k_mutex_lock(&lock, K_FOREVER);
		if (full && store_blocks_used() < STORE_BLOCKS - 8) {
			full = false;
		}
		if (request == 1) {
			stopped = false;
			if (!(recording && session == request_session)) {
				start_session(request_session, capturing);
			}
		} else if (request == 2) {
			stopped = true;
			recording = false;
		}
		if (request) {
			status_changed = true; /* answered even if nothing changes */
			k_sem_give(&send_work);
		}
		request = 0;
		if (!recording && !stopped && paired) {
			/* By default the band records: no phone and no button needed. */
			if (clock_us) {
				start_session(clock_at(clock_us, now_us()), capturing);
			} else {
				started_us = now_us();
				start_session(SESSION_PROVISIONAL | sys_rand32_get(), capturing);
			}
		} else if (unplugged && recording && clock_us) {
			start_session(clock_at(clock_us, now_us()), capturing);
		}
		wanted = rec_wanted(recording, charging);
		k_mutex_unlock(&lock);
		mode_run(wanted);
		/* Published at once: a read of EVENTS must give the present state. */
		k_mutex_lock(&lock, K_FOREVER);
		shown_state = mode.state;
		shown_pause_end = mode.pause_end;
		k_mutex_unlock(&lock);
		bool listen = rec_wanted(recording, charging) && mode.state == MODE_LISTEN;

		if (listen && !capturing) {
			/* The delay line is kept: it may still owe audio from before a stop. */
			gate_init(&sound_gate);
			opus_encoder_ctl(encoder, OPUS_RESET_STATE);
			gate_open = false;
			level_peak = -12000;
			capture_start();
			capturing = true;
			mic_on = true;
		} else if (!listen && capturing) {
			capture_stop();
			capturing = false;
			mic_on = false;
			/* Time of the last whole frame: what follows counts as off. */
			int64_t heard_until = delivered_us - (int64_t)(ring_buf_size_get(&pcm_ring) %
							 (FRAME * 2) / 2) * SAMPLE_US;

			/* Audio captured before the microphone went off is kept. */
			while (ring_buf_size_get(&pcm_ring) >= FRAME * 2) {
				take_frame();
			}
			if (recording) { /* still, pause or charge */
				if (gating) {
					preroll_drop_rest(&delay_line);
				}
				k_mutex_lock(&lock, K_FOREVER);
				offtime_begin(&off_time, heard_until);
				k_mutex_unlock(&lock);
			} else {
				while (drain_one()) {
				}
				preroll_reset(&delay_line); /* silence left in the pre-roll is discarded */
			}
			gate_open = false;
			ring_buf_reset(&pcm_ring);
			k_sem_give(&send_work);
		}
		if (!recording && off_time.off) { /* the session ends with the microphone off */
			k_mutex_lock(&lock, K_FOREVER);
			frame_index += offtime_end(&off_time, now_us());
			k_mutex_unlock(&lock);
		}
		static struct micwatch microphone;

		switch (micwatch_step(&microphone, capturing, mic_blocks, k_uptime_get())) {
		case MIC_RESTART:
			capture_stop();
			capture_start();
			break;
		case MIC_REBOOT:
			sys_reboot(SYS_REBOOT_COLD);
			break;
		default:
			break;
		}
		watchdog_feed();
		/* One frame per pass: commands and the sensor are served even if overloaded. */
		if (capturing && ring_buf_size_get(&pcm_ring) >= FRAME * 2) {
			take_frame();
		}
		if (drain_one()) {
			if (!capturing || delay_line.count > 8) {
				/* Catching up: let the radio and flash threads (lower priority) run. */
				k_msleep(1);
			}
		} else if (!capturing && delay_line.count) {
			preroll_reset(&delay_line);
		}
		if (cable_changed || k_uptime_get() - usb_check >= 50) {
			cable_changed = false;
			usb_check = k_uptime_get();
			check_usb_command();
			power_poll();
			static struct gesture cable;

			if (gesture_feed(&cable, usb_powered, k_uptime_get())) {
				forget_device();
			}
			battery_poll();
			tune_poll();
			raw_poll();
			usb_report();
		}
		/* A change of state is reported at once instead of at the next heartbeat. */
		static uint32_t reported, reported_mode;
		uint32_t state = (session << 6) | (mic_on << 5) | (recording << 4) | (full << 3) |
				 (gate_open << 2) | (usb_powered << 1) | charging;
		uint32_t gestures = (session << 3) | (mode.state << 1) | (mode.pause_end != 0);

		if (state != reported || gestures != reported_mode) {
			k_mutex_lock(&lock, K_FOREVER);
			status_changed = true;
			events_changed |= gestures != reported_mode;
			k_mutex_unlock(&lock);
			reported = state;
			reported_mode = gestures;
			k_sem_give(&send_work);
		}
	}
	return 0;
}
