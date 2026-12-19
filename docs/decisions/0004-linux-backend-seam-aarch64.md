# 0004: Linux `aarch64` support and backend seam

Status: Accepted (2026-12-18)

## Context

The native guardian helper in `cbits/guardian.c` originally used
`x86_64`-only Linux syscall numbers and raw assembly, preventing
`withOwnedServer` from running on Linux `aarch64` (ARM64) hosts even though
`withServer` already worked there. Unsupported hosts also failed late with
a generic `"unsupported operation"` error instead of refusing up front.

## Decision

1. Replace `x86_64`-only syscalls in `cbits/guardian.c` with generic Linux
   syscalls (`dup3`, `ppoll`, `readlinkat`) and add an `aarch64` raw-syscall
   and `clone` entry path so `libtmux_guardian_supported` returns `1` on both
   Linux `x86_64` and `aarch64`.
2. Report host capability through the existing host-feature probe in
   `cbits/owned-socket.c` and refuse unsupported architectures up front in
   `OwnedServer.hs` with `OperationFailed (HostUnsupported [GuardianHelper])`.
3. Isolate Linux `pidfd` and subreaper ownership behind the internal
   `LibTmux.Internal.Process.Backend` seam so future Unix backends do not
   leak OS details into `Runtime` or `Server`.

## Consequences

- Both Linux `x86_64` and `aarch64` support owned and borrowed servers.
- GitHub Actions CI currently exercises `x86_64` at `-N1` and `-N2`;
  `aarch64` is verified locally.
- Non-Linux builds remain disabled via `if !os(linux)` until a matching
  backend implementation exists.
