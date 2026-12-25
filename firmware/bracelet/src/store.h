/*
 * Backlog of Opus frames: a FIFO of 4 KB blocks, kept in RAM and spilled to
 * flash when unacknowledged audio piles up. Freed only on acknowledgement.
 * When every block is in use, the oldest one is overwritten: capture never stops.
 * Not thread safe: the caller holds a lock (spill I/O is split so it can be
 * done without the lock). Portable, tested on the host (test/test_store.c).
 */
#ifndef STORE_H
#define STORE_H
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

#define STORE_BLOCK 4096
#ifndef STORE_BLOCKS
#define STORE_BLOCKS 512 /* 2 MB external flash */
#endif
#define STORE_RAM_BUFS 7
#define STORE_RAM_KEEP 4 /* spill beyond this many buffers in use */
#define STORE_MAX_FRAME 150

enum store_push { STORE_OK, STORE_BUSY };

struct store_flash {
	int (*read)(uint32_t block, void *dst);        /* whole block */
	int (*write)(uint32_t block, const void *src); /* erase + program */
};

void store_init(const struct store_flash *flash);
/* index: frame number inside the session. STORE_BUSY: no RAM buffer (flash too slow). */
enum store_push store_push(uint32_t session, uint32_t seq, uint32_t index,
			   const uint8_t *data, uint8_t len);
/* The receiver has durably saved everything up to seq (of that session). */
bool store_ack(uint32_t session, uint32_t seq); /* false: unknown or stale */
/* Gives every stored frame of session from the id to. */
void store_rename(uint32_t from, uint32_t to);
/*
 * Copy consecutive frames starting at the first stored seq >= *seq into out as
 * [len][bytes]...; sets *seq to the first one. Returns the frame count (0 if
 * nothing, <0 on flash/CRC error).
 */
int store_read(uint32_t *seq, uint32_t *session, uint32_t *index,
	       uint8_t *out, size_t cap, size_t *out_len);
/* Spill, in two halves: pick (locked) -> flash write (unlocked) -> done (locked). */
bool store_spill_begin(uint32_t *block, const void **data);
void store_spill_end(int error);
unsigned store_blocks_used(void);
unsigned store_overwritten(void); /* frames lost before any acknowledgement */
unsigned store_flash_errors(void);
#endif
