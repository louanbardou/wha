#include <string.h>
#include "markers.h"

#define AT(m, i) (m)->q[((m)->head + (i)) % MARKERS_MAX]

static void put_le32(uint32_t v, uint8_t *p)
{
	p[0] = v;
	p[1] = v >> 8;
	p[2] = v >> 16;
	p[3] = v >> 24;
}

void markers_init(struct markers *m, uint32_t first_id)
{
	memset(m, 0, sizeof(*m));
	m->next_id = first_id;
}

void markers_add(struct markers *m, uint32_t session, uint32_t index)
{
	if (m->count == MARKERS_MAX) {
		m->head = (m->head + 1) % MARKERS_MAX;
		m->count--;
		if (m->shown) {
			m->shown--;
		}
	}
	AT(m, m->count) = (struct marker){m->next_id++, session, index};
	m->count++;
}

bool markers_ack(struct markers *m, uint32_t id)
{
	for (int i = 0; i < m->count; i++) {
		if (AT(m, i).id != id) {
			continue;
		}
		for (int k = i; k + 1 < m->count; k++) {
			AT(m, k) = AT(m, k + 1);
		}
		m->count--;
		if (i < m->shown) {
			return --m->shown == 0 && m->count;
		}
		return false;
	}
	return false;
}

size_t markers_events(struct markers *m, uint8_t *out, size_t cap, uint8_t state,
		      uint16_t pause_s, uint32_t off_frames)
{
	if (cap < EVENTS_HEADER) {
		return 0;
	}
	size_t n = (cap - EVENTS_HEADER) / 12;

	n = n > EVENTS_MARKERS ? EVENTS_MARKERS : n;
	n = n > m->count ? m->count : n;
	out[0] = 1; /* version */
	out[1] = state;
	out[2] = pause_s;
	out[3] = pause_s >> 8;
	put_le32(off_frames, out + 4);
	out[8] = n;
	for (size_t i = 0; i < n; i++) {
		uint8_t *p = out + EVENTS_HEADER + i * 12;

		put_le32(AT(m, i).id, p);
		put_le32(AT(m, i).session, p + 4);
		put_le32(AT(m, i).index, p + 8);
	}
	m->shown = n;
	return EVENTS_HEADER + n * 12;
}
