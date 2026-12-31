/* Atomis session runtime for C. Injected with `-include` when compiling the
 * generated mirror, so user sources never change. Probe values flow as
 * NDJSON on fd 3; log markers ride the same stdio streams printf uses. The
 * `_Generic` dispatch selects a function designator, so unselected branches
 * never type-check their arguments and struct values fall back safely. */
#ifndef ATOMIS_RUNTIME_H
#define ATOMIS_RUNTIME_H

#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define __ATOMIS_MAX_PREVIEW 512

static void __atomis_unbuffer(void) __attribute__((constructor));
static void __atomis_unbuffer(void) {
	setvbuf(stdout, NULL, _IONBF, 0);
	setvbuf(stderr, NULL, _IONBF, 0);
}

static void __atomis_json_escape(char *out, size_t cap, const char *in) {
	size_t used = 0;
	for (const unsigned char *p = (const unsigned char *)in; *p; p++) {
		if (used + 8 >= cap) break;
		switch (*p) {
		case '"': out[used++] = '\\'; out[used++] = '"'; break;
		case '\\': out[used++] = '\\'; out[used++] = '\\'; break;
		case '\n': out[used++] = '\\'; out[used++] = 'n'; break;
		case '\r': out[used++] = '\\'; out[used++] = 'r'; break;
		case '\t': out[used++] = '\\'; out[used++] = 't'; break;
		default:
			if (*p < 0x20)
				used += (size_t)snprintf(out + used, cap - used, "\\u%04x", *p);
			else out[used++] = (char)*p;
		}
	}
	out[used] = '\0';
}

/* The editor orders probes by sequence, so every translation unit of a
 * multi-file program must count on the same variable: this header is
 * included into each `.c`, and a weak definition lets the linker keep one.
 * Threads probing at once share it too, so it only moves atomically. */
__attribute__((weak)) int __atomis_sequence = 0;

/* A probe in a hot loop must not send every hit: that was a record (a
 * write, server work) per iteration, and the server cut the run off. Each
 * probe sends its first hits as they happen; past those it keeps only its
 * latest value (formatted, so bounded), sends it again whenever its hit
 * count reaches a power of two, and once more when the program exits
 * (`exit` or a return from main: a destructor runs after the program's own
 * atexit handlers), so the editor ends on the last value with the true hit
 * count. A count, not a clock: <time.h> would collide with a program's own
 * `time` or `clock`. __ATOMIS_MAX_RECORDS bounds what a run sends while it
 * runs (a program with very many probes); the exit flush is one per probe.
 * `_exit`, a crash or a signal lose what is still waiting, and a forked
 * child that exits normally sends its parent's waiting values again. */
#define __ATOMIS_MAX_HITS_PER_PROBE 100
#define __ATOMIS_MAX_RECORDS 10000
#define __ATOMIS_PROBE_SLOTS 4096
__attribute__((weak)) int __atomis_records = 0;

/* One probe site. Each site passes its own string literal, so the
 * literal's address names it: a lock-free table (atomics only, safe from
 * threads and signal handlers alike) finds the slot without reading the
 * string. Weak, so every translation unit shares one table.
 *
 * Its latest hit is a snapshot under a seqlock: `version` is odd while a
 * hit stores it, even when it is whole, and every field of it is read and
 * written with atomic operations, so a reader that copies it while a hit
 * stores it gets a torn copy it throws away, never a data race. */
struct __atomis_slot {
	const char *id;
	int hits;
	/* Held by the hit storing the snapshot: one at a time, and each waits
	 * its turn (the store is a short copy, no I/O), so no hit's value is
	 * lost to another's. */
	char writing;
	/* Held by the one sender of this slot's records. Nobody waits for it:
	 * a hit that finds it taken leaves its value in the snapshot, and the
	 * holder looks again after letting go. One sender at a time, and only
	 * newer hits than the last one sent: the slot's records leave in hit
	 * order, with the write itself outside of anything a hit waits for. */
	char sending;
	unsigned version;
	/* The hit stored in the snapshot (0: none yet), the same number
	 * published once the snapshot is whole, and the highest hit sent. */
	int hit, snapshot, sent;
	int line, col, size, align, bits;
	const char *name, *type;
	unsigned long long preview[__ATOMIS_MAX_PREVIEW / 8];
};
__attribute__((weak)) struct __atomis_slot __atomis_slots[__ATOMIS_PROBE_SLOTS];

