# xemu as a Chimera core - analysis and plan

xemu is an original Xbox emulator built as a fork of full QEMU (pinned base:
xemu master d73326b6, 2026-08-26, QEMU 10.2.0 - the last release tag v0.8.99
is a year stale and misses a year of nv2a work). Unlike every previous core,
there is no BizHawk precedent and no curated-source-list build: QEMU's meson
does heavy code generation (QAPI, trace events, per-target configs), so this
port drives xemu's OWN configure/meson twice - a native reference build and a
guest build with the waterbox flags injected - and carries its changes as
numbered patches applied to the submodule (the pcsx2 convention).

## Why this is feasible at all

- miniBox has deterministic green threads with futex emulation. QEMU's thread
  population (vCPU, iothread, RCU, nv2a pfifo, MCPX APU frame thread, voice
  workers) runs as guest threads under cooperative deterministic scheduling.
- miniBox supports RWX pages, so the TCG JIT runs inside the arena. The arena
  base is fixed, so generated code is a pure function of guest state, and
  whole-arena savestates carry the translation cache. `-Dtcg_interpreter=true`
  (TCI) is the fallback if the JIT misbehaves.
- QEMU's `icount` mode drives the virtual clock from executed instructions:
  no host time reaches emulation, and the vCPU yields at virtual timer
  deadlines - which is also what makes a spinning vCPU cooperate with green
  threads. icount is mandatory for this port.
- `qemu_main_loop()` is `while (...) main_loop_wait(false)`. Frame boundary =
  run `main_loop_wait` until the vblank fires (xemu's 16.67ms REALTIME timer
  becomes a virtual-clock timer), then return to the host. Same shape as
  flycast-after-the-fix.
- Firmware: xemu wants MCPX boot ROM, flash BIOS (MS kernel), EEPROM (xemu can
  generate one), HDD image. Maps 1:1 onto Chimera's firmware channel; the 8GB
  HDD rides the dosbox-x sparse-overlay mechanism.
- pgraph has three renderers: `gl` (OpenGL 4.0 core - past softpipe's 3.3
  ceiling), `vk` (Vulkan), and `null` (146-line stub). M1 gates use null;
  real video is the GPU bridge (proven on PS2, unproven on Windows).
- Cromwell (the GPL Xbox BIOS) boots the machine without the MS kernel: the
  no-copyrighted-firmware gate, same trick as Opera's dummy BIOS.

## The two structural risks

1. glib >= 2.66 is a hard QEMU dependency, woven through everything. It must
   be built static against the musl guest toolchain (M0). Its meson build
   pulls pcre2/libffi as subprojects, which keeps M0 to three dep builds
   (zlib, glib, pixman).
2. Video requires the GPU bridge (GL 4.0). Until the bridge ships, xemu is
   headless-plus-machine-state only.

## Milestones

- M0: guest-toolchain static builds of zlib, glib (+pcre2/libffi wraps),
  pixman, installed into build/guest-deps; pkg-config resolves them.
- M1: headless boot. i386-softmmu only, TCG, icount, null renderer, UI layer
  replaced by a waterbox driver, SDL/imgui/slirp/vulkan/tools all off.
  Gate: Cromwell boots, N frames, machine state native == sandbox byte for
  byte.
- M2: real MCPX/kernel via firmware channel (user-supplied, never in repo),
  HDD via sparse overlay, xid gamepad input, frame-at-vblank, video via the
  null renderer's VGA scanout if any, else machine-state-only.
- M3: audio (MCPX APU + dsp56300 subproject; voice worker threads pinned to
  a deterministic count).
- M4: video via the GPU bridge (GL 4.0 renderer).
- M5: savestates (arena snapshot; audit for host handles), movies, packaging,
  licences (QEMU is GPL-2.0; the bundle addendum follows the dosbox-x model).

## M1 status: COMPLETE - native == sandbox byte for byte (2026-08-31)

`waterbox/run-gate.sh N` runs the full ritual: two native runs must agree,
and the waterboxed core.wbx must produce the byte-identical machine-state
stream. PASS at 60 and 300 frames of real-firmware boot.

The sandbox leg took, beyond the native work below:
- The TLS wall (the PPSSPP lesson at QEMU scale): __thread is fs-relative
  and fs still points at HOST TLS in the box. 26 TLS symbols. Fixes:
  coroutine-tls.h rewritten over pthread keys under CHIMERA_GUEST (11 syms,
  incl. rcu_reader and the coroutine core), current_cpu behind a pthread-key
  accessor macro, `-D__thread=` sweeps the rest into plain globals (safe
  one-at-a-time under green threads), pixman rebuilt with -DPIXMAN_NO_TLS.
  `readelf -sW core.wbx | awk '$4=="TLS"'` MUST stay empty.
- QEMU's coroutines: the sigaltstack backend needs real signal delivery;
  forced --with-coroutine=ucontext and gave the guest a 70-line
  makecontext/swapcontext (waterbox/guest-ucontext.c) - QEMU only ever
  enters each coroutine once through it, all later switching is setjmp.
- waterbox/guest-syscalls.c: fake eventfd/pipe/signalfd fds in guest memory,
  ppoll/poll that yield to the green threads, preadv/pwrite emulation,
  open() minus the O_CLOEXEC-induced internal fcntl, no-op sigaction/prctl,
  ENOSYS epoll/memfd (QEMU falls back), fixed sysinfo + __lsysinfo,
  deterministic getrandom.
- The block filter grew cow=on: writes into an in-memory chunk overlay, the
  child opened read-only (a mounted file), write perms masked in
  .bdrv_child_perm. Identical arrangement native and sandbox, so the disk
  timing matches exactly.
- Exports: Init/FrameAdvance/GetStateSize/GetStateData (+GetLoadError);
  main() returns 0, work happens in exports; the state stash is copied out
  before qemu_fclose (the buffer channel frees its bytes on close).

## M2 status: the real boot - kernel up, game loading, gates green

At authentic speed (shift=0) the machine truly boots: MCPX bootrom, 2BL
kernel decrypt (RC4 + SHA-1), kernel at 0x80010000, DVD mount, and Prince
of Persia's Dare engine loading with PCRTC scanning out its framebuffer
(black by design: null renderer until the GPU bridge). ~600 frames in under
a minute of wall clock. `run-gate.sh 600` passes both legs, and with
XBOX_DVD_PATH set the same two legs pass with the disc in (the state grows
to ~16MB as the game fills RAM).

What the real boot flushed out, each found as a hang or a diverging byte:

9.  Warp only for a truly halted guest (patch 0008): cpu_thread_is_idle
    counts a merely STOPPED cpu as idle, and right after vm_start there is
    a window before the vCPU thread clears stopped. icount warped whole
    frame budgets into bias at host-dependent instants. Now every cpu must
    be genuinely HLTed (and without pending work) before the warp timer
    arms.
10. The NV2A PTIMER alarm respin (patch 0008): the alarm distance in ns can
    floor to zero while the virtual clock is frozen during timer
    processing, so the alarm re-arms at the same instant forever - the vCPU
    thread spins at 100% host CPU executing nothing. A nonzero distance now
    rounds up to at least one reg tick.
11. vblank must be DELIVERED: with -display none there is no console loop,
    so the driver calls graphic_hw_update(qemu_console_lookup_by_index(0))
    once per frame (NULL means no console and silently no-ops). The kernel
    idle loop waits on a GPU progress counter that only advances when the
    vsync ISR pokes NV_PGRAPH_INCREMENT.
12. Sleepers must not outlive the stop: vm_stop drains all block requests,
    and a filter sleeper waiting on a frozen virtual clock stalls the drain
    for the whole host timeout. The filter's vm-change-state handler
    releases every sleeper the moment the runstate leaves running - which
    is exactly the delivery model of mechanism 6.

The rest of M2, all gated by `XBOX_DVD_PATH=... run-gate.sh 1200`:

- Input: four Duke pads are always plugged (driver replicates the GUI's
  usb-hub + usb-xbox-gamepad qdev creation; xid.c polls the pads straight
  out of the driver's ControllerState array). FrameAdvance's packed word
  carries 4 x 14 buttons port-major; SetButton/SetAxis carry the rest.
  A booted game polls from ~frame 974 (vclock 16.2s); the DASHBOARD never
  starts the OHCI controller at all, so the input leg needs the DVD: hold
  START from frame 1000, machine must differ from the plain run and
  native must equal sandbox under the press. The xid in_state is NOT in
  the migration stream - only input the guest software actually consumed
  can leave a trace.
- Video: GetVideoBgra/GetVideoWidth/GetVideoHeight read the console
  DisplaySurface that the per-frame graphic_hw_update makes the VGA core
  render out of VRAM (PCRTC start, CRTC mode, nv2a's 15/16/32 bpp hook),
  pixman-converted to BGRA. Null renderer keeps 3D black until the GPU
  bridge; the mode logic and scanout path are the real ones.
- Savestates: the miniBox arena snapshot simply works - run-wbx --rerecord
  saves and reloads the state around EVERY frame and the machine is
  byte-identical to the plain run (the gate's savestate leg, 60 frames).

## M3 status: audio - the machine makes sound, gated byte for byte

GetAudio/GetAudioSampleCount export interleaved s16 stereo pairs at 48kHz;
waterbox/monitor-null.c accumulates the APU monitor's EP frames (256 pairs
each) and the driver drains the accumulator per video frame. The dashboard
boot jingle comes out as real samples (peak ~10000, seven seconds with the
fade, then menu ambience). The gate's audio leg requires native A == B ==
sandbox on the whole sample stream and refuses pure silence past 600
frames. run-wbx --audio-out / native CHIMERA_AUDIO_OUT dump the stream.

What it took, beyond M1's virtual-clock APU (patch 0004 + 0002):

13. The vframe tick was 8x too slow: se_frame mixes a 32-sample VP
    sub-frame and eight of them make one 256-sample EP frame - upstream's
    thread throttles only when ep_frame_div hits a multiple of 8, so the
    virtual timer must tick every EP_FRAME_US/8 (666.6us), not every
    EP_FRAME_US. This also puts NV_PAPU_XGSCNT (ep_frame_div * 32, the
    guest-visible 48kHz timebase) at the right rate.
14. pause_requested stayed true forever: realize sets it, and only the SDL
    thread's resume path cleared it - headless, voice_work_dispatch
    silently dropped its queue every frame, which is why every voice
    "played" but produced nothing. wait_for_idle/resume now track the flag
    (they are called from the vm-state-change handler), so voice work runs
    exactly while the machine runs.
15. The locked-voice wait would livelock: voice_work_dispatch runs in
    virtual-timer context on the vCPU thread with the BQL held, and
    upstream's 1ms cond_timedwait waits for the guest to unlock a voice -
    the guest that cannot run because we hold its thread. A voice locked
    at the tick instant means the guest is mid-update: the VP frame is
    skipped deterministically (lock state is machine state).

16. 94 samples in 24 seconds came out one LSB apart between native and
    sandbox while machine state stayed byte-identical (the monitor tap
    never feeds back). The real culprit, found by printing MXCSR at the
    divergence: xemu's TCG SSE helpers execute the GUEST's ldmxcsr on the
    HOST, so when the game programs round-toward-zero, the emulator's own
    float math inherits it - on whichever host thread runs guest code.
    Natively the APU work sat on a thread the guest never touched; in the
    sandbox the green threads share one host FPU, and the audio math
    started rounding the way the game likes at the exact virtual instant
    the game set its FPU up. apu_vframe_tick now pins the default MXCSR
    (0x1f80) for the mixer and hands the guest's value back afterwards.
    Two related hardenings landed on the way to finding it, and stay:
    hw/xbox/mcpx/apu/det-pow.c gives both builds the SAME powf/pow
    (musl's, verified 0 ULP vs glibc powf over 2M inputs - glibc/musl
    genuinely differ by a ULP on double pow), and libsamplerate 0.2.2 is
    vendored into the tree (samplerate/, SINC_FASTEST only) so the
    resampler is one TU compiled by both builds instead of two library
    builds with two compilers' ideas of the same arithmetic.

Boot lore that fell out of the debugging: the game never hung at all - the
"stall" at frame ~490 is the dashboard's boot animation ending, and Prince
of Persia's intro FMV plays through the PVIDEO overlay (live overlay regs,
steady 2-3MB/s DVD streaming), which neither pgraph flips nor the VGA
scanout show. Overlay composition arrives with the GPU bridge (M4).

## M4 status: the GPU bridge - a real driver draws, and the machine agrees

The whole of xemu's NV2A GL renderer (pgraph/gl + glsl, GL 4.0 core) now
compiles in every build, over glad instead of SDL + epoxy. The five-entry
gloffscreen abstraction is rebuilt in pgraph/chimera-gl/: in the sandbox
the glad function pointers are filled with generated bridge wrappers
(waterbox/generated-gl, 115 of miniBox's 194-entry master list - 21 names
appended for this core) and every call crosses to the host through the one
callback a guest may make; the native reference brings up its own EGL
surfaceless context, so both render through the same driver and the gate
can compare their machines byte for byte.

That comparison MEANS more here than on PCSX2 or flycast: the Xbox is UMA,
and rendered surfaces are downloaded back into machine RAM (the same
glo_readpixels path upstream uses). GPU output feeds machine state by
design. The gpu gate leg (XBOX_GPU=1) holds anyway on one host and one
driver: native A == native B == sandbox at 600 frames, 40.7MB of state
with the boot animation's rendered frames inside it - and the picture is
the real one, the animated Xbox logo, out of both builds. Across machines
or drivers a GPU-drawn run is not deterministic and must say so (the
frontend's ce_session_deterministic story, M5).

What the port took:
- epoxy is gone: gloffscreen.h re-typed over glad; glo_check_extension via
  glGetStringi; the renderer sources compile unmodified but for two
  variable shadows (blit.c) that upstream's laxer warnings never saw.
- Contexts: upstream's shared render/display context pair is real EGL
  shared contexts natively. EGL forbids binding a context current on
  another thread, so the driver RELEASES whatever the thread holds at
  every frame boundary (vCPU lets go before the stop, main before the
  start) - the BQL serializes all GL, the boundary is where work migrates.
  glo_ensure_current() rebinds the render context in pfifo_drain and the
  display update. In the sandbox all of this is a no-op: one host thread,
  the host owns the context.
- The pfifo-thread waits: every "set pending, kick, wait" in
  gl/{renderer,surface,display}.c gets pfifo_service_pending(d) first - an
  inline run of the renderer's process_pending with the render context
  temporarily bound, after which the event_wait falls straight through.
  Same disease, same cure as M1's synchronous drain.
- nv2a_context_init was the UI's job; the driver calls it (only the CHOSEN
  renderer gets early_context_init - the GL renderer is always compiled
  now, and its context creation must not run in a null-rendered gate).
- The GL shader disk cache is a desktop comfort: a sandbox has no home
  directory. g_config.perf.cache_shaders is forced off in both builds and
  init respects it (upstream created the folder and spawned the reload
  thread unconditionally).
- run-wbx grew the host half: pcsx2's gl-host.c verbatim (core-agnostic by
  design) + the full-list generated dispatcher + glad, handed over as
  SetGpuBridge BEFORE Init, CHIMERA_GPU=1 to ask.

The display pipeline is the export now: under GL, GetVideoBgra calls
nv2a_chimera_read_display (display.c) - the same sync the GUI's scanout
runs composes the surface AND the PVIDEO overlay into gl_display_buffer in
the display context, and the result reads back BGRA. Prince of Persia's
intro FMV, invisible to every earlier export, shows. The native binary
dumps the same picture via CHIMERA_VIDEO_OUT. When no surface scans out
(or no GPU), the VGA view of RAM stays the truth.

Real game rendering flushed out one more determinism bug: pfifo_kick armed
its drain timer at "now", and with GL the RAM-access surface hooks kick
from the MIDDLE of a translation block, where reading the virtual clock is
illegal under icount ("Bad icount read", a crash ~40s into PoP). The
deadline is 0 now - always expired, no clock read, fires at the same
deterministic processing points.

Savestates under an active GL renderer round-trip exactly (the gpu
rerecord check: arena saved and reloaded around every frame, end state
byte-identical) - the host context outlives the load, so the arena's GL
object ids stay matched. A CROSS-SESSION load (movie playback from a cold
start) would find those objects gone; that is M5's problem, along with
Windows and real hardware for the bridge generally.

## M5 status: a real core package, loaded by the real frontend

`waterbox/build-package.sh` builds `xemu.chimeraCore` into a chimera
checkout's `build/Cores/` - core.wbx (check-wbx clean: no TLS, no %fs),
waterbox.config, the Duke keybinds, the wizard's file slots, and the
licences resolved by miniBox's packager (GPL-2.0-or-later overall). The
frontend discovers packages from that directory; there is no registration
step beyond the package itself. Chimera-side: XBOX joined SystemNames, and
extern/cores/xemu is a submodule.

The declarations worth knowing:
- vsync is EXACTLY the driver's quantum: 1000000000/16666667 - both places
  derive from VBLANK_NS.
