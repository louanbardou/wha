/*
 * ICS-43434 bring-up on XIAO nRF52840 Sense. Wiring: BCLK=D1 (P0.03),
 * WS=D2 (P0.28), DOUT=D4 (P0.04), SEL=GND (left).
 *
 * The microphone needs 64 SCK per WS period. The nRF52840 I2S master offers
 * 8/16/24-bit words only, so it runs 16-bit stereo (32 SCK per internal frame)
 * and WS is generated separately: TIMER2 counts SCK falling edges and toggles
 * WS every 32 edges through PPI. The internal LRCK goes to D10, not connected.
 * SCK = 32 MHz / 31, so the sample rate is 32e6 / 31 / 64 = 16129 Hz.
 *
 * Raw words are sent to the host, which determines the bit alignment.
 * P0.13 / P0.14 are never touched (P0.13 stays high impedance: 50 mA charge).
 */
#include <string.h>
#include <zephyr/kernel.h>
#include <zephyr/device.h>
#include <zephyr/drivers/gpio.h>
#include <zephyr/drivers/uart.h>
#include <zephyr/drivers/clock_control.h>
#include <zephyr/drivers/clock_control/nrf_clock_control.h>
#include <zephyr/sys/ring_buffer.h>
#include <zephyr/usb/usb_device.h>
#include <hal/nrf_gpio.h>
#include <soc.h>

#define PIN_SCK NRF_GPIO_PIN_MAP(0, 3)
#define PIN_WS NRF_GPIO_PIN_MAP(0, 28)
#define PIN_SD NRF_GPIO_PIN_MAP(0, 4)
#define PIN_LRCK_UNUSED NRF_GPIO_PIN_MAP(1, 15)

#define BLOCK_WORDS 512 /* 32-bit words: 4 int16 per microphone sample */
#define GPIOTE_SCK 6
#define GPIOTE_WS 7
#define PPI_CH_COUNT 14
#define PPI_CH_TOGGLE 15

struct header {
	char magic[4];
	uint32_t seq;
	uint32_t dropped;
};

static uint32_t rx[2][BLOCK_WORDS];
static volatile uint8_t next_buf;
static volatile uint32_t seq, dropped, irq_count;
RING_BUF_DECLARE(tx_ring, 8 * (BLOCK_WORDS * 4 + sizeof(struct header)));
static const struct device *const cdc = DEVICE_DT_GET(DT_NODELABEL(cdc_test));

static void i2s_isr(const void *arg)
{
	ARG_UNUSED(arg);
	if (!NRF_I2S->EVENTS_RXPTRUPD) {
		return;
	}
	NRF_I2S->EVENTS_RXPTRUPD = 0;
	(void)NRF_I2S->EVENTS_RXPTRUPD;

	/*
	 * RXPTRUPD: the pointer written last time is now in use. The buffer
	 * queued next is therefore the one filled two events ago.
	 */
	uint8_t idx = next_buf;

	if (++irq_count > 2) {
		struct header h = {{'M', 'I', 'C', '1'}, seq++, dropped};

		if (ring_buf_space_get(&tx_ring) >= sizeof(h) + sizeof(rx[0])) {
			ring_buf_put(&tx_ring, (uint8_t *)&h, sizeof(h));
			ring_buf_put(&tx_ring, (uint8_t *)rx[idx], sizeof(rx[0]));
			uart_irq_tx_enable(cdc);
		} else {
			dropped++;
		}
	}
	NRF_I2S->RXD.PTR = (uint32_t)rx[idx];
	next_buf = idx ^ 1;
}

static void uart_cb(const struct device *dev, void *user)
{
	ARG_UNUSED(user);
	while (uart_irq_update(dev) && uart_irq_tx_ready(dev)) {
		uint8_t *data;
		uint32_t len = ring_buf_get_claim(&tx_ring, &data, 64);

		if (len == 0) {
			ring_buf_get_finish(&tx_ring, 0);
			uart_irq_tx_disable(dev);
			break;
		}
		int sent = uart_fifo_fill(dev, data, len);

		ring_buf_get_finish(&tx_ring, MAX(sent, 0));
		if (sent <= 0) {
			break;
		}
	}
}

static void ws_generator_start(void)
{
	/* WS starts low (left channel). */
	NRF_GPIOTE->CONFIG[GPIOTE_WS] =
		(GPIOTE_CONFIG_MODE_Task << GPIOTE_CONFIG_MODE_Pos) |
		(PIN_WS << GPIOTE_CONFIG_PSEL_Pos) |
		(GPIOTE_CONFIG_POLARITY_Toggle << GPIOTE_CONFIG_POLARITY_Pos) |
		(GPIOTE_CONFIG_OUTINIT_Low << GPIOTE_CONFIG_OUTINIT_Pos);

	/*
	 * Observe SCK. The I2S peripheral keeps driving the pin; its input
	 * buffer must be connected.
	 */
	NRF_GPIOTE->CONFIG[GPIOTE_SCK] =
		(GPIOTE_CONFIG_MODE_Event << GPIOTE_CONFIG_MODE_Pos) |
		(PIN_SCK << GPIOTE_CONFIG_PSEL_Pos) |
		(GPIOTE_CONFIG_POLARITY_HiToLo << GPIOTE_CONFIG_POLARITY_Pos);

	NRF_TIMER2->TASKS_STOP = 1;
	NRF_TIMER2->MODE = TIMER_MODE_MODE_Counter;
	NRF_TIMER2->BITMODE = TIMER_BITMODE_BITMODE_16Bit;
	NRF_TIMER2->CC[0] = 32;
	NRF_TIMER2->SHORTS = TIMER_SHORTS_COMPARE0_CLEAR_Msk;
	NRF_TIMER2->TASKS_CLEAR = 1;
	NRF_TIMER2->TASKS_START = 1;

	NRF_PPI->CH[PPI_CH_COUNT].EEP = (uint32_t)&NRF_GPIOTE->EVENTS_IN[GPIOTE_SCK];
	NRF_PPI->CH[PPI_CH_COUNT].TEP = (uint32_t)&NRF_TIMER2->TASKS_COUNT;
	NRF_PPI->CH[PPI_CH_TOGGLE].EEP = (uint32_t)&NRF_TIMER2->EVENTS_COMPARE[0];
	NRF_PPI->CH[PPI_CH_TOGGLE].TEP = (uint32_t)&NRF_GPIOTE->TASKS_OUT[GPIOTE_WS];
	NRF_PPI->CHENSET = BIT(PPI_CH_COUNT) | BIT(PPI_CH_TOGGLE);
}

