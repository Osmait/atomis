// Atomis session runtime for C++. Injected with `-include` when compiling
// the generated mirror. The template probe streams any value with an
// `operator<<` (detected via a C++20 requires-expression) and reports the
// readable type name extracted from __PRETTY_FUNCTION__.
#pragma once

#include <atomic>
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

// A probe in a hot loop must stop costing the program anything once nobody
// will see it: the editor shows the first values of each probe, and the
// server keeps a bounded number per run. Past either bound a probe returns
// before formatting anything.
constexpr int max_hits_per_probe = 100;
constexpr int max_records = 10000;
constexpr std::size_t probe_slots = 4096;

// Whether this hit of probe `id` is still sent. Each probe site passes its
// own string literal, so the literal's address names the site: a lock-free
// table (atomics only, safe from threads and signal handlers alike) finds
// its counter without reading the string. Inline, so every translation
// unit shares one table and one run-wide count.
inline bool admit(const char *id) {
	static std::atomic<const char *> ids[probe_slots];
	static std::atomic<int> hits[probe_slots];
	static std::atomic<int> records{0};
	if (records.load(std::memory_order_relaxed) >= max_records) return false;
	const auto start = static_cast<std::size_t>(
	    (static_cast<unsigned long long>(reinterpret_cast<std::uintptr_t>(id)) *
	     0x9E3779B97F4A7C15ull) >> 52);
	for (std::size_t step = 0; step < probe_slots; ++step) {
		const std::size_t slot = (start + step) & (probe_slots - 1);
		const char *owner = ids[slot].load(std::memory_order_acquire);
		if (owner == nullptr) {
			const char *expected = nullptr;
			owner = ids[slot].compare_exchange_strong(expected, id,
			                                          std::memory_order_acq_rel)
			            ? id
			            : expected;
		}
		if (owner != id) continue;
		if (hits[slot].load(std::memory_order_relaxed) >= max_hits_per_probe ||
		    hits[slot].fetch_add(1, std::memory_order_relaxed) >= max_hits_per_probe)
			return false;
		break;
	}
	// (A full table leaves only the run-wide bound.)
	return records.fetch_add(1, std::memory_order_relaxed) < max_records;
}

inline void emit(const char *id, int line, int col, const char *name,
                 std::string_view type, std::string_view preview,
                 bool truncated, int size, int align, int bits) {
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
	const int number = sequence.fetch_add(1, std::memory_order_relaxed);
	record += ",\"sequence\":" + std::to_string(number) + "}\n";
	const auto written = write(3, record.data(), record.size());
	(void)written;
}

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
	std::ostringstream out;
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
	std::string text = out.str();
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
	if (!__atomis::admit(id)) return;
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
