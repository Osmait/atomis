/* Atomis session runtime for C and C++: the code behind `atomis_runtime.h`,
 * compiled once for a session into an object of its own and linked first.
 * Probe values flow as NDJSON on fd 3; log markers ride the same stdio
 * streams that the program prints to.
 *
 * A program may define a function that has a name of the C library (its own
 * `write`, its own `strlen`), and the linker gives it to this file too. So
 * the ones that a program is likely to write are not called from here: the
 * few that are needed are found past the program (`beyond`), and the small
 * ones are written again. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#define _DARWIN_C_SOURCE
#include "atomis_runtime.h"

#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <mach-o/ldsyms.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#elif defined(__linux__)
#include <link.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#endif

static size_t length_of(const char *text) {
	size_t length = 0;
	while (text[length] != '\0') length++;
	return length;
}

typedef ssize_t (*writer)(int, const void *, size_t);
/* Unused where a test brings its own write. */
static writer real_write __attribute__((unused));

#ifndef __ATOMIS_WRITE
#define __ATOMIS_WRITE(fd, bytes, size) (real_write ? real_write : write)(fd, bytes, size)
#endif

/* ---- Numbers and text ------------------------------------------------ */

int __atomis_text_unsigned(char *out, unsigned long long value) {
	char digits[24];
	int count = 0;
	do digits[count++] = (char)('0' + value % 10);
	while ((value /= 10) != 0);
	for (int at = 0; at < count; at++) out[at] = digits[count - 1 - at];
	out[count] = '\0';
	return count;
}

int __atomis_text_signed(char *out, long long value) {
	if (value >= 0) return __atomis_text_unsigned(out, (unsigned long long)value);
	out[0] = '-';
	return 1 + __atomis_text_unsigned(out + 1, 0 - (unsigned long long)value);
}

int __atomis_text_double(char *out, double value) {
	return snprintf(out, 48, "%g", value);
}

int __atomis_text_pointer(char *out, const void *value) {
	uintptr_t left = (uintptr_t)value;
	int digits = 1;
	for (uintptr_t rest = left >> 4; rest != 0; rest >>= 4) digits++;
	out[0] = '0';
	out[1] = 'x';
	for (int at = digits + 1; at > 1; at--, left >>= 4)
		out[at] = "0123456789abcdef"[left & 15];
	out[digits + 2] = '\0';
	return digits + 2;
}

/* How many bytes the character that starts with `lead` has; 0 when none
 * starts with it. */
static unsigned character_size(unsigned char lead) {
	return lead < 0x80 ? 1 : lead < 0xC2 ? 0 : lead < 0xE0 ? 2 : lead < 0xF0 ? 3
		: lead < 0xF5 ? 4 : 0;
}

__atomis_size __atomis_text_end(const char *text, __atomis_size length, __atomis_size limit) {
	if (length <= limit) return length;
	size_t start = limit;
	while (start > 0 && limit - start < 4 && ((unsigned char)text[start] & 0xC0) == 0x80) start--;
	return start + character_size((unsigned char)text[start]) > limit ? start : limit;
}

/* Copies memory that may not be there. A `char *` may be a good value and
 * still not be readable: one past the end of its array, freed, or with no
 * NUL after it. So the kernel copies the bytes: where a read of our own
 * would end the program with a signal it answers an error, and a checker
 * (ASan, TSan) sees no access that the program did not make. */
static int copy_from(char *to, uintptr_t from, size_t size) {
#if defined(__APPLE__)
	mach_vm_size_t copied = 0;
	return mach_vm_read_overwrite(mach_task_self(), from, size, (mach_vm_address_t)(uintptr_t)to,
	                              &copied) == KERN_SUCCESS && copied == size;
#elif defined(__linux__)
	struct iovec ours = {to, size}, theirs = {(void *)from, size};
	if (process_vm_readv(getpid(), &ours, 1, &theirs, 1, 0) == (ssize_t)size) return 1;
	if (errno == EFAULT) return 0;
	/* Refused by a container's filter: ask whether the page can be read,
	 * with a call that reads 8 bytes of it and then refuses its `how`. */
	if (syscall(SYS_rt_sigprocmask, ~0, from & ~(uintptr_t)7, NULL, 8) != -1 || errno != EINVAL)
		return 0;
	for (size_t at = 0; at < size; at++) to[at] = ((const char *)from)[at];
	return 1;
#else
	(void)to; (void)from; (void)size;
	return 0;
#endif
}

/* Where the constants of the program are, its string literals above all: the
 * pieces of its own file that it cannot write to. They are there for as long
 * as it runs, so a read of them needs no kernel. That costs 0.5 us, which a
 * loop of some million turns feels, and most texts of a loop are literals. */
