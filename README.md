# lux

Minimal ultra-low-latency Linux→Linux desktop streamer, written in Zig.
Host capture (Hyprland wlr-screencopy) → NVIDIA NVENC HEVC → UDP with XOR FEC →
client VA-API (iHD) decode → zero-copy DMA-BUF presentation, with input forwarded
back over UDP into `/dev/uinput`.

## Build

Both machines need Zig **0.17.1** (the only version tested; `@cImport` is gone in 0.17,
so all C interop goes through `b.addTranslateC`).

```sh
zig build -Doptimize=ReleaseFast
# -> zig-out/bin/lux-host   (host)
# -> zig-out/bin/lux-client (client)
```

Wayland protocol glue is generated at build time by `wayland-scanner` from
`/usr/share/wayland-protocols/` plus `proto/wlr-screencopy-unstable-v1.xml`.

## Run

Host (desktop, must run inside the graphical session):

```sh
XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=wayland-1 \
  ./zig-out/bin/lux-host --udp <client-ip>:47999 --fps 60 --bitrate 20000
```

Client (laptop):

```sh
./zig-out/bin/lux-client --listen 0.0.0.0:47999 --host <host-ip>:47998
```

Useful flags:

| binary | flag | meaning |
|---|---|---|
| host | `--output NAME` | capture a specific output (default: first) |
| host | `--no-input` | disable `/dev/uinput` injection |
| host | `--no-intra-refresh` | force periodic IDR instead of intra refresh |
| host | `--input-port N` | UDP port for input/IDR requests (default 47998) |
| host | `--out FILE` | record the encoded bitstream instead of streaming |
| host | `--replay FILE --udp IP:PORT` | resend a recorded stream through the real packetizer |
| client | `--file FILE` | decode/present a local bitstream (no network) |
| client | `--no-input` | do not forward keyboard/mouse |
| client | `--seconds N` | stop after N seconds |

## Wire format

Every datagram is ≤ 1200 bytes (safe inside WireGuard/Tailscale MTUs):

* 40-byte `VideoHdr` (magic `LUX1`, version, kind, flags, seq, frame, timestamp,
  frame size, packet index/count, geometry) followed by ≤ 1160 bytes of payload.
* One XOR parity packet per 4 data packets (`kind=1`) repairs any single loss per group.
* Client asks for a keyframe (`kind=2`) after 8 consecutive damaged frames.
* Input events use a 32-byte `InputHdr` on the reverse port.

See `AGENTS.md` for the full contract, hardware truth and verification log.
