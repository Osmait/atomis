// Atomis session runtime for C++. Injected with `-include` when compiling
// the generated mirror. The template probe streams any value with an
// `operator<<` (detected via a C++20 requires-expression) and reports the
// readable type name extracted from __PRETTY_FUNCTION__.
#pragma once

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <iostream>
#include <pthread.h>
#include <sstream>
#include <string>
#include <string_view>
#include <thread>
#include <type_traits>
#include <unistd.h>

namespace __atomis {

constexpr std::size_t max_preview = 512;

struct Unbuffer {
	Unbuffer() {
		std::setvbuf(stdout, nullptr, _IONBF, 0);
		std::setvbuf(stderr, nullptr, _IONBF, 0);
	}
};
inline Unbuffer unbuffer_streams{};

template <class T> constexpr std::string_view type_name() {
	std::string_view pretty = __PRETTY_FUNCTION__;
	const auto start = pretty.find("T = ") + 4;
	return pretty.substr(start, pretty.find_first_of(";]", start) - start);
}

inline void json_escape(std::string &out, std::string_view in) {
	for (const char raw : in) {
		const auto ch = static_cast<unsigned char>(raw);
		switch (ch) {
		case '"': out += "\\\""; break;
		case '\\': out += "\\\\"; break;
		case '\n': out += "\\n"; break;
		case '\r': out += "\\r"; break;
		case '\t': out += "\\t"; break;
		default:
			if (ch < 0x20) {
				char buffer[8];
				std::snprintf(buffer, sizeof buffer, "\\u%04x", ch);
				out += buffer;
			} else out += static_cast<char>(ch);
		}
	}
}

// A probe in a hot loop must not send every hit: that was a record (a
// write, server work) per iteration, and the server cut the run off. Each
// probe sends its first hits as they happen; past those it keeps only its
// latest value (formatted, so bounded), sent at most every flush_interval
// while the program hits probes and once more when the program exits
// (`exit` or a return from main: a destructor function runs after the
// program's static destructors and atexit handlers), so the editor ends on
// the last value with the true hit count. max_records bounds what a run
// sends while it runs (a program with very many probes); the exit flush is
// one per probe. `_exit`, a crash or a signal lose what is still waiting,
// and a forked child that exits normally sends its parent's waiting values
// again.
constexpr int max_hits_per_probe = 100;
constexpr int max_records = 10000;
constexpr std::size_t probe_slots = 4096;
constexpr std::chrono::nanoseconds flush_interval = std::chrono::milliseconds(100);

// One probe site. Each site passes its own string literal, so the
// literal's address names it: a lock-free table (atomics only, safe from
// threads and signal handlers alike) finds the slot without reading the
// string. Inline, so every translation unit shares one table.
//
// Its latest hit is a snapshot under a seqlock: `version` is odd while a
// hit stores it, even when it is whole, and every field of it is read and
// written with atomic operations, so a reader that copies it while a hit
// stores it gets a torn copy it throws away, never a data race.
constexpr std::size_t preview_words = (max_preview + 4 + 7) / 8;
struct slot {
	std::atomic<const char *> id{nullptr};
	std::atomic<int> hits{0};
	// Held by the hit storing the snapshot: one at a time, and each waits
	// its turn (the store is a short copy, no I/O), so no hit's value is
	// lost to another's.
	std::atomic_flag writing;
	// Held by the one sender of this slot's records. Nobody waits for it:
	// a hit that finds it taken leaves its value in the snapshot, and the
	// holder looks again after letting go. One sender at a time, and only
	// newer hits than the last one sent: the slot's records leave in hit
	// order, with the write itself outside of anything a hit waits for.
	std::atomic_flag sending;
	std::atomic<unsigned> version{0};
	// The hit stored in the snapshot (0: none yet), the same number
	// published once the snapshot is whole, and the highest hit sent.
	std::atomic<int> hit{0}, snapshot{0}, sent{0};
	std::atomic<int> line{0}, col{0}, size{0}, align{0}, bits{0};
	std::atomic<bool> truncated{false};
	std::atomic<const char *> name{nullptr}, type{nullptr};
	std::atomic<std::size_t> type_length{0}, length{0};
	std::atomic<std::uint64_t> preview[preview_words] = {};
};
// Constant-initialized: a probe hit by a static initializer in another
// translation unit, before main, finds the table ready.
inline constinit slot slots[probe_slots];
inline std::atomic<int> records{0};
// steady_clock nanoseconds at which the next periodic flush is due.
inline std::atomic<long long> next_flush{0};
// The slot this thread is storing a snapshot of: a signal handler that
// interrupts that store and hits the same probe must not wait for it (it
// would wait forever), and its value is dropped.
inline thread_local slot *storing = nullptr;

// A forked child has only the thread that forked: a flag another thread
// held at that moment would stay held, and a store it was in the middle of
// would stay odd. That store's fields are half replaced: the slot keeps
// nothing to send (its snapshot drops to what was sent) rather than pass
// them off as a whole hit; its next hit stores a whole one. A whole
// snapshot still waiting is still sent.
inline void after_fork() {
	for (slot &site : slots) {
		site.writing.clear(std::memory_order_relaxed);
		site.sending.clear(std::memory_order_relaxed);
		const unsigned version = site.version.load(std::memory_order_relaxed);
		if (version & 1) {
			site.snapshot.store(site.sent.load(std::memory_order_relaxed),
			                    std::memory_order_relaxed);
			site.version.store(version + 1, std::memory_order_relaxed);
		}
	}
}
struct WatchForks {
	WatchForks() { pthread_atfork(nullptr, nullptr, after_fork); }
};
inline WatchForks watch_forks{};

inline void relax(unsigned spin) {
	if (spin % 64 == 63) {
		std::this_thread::yield();
		return;
	}
#if defined(__x86_64__) || defined(__i386__)
	__builtin_ia32_pause();
#elif defined(__aarch64__)
	__asm__ __volatile__("yield");
#endif
}

inline slot *slot_of(const char *id) {
	const auto start = static_cast<std::size_t>(
	    (static_cast<unsigned long long>(reinterpret_cast<std::uintptr_t>(id)) *
	     0x9E3779B97F4A7C15ull) >> 52);
	for (std::size_t step = 0; step < probe_slots; ++step) {
		slot &site = slots[(start + step) & (probe_slots - 1)];
		const char *owner = site.id.load(std::memory_order_acquire);
		if (owner == nullptr) {
			const char *expected = nullptr;
			owner = site.id.compare_exchange_strong(expected, id,
			                                        std::memory_order_acq_rel)
			            ? id
			            : expected;
		}
		if (owner == id) return &site;
	}
	return nullptr;
}

// Whether one more record fits the run's budget.
inline bool spend() {
	return records.load(std::memory_order_relaxed) < max_records &&
	       records.fetch_add(1, std::memory_order_relaxed) < max_records;
}

inline void send(const char *id, int line, int col, const char *name,
                 std::string_view type, std::string_view preview,
                 bool truncated, int size, int align, int bits, int hits) {
	// Threads probing at once share the counter.
	static std::atomic<int> sequence{0};
	std::string record = "{\"protocolVersion\":1,\"kind\":\"probe_value\","
	                     "\"probeId\":\"";
	record += id;
	record += "\",\"name\":\"";
	record += name;
	record += "\",\"line\":" + std::to_string(line);
	record += ",\"column\":" + std::to_string(col);
	record += ",\"typeName\":\"";
	json_escape(record, type);
	record += "\",\"preview\":\"";
	json_escape(record, preview);
	if (size > 0) {
		record += "\",\"sizeBytes\":" + std::to_string(size);
		record += ",\"alignBytes\":" + std::to_string(align);
		if (bits > 0) record += ",\"bits\":" + std::to_string(bits);
		record += ",\"truncated\":";
	} else record += "\",\"truncated\":";
	record += truncated ? "true" : "false";
	record += ",\"hits\":" + std::to_string(hits);
	const int number = sequence.fetch_add(1, std::memory_order_relaxed);
	record += ",\"sequence\":" + std::to_string(number) + "}\n";
	const auto written = write(3, record.data(), record.size());
	(void)written;
}

// Stores a hit as the slot's snapshot, unless a newer one is stored. A hit
// that finds another storing waits for it; once a newer hit is stored it
// has nothing left to do.
inline void store(slot &site, int hits, int line, int col, const char *name,
                  std::string_view type, std::string_view preview,
                  bool truncated, int size, int align, int bits) {
	for (unsigned spin = 0; site.writing.test_and_set(std::memory_order_acquire);) {
		if (storing == &site) return;
		if (site.snapshot.load(std::memory_order_relaxed) >= hits) return;
		// A bound, not a wait for ever: a store takes microseconds.
		if (++spin == (1u << 20)) return;
		relax(spin);
	}
	slot *const outer = storing;
	storing = &site;
	if (hits > site.hit.load(std::memory_order_relaxed)) {
		std::uint64_t words[preview_words] = {};
		const std::size_t length = std::min(preview.size(), sizeof words);
		std::memcpy(words, preview.data(), length);
		const unsigned version = site.version.load(std::memory_order_relaxed);
		site.version.store(version + 1, std::memory_order_relaxed);
		std::atomic_thread_fence(std::memory_order_release);
		site.hit.store(hits, std::memory_order_relaxed);
		site.line.store(line, std::memory_order_relaxed);
		site.col.store(col, std::memory_order_relaxed);
		site.name.store(name, std::memory_order_relaxed);
		site.type.store(type.data(), std::memory_order_relaxed);
		site.type_length.store(type.size(), std::memory_order_relaxed);
		site.size.store(size, std::memory_order_relaxed);
		site.align.store(align, std::memory_order_relaxed);
		site.bits.store(bits, std::memory_order_relaxed);
		site.truncated.store(truncated, std::memory_order_relaxed);
		site.length.store(length, std::memory_order_relaxed);
		for (std::size_t i = 0; i < (length + 7) / 8; ++i)
			site.preview[i].store(words[i], std::memory_order_relaxed);
		site.version.store(version + 2, std::memory_order_release);
		// Published once whole; seq_cst, for the hand-off in drain().
		site.snapshot.store(hits, std::memory_order_seq_cst);
	}
	storing = outer;
	site.writing.clear(std::memory_order_release);
}

// Sends the slot's snapshot while it is newer than the last record sent,
// if this thread can be the slot's sender: see `sending`. The first record
// is paid for by the caller (or is the exit flush's); any further one, a
// hit another thread stored meanwhile, comes out of the run's budget. The
// flag is let go before looking again, and both are seq_cst, as is the
// snapshot's publication: a hit that stored a newer snapshot and then found
// the flag taken is seen by that second look.
inline void drain(slot &site, bool final) {
	for (int round = 0; round < 8; ++round) {
		if (site.snapshot.load(std::memory_order_seq_cst) <=
		    site.sent.load(std::memory_order_relaxed))
			return;
		if (site.sending.test_and_set(std::memory_order_seq_cst)) return;
		// Let go however the round ends: a record that cannot be built
		// (bad_alloc) must not keep every later hit of the slot unsent.
		struct Release {
			std::atomic_flag &flag;
			~Release() { flag.clear(std::memory_order_seq_cst); }
		} release{site.sending};
		for (unsigned attempt = 0; attempt < 1024; ++attempt) {
			const unsigned version = site.version.load(std::memory_order_acquire);
			if (version & 1) {
				relax(attempt);
				continue;
			}
			const int hit = site.hit.load(std::memory_order_relaxed);
			const int line = site.line.load(std::memory_order_relaxed);
			const int col = site.col.load(std::memory_order_relaxed);
			const char *name = site.name.load(std::memory_order_relaxed);
			const char *type = site.type.load(std::memory_order_relaxed);
			const std::size_t type_length = site.type_length.load(std::memory_order_relaxed);
			const int size = site.size.load(std::memory_order_relaxed);
			const int align = site.align.load(std::memory_order_relaxed);
			const int bits = site.bits.load(std::memory_order_relaxed);
			const bool truncated = site.truncated.load(std::memory_order_relaxed);
			const std::size_t length = site.length.load(std::memory_order_relaxed);
			std::uint64_t words[preview_words];
			for (std::size_t i = 0; i < preview_words; ++i)
				words[i] = site.preview[i].load(std::memory_order_relaxed);
			std::atomic_thread_fence(std::memory_order_acquire);
			if (site.version.load(std::memory_order_relaxed) != version) continue;
			if (hit > site.sent.load(std::memory_order_relaxed) &&
			    (round == 0 || final || spend())) {
				char preview[sizeof words];
				std::memcpy(preview, words, sizeof preview);
				site.sent.store(hit, std::memory_order_relaxed);
				send(site.id.load(std::memory_order_relaxed), line, col, name,
				     std::string_view(type, type_length),
				     std::string_view(preview, std::min(length, sizeof preview)),
				     truncated, size, align, bits, hit);
			}
			break;
		}
	}
}

// Sends the latest value of every probe that has one waiting: within the
// run's budget while the program runs, all of them at exit. A hit while it
// sends (a signal handler, another thread) is sent by a further pass at
// exit; a few at most, so it always ends.
inline void flush(bool final) {
	for (int pass = 0; pass < (final ? 3 : 1); ++pass) {
		bool sent_any = false;
		for (slot &site : slots) {
			if (site.snapshot.load(std::memory_order_seq_cst) <=
			    site.sent.load(std::memory_order_relaxed))
				continue;
			if (!final && !spend()) return;
			drain(site, final);
			sent_any = true;
		}
		if (!sent_any) return;
	}
}

inline void emit(const char *id, int line, int col, const char *name,
                 std::string_view type, std::string_view preview,
                 bool truncated, int size, int align, int bits) {
	slot *site = slot_of(id);
	// A full table leaves only the run-wide bound.
	if (site == nullptr) {
		if (spend()) send(id, line, col, name, type, preview, truncated, size, align, bits, 1);
		return;
	}
	const int hits = site->hits.fetch_add(1, std::memory_order_relaxed) + 1;
	// Every hit is stored, and its first ones are sent as they happen; past
	// those, with the others at most every flush_interval. What is sent is
	// the slot's latest: this hit's own, unless another thread's newer one
	// came in between.
	const bool now = hits <= max_hits_per_probe && spend();
	store(*site, hits, line, col, name, type, preview, truncated, size, align, bits);
	if (now) {
		drain(*site, false);
		return;
	}
	const long long clock = std::chrono::steady_clock::now().time_since_epoch().count();
	long long due = next_flush.load(std::memory_order_relaxed);
	// One thread wins each tick; the others go on.
	if (clock >= due && next_flush.compare_exchange_strong(
	                        due, clock + flush_interval.count(), std::memory_order_relaxed))
		flush(false);
}

// Every translation unit has one; the first to run sends it all.
[[maybe_unused]] __attribute__((destructor)) static void flush_at_exit() {
	flush(true);
}

// Keeps the first 2 * max_preview characters and refuses the rest: now
// that every hit is formatted, a container streamed whole would be built in
// full on each one to keep 512 bytes of it. Twice the preview, so the cut
// is still seen (and marked) below. A refused write sets badbit, so the
// rest of the value's operator<< calls return at once.
class bounded_buffer : public std::streambuf {
public:
	bounded_buffer() { setp(data, data + sizeof data); }
	std::string text() const { return std::string(pbase(), pptr()); }

protected:
	int_type overflow(int_type) override { return traits_type::eof(); }

private:
	char data[2 * max_preview];
};

template <class T>
constexpr bool is_char_array =
    std::extent_v<T> > 0 && std::rank_v<T> == 1 &&
    // A volatile array cannot be read through `const char *`; it keeps
    // the general path.
    !std::is_volatile_v<std::remove_extent_t<T>> &&
    (std::is_same_v<std::remove_cv_t<std::remove_extent_t<T>>, char> ||
     std::is_same_v<std::remove_cv_t<std::remove_extent_t<T>>, signed char> ||
     std::is_same_v<std::remove_cv_t<std::remove_extent_t<T>>, unsigned char>);

/* Text behind a pointer of the program. A `char *` may be a good value and
 * still not be readable: one past the end of its array, freed, or with no
 * NUL after it. So the kernel copies the bytes: where a read of our own
 * would end the program with a signal it answers an error, and a checker
 * (ASan, TSan) sees no access that the program did not make. The copy goes
 * by pieces that never cross a page: one that cannot be read must not hide
 * a text that ends before it. The system's names are taken through labels,
 * so the program may still have its own. */
#if defined(__APPLE__)
extern "C" int __atomis_vm_read(unsigned task, unsigned long long from, unsigned long long size,
	unsigned long long to, unsigned long long *copied) __asm__("_mach_vm_read_overwrite");
extern "C" unsigned __atomis_own_task __asm__("_mach_task_self_");
extern "C" int *__atomis_errno(void) __asm__("___error");
inline bool copy(char *to, __UINTPTR_TYPE__ from, __SIZE_TYPE__ size) {
	unsigned long long copied = 0;
	return __atomis_vm_read(__atomis_own_task, from, size, (__UINTPTR_TYPE__)to, &copied) == 0 &&
	       copied == size;
}
#elif defined(__linux__)
struct __atomis_span { void *base; __SIZE_TYPE__ size; };
extern "C" long __atomis_vm_read(int pid, const struct __atomis_span *to, unsigned long to_count,
	const struct __atomis_span *from, unsigned long from_count, unsigned long flags)
	__asm__("process_vm_readv");
extern "C" long __atomis_syscall(long number, ...) __asm__("syscall");
extern "C" int *__atomis_errno(void) __asm__("__errno_location");
inline bool copy(char *to, __UINTPTR_TYPE__ from, __SIZE_TYPE__ size) {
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
inline bool text(char *to, const void *from) {
	const __UINTPTR_TYPE__ start = (__UINTPTR_TYPE__)from;
	const int number = *__atomis_errno();
	unsigned used = 0;
	bool ended = 0;
	while (used < __ATOMIS_MAX_TEXT && !ended) {
		unsigned piece = 4096 - (unsigned)((start + used) & 4095);
		if (piece > __ATOMIS_MAX_TEXT - used) piece = __ATOMIS_MAX_TEXT - used;
		if (!copy(to + used, start + used, piece)) {
			*__atomis_errno() = number;
			return 0;
		}
		ended = memchr(to + used, 0, piece) != nullptr;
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

template <class T>
constexpr bool is_char_pointer =
    std::is_pointer_v<T> &&
    !std::is_volatile_v<std::remove_pointer_t<T>> &&
    (std::is_same_v<std::remove_cv_t<std::remove_pointer_t<T>>, char> ||
     std::is_same_v<std::remove_cv_t<std::remove_pointer_t<T>>, signed char> ||
     std::is_same_v<std::remove_cv_t<std::remove_pointer_t<T>>, unsigned char>);

// What a smart pointer streams is the pointer it holds.
template <class T>
constexpr bool holds_pointer = requires(const T &value) {
	requires std::is_object_v<std::remove_pointer_t<decltype(value.get())>>;
	requires std::is_pointer_v<decltype(value.get())>;
	typename T::element_type;
};

// A pointer is shown as its text or its address, and never streamed: `<<`
// reads a `char *` to its NUL, takes the characters out of a `streambuf *`
// for the program to miss, and one of the program's own may follow a
// pointer that the program knows not to follow yet.
template <class T> void show_pointer(std::ostream &out, T value) {
	char text_of[__ATOMIS_MAX_TEXT + 1];
	if constexpr (is_char_pointer<T>) {
		if (value == nullptr) {
			out << "nullptr";
			return;
		}
		if (text(text_of, value)) {
			out << text_of;
			return;
		}
	}
	out << const_cast<const void *>(static_cast<const volatile void *>(value));
}

template <class T> std::string preview_of(const T &value, bool &truncated) {
	bounded_buffer buffer;
	std::ostream out(&buffer);
	// Chars stream as digits (+value promotes) so the editor can re-format
	// them as hex/bin; bool keeps its 1/0 rendering via the generic branch.
	if constexpr (std::is_integral_v<T> && !std::is_same_v<T, bool>)
		out << +value;
	// A char array would decay to a C string, and nothing promises a NUL
	// inside it: its text stops at the first NUL or at its declared length.
	else if constexpr (is_char_array<T>) {
		const auto *chars = reinterpret_cast<const char *>(value);
		std::size_t length = 0;
		while (length < std::extent_v<T> && chars[length] != '\0') ++length;
		out.write(chars, static_cast<std::streamsize>(length));
	}
	else if constexpr (std::is_pointer_v<T> && std::is_object_v<std::remove_pointer_t<T>>)
		show_pointer(out, value);
	else if constexpr (requires(std::ostream &os) { os << value; }) {
		if constexpr (holds_pointer<T>) show_pointer(out, value.get());
		else out << value;
	} else out << "<no operator<<>";
	std::string text = buffer.text();
	if (text.size() > max_preview) {
		text.resize(max_preview);
		text += "…";
		truncated = true;
	}
	return text;
}

template <class T>
void probe(const char *id, int line, int col, const char *name, const T &value) {
	bool truncated = false;
	const std::string preview = preview_of(value, truncated);
	constexpr int bits =
	    (std::is_integral_v<T> || std::is_enum_v<T>) ? int(sizeof(T)) * 8 : 0;
	emit(id, line, col, name, type_name<T>(), preview, truncated,
	     int(sizeof(T)), int(alignof(T)), bits);
}

} // namespace __atomis

// What the instrumenter puts in a program is constexpr, and does nothing
// while the compiler evaluates it: a lambda is constexpr without saying so,
// and one with a value inside must still be good for a `constexpr`
// variable, a `static_assert` or the size of an array.
template <class T>
constexpr void __atomis_probe(const char *id, int line, int col,
                               const char *name, const T &value) {
	if (!__builtin_is_constant_evaluated())
		__atomis::probe(id, line, col, name, value);
}

namespace __atomis {

// Markers go through C stdio, which the constructor above unbuffers. After
// `std::ios::sync_with_stdio(false)` std::cout keeps its own buffer, so the
// text a marker follows would arrive after it; flushing first keeps the order
// in both modes (printf output is already out by then).
//
// The flush must add nothing the program did not do before: no exception
// (a stream with `exceptions(badbit)` whose sync fails keeps its badbit),
// and no recursion (a custom streambuf whose sync() calls printf, which
// is instrumented, would flush again from inside its own flush).
inline void flush_quietly(std::ostream &stream) {
	static thread_local bool flushing = false;
	if (flushing) return;
	flushing = true;
	try {
		stream.flush();
	} catch (...) {
	}
	flushing = false;
}

inline std::FILE *marker_stream(int fd) {
	if (fd == 1) {
		flush_quietly(std::cout);
		return stdout;
	}
	flush_quietly(std::cerr);
	return stderr;
}

inline void write_marker(std::FILE *stream, int file_id, int line, int col) {
	std::fprintf(stream, "\x1e" "ATOMIS_LOG:%d:%d:%d\x1f", file_id, line, col);
}

inline void write_loop_marker(std::FILE *stream, int file_id, int line,
                              int col, int loop_line, int loop_col,
                              const char *variable, const std::string &preview) {
	std::fprintf(stream, "\x1e" "ATOMIS_LOG:%d:%d:%d:%d:%d:%s:%s\x1f", file_id,
	             line, col, loop_line, loop_col, variable, preview.c_str());
}

template <class T>
void log_loop(int fd, int file_id, int line, int col, int loop_line,
              int loop_col, const char *variable, const T &value) {
	bool truncated = false;
	const std::string preview = preview_of(value, truncated);
	write_loop_marker(marker_stream(fd), file_id, line, col, loop_line, loop_col,
	                  variable, preview);
}

} // namespace __atomis

constexpr void __atomis_log(int fd, int file_id, int line, int col) {
	if (!__builtin_is_constant_evaluated())
		__atomis::write_marker(__atomis::marker_stream(fd), file_id, line, col);
}

template <class T>
constexpr void __atomis_log_loop(int fd, int file_id, int line, int col,
                                  int loop_line, int loop_col,
                                  const char *variable, const T &value) {
	if (!__builtin_is_constant_evaluated())
		__atomis::log_loop(fd, file_id, line, col, loop_line, loop_col, variable,
		                   value);
}

// Prints a thread may share with others. An instrumented statement that is
// exactly `printf(…)`, `puts(…)` or `fprintf(stdout|stderr, …)` becomes
// `__atomis_printf_held(…), __atomis_log_held(…)`: the print takes the
// stream's lock and returns still holding it, and the marker is written
// under the same lock before it is released, so another thread's line can
// never land between a line and its marker. The FILE lock is recursive, so
// the print itself and the marker take it again freely. Arguments are all
// evaluated before the call; only the loop variable a loop marker reads (and
// previews) runs between the two, as it did before.
//
// Nothing of the program's runs while the lock is held: a custom
// std::cout/cerr buffer's sync() is flushed before the lock is taken (the
// marker flushed it before; another thread it waits for may need the
// stream), and a loop value whose preview may run the program's own
// operator<< gives the lock up before it is previewed (see
// __atomis_log_loop_held).
//
// `std::cout << …` keeps the plain marker: the stream writes each `<<` on
// its own, so its lines interleave between threads with or without one.
namespace __atomis {
inline std::FILE *hold(std::FILE *stream) {
	flush_quietly(stream == stderr ? std::cerr : std::cout);
	flockfile(stream);
	return stream;
}
} // namespace __atomis

__attribute__((format(printf, 1, 2))) inline int
__atomis_printf_held(const char *format, ...) {
	__atomis::hold(stdout);
	va_list args;
	va_start(args, format);
	const int written = std::vprintf(format, args);
	va_end(args);
	return written;
}

inline int __atomis_puts_held(const char *text) {
	__atomis::hold(stdout);
	return std::puts(text);
}

__attribute__((format(printf, 2, 3))) inline int
__atomis_fprintf_held(std::FILE *stream, const char *format, ...) {
	__atomis::hold(stream);
	va_list args;
	va_start(args, format);
	const int written = std::vfprintf(stream, format, args);
	va_end(args);
	return written;
}

namespace __atomis {

// Releases the lock a held print took, even when the marker throws
// (bad_alloc): a stream left locked would stop every other thread.
struct HeldStream {
	int fd;
	~HeldStream() { funlockfile(fd == 1 ? stdout : stderr); }
};

// A value whose preview runs only the standard library's formatting:
// numbers, characters, text. Anything else (a class, an enum, a pointer)
// may reach an operator<< of the program's own.
template <class T>
constexpr bool std_preview =
    std::is_arithmetic_v<T> || is_char_array<T> ||
    std::is_same_v<std::decay_t<T>, char *> ||
    std::is_same_v<std::decay_t<T>, const char *> ||
    std::is_same_v<T, std::string> || std::is_same_v<T, std::string_view>;

} // namespace __atomis

inline void __atomis_log_held(int fd, int file_id, int line, int col) {
	const __atomis::HeldStream held{fd};
	__atomis::write_marker(fd == 1 ? stdout : stderr, file_id, line, col);
}

// The program's own operator<< must not run under the lock: it could wait
// for another thread that is waiting for the stream. Such a value gives the
// lock up first and is marked as before, after the print; only its line may
// then be split from its marker by another thread's.
template <class T>
void __atomis_log_loop_held(int fd, int file_id, int line, int col,
                             int loop_line, int loop_col,
                             const char *variable, const T &value) {
	std::FILE *const stream = fd == 1 ? stdout : stderr;
	if constexpr (!__atomis::std_preview<T>) {
		funlockfile(stream);
		__atomis_log_loop(fd, file_id, line, col, loop_line, loop_col, variable,
		                  value);
	} else {
		const __atomis::HeldStream held{fd};
		bool truncated = false;
		const std::string preview = __atomis::preview_of(value, truncated);
		__atomis::write_loop_marker(stream, file_id, line, col, loop_line,
		                            loop_col, variable, preview);
	}
}