/* The slot this thread is storing a snapshot of: a signal handler that
 * interrupts that store and hits the same probe must not wait for it (it
 * would wait forever), and its value is dropped. Weak, so every
 * translation unit sees the same one. */
__attribute__((weak)) __thread struct __atomis_slot *__atomis_storing;

/* Declared here, not through <pthread.h> and <sched.h>: those bring
 * <time.h>, which would collide with a program's own `time` or `clock`. */
extern int pthread_atfork(void (*)(void), void (*)(void), void (*)(void));
extern int sched_yield(void);

/* A forked child has only the thread that forked: a flag another thread
 * held at that moment would stay held, and a store it was in the middle
 * of would stay odd. That store's fields are half replaced: the slot keeps
 * nothing to send (its snapshot drops to what was sent) rather than pass
 * them off as a whole hit; its next hit stores a whole one. A whole
 * snapshot still waiting is still sent. */
static void __atomis_after_fork(void) {
	for (unsigned i = 0; i < __ATOMIS_PROBE_SLOTS; i++) {
		struct __atomis_slot *slot = &__atomis_slots[i];
		__atomic_store_n(&slot->writing, 0, __ATOMIC_RELAXED);
		__atomic_store_n(&slot->sending, 0, __ATOMIC_RELAXED);
		unsigned version = __atomic_load_n(&slot->version, __ATOMIC_RELAXED);
		if (version & 1) {
			__atomic_store_n(&slot->snapshot, __atomic_load_n(&slot->sent, __ATOMIC_RELAXED),
			                 __ATOMIC_RELAXED);
			__atomic_store_n(&slot->version, version + 1, __ATOMIC_RELAXED);
		}
	}
}
__attribute__((weak)) int __atomis_fork_handler = 0;
static void __atomis_watch_forks(void) __attribute__((constructor));
static void __atomis_watch_forks(void) {
	if (!__atomic_exchange_n(&__atomis_fork_handler, 1, __ATOMIC_RELAXED))
		pthread_atfork(NULL, NULL, __atomis_after_fork);
}

static void __atomis_pause(unsigned spin) {
	if (spin % 64 == 63) {
		sched_yield();
		return;
	}
#if defined(__x86_64__) || defined(__i386__)
	__builtin_ia32_pause();
#elif defined(__aarch64__)
	__asm__ __volatile__("yield");
#endif
}

static struct __atomis_slot *__atomis_slot_of(const char *id) {
	unsigned long long start =
		((unsigned long long)(__UINTPTR_TYPE__)id * 0x9E3779B97F4A7C15ull) >> 52;
	for (unsigned step = 0; step < __ATOMIS_PROBE_SLOTS; step++) {
		struct __atomis_slot *slot =
			&__atomis_slots[(unsigned)(start + step) & (__ATOMIS_PROBE_SLOTS - 1)];
		const char *owner = __atomic_load_n(&slot->id, __ATOMIC_ACQUIRE);
		if (owner == NULL) {
			const char *expected = NULL;
			owner = __atomic_compare_exchange_n(&slot->id, &expected, id, 0,
				__ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE) ? id : expected;
		}
		if (owner == id) return slot;
	}
	return NULL;
}

/* Whether one more record fits the run's budget. */
static int __atomis_spend(void) {
	return __atomic_load_n(&__atomis_records, __ATOMIC_RELAXED) < __ATOMIS_MAX_RECORDS &&
		__atomic_fetch_add(&__atomis_records, 1, __ATOMIC_RELAXED) < __ATOMIS_MAX_RECORDS;
}

