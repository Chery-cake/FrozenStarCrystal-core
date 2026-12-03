module;

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#else
#include <cerrno>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

export module files:io;

import std.compat;
import :structs;
import :internal;

export namespace files {

// ═══════════════════════════════════════════════════════════════════════
// Declarations
// ═══════════════════════════════════════════════════════════════════════

// ── Read (raw bytes) ───────────────────────────────────────────────────
template <IOPolicy Policy = IOPolicy::Auto>
std::expected<blob, error> load(const path &p);
std::expected<void, error> load_into(const path &, blob &);

template <ChunkConsumer F>
std::expected<void, error> for_each_chunk(const path &, F &&,
                                          std::size_t = base_chunk_size);

std::expected<std::size_t, error>
pread(file_handle, std::uintmax_t, std::span<std::byte>, const path &p = {});
std::expected<std::size_t, error> pread(const path &, std::uintmax_t,
                                        std::span<std::byte>);

// ── Write (raw bytes) ──────────────────────────────────────────────────
template <Sync Sync = Sync::File_and_dir, IOPolicy Policy = IOPolicy::Auto>
std::expected<void, error> save_atomic(const path &,
                                       std::span<const std::byte>);
template <Sync Sync = Sync::File_and_dir, IOPolicy Policy = IOPolicy::Auto>
std::expected<void, error> save_exclusive(const path &,
                                          std::span<const std::byte>);
std::expected<void, error> append(const path &, std::span<const std::byte>);

template <Sync Sync = Sync::File_and_dir, typename Body>
std::expected<void, error> atomic_replace(const path &, Body &&);

// ── Write (codec-driven) ───────────────────────────────────────────────
// P = payload: span<const byte> for streaming byte codecs, an asset for
// asset codecs (one-shot under the hood).
template <typename E, Sync Sync = Sync::File_and_dir, typename P>
  requires Encoder<E, P>
std::expected<void, error> save_streamed_atomic(const path &, E &, const P &,
                                                std::size_t = base_chunk_size);

template <typename E, Sync Sync = Sync::None, typename P>
  requires Encoder<E, const P &>
std::expected<void, error> write_streamed(const path &p, E &enc, const P &data,
                                          std::size_t chunk = base_chunk_size) {
  return save_streamed_atomic<E, Sync>(p, enc, data, chunk);
}

std::expected<void, error>
write_all(file_handle h, std::span<const std::byte> data, const path &p);

std::expected<std::size_t, error> pwrite(file_handle h, std::uintmax_t offset,
                                         std::span<const std::byte> data,
                                         const path &p = {});
std::expected<std::size_t, error> pwrite(const path &, std::uintmax_t,
                                         std::span<const std::byte>);

// ── Read (codec-driven) ────────────────────────────────────────────────
// Return type is decoded_t<D>: blob for byte decoders, image/asset otherwise.
template <AnyDecoder D>
std::expected<decoded_t<D>, error> load_streamed(const path &, D &,
                                                 std::size_t = base_chunk_size);

template <AnyDecoder D, ChunkConsumer F>
  requires Decoder<D, blob> // streaming-to-consumer only makes sense for blob
std::expected<void, error> load_streamed(const path &, D &, F &&,
                                         std::size_t = base_chunk_size);

// ── Codec convenience ──────────────────────────────────────────────────
template <typename P, typename E>
  requires Encoder<E, P>
std::expected<void, error> save(const path &, const P &, E &);

template <AnyDecoder D>
std::expected<decoded_t<D>, error> load(const path &, D &);

// Chain only makes sense for byte decoders (blob → blob → …).
template <typename D1, typename... Ds>
  requires(Decoder<D1, blob> && (Decoder<Ds, blob> && ...))
std::expected<blob, error> load(const path &, D1, Ds...);

// ═══════════════════════════════════════════════════════════════════════
// Implementations
// ═══════════════════════════════════════════════════════════════════════

template <IOPolicy Policy> std::expected<blob, error> load(const path &p) {
  if constexpr (Policy == IOPolicy::Buffered) {
    return load_buffered(p);
  } else if constexpr (Policy == IOPolicy::Mapped) {
    return load_mapped(p);
  }

  std::error_code ec;
  auto sz = std::filesystem::file_size(p, ec);
  if (ec) {
    return std::unexpected(error{ec, p, "load"});
  }
  return sz >= std::size_t{1} << 20 ? load_mapped(p) : load_buffered(p);
}

template <ChunkConsumer F>
std::expected<void, error> for_each_chunk(const path &p, F &&f,
                                          std::size_t chunk) {
  if (!valid_chunk(chunk)) {
    return std::unexpected{chunk_err(p, "for_each_chunk")};
  }

  auto h = open_for_read(p);
  if (!h) {
    return std::unexpected{std::move(h.error())};
  }
  handle_guard g{*h};

  blob buf(chunk);
  std::uintmax_t off = 0;
  while (true) {
    auto n = pread(*h, off, std::span<std::byte>(buf.data(), chunk), p);
    if (!n) {
      return std::unexpected{std::move(n.error())};
    }
    if (*n == 0) {
      break;
    }
    f(std::span<const std::byte>(buf.data(), *n));
    off += *n;
  }
  return {};
}

template <Sync Sync, IOPolicy Policy>
std::expected<void, error> save_atomic(const path &target,
                                       std::span<const std::byte> data) {
  return atomic_replace<Sync>(
      target,
      [&](file_handle h, const path &tmp) -> std::expected<void, error> {
        const bool use_mmap =
            (Policy == IOPolicy::Mapped) ||
            (Policy == IOPolicy::Auto && data.size() >= (std::size_t{1} << 20));

        if (use_mmap && !data.empty()) {
#ifdef _WIN32
          LARGE_INTEGER sz{};
          sz.QuadPart = static_cast<LONGLONG>(data.size());
          if (!SetFilePointerEx(h, sz, nullptr, FILE_BEGIN) || !SetEndOfFile(h))
            return std::unexpected{win_err(tmp, "save_atomic:truncate")};
          HANDLE map =
              CreateFileMappingW(h, nullptr, PAGE_READWRITE, 0, 0, nullptr);
          if (!map)
            return std::unexpected{win_err(tmp, "save_atomic:map")};
          void *view = MapViewOfFile(map, FILE_MAP_WRITE, 0, 0, data.size());
          if (!view) {
            auto e = win_err(tmp, "save_atomic:view");
            CloseHandle(map);
            return std::unexpected{e};
          }
          std::memcpy(view, data.data(), data.size());
          FlushViewOfFile(view, data.size());
          UnmapViewOfFile(view);
          CloseHandle(map);
#else
          if (::ftruncate(h, static_cast<off_t>(data.size())) < 0)
            return std::unexpected{posix_err(tmp, "save_atomic:ftruncate")};
          void *m = ::mmap(nullptr, data.size(), PROT_WRITE, MAP_SHARED, h, 0);
          if (m == MAP_FAILED)
            return std::unexpected{posix_err(tmp, "save_atomic:mmap")};
          std::memcpy(m, data.data(), data.size());
          ::msync(m, data.size(), MS_SYNC);
          ::munmap(m, data.size());
#endif
          return {};
        }
        return write_all(h, data, tmp);
      });
}

template <Sync Sync, IOPolicy Policy>
std::expected<void, error> save_exclusive(const path &p,
                                          std::span<const std::byte> data) {
#ifdef _WIN32
  HANDLE h = CreateFileW(p.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW,
                         FILE_ATTRIBUTE_NORMAL, nullptr);
  if (h == INVALID_HANDLE_VALUE)
    return std::unexpected{err(p, "save_exclusive:create")};
  std::size_t off = 0;
  while (off < data.size()) {
    DWORD chunk =
        static_cast<DWORD>(std::min<std::size_t>(data.size() - off, 1u << 30));
    DWORD written = 0;
    if (!WriteFile(h, data.data() + off, chunk, &written, nullptr) ||
        written != chunk) {
      CloseHandle(h);
      DeleteFileW(p.c_str());
      return std::unexpected{err(p, "save_exclusive:write")};
    }
    off += written;
  }
  if constexpr (Sync != Sync::None)
    FlushFileBuffers(h);
  CloseHandle(h);
  return {};
#else
  int fd = ::open(p.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0644);
  if (fd < 0) {
    return std::unexpected{err(p, "save_exclusive:create")};
  }
  std::size_t off = 0;
  while (off < data.size()) {
    ssize_t n = ::write(fd, data.data() + off, data.size() - off);
    if (n < 0) {
      if (errno == EINTR) {
        continue;
      }
      ::close(fd);
      ::unlink(p.c_str());
      return std::unexpected{err(p, "save_exclusive:write")};
    }
    off += static_cast<std::size_t>(n);
  }
  if constexpr (Sync != Sync::None) {
    ::fsync(fd);
  }
  ::close(fd);
  if constexpr (Sync == Sync::File_and_dir) {
    sync_dir(p.parent_path());
  }
  return {};
#endif
}

template <Sync Sync, typename Body>
std::expected<void, error> atomic_replace(const path &target, Body &&body) {
  path tmp;
  auto h = open_unique_tmp(target, tmp);
  if (!h) {
    return std::unexpected{std::move(h.error())};
  }

  struct guard {
    file_handle h;
    path tmp;
    bool committed = false;
    ~guard() {
      if (committed) {
        return;
      }
      if (h != invalid_handle) {
        close_handle(h);
      }
      discard(tmp);
    }
  } g{*h, tmp};

  auto r = body(g.h, g.tmp);
  if (!r) {
    return std::unexpected{std::move(r.error())};
  }

  if constexpr (Sync != Sync::None) {
    if (auto s = flush_file(g.h, g.tmp); !s) {
      return std::unexpected{std::move(s.error())};
    }
  }

  close_handle(g.h);
  g.h = invalid_handle;

  if (auto rr = rename_atomic(g.tmp, target); !rr) {
    return rr;
  }

  g.committed = true;
  if constexpr (Sync == Sync::File_and_dir) {
    sync_dir(target.parent_path());
  }
  return {};
}

// ── save_streamed_atomic (streamed for bytes, one-shot for assets) ─────
template <typename E, Sync Sync, typename P>
  requires Encoder<E, P>
std::expected<void, error> save_streamed_atomic(const path &target, E &enc,
                                                const P &data,
                                                std::size_t chunk) {
  if (!valid_chunk(chunk)) {
    return std::unexpected{chunk_err(target, "save_streamed_atomic")};
  }

  return atomic_replace<Sync>(
      target,
      [&](file_handle h, const path &tmp) -> std::expected<void, error> {
        if constexpr (Encoder<E, std::span<const std::byte>> &&
                      std::convertible_to<const P &,
                                          std::span<const std::byte>>) {
          // Byte codec + byte payload → stream in chunks.
          auto sp = std::span<const std::byte>(data);
          for (std::size_t off = 0; off < sp.size(); off += chunk) {
            auto piece = sp.subspan(off, std::min(chunk, sp.size() - off));
            auto out = at_path<blob>(enc.encode(piece), target,
                                     "save_streamed_atomic:encode");
            if (!out) {
              return std::unexpected{std::move(out.error())};
            }
            if (auto w = write_all(h, *out, tmp); !w) {
              return w;
            }
          }
        } else {
          auto out = at_path<blob>(enc.encode(data), target,
                                   "save_streamed_atomic:encode");
          if (!out) {
            return std::unexpected{std::move(out.error())};
          }
          if (auto w = write_all(h, *out, tmp); !w) {
            return w;
          }
        }
        return {};
      });
}

// ── load_streamed (streamed for blob decoders, one-shot otherwise) ─────
template <AnyDecoder D>
std::expected<decoded_t<D>, error> load_streamed(const path &p, D &dec,
                                                 std::size_t chunk) {
  using V = decoded_t<D>;
  if constexpr (std::is_same_v<V, blob>) {
    if (!valid_chunk(chunk)) {
      return std::unexpected{chunk_err(p, "load_streamed")};
    }
    blob out;
    std::optional<error> fail;
    auto r = for_each_chunk(
        p,
        [&](std::span<const std::byte> c) {
          if (fail) {
            return;
          }
          auto part = at_path<blob>(dec.decode(c), p, "load_streamed:decode");
          if (!part) {
            fail = std::move(part.error());
            return;
          }
          out.insert(out.end(), part->begin(), part->end());
        },
        chunk);
    if (!r) {
      return std::unexpected{std::move(r.error())};
    }
    if (fail) {
      return std::unexpected{std::move(*fail)};
    }
    return std::expected<blob, error>{std::move(out)};
  } else {
    // Asset decoder: decode whole-file at once; chunk is ignored.
    auto raw = load(p);
    if (!raw) {
      return std::unexpected{std::move(raw.error())};
    }
    return at_path<V>(dec.decode(std::span<const std::byte>(*raw)), p,
                      "load_streamed:decode");
  }
}

template <AnyDecoder D, ChunkConsumer F>
  requires Decoder<D, blob>
std::expected<void, error> load_streamed(const path &p, D &dec, F &&f,
                                         std::size_t chunk) {
  if (!valid_chunk(chunk)) {
    return std::unexpected{chunk_err(p, "load_streamed")};
  }
  std::optional<error> fail;
  auto r = for_each_chunk(
      p,
      [&](std::span<const std::byte> c) {
        if (fail) {
          return;
        }
        auto part = at_path<blob>(dec.decode(c), p, "load_streamed:decode");
        if (!part) {
          fail = std::move(part.error());
          return;
        }
        f(std::span<const std::byte>(*part));
      },
      chunk);
  if (!r) {
    return std::unexpected{std::move(r.error())};
  }
  if (fail) {
    return std::unexpected{std::move(*fail)};
  }
  return {};
}

// ── save (codec convenience, works for assets and bytes) ───────────────
template <typename P, typename E>
  requires Encoder<E, P>
std::expected<void, error> save(const path &p, const P &value, E &enc) {
  auto out = at_path<blob>(enc.encode(value), p, "save:encode");
  if (!out) {
    return std::unexpected{std::move(out.error())};
  }
  return save_atomic(p, std::span<const std::byte>(*out));
}

// ── load (codec convenience, return type from decoder) ─────────────────
template <AnyDecoder D>
std::expected<decoded_t<D>, error> load(const path &p, D &d) {
  using V = decoded_t<D>;
  auto raw = load(p);
  if (!raw) {
    return std::unexpected{std::move(raw.error())};
  }
  return at_path<V>(d.decode(std::span<const std::byte>(*raw)), p,
                    "load:decode");
}

// ── load chain (blob-only) ─────────────────────────────────────────────
template <typename D1, typename... Ds>
  requires(Decoder<D1, blob> && (Decoder<Ds, blob> && ...))
std::expected<blob, error> load(const path &p, D1 d1, Ds... ds) {
  auto raw = load(p);
  if (!raw) {
    return std::unexpected{std::move(raw.error())};
  }

  auto apply = [&](auto &d) -> std::expected<void, error> {
    auto r = at_path<blob>(d.decode(std::span<const std::byte>(*raw)), p,
                           "load:chain");
    if (!r) {
      return std::unexpected{std::move(r.error())};
    }
    *raw = std::move(*r);
    return {};
  };

  if (auto e = apply(d1); !e) {
    return std::unexpected{std::move(e.error())};
  }

  std::expected<void, error> fail{};
  bool failed = false;
  auto step = [&](auto &d) {
    if (failed) {
      return;
    }
    auto e = apply(d);
    if (!e) {
      fail = std::move(e);
      failed = true;
    }
  };
  (step(ds), ...);
  if (failed) {
    return std::unexpected{std::move(fail.error())};
  }

  return std::move(*raw);
}

} // namespace files
