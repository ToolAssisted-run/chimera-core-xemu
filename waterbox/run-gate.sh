#!/bin/sh
# The M1 gate: three legs, all byte-for-byte on the full machine-state
# stream, booting the real firmware headless with the null renderer.
#   1. native run A vs native run B      (the machine agrees with itself)
#   2. native vs sandbox (core.wbx)      (the waterbox changes nothing)
#
# Usage: waterbox/run-gate.sh [frames]   (default 60)
# Firmware from $XBOX_FW_DIR (default ~/xbox-roms/"Xbox BIOS"), never
# written: the block filter's cow mode keeps all writes in memory.
# Set XBOX_DVD_PATH to an iso to run the same legs with a disc inserted.
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
frames="${1:-60}"
fw="${XBOX_FW_DIR:-$HOME/xbox-roms/Xbox BIOS}"
nat="$root/build/qemu-native/qemu-system-i386"
wbx="$root/build/qemu-guest/qemu-system-i386"
runwbx="$root/build/run-wbx"
run="$root/build/gate"
mkdir -p "$run"

[ -x "$nat" ] || { echo "native build missing (waterbox/setup-native.sh + ninja)" >&2; exit 1; }
[ -x "$wbx" ] || { echo "guest build missing (waterbox/setup-guest.sh + ninja qemu-system-i386)" >&2; exit 1; }

# MINIBOX_DIR, or the sibling checkout: a path built from $HOME works on the
# machine that wrote it and nowhere else - a runner's $HOME is not a developer's.
mb="${MINIBOX_DIR:-}"
[ -n "$mb" ] || for c in "$root/../chimera/extern/chimera-common-minibox" "$HOME/chimera/extern/chimera-common-minibox"; do
	[ -d "$c" ] && { mb="$c"; break; }
done
[ -n "$mb" ] && [ -d "$mb" ] || { echo "miniBox not found; set MINIBOX_DIR" >&2; exit 1; }
mb="$(cd "$mb" && pwd)"
mbh="$mb/build/meson-cpp/source/host"
# Built when missing OR older than its sources: a run-wbx left over from
# before a change to gl-host.c would put the gate's gpu leg behind a
# dispatcher nobody had fixed yet, and it would pass. The ops header counts
# too: it says how long a list of GL functions the runner answers with, and
# a guest made against a longer one does not use the bridge (2026-12-13).
if [ ! -x "$runwbx" ] || [ "$here/run-wbx.c" -nt "$runwbx" ] || [ "$here/gl-host.c" -nt "$runwbx" ] \
	|| [ "$here/generated-gl-host/gl-bridge-host.inc" -nt "$runwbx" ] \
	|| [ "$here/generated-gl-host/gl-bridge-ops.h" -nt "$runwbx" ]; then
	gcc -O2 -DCHIMERA_GL_BRIDGE -o "$runwbx" \
		"$here/run-wbx.c" "$here/gl-host.c" "$here/glad/src/gl.c" \
		-I "$mb/source/host" -I "$mb/source/gl" \
		-I "$here/generated-gl-host" -I "$here/glad/include" \
		"$mbh/libminiboxhost.so" -Wl,-rpath,"$mbh" -lEGL
fi

# No -icount here on purpose: both flavors now default to the cpuSpeed setting's
# value (500 MIPS, shift=1), the guest through Init and the native reference by
# injecting the same default when its command line does not say otherwise. The
# gate exists to compare them, so it must not hand one of them a different
# machine. Set CHIMERA_ICOUNT_SHIFT to move both at once.
QEMU_ARGS="-rtc base=2000-01-01,clock=vm"

# Content minted ONCE and reused by every leg and every run of this script:
# a fresh EEPROM has real randomness baked into it by xemu itself, and it is
# per-project persistent data, not a leg's output. It lives in its own
# directory, separate from every leg directory below, so that wiping a leg's
# directory - which every leg below now does, unconditionally, before it
# runs - can never take the EEPROM out with it.
shared="$run/shared"
mkdir -p "$shared"

# Every leg below gets its own directory, wiped and recreated the moment the
# leg starts, and never written to by any other leg. This is the fix for
# docs/gates.md mode B: a single shared, never-cleared build/gate meant a leg
# whose runs had just died could still find yesterday's (or another leg's)
# output sitting under the same names, compare that leftover pair, and PASS.
# With a private directory wiped on entry, a leg that dies writes nothing an
# adjacent check can mistake for a result.
leg_dir() {
	d="$run/$1"
	rm -rf "$d"
	mkdir -p "$d"
	printf '%s' "$d"
}

# xemu's native reference treats a missing BootROM/BIOS/HDD as non-fatal: it
# queues an error message (extern/xemu system/vl.c) and boots without them,
# so the process still exits 0 having "run to completion" on a machine that
# never had firmware. The sandbox mounts each file itself and refuses to
# start without it, dying loudly (see waterbox/xemu-waterbox.c). Hold native
# to the same bar here so a missing-content run cannot pass as a real native
# leg just because its exit code was 0.
nat_log_ok() {
	! grep -q "^xemu error: Failed to open" "$1"
}

# bridge_answered FILE...: did the GPU bridge have a case for every opcode the
# guest sent it? gl-host.c's default arm logs and returns 0, and 0 is a
# perfectly plausible answer to nearly every question the bridge carries - so a
# guest that was answered and a guest that was shrugged at look the same, and
# two flavours that were both shrugged at compare EQUAL.
#
# That is not a worry, it is a measurement: GL_OP_CONTEXT_ID (chimera issue
# #43, the opcode that lets the renderer notice its GL objects belong to a
# context that is gone) had no case in gl-host.c for as long as the opcode
# existed, and this gate was green over it. Absent was indistinguishable from
# working (~/chimera/docs/gates.md, mode C). So no gpu leg may go green over
# that line: every one runs this first, on each flavour's stderr that went
# through gl-host.c, and the message names the opcodes.
bridge_gap=""
bridge_answered() {
	bridge_gap=""
	for f in "$@"; do
		[ -f "$f" ] || continue
		grep -q 'has no case' "$f" || continue
		bridge_gap="the GPU bridge had no case for $(grep -o 'opcode [0-9]*' "$f" | sort -u | tr '\n' ',' | sed 's/,$//; s/,/, /g') and answered 0 ($(basename "$f"))"
		return 1
	done
	return 0
}

if [ ! -f "$shared/eeprom-master.bin" ]; then
	cat > "$run/xemu-seed.toml" <<EOF
