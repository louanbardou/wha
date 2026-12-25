/*
 * Microphone, chosen at build time: the on-board PDM one (mic_pdm.c, default) or
 * the external ICS-43434 on I2S (mic_i2s.c, cmake -DMIC=i2s). Both deliver 16 bit
 * mono at 32e6 / 31 / 64 = 16129.03 Hz (offtime.h). The caller keeps the 32 MHz
 * crystal running while capturing.
 */
#ifndef MIC_H
#define MIC_H
#include <stdint.h>

void mic_init(void); /* microphone unpowered, pins quiet */
void mic_start(void);
void mic_stop(void); /* and power off */
/* Provided by the application, called from the microphone interrupt. */
void mic_deliver(const int16_t *pcm, unsigned samples);
extern volatile uint32_t mic_misaligned;  /* I2S: samples with bits out of place */
extern volatile uint32_t mic_raw_clipped; /* PDM: samples at full scale before filtering */
extern volatile int16_t mic_raw_dc;       /* PDM: mean of the last block before filtering */
#endif