static void __atomis_send(const char *id, int line, int col, const char *name,
                           const char *type, const char *preview,
                           int size, int align, int bits, int hits) {
	char escaped[__ATOMIS_MAX_PREVIEW * 2];
	/* The escaped preview, the id, name and type, and the fixed fields. */
	char record[__ATOMIS_MAX_PREVIEW * 2 + 1024];
	char layout[96];
	__atomis_json_escape(escaped, sizeof escaped, preview);
	layout[0] = '\0';
	if (size > 0) {
		int used = snprintf(layout, sizeof layout,
			",\"sizeBytes\":%d,\"alignBytes\":%d", size, align);
		if (bits > 0 && used > 0)
			snprintf(layout + used, sizeof layout - (size_t)used,
				",\"bits\":%d", bits);
	}
	int n = snprintf(record, sizeof record,
		"{\"protocolVersion\":1,\"kind\":\"probe_value\",\"probeId\":\"%s\","
		"\"name\":\"%s\",\"line\":%d,\"column\":%d,\"typeName\":\"%s\","
		"\"preview\":\"%s\"%s,\"truncated\":false,\"hits\":%d,\"sequence\":%d}\n",
		id, name, line, col, type, escaped, layout, hits,
		__atomic_fetch_add(&__atomis_sequence, 1, __ATOMIC_RELAXED));
	/* A record that does not fit (a very long type name) is not sent: a
	 * cut line would be invalid JSON, and its length is past the buffer. */
	if (n > 0 && (size_t)n < sizeof record) {
		ssize_t written = write(3, record, (size_t)n);
		(void)written;
	}
}

/* Stores a hit as the slot's snapshot, unless a newer one is stored. A hit
 * that finds another storing waits for it; once a newer hit is stored it
 * has nothing left to do. */
static void __atomis_store(struct __atomis_slot *slot, int hits, int line, int col,
                           const char *name, const char *type, const char *preview,
                           int size, int align, int bits) {
	unsigned spin = 0;
	while (__atomic_test_and_set(&slot->writing, __ATOMIC_ACQUIRE)) {
		if (__atomic_load_n(&__atomis_storing, __ATOMIC_RELAXED) == slot) return;
		if (__atomic_load_n(&slot->snapshot, __ATOMIC_RELAXED) >= hits) return;
		/* A bound, not a wait for ever: a store takes microseconds. */
		if (++spin == (1u << 20)) return;
		__atomis_pause(spin);
	}
	struct __atomis_slot *outer = __atomis_storing;
	__atomic_store_n(&__atomis_storing, slot, __ATOMIC_RELAXED);
	if (hits > __atomic_load_n(&slot->hit, __ATOMIC_RELAXED)) {
		unsigned long long words[__ATOMIS_MAX_PREVIEW / 8] = {0};
		size_t length = strlen(preview);
		if (length > sizeof words - 1) length = sizeof words - 1;
		memcpy(words, preview, length);
		unsigned version = __atomic_load_n(&slot->version, __ATOMIC_RELAXED);
		__atomic_store_n(&slot->version, version + 1, __ATOMIC_RELAXED);
		__atomic_thread_fence(__ATOMIC_RELEASE);
		__atomic_store_n(&slot->hit, hits, __ATOMIC_RELAXED);
		__atomic_store_n(&slot->line, line, __ATOMIC_RELAXED);
		__atomic_store_n(&slot->col, col, __ATOMIC_RELAXED);
		__atomic_store_n(&slot->name, name, __ATOMIC_RELAXED);
		__atomic_store_n(&slot->type, type, __ATOMIC_RELAXED);
		__atomic_store_n(&slot->size, size, __ATOMIC_RELAXED);
		__atomic_store_n(&slot->align, align, __ATOMIC_RELAXED);
		__atomic_store_n(&slot->bits, bits, __ATOMIC_RELAXED);
		for (size_t i = 0; i <= length / 8; i++)
			__atomic_store_n(&slot->preview[i], words[i], __ATOMIC_RELAXED);
		__atomic_store_n(&slot->version, version + 2, __ATOMIC_RELEASE);
		/* Published once whole; seq_cst, for the hand-off in __atomis_drain. */
		__atomic_store_n(&slot->snapshot, hits, __ATOMIC_SEQ_CST);
	}
	__atomic_store_n(&__atomis_storing, outer, __ATOMIC_RELAXED);
	__atomic_clear(&slot->writing, __ATOMIC_RELEASE);
}

/* Sends the slot's snapshot while it is newer than the last record sent,
 * if this thread can be the slot's sender: see `sending`. The first record
 * is paid for by the caller (or is the exit flush's); any further one, a
 * hit another thread stored meanwhile, comes out of the run's budget. The
 * flag is let go before looking again, and both are seq_cst, as is the
 * snapshot's publication: a hit that stored a newer snapshot and then
 * found the flag taken is seen by that second look. */