[general]
show_welcome = false
[display]
renderer = 'NULL'
[audio]
use_dsp_jit = false
[sys]
mem_limit = '64'
[sys.files]
bootrom_path = '$fw/MCPX Boot ROM/mcpx_1.0.bin'
flashrom_path = '$fw/Flash ROM (BIOS)/Complex_4627v1.03.bin'
eeprom_path = '$shared/eeprom-master.bin'
hdd_path = '$fw/Hard Disk/xbox_hdd.qcow2'
EOF
	XEMU_BASE_PATH="$run" CHIMERA_FRAMES=1 timeout 240 "$nat" \
		-config_path "$run/xemu-seed.toml" $QEMU_ARGS >/dev/null 2>&1 || true
	[ -f "$shared/eeprom-master.bin" ] || { echo "eeprom mint failed" >&2; exit 1; }
fi

cat > "$run/xemu.toml" <<EOF
[general]
show_welcome = false
[display]
renderer = 'NULL'
[audio]
use_dsp_jit = false
[sys]
mem_limit = '64'
[sys.files]
bootrom_path = '$fw/MCPX Boot ROM/mcpx_1.0.bin'
flashrom_path = '$fw/Flash ROM (BIOS)/Complex_4627v1.03.bin'
eeprom_path = '$shared/eeprom-master.bin'
hdd_path = '$fw/Hard Disk/xbox_hdd.qcow2'
EOF
if [ -n "${XBOX_DVD_PATH:-}" ]; then
	printf "dvd_path = '%s'\n" "$XBOX_DVD_PATH" >> "$run/xemu.toml"
fi

fail=0

# The base leg: native determinism, native == sandbox, and (below) the audio
# comparison all read the very same set of runs, so they share one directory.
base=$(leg_dir base)

for i in A B; do
	XEMU_BASE_PATH="$run" CHIMERA_FRAMES="$frames" CHIMERA_PTIMER_FIRINGS=1 \
		CHIMERA_STATE_OUT="$base/state-nat-$i.bin" \
		CHIMERA_AUDIO_OUT="$base/audio-nat-$i.s16" \
		timeout 590 "$nat" -config_path "$run/xemu.toml" $QEMU_ARGS \
		> "$base/leg-nat-$i.log" 2>&1 || { echo "native leg $i died"; tail -3 "$base/leg-nat-$i.log"; fail=1; }
	nat_log_ok "$base/leg-nat-$i.log" || { echo "native leg $i ran without its firmware (see log)"; fail=1; }
done
# The GPU's timer alarm (chimera#330). At boot the BIOS sets the GPU's clock
# far ahead, and the alarm, left in an early 32-bit epoch, was stepped forward
# one epoch per firing: 220 million firings in frame 3, ten seconds and more
# of host time with no sign of life, and Chimera stopped the frame as stuck.
# Patch 0021 puts the alarm in the current epoch at once. The native run says
# how often the alarm fired (CHIMERA_PTIMER_FIRINGS).
#
# NEGATIVE CONTROL, measured 2026-10-21: without patch 0021 the native run
# of 10 frames reported 220438927 firings, and with it 1 (17 in 60 frames).
firings="$(sed -n 's/^ptimer firings \([0-9]*\)$/\1/p' "$base/leg-nat-A.log" | tail -1)"
if [ -z "$firings" ]; then
	echo "FAIL: boot:ptimer - the native run said nothing about the GPU timer's alarm (see $base/leg-nat-A.log)"; fail=1
elif [ "$firings" -gt 100000 ]; then
	echo "FAIL: boot:ptimer - the GPU timer's alarm fired $firings times in $frames frames: it is being stepped forward one epoch at a time again"; fail=1
else
	echo "PASS: boot:ptimer - the GPU timer's alarm fired $firings times in $frames frames (220 million in frame 3 alone before patch 0021)"
fi
# -s before cmp, on every leg below as well: two EMPTY state files compare
# equal, so a machine that stopped serialising its state would have read as
# "native deterministic" and then as "native == sandbox" - two passes on
# nothing at all.
if [ ! -s "$base/state-nat-A.bin" ] || [ ! -s "$base/state-nat-B.bin" ]; then
	echo "FAIL: a native run wrote no machine state"; fail=1
elif cmp -s "$base/state-nat-A.bin" "$base/state-nat-B.bin"; then
	echo "PASS: native deterministic at $frames frames"
else
	echo "FAIL: native runs differ"; fail=1
fi

timeout 590 "$runwbx" "$wbx" \
	--mcpx "$fw/MCPX Boot ROM/mcpx_1.0.bin" \
	--bios "$fw/Flash ROM (BIOS)/Complex_4627v1.03.bin" \
	--eeprom "$shared/eeprom-master.bin" \
	--hdd "$fw/Hard Disk/xbox_hdd.qcow2" \
	${XBOX_DVD_PATH:+--dvd "$XBOX_DVD_PATH"} \
	--frames "$frames" --state-out "$base/state-wbx.bin" \
	--audio-out "$base/audio-wbx.s16" \
	> "$base/leg-wbx.log" 2>&1 || { echo "sandbox leg died"; tail -3 "$base/leg-wbx.log"; fail=1; }
if [ ! -s "$base/state-wbx.bin" ]; then
	echo "FAIL: the sandbox run wrote no machine state"; fail=1
elif cmp -s "$base/state-nat-A.bin" "$base/state-wbx.bin"; then
	echo "PASS: native == sandbox at $frames frames ($(stat -c%s "$base/state-wbx.bin") bytes of state)"
else
	echo "FAIL: native and sandbox states differ"; fail=1
fi

# The audio leg: the APU monitor's sample stream is machine output; the two
# native runs and the sandbox must produce the same bytes, and a boot that
# reached the dashboard jingle must produce actual sound.
if [ ! -s "$base/audio-nat-A.s16" ] || [ ! -s "$base/audio-wbx.s16" ]; then
	# an APU that stopped handing its monitor's samples over produces two empty
	# files, and two empty files are byte-identical: the leg below would have
	# congratulated a core that made no sound at all, which is exactly how
	# flycast shipped silent for its whole life
	echo "FAIL: a run produced no audio samples at all"; fail=1
elif ! cmp -s "$base/audio-nat-A.s16" "$base/audio-nat-B.s16"; then
	echo "FAIL: native audio streams differ"; fail=1
elif ! cmp -s "$base/audio-nat-A.s16" "$base/audio-wbx.s16"; then
	echo "FAIL: native and sandbox audio differ"; fail=1
elif [ "$frames" -ge 600 ] && ! LC_ALL=C grep -qm1 "[^\\x00]" "$base/audio-nat-A.s16"; then
	echo "FAIL: audio is pure silence"; fail=1
else
	echo "PASS: audio leg - $(stat -c%s "$base/audio-wbx.s16") bytes, native == sandbox"
	# the samples are equal and there are some, but WHETHER THEY ARE SOUND is
	# only asked past 600 frames: before the dashboard jingle the machine is
	# silent by design, so the question has no honest answer yet. Said out loud,
	# because the default run is 60 and a silent line reads as a green one.
	[ "$frames" -ge 600 ] || echo "SKIP: audio is sound - needs 600+ frames to reach the dashboard jingle (waterbox/run-gate.sh 600); at $frames silence is correct"
