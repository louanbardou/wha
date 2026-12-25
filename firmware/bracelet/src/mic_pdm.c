/*
 * On-board PDM microphone MSM261D3526H1CPM (CLK=P1.00, DIN=P0.16, power=P1.10).
 * Clock 32 MHz / 25 = 1.280 MHz, ratio 80: inside the
 * microphone's standard performance range (1.1 to 4 MHz). The 1.032 MHz / 64
 * setting would give the protocol's rate directly but falls between its ranges
 * (low power ends at 900 kHz), so the 16000 Hz output is resampled (pdm_chain).
 *
 * Gain, from data sheets, never measured acoustically: microphone -26 dBFS at
 * 94 dB SPL, nRF52840 PDM 3.2 dB at its default setting, plus 15 dB here =
 * -7.8 dBFS at 94 dB SPL (the ICS-43434 build: -8), so the app's "dB" scale
 * (dBFS + 102) and the gate levels keep their meaning.
 */
#include <zephyr/kernel.h>
#include <hal/nrf_gpio.h>
#include <soc.h>
#include "mic.h"
#include "pdm_chain.h"

#define PIN_CLK NRF_GPIO_PIN_MAP(1, 0)
#define PIN_DIN NRF_GPIO_PIN_MAP(0, 16)
#define PIN_POWER NRF_GPIO_PIN_MAP(1, 10)
#define SAMPLES 256             /* 16 ms */
#define GAIN 0x46               /* +15 dB (0x28 = 0 dB, 0.5 dB steps) */
#define CLOCK_1280K 0x0A000000
#define POWER_UP_MS 20          /* data sheet maximum */
#define SETTLE_BLOCKS 6         /* about 100 ms thrown away: microphone and filters */

static int16_t raw[2][SAMPLES];
static struct pdm_chain chain;
static volatile uint8_t next_buf;
static volatile uint32_t started;
volatile uint32_t mic_misaligned, mic_raw_clipped;
volatile int16_t mic_raw_dc;

static void pdm_isr(const void *arg)
{
	ARG_UNUSED(arg);
	if (!NRF_PDM->EVENTS_STARTED) {
		return;
	}
	NRF_PDM->EVENTS_STARTED = 0;
	(void)NRF_PDM->EVENTS_STARTED;

	/* From the second event on, raw[idx] has just been filled. */
	uint8_t idx = next_buf;

	if (++started > 1) {
		static int16_t out[PDM_CHAIN_OUT(SAMPLES)];
		int32_t sum = 0;

		for (int i = 0; i < SAMPLES; i++) {
			sum += raw[idx][i];
			mic_raw_clipped += started > 1 + SETTLE_BLOCKS &&
					   (raw[idx][i] >= INT16_MAX || raw[idx][i] <= INT16_MIN);
		}
		mic_raw_dc = sum / SAMPLES;
		unsigned n = pdm_chain_run(&chain, raw[idx], SAMPLES, out);

		if (started > 1 + SETTLE_BLOCKS) {
			mic_deliver(out, n);
		}
	}
	NRF_PDM->SAMPLE.PTR = (uint32_t)raw[idx];
	next_buf = idx ^ 1;
}

void mic_init(void)
{
	nrf_gpio_pin_clear(PIN_CLK); /* never feed an unpowered microphone */
	nrf_gpio_cfg_output(PIN_CLK);
	nrf_gpio_cfg_default(PIN_DIN);
	nrf_gpio_pin_clear(PIN_POWER);
	nrf_gpio_cfg_output(PIN_POWER);
}

void mic_start(void)
{
	/* The microphone supply pin needs high drive. */
	nrf_gpio_cfg(PIN_POWER, NRF_GPIO_PIN_DIR_OUTPUT, NRF_GPIO_PIN_INPUT_DISCONNECT,
		     NRF_GPIO_PIN_NOPULL, NRF_GPIO_PIN_H0H1, NRF_GPIO_PIN_NOSENSE);
	nrf_gpio_pin_set(PIN_POWER);
	nrf_gpio_cfg_input(PIN_DIN, NRF_GPIO_PIN_NOPULL);
	k_msleep(POWER_UP_MS);

	pdm_chain_reset(&chain);
	started = 0;
	NRF_PDM->PSEL.CLK = PIN_CLK;
	NRF_PDM->PSEL.DIN = PIN_DIN;
	NRF_PDM->PDMCLKCTRL = CLOCK_1280K;
	NRF_PDM->RATIO = PDM_RATIO_RATIO_Ratio80;
	NRF_PDM->MODE = (PDM_MODE_OPERATION_Mono << PDM_MODE_OPERATION_Pos) |
			(PDM_MODE_EDGE_LeftFalling << PDM_MODE_EDGE_Pos);
	NRF_PDM->GAINL = GAIN;
	NRF_PDM->GAINR = GAIN;
	NRF_PDM->SAMPLE.PTR = (uint32_t)raw[0];
	NRF_PDM->SAMPLE.MAXCNT = SAMPLES;
	next_buf = 1;

	IRQ_CONNECT(PDM_IRQn, 2, pdm_isr, NULL, 0);
	NRF_PDM->EVENTS_STARTED = 0;
	NRF_PDM->INTENSET = PDM_INTENSET_STARTED_Msk;
	NVIC_ClearPendingIRQ(PDM_IRQn);
	irq_enable(PDM_IRQn);
	NRF_PDM->ENABLE = 1;
	NRF_PDM->TASKS_START = 1;
}

void mic_stop(void)
{
	irq_disable(PDM_IRQn);
	NRF_PDM->INTENCLR = PDM_INTENCLR_STARTED_Msk;
	NRF_PDM->EVENTS_STOPPED = 0;
	NRF_PDM->TASKS_STOP = 1;
	for (int i = 0; i < 100 && !NRF_PDM->EVENTS_STOPPED; i++) {
		k_busy_wait(100);
	}
	NRF_PDM->ENABLE = 0;
	NRF_PDM->PSEL.CLK = 0xFFFFFFFF;
	NRF_PDM->PSEL.DIN = 0xFFFFFFFF;
	NRF_PDM->EVENTS_STARTED = 0;
	NVIC_ClearPendingIRQ(PDM_IRQn);
	mic_init();
}