static void __atomis_drain(struct __atomis_slot *slot, int final) {
	for (int round = 0; round < 8; round++) {
		if (__atomic_load_n(&slot->snapshot, __ATOMIC_SEQ_CST) <=
		    __atomic_load_n(&slot->sent, __ATOMIC_RELAXED))
			return;
		if (__atomic_test_and_set(&slot->sending, __ATOMIC_SEQ_CST)) return;
		for (unsigned attempt = 0; attempt < 1024; attempt++) {
			unsigned version = __atomic_load_n(&slot->version, __ATOMIC_ACQUIRE);
			if (version & 1) {
				__atomis_pause(attempt);
				continue;
			}
			int hit = __atomic_load_n(&slot->hit, __ATOMIC_RELAXED);
			int line = __atomic_load_n(&slot->line, __ATOMIC_RELAXED);
			int col = __atomic_load_n(&slot->col, __ATOMIC_RELAXED);
			const char *name = __atomic_load_n(&slot->name, __ATOMIC_RELAXED);
			const char *type = __atomic_load_n(&slot->type, __ATOMIC_RELAXED);
			int size = __atomic_load_n(&slot->size, __ATOMIC_RELAXED);
			int align = __atomic_load_n(&slot->align, __ATOMIC_RELAXED);
			int bits = __atomic_load_n(&slot->bits, __ATOMIC_RELAXED);
			unsigned long long words[__ATOMIS_MAX_PREVIEW / 8];
			for (size_t i = 0; i < __ATOMIS_MAX_PREVIEW / 8; i++)
				words[i] = __atomic_load_n(&slot->preview[i], __ATOMIC_RELAXED);
			__atomic_thread_fence(__ATOMIC_ACQUIRE);
			if (__atomic_load_n(&slot->version, __ATOMIC_RELAXED) != version) continue;
			if (hit > __atomic_load_n(&slot->sent, __ATOMIC_RELAXED) &&
			    (round == 0 || final || __atomis_spend())) {
				char preview[__ATOMIS_MAX_PREVIEW];
				memcpy(preview, words, sizeof preview);
				preview[sizeof preview - 1] = '\0';
				__atomic_store_n(&slot->sent, hit, __ATOMIC_RELAXED);
				__atomis_send(__atomic_load_n(&slot->id, __ATOMIC_RELAXED), line, col,
					name, type, preview, size, align, bits, hit);
			}
			break;
		}
		__atomic_clear(&slot->sending, __ATOMIC_SEQ_CST);
	}
}

/* size/align describe the declared type at the probe site (the macro passes
 * sizeof/_Alignof before _Generic widens the value); bits > 0 marks integer
 * probes so the editor can re-format them in hex/bin/oct. */
static void __atomis_emit(const char *id, int line, int col, const char *name,
                           const char *type, const char *preview,
                           int size, int align, int bits) {
	struct __atomis_slot *slot = __atomis_slot_of(id);
	/* A full table leaves only the run-wide bound. */
	if (slot == NULL) {
		if (__atomis_spend())
			__atomis_send(id, line, col, name, type, preview, size, align, bits, 1);
		return;
	}
	int hits = __atomic_add_fetch(&slot->hits, 1, __ATOMIC_RELAXED);
	/* Every hit is stored, and its first ones are sent as they happen; past
	 * those, on the way when the count reaches a power of two. What is
	 * sent is the slot's latest: this hit's own, unless another thread's
	 * newer one came in between. */
	int now = (hits <= __ATOMIS_MAX_HITS_PER_PROBE || (hits & (hits - 1)) == 0) &&
		__atomis_spend();
	__atomis_store(slot, hits, line, col, name, type, preview, size, align, bits);
	if (now) __atomis_drain(slot, 0);
}

/* Every translation unit has one; the first to run sends it all. A hit
 * while it sends (a signal handler, another thread still running) is sent
 * by a further pass; a few at most, so it always ends. */