fi

# The savestate leg: 60 sandbox frames with the arena saved and reloaded
# around every one of them - a loaded state must continue exactly like the
# run it came from, so the end state must match a plain 60-frame run.
save=$(leg_dir savestate)
for mode in plain rr; do
	[ "$mode" = rr ] && extra="--rerecord" || extra=""
	timeout 590 "$runwbx" "$wbx" \
		--mcpx "$fw/MCPX Boot ROM/mcpx_1.0.bin" \
		--bios "$fw/Flash ROM (BIOS)/Complex_4627v1.03.bin" \
		--eeprom "$shared/eeprom-master.bin" \
		--hdd "$fw/Hard Disk/xbox_hdd.qcow2" \
		$extra --frames 60 --state-out "$save/state-wbx-$mode-60.bin" \
		> "$save/leg-wbx-$mode-60.log" 2>&1 || { echo "sandbox $mode-60 leg died"; tail -3 "$save/leg-wbx-$mode-60.log"; fail=1; }
done
if [ ! -s "$save/state-wbx-plain-60.bin" ] || [ ! -s "$save/state-wbx-rr-60.bin" ]; then
	echo "FAIL: a 60-frame sandbox run wrote no machine state"; fail=1
elif cmp -s "$save/state-wbx-plain-60.bin" "$save/state-wbx-rr-60.bin"; then
	echo "PASS: savestate leg - save+load around every frame changes nothing"
else
	echo "FAIL: savestate round-trip diverges"; fail=1
fi

# The input leg: hold START on pad 1 from frame 1000 on. A booted game polls
# the pad from ~frame 974 (the dashboard never starts USB at all), so this
# needs the DVD and at least 1200 frames; the press must leave a different
# machine than the plain run, and native and sandbox must agree on it.
if [ -n "${XBOX_DVD_PATH:-}" ] && [ "$frames" -ge 1200 ]; then
	input=$(leg_dir input)
	press="0:200:1000:$frames"
	XEMU_BASE_PATH="$run" CHIMERA_FRAMES="$frames" CHIMERA_PRESS="$press" \
		CHIMERA_STATE_OUT="$input/state-nat-press.bin" \
		timeout 590 "$nat" -config_path "$run/xemu.toml" $QEMU_ARGS \
		> "$input/leg-nat-press.log" 2>&1 || { echo "native press leg died"; tail -3 "$input/leg-nat-press.log"; fail=1; }
	nat_log_ok "$input/leg-nat-press.log" || { echo "native press leg ran without its firmware (see log)"; fail=1; }
	timeout 590 "$runwbx" "$wbx" \
		--mcpx "$fw/MCPX Boot ROM/mcpx_1.0.bin" \
		--bios "$fw/Flash ROM (BIOS)/Complex_4627v1.03.bin" \
		--eeprom "$shared/eeprom-master.bin" \
		--hdd "$fw/Hard Disk/xbox_hdd.qcow2" \
		--dvd "$XBOX_DVD_PATH" \
		--press "$press" \
		--frames "$frames" --state-out "$input/state-wbx-press.bin" \
		> "$input/leg-wbx-press.log" 2>&1 || { echo "sandbox press leg died"; tail -3 "$input/leg-wbx-press.log"; fail=1; }
	# state-nat-A.bin is the base leg's baseline (this run, not a leftover -
	# the base leg above always runs first and always wipes its own
	# directory), used here to prove the press changed the machine at all.
	if [ ! -s "$base/state-nat-A.bin" ] || [ ! -s "$input/state-nat-press.bin" ] || [ ! -s "$input/state-wbx-press.bin" ]; then
		echo "FAIL: a press run (or its baseline) wrote no machine state"; fail=1
	elif cmp -s "$input/state-nat-press.bin" "$base/state-nat-A.bin"; then
		echo "FAIL: the press left no trace in the machine"; fail=1
	elif cmp -s "$input/state-nat-press.bin" "$input/state-wbx-press.bin"; then
		echo "PASS: input leg - the press reached the machine, native == sandbox"
	else
		echo "FAIL: native and sandbox disagree under input"; fail=1
	fi
else
	echo "SKIP: input leg - needs XBOX_DVD_PATH and 1200+ frames (a booted game first polls the pad around frame 974; the dashboard never starts USB at all)"
fi

# The GPU leg (XBOX_GPU=1): the same machine with the GL renderer drawing
# through a real driver - EGL surfaceless in the native build, the bridge in
# the sandbox. On the Xbox the GPU's output feeds back into RAM (UMA), so
# machine state now CONTAINS the picture: the compare only holds on one host
# with one driver, which is exactly what this leg pins down. Runs at 600
# frames; the boot animation is fully rendered by then.
if [ -n "${XBOX_GPU:-}" ]; then
	gpu=$(leg_dir gpu)
	for i in A B; do
		XEMU_BASE_PATH="$run" CHIMERA_FRAMES=600 CHIMERA_GPU=1 \
			CHIMERA_STATE_OUT="$gpu/state-gpu-nat-$i.bin" \
			timeout 590 "$nat" -config_path "$run/xemu.toml" $QEMU_ARGS \
			> "$gpu/leg-gpu-nat-$i.log" 2>&1 || { echo "gpu native leg $i died"; tail -3 "$gpu/leg-gpu-nat-$i.log"; fail=1; }
		nat_log_ok "$gpu/leg-gpu-nat-$i.log" || { echo "gpu native leg $i ran without its firmware (see log)"; fail=1; }
	done
	CHIMERA_GPU=1 timeout 590 "$runwbx" "$wbx" \
		--mcpx "$fw/MCPX Boot ROM/mcpx_1.0.bin" \
		--bios "$fw/Flash ROM (BIOS)/Complex_4627v1.03.bin" \
		--eeprom "$shared/eeprom-master.bin" \
		--hdd "$fw/Hard Disk/xbox_hdd.qcow2" \
		${XBOX_DVD_PATH:+--dvd "$XBOX_DVD_PATH"} \
		--frames 600 --state-out "$gpu/state-gpu-wbx.bin" \
		> "$gpu/leg-gpu-wbx.log" 2>&1 || { echo "gpu sandbox leg died"; tail -3 "$gpu/leg-gpu-wbx.log"; fail=1; }
	# state-nat-A.bin is the base leg's baseline (this run, not a leftover),
	# used here to prove the GPU actually left a trace in machine state.
	# The sandbox run is the one that went through gl-host.c (the native
	# binary drives EGL itself), and it is held to bridge_answered FIRST: the
	# machine state compared below does not carry the bridge's answers, so
	# two states agreed while opcode 4 went unanswered 920,292 times a run.
	if ! bridge_answered "$gpu/leg-gpu-wbx.log"; then
		echo "FAIL: gpu leg - $bridge_gap"; fail=1
	elif [ ! -s "$gpu/state-gpu-nat-A.bin" ] || [ ! -s "$gpu/state-gpu-wbx.bin" ] || [ ! -s "$base/state-nat-A.bin" ]; then
		echo "FAIL: gpu leg - a run (or the base leg's baseline) wrote no machine state"; fail=1
	elif ! cmp -s "$gpu/state-gpu-nat-A.bin" "$gpu/state-gpu-nat-B.bin"; then
		echo "FAIL: gpu leg - native runs differ"; fail=1
	elif ! cmp -s "$gpu/state-gpu-nat-A.bin" "$gpu/state-gpu-wbx.bin"; then
		echo "FAIL: gpu leg - native and sandbox differ"; fail=1
	elif cmp -s "$gpu/state-gpu-nat-A.bin" "$base/state-nat-A.bin"; then
		echo "FAIL: gpu leg - the GPU left no trace (did it draw at all?)"; fail=1
	else
		echo "PASS: gpu leg - the GPU drew, native == sandbox on this driver, and every opcode the guest sent had a case"
	fi