static void i2s_start(void)
{
	nrf_gpio_cfg(PIN_SCK, NRF_GPIO_PIN_DIR_OUTPUT, NRF_GPIO_PIN_INPUT_CONNECT,
		     NRF_GPIO_PIN_NOPULL, NRF_GPIO_PIN_S0S1, NRF_GPIO_PIN_NOSENSE);
	nrf_gpio_pin_clear(PIN_SCK);
	nrf_gpio_cfg_output(PIN_LRCK_UNUSED);
	/* SD is tri-stated half the time: pull down so unused bits read 0. */
	nrf_gpio_cfg_input(PIN_SD, NRF_GPIO_PIN_PULLDOWN);

	NRF_I2S->PSEL.MCK = 0xFFFFFFFF;
	NRF_I2S->PSEL.SCK = PIN_SCK;
	NRF_I2S->PSEL.LRCK = PIN_LRCK_UNUSED;
	NRF_I2S->PSEL.SDIN = PIN_SD;
	NRF_I2S->PSEL.SDOUT = 0xFFFFFFFF;

	NRF_I2S->CONFIG.MODE = I2S_CONFIG_MODE_MODE_Master;
	NRF_I2S->CONFIG.RXEN = 1;
	NRF_I2S->CONFIG.TXEN = 0;
	NRF_I2S->CONFIG.MCKEN = 1;
	NRF_I2S->CONFIG.MCKFREQ = I2S_CONFIG_MCKFREQ_MCKFREQ_32MDIV31;
	NRF_I2S->CONFIG.RATIO = I2S_CONFIG_RATIO_RATIO_32X;
	NRF_I2S->CONFIG.SWIDTH = I2S_CONFIG_SWIDTH_SWIDTH_16Bit;
	NRF_I2S->CONFIG.ALIGN = I2S_CONFIG_ALIGN_ALIGN_Left;
	NRF_I2S->CONFIG.FORMAT = I2S_CONFIG_FORMAT_FORMAT_I2S;
	NRF_I2S->CONFIG.CHANNELS = I2S_CONFIG_CHANNELS_CHANNELS_Stereo;

	NRF_I2S->RXD.PTR = (uint32_t)rx[0];
	NRF_I2S->RXTXD.MAXCNT = BLOCK_WORDS;
	next_buf = 1;

	IRQ_CONNECT(I2S_IRQn, 2, i2s_isr, NULL, 0);
	NRF_I2S->EVENTS_RXPTRUPD = 0;
	NRF_I2S->INTENSET = I2S_INTENSET_RXPTRUPD_Msk;
	irq_enable(I2S_IRQn);

	NRF_I2S->ENABLE = 1;
	ws_generator_start();
	NRF_I2S->TASKS_START = 1;
}

/* Opening the port at 1200 baud reboots into the UF2 disk (0x57: bootloader magic). */
static void check_bootloader_request(void)
{
	uint32_t baud = 0;

	if (!uart_line_ctrl_get(cdc, UART_LINE_CTRL_BAUD_RATE, &baud) && baud == 1200) {
		NRF_POWER->GPREGRET = 0x57;
		NVIC_SystemReset();
	}
}

int main(void)
{
	static const struct gpio_dt_spec led = GPIO_DT_SPEC_GET(DT_ALIAS(led1), gpios);
	struct onoff_client cli;
	struct onoff_manager *mgr = z_nrf_clock_control_get_onoff(CLOCK_CONTROL_NRF_SUBSYS_HF);
	uint32_t dtr = 0;

	sys_notify_init_spinwait(&cli.notify);
	onoff_request(mgr, &cli); /* crystal clock for an accurate sample rate */

	gpio_pin_configure_dt(&led, GPIO_OUTPUT_INACTIVE);
	if (usb_enable(NULL)) {
		return -1;
	}
	uart_irq_callback_set(cdc, uart_cb);

	/* Capture only once the host opens the port. LED lit = capturing. */
	while (!dtr) {
		check_bootloader_request();
		uart_line_ctrl_get(cdc, UART_LINE_CTRL_DTR, &dtr);
		k_msleep(100);
	}
	gpio_pin_set_dt(&led, 1);
	i2s_start();

	while (dtr) {
		k_msleep(200);
		check_bootloader_request();
		uart_line_ctrl_get(cdc, UART_LINE_CTRL_DTR, &dtr);
	}
	/* Port closed: stop capture, then reboot to wait for the next session. */
	NRF_I2S->TASKS_STOP = 1;
	gpio_pin_set_dt(&led, 0);
	k_msleep(100);
	NVIC_SystemReset();
	return 0;
}