static struct {
	uintptr_t start, end;
} constants[4];

#if defined(__APPLE__)
/* For the first thread the system is asked each time. */
static size_t main_stack;

static void find_constants(void) {
	main_stack = pthread_get_stacksize_np(pthread_self());
	const char *command = (const char *)(&_mh_execute_header + 1);
	for (uint32_t left = _mh_execute_header.ncmds; left > 0; left--) {
		const struct segment_command_64 *segment = (const void *)command;
		/* The one that starts with the header, and has the program. */
		if (segment->cmd == LC_SEGMENT_64 && segment->fileoff == 0 && segment->filesize > 0) {
			constants[0].start = (uintptr_t)&_mh_execute_header;
			constants[0].end = constants[0].start + segment->vmsize;
			return;
		}
		command += segment->cmdsize;
	}
}
#elif defined(__linux__)
static int find_in(struct dl_phdr_info *file, size_t size, void *data) {
	(void)size; (void)data;
	size_t found = 0;
	for (size_t at = 0; at < file->dlpi_phnum; at++) {
		const ElfW(Phdr) *piece = &file->dlpi_phdr[at];
		if (piece->p_type != PT_LOAD || (piece->p_flags & (PF_R | PF_W)) != PF_R) continue;
		if (found == sizeof constants / sizeof *constants) break;
		constants[found].start = file->dlpi_addr + piece->p_vaddr;
		constants[found++].end = file->dlpi_addr + piece->p_vaddr + piece->p_memsz;
	}
	/* The program is the first file: no more. */
	return 1;
}

static void find_constants(void) {
	dl_iterate_phdr(find_in, NULL);
}
#else
static void find_constants(void) {}
#endif

/* The end of the memory around `at` that cannot go away while this looks at
 * it, or 0: the constants, and what the functions that wait for this one have
 * on the stack. A coroutine that runs on a stack of its own is not on the one
 * of its thread, and only a Mac tells the bounds of that for nothing. */
static uintptr_t end_of_what_stays(uintptr_t at) {
	for (size_t piece = 0; piece < sizeof constants / sizeof *constants; piece++)
		if (at >= constants[piece].start && at < constants[piece].end) return constants[piece].end;
#if defined(__APPLE__)
	const uintptr_t here = (uintptr_t)__builtin_frame_address(0);
	const uintptr_t base = (uintptr_t)pthread_get_stackaddr_np(pthread_self());
	if (at >= here && at < base &&
	    base - here <= (pthread_main_np() ? main_stack : pthread_get_stacksize_np(pthread_self())))
		return base;
#endif
	return 0;
}

#define MAX_STRING 500

int __atomis_text_copy(char *out, const void *from, __atomis_size size) {
	const int number = errno;
	const int copied = size == 0 || copy_from(out, (uintptr_t)from, size);
	errno = number;
	return copied;
}

int __atomis_text_string(char *out, const void *value, int *cut) {
	const uintptr_t start = (uintptr_t)value;
	size_t used = 0;
	int ended = 0;
	const uintptr_t end = end_of_what_stays(start);
	if (end != 0) {
		const char *text = value;
		const size_t room = end - start < MAX_STRING ? end - start : MAX_STRING;
		while (used < room && !ended) {
			out[used] = text[used];
			if (out[used] == '\0') ended = 1;
			else used++;
		}
		if (!ended && used < MAX_STRING) return -1;
	}
	/* By pieces that never cross a page: one that cannot be read must not
	 * hide a text that ends before it. */
	while (used < MAX_STRING && !ended) {
		size_t piece = 4096 - ((start + used) & 4095);
		if (piece > MAX_STRING - used) piece = MAX_STRING - used;
		if (!copy_from(out + used, start + used, piece)) return -1;
		for (const size_t stop = used + piece; used < stop && !ended;)
			if (out[used] == '\0') ended = 1;
			else used++;
	}
	/* What nobody has filled is not text. */
	for (size_t at = 0; at < used;) {
		const unsigned char lead = (unsigned char)out[at];
		const unsigned size = character_size(lead);
		if (size == 0 || lead == 0x7F ||
		    (lead < 0x20 && !(lead >= '\a' && lead <= '\r') && lead != 0x1B))
			return -1;
		if (at + size > used) {
			if (ended) return -1;
			used = at;
			break;
		}
		for (unsigned next = 1; next < size; next++)
			if (((unsigned char)out[at + next] & 0xC0) != 0x80) return -1;
		at += size;
	}
	if (!ended) *cut = 1;
	out[used] = '\0';
	return (int)used;
}