else
	echo "SKIP: gpu leg - set XBOX_GPU=1 to render through a real driver (EGL surfaceless natively, the bridge in the sandbox) and hold the two byte-equal at 600 frames"
fi

# The gpu:internalResolution leg (chimera issue 122): the `internalResolution`
# setting reaches the renderer, and it is PART OF THE MACHINE. On an Xbox
# every surface the GPU finishes is downloaded into the console's RAM, and a
# scaled surface is shrunk on the way by taking every Nth pixel - not the bytes
# a 1x render puts there. So the same 1200 frames at 2x must leave a DIFFERENT
# machine state from 1x, and a different one again at 3x, while the picture
# comes out at 1280x960 and 1920x1440. A setting that never reached the core
# would produce the 1x state and the 1x picture, which is what this leg turns
# red on (watched: with the assignment in Init removed, the 2x state was
# byte-equal to the 1x one). Measured natively first: Prince of Persia, 600
# frames, 2x against 1x differs in 1,571,601 bytes of RAM while two 1x runs are
# byte-identical.
#
# 1200 frames and not the gpu leg's 600: at 600 the game is still loading and
# no surface is bound to the scanout, so GetVideoBgra falls back to the VGA
# view of RAM (640x480 whatever the scale) and the size half could not be
# asserted. At 1200 the game has drawn its first frames.
#
# The SIZE half is asked of the boot animation, at 260 frames, and not of frame
# 1200: what is on the screen there depends on the disc - a game still playing
# its intro film has no GPU surface on the scanout either, and Soulcalibur II
# failed this leg with "640x480 / 640x480 / 640x480" over a setting that
# worked (2026-10-08). The animation is drawn by the GPU, scans out a surface,
# and is the same whatever disc is in the drive.
#
# The last run is the control: under the null renderer nothing is drawn, so 2x
# must change NOTHING - the base leg's sandbox state, byte for byte. That is
# the half that protects the deterministic machine from the setting.
if [ -n "${XBOX_GPU:-}" ] && [ -n "${XBOX_DVD_PATH:-}" ]; then
	res=$(leg_dir resolution)
	for scale in 1x 2x 3x; do
		printf '{"internalResolution":"%s"}' "$scale" > "$res/settings-$scale.json"
		CHIMERA_GPU=1 timeout 900 "$runwbx" "$wbx" \
			--mcpx "$fw/MCPX Boot ROM/mcpx_1.0.bin" \
			--bios "$fw/Flash ROM (BIOS)/Complex_4627v1.03.bin" \
			--eeprom "$shared/eeprom-master.bin" \
			--hdd "$fw/Hard Disk/xbox_hdd.qcow2" \
			--dvd "$XBOX_DVD_PATH" --settings "$res/settings-$scale.json" \
			--frames 1200 --state-out "$res/state-$scale.bin" --video-out "$res/video-$scale.bin" \
			> "$res/leg-$scale.log" 2>&1 || { echo "gpu:internalResolution $scale run died"; tail -3 "$res/leg-$scale.log"; fail=1; }
		CHIMERA_GPU=1 timeout 600 "$runwbx" "$wbx" \
			--mcpx "$fw/MCPX Boot ROM/mcpx_1.0.bin" \
			--bios "$fw/Flash ROM (BIOS)/Complex_4627v1.03.bin" \
			--eeprom "$shared/eeprom-master.bin" \
			--hdd "$fw/Hard Disk/xbox_hdd.qcow2" \
			--dvd "$XBOX_DVD_PATH" --settings "$res/settings-$scale.json" \
			--frames 260 --video-out "$res/boot-$scale.bin" \
			> "$res/boot-$scale.log" 2>&1 || { echo "gpu:internalResolution $scale boot-animation run died"; tail -3 "$res/boot-$scale.log"; fail=1; }
	done
	printf '{"internalResolution":"2x"}' > "$res/settings-null.json"
	timeout 590 "$runwbx" "$wbx" \
		--mcpx "$fw/MCPX Boot ROM/mcpx_1.0.bin" \
		--bios "$fw/Flash ROM (BIOS)/Complex_4627v1.03.bin" \
		--eeprom "$shared/eeprom-master.bin" \
		--hdd "$fw/Hard Disk/xbox_hdd.qcow2" \
		--dvd "$XBOX_DVD_PATH" --settings "$res/settings-null.json" \
		--frames "$frames" --state-out "$res/state-null-2x.bin" \
		> "$res/leg-null-2x.log" 2>&1 || { echo "gpu:internalResolution null-renderer control died"; tail -3 "$res/leg-null-2x.log"; fail=1; }
	# run-wbx says the picture's size on stderr as it writes it
	video_size() { sed -n 's/^run-wbx: video \([0-9]*x[0-9]*\) written.*/\1/p' "$1" | head -1; }
	if [ ! -s "$res/state-1x.bin" ] || [ ! -s "$res/state-2x.bin" ] || [ ! -s "$res/state-3x.bin" ]; then
		echo "FAIL: gpu:internalResolution leg - a run wrote no machine state"; fail=1
	elif cmp -s "$res/state-1x.bin" "$res/state-2x.bin"; then
		echo "FAIL: gpu:internalResolution leg - 2x left the same machine as 1x: the setting never reached the renderer"; fail=1
	elif cmp -s "$res/state-2x.bin" "$res/state-3x.bin"; then
		echo "FAIL: gpu:internalResolution leg - 3x left the same machine as 2x"; fail=1
	elif [ "$(video_size "$res/boot-1x.log")" != "640x480" ] || [ "$(video_size "$res/boot-2x.log")" != "1280x960" ] || [ "$(video_size "$res/boot-3x.log")" != "1920x1440" ]; then
		echo "FAIL: gpu:internalResolution leg - the boot animation came out $(video_size "$res/boot-1x.log") / $(video_size "$res/boot-2x.log") / $(video_size "$res/boot-3x.log") at 1x / 2x / 3x, wanted 640x480 / 1280x960 / 1920x1440"; fail=1
	elif [ ! -s "$base/state-wbx.bin" ] || ! cmp -s "$base/state-wbx.bin" "$res/state-null-2x.bin"; then
		echo "FAIL: gpu:internalResolution leg - 2x changed the machine under the NULL renderer, where nothing is drawn"; fail=1
	else
		echo "PASS: gpu:internalResolution leg - 2x and 3x each leave a different machine from 1x and draw 1280x960 and 1920x1440; under the null renderer 2x changes nothing"
	fi
