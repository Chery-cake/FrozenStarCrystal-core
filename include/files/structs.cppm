module;

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#endif

export module files:structs;

import std.compat;

export namespace files {

#ifdef _WIN32
using file_handle = HANDLE;
inline constexpr file_handle invalid_handle = INVALID_HANDLE_VALUE;
#else
using file_handle = int;
inline constexpr file_handle invalid_handle = -1;
#endif

using blob = std::vector<std::byte>;
using path = std::filesystem::path;

struct error : std::runtime_error {
  std::error_code code;
  std::filesystem::path path;
  std::string_view op;

  error(std::error_code ec, std::filesystem::path p, std::string_view o)
      : std::runtime_error("error: " + ec.message() + " - file: " + p.string() +
                           " - operation: " + std::string(o)),
        code(ec), path(std::move(p)), op(o) {}

  error(std::string_view msg, std::filesystem::path p, std::string_view o)
      : std::runtime_error("error: " + std::string(msg) + " - file: " +
                           p.string() + " - operation: " + std::string(o)),
        code(std::make_error_code(std::errc::io_error)), path(std::move(p)),
        op(o) {}
};

enum class Sync : std::uint8_t {
  None,
  File,
  File_and_dir,
};

enum class IOPolicy : std::uint8_t {
  Buffered,
  Mapped,
  Auto,
};

enum class Location : std::uint8_t {
  Temp,       // OS temp dir (may be purged) — %TEMP%, $TMPDIR, /tmp
  Data,       // long-term user data — %LOCALAPPDATA%, $XDG_DATA_HOME,
              // ~/Library/Application Support
  Executable, // directory containing the running executable
  Absolute,   // absolute path, no pre defined location
};

inline std::span<const std::byte> as_span(std::string_view sv) noexcept {
  return {reinterpret_cast<const std::byte *>(sv.data()), sv.size()};
}
inline std::string_view as_sv(std::span<const std::byte> b) noexcept {
  return {reinterpret_cast<const char *>(b.data()), b.size()};
}
inline blob to_blob(std::span<const std::byte> b) {
  return {b.begin(), b.end()};
}
inline blob to_blob(std::string_view sv) { return to_blob(as_span(sv)); }

// ── result-inspection helpers ───────────────────────────────────────────
template <typename R>
inline constexpr bool is_expected_v = requires {
  typename std::remove_cvref_t<R>::value_type;
  typename std::remove_cvref_t<R>::error_type;
};

// Unwrap either a raw value or expected<value,error> into
// expected<value,error>.
template <typename T, typename R> std::expected<T, error> as_expected(R &&r) {
  if constexpr (is_expected_v<R>) {
    return std::forward<R>(r);
  } else {
    return std::expected<T, error>{std::forward<R>(r)};
  }
}

template <typename R> consteval auto result_value_impl() {
  if constexpr (is_expected_v<R>) {
    return std::type_identity<typename std::remove_cvref_t<R>::value_type>{};
  } else {
    return std::type_identity<std::remove_cvref_t<R>>{};
  }
}

template <typename R>
using result_value_t = typename decltype(result_value_impl<R>())::type;

// Unwrap a codec result AND stamp the caller's path onto any error.
// Preserves the codec-supplied `op`; if the codec left it empty, falls
// back to the caller-supplied op string.
template <typename T, typename R>
std::expected<T, error> at_path(R &&r, const path &p,
                                std::string_view op = {}) {
  auto result = as_expected<T>(std::forward<R>(r));
  if (!result) {
    auto &e = result.error();
    return std::unexpected{error{e.code, p, e.op.empty() ? op : e.op}};
  }
  return result;
}

// A type C encodes a value of type V (passed as const V&) to raw bytes.
template <typename C, typename V>
concept Encoder = requires(C &c, const V &in) {
  { c.encode(in) };
  requires std::convertible_to<result_value_t<decltype(c.encode(in))>, blob>;
};

// A type C decodes raw bytes to a value of type V.
template <typename C, typename V>
concept Decoder = requires(C &c, std::span<const std::byte> in) {
  { c.decode(in) };
  requires std::convertible_to<
      result_value_t<decltype(std::declval<C &>().decode(
          std::declval<std::span<const std::byte>>()))>,
      V>;
};

template <typename D>
concept AnyDecoder = requires(D &d, std::span<const std::byte> s) {
  { d.decode(s) };
};

template <typename D>
using decoded_t = result_value_t<decltype(std::declval<D &>().decode(
    std::declval<std::span<const std::byte>>()))>;

// Convenience aliases
template <typename C>
concept BlobEncoder = Encoder<C, std::span<const std::byte>>;

template <typename C>
concept BlobDecoder = Decoder<C, blob>;

// Round‑trip codec: encodes/decodes the same value type.
// (Asymmetric codecs, e.g. importer formats, can still be modeled as
// separate Encoder<E,Vin> / Decoder<D,Vout>.)
template <typename C, typename Vin, typename Vout = Vin>
concept Codec = Encoder<C, Vin> && Decoder<C, Vout>;

template <typename C, typename Vin, typename Vout = Vin>
concept NamedCodec = Codec<C, Vin, Vout> && requires(C &c) {
  { c.name() } -> std::convertible_to<std::string_view>;
};

template <typename T>
concept Reader = requires(T &r, std::span<std::byte> buf) {
  { r.read(buf) } -> std::convertible_to<std::size_t>;
};

template <typename T>
concept Writer = requires(T &w, std::span<const std::byte> buf) {
  { w.write(buf) } -> std::convertible_to<std::size_t>;
};

template <typename T>
concept ReaderWriter = Reader<T> && Writer<T>;

template <typename F>
concept ChunkConsumer = requires(F &f, std::span<const std::byte> chunk) {
  { f(chunk) };
};

template <typename Transport>
concept FileTransport = requires(const path &p, std::span<const std::byte> d) {
  { Transport::load(p) } -> std::same_as<std::expected<blob, error>>;
  { Transport::save(p, d) } -> std::same_as<std::expected<void, error>>;
};

} // namespace files
