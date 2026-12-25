/*
 * External ICS-43434: DOUT=D4, BCLK=D1, WS=D2 (see mic_test for the I2S + timer
 * trick). Fallback build: cmake -DMIC=i2s. The microphone is not switched off
 * electrically: without a clock it sleeps.
 */
#include <zephyr/kernel.h>
#include <hal/nrf_gpio.h>
#include <soc.h>
#include "mic.h"

#define PIN_SCK NRF_GPIO_PIN_MAP(0, 3)
#define PIN_WS NRF_GPIO_PIN_MAP(0, 28)
#define PIN_SD NRF_GPIO_PIN_MAP(0, 4)
#define PIN_LRCK_UNUSED NRF_GPIO_PIN_MAP(1, 15)
#define BLOCK_WORDS 512
#define GPIOTE_SCK 6
#define GPIOTE_WS 7
#define PPI_CH_COUNT 14
#define PPI_CH_TOGGLE 15

static uint32_t rx[2][BLOCK_WORDS];
static volatile uint8_t next_buf;
static volatile uint32_t irq_count;
volatile uint32_t mic_misaligned, mic_raw_clipped;
volatile int16_t mic_raw_dc;

static void i2s_isr(const void *arg)
{
	ARG_UNUSED(arg);
	if (!NRF_I2S->EVENTS_RXPTRUPD) {
		return;
	}
	NRF_I2S->EVENTS_RXPTRUPD = 0;
	(void)NRF_I2S->EVENTS_RXPTRUPD;
	uint8_t idx = next_buf;

	if (++irq_count > 2) {
		const uint16_t *w = (const uint16_t *)rx[idx];
		int16_t out[BLOCK_WORDS / 2];

		for (int i = 0; i < BLOCK_WORDS / 2; i++, w += 4) {
			int32_t v = (int32_t)(((uint32_t)w[0] << 16) | (w[1] & 0xFF00)) >> 8;

			if ((w[1] & 0x00FF) || w[2] || w[3]) {
				mic_misaligned++;
			}
			out[i] = CLAMP(v >> 5, INT16_MIN, INT16_MAX); /* +18 dB */
		}
		mic_deliver(out, BLOCK_WORDS / 2);
	}
	NRF_I2S->RXD.PTR = (uint32_t)rx[idx];
	next_buf = idx ^ 1;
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

void mic_start(void)
{
	irq_count = 0;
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

void mic_init(void)
{
	nrf_gpio_cfg_output(PIN_SCK);
	nrf_gpio_pin_clear(PIN_SCK);
	nrf_gpio_cfg_output(PIN_WS);
	nrf_gpio_pin_clear(PIN_WS);
}

void mic_stop(void)
{
	irq_disable(I2S_IRQn);
	NRF_I2S->INTENCLR = I2S_INTENSET_RXPTRUPD_Msk;
	NRF_I2S->EVENTS_STOPPED = 0;
	NRF_I2S->TASKS_STOP = 1;
	for (int i = 0; i < 100 && !NRF_I2S->EVENTS_STOPPED; i++) {
		k_busy_wait(100);
	}
	NRF_PPI->CHENCLR = BIT(PPI_CH_COUNT) | BIT(PPI_CH_TOGGLE);
	NRF_TIMER2->TASKS_STOP = 1;
	NRF_GPIOTE->CONFIG[GPIOTE_SCK] = 0;
	NRF_GPIOTE->CONFIG[GPIOTE_WS] = 0;
	NRF_I2S->ENABLE = 0;
	NRF_I2S->EVENTS_RXPTRUPD = 0;
	NVIC_ClearPendingIRQ(I2S_IRQn);
	nrf_gpio_pin_clear(PIN_SCK);
	nrf_gpio_cfg_output(PIN_WS);
	nrf_gpio_pin_clear(PIN_WS);
}