else
	echo "SKIP: gpu:internalResolution leg - needs XBOX_GPU=1 and XBOX_DVD_PATH: would prove the setting reaches the renderer and that a scaled render is a different machine"
fi

# The gl:rebuild-at-zero leg (chimera issue 126): the greenzone's FRAME-0
# ANCHOR is a state like no other, and it has to restore like any other.
#
# It is taken right after Init and before the first frame advance - so it is
# the only state in a session made while the machine had never stopped at a
# frame boundary, and the only one made before the GL renderer ever looked at
# which context its objects came from. TAStudio reaches a frame by loading the
# state BEFORE it and emulating one forward, so frames 0 and 1 both load that
# anchor: whatever is wrong with it reaches a person playing their movie from
# the beginning.
#
# Two things could be. StateLoaded's tb_flush asserts on
# "!runstate_is_running()", and the anchor is the one state that comes back
# saying RUNNING - so loading it ABORTED the core. And the GL check reads a
# stored context id of 0 as "nothing to rebuild", which would be wrong for that
# same state - the bug PCSX2 had; this core happens to write the id during Init
# at nv2a_reset's pfifo drain, so it never had that hole (docs/PLAN.md).
#
# What it measures: the core must survive a restore to the anchor, and the
# renderer must rebuild after it - a rebuild is hundreds of bridge calls and
# says so on stderr, while an idle frame of this machine is one call. A restore
# to frame 2, an ordinary state, must do the same: it is the DIFFERENCE between
# the two that a bug of this family shows up as.
#
# WHAT IT DOES NOT STAND IN FOR (docs/gates.md, E): llvmpipe is not a driver,
# and a rebuild that RUNS is not a picture that is right. It needs a disc and
# the firmware, so on a public runner it SKIPs - docs/PLAN.md, "What CI runs".
crunroot=""
for c in "${CHIMERA_ROOT:-}" "$root/../chimera" "$HOME/chimera"; do
	if [ -n "$c" ] && [ -x "$c/build/meson-linux/chimera-run" ] &&
		[ -f "$c/build/Cores/xemu.chimeraCore" ]; then
		crunroot="$c"
		break
	fi
done
# crun <project> <movie or ""> <settings JSON> <seconds> <chimera-run options...>:
# chimera-run on the disc. It runs a game only in a project (Chimera, 2026-10-26;
# before, these legs handed it the disc and the movie, and every one of them now
# stopped at its usage line), so a project is made of the disc, the movie, the
# settings and the firmware first, and then run. The disc is found in its own
# folder by name and hash; the firmware is given again, as a project never holds
# it. The project's own messages go to <project>.make.log.
crun() {
	crproj="$1"; crmovie="$2"; crsettings="$3"; crsecs="$4"; shift 4
	"$crunroot/build/meson-linux/chimera-run" --new-project "$crproj" "$crunroot/build/Cores/xemu.chimeraCore" \
		"$XBOX_DVD_PATH" ${crmovie:+"$crmovie"} --settings "$crsettings" \
		--firmware "mcpx=$fw/MCPX Boot ROM/mcpx_1.0.bin" \
		--firmware "bios=$fw/Flash ROM (BIOS)/Complex_4627v1.03.bin" \
		--firmware "hdd=$fw/Hard Disk/xbox_hdd.qcow2" > "$crproj.make.log" 2>&1 || return 0
	timeout "$crsecs" "$crunroot/build/meson-linux/chimera-run" --project "$crproj" \
		"$crunroot/build/Cores/xemu.chimeraCore" --files "$(dirname "$XBOX_DVD_PATH")" \
		--firmware "mcpx=$fw/MCPX Boot ROM/mcpx_1.0.bin" \
		--firmware "bios=$fw/Flash ROM (BIOS)/Complex_4627v1.03.bin" \
		--firmware "hdd=$fw/Hard Disk/xbox_hdd.qcow2" "$@" || true
}
if [ -z "$crunroot" ] || [ -z "${XBOX_DVD_PATH:-}" ]; then
	echo "SKIP: gl:rebuild-at-zero leg - needs XBOX_DVD_PATH, plus chimera-run and an installed xemu.chimeraCore (set CHIMERA_ROOT). It is the only leg here that goes through the engine, which is what mints a context id and takes a greenzone anchor"
else
	gz=$(leg_dir glzero)
	glrun() { # <movie> <out> <extra args...>
		glmovie="$1"; glout="$2"; shift 2
		CHIMERA_GL_TRACE=1 CHIMERA_GL_STATEAUDIT=1 crun "$glout.chimeraProject" "$glmovie" "{}" 900 \
			--frames 120 --gpu "$@" > "$glout" 2>&1
	}
	# the calls on the first traced frame after the restore
	afterRestore() {
		awk '/ce-gl-audit\] restore/ { seen = 1 }
		     seen && match($0, /\[ce-gl\] frame [0-9]+: [0-9]+ calls/) {
			s = substr($0, RSTART, RLENGTH); split(s, f, " "); print f[4]; exit }' "$1"
	}
	glrun "" "$gz/record.log" --record "$gz/movie.txt"
	if [ ! -s "$gz/movie.txt" ]; then
		echo "FAIL: gl:rebuild-at-zero leg - could not record a movie to rewind through (see $gz/record.log)"; fail=1
	else
		glrun "$gz/movie.txt" "$gz/rewind0.log" --greenzone 4096 --rewind-loop 0,1
		glrun "$gz/movie.txt" "$gz/rewind2.log" --greenzone 4096 --rewind-loop 2,1
		zero="$(afterRestore "$gz/rewind0.log")"
		two="$(afterRestore "$gz/rewind2.log")"
		if grep -q "^chimera gl: no context" "$gz/rewind0.log"; then
			echo "SKIP: gl:rebuild-at-zero leg - this machine gives the bridge no GL context"
		elif grep -q "Assertion failed" "$gz/rewind0.log"; then
			echo "FAIL: gl:rebuild-at-zero leg - restoring the frame-0 anchor killed the machine: $(grep -m1 'Assertion failed' "$gz/rewind0.log")"; fail=1
		elif [ -z "$zero" ] || [ -z "$two" ]; then
			echo "FAIL: gl:rebuild-at-zero leg - no restore was traced (see $gz/rewind0.log and $gz/rewind2.log)"; fail=1
		elif ! grep -q "; rebuilding" "$gz/rewind0.log"; then
			echo "FAIL: gl:rebuild-at-zero leg - restoring the frame-0 anchor made $zero GL calls and the renderer never rebuilt, against $two restoring frame 2"; fail=1
		elif ! grep -q "; rebuilding" "$gz/rewind2.log"; then
			echo "FAIL: gl:rebuild-at-zero leg - restoring frame 2 made $two GL calls and the renderer never rebuilt"; fail=1
		elif [ "$zero" -lt 100 ] || [ "$two" -lt 100 ]; then
			echo "FAIL: gl:rebuild-at-zero leg - a rebuild was announced but only $zero / $two calls crossed the bridge after the restore"; fail=1
		else
			echo "PASS: gl:rebuild-at-zero leg - the frame-0 anchor restores and rebuilds ($zero calls), as does frame 2 ($two)"
		fi
	fi
