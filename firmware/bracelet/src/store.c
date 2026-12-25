#include <string.h>
#include "store.h"

struct meta {
	uint32_t session, first_seq, first_index, crc;
	uint16_t count, used;
	int8_t ram; /* RAM buffer or -1 */
	bool in_flash;
};

static const struct store_flash *io;
static struct meta m[STORE_BLOCKS];
static uint8_t ram[STORE_RAM_BUFS][STORE_BLOCK] __attribute__((aligned(4)));
static bool ram_busy[STORE_RAM_BUFS];
static uint8_t cache[STORE_BLOCK] __attribute__((aligned(4)));
static uint32_t cache_id;
static bool cache_valid;
static uint32_t head, tail; /* live block ids are [head, tail); tail-1 is open */
static int spilling_buf = -1;
static uint32_t spilling_id;
static bool spilling_freed;
static uint32_t acked_seq;
static bool has_ack;
static unsigned errors, overwritten;

#define M(id) m[(id) % STORE_BLOCKS]

static uint32_t crc32(const uint8_t *p, size_t n)
{
	uint32_t c = 0xFFFFFFFF;

	while (n--) {
		c ^= *p++;
		for (int i = 0; i < 8; i++) {
			c = (c >> 1) ^ (0xEDB88320 & -(c & 1));
		}
	}
	return ~c;
}

void store_init(const struct store_flash *flash)
{
	io = flash;
	head = tail = 0;
	memset(ram_busy, 0, sizeof(ram_busy));
	spilling_buf = -1;
	cache_valid = has_ack = false;
	errors = overwritten = 0;
}

static int ram_alloc(void)
{
	for (int i = 0; i < STORE_RAM_BUFS; i++) {
		if (!ram_busy[i]) {
			ram_busy[i] = true;
			return i;
		}
	}
	return -1;
}

static void free_head(void)
{
	struct meta *b = &M(head);

	if (b->ram >= 0) {
		if (b->ram == spilling_buf && head == spilling_id) {
			spilling_freed = true; /* released by spill_end */
		} else {
			ram_busy[b->ram] = false;
		}
	}
	head++;
}

enum store_push store_push(uint32_t session, uint32_t seq, uint32_t index,
			   const uint8_t *data, uint8_t len)
{
	struct meta *b = tail != head ? &M(tail - 1) : NULL;

	/* A block holds one session and consecutive frames. */
	if (!b || b->ram < 0 || b->in_flash || (b->ram == spilling_buf && tail - 1 == spilling_id) ||
	    b->session != session || b->first_seq + b->count != seq ||
	    b->first_index + b->count != index || b->used + 1 + len > STORE_BLOCK) {
		/* Reclaim blocks that are already fully acknowledged, open one included. */
		while (head != tail && has_ack && M(head).first_seq + M(head).count - 1 <= acked_seq) {
			free_head();
		}
		if (tail - head >= STORE_BLOCKS) { /* full: the oldest audio gives way */
			struct meta *old = &M(head);
			uint32_t end = old->first_seq + old->count;
			uint32_t kept = has_ack && acked_seq >= old->first_seq ? acked_seq + 1 : old->first_seq;

			overwritten += end > kept ? end - kept : 0;
			free_head();
		}
		int buf = ram_alloc();

		if (buf < 0) {
			return STORE_BUSY;
		}
		b = &M(tail++);
		*b = (struct meta){.session = session, .first_seq = seq, .first_index = index, .ram = buf};
	}
	ram[b->ram][b->used] = len;
	memcpy(&ram[b->ram][b->used + 1], data, len);
	b->used += 1 + len;
	b->count++;
	return STORE_OK;
}

bool store_ack(uint32_t session, uint32_t seq)
{
	bool known = false;

	/* Ignore stale acknowledgements (e.g. from before a board reboot). */
	for (uint32_t id = head; id != tail && !known; id++) {
		struct meta *b = &M(id);

		known = b->session == session && seq >= b->first_seq && seq < b->first_seq + b->count;
	}
	if (!known) {
		return false;
	}
	acked_seq = seq;
	has_ack = true;
	/* The open (last) block stays: it can still grow. */
	while (tail - head > 1 && M(head).first_seq + M(head).count - 1 <= seq) {
		free_head();
	}
	return true;
}

void store_rename(uint32_t from, uint32_t to)
{
	for (uint32_t id = head; id != tail; id++) {
		if (M(id).session == from) {
			M(id).session = to;
		}
	}
}

int store_read(uint32_t *seq, uint32_t *session, uint32_t *index,
	       uint8_t *out, size_t cap, size_t *out_len)
{
	for (uint32_t id = head; id != tail; id++) {
		struct meta *b = &M(id);

		if (b->first_seq + b->count <= *seq) {
			continue;
		}
		uint32_t skip = *seq > b->first_seq ? *seq - b->first_seq : 0;
		const uint8_t *p;

		if (b->ram >= 0) {
			p = ram[b->ram];
		} else {
			if (!cache_valid || cache_id != id) {
				cache_valid = false;
				if (io->read(id % STORE_BLOCKS, cache) || crc32(cache, b->used) != b->crc) {
					errors++;
					return -1;
				}
				cache_id = id;
				cache_valid = true;
			}
			p = cache;
		}
		for (uint32_t i = 0; i < skip; i++) {
			p += 1 + p[0];
		}
		*seq = b->first_seq + skip;
		*session = b->session;
		*index = b->first_index + skip;
		size_t n = 0;
		int count = 0;

		while (skip + count < b->count && n + 1 + p[0] <= cap && count < 255) {
			memcpy(out + n, p, 1 + p[0]);
			n += 1 + p[0];
			p += 1 + p[0];
			count++;
		}
		*out_len = n;
		return count;
	}
	return 0;
}

bool store_spill_begin(uint32_t *block, const void **data)
{
	int used = 0;

	if (spilling_buf >= 0) {
		return false;
	}
	for (int i = 0; i < STORE_RAM_BUFS; i++) {
		used += ram_busy[i];
	}
	if (used <= STORE_RAM_KEEP) {
		return false;
	}
	for (uint32_t id = head; id + 1 != tail && id != tail; id++) { /* never the open block */
		struct meta *b = &M(id);

		if (b->ram >= 0 && !b->in_flash) {
			b->crc = crc32(ram[b->ram], b->used);
			spilling_buf = b->ram;
			spilling_id = id;
			spilling_freed = false;
			*block = id % STORE_BLOCKS;
			*data = ram[b->ram];
			return true;
		}
	}
	return false;
}

void store_spill_end(int error)
{
	if (spilling_freed) {
		ram_busy[spilling_buf] = false;
	} else if (!error) {
		struct meta *b = &M(spilling_id);

		b->in_flash = true;
		b->ram = -1;
		ram_busy[spilling_buf] = false;
	}
	if (error) {
		errors++; /* kept in RAM, retried later */
	}
	/* A flash block that was rewritten must not be served from the old cache. */
	if (cache_valid && cache_id % STORE_BLOCKS == spilling_id % STORE_BLOCKS) {
		cache_valid = false;
	}
	spilling_buf = -1;
}

unsigned store_blocks_used(void) { return tail - head; }
unsigned store_flash_errors(void) { return errors; }
unsigned store_overwritten(void) { return overwritten; }
