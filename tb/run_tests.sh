#!/bin/sh
# NeXT core test suite, run with Verilator.
#
# Everything here runs the real RTL: the real AP68040 core (rtl/AP68040
# submodule), the real next_* modules, and the real NeXTcube 68040 boot
# ROM image (Rev 2.5 v66) from the Previous submodule
# (reference/previous).  The boot bench runs the real next_ddram and
# next_ddram_arb, and the real mailbox bridge on the arbiter's port B,
# against a DDR3 model that throttles and starts the mailbox as
# rubbish: the only modeled component is the DDR3 device itself.
#
#   ./run_tests.sh         device suites plus a 3 ms boot smoke test
#   ./run_tests.sh bootsd  additionally boots with a mounted disk image
#                          and checks the ROM's SCSI boot path
#   ./run_tests.sh bootcd  additionally mounts a disk on target 0 and the
#                          image on the CD-ROM slot (target 3), then checks
#                          the exact NVRAM "sd(1,0,0)" command and the ROM's
#                          target-3 INQUIRY (selection/probe, not a CD boot)
#   ./run_tests.sh post    additionally runs the full power-on system
#                          test to the "System test passed" path
#                          (about 5 seconds of machine time)
set -eu
cd "$(dirname "$0")"

RTL=../rtl/next
CPU=../rtl/ap68040_p
ROM=../reference/previous/src/Rev_2.5_v66.BIN
WORK=build
mkdir -p "$WORK"

VFLAGS="--binary --timing -j 4 -O3 -Wno-fatal -Wno-USEBEFOREDECL -Wno-PROCASSINIT"
DIAG_FLAGS=""
if [ "${EXCEPTION_DIAG:-0}" = 1 ]; then
	DIAG_FLAGS="-DNEXT_EXCEPTION_DIAG=1"
	VFLAGS="$VFLAGS $DIAG_FLAGS"
fi

CPUINC="-I$CPU -I$CPU/fpu -I$CPU/gen"
CPUSRC="$CPU/ap68040_pkg.sv $CPU/gen/ap68040_upkg.sv \
        $CPU/ap68040_alu.sv $CPU/ap68040_alu_slow.sv $CPU/ap68040_muldiv.sv \
        $CPU/ap68040_biu.sv $CPU/ap68040_ram.sv $CPU/ap68040_atc.sv \
        $CPU/ap68040_dmu.sv $CPU/ap68040_predec.sv $CPU/ap68040_fetch.sv \
        $CPU/ap68040_decode.sv $CPU/ap68040_useq.sv $CPU/fpu/ap040_fpu.v \
        $CPU/ap68040_fpif.sv $CPU/ap68040_backend.sv $CPU/ap68040_snoop.sv \
        $CPU/ap68040.sv \
        $RTL/wombat_store_buffer.sv $RTL/wombat_bus32.sv $RTL/next_ap68040.sv"

NEXTSRC="$RTL/next_system.sv $RTL/next_scr.sv $RTL/next_intc.sv \
         $RTL/next_timer.sv $RTL/next_video.sv $RTL/next_vram.sv \
         $RTL/next_rom.sv $RTL/next_bmap.sv $RTL/next_dma_stub.sv \
         $RTL/z8530_scc.sv $RTL/next_scc.sv $RTL/next_scsi.sv $RTL/next_cd_audio.sv $RTL/next_enet_dma.sv \
         $RTL/next_mo.sv $RTL/next_kms_snd.sv $RTL/next_snd_in.sv $RTL/next_audio_adc.sv \
         $RTL/next_floppy.sv $RTL/next_printer.sv $RTL/next_dsp_rom.sv $RTL/next_dsp56001.sv \
         $RTL/next_m2m_dma.sv \
         $RTL/next_ddram.sv $RTL/next_ddram_arb.sv \
         $RTL/next_enet_bridge.sv $RTL/next_exception_mailbox.sv $RTL/next_exception_trigger.sv $RTL/dpram.v"

echo "== converting boot ROM =="
python3 rom2hex.py "$ROM" "$WORK/rom.hex"