- The button list is in packed-bit order (xemu's CONTROLLER_BUTTON enum)
  and the axes in SetAxis index order; reordering either breaks the wire.
- Firmware ids are the driver's mount names: mcpx, bios, hdd - and eeprom,
  which is OPTIONAL: without one the machine uses a frozen built-in
  identity (waterbox/default-eeprom.c, minted once by xemu's own generator
  and embedded), proven byte-identical to mounting the same bytes. One
  identity for everyone is what movies want.
- An Xbox project's disc slot is min 0: an empty tray boots the dashboard
  from the hard disk, and the driver ignores the zero-byte "dvd" mount an
  empty slot produces.
- One memory domain, "System RAM" - the real xbox.ram block (pc.ram is a
  decoy), 64MB, writable, for Lua and RAM watch.

`waterbox/tests/run-frontend.sh` is the frontend half of the gate: boot
the package inside Chimera (its window, run headless), null renderer, and
require the frontend machine's System RAM slice to be byte-identical to
run-wbx's (which the core gate holds equal to the native build); then the
same with the GPU on both sides; then the package's keybinds adopted as
the frontend's defaults.

Still open beyond Windows: cross-session savestate load under an active
GL renderer (the arena's GL object ids dangle in a fresh host context -
same-session loads are proven exact; a movie resumed from a cold start
with a GPU needs a renderer rebuild on load), and persistent save export
(the HDD overlay lives in guest memory, so saves persist through
savestates and movies but are not yet exported as files between
sessions).

## What a savestate weighs, and what it was made of (2026-09-18)

Prince of Persia at frame 2400 was a 594 MB state, and the machine's own
memory in use was 37 MB of it. Read page by page (the block format is plain:
status map, dirty map, then the dirty visible pages in order), the rest was:

- **287 MB: the GL renderer's shader caches, holding sixteen bytes a page.**
  `pgraph_gl_init_shaders` mallocs fifty thousand ShaderBindings of 4.9 KB and
  fifty thousand module entries and calls `lru_add_free` on every one - a link
  written into each, one touch per page, after the machine is sealed. Patch
  0016 gives Lru a POOL, the untouched tail of the array, from which an entry
  is taken only when no evicted one is free. A wrong first reading is worth
  recording: sampling those pages against the ISO said "disc data", because a
  window of zeros is found anywhere in a 2.5 GB image - probe with non-zero
  windows, and dump a page before believing a match.
- **215 MB: the TCG translated-code buffer** (256 MB, RWX), filling as the game
  runs and never flushed. Every byte of it is derived from memory the state
  carries, so patch 0017 allocates it from the invisible arena (never in a
  state, never in a greenzone delta) and the new `StateLoaded` export - called
  by the chimera engine after every load, with the machine stopped - flushes
  every translation, so the machine re-translates from the memory it was given.
  The layout moves 256 MB from the mmap arena to the invisible one (416 MB).
- The disc mirror in the COW overlay (chimera-latency.c): the overlay is now
  per SECTOR - base, bytes, zero, or a mirror of a stretch of a mounted image,
  verified byte for byte against the last reads off that image - so a game
  that installs itself onto the hard disk costs eight bytes a sector rather
  than a second copy of the disc (the PS3's Oblivion did that with 4.3 GB;
  Prince of Persia copies only 290 KB, so here it is correctness for the games
  that do). A chunk no longer copies 64 KB of base on a 512-byte write either.

Measured on the GTX 1060, Prince of Persia, 2400 frames, 4 GB greenzone:

| | before | after |
|---|---|---|
| state at frame 300 / 1200 / 2400 | 77 / 491 / 594 MB | 40 / 88 / 98 MB |
| greenzone anchor near 1190 | 188 MB | 78 MB |
| restore, anchor + deltas | 221 ms | 90-135 ms |
| 2400 frames straight | 80.6 s | 80.3 s |
| three rewinds to 1200, each replayed to 2400 | 309 s | 338 s |
| System RAM at the end, all four runs | identical | |

The one cost is the re-translation after a restore: the replayed frames run
about 12% slower while the code the game is running is translated again. Not
a hitch - it is spread over the frames - and the trade the user asked for.

The gate, with the disc inserted, 600 frames: native deterministic, native ==
sandbox (15,978,428 bytes of state), the audio leg, and the savestate leg -
save+load around EVERY frame changes nothing, which is StateLoaded's flush
exercised six hundred times. Two build facts on the way: the native build
wants libssl-dev (curl), and a machine with libvulkan-dev made xemu's
configure build the Vulkan renderer, which needs GL headers the headless
reference has not - the vk dependency is now gated on the opengl option
(patch 0001), which the reference disables.

## Where a frame's time went, and the idle loop that halts (2026-09-18)

Sampled in the sandbox (gdb interrupted from outside every 80 ms, PCs
symbolised against the guest ELF): 43% in translated code, and about 40% in
the exec loop's own entry and exit - cpu_test_interrupt alone 18%. Counted
per frame: 8.34 million guest instructions every frame (500 MIPS / 60), and on
Prince of Persia's menus the exec loop entered 2 million times a frame, four
instructions a trip, at two kernel addresses:

    8001b02e  sti
    8001b02f  nop
    8001b030  nop
    8001b031  cli
    8001b032  cmp [ebp],ebp          ; a DPC queued?
    8001b035  je  8001b043
    ...
    8001b043  cmp dword [ebx+0x2c],0 ; a thread ready?
    8001b047  je  8001b02e

KiIdleLoop. The Xbox kernel never halts: an idle console spins here, and here
every instruction of the spin is emulated - 8 of the 8.3 million on a menu
frame - with sti ending a translation block twice an iteration. Roughly half
the movie's instructions were the machine waiting. Neither MMIO polling nor
timers (two other theories, both counted and discarded) had anything to do
with it.

So the driver turns the loop's first nop into hlt (`idle_patch_try`, by byte
pattern - kernels differ). Interrupts are the only thing that ends the spin,
and a halted processor wakes on exactly those, so icount moves the clock to
the interrupt's instant as the spin would have; rdtsc and every timer read the
same, and the game runs the same: screenshots at 600, 1200, 1800 and 2400
pixel-identical to the unpatched core, the audio stream byte-identical, native
== sandbox, the gate's four legs green. RAM differs from the unpatched run in
12.7 KB of 64 MB - the kernel's own stack and eip at the moments interrupts
land.

The one trap, which cost a stopped machine: the patch may not be in place
for the loop's FIRST pass. The kernel enters KiIdleLoop during init with the
init thread already ready and every IRQ masked at the PIC (0xff); the spin
finds the thread, a halt waits for an interrupt that cannot come (stopped
dead at instruction 25,356,977, measured). And the PIC comes out of reset
OPEN (0x00), so "unmasked" alone says nothing: the patch waits for the mask
to have been closed by init and opened again, which only the init thread
does, after that pass. `idleSkip` (default on) is the setting; it is part of
the machine.

| GTX 1060, Prince of Persia | before | after |
|---|---|---|
| 2400 frames straight | 80.6 s | 44.9 s |
| frames 1200-2400 of that | 29.0 s | 13.6 s |
| Linux sandbox, headless, 1200 frames | 39.9 s | 20.6 s |

Also measured and rejected: the warp governor at 100 us instead of 10 us
gains 6% and changes 4 bytes of machine state (the green threads' rotation
reaches the APU), so it stays.

Then the "replay after a restore is three times slower" that every core
showed, the original included (86 s against 29 s for frames 1200-2400) - and
which the GL rebuild, the translation flush and the halt had nothing to do
with (each switched off in turn: 127, 134, 122 s for the replayed 1200). The
straight runs simply had no greenzone: chimera-run keeps the history only
when a seek, a rewind or a history flag asks for it, and what TAStudio pays
every frame is the CAPTURE. On Windows it doubled the frame: 1200 frames 29.5
s without the history, 60.5 with it, 400 deltas at 34 ms each, where Linux
paid 22% with 1177 deltas at 0.9 ms. The difference is 66,940 RWSTACK pages -
274 MB of QEMU coroutine stacks, some 260 of them at 1 MB, a few kilobytes of
each ever used - which on Windows cannot be watched for writes and are READ,
against their shadows, at every delta. Patch 0018: 256 KB stacks and a pool
batch of 16. Windows greenzone cost +31 s -> +10.7 s per 1200 frames, the
delta save 34 -> 3.0 ms, and the stride tuner keeps 1039 of 1200 frames where
it kept 400; System RAM identical, the gate green. The residual 3 ms against
Linux's 0.9 is what stack there is left plus the epoch's VirtualProtect runs.



## The native determinism story (still true, prerequisite)

`waterbox/run-determinism-native.sh N` boots the real firmware (MCPX 1.0 +
Complex 4627 + xbox_hdd.qcow2, user-supplied, never in this repo) headless
for N frames twice from pristine copies and compares the full migration
stream byte for byte. PASS at 60 and 300 frames (5 virtual seconds,
~8MB of state).

Not the same claim as `run-gate.sh`'s own native-vs-native leg (which shares
one EEPROM across A and B rather than copying it, since that leg is also
proving native == sandbox against that same shared file). 2026-09-20, while
proving the mode B fix below: `run-gate.sh 600` (real firmware) diverged once
- `FAIL: native runs differ`, byte 5322684 of a ~10.8MB state - then PASSed
twice more on immediate retry with the identical script and a fresh
directory, and the original (unfixed) script also PASSed on its one 600-frame
run. Ruled out: EEPROM mutation (a single 600-frame native run leaves
`eeprom-master.bin` byte-identical, checked directly). Not ruled out: this
looks like a rare, pre-existing native/native flake at a frame count
`run-determinism-native.sh` has never been run at (60 and 300 only, above),
unrelated to the mode B directory fix - it reproduced under both the fixed
and the unfixed script and did not reproduce on retry either way. Flagging
for whoever next touches determinism; not chased further here.

What it took - each of these was found by an actual diverging byte, in
order, and lives in patches/ + waterbox/:

1. Frame boundary: one 16.667ms QEMU_CLOCK_VIRTUAL slice per frame under
   `-icount shift=0,sleep=off -rtc base=2000-01-01,clock=vm`. icount sleep
   MUST be off: sleep=on warps by measured host time. shift=0 (1ns per
   instruction, a 733MHz-class machine) is not a luxury: the 2BL's SHA-1
   over the kernel and the byte-wise decompression legitimately burn
   billions of instructions, and at shift=5 the boot takes half an hour of
   virtual frames.
2. cpu_ticks_offset/cpu_clock_offset are host-clock deltas saved into the
   state; on XBOX nothing consumes them (the TSC is virtual-clock derived
   upstream), so pre_save canonicalises them (patch 0006).
3. EEPROM: xemu mints it with real randomness. It is per-project persistent
   data; the gate mints once and copies per leg.
4. The APU frame thread paced EP frames against the host clock and the SDL
   audio queue; headless it is a QEMU_CLOCK_VIRTUAL timer at EP_FRAME_US
   (patch 0004). Voice workers pinned to 1.
5. The nv2a pfifo thread consumed pushbuffers at host speed; headless a
   kick arms a drain timer at virtual-now and the drain runs from the main
   loop (patch 0005). Draining synchronously inside the kicker's MMIO stack
   deadlocks: pgraph work can longjmp back to the CPU loop and leak locks,
   and pgraph_write holds pfifo.lock + pg->lock. The thread's bql_lock
   dances become conditional on bql_locked().
6. Disk I/O completed at host time; block/chimera-latency.c (copied in,
   wired by patch 0003) makes every request complete at the NEXT FRAME
   BOUNDARY - the vm_stop the driver performs each frame. That instant is
   pure virtual time and, crucially, is reached identically by the native
   build (host-preemptive threads) and the sandbox (cooperative green
   threads), so the interrupt's position in the instruction stream cannot
   depend on either host storage or thread scheduling. A fixed mid-frame
   virtual deadline was tried first and worked natively, but in the sandbox
   the vCPU green thread never syscalls mid-slice, the thread-pool BHs
   starve to the boundary anyway, and the two sides diverge. Requests
   issued while the vm is stopped (realize-time geometry probe, savevm, the
   boundary itself) complete immediately. The 0..16.7ms quantized latency
   is also about what a real drive does.
7. The warp governor (driver): with sleep=off an idle guest's clock leaps
   to the next deadline, overtaking in-flight I/O in host-dependent ways; a
   permanently pending 10us virtual timer bounds every leap.
8. All periodic timers advance by ABSOLUTE deadline (re-arming off "now"
   accumulates callback lateness = host timing), and the frame boundary
   callback calls vm_stop(RUN_STATE_PAUSED) while it still holds the BQL -
   the rr thread computes instruction budgets under the BQL, so not one
   instruction runs past the boundary.

Debug lore: scripts/analyze-migration.py decodes the state stream; diffing
two runs' JSON names the diverging device instantly. `-Ddebug_mutex=true`
records file:line of every mutex's last taker. Watch for orphaned qemus
holding qcow2 write locks after killed runs - they make later runs hang at
startup, which looks exactly like a new deadlock.