fi

# The gl:picture-after-load leg (chimera issue 190): the frame drawn right
# after a state load is the picture that frame had.
#
# It was not. Under TCG the GL renderer writes a surface into the console's RAM
# only when the processor reads it, a state is that RAM and nothing of the
# driver's, and a load rebuilds every GL object from it - so whatever had been
# drawn and not yet read was gone. On a GTX 1060 the first frame after a load
# was the previous frame's picture in one game and five frames of leftovers and
# black in another; through llvmpipe the boot animation comes back black for a
# frame. Patch 0019 writes the surfaces out when the engine says a state is
# about to be taken (the StateSaving export).
#
# What it measures, with chimera-run --settle-probe: six frames of the boot
# animation are remembered as first drawn, the machine is put back on the frame
# before them - a state on every frame, so the load lands exactly there - and
# each is drawn again and compared. All six must be the picture they were. And
# the same run with CHIMERA_NO_STATE_SAVING=1, the engine leaving the core
# untold, must NOT be: that is the control, and without it a scene that never
# showed the loss (a still picture) would pass for a fix.
#
# WHAT IT DOES NOT STAND IN FOR: one scene, through llvmpipe. A game that
# samples a render target the load threw away can still differ faintly for a
# frame or two (Prince of Persia's pause screen, on the real card: most pixels
# by one level) - a texture rebuilt from RAM is not sampled quite as the
# surface was, and upstream's own loadvm does the same.
if [ -z "$crunroot" ] || [ -z "${XBOX_DVD_PATH:-}" ]; then
	echo "SKIP: gl:picture-after-load leg - needs XBOX_DVD_PATH, plus chimera-run and an installed xemu.chimeraCore (set CHIMERA_ROOT)"
else
	pal=$(leg_dir glafterload)
	palrun() { # <movie> <out> <extra args...>
		palmovie="$1"; palout="$2"; shift 2
		CHIMERA_PICTURE_TRACE=1 crun "$palout.chimeraProject" "$palmovie" "{}" 900 \
			--frames 260 --gpu "$@" > "$palout" 2>&1
	}
	palrun "" "$pal/record.log" --record "$pal/movie.txt"
	if [ ! -s "$pal/movie.txt" ]; then
		echo "FAIL: gl:picture-after-load leg - could not record a movie to go back through (see $pal/record.log)"; fail=1
	else
		palprobe="--greenzone 4096 --greenzone-period 1 --greenzone-max-stride 1 --settle-probe 240,6"
		palrun "$pal/movie.txt" "$pal/told.log" $palprobe
		CHIMERA_NO_STATE_SAVING=1 palrun "$pal/movie.txt" "$pal/untold.log" $palprobe
		if grep -q "^chimera gl: no context" "$pal/told.log"; then
			echo "SKIP: gl:picture-after-load leg - this machine gives the bridge no GL context"
		elif grep -q "^usage: chimera-run" "$pal/told.log"; then
			echo "SKIP: gl:picture-after-load leg - this chimera-run has no --settle-probe (Chimera older than 4c029b1)"
		elif ! grep -q "^pictrace: load, on frame 240:" "$pal/told.log" || ! grep -q "^pictrace: load, on frame 240:" "$pal/untold.log"; then
			echo "FAIL: gl:picture-after-load leg - the load did not land on the frame before the ones compared, so nothing was measured (see $pal/told.log)"; fail=1
		elif ! grep -q "^settle-probe: the picture is wrong up to drawn frame" "$pal/untold.log"; then
			echo "FAIL: gl:picture-after-load leg - the control drew every frame right with the core untold: this scene does not show the loss, or the engine told it anyway (see $pal/untold.log)"; fail=1
		elif ! grep -q "^settle-probe: every frame drawn after the load is the picture it was" "$pal/told.log"; then
			echo "FAIL: gl:picture-after-load leg - $(grep -m1 '^settle-probe: the picture is wrong' "$pal/told.log" || echo 'the probe gave no verdict') (see $pal/told.log)"; fail=1
		else
			echo "PASS: gl:picture-after-load leg - six frames drawn right after a load are the pictures they were; with the core left untold the first is not"
		fi
	fi
fi

# ---- the Vulkan renderer (chimera issue 248) --------------------------------
#
# The gl:state-after-load leg (chimera issue 765): a state taken right after a
# load, before the machine has drawn anything, is taken, and the machine goes on.
#
# It stopped instead: "every thread of the core is waiting, and none can wake
# the others". The flush before a state (patch 0019) asked the renderer to write
# its surfaces out and waited for it; but the first thing that reaches the
# renderer after a load rebuilds it (the context moved), and that rebuild
# freed the very request it was waiting on. Patch 0022 makes the flush look at
# the context first and never waits on a request a rebuild threw away. A
# person meets it as a branch loaded from its state, which TAStudio stores at
# once, and as a branch saved straight after a load.
#
# What it measures, with chimera-run: a state saved and loaded around every
# frame (--rerecord), and on frame 60 a state kept in a file and loaded back
# (--state-file-roundtrip 60), so the next state is taken right after a load
# and before any frame. The run has to reach its last frame, and the renderer
# has to have been rebuilt along the way, or no load was measured. Its memory at
# the end has to be the memory of the same run without the round trip.
#
# NEGATIVE CONTROL, measured 2026-12-09: with the published package of
# 2026-11-28 (no patch 0022) the run stops at frame 60 with the deadlock.
if [ -z "$crunroot" ] || [ -z "${XBOX_DVD_PATH:-}" ]; then
	echo "SKIP: gl:state-after-load leg - needs XBOX_DVD_PATH, plus chimera-run and an installed xemu.chimeraCore (set CHIMERA_ROOT)"