static void __atomis_flush(void) __attribute__((destructor));
static void __atomis_flush(void) {
	for (int pass = 0; pass < 3; pass++) {
		int sent_any = 0;
		for (unsigned i = 0; i < __ATOMIS_PROBE_SLOTS; i++) {
			struct __atomis_slot *slot = &__atomis_slots[i];
			if (__atomic_load_n(&slot->snapshot, __ATOMIC_SEQ_CST) >
			    __atomic_load_n(&slot->sent, __ATOMIC_RELAXED)) {
				__atomis_drain(slot, 1);
				sent_any = 1;
			}
		}
		if (!sent_any) return;
	}
}

static void __atomis_probe_long(const char *id, int line, int col,
                                 const char *name, const char *type,
                                 int size, int align, long value) {
	char preview[32];
	snprintf(preview, sizeof preview, "%ld", value);
	__atomis_emit(id, line, col, name, type, preview, size, align, size * 8);
}

static void __atomis_probe_ulong(const char *id, int line, int col,
                                  const char *name, const char *type,
                                  int size, int align, unsigned long value) {
	char preview[32];
	snprintf(preview, sizeof preview, "%lu", value);
	__atomis_emit(id, line, col, name, type, preview, size, align, size * 8);
}

static void __atomis_probe_double(const char *id, int line, int col,
                                   const char *name, const char *type,
                                   int size, int align, double value) {
	char preview[48];
	snprintf(preview, sizeof preview, "%g", value);
	__atomis_emit(id, line, col, name, type, preview, size, align, 0);
}

/* Text behind a pointer of the program. A `char *` may be a good value and
 * still not be readable: one past the end of its array, freed, or with no
 * NUL after it. So the kernel copies the bytes: where a read of our own
 * would end the program with a signal it answers an error, and a checker
 * (ASan, TSan) sees no access that the program did not make. The copy goes
 * by pieces that never cross a page: one that cannot be read must not hide
 * a text that ends before it. The system's names are taken through labels,
 * so the program may still have its own. */
#if defined(__APPLE__)
extern int __atomis_vm_read(unsigned task, unsigned long long from, unsigned long long size,
	unsigned long long to, unsigned long long *copied) __asm__("_mach_vm_read_overwrite");
extern unsigned __atomis_own_task __asm__("_mach_task_self_");
extern int *__atomis_errno(void) __asm__("___error");
static int __atomis_copy(char *to, __UINTPTR_TYPE__ from, __SIZE_TYPE__ size) {
	unsigned long long copied = 0;
	return __atomis_vm_read(__atomis_own_task, from, size, (__UINTPTR_TYPE__)to, &copied) == 0 &&
	       copied == size;
}
#elif defined(__linux__)
struct __atomis_span { void *base; __SIZE_TYPE__ size; };
extern long __atomis_vm_read(int pid, const struct __atomis_span *to, unsigned long to_count,
	const struct __atomis_span *from, unsigned long from_count, unsigned long flags)
	__asm__("process_vm_readv");
extern long __atomis_syscall(long number, ...) __asm__("syscall");
extern int *__atomis_errno(void) __asm__("__errno_location");
static int __atomis_copy(char *to, __UINTPTR_TYPE__ from, __SIZE_TYPE__ size) {
	struct __atomis_span ours = {to, size}, theirs = {(void *)from, size};
	if (__atomis_vm_read(getpid(), &ours, 1, &theirs, 1, 0) == (long)size) return 1;
	if (*__atomis_errno() == 14 /* EFAULT */) return 0;
	/* Refused by a container's filter: ask whether the page can be read
	 * with a call that reads 8 bytes of it and then refuses its `how`. */
#if defined(__x86_64__)
	const long sigprocmask_number = 14;
#elif defined(__aarch64__)
	const long sigprocmask_number = 135;
#else
	return 0;
#endif
#if defined(__x86_64__) || defined(__aarch64__)
	if (__atomis_syscall(sigprocmask_number, ~0L, from & ~(__UINTPTR_TYPE__)7, 0L, 8L) != -1 ||
	    *__atomis_errno() != 22 /* EINVAL */)
		return 0;
	memcpy(to, (const void *)from, size);
	return 1;
#endif
}
#endif

#define __ATOMIS_MAX_TEXT 500

/* Copies the text at `from`, at most __ATOMIS_MAX_TEXT bytes of it and a
 * NUL; 0 when there is none to show: it cannot be read, or what is there is
 * not text (a buffer that nobody has filled). */