static int append(char *out, size_t used, const char *text) {
	size_t at = 0;
	for (; text[at] != '\0'; at++) out[used + at] = text[at];
	out[used + at] = '\0';
	return (int)(used + at);
}

static int text_number(char *out, const volatile void *item, int kind, int size) {
	if (kind == __ATOMIS_FLOATING)
		return __atomis_text_double(out,
			size == (int)sizeof(float) ? (double)*(const volatile float *)item
			: size == (int)sizeof(double) ? *(const volatile double *)item
			: (double)*(const volatile long double *)item);
	if (kind == __ATOMIS_UNSIGNED)
		return __atomis_text_unsigned(out,
			size == 1 ? *(const volatile uint8_t *)item
			: size == 2 ? *(const volatile uint16_t *)item
			: size == 4 ? *(const volatile uint32_t *)item
			: *(const volatile uint64_t *)item);
	return __atomis_text_signed(out,
		size == 1 ? *(const volatile int8_t *)item
		: size == 2 ? *(const volatile int16_t *)item
		: size == 4 ? *(const volatile int32_t *)item
		: *(const volatile int64_t *)item);
}

int __atomis_text_array(char *out, const volatile void *items, int kind, int item_size,
                        int size, int *cut) {
	int used = append(out, 0, "{");
	for (int at = 0; at + item_size <= size; at += item_size) {
		char item[64];
		int length = text_number(item, (const volatile char *)items + at, kind, item_size);
		/* Leaving room for the ", …}" that says so. */
		if (used + 2 + length + (int)sizeof ", …}" >= __ATOMIS_MAX_PREVIEW) {
			*cut = 1;
			return append(out, (size_t)used, used > 1 ? ", …}" : "…}");
		}
		if (used > 1) used = append(out, (size_t)used, ", ");
		used = append(out, (size_t)used, item);
	}
	return append(out, (size_t)used, "}");
}

/* ---- The values of a run --------------------------------------------- */

/* A probe in a hot loop must not send every hit: that was a record (a
 * write, server work) per iteration, and the server cut the run off. Each
 * probe sends its first hits as they happen; past those it keeps only its
 * latest value, which a thread of ours sends every FLUSH_NS (see
 * `wake_flusher`), and once more when the program exits (`exit` or a return
 * from main: this file is linked first, so its destructor runs after the
 * program's own), so the editor ends on the last value with the true hit
 * count. MAX_RECORDS bounds what a run sends while it runs (a program with
 * very many probes); the exit flush is one per probe. `_exit`, a crash or a
 * signal lose what is still waiting, and a forked child that exits normally
 * sends its parent's waiting values again. */
#define MAX_HITS_PER_PROBE 100
#define MAX_RECORDS 10000
#define PROBE_SLOTS 4096
#define PREVIEW_WORDS ((__ATOMIS_PREVIEW_ROOM + 7) / 8)
#define FLUSH_NS (100 * 1000 * 1000)

enum kind { TEXT, SIGNED = __ATOMIS_SIGNED, UNSIGNED = __ATOMIS_UNSIGNED, DOUBLE = __ATOMIS_FLOATING };

/* A value as the program gave it. A number is made text only when it is
 * sent, and most hits of a loop never are. */
struct value {
	const char *id, *name, *type;
	int type_length, line, col, size, align, bits, kind, cut;
	uint64_t number;
	const char *text;
	size_t length;
};

/* One probe site. Each site passes its own string literal, so the
 * literal's address names it: a lock-free table (atomics only, safe from
 * threads and signal handlers alike) finds the slot without reading the
 * string.
 *
 * Its latest hit is a snapshot under a seqlock: `version` is odd while a
 * hit stores it, even when it is whole, and every field of it is read and
 * written with atomic operations, so a reader that copies it while a hit
 * stores it gets a torn copy it throws away, never a data race. */
struct slot {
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
	int type_length, line, col, size, align, bits, kind, cut;
	const char *name, *type;
	uint64_t number;
	size_t length;
	uint64_t preview[PREVIEW_WORDS];
};
static struct slot slots[PROBE_SLOTS];
/* The slots in use, in the order they were taken, so a flush does not go
 * over the whole table. */
static struct slot *used_slots[PROBE_SLOTS];
static int used_count;
static int records;
/* The editor orders probes by sequence, over every file of the program. */
static int sequence;

/* The slot this thread is storing a snapshot of: a signal handler that
 * interrupts that store and hits the same probe must not wait for it (it
 * would wait forever), and its value is dropped. */
static __thread struct slot *storing;
__thread int __atomis_looking;