## Build facts discovered so far

- meson 1.5.1 / ninja 1.11.1 / python 3.12 on the box; guest toolchain at
  extern/chimera-common-minibox/build/meson-cpp (guest_cpp=true build,
  libstdc++ sysroot present).
- QEMU subprojects that matter: berkeley-softfloat-3, berkeley-testfloat-3,
  keycodemapdb, tomlplusplus, xxhash, nv2a_vsh_cpu, dsp56300 (M3). All meson
  wraps (network fetch at setup). The roms/* git submodules are other-machine
  blobs xbox never uses - left uninitialised.
- xemu's own UI (ui/xemu*.c, imgui, SDL3) hosts qemu_main on a second thread
  and owns main(); the port replaces that layer entirely.
- Rust in QEMU 10.2 is optional and stays off.

## Internal resolution is a machine setting, and it is declared as one (2026-09-21)

Chimera issue #122 asked for xemu's Internal Resolution and Aspect Ratio as
project settings, and asked the right question: if a scaled render writes
different bytes to Xbox RAM, can a TAS still be reproduced when the value is
held constant? The answer is yes, and it was measured before it was declared.

**The measurement.** Native reference, Prince of Persia The Sands of Time, the
GL renderer on this machine's llvmpipe, `CHIMERA_RAM_OUT` and the migration
stream, 600 frames:

| run | surface_scale | RAM (64 MB) md5 | state md5 |
| --- | --- | --- | --- |
| A | 1 | 6aa4fc596690 | a813ec0a65d4 |
| B | 1 | 6aa4fc596690 | a813ec0a65d4 |
| C | 2 | c61d7eb41350 | 2f568e06659b |

A and B are byte-identical (the instrument against itself first, docs/gates.md
H). C differs from A in 1,571,601 bytes of RAM. That is the corner
decimation `surface_copy_shrink_row` does when a scaled surface is downloaded
into the UMA (docs/graphics-settings.md in chimera had read the code and said
so; this is the number). The sandbox agrees: `run-wbx --settings` with
`{"internalResolution":"2x"}` gives 2f568e06659b, 3x gives f263f14fbabe, and
the same 1,571,601-byte difference between 1x and 2x.

So it is (C) under Sergio's rule: an internal core setting, applied by the
core's own implementation (`g_config.display.quality.surface_scale`, read by
`pgraph_gl_reload_surface_scale_factor` when the renderer creates its
surfaces), pinned by the project and cited by the movie, and its declaration
says in as many words that a movie recorded at one value needs the same value
to play back. That is exactly what the reporter proposed ("if I choose 2x it
will always be 2x for this project"), and it is fine: a constant is
reproducible. What is NOT fine is changing it on an existing project, which
is a structural edit like any other setting - the greenzone goes, the inputs
stay, and on this core they may no longer sync.

**Aspect Ratio is not a core setting here.** xemu's `display.ui.aspect_ratio`
is consumed by `ui/xui/gl-helpers.cc` (the window blit) and by nothing under
`hw/`; the headless build compiles no `ui/xui` at all (zero entries in the
guest's compile_commands.json), so in this core the value is inert. The
frontend's Display configuration already chooses the aspect ratio (the
system's 640x480, a custom ratio, a custom size, 1:1), which is the same job.
Not declared.

**What changed.**

- `internalResolution` (1x / 2x / 3x) in waterbox.config and Init.
- The declared frame and `CHIMERA_MAX_H` grew from 1920x1080 to 1920x1440, so
  3x of the common 640x480 mode reaches the frontend. A presented frame larger
  than the buffer (a 720p mode at 2x) falls back to the VGA view of RAM, the
  machine's own-size picture - said in the config's comment.
- `run-wbx --settings F` mounts a settings JSON the way the frontend does,
  which is what lets a leg drive a setting at all.
- The `gpu:internalResolution` leg (XBOX_GPU=1 + XBOX_DVD_PATH): 1200 frames
  at 1x, 2x and 3x must be three different machines and three pictures of
  640x480, 1280x960 and 1920x1440; and 2x under the NULL renderer must leave
  the base leg's machine byte for byte, which protects the deterministic
  machine from the setting. 1200 and not 600: at 600 the game is still loading,
  no surface is bound to the scanout, and GetVideoBgra falls back to the RAM
  view at 640x480 whatever the scale (measured: 2x at 600 frames read back
  640x480, at 1200 frames 1280x960). Negative control: with the assignment in
  Init removed, 2x at 600 frames produced the 1x state a813ec0a65d4.

**A trap met on the way.** `waterbox/xemu-waterbox.c` is COPIED into
`extern/xemu/ui/` by `apply-patches.sh`, and the build compiles the copy. An
edit to the source under waterbox/ followed by `ninja` builds the old driver,
and the first three sandbox runs at 1x / 2x / 3x came out byte-identical for
that reason - which looked exactly like a setting that never reached the core.
Copy, then build.

## The frame-0 anchor was the one state nobody had loaded (2026-09-21)

Chimera issue #126 was reported and fixed on PCSX2: a bridged core stores the
host's GL context id beside its GL objects and rebuilds when the stored id no
longer matches the live one, and the guard `if (stored != 0) rebuild` skips
exactly one state - the greenzone's frame-0 anchor, which is taken right after
Init and before any frame advance, so it is the only state in a session that
carries the static's initial zero while a renderer's objects already exist.
TAStudio goes to a frame by loading the state BEFORE it and emulating one
forward, so frames 0 and 1 both load that anchor: whatever is wrong with it is
what a person sees when they play their movie from the beginning.

This core was checked against that, and what it turned up is not what was
looked for.

**The GL hole is NOT open here, and measuring said so before reasoning did.**
`pgraph_gl_check_context` holds the identical comparison - `if
(s_chimera_gl_context != 0 && ...)` - but it is reached during **Init**, not
first at a frame advance: `nv2a_reset` drains the pfifo in place in the chimera
build (`nv2a.c`, the `#else` branch of the `CONFIG_SDL` fork), the drain calls
`ops.process_pending`, and that calls the check. So the id is already recorded
by the time the anchor is taken. Measured with the guard left exactly as it was:
restoring the frame-0 anchor rebuilt anyway, and said `chimera: GL objects came
from context 6723578060911712476, now 6723577927386680121` - a stored id that is
not zero. (Recording the id in Init is what the PCSX2 commit rejects as a FIX,
because it lands in the sealed baseline; it is harmless as an accident here only
because the check rewrites the static on every drain, dirtying the page, so
every state carries the id as a delta after all.)

**What IS open is worse, and the same one state.** Loading the frame-0 anchor
ABORTED the core:

    Assertion failed: !runstate_is_running() ||
      (current_cpu && cpu_in_serial_context(current_cpu))
      (accel/tcg/tb-maint.c: tb_flush__exclusive_or_serial: 784)

`StateLoaded` flushes the translated-code buffer, because that buffer is
invisible memory and after a load it describes the machine that was replaced.
The flush wants the machine stopped. Between frames it IS stopped - but the
runstate is guest memory like everything else, so what it says after a load is
whatever the loaded state said. Every state taken at a frame boundary says
paused, because `run_one_frame` stops the machine there. The anchor is taken
right after Init, where `qemu_init` has started the machine and no frame has
stopped it yet, so it is the one state that comes back saying RUNNING. So: an
xemu project whose movie is played from frame 0 or frame 1 in TAStudio killed
the machine, every time, and nothing had ever loaded that state to find out.

The fix is one line in `StateLoaded`: the machine really is stopped here, so say
so before the flush. The runstate then agrees with reality after every load
rather than after all but one.

**The StateLoaded flag was added anyway**, so that every bridged core holds the
same shape and the guard says what it means rather than relying on when
`nv2a_reset` happens to drain the pfifo - which nothing tests and which would
open the hole silently if it moved. Being honest about it: **its absence cannot
be observed on this core**, so there is no leg that goes red without it
(docs/gates.md, B). What was done instead is a POSITIVE control - a build whose
guard was `if (after_load && ...)` alone, with the `stored != 0` clause removed
- and it rebuilt on both restores, which proves the export reaches the renderer
and that the flag carries the decision on its own.

**Measured**, `chimera-run --gpu --greenzone 4096 --rewind-loop N,1` on Prince
of Persia: The Sands of Time under `CHIMERA_GL_TRACE=1
CHIMERA_GL_STATEAUDIT=1`, counting the bridge crossings on the frame after the
restore (an idle frame of this machine is 1 call):

| restore to | before | after |
|---|---|---|
| frame 0 (the anchor) | **the core aborted in tb_flush** | 536, and it rebuilt |
| frame 2 (an ordinary state) | 536, and it rebuilt | 536, and it rebuilt |
| the guard with `\|\| after_load` removed, frame 0 | 536, and it rebuilt | - |
| the guard as `after_load` ALONE, frame 0 | - | 536, and it rebuilt |

The leg is `gl:rebuild-at-zero` in `waterbox/run-gate.sh` - the first leg there
that goes through the engine, because the engine is what mints a context id and
takes a greenzone anchor; `run-wbx --rerecord` calls `wbx_load_state` directly,
never `StateLoaded`, and its native half answers context id 0, so neither could
ever have witnessed this. NEGATIVE CONTROL: run against the package built before
this change it FAILS by name - "restoring the frame-0 anchor killed the machine:
Assertion failed: !runstate_is_running() ..." - and passes after. Whole gate with
a disc and `XBOX_GPU=1`: 6 PASS, 0 FAIL, 2 SKIP.

**What the leg does not stand in for** (docs/gates.md, E): llvmpipe is not a
driver, and a rebuild that RUNS is not a picture that is right. No wrong picture
was ever reproduced here on any core. It also needs the firmware and a disc, so
it SKIPs on a public runner - see the table below.

## The gate's own GL host had no case for the context id (2026-09-21)

Found on rpcs3 (its b1b88fe) and checked here the same morning, with the same
result. `waterbox/gl-host.c` is the host half of the GPU bridge that THIS
repository's `run-wbx` hands `core.wbx` under `CHIMERA_GPU=1` - the sandbox
flavour of the gpu leg. It had no case for `GL_OP_CONTEXT_ID`, the opcode
that exists so `pgraph_gl_check_context` can tell that the GL names it holds
belong to a context that is gone (chimera issue #43), for as long as the
opcode has existed. The default arm printed `opcode 4 has no case` and
returned 0, and 0 is the contract's "cannot tell": the renderer concluded
nothing had moved and kept the names. Chimera's real host (gl_bridge.cpp)
answers the opcode and the native reference drives EGL itself, so neither the
frontend nor the native flavour was affected; the harness that stands in for
the frontend was.

**Measured before anything was changed.** The gate's gpu leg, 600 frames of
the dashboard on llvmpipe, sandbox flavour: the line printed **920,292 times**
in one run - `pgraph_gl_check_context` asks on every pfifo drain - and the leg
PASSED, because the machine state it compares across flavours does not carry
the bridge's answers. With the case present the 37,567,268-byte state is
byte-identical to the run without it: nothing was lost from the command
stream, only the answer to the one question that makes a restore safe. Absent
was indistinguishable from working (chimera docs/gates.md, mode C). 920,292
lines a run is also why nobody read them.

**The fix is rpcs3's, all three parts.** The case answers an id minted the way
the engine mints it (pid and a high-resolution counter carry the per-process
entropy; `time()` alone would hand two runs in the same second the SAME id);
the host mints again on every state load through `chimera_gl_host_state_loaded`,
which run-wbx calls at its `--rerecord` load, because chimera's host does
(`ce_gl_state_loaded`; this core declares no `video.rebuildOnStateLoad`, so it
rebuilds). The default arm COUNTS as well as logs, caps its own chatter at
eight lines, and `chimera_gl_host_unhandled` hands the count to run-wbx, which
prints it at the end. And `bridge_answered` in run-gate.sh fails the gpu leg
when `leg-gpu-wbx.log` carries the line, before any state is compared.

One more thing in run-gate.sh: it used to build `build/run-wbx` only when the
file was MISSING, so a runner left over from before a change to gl-host.c
would have kept the gate's gpu leg behind the old dispatcher. It now rebuilds
when either source is newer than the binary.

**Proved by breaking it.** With the case label changed to a number nothing
sends (the gate rebuilt run-wbx itself, from the stale check above), the full
gate with `XBOX_GPU=1` said:

    FAIL: gpu leg - the GPU bridge had no case for opcode 4 and answered 0 (leg-gpu-wbx.log)

With the case back: `PASS: gpu leg - the GPU drew, native == sandbox on this
driver, and every opcode the guest sent had a case`. Gate at the commit, `XBOX_GPU=1 run-gate.sh`: 6 PASS, 0 FAIL, 3 SKIP; the
negative control had the gpu leg as its failure. That negative-control run
also reported `native runs differ` in the base leg - virtual clocks
1001010232 ns against 1001010000 ns - while three gates and two builds
shared the machine; run alone, the same binaries agree, and did again here.
The native reference was not touched by this change; it is noted because a
gate started beside other heavy work can say that.

**Not run here.** `gl:rebuild-at-zero` and the input leg need `XBOX_DVD_PATH`,
and this machine holds no Xbox disc today, so they SKIP by name.

**What this does not establish** (gates.md, E): the dashboard on llvmpipe is
neither a game nor a driver. The leg proves the dispatcher answered every
opcode the guest sent, not that a picture is right on real hardware.

## What the GPU drew was not in a state (2026-10-08; chimera issue 190)

The report was a wrong picture for a moment after every load from the
greenzone (chimera issues 187 and 190), and it was first answered with a
window of kept pictures in the engine. Measured on a GTX 1060 it turned out to
be this core: the first frame drawn after a load showed the previous frame's
picture in Soulcalibur II, and Prince of Persia: The Sands of Time showed
leftovers of the boot logo and then black for five frames. Through llvmpipe
the boot animation comes back black for one frame, which is how it is tested
here.

**Why.** Under TCG the GL renderer writes a surface into the console's RAM
only when the processor reads it (`surface_access_callback`); until then the
picture is in the driver and RAM holds what was there before. A sandbox state
is the machine's memory. A load mints a new GL context (chimera issue 43), the
renderer throws its objects away and rebuilds them from that memory, and every
surface drawn and not yet read is gone: the buffer about to be flipped, a
render target a later pass samples, the half of a frame already drawn.
Upstream writes them out before its own savestates (`nv2a_vm_state_change`,
`RUN_STATE_SAVE_VM`); a sandbox snapshot runs no such hook - the same gap the
context id closed from the other side.

**Decided by Sergio, 2026-10-08:** "fix it in the xemu core" (over a longer
window in the engine, or leaving it).

**What was done.** Chimera's engine has a second optional export beside
`StateLoaded`: `StateSaving`, called before every state it takes and for no
frame it does not store. The driver answers with
`nv2a_chimera_flush_surfaces` (patch 0019), which is upstream's
`pre_savevm_trigger` and `pre_savevm_wait` serviced on the calling thread, as
the display read is. Nothing else changed: the rebuild already read
everything back from RAM.

**Measured** (Chimera's `chimera-run --settle-probe`, a state on every frame
so the load lands on the frame before; `CHIMERA_NO_STATE_SAVING=1` is the
engine leaving the core untold, the control):

- boot animation, llvmpipe: untold, the first frame after the load is black;
  told, all six compared are exact;
- Soulcalibur II, GTX 1060: untold, 90% of the first frame's pixels differ;
  told, exact - and through the frontend with TAStudio, kept pictures off,
  every picture right, the frame after an edit among them;
- Prince of Persia, GTX 1060: untold, five frames wrong; told, frames 1, 3
  and 5 on exact, frames 2 and 4 off by one level in most pixels (half a
  percent by more than 8, none by more than 22). A render target comes back
  as a texture read from RAM, which is not sampled quite as the surface was;
  upstream's loadvm empties the surface cache the same way. Not chased;
- the machine: 300 frames told every frame, every seventh, and only at the
  end leave the same RAM and the same picture byte for byte;
- the cost: about 5.6 ms a capture on that card. The engine's history weighs
  a capture against a frame, so a run takes the same time and keeps a state
  every 4 frames of a 3D scene where it kept one every 1 or 2.

The leg is `gl:picture-after-load` in `waterbox/run-gate.sh`.

Running the gate for this with Soulcalibur II in the drive failed
`gpu:internalResolution` on its size half - "640x480 / 640x480 / 640x480" -
with the setting working. The leg read the picture at frame 1200, where that
game is still playing its intro film and no GPU surface scans out; the disc
it was written against had started drawing by then. The size is now asked of
the boot animation at 260 frames (1280x960 at 2x, 1920x1440 at 3x), which
every disc shows; the machine-state half still runs to 1200.

**What it does not establish.** Two games and a boot animation. A state taken
by an older package has RAM without the surfaces and loads as it always did.

## What CI runs, and what it does not (2026-09-20)

Chimera's `docs/gates.md` calls this failure mode G: *whatever CI does not run
is not gated, whatever the script says.* The rule it sets is that the gap is
written down rather than discovered, and that **if CI cannot run a leg,
somebody owns running it, and the PLAN.md says who and when.** This section is
that record. It is a proposal for Sergio where it says so.

`.github/workflows/chimera.yml` substitutes one line -
`echo "SKIP emulation legs: no Xbox bios on a public runner"` - for
`waterbox/run-gate.sh` (239 lines). `waterbox/tests/run-frontend.sh` (228
lines) is not mentioned at all. So of ELEVEN legs - nine, plus
gl:rebuild-at-zero since 2026-09-21 and gl:picture-after-load since
2026-10-08 - CI runs none.

| Leg | Where | CI | Needs |
| --- | --- | --- | --- |
| both flavors build from a clean checkout | workflow | RUNS | nothing |
| the guest is sandbox-clean (`check-wbx.sh`) | workflow | RUNS | nothing |
| the package loads in the real frontend (contract tests) | workflow | RUNS | nothing |
| native:deterministic | run-gate.sh | no | mcpx + bios + hdd |
| native == sandbox | run-gate.sh | no | mcpx + bios + hdd |
| audio (byte-equal; plus "is sound" at 600+ frames) | run-gate.sh | no | mcpx + bios + hdd |
| savestate round-trip | run-gate.sh | no | mcpx + bios + hdd |
| input (START on pad 1 reaches the machine) | run-gate.sh | no | + a disc, 1200+ frames |
| gpu (a real driver draws, native == sandbox) | run-gate.sh | no | + a disc, `XBOX_GPU=1`, an EGL context |
| gpu:internalResolution (2x and 3x are different machines and bigger pictures; nothing under the null renderer) | run-gate.sh | no | + a disc, `XBOX_GPU=1`, 1200 frames |
| gl:rebuild-at-zero (the frame-0 anchor restores and rebuilds) | run-gate.sh | no | + a disc, chimera-run and an installed package (`CHIMERA_ROOT`) |
| gl:picture-after-load (the frame drawn right after a load is the picture it was; untold, it is not) | run-gate.sh | no | the same, and a chimera-run with `--settle-probe` |
| gl:state-after-load (a state taken right after a load is taken, and the machine goes on) | run-gate.sh | no | the same as gl:rebuild-at-zero |
| boot:frontend | tests/run-frontend.sh | no | mcpx + bios + hdd + a disc |
| gpu:frontend | tests/run-frontend.sh | no | the same |
| keybinds | tests/run-frontend.sh | no | the same (the bindings are adopted when the package LOADS, which needs a booted machine) |

### Why, specifically

**Content, not cost.** This core's blocker is not a runner's minutes; both
flavors already build in the job, which is the expensive part. It is that an
original Xbox has no HLE bios: nothing executes a single instruction without
an MCPX boot ROM and a flash ROM, and neither may be distributed. There is no
subset of the gate that runs without them, and that is measured rather than
assumed - 2026-09-20, `XBOX_FW_DIR` pointed at a path that does not exist, on
a cleared `build/gate`:

```
PASS: native deterministic at 60 frames
FAIL: the sandbox run wrote no machine state
FAIL: a run produced no audio samples at all
FAIL: a 60-frame sandbox run wrote no machine state
SKIP: input leg ...
SKIP: gpu leg ...
```

Four legs red and one PASS that is not a real one: two native runs that both
failed to boot are still identical to each other. Two things fell out of that
run:

- **The native reference does not mind a missing boot ROM.** The sandbox said
  "mount mcpx: cannot open the file to mount"; the native flavor said nothing
  at all and ran. Absent reading as fine, which is gates.md mode C. FIXED
  2026-09-20: `run-gate.sh` now greps every native leg's log for xemu's own
  "Failed to open BootROM/flash/hard disk" line and fails the leg loudly when
  it is there, instead of trusting an exit code xemu hands back as 0 either
  way.
- **`build/gate` is never cleared, so a leg whose run DIES compares the
  previous run's files and passes.** Same command, same missing firmware, the
  only difference being a `build/gate` left over from a good run: the
  savestate leg printed `PASS: savestate leg - save+load around every frame
  changes nothing` while all three of its sandbox runs had just died. On a
  cleared directory the same leg says `FAIL: a 60-frame sandbox run wrote no
  machine state`. That is gates.md mode B, in the one script whose job is to
  not do that. FIXED 2026-09-20, structurally rather than by adding a clear
  step someone can forget to run: every leg now gets its own subdirectory
  under `build/gate` (`base/`, `savestate/`, `input/`, `gpu/`), wiped and
  recreated the instant that leg starts, so no leg can ever compare against
  another leg's or another run's leftover output. `eeprom-master.bin` moved
  to `build/gate/shared/`, its own directory that no leg-wipe ever touches,
  because it is minted once on purpose and is per-project persistent data,
  not a leg's output. Reproduced before the fix (dirty `build/gate`, no
  firmware): the savestate leg PASSed while all three of its sandbox runs had
  just died, exactly as above. Same conditions after the fix: `FAIL: a
  60-frame sandbox run wrote no machine state` - the false PASS is gone, and
  manually clearing `build/gate` before a run is no longer necessary.

That is different from rpcs3, whose blocker IS cost, and whose first four legs
need no content at all. Do not read xemu's gap as the same problem.

**The disc is a second, separate condition**, and for the frontend gate it is
not the content that is the reason. Chimera starts a machine when it is given
a ROM; `--core` registers a package and nothing more. A bios-only Xbox boots
to the dashboard perfectly well, but there is no file to hand the frontend, so
every frontend leg would look at `NullCore`. Until Chimera can be told on the
command line to boot a machine that needs no rom, the frontend gate needs a
disc even to ask its non-disc questions. That one is fixable in Chimera, and
it is the cheapest way to move three legs out of this table.

### What a person needs in hand

Five minutes, not an archaeology exercise. Lay the firmware out exactly like
this and point `XBOX_FW_DIR` at the top of it (the default is
`~/xbox-roms/Xbox BIOS`, which is where it sits on the development machine):

```
$XBOX_FW_DIR/
  MCPX Boot ROM/mcpx_1.0.bin            512 bytes,  md5 d49c52a4102f6df7bcf8d0617ac475ed
  Flash ROM (BIOS)/Complex_4627v1.03.bin  1 MiB,    md5 21445c6f28fca7285b0f167ea770d1e5
  Hard Disk/xbox_hdd.qcow2              632 MB, a formatted retail HDD image with a dashboard on it
```

The names are literal - the gate writes them into the xemu TOML verbatim,
spaces and parentheses and all. A different flash ROM revision is fine for
booting but changes the machine, so a gate run that used one is not comparable
with a gate run that used `Complex_4627v1.03`: say which one when reporting.

Then, for the input, gpu and all three frontend legs, `XBOX_DVD_PATH` pointing
at an Xbox disc image. Any booting retail title does; the input leg wants one
that polls the pad, which a game does around frame 974 and the dashboard never
does at all.

Full local run:

```
# no manual clearing needed any more - see the mode B note above
XBOX_FW_DIR="$HOME/xbox-roms/Xbox BIOS" XBOX_DVD_PATH=/path/to/game.iso XBOX_GPU=1 \
  MINIBOX_DIR=~/chimera/extern/chimera-common-minibox waterbox/run-gate.sh 1200
XBOX_FW_DIR="$HOME/xbox-roms/Xbox BIOS" XBOX_DVD_PATH=/path/to/game.iso \
  waterbox/tests/run-frontend.sh
```

1200 frames, not the default 60: below 600 the audio leg is correctly silent
and below 1200 the input leg has nothing to press against.

### Who owns running them, and when (proposal for Sergio)

The legs CI cannot run are run by hand, on the development machine that holds
the firmware, and the result is pasted into this file under a dated heading -
one line per leg, plus which flash ROM and which disc. That makes "when did
this last actually execute?" a question with an answer, which is the whole
point of the rule.

Three occasions, chosen because they are the moments this repo actually moves:

1. **Before a submodule pin bump lands** - a new QEMU is the change most likely
   to alter the machine, and the byte-equality legs are the only thing that
   would notice.
2. **Before a release is cut** (a dated `nightly-*`, or any tag a movie could
   cite). A movie cites a package; a package nobody ran the gate against is a
   citation with nothing behind it.
3. **After any change to the savestate format, the GPU bridge, or vsched** -
   the three subsystems whose faults the byte-equality legs catch and the
   build-only CI cannot.

Not "every push": the firmware is one machine's, and a rule nobody can keep is
worse than a rule that names its three occasions.

## The GL wrapper generated again, and a build that had not seen it (2026-10-09)

miniBox's generator copied every `glGetString` answer into one buffer, so a
renderer holding its vendor and its version held the version twice (miniBox
bd8daaf gives each name and index a place of its own). This core keeps the
generated guest half in the repository, so it had the old one until it was
generated again: `waterbox/generated-gl/gl-bridge-guest.cpp` is the
generator's output at miniBox bd8daaf for the same 115 entry points.

Two things came with it. The generator has answered `chimera_gl_context_id`
itself since it learned the question, and this core's copy predated that and
answered it in `gl-shim/gl-bridge-cshim.cpp` from a pointer kept for the
purpose; that answer is gone, the generated one is the definition. And the
ops header was NOT replaced: regenerated it would say the list is 752
entries long where it says 190, the guest would then refuse any host that
knows fewer, and the gate's own host half (`generated-gl-host`) knows 190.
Every opcode this core uses is below 190 either way.

**The build that had not seen it.** `build-package.sh` configured the guest
(and so ran `apply-patches.sh`, which copies our sources into the tree) only
when no build existed. On a configured tree the regenerated wrapper was
"built", packaged, and measured on a GTX 1060 as identical to the published
core - which it was, being the published core's wrapper. Noticed only
because the tree was looked at. `build-package.sh` runs `apply-patches.sh`
every time now, and the copy keeps each file's own time so that nothing
unedited is compiled again; an edit to a copied file reaches the next
package build (tried: `det-pow.c` touched, rebuilt).

On the real new build: core gate 9 of 9, frontend gate 3 of 3; on the card,
twelve frames after a load exact and frame 2499 of the test game the same
picture as the published core.

## The Vulkan renderer (2026-10-12; chimera issue 248)

The Renderer setting has a second value, `vulkan-hw`: xemu's own Vulkan
renderer, on the Vulkan device Chimera hands a core through miniBox's Vulkan
bridge. `opengl-hw` is still the default. All of it is `patches/0020` and
about sixty lines of the driver; the patch's own text says what each part is
for.

**What it took, in the order it was met.**

- *The build.* xemu's meson builds glslang, volk, SPIRV-Reflect and the
  Vulkan Memory Allocator as subprojects, and that works in the sandbox
  build as it is. Only Vulkan itself is declared by hand (the headers are
  miniBox's), and volk had to be kept from finding the build machine's
  headers, which put `/usr/include` in front of the sandbox's C library.
- *No window.* Upstream shares the finished frame with an OpenGL context
  that draws the window. Here the frame is copied to a buffer and read back.
- *No pfifo thread.* The Vulkan renderer's waits had to do the pending work
  themselves, as the OpenGL renderer's do since patch 0009; without that the
  machine stopped with every thread waiting.
- *Mapped memory.* Upstream keeps 200 MiB of indices and 1.3 GiB of inline
  vertices mapped, which costs a desktop nothing until it is touched.
  Through the bridge a mapping is as many bytes of the machine's own memory,
  so those are 8 and 32 MiB here, and a draw too large for them stops the
  machine with an assertion. Nothing has reached that yet.
- *On the real card, a crash that software Vulkan did not show.* The probe
  of the GPU's properties asked for coherent memory, found no such type
  (the bridge has none), and passed "none" (-1) to the driver as the type's
  number. lavapipe took it; a GeForce's driver read past its table and ended
  the whole frontend.

**After a load.** Every load is a new Vulkan device, and the renderer is
made again from the console's RAM, as the OpenGL one is: what the GPU drew
is written into RAM when Chimera says a state is about to be taken.

That start-up ran once on a desktop and runs after every load here. On the
GTX 1060 it cost 1.0 s a load at first. What it was made of, largest first:
compiling the shaders again (their SPIR-V is now kept by their text); the
bridge's copy of 176 MiB of buffers that held nothing yet (miniBox c1ee3e6
leaves that out, for every core); a copy of the console's 64 MiB of RAM
into the vertex buffer (RAM is marked as changed instead, and copied as it
is drawn from); stopping and starting the shader compiler; a table of fifty
thousand shader modules made and walked. Timed with the processor's cycle
counter around each piece of the start-up - not with counters kept in the
machine's memory, which every load puts back to what the state held.

**Measured on a GeForce GTX 1060** (Windows, `chimera-run.exe`, Chimera
f122581, a quiet machine).

- Soulcalibur II, 3000 frames with a Start press at frame 1500 (into the
  demo fight): 77.9 s with Vulkan, 73.0 s with OpenGL. Five pictures
  compared, two of them consecutive frames of the fight: identical, pixel for
  pixel. The console's RAM differs in 527 bytes.
- Prince of Persia: The Sands of Time, 4600 frames with no input: 63.7 s
  with Vulkan, 65.2 s with OpenGL. Four pictures: identical but for one
  pixel in one of them. RAM differs in 345,158 bytes.
- So the renderer is part of the machine, as the graphics driver already
  was: what the GPU draws goes back into the console's RAM, and the two do
  not round every pixel alike. A movie made with one renderer is not
  promised to play back with the other.
- Frames drawn right after a load: in Soulcalibur II's fight, twelve of
  twelve are the frames first drawn (six from states of frames nobody had
  looked at), and with the core left untold the first is wrong, as it should
  be. In Prince of Persia four of six are exact and two differ faintly
  (half a percent of pixels by more than 8 levels) - frame for frame what
  the OpenGL renderer does there, with the same numbers.
- Eight rewinds of 250 frames end on the memory and the picture of a run
  that only takes the states.
- A load costs 0.31 s with Vulkan and 0.19 s with OpenGL (400 frames with a
  state saved and loaded around every one, against 400 that only save).
- At 2x and 3x Internal Resolution the boot animation is OpenGL's picture,
  and Soulcalibur II's fight is the same scene but less sharp than
  OpenGL's (3% of pixels differ at 2x, 35% at 3x). xemu's Vulkan renderer
  uses a drawn surface as a texture at its drawn size only when the texture
  is the whole surface; otherwise it goes through the console's RAM at the
  console's size. That is upstream's renderer and was not changed.

**What is not proven.** Two games; no game played with input beyond one
press; nothing above 3x; the 128 MiB memory setting; Chimera's window (only
its command-line runner). A draw larger than the smaller buffers has not
been met and would stop the machine.

**The test script** has four new checks, `vk:bridge`, `vk:picture`,
`vk:rerecord` and `vk:picture-after-load`, on the boot animation through
`chimera-run`. Each was broken once on purpose and seen to fail. They need
the firmware and a disc, so CI skips them, like the two `gl:` checks
beside them.


## 2026-10-21: the GPU timer's alarm catches up at once (chimera#330)

Halo was stopped at frame 3 with "the core did not finish a frame in 20
seconds" on the reporters' machines (an RTX 3060 with an i7-14700K, an RTX
2080 SUPER with a Ryzen 7 3800X), and booted on Chimera builds from before
2026-10-19, when the frame watchdog came. Frame 3 is where the BIOS boots,
and it took about ten seconds of host time on the GTX 1060 machine here too.

Sampling where the stopped guest was (a temporary print in miniBox's stop
handler, with the code addresses on the guest stack, read with addr2line)
put every sample in `timerlist_run_timers`, firing the NV2A PTIMER alarm.
Counters showed 220,438,927 firings in frame 3, all at one virtual instant.
The BIOS sets the GPU's clock far ahead (TIME reads 0x0d23a18f_00000080
after it), while the alarm was left in an early 32-bit epoch (0x3e6_ffffffe0).
On each firing `ptimer_alarm_fired` moves the alarm forward one epoch, which
is still in the past, so it fires again - 220 million times until it passes
the clock. The hardware compares the low 32 bits of the time, so the alarm's
next crossing is in the first epoch after now.

Patch 0021 puts the alarm there at once when it is still behind after the
step: the state the firings reached, with the one interrupt they raised. The
pictures of a 7,200-frame Halo boot to its main menu are the same, frame for
frame at four points, as before the patch; the boot frame now takes a moment,
and 120 frames run with a frame limit of 0.3 seconds.

Test: `boot:ptimer`. The native reference counts the alarm's firings when
CHIMERA_PTIMER_FIRINGS is set; the gate's first native run must stay at or
below 100,000 in its frames. Without the patch 10 frames reported
220,438,927; with it, 1 in 10 frames and 17 in 60.

The full test run that went with it (`XBOX_DVD_PATH` = Halo, `XBOX_GPU=1`,
1200 frames, lavapipe for Vulkan): 13 passed and 1 failed. The failure is the
input step: Halo does not read the pad in frames 1000 to 1200, and START held
there leaves the same RAM with the core from before this change as well, so
the step wants another disc. (The commit message of the fix, written while
the run was still going, counted 12 and the two last Vulkan steps as not
reached; both passed.)

## The GL names a state holds (chimera#367, 2026-10-24)

miniBox's generator (96762cf, b7bc1a2) makes the guest keep the highest GL
name of each kind it has been given in its own memory, so every state holds
it, and tell the host where it is (GL_OP_NAME_MARKS). After a load Chimera
keeps every number up to those marks from new objects, which covers a state
taken by another process (a project opened again). This core keeps its
generated files in the repository, so they were generated again:
`generated-gl/gl-bridge-guest.cpp` (it also gains the mapped-buffer helpers
of 2026-10-19, unused here: xemu maps no buffers) and the gate's own host
half in `generated-gl-host/`, for the same 190 entry points, which now
answers the new opcode with nothing (and gains the guards for a function the
driver does not supply). `waterbox/gl-shim/gl-bridge.h`, the copy the build
falls back to when no Chimera is beside this repository (CI), is miniBox's
again. The gate rebuilds its runner when the generated host half changes,
not only `run-wbx.c` and `gl-host.c`: it had run the old runner, which said
it had no case for the opcode.

Gate: 13 passed, 0 failed, 2 skipped, with Prince of Persia: The Sands of
Time as the disc and the GPU legs on llvmpipe.

## A state taken right after a load waited for ever (chimera#765, 2026-12-09)

Reported on Windows with an RTX 3060 and Soulcalibur II: "Core stopped. Every
thread of the core is waiting, and none can wake the others", ten times in
one evening, each time with the GL renderer's "rebuilding" the last line the
core wrote. After it, loading the project and then a branch stopped the core
again every time.

**Why.** Before Chimera takes a state it calls StateSaving, and the driver
asks the GL renderer to write its surfaces into RAM (patch 0019): a request
set on the renderer's state, served inline (patch 0005), then a wait on that
state's event. The service runs process_pending, which is also where the
renderer rebuilds its objects the first time it is reached after a load
(patch 0011: the context moved). The rebuild frees the renderer's state and
makes a new one. The request went with the old one, and the event waited for
was in freed memory: nothing set it, and every thread waited. It needs a
state taken after a load and before anything drew: Chimera stores a branch's
state in its history as soon as it is loaded, so loading a branch from its
state did it every time.

**What was done.** Patch 0022. The flush looks at the context first, as the
Vulkan renderer's flush already did, so the request is made of the new
state. The other waits of that shape (a surface the processor reads, the
surface scale, shutdown, in both renderers) go through
`pfifo_service_pending_and_wait`, which does not wait when the service
rebuilt a renderer. That second half was found by reading the code; no run
here reached it.

**Measured** (chimera-run, llvmpipe, the reporter's project and firmware,
Soulcalibur II, Chimera 2504693e unless said):

| | published package (245996db) | with patch 0022 |
|---|---|---|
| a state kept at frame 4001, loaded from its file with the history on, 300 frames | stops after 3-4 s (also on Chimera eb194dfa) | 300 frames, 45 s |
| the same, drawing every frame | stops after 3 s | 300 frames, 45 s |
| a state saved and loaded around each of 120 frames, and on frame 60 one kept in a file and loaded back | stops at frame 60 (also on eb194dfa) | 120 frames, 63 s |
| the same without the round trip | 120 frames | 120 frames |
| the reporter's steps without a window: play 300, back to 0, play to 4661, back to 4001, play to 4661 | no stop, 1003 s on eb194dfa, 996 s on 2504693e; the restore the history check looked at was the machine stored there | no stop, 986 s (933 s on eb194dfa) |

So the stop is this core's, and Chimera's fix for issue 759 (2504693e)
neither causes it nor ends it.

Test: `gl:state-after-load` in `waterbox/run-gate.sh`. With the published
package it fails ("the state taken right after the load stopped the core");
with patch 0022 it passes, the renderer rebuilt 121 times and the memory the
same as the run's without the round trip.

The gate (Chimera 2504693e, Soulcalibur II, `XBOX_GPU=1`, 1200 frames,
llvmpipe for GL and Vulkan): 12 passed, 3 failed, none skipped. The three
that failed compare the native reference with itself or with the sandbox
(native deterministic, native == sandbox, input), under the null renderer,
which patch 0022 does not reach: the native reference has no context id and
never rebuilds. The same native binary, run five times, ended on one of two
machines 3063 bytes apart (three runs on one, two on the other), and the
sandbox was byte for byte the machine of the three. That was not chased here. The native reference
was built in chimera-dev with `--disable-werror` and with SDL3 kept from
meson (that container has libsdl3-dev, which xemu's meson finds even with
`--disable-sdl`); `setup-native.sh` alone does not build there.

**Not established.** Nothing here ran on Windows or on a real graphics card.
"Restart the machine and run again from frame 0" not working was not
reproduced: going back to frame 0 and playing on did not stop on either
package here.

## A Turbo seek's states are the states of the same frames shown (Chimera's turbo states check, 2026-12-12)

Chimera's Turbo seek runs frames without asking for their pictures and
stores states on the way. Each must be the bytes of a state stored after
the same frames with their pictures, and Chimera's runner checks that
(`chimera-run --check-turbo-states`: the movie played drawn and undrawn from
the same loaded state, the states compared byte for byte, each place that
differs named). On the published package (nightly 2026-12-09, Prince of
Persia, opengl-hw, llvmpipe) about 3.5 MB in about 7,000 places differed
at frame 200, and about 8,700 places at frame 400: `g_video` and its size,
the GL name marks, `s_chimera_gl_context`, the GL shim's contexts,
`timers_state` and the GL renderer's surfaces in the heap. The console's
RAM (the System RAM domain) did not differ.

**Why.** The display sync (patch 0009, `nv2a_chimera_read_display`) ran
only when Chimera asked for the picture. It services the pfifo, uploads
the scanout surface, stamps it with the frame (`surface->frame_time`,
which decides when a surface is evicted) and composes it into the display
buffer: all of it in the machine's memory. So a run that showed its frames
and one that did not kept different surfaces. Under Vulkan the whole
readback (a command buffer, a mapped copy) was in the machine's memory too.

**What was done.**
- Patch 0023 splits the read in two. The sync runs at the end of every
  frame, shown or not, from the driver's FrameAdvance; GetVideoBgra only
  reads the pixels, which changes nothing in the machine. The Vulkan
  readback and the VGA view are done on every frame. This follows the
  owner's "always draw" (2026-12-11): the work is done on every frame and
  only the copy out is skipped. `g_video` and its size are in no state.
- The GL context id (`s_chimera_gl_context`) and the Vulkan renderer's
  device id (`s_device`) are in no state (ECL_INVISIBLE), as in azahar
  5504f48 and ppsspp 175dd39. A load still rebuilds the renderer.
- The native reference (the gate's `run_frames`) runs the same per-frame
  work after each frame, so it stays comparable with the sandbox: without
  it the test script's `gpu` test found the two different.
- `glo_readpixels` turns the rows over in place instead of taking a row
  from the heap.
- Patch 0024: the host's time stamp counter reads 0 in the sandbox. The
  driver stops and starts the machine on every frame, and
  `cpu_enable_ticks` / `cpu_disable_ticks` kept the host time in between
  in `timers_state.cpu_ticks_offset`: 5 bytes that differed in every run,
  under every renderer, the null one included. The guest never reads it
  (the Xbox's TSC comes from the virtual clock).
- Patch 0025: under Vulkan, no memory budget (the allocator kept the free
  memory of the computer) and the gaps in the device properties zeroed
  (lavapipe fills them from its stack): 3 to 4 bytes in the heap.

Measured after (Prince of Persia, idle, frames 200 and 400, Chimera
99aae0d5, llvmpipe and lavapipe, not a real card):

- opengl-hw: the same (58,328,208 bytes at frame 200; before, 59,425,928
  drawn against 58,328,200 undrawn).
- vulkan-hw: the same (107,689,104 bytes at frame 200).
- no GPU (the null renderer): the same (33,461,392 bytes).
- Broken on purpose (the sync back in GetVideoBgra only), opengl-hw, frame
  200: 44,280 bytes in 3,918 places differ.
- Before patches 0024 and 0025, with 0023: `timers_state + 0x8` (5 bytes)
  under every renderer, and 3 to 4 bytes in the heap under vulkan-hw.
- After a load: the state of frame 200 loaded in a fresh process leaves
  System RAM at frame 400 as the run that stored it, and draws frame 400 as
  a straight run does (opengl-hw and vulkan-hw); the renderer was rebuilt.
  A rewind to frame 350 in the same process (`--greenzone 32768
  --greenzone-period 300 --rewind-loop 350,1`) leaves System RAM at frame
  400 as the same run with the same states taken and no rewind (taking a
  state writes the GPU's surfaces into RAM, patch 0019, so a run that takes
  none is not the comparison).
- Time of a Turbo seek, 600 frames played without asking for a picture
  (`chimera-run --frames 600 --gpu`, start-up included, two runs each),
  published -> this: opengl-hw 37.9 -> 38.4 s, vulkan-hw 54.6 -> 56.7 s
  (52.5 and 60.9: the machine was shared, the spread is noise). On a real
  card it was not measured.
- Core test script (`waterbox/run-gate.sh 1200`, with the firmware, the
  disc and `XBOX_GPU=1`): all 17 tests pass, the two new ones included.
  Frontend test script: 3 passed. Chimera's test-packages: no failures on
  the published package or this one.

Test: `gl:turbo-states` and `vk:turbo-states` in `waterbox/run-gate.sh`
(the check at frames 200 and 400). They need the firmware and a disc, so on
a public runner they SKIP, named in the workflow.

Correction (2026-12-12, later): the native reference did not build. Its
run_frames called chimera_video_frame, which was defined only for the
sandbox, and CI builds the native reference with -Werror. The test run
above did not see it because its native binary was built without -Werror
and from a tree the new xemu-waterbox.c had not been copied into, so it was
the older code. The line above saying the native reference does the same
per-frame work was not true of the binary that was tested. It is true now:
the native reference has its own chimera_video_frame, which runs the
OpenGL display sync after every frame, as the sandbox does.

Rerun with that fix (Chimera 2ce87860, Prince of Persia, `XBOX_GPU=1`,
llvmpipe and lavapipe, no real card), core test script: 16 of 17 passed.
Passed: native deterministic, native == sandbox, the gpu test (native ==
sandbox), gl:turbo-states and vk:turbo-states. Failed: native audio
streams differ, where one of the two native runs differed from byte 227,457
on and the other matched the sandbox. That test uses the null renderer,
where the new function does nothing, and it passed in both earlier runs, so
it is taken for a flake; it was not run again.

Known, not fixed:
- In the native reference, the sync runs on the main thread while xemu's
  render thread holds the GL context, and the log then shows
  "eglMakeCurrent failed" lines (27 in a 600-frame run). The tests above
  pass all the same.
- The native reference writes no picture for CHIMERA_VIDEO_OUT here, with
  the sync or without it (a build with the sync turned off wrote none
  either). That was already the case before this change.

## The GL files made again, with the fence mark (2026-12-13)

Since Chimera 414da0c9 (miniBox 133ea2c6; Chimera's docs/gpu-bridge.md,
"What the bridge writes into a state is the machine's own"), the GPU bridge
names an OpenGL fence after a count the guest keeps in its own memory. The
guest half keeps the highest fence generation it was handed as a 13th name
mark (`CHIMERA_GL_NAME_SYNC`), and the bridge counts from 0 in a new session
and from that mark after a load. Before, the count started from a number
taken from the process, so a core that keeps a fence name in its memory
stored states that differed between two processes (Ruffle's did). A core
gets the mark only when its generated GL files are made again, and this core
keeps them in the repository. (The Vulkan half of the bridge is made during
the build, from the miniBox it is built with, so it needs nothing here.)

**What changed:**

- `waterbox/generated-gl/` and `waterbox/generated-gl-host/` were made again
  with miniBox 133ea2c6's `source/gl/gen-gl-bridge.py`, all three files of
  each, and `waterbox/gl-shim/gl-bridge.h` is miniBox's again. The guest
  keeps 13 name marks, and its `glFenceSync` raises the fence mark.
- `gl-bridge-ops.h` now says miniBox's list of GL functions is 1275 long
  (the guest's said 190, the gate runner's 752). A guest made against a
  longer list than the Chimera running it does not use the bridge, so this
  package draws on the GPU only in a Chimera built since 2026-12-08 (the
  nightlies from 2026-12-09 on); in an older one `opengl-hw` gets the null
  renderer. That was not tried.
- The published package kept 10 marks, not 12: CI builds with
  `gl-shim/gl-bridge.h`, which was older than the header the generated files
  were made against. The two kinds it lacked are display lists and assembly
  programs, which xemu does not make, so nothing was lost.
- The recipe in AGENTS.md made only `gl-bridge-guest.cpp` again, kept the
  old length in the ops header by hand, and left out the gate's host half
  and the copy of the header. `docs/BUILDING.md` has the whole recipe now
  ("The GPU bridge's generated files"), and AGENTS.md points to it.
- `waterbox/run-gate.sh` builds its runner again when
  `generated-gl-host/gl-bridge-ops.h` is newer than it, not only
  `gl-bridge-host.inc`. The length the runner answers with is in the ops
  header, and this change touches the header and not the `.inc`, so an
  older runner would have stayed and answered 752.

**Measured** on jaffanator01 in the build container, Chimera 414da0c9,
llvmpipe from Mesa 25.2.8 (no real card), Prince of Persia: The Sands of
Time, a 400-frame movie with nothing pressed, `opengl-hw` with `--gpu`. Before
is the published package (nightly-2026-12-12, e2a61fe), after is this one:

| | before | after |
|---|---|---|
| `--check-turbo-states 200,400` | the same at both (58,328,208 and 70,751,376 bytes); 4 runs in 219.2 s | the same at both; 4 runs in 211.4 s |
| two processes playing the 400 frames, every frame drawn: bytes apart in the states at frames 200 and 400 | 0 and 0 | 0 and 0 |
| fences the renderer made in 300 frames (`CHIMERA_GL_PROFILE`) | 592 | 592 |
| the fence mark in those states, both processes | none (10 marks kept) | 392 at frame 200, 792 at frame 400 |

So no fence name differed before. xemu makes its fences in `gl_fence()`
(`hw/xbox/nv2a/pgraph/gl/display.c`): it waits on each one and deletes it,
and the name is only ever in a local variable, which no state held: two
processes count fence generations from different numbers, and their states
were the same. The files were made again to keep this core in step with
miniBox; the states now also hold the fence mark, and it is the same in
both processes. In each check run the renderer was built again after each
of the three loads, and no log holds a fatal error, an assert or a stopped
core.

**Tested** on the same machine with this package:

- `waterbox/run-gate.sh 1200` with the firmware, the disc and `XBOX_GPU=1`:
  17 passed, 0 failed, 0 skipped, in 1,602 s on a loaded machine.
  `gl:turbo-states` and `vk:turbo-states` are the same at frames 200 and 400
  (`opengl-hw` 58,328,208 and 70,751,376 bytes, `vulkan-hw` 107,689,104 and
  123,565,200); in both the renderer was built again after each of the three
  loads, and their logs hold no fatal error or assert.
- The native reference, built as CI builds it, with `-Werror`. The build
  container has an SDL3 of its own, which CI's runner does not, and xemu's
  configure takes a system SDL3 even with `--disable-sdl`; the SDL user
  interface it then builds stops on `-Werror` in `stb_image.h`. So the
  configure was run with a pkg-config path without SDL3, as on CI.
- `waterbox/tests/run-frontend.sh`: 3 passed. Chimera's `test-packages`:
  29 passed, 0 failed. `check-wbx.sh`: clean.

**Not proved.** No real graphics card: llvmpipe and lavapipe only. Windows,
macOS and aarch64 were not built or run. One game. A Chimera older than
2026-12-08 was not tried with this package.