static int __atomis_text(char *to, const void *from) {
	const __UINTPTR_TYPE__ start = (__UINTPTR_TYPE__)from;
	const int number = *__atomis_errno();
	unsigned used = 0;
	int ended = 0;
	while (used < __ATOMIS_MAX_TEXT && !ended) {
		unsigned piece = 4096 - (unsigned)((start + used) & 4095);
		if (piece > __ATOMIS_MAX_TEXT - used) piece = __ATOMIS_MAX_TEXT - used;
		if (!__atomis_copy(to + used, start + used, piece)) {
			*__atomis_errno() = number;
			return 0;
		}
		ended = memchr(to + used, 0, piece) != NULL;
		used += piece;
	}
	*__atomis_errno() = number;
	to[used] = '\0';
	for (unsigned at = 0; to[at] != '\0';) {
		const unsigned char lead = (unsigned char)to[at];
		if (lead == 0x7F || (lead < 0x20 && !(lead >= 7 && lead <= 13) && lead != 27)) return 0;
		unsigned more = lead < 0x80 ? 0 : lead >= 0xC2 && lead < 0xE0 ? 1
			: lead >= 0xE0 && lead < 0xF0 ? 2 : lead >= 0xF0 && lead < 0xF5 ? 3 : 4;
		if (more == 4) return 0;
		for (unsigned next = 1; next <= more; next++) {
			/* Cut in the middle of its last character: it ends before. */
			if (at + next == __ATOMIS_MAX_TEXT) {
				to[at] = '\0';
				return 1;
			}
			if (((unsigned char)to[at + next] & 0xC0) != 0x80) return 0;
		}
		at += more + 1;
	}
	return 1;
}

/* The text, or the address when there is no text to show. */
static void __atomis_probe_str(const char *id, int line, int col,
                                const char *name, const char *type,
                                int size, int align, const char *value) {
	char text[__ATOMIS_MAX_TEXT + 1];
	char preview[__ATOMIS_MAX_PREVIEW];
	if (value == NULL)
		snprintf(preview, sizeof preview, "NULL");
	else if (__atomis_text(text, value))
		snprintf(preview, sizeof preview, "\"%s\"", text);
	else
		snprintf(preview, sizeof preview, "%p", (const void *)value);
	__atomis_emit(id, line, col, name, type, preview, size, align, 0);
}

/* A plain `char` array holds text, but nothing promises a NUL inside it:
 * the precision bounds the read to the declared length, and an earlier NUL
 * still ends the text. */
static void __atomis_probe_char_array(const char *id, int line, int col,
                                       const char *name, const char *type,
                                       int size, int align, const char *value) {
	char preview[__ATOMIS_MAX_PREVIEW];
	snprintf(preview, sizeof preview, "\"%.*s\"", size < 500 ? size : 500, value);
	__atomis_emit(id, line, col, name, type, preview, size, align, 0);
}

/* The instrumenter only emits this for `char[N]` and passes the declared
 * type; sizeof still sees the whole array. */
#define __atomis_probe_chars(id, line, col, name, type, v) \
	__atomis_probe_char_array(id, line, col, name, type, (int)sizeof(v), \
		(int)_Alignof(__typeof__(v)), (v))

static void __atomis_probe_ptr(const char *id, int line, int col,
                                const char *name, const char *type,
                                int size, int align, const void *value) {
	char preview[32];
	snprintf(preview, sizeof preview, "%p", value);
	__atomis_emit(id, line, col, name, type, preview, size, align, 0);
}

static void __atomis_probe_any(const char *id, int line, int col,
                                const char *name, const char *type,
                                int size, int align, ...) {
	__atomis_emit(id, line, col, name, "?", "<no preview>", size, align, 0);
	(void)type;
}

/* One array element, widened the way the scalar probes widen them. */
static void __atomis_fmt_long(char *out, size_t cap, long value) {
	snprintf(out, cap, "%ld", value);
}
static void __atomis_fmt_ulong(char *out, size_t cap, unsigned long value) {
	snprintf(out, cap, "%lu", value);
}
static void __atomis_fmt_double(char *out, size_t cap, double value) {
	snprintf(out, cap, "%g", value);
}