#define LOAD(from) __atomic_load_n(&(from), __ATOMIC_RELAXED)
#define STORE(to, value) __atomic_store_n(&(to), value, __ATOMIC_RELAXED)
#define LOAD_SEQ(from) __atomic_load_n(&(from), __ATOMIC_SEQ_CST)
#define STORE_SEQ(to, value) __atomic_store_n(&(to), value, __ATOMIC_SEQ_CST)

static void pause_for(long nanoseconds) {
	struct timespec time = {0, nanoseconds};
	nanosleep(&time, NULL);
}

static void relax(unsigned spin) {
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

static struct slot *slot_of(const char *id) {
	const uint64_t start = ((uint64_t)(uintptr_t)id * 0x9E3779B97F4A7C15ull) >> 52;
	for (unsigned step = 0; step < PROBE_SLOTS; step++) {
		struct slot *slot = &slots[(unsigned)(start + step) & (PROBE_SLOTS - 1)];
		const char *owner = __atomic_load_n(&slot->id, __ATOMIC_ACQUIRE);
		if (owner == NULL) {
			const char *expected = NULL;
			if (__atomic_compare_exchange_n(&slot->id, &expected, id, 0, __ATOMIC_ACQ_REL,
			                                __ATOMIC_ACQUIRE)) {
				int at = __atomic_fetch_add(&used_count, 1, __ATOMIC_RELAXED);
				__atomic_store_n(&used_slots[at], slot, __ATOMIC_RELEASE);
				return slot;
			}
			owner = expected;
		}
		if (owner == id) return slot;
	}
	return NULL;
}

/* Whether one more record fits the run's budget. */
static int spend(void) {
	return LOAD(records) < MAX_RECORDS &&
		__atomic_fetch_add(&records, 1, __ATOMIC_RELAXED) < MAX_RECORDS;
}

/* A record that is being written. PIPE_BUF of Linux: up to it, a write to a
 * pipe is one piece, whoever else writes. */
struct record {
	char bytes[4096];
	size_t used;
};
/* What is left for the end of a record: numbers and fixed names. */
#define RECORD_TAIL 320

static void add(struct record *record, const char *text) {
	for (; *text != '\0' && record->used < sizeof record->bytes; text++)
		record->bytes[record->used++] = *text;
}

static void add_number(struct record *record, const char *before, long long value) {
	char digits[24];
	__atomis_text_signed(digits, value);
	add(record, before);
	add(record, digits);
}

/* Text inside of a JSON string, up to `limit` bytes of the record; 0 when
 * it did not all fit, and then it ends with a whole character. */
static int add_escaped(struct record *record, const char *text, size_t length, size_t limit) {
	for (size_t at = 0; at < length;) {
		const unsigned char lead = (unsigned char)text[at];
		size_t size = character_size(lead);
		if (size == 0 || at + size > length) size = 1;
		if (record->used + (size > 6 ? size : 6) > limit) return 0;
		char *out = record->bytes + record->used;
		const char *plain = "\"\\\n\r\t", *named = "\"\\nrt";
		while (*plain != '\0' && *plain != (char)lead) plain++, named++;
		if (*plain != '\0') {
			out[0] = '\\';
			out[1] = *named;
			record->used += 2;
		} else if (lead < 0x20) {
			append(out, 0, "\\u00");
			out[4] = "0123456789abcdef"[lead >> 4];
			out[5] = "0123456789abcdef"[lead & 15];
			record->used += 6;
		} else {
			for (size_t next = 0; next < size; next++) out[next] = text[at + next];
			record->used += size;
		}
		at += size;
	}
	return 1;
}

static void send(const struct value *value, int hits) {
	char number[64];
	const char *text = value->text;
	size_t length = value->length;
	if (value->kind != TEXT) {
		double real;
		__builtin_memcpy(&real, &value->number, sizeof real);
		text = number;
		length = (size_t)(value->kind == SIGNED ? __atomis_text_signed(number, (int64_t)value->number)
			: value->kind == UNSIGNED ? __atomis_text_unsigned(number, value->number)
			: __atomis_text_double(number, real));
	}
	struct record record;
	record.used = 0;
	add(&record, "{\"protocolVersion\":1,\"kind\":\"probe_value\",\"probeId\":\"");
	add(&record, value->id);
	add(&record, "\",\"name\":\"");
	add(&record, value->name);
	add(&record, "\",\"typeName\":\"");
	add_escaped(&record, value->type,
		value->type_length < 0 ? length_of(value->type) : (size_t)value->type_length,
		record.used + 700);
	add(&record, "\",\"preview\":\"");
	int cut = value->cut;
	if (!add_escaped(&record, text, length, sizeof record.bytes - RECORD_TAIL)) cut = 1;
	add_number(&record, "\",\"line\":", value->line);
	add_number(&record, ",\"column\":", value->col);
	if (value->size > 0) {
		add_number(&record, ",\"sizeBytes\":", value->size);
		add_number(&record, ",\"alignBytes\":", value->align);
		if (value->bits > 0) add_number(&record, ",\"bits\":", value->bits);
	}
	add(&record, cut ? ",\"truncated\":true" : ",\"truncated\":false");
	add_number(&record, ",\"hits\":", hits);
	add_number(&record, ",\"sequence\":", __atomic_fetch_add(&sequence, 1, __ATOMIC_RELAXED));
	add(&record, "}\n");
	/* One that does not fit (a name of some thousands of characters) is not
	 * sent: a cut line would be invalid JSON. */
	if (record.used >= sizeof record.bytes) return;
	for (size_t done = 0; done < record.used;) {
		ssize_t written = __ATOMIS_WRITE(3, record.bytes + done, record.used - done);
		if (written > 0) done += (size_t)written;
		else if (written == 0 || errno != EINTR) return;
	}
}

/* Stores a hit as the slot's snapshot, unless a newer one is stored. A hit
 * that finds another storing waits for it; once a newer hit is stored it
 * has nothing left to do. */
static void store(struct slot *slot, int hits, const struct value *value) {
	unsigned spin = 0;
	while (__atomic_test_and_set(&slot->writing, __ATOMIC_ACQUIRE)) {
		if (LOAD(storing) == slot) return;
		if (LOAD(slot->snapshot) >= hits) return;
		/* A bound, not a wait for ever: a store takes microseconds. */
		if (++spin == (1u << 20)) return;
		relax(spin);
	}
	struct slot *outer = storing;
	STORE(storing, slot);
	if (hits > LOAD(slot->hit)) {
		const unsigned version = LOAD(slot->version);
		STORE(slot->version, version + 1);
		__atomic_thread_fence(__ATOMIC_RELEASE);
		STORE(slot->hit, hits);
		STORE(slot->name, value->name);
		STORE(slot->type, value->type);
		STORE(slot->type_length, value->type_length);
		STORE(slot->line, value->line);
		STORE(slot->col, value->col);
		STORE(slot->size, value->size);
		STORE(slot->align, value->align);
		STORE(slot->bits, value->bits);
		STORE(slot->kind, value->kind);
		STORE(slot->cut, value->cut);
		STORE(slot->number, value->number);
		STORE(slot->length, value->length);
		for (size_t at = 0; at < value->length; at += 8) {
			uint64_t word = 0;
			const size_t left = value->length - at;
			if (left >= 8) __builtin_memcpy(&word, value->text + at, 8);
			else
				for (size_t next = 0; next < left; next++)
					((char *)&word)[next] = value->text[at + next];
			STORE(slot->preview[at / 8], word);
		}
		__atomic_store_n(&slot->version, version + 2, __ATOMIC_RELEASE);
		/* Published once whole; seq_cst, for the hand-off in drain(). */
		STORE_SEQ(slot->snapshot, hits);
	}
	STORE(storing, outer);
	__atomic_clear(&slot->writing, __ATOMIC_RELEASE);
}

static int waiting(struct slot *slot) {
	return LOAD_SEQ(slot->snapshot) > LOAD(slot->sent);
}

/* Sends the slot's snapshot while it is newer than the last record sent,
 * if this thread can be the slot's sender: see `sending`. The first record
 * is paid for by the caller (or is the exit flush's); any further one, a
 * hit another thread stored meanwhile, comes out of the run's budget. The
 * flag is let go before looking again, and both are seq_cst, as is the
 * snapshot's publication: a hit that stored a newer snapshot and then
 * found the flag taken is seen by that second look. */
static void drain(struct slot *slot, int final) {
	for (int round = 0; round < 8 && waiting(slot); round++) {
		if (__atomic_test_and_set(&slot->sending, __ATOMIC_SEQ_CST)) return;
		for (unsigned attempt = 0; attempt < 1024; attempt++) {
			const unsigned version = __atomic_load_n(&slot->version, __ATOMIC_ACQUIRE);
			if (version & 1) {
				relax(attempt);
				continue;
			}
			const int hit = LOAD(slot->hit);
			uint64_t words[PREVIEW_WORDS];
			struct value value = {
				.id = LOAD(slot->id), .name = LOAD(slot->name), .type = LOAD(slot->type),
				.type_length = LOAD(slot->type_length), .line = LOAD(slot->line),
				.col = LOAD(slot->col), .size = LOAD(slot->size), .align = LOAD(slot->align),
				.bits = LOAD(slot->bits), .kind = LOAD(slot->kind), .cut = LOAD(slot->cut),
				.number = LOAD(slot->number), .text = (const char *)words,
				.length = LOAD(slot->length),
			};
			for (size_t at = 0; at < PREVIEW_WORDS && at * 8 < value.length; at++)
				words[at] = LOAD(slot->preview[at]);
			__atomic_thread_fence(__ATOMIC_ACQUIRE);
			if (LOAD(slot->version) != version) continue;
			if (hit > LOAD(slot->sent) && (round == 0 || final || spend())) {
				STORE(slot->sent, hit);
				send(&value, hit);
			}
			break;
		}
		__atomic_clear(&slot->sending, __ATOMIC_SEQ_CST);
	}
}

/* Sends the latest value of every probe that has one waiting: within the
 * run's budget while the program runs, all of them at exit. */
static int flush(int final) {
	int sent = 0;
	const int count = __atomic_load_n(&used_count, __ATOMIC_ACQUIRE);
	for (int at = 0; at < count && at < PROBE_SLOTS; at++) {
		struct slot *slot = __atomic_load_n(&used_slots[at], __ATOMIC_ACQUIRE);
		if (slot == NULL || !waiting(slot)) continue;
		if (!final && !spend()) return sent;
		drain(slot, final);
		sent++;
	}
	return sent;
}

/* ---- The thread that sends what waits -------------------------------- */

/* A program that loops, and then waits for a line or serves for an hour,
 * hits no probe that could send the last value of its loop. So a thread
 * does, only from the moment when a value waits, and it ends when none has
 * for a while: a program that never passes MAX_HITS_PER_PROBE has none, and
 * one whose main thread left with `pthread_exit` still ends. It takes no
 * signal, so the program's handlers run where they did. */
static int flusher;
/* The flusher is sending; and it must not begin: a fork, or the exit. */
static int flushing, paused, closing;
static sigset_t mask_at_start;

static int begin_flush(void) {
	STORE_SEQ(flushing, 1);
	if (!LOAD_SEQ(paused) && !LOAD_SEQ(closing)) return 1;
	STORE_SEQ(flushing, 0);
	return 0;
}

/* Until the flusher is between two flushes: microseconds, and bounded. */
static void quiesce(void) {
	for (int turn = 0; turn < 2000 && LOAD_SEQ(flushing); turn++) pause_for(50 * 1000);
}

static void *flush_by_time(void *unused) {
	(void)unused;
	for (int idle = 0;;) {
		pause_for(FLUSH_NS);
		if (LOAD_SEQ(closing)) return NULL;
		if (!begin_flush()) continue;
		const int sent = flush(0);
		STORE_SEQ(flushing, 0);
		if (sent > 0) {
			idle = 0;
			continue;
		}
		if (++idle < 3) continue;
		STORE_SEQ(flusher, 0);
		int more = 0;
		if (LOAD(records) < MAX_RECORDS)
			for (int at = 0; at < LOAD(used_count) && at < PROBE_SLOTS && !more; at++) {
				struct slot *slot = __atomic_load_n(&used_slots[at], __ATOMIC_ACQUIRE);
				more = slot != NULL && waiting(slot);
			}
		if (!more || __atomic_exchange_n(&flusher, 1, __ATOMIC_SEQ_CST)) return NULL;
		idle = 0;
	}
}

static int same_mask(const sigset_t *left, const sigset_t *right) {
	for (int signal = 1; signal < 32; signal++)
		if (sigismember(left, signal) != sigismember(right, signal)) return 0;
	return 1;
}

static void wake_flusher(void) {
	static unsigned refused;
	if (LOAD(flusher) || LOAD(closing) || LOAD(records) >= MAX_RECORDS) return;
	if (LOAD(refused) != 0 && (__atomic_fetch_add(&refused, 1, __ATOMIC_RELAXED) & 255) != 0) return;
	/* To start a thread takes memory, and a handler may have interrupted
	 * the function that gives it: a signal that is blocked now and was not
	 * at the start may be the one being handled, so a later hit does it. */
	sigset_t mask, all;
	pthread_sigmask(SIG_SETMASK, NULL, &mask);
	if (!same_mask(&mask, &mask_at_start)) {
		__atomic_fetch_add(&refused, LOAD(refused) == 0, __ATOMIC_RELAXED);
		return;
	}
	if (__atomic_exchange_n(&flusher, 1, __ATOMIC_SEQ_CST)) return;
	sigfillset(&all);
	pthread_sigmask(SIG_SETMASK, &all, NULL);
	pthread_attr_t attributes;
	pthread_t thread;
	pthread_attr_init(&attributes);
	pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
	pthread_attr_setstacksize(&attributes, 256 * 1024);
	/* Without a thread to be had, the values go out at the exit. */
	(void)pthread_create(&thread, &attributes, flush_by_time, NULL);
	pthread_attr_destroy(&attributes);
	pthread_sigmask(SIG_SETMASK, &mask, NULL);
}

/* A fork waits for the flusher to be out of the C library, whose locks the
 * child would find taken for ever. */
static void before_fork(void) {
	STORE_SEQ(paused, 1);
	quiesce();
}

static void after_fork_in_parent(void) { STORE_SEQ(paused, 0); }

/* A forked child has only the thread that forked: a flag another thread
 * held at that moment would stay held, and a store it was in the middle
 * of would stay odd. That store's fields are half replaced: the slot keeps
 * nothing to send (its snapshot drops to what was sent) rather than pass
 * them off as a whole hit; its next hit stores a whole one. A whole
 * snapshot still waiting is still sent. */
static void after_fork(void) {
	for (int at = 0; at < LOAD(used_count) && at < PROBE_SLOTS; at++) {
		struct slot *slot = LOAD(used_slots[at]);
		if (slot == NULL) continue;
		STORE(slot->writing, 0);
		STORE(slot->sending, 0);
		const unsigned version = LOAD(slot->version);
		if (version & 1) {
			STORE(slot->snapshot, LOAD(slot->sent));
			STORE(slot->version, version + 1);
		}
	}
	STORE_SEQ(flusher, 0);
	STORE_SEQ(flushing, 0);
	STORE_SEQ(paused, 0);
}

__attribute__((constructor)) static void start(void) {
	setvbuf(stdout, NULL, _IONBF, 0);
	setvbuf(stderr, NULL, _IONBF, 0);
	real_write = (writer)dlsym(RTLD_NEXT, "write");
	find_constants();
	pthread_sigmask(SIG_SETMASK, NULL, &mask_at_start);
	pthread_atfork(before_fork, after_fork_in_parent, after_fork);
}

/* A hit while it sends (a signal handler, another thread still running) is
 * sent by a further pass; a few at most, so it always ends. */
__attribute__((destructor)) static void finish(void) {
	STORE_SEQ(closing, 1);
	quiesce();
	for (int pass = 0; pass < 3 && flush(1) > 0; pass++) {
	}
}

/* ---- What the program calls ------------------------------------------ */

static void put(const struct value *value) {
	if (__atomis_looking) return;
	const int number = errno;
	struct slot *slot = slot_of(value->id);
	if (slot == NULL) {
		/* A full table leaves only the run-wide bound. */
		if (spend()) send(value, 1);
	} else {
		const int hits = __atomic_add_fetch(&slot->hits, 1, __ATOMIC_RELAXED);
		/* Every hit is stored, and its first ones are sent as they happen.
		 * What is sent is the slot's latest: this hit's own, unless another
		 * thread's newer one came in between. */
		const int now = hits <= MAX_HITS_PER_PROBE && spend();
		store(slot, hits, value);
		if (now) drain(slot, 0);
		else wake_flusher();
	}
	errno = number;
}

#define SITE_VALUE .id = id, .name = name, .type = type, .type_length = type_length, \
	.line = line, .col = col, .size = size, .align = align, .bits = bits

void __atomis_put_signed(__ATOMIS_SITE, long long value) {
	put(&(struct value){SITE_VALUE, .kind = SIGNED, .number = (uint64_t)value});
}

void __atomis_put_unsigned(__ATOMIS_SITE, unsigned long long value) {
	put(&(struct value){SITE_VALUE, .kind = UNSIGNED, .number = value});
}

void __atomis_put_double(__ATOMIS_SITE, double value) {
	struct value one = {SITE_VALUE, .kind = DOUBLE};
	__builtin_memcpy(&one.number, &value, sizeof value);
	put(&one);
}

void __atomis_put_text(__ATOMIS_SITE, const char *text, __atomis_size length, int cut) {
	put(&(struct value){SITE_VALUE, .kind = TEXT, .text = text, .length = length, .cut = cut});
}

void __atomis_put_pointer(__ATOMIS_SITE, const void *value) {
	char text[32];
	const int length = __atomis_text_pointer(text, value);
	put(&(struct value){SITE_VALUE, .kind = TEXT, .text = text, .length = (size_t)length});
}

void __atomis_put_other(__ATOMIS_SITE, ...) {
	static const char text[] = "<no preview>";
	put(&(struct value){SITE_VALUE, .kind = TEXT, .text = text, .length = sizeof text - 1});
}

/* `"text"`, `NULL` or the address. */
static int quoted(char *out, const void *value, int *cut) {
	if (value == NULL) return append(out, 0, "NULL");
	const int number = errno;
	const int length = __atomis_text_string(out + 1, value, cut);
	errno = number;
	if (length < 0) return __atomis_text_pointer(out, value);
	out[0] = '"';
	return append(out, (size_t)length + 1, "\"");
}

void __atomis_put_string(__ATOMIS_SITE, const void *value) {
	char text[__ATOMIS_PREVIEW_ROOM];
	int cut = 0;
	const int length = quoted(text, value, &cut);
	put(&(struct value){SITE_VALUE, .kind = TEXT, .text = text, .length = (size_t)length, .cut = cut});
}

void __atomis_put_chars(__ATOMIS_SITE, const void *value) {
	char text[__ATOMIS_PREVIEW_ROOM];
	const char *chars = value;
	size_t length = 0;
	while (length < (size_t)size && chars[length] != '\0' && length < MAX_STRING + 1) length++;
	const size_t end = __atomis_text_end(chars, length, MAX_STRING);
	text[0] = '"';
	for (size_t at = 0; at < end; at++) text[at + 1] = chars[at];
	text[end + 1] = '"';
	put(&(struct value){SITE_VALUE, .kind = TEXT, .text = text, .length = end + 2, .cut = end < length});
}

void __atomis_put_array(__ATOMIS_SITE, const volatile void *items, int kind, int item_size) {
	if (kind == 0) {
		__atomis_put_other(id, line, col, name, type, type_length, size, align, bits);
		return;
	}
	char text[__ATOMIS_PREVIEW_ROOM];
	int cut = 0;
	const int length = __atomis_text_array(text, items, kind, item_size, size, &cut);
	put(&(struct value){SITE_VALUE, .kind = TEXT, .text = text, .length = (size_t)length, .cut = cut});
}

/* ---- Prints and their markers ---------------------------------------- */

static FILE *stream_of(int fd) { return fd == 1 ? stdout : stderr; }

void __atomis_hold(int fd) { flockfile(stream_of(fd)); }
void __atomis_release(int fd) { funlockfile(stream_of(fd)); }

void __atomis_mark(int fd, int file_id, int line, int col, int loop_line, int loop_col,
                   const char *variable, const char *value) {
	const int number = errno;
	if (variable == NULL)
		fprintf(stream_of(fd), "\x1e" "ATOMIS_LOG:%d:%d:%d\x1f", file_id, line, col);
	else
		fprintf(stream_of(fd), "\x1e" "ATOMIS_LOG:%d:%d:%d:%d:%d:%s:%s\x1f", file_id, line, col,
		        loop_line, loop_col, variable, value);
	errno = number;
}

void __atomis_log(int fd, int file_id, int line, int col) {
	__atomis_mark(fd, file_id, line, col, 0, 0, NULL, NULL);
}

void __atomis_loop_signed(__ATOMIS_LOOP, long long value) {
	char text[32];
	__atomis_text_signed(text, value);
	__atomis_mark(fd, file_id, line, col, loop_line, loop_col, variable, text);
}

void __atomis_loop_unsigned(__ATOMIS_LOOP, unsigned long long value) {
	char text[32];
	__atomis_text_unsigned(text, value);
	__atomis_mark(fd, file_id, line, col, loop_line, loop_col, variable, text);
}

void __atomis_loop_double(__ATOMIS_LOOP, double value) {
	char text[48];
	__atomis_text_double(text, value);
	__atomis_mark(fd, file_id, line, col, loop_line, loop_col, variable, text);
}

void __atomis_loop_string(__ATOMIS_LOOP, const void *value) {
	char text[__ATOMIS_PREVIEW_ROOM];
	int cut = 0;
	quoted(text, value, &cut);
	__atomis_mark(fd, file_id, line, col, loop_line, loop_col, variable, text);
}

void __atomis_loop_pointer(__ATOMIS_LOOP, const void *value) {
	char text[32];
	__atomis_text_pointer(text, value);
	__atomis_mark(fd, file_id, line, col, loop_line, loop_col, variable, text);
}

void __atomis_loop_other(__ATOMIS_LOOP, ...) {
	__atomis_mark(fd, file_id, line, col, loop_line, loop_col, variable, "?");
}

int __atomis_printf_held(const char *format, ...) {
	flockfile(stdout);
	va_list args;
	va_start(args, format);
	const int written = vfprintf(stdout, format, args);
	va_end(args);
	return written;
}

int __atomis_puts_held(const char *text) {
	flockfile(stdout);
	return fprintf(stdout, "%s\n", text);
}

int __atomis_fprintf_held(void *stream, const char *format, ...) {
	flockfile((FILE *)stream);
	va_list args;
	va_start(args, format);
	const int written = vfprintf((FILE *)stream, format, args);
	va_end(args);
	return written;
}
