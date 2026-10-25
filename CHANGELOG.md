# Changelog

Notable changes to httpclient. Format follows [Keep a Changelog](https://keepachangelog.com/1.1.0/);
versioning follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

`alire.toml` says `1.0.0` and consumers pin this crate **by path**, so in this
workspace the commit is what a release records.

## [Unreleased]

### Fixed

- A file another task has open is read and written all the same: GNAT's
  default open form refuses a file the program already has open
  (`Use_Error: reopening shared file`), so the persistent cache, multipart
  file parts, the TLS trust and client-certificate files and proxy
  discovery failed whenever another task of the program had the same file
  open. Every Open and Create of a file now says `shared=no`; the
  persistent cache is tested reopened and read with its files held open.
  The build command for the tests in the guides is `(cd tests && alr
  build)`: run from the root, `gprbuild -P tests/tests.gpr` cannot find
  AUnit, and a stale `tests/bin/tests` ran instead.

- **An HTTP/2 frame's payload read a piece at a time.** The three frame
  readers held a payload whole in a `String` as long as the frame header said,
  which the peer chooses -- up to 16 MB, put on the stack. A task's stack is
  2 MB unless it says otherwise, and a consumer downloading in worker tasks
  would overflow on one large frame. The payload is now read 16 KB at a time
  onto the unbounded string it ends in: each reader's frame went from 16 MB to
  16 KB.

- **`FlushFileBuffers` on a read-only handle.** The durability bridge opened the
  file `GENERIC_READ`; Windows requires `GENERIC_WRITE` and returns
  `ERROR_ACCESS_DENIED` otherwise, so every durable write on Windows reported a
  failed flush and the caller turned that into a failed write.
- The TLS transport is `SPARK_Mode => Off`. It holds `access
  Transports.TCP.Connection`, and a TCP connection is controlled because closing
  its socket on scope exit is the point of it; SPARK does not admit controlled
  types, so the proof run had refused that declaration since the OpenSSL bridges
  were replaced with ssllib.
- The release tools compile again (`Run_Status` grew an overload, so an
  aggregate argument needed qualifying), `check_release_surface` reads the
  package declaration rather than the first `"package "` in the file including
  ones in comments, and the Git smart HTTP guard checks the timeout claim where
  it now lives rather than in a C bridge that was deleted.
- The test suite builds again: the pinned GNAT wants `-gnatX0` where `-gnatX`
  used to do. It had not compiled since 2026-08-05.

### Added

- A test that this host's own trust store loads. Every HTTPS request that does
  not name its own anchors goes through it, and a store this stack reads and
  then refuses is a client that cannot reach anything.
- The Windows job builds and runs the suite instead of printing that a
  toolchain should be installed one day, and the macOS job runs the suite
  instead of only compiling. Neither is `continue-on-error` any more.

### Fixed (test fixtures)

- The CONNECT tunnel pump ends when a peer closes rather than after a second of
  silence — a TLS handshake goes quiet, and the fixture used to tear the tunnel
  down mid-handshake. It selects on both sockets instead of alternating blocking
  reads with a receive timeout, and only errors that say the connection is gone
  end it.
- The SOCKS fixture drains before closing: closing a socket whose receive queue
  is not empty resets the connection on Windows, and the reset discarded the
  reply the test asserts on.
- Fixture start/stop waits are fifteen seconds rather than two, which on a
  loaded runner was a race rather than a bound.

## Releasing

`tools/bin/check_all` runs the aggregate checks. What is not yet settled is
which of them run on hosts other than Linux.