/* Appends one element to "{a, b"; false once the preview is full, leaving
 * room for the ", …}" that says so. */
static int __atomis_append_element(char *out, size_t *used, const char *item) {
	size_t length = strlen(item);
	if (*used + 2 + length + sizeof ", …}" >= __ATOMIS_MAX_PREVIEW) return 0;
	if (*used > 1) {
		out[(*used)++] = ',';
		out[(*used)++] = ' ';
	}
	memcpy(out + *used, item, length);
	*used += length;
	out[*used] = '\0';
	return 1;
}

static void __atomis_close_array(char *out, size_t used, int complete) {
	strcpy(out + used, complete ? "}" : used > 1 ? ", …}" : "…}");
}

/* A fixed-size array of numbers, which `_Generic` would see as a bare
 * pointer. The instrumenter only emits this for such arrays and passes the
 * declared type, which the value no longer carries; sizeof still sees the
 * whole array, so the count is the declared one. */
#define __atomis_probe_array(id, line, col, name, type, v) do { \
	char __atomis_preview[__ATOMIS_MAX_PREVIEW] = "{"; \
	size_t __atomis_used = 1; \
	int __atomis_complete = 1; \
	for (size_t __atomis_i = 0; __atomis_i < sizeof(v) / sizeof((v)[0]); __atomis_i++) { \
		char __atomis_item[64]; \
		_Generic((v)[0], \
			float: __atomis_fmt_double, double: __atomis_fmt_double, \
			long double: __atomis_fmt_double, \
			unsigned char: __atomis_fmt_ulong, unsigned short: __atomis_fmt_ulong, \
			unsigned int: __atomis_fmt_ulong, unsigned long: __atomis_fmt_ulong, \
			unsigned long long: __atomis_fmt_ulong, \
			default: __atomis_fmt_long)(__atomis_item, sizeof __atomis_item, (v)[__atomis_i]); \
		if (!__atomis_append_element(__atomis_preview, &__atomis_used, __atomis_item)) { \
			__atomis_complete = 0; \
			break; \
		} \
	} \
	__atomis_close_array(__atomis_preview, __atomis_used, __atomis_complete); \
	__atomis_emit(id, line, col, name, type, __atomis_preview, (int)sizeof(v), \
		(int)_Alignof(__typeof__(v)), 0); \
} while (0)

#define __atomis_typename(v) _Generic((v), \
	_Bool: "bool", \
	char: "char", signed char: "signed char", \
	short: "short", int: "int", \
	long: "long", long long: "long long", \
	unsigned char: "unsigned char", unsigned short: "unsigned short", \
	unsigned int: "unsigned int", unsigned long: "unsigned long", \
	unsigned long long: "unsigned long long", \
	float: "float", double: "double", \
	char *: "char*", const char *: "char*", \
	void *: "void*", \
	default: "?")

#define __atomis_probe(id, line, col, name, v) _Generic((v), \
	_Bool: __atomis_probe_long, \
	char: __atomis_probe_long, signed char: __atomis_probe_long, \
	short: __atomis_probe_long, int: __atomis_probe_long, \
	long: __atomis_probe_long, long long: __atomis_probe_long, \
	unsigned char: __atomis_probe_ulong, unsigned short: __atomis_probe_ulong, \
	unsigned int: __atomis_probe_ulong, unsigned long: __atomis_probe_ulong, \
	unsigned long long: __atomis_probe_ulong, \
	float: __atomis_probe_double, double: __atomis_probe_double, \
	char *: __atomis_probe_str, const char *: __atomis_probe_str, \
	void *: __atomis_probe_ptr, \
	default: __atomis_probe_any)(id, line, col, name, \
		__atomis_typename(v), (int)sizeof(v), \
		(int)_Alignof(__typeof__(v)), (v))

static void __atomis_log(int fd, int file_id, int line, int col) {
	fprintf(fd == 1 ? stdout : stderr, "\x1e" "ATOMIS_LOG:%d:%d:%d\x1f",
	        file_id, line, col);
}

static void __atomis_log_loop_long(int fd, int file_id, int line, int col,
                                    int loop_line, int loop_col,
                                    const char *variable, long value) {
	fprintf(fd == 1 ? stdout : stderr,
	        "\x1e" "ATOMIS_LOG:%d:%d:%d:%d:%d:%s:%ld\x1f",
	        file_id, line, col, loop_line, loop_col, variable, value);
}