else
	sal=$(leg_dir glstateafterload)
	crun "$sal/record.chimeraProject" "" "{}" 900 --frames 120 --gpu --record "$sal/movie.txt" > "$sal/record.log" 2>&1
	if [ ! -s "$sal/movie.txt" ]; then
		echo "FAIL: gl:state-after-load leg - could not record a movie to run (see $sal/record.log)"; fail=1
	else
		crun "$sal/plain.chimeraProject" "$sal/movie.txt" "{}" 900 --frames 120 --gpu --rerecord \
			--dump "System RAM=$sal/plain.ram" > "$sal/plain.log" 2>&1
		crun "$sal/trip.chimeraProject" "$sal/movie.txt" "{}" 900 --frames 120 --gpu --rerecord \
			--state-file-roundtrip 60 --dump "System RAM=$sal/trip.ram" > "$sal/trip.log" 2>&1
		salbuilt="$(grep -c '; rebuilding' "$sal/trip.log" || true)"
		if grep -q "^chimera gl: no context" "$sal/trip.log"; then
			echo "SKIP: gl:state-after-load leg - this machine gives the bridge no GL context"
		elif grep -q "every thread of the core is waiting" "$sal/trip.log"; then
			echo "FAIL: gl:state-after-load leg - the state taken right after the load stopped the core: $(grep -m1 -o 'every thread of the core is waiting[^)]*)' "$sal/trip.log")"; fail=1
		elif [ ! -s "$sal/trip.ram" ] || [ ! -s "$sal/plain.ram" ]; then
			echo "FAIL: gl:state-after-load leg - a run did not reach its end (see $sal/trip.log and $sal/plain.log)"; fail=1
		elif [ "$salbuilt" -lt 100 ]; then
			echo "FAIL: gl:state-after-load leg - the renderer was rebuilt $salbuilt times in 120 frames with a load around every one: the loads were not measured (see $sal/trip.log)"; fail=1
		elif ! cmp -s "$sal/plain.ram" "$sal/trip.ram"; then
			echo "FAIL: gl:state-after-load leg - the run with the state taken right after a load ends with other memory than the run without"; fail=1
		else
			echo "PASS: gl:state-after-load leg - a state taken right after a load, and 60 frames after it, with the renderer rebuilt $salbuilt times; the memory is the run's without it"
		fi
	fi
fi

# The Renderer setting's "vulkan-hw": xemu's Vulkan renderer, on the Vulkan
# device Chimera hands the core (patches/0020). This core's own runner has no
# Vulkan to hand over, so these checks go through chimera-run, like the two
# above, and need what they need: XBOX_DVD_PATH, the firmware, chimera-run and
# the installed package - and a Vulkan driver on this computer. One that draws
# on the processor will do (Mesa's lavapipe: libvulkan1 mesa-vulkan-drivers).
#
# What they hold, on the console's boot animation:
#  - the renderer comes up on a Vulkan device and runs 270 frames;
#  - frame 260 is the picture OpenGL draws (two renderers do not round every
#    edge alike: a few pixels in a thousand may differ), and a frame from
#    earlier in the animation is told apart;
#  - a state saved and loaded around every frame - every load is a new Vulkan
#    device, and the whole renderer is made again - leaves the memory and the
#    picture of a run that only takes the states. The log has to show the
#    renderer made again at least 250 times, or nothing was held. (Not "of a
#    plain run": taking a state writes what the GPU drew into the console's
#    RAM, as it does under OpenGL, so a run that takes states and one that
#    takes none differ in RAM by design.)
#  - six frames drawn right after one load are the pictures they were, and
#    with the core left untold (CHIMERA_NO_STATE_SAVING=1) they are not.
#
# What they do NOT stand in for: the boot animation is not a game and lavapipe
# is not a graphics card. What games drew on a GTX 1060 is in docs/PLAN.md.
vk_legs="vk:bridge vk:picture vk:rerecord vk:picture-after-load"
if [ -z "$crunroot" ] || [ -z "${XBOX_DVD_PATH:-}" ]; then
	for leg in $vk_legs; do
		echo "SKIP: $leg leg - needs XBOX_DVD_PATH, plus chimera-run and an installed xemu.chimeraCore (set CHIMERA_ROOT)"
	done
