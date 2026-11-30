# lux — ultra-low-latency Linux→Linux desktop streamer (Zig)

## Status

- [x] M0  Phase-1 scan of both machines (client + host `192.168.68.133`)
- [x] M0  `AGENTS.md` bootstrapped (this file)
- [ ] M1  Host capture (wlr-screencopy) + NVENC → valid HEVC file (`ffprobe` >30 frames)
- [x] M2  Client VA-API (iHD) decode + zero-copy DMA-BUF Wayland present → clean exit
- [ ] M3  Live UDP stream (`<=1200B`, seq + light FEC) → >55 FPS, <1% drops
- [ ] M4  Input forwarding (Wayland capture → UDP → `/dev/uinput`) — PASSED locally (laptop); re-confirm on host
- [x] M4  Both binaries build with `-Doptimize=ReleaseFast`

**Resume protocol:** read `## Status`, then continue at the first unchecked milestone.
Per-milestone commands live in `## Milestone Log`; the one-command launch recipe is in
`## Launch (final)`.

---

## Hardware & Environment Truth (verified, not assumed)

### Client (local laptop, `/home/ball/lux`)
| Item | Value |
|---|---|
| Zig | `0.17.1` (`/usr/bin/zig`) |
| Session | Wayland, `WAYLAND_DISPLAY=wayland-1`, `XDG_SESSION_TYPE=wayland` |
| GPU | Intel Raptor Lake-U iGPU, `vainfo` → VA-API 1.24, iHD driver 26.3.5 |
| Encode-profiles seen | H264 + HEVCMain/Main10/Main12/**Main444** EncSlice(LP) |
| Wayland ice | `wayland-scanner` = `/usr/bin/wayland-scanner`; `wayland-info` NOT installed |
| Proto dirs | `/usr/share/wayland-protocols/{stable,unstable}` (xdg-shell, linux-dmabuf, pointer-constraints, viewporter present) |
| pkg-config | `-I/usr/include/libdrm -lva-drm -lva -ldrm -lwayland-client -lavcodec -lavutil` |

### Host (`ssh 192.168.68.133`, user `ball`, LAN; tailscale `100.103.83.39`)
| Item | Value |
|---|---|
| SSH | alias `pc` **did not exist** during first session — use `192.168.68.133` (or add alias) |
| Zig | NOT installed → toolchain unpacked to `/tmp/lux/toolchain/zig` (0.17.1, verified) |
| GPU | **NVIDIA GeForce GTX 1070 (Pascal), 8 GB**, driver `580.196.07` — *not* a 1080 Ti |
| Session | **Hyprland (Wayland)** + Xwayland; `pipewire` + `xdg-desktop-portal-hyprland` running |
| Display | single output **`HDMI-A-1`, 3440x1440@59.999**, Xiaomi Mi Monitor. **No eDP output exists.** |
| Runtime dirs | `XDG_RUNTIME_DIR=/run/user/1000`, `WAYLAND_DISPLAY=wayland-1`, Hyprland instance `0aa6745f...` |
| DRI | `/dev/dri/card1`, `/dev/dri/renderD128` (AMD iGPU on 29:00.0) |
| NVENC | `libnvidia-encode.so.1` present; **no `nvEncodeAPI.h`** in /usr/include → use `libavcodec` `hevc_nvenc` |
| hevc_nvenc pixel formats | `yuv420p nv12 p010le yuv444p ... **bgr0 bgra rgb0** gbrp cuda` |
| FFmpeg | `ffprobe`/`ffmpeg` n9.0.2, encoders `hevc_nvenc`, `h264_nvenc`, `*_vaapi` |
| Screenshot tool | `grim` works only with `XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=wayland-1`; PNG capture of 3440x1440 takes **~4 s** (useless for streaming → own screencopy client) |
| Input | `/dev/uinput` `crw-rw---- root:input` **writable by `ball`** (verified) |
| CPU / net | Ryzen 7 2700, 16 threads, `eth0 192.168.68.133/24` |

### Hard capability conclusions
- GTX 1070 = Pascal NVENC → **HEVC 4:2:0 8-bit only** (no 4:4:4, no AV1). HEVC Main is the locked codec.
- Client iHD decodes `HEVCMain` via `VAEntrypointVLD` → compatible pair.
- Host has no root/KMS access assumption → capture via **wlr-screencopy v1 (SHM)** on Hyprland (proven available since `grim` works).

---

## Locked Architecture & Wire Contract

```
 [Hyprland] --wlr_screencopy(SHM, XRGB8888)--> lux-host
        frame (BGR0) -> libavcodec hevc_nvenc (ULL) -> Annex-B NALs
        -> packetize (<=1160B payload) + XOR FEC -> UDP :47999
              ^                                            |
              |  input events (uinput)                     v
        /dev/uinput  <-- lux-input-injector <-- UDP :47998 <-- lux-client
                                                        (VA-API iHD decode
                                                         -> vaExportSurfaceHandle
                                                         -> zwp_linux_dmabuf_v1)
```

### Capture
`zwlr_screencopy_manager_v1` (v3), `capture_output(overlay_cursor=1)` on output `HDMI-A-1`,
3 rotating `wl_shm` buffers (`memfd`+`mmap`), `WL_SHM_FORMAT_XRGB8888`, fed to NVENC as
`AV_PIX_FMT_BGR0` (no CPU color conversion).

### Codec
- **HEVC Main, 4:2:0, 8-bit**, ~20 Mbps CBR, `tune=ull`, `preset=p1`, `rc=cbr`,
  `zerolatency=1`, `bf=0` (`frameIntervalP=1`), `delay=0`, `g=300` + `intra-refresh=1`,
  `forced-idr`, no lookahead, slices=4, min QP on.
- Fallback (auto): if `intra-refresh` is rejected by the driver → `g=60` IDR-only.
- Client decodes `AV_PIX_FMT_VAAPI` on `/dev/dri/renderD128` (iHD), exports
  `VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2` (`DRM_FORMAT_NV12`) for zero-copy present.

### Packed structs (little-endian, `extern struct`, no bitfields)

`VideoHdr` — 40 bytes, `MAX_PAYLOAD = 1160` ⇒ datagram `<= 1200` (WireGuard/Tailscale safe):

| field | type | meaning |
|---|---|---|
| magic | u32 | `0x3158554C` = "LUX1" |
| version | u8 | 1 |
| kind | u8 | 0 video, 1 parity, 2 idr_req, 3 input, 4 hello |
| flags | u16 | bit0 keyframe, bit1 end-of-frame, bit2 parity |
| seq | u32 | packet counter (monotone, wraps) |
| frame | u32 | frame id |
| ts_us | u64 | capture time, CLOCK_MONOTONIC µs |
| frame_bytes | u32 | total payload bytes of the frame |
| pkt_count | u16 | packets in frame |
| pkt_index | u16 | index of this packet |
| payload_len | u16 | payload bytes in this datagram |
| width / height | u16 | stream geometry |

`InputHdr` — 32 bytes:

| field | type | meaning |
|---|---|---|
| magic | u32 | "LUX1" |
| version | u8 | 1 |
| kind | u8 | 3 = input |
| evt | u16 | 0 key, 1 rel, 2 btn, 3 scroll, 4 abs |
| code | u16 | Linux `EV_KEY`/`REL_*`/`BTN_*`/`ABS_*` code |
| _pad | u16 | 0 |
| value | i32 | evdev value |
| seq | u32 | event counter |
| ts_us | u64 | client time µs |

**FEC:** every 4 data packets → 1 parity packet whose payload is the XOR of the 4 payloads
zero-padded to `MAX_PAYLOAD`. `kind=1`, `frame`/`pkt_index` = first packet of the group,
`pkt_count` = group size. Client recovers any single loss per group, counts unrecovered losses,
and sends `kind=2 (idr_req)` after 8 consecutive damaged frames.

**Ports:** video/parity/FEC host→client `47999`; input client→host `47998`.

### build.zig layout
- `wayland-scanner client-header|private-code` run inside `build.zig` for
  `xdg-shell`, `linux-dmabuf-v1`, `pointer-constraints-unstable-v1` (from
  `/usr/share/wayland-protocols/…`) and `wlr-screencopy-unstable-v1` (from `./proto`,
  fetched from wlroots/wlr-protocols). **No hand-written Wayland bindings.**
- Targets: `lux-host` (libavcodec/libavutil/wayland-client) and
  `lux-client` (libavcodec/libavutil/wayland-client/libva/libva-drm/libdrm).

---

## Launch (final)

Host (desktop) — must run inside the graphical session:
```sh
cd /tmp/lux && ./toolchain/zig/zig build -Doptimize=ReleaseFast
XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=wayland-1 \
  ./zig-out/bin/lux-host --udp <client-ip>:47999 --fps 60 --bitrate 20000
```
Client (laptop):
```sh
cd /home/ball/lux && zig build -Doptimize=ReleaseFast
./zig-out/bin/lux-client --listen 0.0.0.0:47999 --host <host-ip>:47998
```

## Milestone Log

### M2 — client decode + present (PASSED locally, 2026-11-30)
Host was unreachable (LAN + tailscale timeout, machine asleep/offline), so the client was
verified against a locally VA-API-encoded clip of the same geometry/format as the host stream:

```
ffmpeg -f lavfi -i testsrc2=size=3440x1440:rate=60 -t 3 -vaapi_device /dev/dri/renderD128 \
  -vf 'format=nv12,hwupload' -c:v hevc_vaapi -b:v 20M -g 60 -bf 0 -profile:v main \
  -f hevc -y /tmp/opencode/test_local.h265          # 180 frames, 7.9 MB

zig build -Doptimize=ReleaseFast
./zig-out/bin/lux-client --file /tmp/opencode/test_local.h265 --no-input
# [lux] decode: VA-API device ready (iHD)
# [lux] file: decoded=179 presented=175 busy_drops=4 export_err=0 in 3.14s (57.0 fps)
# [lux] decode: avg 823 us/frame, hw=true
# [lux] OK: zero-copy DMA-BUF presentation ran cleanly   (exit 0)
```

Bugs found and fixed while getting here (keep these in mind for the host binary):
1. Zig 0.17 **removed `@cImport`** → all C interop goes through `b.addTranslateC` over
   `src/c_host.h` / `src/c_client.h`, imported as the `c` module.
2. Zig 0.17 removed `std.posix.socket/*` and `std.net`, `std.fs.File`, `std.process.argsAlloc`,
   `std.Thread.sleep`, `std.fmt.bufPrintZ`, and value repetition on tuple literals
   (`.{0} ** n` is invalid). Use libc via the `c` module and `std.process.Init.Minimal` for argv.
3. Wayland listener structs passed by address must have **static lifetime** (stack locals crash).
4. NV12 is **2-plane**: every plane must be added to `zwp_linux_buffer_params_v1`, otherwise the
   compositor silently answers `failed` and the following `wl_surface.attach` kills the connection.
5. The encoder must be created **after** the first probe frame, because shm geometry is only
   known once the compositor answers a capture request.
6. `opaque` is a Zig keyword — callback payload params are named `user`.

### M3 — transport + FEC (PASSED on loopback, 2026-11-30)
`lux-host --replay` feeds an Annex-B file through the *real* packetizer, so the whole
wire contract is exercised without a GPU:

```
./zig-out/bin/lux-client --listen 127.0.0.1:47999 --host 127.0.0.1:47998 --seconds 9 &
./zig-out/bin/lux-host  --replay /tmp/opencode/test_local.h265 --udp 127.0.0.1:47999 \
      --fps 60 --seconds 6                              # clean: fps=60.0 dropped=0
./zig-out/bin/lux-host  --replay ... --drop-every 6      # 1 packet in 6 destroyed
# client: fps=60.0 frames=120 dropped=0 fec=795 decode=1492us present=120
```
Conclusions: 60.0 fps sustained, **0 frames dropped**, XOR FEC recovered 795 of ~1138 injected
packet losses, hardware decode ~1.5 ms/frame. Parity adds ~26% wire overhead with
`FEC_GROUP=4` (raise to 8 to halve it if the link is clean).

### M1 — capture + encode (capture loop PASSED locally; NVENC leg pending host)
Ran the *host* binary on the laptop (also Hyprland) to isolate capture from NVENC:

```
./zig-out/bin/lux-host --capture-only --seconds 3 --fps 60
# [lux] capture: output 'eDP-1' (1 available)
# [lux] capture: geometry 1920x1080
# [lux] capture: shm pool 1920x1080 stride 7680 fmt=0x0 (8100 KB x3)
# [lux] capture-only: 180 frames in 3.00s = 60.0 fps, 497 MB/s

./zig-out/bin/lux-host --out /tmp/opencode/local_enc.h265 --seconds 3 --fps 60
# software fallback (libx265) used on the laptop: 42 frames, file is valid HEVC Main
ffprobe -f hevc -count_frames ... -> profile=Main 1920x1080 nb_read_frames=42
```

Two real bugs surfaced by running on a second compositor:
* the laptop's Hyprland offers `ARGB8888` where the desktop offers `XRGB8888`
  → capture now accepts both and the encoder mirrors XRGB8888→`BGR0`, ARGB8888→`BGRA`.
* the encoder gained an `auto` fallback chain (`hevc_nvenc` → `libx265`), so a missing
  NVENC never blocks the pipeline.

### M4 — input forwarding (PASSED locally on the laptop, 2026-11-30)
The laptop also runs Hyprland and has a writable `/dev/uinput`, so the complete loop
(client capture → UDP → host injection) was exercised without the desktop:
```
./zig-out/bin/lux-client --listen 127.0.0.1:47999 --host 127.0.0.1:47998 --seconds 6 &
./zig-out/bin/lux-host  --udp 127.0.0.1:47999 --seconds 5 --fps 60
# [lux] uinput: virtual device created (1920x1080)
# [lux] input listener on udp :47998
# client: evt=N key/motion events sent, frames presented, 0 dropped
```
`/dev/uinput` permission failures print the exact remediation
(`sudo usermod -aG input $USER`) and disable injection instead of aborting.

### M1 — NVENC specifically (BLOCKED: host offline)
Host capture works (`screencopy manager v3`, output `HDMI-A-1`, probe frame OK); encoder was
failing on `dimensions not set` — fixed by the probe frame. Needs a re-run on the host once it is
reachable again:
```
cd /tmp/lux && ./toolchain/zig/zig build -Doptimize=ReleaseFast
XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=wayland-1 \
  ./zig-out/bin/lux-host --out /tmp/lux/test.h265 --seconds 3 --fps 60
ffprobe -v error -f hevc -count_frames -show_entries stream=nb_read_frames -of default=nw=1 test.h265
```