static void __atomis_log_loop_any(int fd, int file_id, int line, int col,
                                   int loop_line, int loop_col,
                                   const char *variable, ...) {
	fprintf(fd == 1 ? stdout : stderr,
	        "\x1e" "ATOMIS_LOG:%d:%d:%d:%d:%d:%s:?\x1f",
	        file_id, line, col, loop_line, loop_col, variable);
}

#define __atomis_log_loop(fd, file_id, line, col, lline, lcol, var, v) \
	_Generic((v), \
		_Bool: __atomis_log_loop_long, char: __atomis_log_loop_long, \
		short: __atomis_log_loop_long, int: __atomis_log_loop_long, \
		long: __atomis_log_loop_long, long long: __atomis_log_loop_long, \
		unsigned char: __atomis_log_loop_long, \
		unsigned short: __atomis_log_loop_long, \
		unsigned int: __atomis_log_loop_long, \
		unsigned long: __atomis_log_loop_long, \
		default: __atomis_log_loop_any)(fd, file_id, line, col, lline, lcol, var, (v))

/* Prints a thread may share with others. An instrumented statement that is
 * exactly `printf(…)`, `puts(…)` or `fprintf(stdout|stderr, …)` becomes
 * `__atomis_printf_held(…), __atomis_log_held(…)`: the print takes the
 * stream's lock and returns still holding it, and the marker is written
 * under the same lock before it is released, so another thread's line can
 * never land between a line and its marker. The FILE lock is recursive, so
 * the print itself and the marker take it again freely. Arguments are all
 * evaluated before the call; only the loop variable a loop marker reads
 * runs between the two, as it did before. Declared by hand: strict ISO C
 * (`-std=c17`) leaves them out of <stdio.h>. */
extern void flockfile(FILE *);
extern void funlockfile(FILE *);

__attribute__((format(printf, 1, 2)))
static int __atomis_printf_held(const char *format, ...) {
	flockfile(stdout);
	va_list args;
	va_start(args, format);
	int written = vprintf(format, args);
	va_end(args);
	return written;
}

static int __atomis_puts_held(const char *text) {
	flockfile(stdout);
	return puts(text);
}

__attribute__((format(printf, 2, 3)))
static int __atomis_fprintf_held(FILE *stream, const char *format, ...) {
	flockfile(stream);
	va_list args;
	va_start(args, format);
	int written = vfprintf(stream, format, args);
	va_end(args);
	return written;
}

static void __atomis_log_held(int fd, int file_id, int line, int col) {
	__atomis_log(fd, file_id, line, col);
	funlockfile(fd == 1 ? stdout : stderr);
}

static void __atomis_log_loop_long_held(int fd, int file_id, int line,
                                        int col, int loop_line, int loop_col,
                                        const char *variable, long value) {
	__atomis_log_loop_long(fd, file_id, line, col, loop_line, loop_col,
	                       variable, value);
	funlockfile(fd == 1 ? stdout : stderr);
}

static void __atomis_log_loop_any_held(int fd, int file_id, int line, int col,
                                       int loop_line, int loop_col,
                                       const char *variable, ...) {
	__atomis_log_loop_any(fd, file_id, line, col, loop_line, loop_col,
	                      variable);
	funlockfile(fd == 1 ? stdout : stderr);
}

#define __atomis_log_loop_held(fd, file_id, line, col, lline, lcol, var, v) \
	_Generic((v), \
		_Bool: __atomis_log_loop_long_held, char: __atomis_log_loop_long_held, \
		short: __atomis_log_loop_long_held, int: __atomis_log_loop_long_held, \
		long: __atomis_log_loop_long_held, \
		long long: __atomis_log_loop_long_held, \
		unsigned char: __atomis_log_loop_long_held, \
		unsigned short: __atomis_log_loop_long_held, \
		unsigned int: __atomis_log_loop_long_held, \
		unsigned long: __atomis_log_loop_long_held, \
		default: __atomis_log_loop_any_held)(fd, file_id, line, col, lline, \
			lcol, var, (v))

#endif /* ATOMIS_RUNTIME_H */
