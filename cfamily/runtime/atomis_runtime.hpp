// Atomis session runtime for C++. Injected with `-include` when compiling
// the generated mirror. The template probe streams any value with an
// `operator<<` (detected via a C++20 requires-expression) and reports the
// readable type name extracted from __PRETTY_FUNCTION__.
#pragma once

#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <iostream>
#include <sstream>
#include <string>
#include <string_view>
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
struct slot {
	std::atomic<const char *> id{nullptr};
	std::atomic<int> hits{0};
	// Held by whoever writes or sends the waiting hit below. Never waited
	// on: a thread (or a signal handler) that finds it taken leaves the
	// value that is being stored.
	std::atomic_flag busy;
	std::atomic<bool> pending{false};
	int line = 0, col = 0, size = 0, align = 0, bits = 0;
	bool truncated = false;
	const char *name = nullptr;
	std::string_view type;
	std::size_t length = 0;
	char preview[max_preview + 4] = {};
};
// Constant-initialized: a probe hit by a static initializer in another
// translation unit, before main, finds the table ready.
inline constinit slot slots[probe_slots];
inline std::atomic<int> records{0};
// steady_clock nanoseconds at which the next periodic flush is due.
inline std::atomic<long long> next_flush{0};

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

// Sends the slot's waiting hit; the caller holds `busy`.
inline void send_pending(slot &site) {
	site.pending.store(false, std::memory_order_relaxed);
	send(site.id.load(std::memory_order_relaxed), site.line, site.col,
	     site.name, site.type, std::string_view(site.preview, site.length),
	     site.truncated, site.size, site.align, site.bits,
	     site.hits.load(std::memory_order_relaxed));
}

// Sends the latest value of every probe that has one waiting: within the
// run's budget while the program runs, all of them at exit.
inline void flush(bool final) {
	for (slot &site : slots) {
		if (!site.pending.load(std::memory_order_acquire)) continue;
		if (!final && !spend()) return;
		if (site.busy.test_and_set(std::memory_order_acquire)) continue;
		if (site.pending.load(std::memory_order_relaxed)) send_pending(site);
		site.busy.clear(std::memory_order_release);
	}
}

inline void emit(const char *id, int line, int col, const char *name,
                 std::string_view type, std::string_view preview,
                 bool truncated, int size, int align, int bits) {
	slot *site = slot_of(id);
	// (A full table leaves only the run-wide bound.)
	const int hits = site ? site->hits.fetch_add(1, std::memory_order_relaxed) + 1 : 1;
	if ((hits <= max_hits_per_probe || site == nullptr) && spend()) {
		send(id, line, col, name, type, preview, truncated, size, align, bits, hits);
		return;
	}
	if (site == nullptr || site->busy.test_and_set(std::memory_order_acquire)) return;
	site->line = line;
	site->col = col;
	site->name = name;
	site->type = type;
	site->size = size;
	site->align = align;
	site->bits = bits;
	site->truncated = truncated;
	site->length = preview.copy(site->preview, sizeof site->preview);
	site->pending.store(true, std::memory_order_release);
	site->busy.clear(std::memory_order_release);
	const long long now = std::chrono::steady_clock::now().time_since_epoch().count();
	long long due = next_flush.load(std::memory_order_relaxed);
	// One thread wins each tick; the others go on.
	if (now >= due && next_flush.compare_exchange_strong(
	                      due, now + flush_interval.count(), std::memory_order_relaxed))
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
	else if constexpr (requires(std::ostream &os) { os << value; }) out << value;
	else out << "<no operator<<>";
	std::string text = buffer.text();
	if (text.size() > max_preview) {
		text.resize(max_preview);
		text += "…";
		truncated = true;
	}
	return text;
}

} // namespace __atomis

template <class T>
void __atomis_probe(const char *id, int line, int col, const char *name,
                     const T &value) {
	bool truncated = false;
	const std::string preview = __atomis::preview_of(value, truncated);
	constexpr int bits =
	    (std::is_integral_v<T> || std::is_enum_v<T>) ? int(sizeof(T)) * 8 : 0;
	__atomis::emit(id, line, col, name, __atomis::type_name<T>(), preview,
	                truncated, int(sizeof(T)), int(alignof(T)), bits);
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

} // namespace __atomis

inline void __atomis_log(int fd, int file_id, int line, int col) {
	std::fprintf(__atomis::marker_stream(fd), "\x1e" "ATOMIS_LOG:%d:%d:%d\x1f",
	             file_id, line, col);
}

template <class T>
void __atomis_log_loop(int fd, int file_id, int line, int col, int loop_line,
                        int loop_col, const char *variable, const T &value) {
	bool truncated = false;
	const std::string preview = __atomis::preview_of(value, truncated);
	std::fprintf(__atomis::marker_stream(fd),
	             "\x1e" "ATOMIS_LOG:%d:%d:%d:%d:%d:%s:%s\x1f", file_id, line,
	             col, loop_line, loop_col, variable, preview.c_str());
}