else
	vk=$(leg_dir vulkan)
	vkrun() { # <name> <renderer> <movie> <extra args...>: the log in $vk/<name>.log
		vkname="$1"; vkrenderer="$2"; vkmovie="$3"; shift 3
		CHIMERA_PICTURE_TRACE=1 crun "$vk/$vkname.chimeraProject" "$vkmovie" "{\"renderer\":\"$vkrenderer\"}" 1800 \
			--gpu "$@" > "$vk/$vkname.log" 2>&1
	}
	same_picture() { python3 "$here/tests/check-same-picture.py" "$1" "$2" 2>&1 | head -1; }
	vkrun record opengl-hw "" --frames 270 --record "$vk/movie.txt"
	vkrun gl opengl-hw "$vk/movie.txt" --frames 270 --screenshot "260=$vk/gl.tga"
	vkrun straight vulkan-hw "$vk/movie.txt" --frames 270 --screenshot "200=$vk/early.tga" --screenshot "260=$vk/vk.tga"
	vk_card="$(sed -n 's/^chimera vk: \(.*(Vulkan [^)]*)\).*/\1/p' "$vk/straight.log" | head -1)"
	if [ ! -s "$vk/movie.txt" ]; then
		for leg in $vk_legs; do echo "FAIL: $leg leg - could not record a movie to run (see $vk/record.log)"; done; fail=1
	elif grep -q "handed the core no Vulkan device" "$vk/straight.log"; then
		for leg in $vk_legs; do echo "SKIP: $leg leg - this chimera-run handed the core no Vulkan device (no Vulkan driver here, or a Chimera older than 4ca6e30)"; done
	else
		if [ -n "$vk_card" ] && grep -q "^frames=270" "$vk/straight.log"; then
			echo "PASS: vk:bridge leg - 270 frames of the boot animation on a Vulkan device ($vk_card)"
		else
			echo "FAIL: vk:bridge leg - device [${vk_card:-none made}], $(grep -m1 '^frames=' "$vk/straight.log" || echo 'the run did not finish') (see $vk/straight.log)"; fail=1
		fi

		# "&& rc=0 || rc=$?": this script stops at the first command that fails
		# (set -e), and "the pictures differ" is an answer here, not a failure
		same="$(same_picture "$vk/gl.tga" "$vk/vk.tga")"
		python3 "$here/tests/check-same-picture.py" "$vk/gl.tga" "$vk/vk.tga" > /dev/null 2>&1 && same_rc=0 || same_rc=$?
		other="$(same_picture "$vk/vk.tga" "$vk/early.tga")"
		python3 "$here/tests/check-same-picture.py" "$vk/vk.tga" "$vk/early.tga" > /dev/null 2>&1 && other_rc=0 || other_rc=$?
		if [ "$same_rc" = 0 ] && [ "$other_rc" = 1 ]; then
			echo "PASS: vk:picture leg - Vulkan draws what OpenGL draws at frame 260 (${same%% (*}); frame 200 is told apart (${other%% (*})"
		else
			echo "FAIL: vk:picture leg - against OpenGL at frame 260: $same; frame 200, which must differ: $other"; fail=1
		fi

		every="--greenzone 4096 --greenzone-period 1 --greenzone-max-stride 1"
		vkrun told vulkan-hw "$vk/movie.txt" --frames 270 $every --screenshot "260=$vk/told.tga" --dump "System RAM=$vk/told.ram"
		vkrun rr vulkan-hw "$vk/movie.txt" --frames 270 --rerecord --screenshot "260=$vk/rr.tga" --dump "System RAM=$vk/rr.ram"
		made="$(grep -c 'chimera: Vulkan objects came from device' "$vk/rr.log" || true)"
		made_told="$(grep -c 'chimera: Vulkan objects came from device' "$vk/told.log" || true)"
		if [ ! -s "$vk/rr.ram" ] || ! cmp -s "$vk/told.ram" "$vk/rr.ram" || ! cmp -s "$vk/told.tga" "$vk/rr.tga"; then
			echo "FAIL: vk:rerecord leg - a state saved and loaded around every frame is not the run that only takes the states: memory $(cmp -s "$vk/told.ram" "$vk/rr.ram" && echo same || echo differs), picture $(cmp -s "$vk/told.tga" "$vk/rr.tga" && echo same || echo differs) (see $vk/rr.log)"; fail=1
		elif [ "$made" -lt 250 ] || [ "$made_told" -ne 0 ]; then
			echo "FAIL: vk:rerecord leg - the renderer was made again $made times in the run with the loads and $made_told in the one without, where 250 or more and 0 are expected: the loads did not happen, or the log changed (see $vk/rr.log)"; fail=1
		else
			echo "PASS: vk:rerecord leg - 270 frames with a state saved and loaded around every one leave the memory and the picture of a run that only takes the states; the renderer was made again $made times"
		fi

		vkprobe="--frames 260 $every --settle-probe 240,6"
		vkrun probe vulkan-hw "$vk/movie.txt" $vkprobe
		( export CHIMERA_NO_STATE_SAVING=1; vkrun untold vulkan-hw "$vk/movie.txt" $vkprobe )
		if grep -q "^usage: chimera-run" "$vk/probe.log"; then
			echo "SKIP: vk:picture-after-load leg - this chimera-run has no --settle-probe (Chimera older than 4c029b1)"
		elif ! grep -q "^pictrace: load, on frame 240:" "$vk/probe.log" || ! grep -q "^pictrace: load, on frame 240:" "$vk/untold.log"; then
			echo "FAIL: vk:picture-after-load leg - the load did not land on the frame before the ones compared, so nothing was measured (see $vk/probe.log)"; fail=1
		elif ! grep -q "^settle-probe: the picture is wrong up to drawn frame" "$vk/untold.log"; then
			echo "FAIL: vk:picture-after-load leg - the control drew every frame right with the core untold: this scene does not show the loss, or the engine told it anyway (see $vk/untold.log)"; fail=1
		elif ! grep -q "^settle-probe: every frame drawn after the load is the picture it was" "$vk/probe.log"; then
			echo "FAIL: vk:picture-after-load leg - $(grep -m1 '^settle-probe: the picture is wrong' "$vk/probe.log" || echo 'the probe gave no verdict') (see $vk/probe.log)"; fail=1
		else
			echo "PASS: vk:picture-after-load leg - six frames drawn right after a load are the pictures they were; with the core left untold the first is not"
		fi
	fi
fi

# The gl:turbo-states and vk:turbo-states legs: a state is the same whether the
# frames before it were drawn or not. Chimera's Turbo runs frames without asking
# for their picture, so anything the core changes in its memory only when the
# picture is asked for makes a state stored after Turbo differ from one stored
# after the same frames drawn. In this core that was the display: it was synced
# (the frame put together from the surfaces, the surfaces stamped as just used)
# only when the picture was asked for, so about 3.5 MB in about 7,000 places of
# the console's state differed after 400 frames of Prince of Persia
# (2026-12-12). The display is now synced on every frame and only the reading
# of the pixels waits for the picture to be asked for (patch 0023). Three more
# things in a state came from the host and differed in every run: the host's
# time between frames (patch 0024), and under Vulkan the memory budget and the
# gaps in the device properties (patch 0025).
#
# chimera-run --check-turbo-states runs the same movie four times - drawn,
# undrawn (as Turbo), drawn again, and undrawn again - and compares the states
# at the frames given byte for byte, naming each place that differs.
#
# What it does NOT stand in for: two points of one game, through llvmpipe and
# lavapipe; not a graphics card.
ts_legs="gl:turbo-states vk:turbo-states"
if [ -z "$crunroot" ] || [ -z "${XBOX_DVD_PATH:-}" ]; then
	for leg in $ts_legs; do
		echo "SKIP: $leg leg - needs XBOX_DVD_PATH, plus chimera-run and an installed xemu.chimeraCore (set CHIMERA_ROOT)"
	done
else
	ts=$(leg_dir turbostates)
	crun "$ts/record.chimeraProject" "" "{}" 1800 --gpu --frames 400 --record "$ts/movie.txt" > "$ts/record.log" 2>&1
	for leg in $ts_legs; do
		case $leg in gl:*) tsr=opengl-hw ;; *) tsr=vulkan-hw ;; esac
		tslog="$ts/$tsr.log"
		if [ ! -s "$ts/movie.txt" ]; then
			echo "FAIL: $leg leg - could not record a movie to run (see $ts/record.log)"; fail=1; continue
		fi
		crun "$ts/$tsr.chimeraProject" "$ts/movie.txt" "{\"renderer\":\"$tsr\"}" 3600 \
			--gpu --check-turbo-states 200,400 > "$tslog" 2>&1
		if grep -q "^usage: chimera-run" "$tslog"; then
			echo "SKIP: $leg leg - this chimera-run has no --check-turbo-states (Chimera older than 009340d4)"
		elif grep -q "^chimera gl: no context\|handed the core no Vulkan device" "$tslog"; then
			echo "SKIP: $leg leg - this machine gives the bridge no $tsr device"
		elif [ "$(grep -c '^turbo-states frame [0-9]*: the same' "$tslog")" = 2 ]; then
			echo "PASS: $leg leg - at frames 200 and 400 the state after Turbo is the state after the same frames drawn"
		else
			echo "FAIL: $leg leg - $(grep -m1 '^turbo-states frame [0-9]*: differs' "$tslog" || echo 'the check gave no verdict') (see $tslog)"; fail=1
		fi
	done
fi

exit $fail