# The SCSI target responses, the CD audio playhead and the MO's Reed-Solomon
# codec run on the HPS (Main_MiSTer support/next).  The benches co-simulate
# the real sources through DPI-C, and a native test checks them alone.
echo "== syncing the Main-served SCSI/MO code =="
sh host/sync_main.sh "$WORK/host" || exit 1
NEXT_DISK_SRC=""
[ -f "$WORK/host/support/next/next_disk.cpp" ] && NEXT_DISK_SRC="$WORK/host/support/next/next_disk.cpp"
HOSTSRC="host/next_host_dpi.cpp host/shim_impl.cpp \
         $WORK/host/support/next/next_scsi.cpp $NEXT_DISK_SRC \
         $WORK/host/support/next/next_cdrom.cpp $WORK/host/support/next/next_cdrom_resp.cpp \
         $WORK/host/support/next/next_cdrom_play.cpp $WORK/host/support/next/next_mo.cpp \
         $WORK/host/support/next/next_rs.cpp"
HOSTINC="-CFLAGS -I$(pwd)/$WORK/host"
echo "== building the native host test =="
g++ -O1 -Wall -I"$WORK/host" -o "$WORK/host/test_next_host" host/test_next_host.cpp host/shim_impl.cpp \
    "$WORK"/host/support/next/*.cpp > "$WORK/host/build.log" 2>&1 || {
	echo "*** host test build FAILED (see tb/$WORK/host/build.log)"; exit 1; }

vbuild() {
	top=$1; shift
	verilator $VFLAGS --top-module "$top" -Mdir "$WORK/vl_$top" \
		-o "$top" "$@" > "$WORK/vl_$top.log" 2>&1 || {
		echo "*** verilation of $top FAILED (see tb/$WORK/vl_$top.log)"
		exit 1
	}
}

echo "== verilating benches =="
vbuild tb_next_rtc       tb_next_rtc.sv $RTL/next_scr.sv
vbuild tb_next_bmap      tb_next_bmap.sv $RTL/next_bmap.sv
vbuild tb_next_scc       tb_next_scc.sv $RTL/z8530_scc.sv $RTL/next_scc.sv
vbuild tb_next_esp       tb_next_esp.sv $RTL/next_scsi.sv
vbuild tb_next_floppy    tb_next_floppy.sv $RTL/next_floppy.sv
vbuild tb_next_flpdma    tb_next_flpdma.sv $RTL/next_floppy.sv $RTL/next_scsi.sv
vbuild tb_next_scsi      tb_next_scsi.sv $RTL/next_scsi.sv $HOSTSRC $HOSTINC
vbuild tb_next_enet      tb_next_enet.sv $RTL/next_enet_dma.sv
vbuild tb_next_bridge    tb_next_bridge.sv $RTL/next_enet_dma.sv $RTL/next_enet_bridge.sv
vbuild tb_next_ddram_arb tb_next_ddram_arb.sv $RTL/next_ddram_arb.sv
vbuild tb_next_ddram     tb_next_ddram.sv $RTL/next_ddram.sv
vbuild tb_next_mo        tb_next_mo.sv $RTL/next_mo.sv $HOSTSRC $HOSTINC
vbuild tb_next_snd       tb_next_snd.sv $RTL/next_kms_snd.sv
vbuild tb_next_snd_in    tb_next_snd_in.sv $RTL/next_snd_in.sv $RTL/next_kms_snd.sv
vbuild tb_next_audio_adc tb_next_audio_adc.sv $RTL/next_audio_adc.sv
vbuild tb_next_sound_output tb_next_sound_output.sv $RTL/next_kms_snd.sv
vbuild tb_next_adc_timing tb_next_adc_timing.sv ../rtl/next/next_audio_adc.sv
vbuild tb_next_printer   tb_next_printer.sv $RTL/next_printer.sv
vbuild tb_next_dsp       tb_next_dsp.sv $RTL/next_dsp_rom.sv $RTL/next_dsp56001.sv
vbuild tb_next_m2m_dma   tb_next_m2m_dma.sv $RTL/next_m2m_dma.sv
vbuild tb_next_kbd       tb_next_kbd.sv $RTL/next_kms_snd.sv
vbuild tb_next_hardclock tb_next_hardclock.sv $RTL/next_timer.sv $RTL/next_intc.sv $RTL/next_dma_stub.sv
vbuild tb_next_video     tb_next_video.sv $RTL/next_video.sv $RTL/next_vram.sv $RTL/dpram.v
vbuild tb_next_boot      $CPUINC tb_next_boot.sv $NEXTSRC $CPUSRC $HOSTSRC $HOSTINC
vbuild tb_next_recording $CPUINC tb_next_recording.sv $NEXTSRC $CPUSRC
vbuild tb_next_dbcc28    --top-module tb_next_recording -DNEXT_TB_CLK_HZ=28000000 $CPUINC tb_next_recording.sv $NEXTSRC $CPUSRC

# The emu top is only ever compiled by Quartus, so a duplicate
# declaration or a mistyped port there costs a forty minute build to
# discover.  Lint it here: module resolution is not the point, the
# file's own declarations are, so MODMISSING is filtered out.
echo "== checking the OSD image slots =="
python3 check_osd.py || exit 1

echo "== linting the emu top =="
# The boot bench instantiates next_system directly, so a narrowed port in the
# emu top's instance is invisible to it (2026-09-25: sd_buff_addr[8:0] wrapped
# every multi-block transfer on hardware while every bench passed).
if ! grep -q "\.sd_buff_addr(sd_buff_addr\[12:0\])" ../NeXT.sv; then
	echo "*** NeXT.sv must connect sd_buff_addr[12:0] to next_system (multi-block transfers)"
	fail=1
fi
fail=0
[ -f ../build_id.v ] || printf '`define BUILD_DATE "261213"\n' > ../build_id.v
verilator --lint-only -Wno-fatal -Wno-USEBEFOREDECL -Wno-PROCASSINIT $DIAG_FLAGS \
	-I.. -I../sys $CPUINC --top-module emu ../NeXT.sv $NEXTSRC $CPUSRC ../rtl/pll_vid.v \
	> "$WORK/vl_emu_lint.log" 2>&1 || true
if grep -E "^%Error" "$WORK/vl_emu_lint.log" \
     | grep -vE "MODMISSING|Exiting due to" | grep -q .; then
	echo "*** NeXT.sv lint FAILED"
	grep -E "^%Error" "$WORK/vl_emu_lint.log" \
		| grep -vE "MODMISSING|Exiting due to" | head -5
	fail=1
fi
echo "== running =="
run() {
	name=$1; shift
	echo "--- $name ---"
	if ! "$@" | tee "$WORK/$name.log" | grep -q "ALL PASS"; then
		echo "*** $name FAILED (see tb/$WORK/$name.log)"
		fail=1
	fi
}

run test_host    "$WORK/host/test_next_host" rs_vectors.hex
run tb_rtc       "$WORK/vl_tb_next_rtc/tb_next_rtc"
run tb_bmap      "$WORK/vl_tb_next_bmap/tb_next_bmap"
run tb_scc       "$WORK/vl_tb_next_scc/tb_next_scc"
run tb_esp       "$WORK/vl_tb_next_esp/tb_next_esp"
run tb_scsi      "$WORK/vl_tb_next_scsi/tb_next_scsi"
run tb_floppy    "$WORK/vl_tb_next_floppy/tb_next_floppy"
run tb_flpdma    "$WORK/vl_tb_next_flpdma/tb_next_flpdma"
run tb_enet      "$WORK/vl_tb_next_enet/tb_next_enet"
run tb_bridge    "$WORK/vl_tb_next_bridge/tb_next_bridge"
run tb_ddram_arb "$WORK/vl_tb_next_ddram_arb/tb_next_ddram_arb"
run tb_ddram     "$WORK/vl_tb_next_ddram/tb_next_ddram"
run tb_mo        "$WORK/vl_tb_next_mo/tb_next_mo"
run tb_snd       "$WORK/vl_tb_next_snd/tb_next_snd"
run tb_snd_in    "$WORK/vl_tb_next_snd_in/tb_next_snd_in"
run tb_audio_adc "$WORK/vl_tb_next_audio_adc/tb_next_audio_adc"
run tb_sound_output "$WORK/vl_tb_next_sound_output/tb_next_sound_output"
run tb_adc_timing "$WORK/vl_tb_next_adc_timing/tb_next_adc_timing"
run tb_printer   "$WORK/vl_tb_next_printer/tb_next_printer"
run tb_dsp       "$WORK/vl_tb_next_dsp/tb_next_dsp"
run tb_m2m_dma   "$WORK/vl_tb_next_m2m_dma/tb_next_m2m_dma"
run tb_kbd       "$WORK/vl_tb_next_kbd/tb_next_kbd"
run tb_hardclock "$WORK/vl_tb_next_hardclock/tb_next_hardclock"
run tb_video     "$WORK/vl_tb_next_video/tb_next_video"
run tb_boot      "$WORK/vl_tb_next_boot/tb_next_boot"
run tb_powerkey  "$WORK/vl_tb_next_boot/tb_next_boot" +powerkey
run tb_boot_mounts "$WORK/vl_tb_next_boot/tb_next_boot" +mountpolicy
run tb_boot_noet "$WORK/vl_tb_next_boot/tb_next_boot" +netoff
run tb_recording "$WORK/vl_tb_next_recording/tb_next_recording"
run tb_recording_abort "$WORK/vl_tb_next_recording/tb_next_recording" +abortonly
run tb_mwf       "$WORK/vl_tb_next_recording/tb_next_recording" +mwf
run tb_dsp_sys   "$WORK/vl_tb_next_recording/tb_next_recording" +dsp
run tb_dbcc28    "$WORK/vl_tb_next_dbcc28/tb_next_dbcc28" +dbcc28
run tb_nbic_berr "$WORK/vl_tb_next_recording/tb_next_recording" +nbic_berr

if [ "${1:-}" = "post" ]; then
	echo "--- full power-on system test (about 30 minutes, host-dependent) ---"
	# The memory model is the machine's full 64 MB, and the ROM clears
	# all of it before the tests: the success marker lands near 900
	# million cycles, so a 500 million budget times out on a POST that
	# is running perfectly well.
	if ! "$WORK/vl_tb_next_boot/tb_next_boot" +mcycles=1400 \
		| tee "$WORK/tb_post.log" | grep -q "system test passed path"; then
		echo "*** full POST FAILED (see tb/$WORK/tb_post.log)"
		fail=1
	else
		grep -E "measured|passed path" "$WORK/tb_post.log" | tail -2
	fi
fi

if [ "${1:-}" = "bootcd" ]; then
	echo "--- CD-ROM probe: NVRAM sd(1,0,0) and target-3 INQUIRY (about 7 minutes) ---"
	# The boot device menu at CD-ROM puts the ROM's "sd(N,0,0)" command in
	# NVRAM, N being the CD-ROM's scan-order unit (the ROM numbers disks
	# in the order it finds them, not by target).  The bench mounts a disk
	# on target 0 too, so N is 1, and asserts that sd(1,0,0) steers the ROM
	# to select and query target 3.  (The v66 ROM does not blk0-boot a
	# type-05 CD-ROM; the install medium boots via the floppy, root on the
	# CD - so this checks the NVRAM steering, not a completed CD boot.)
	"$WORK/vl_tb_next_boot/tb_next_boot" +bootcd +mcycles=1600 \
		| tee "$WORK/tb_bootcd.log" > /dev/null
	if grep -q "ALL PASS" "$WORK/tb_bootcd.log"; then
		grep -E "passed path|BOOT:|CD probe:" "$WORK/tb_bootcd.log" | head -12
	else
		echo "*** CD-ROM probe FAILED (see tb/$WORK/tb_bootcd.log)"
		grep -E "FAIL:|NVRAM command|target" "$WORK/tb_bootcd.log" | head -8
		fail=1
	fi
fi

if [ "${1:-}" = "bootsd" ]; then
	echo "--- SCSI boot path: POST plus disk boot (about 7 minutes) ---"
	# The bench asserts the real thing - sectors fetched from the image
	# and a full sector reaching memory by DMA - and prints ALL PASS
	# only when they hold.  Selection alone is not boot: the ROM prints
	# that and can still bus-error on the next command, which is exactly
	# how a broken disk path slipped through as a pass.
	"$WORK/vl_tb_next_boot/tb_next_boot" +bootsd +mcycles=1600 \
		| tee "$WORK/tb_bootsd.log" > /dev/null
	if grep -q "ALL PASS" "$WORK/tb_bootsd.log"; then
		grep -E "passed path|BOOT:|boot:|SD reads" "$WORK/tb_bootsd.log" | head -12
	else
		echo "*** SCSI boot path FAILED (see tb/$WORK/tb_bootsd.log)"
		grep -E "FAIL:|berr_events|SD reads" "$WORK/tb_bootsd.log" | head -8
		fail=1
	fi
fi

if [ "$fail" = 0 ]; then
	echo "== all tests passed =="
else
	echo "== FAILURES =="
	exit 1
fi
