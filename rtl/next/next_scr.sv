//============================================================================
//  NeXT system control registers and RTC/NVRAM
//
//  SCR1 (read only)          0x0200c000..3
//  Slot ID (read only)       0x0200c800..3
//  SCR2 (read/write)         0x0200d000..3
//
//  Modeled on Previous src/sysReg.c and src/rtcnvram.c.
//
//  SCR1 for a 25MHz NeXTcube 68040 with 100ns memory is 0x00012052
//  (SCR1_CUBE in sysReg.c: dma rev 1, cpu type 2 = NeXTcube, board rev 0,
//  vmem speed 0x40 | mem speed 0x10, cpu speed 2 = 25MHz).
//
//  SCR2 byte 2 implements the bit serial interface to the MC68HC68T1
//  real time clock chip (SCR2_RTDATA 0x04, SCR2_RTCLK 0x02, SCR2_RTCE
//  0x01), following oldrtc_interface_io() in rtcnvram.c: 8 address bits
//  (bit 7 = write, bit 5 = clock regs), then 8 data bits, MSB first,
//  advanced on each falling edge of RTCLK while RTCE is high.  The
//  address auto-increments for burst access (0x9F wraps to 0x00, 0xB2
//  wraps to 0x20).
//
//  NVRAM power-on content is the nvram_default[] image from rtcnvram.c,
//  which carries a valid checksum in bytes 30/31.
//============================================================================

module next_scr #(
	parameter CLK_HZ = 100000000,
	// The physical clock.  CLK_HZ is the virtual rate the CPU
	// calibration is built on, and the machine runs at 56 percent of
	// real time against it; a crystal driven battery clock does not,
	// so the time of day counts real seconds or it loses 26 minutes an
	// hour.  This sets the rate only - nothing seeds it.
	parameter CLK_REAL_HZ = CLK_HZ
)
(
	input         clk,
	input         reset,          // device reset, including a CPU RESET instruction
	input         config_reset,   // external/user reset: apply the OSD boot policy

	// register access
	input         sel,
	input   [1:0] reg_id,        // 0 = SCR1, 1 = SID, 2 = SCR2
	input         addr1,         // addr[1]: word within the register
	input         we,
	input   [1:0] be,            // {even byte, odd byte} lanes
	input  [15:0] wdata,
	output [15:0] rdata,

	// SCR1 value (machine id), default 25MHz Cube 040
	input  [31:0] scr1,


	// boot device menu: 0 = Auto, 1 = Disk, 2 = Floppy, 3 = Network,
	// 4 = ROM Default, 5 = Optical, 6 = CD-ROM probe.  Auto is resolved
	// when config_reset applies it: an HDD on targets 0-2, then a valid
	// floppy, otherwise the ROM's default order.  A CPU-only RESET leaves
	// the battery-backed NVRAM untouched.
	input   [2:0] boot_sel,
	input         verbose_boot,
	input         pot_on,             // 1 = Self test On (0x11), 0 = Self test Off (0x00)
	input   [1:0] ram_cfg,            // 0 = 64 MB (4x16MB), 1 = 32 MB (2x16MB), 2 = 16 MB (1x16MB), 3 = auto
	input  [47:0] rom_mac,            // station MAC captured from Boot ROM bytes 8..13
	input         floppy_mounted,
	input   [2:0] sd_lower_mounted,   // SCSI disks at targets 0-2, below the CD-ROM

	// the host's clock from hps_io: TIMESTAMP, Unix seconds (UTC) in
	// [31:0], bit 32 toggling on every update.  The time of day is seeded
	// from it once, on the first update after configuration, so the guest
	// sees the real date without any NVRAM persistence; after that the
	// clock free-runs and the guest may set it.  Tie to 0 for no seed.
	// NeXTSTEP reads the chip as UTC (a 12:00 seed prints as 05:00 PDT)
	// and encodes MC68HC68T1 years as (year - 1900) in hex-decade BCD via
	// _byte_to_bcd / _bcd_to_byte (0xC6 = 12*10 + 6 = 126 -> 2026; plain
	// 0x26 decodes to 26 < 70, which ymdhms_to_sec clamps back to 1970).
	// Mach _inittodr only trusts an RTC within 90 days (7,776,000 s) of
	// the root UFS superblock fs_time, so an older image takes the date
	// once from the guest (Preferences or `date`); from the next boot on
	// the seed is accepted silently.
	input  [32:0] ts_host,

	output        timer_ipl7,    // SCR2 byte 2 bit 7
	output        led,           // SCR2 byte 3 bit 0
	output        rom_overlay,   // SCR2 byte 3 bit 7 (not used by decode)

	// soft interrupt levels (INT_SOFT1/INT_SOFT2), level signals
	output        softint1,
	output        softint2,

	// SCR2 DSP control bytes
	output  [7:0] scr2_0_out,
	output  [7:0] scr2_3_out,
	output        rtc_powerdown,

	// persistent 32-byte NVRAM host load/save interface (SD slot 6)
	input         nv_present,
	input         nv_active,
	input   [4:0] nv_addr,
	input   [7:0] nv_wdata,
	input         nv_we,
	output  [7:0] nv_rdata,
	input         nv_loaded,
	output reg    nv_dirty,
	output reg    nv_owned
);

reg [7:0] scr2_0, scr2_1, scr2_2, scr2_3;

assign timer_ipl7 = scr2_2[7];
assign led        = scr2_3[0];
assign rom_overlay= scr2_3[7];
assign softint1   = scr2_0[0];
assign softint2   = scr2_0[1];
assign scr2_0_out    = scr2_0;
assign scr2_3_out    = scr2_3;
assign rtc_powerdown = intctrl[6];

//----------------------------------------------------------------------------
// MC68HC68T1 RTC and NVRAM
//----------------------------------------------------------------------------

// Store the 32-byte battery-backed NVRAM image in a single-port M10K instead
// of 256 flip-flops plus 32:1 byte-read and 15-port checksum mux trees.
(* ramstyle = "M10K" *) reg [7:0] nvram [0:31];
reg  [7:0] nvram_q;
reg  [7:0] rtc_addr;
reg  [4:0] rtc_phase;            // 0..16, matches 'phase' in rtcnvram.c
reg  [7:0] rtc_val;

reg  [7:0] clkctrl = 8'h80;      // reg 0x31 (RTC_START enabled at power-on)
reg  [7:0] intctrl = 8'h00;      // reg 0x32
reg        rtc_firstup = 1'b1;   // reg 0x30 bit 4 (RTC_FIRSTUP, cleared on read)

// time of day, BCD (seeded from ts_host; rolls over calendar date at midnight)
reg  [7:0] t_sec = 8'h00, t_min = 8'h00, t_hour = 8'h00;
reg  [7:0] t_wday = 8'h01, t_mday = 8'h01, t_month = 8'h01, t_year = 8'h00;

// one second tick (gated on clkctrl[7] = RTC_START)
localparam integer SEC_DIV = CLK_REAL_HZ;
reg [$clog2(SEC_DIV)-1:0] sec_presc = 0;
wire sec_tick = clkctrl[7] && (sec_presc == SEC_DIV-1);

function [7:0] bcd_inc;
	input [7:0] v;
	bcd_inc = (v[3:0] == 4'd9) ? {v[7:4] + 4'd1, 4'd0} : {v[7:4], v[3:0] + 4'd1};
endfunction

// clock register read, rtc_get_clock() in rtcnvram.c
function [7:0] clock_get;
	input [7:0] a;
	begin
		if (a[6] || !a[5] || a[3])
			clock_get = 8'h00;
		else case ({a[4], a[2:0]})
			4'h0: clock_get = t_sec;
			4'h1: clock_get = t_min;
			4'h2: clock_get = t_hour;
			4'h3: clock_get = t_wday;
			4'h4: clock_get = t_mday;
			4'h5: clock_get = t_month;
			4'h6: clock_get = t_year;
			4'h8: clock_get = {3'b000, rtc_firstup, 4'b0000};
			4'h9: clock_get = clkctrl;
			4'hA: clock_get = intctrl;
			default: clock_get = 8'h00;
		endcase
	end
endfunction

// serial engine state advance happens on SCR2 byte 2 writes below

//----------------------------------------------------------------------------
// register access
//----------------------------------------------------------------------------

wire [15:0] scr1_hi = scr1[31:16];
wire [15:0] scr1_lo = scr1[15:0];

assign rdata = (reg_id == 2'd0 || reg_id == 2'd1) ? (addr1 ? scr1_lo : scr1_hi) :
               (addr1 ? {scr2_2, scr2_3} : {scr2_0, scr2_1});

wire       scr2_we    = sel && we && (reg_id == 2'd2);
wire [7:0] w_scr2_2   = wdata[15:8];

// falling edge of RTCLK with RTCE high, sampled from the written value as
// in Previous SCR2_Write2 (old RTCLK=1, new RTCLK=0)
wire rtc_step = scr2_we && addr1 && be[1] && w_scr2_2[0] && scr2_2[1] && !w_scr2_2[1];
wire rtc_bit_in = w_scr2_2[2];

wire [4:0] next_phase = rtc_phase + 5'd1;
wire       rtc_is_write = rtc_addr[7];
wire       rtc_is_clock = rtc_addr[5];
wire [7:0] rtc_load = rtc_is_clock ? clock_get(rtc_addr) : nvram_q;
wire [7:0] rtc_wr_byte = {rtc_val[6:0], rtc_bit_in};
`ifdef VERILATOR
// +rtctrace: every clock-register access the guest makes
always @(posedge clk) if (rtc_step && next_phase == 5'd16 && rtc_is_write && rtc_is_clock && $test$plusargs("rtctrace"))
	$display("[%0t] RTC: guest WRITES reg %h = %h", $time, rtc_addr, rtc_wr_byte);
always @(posedge clk) if (rtc_step && next_phase == 5'd9 && !rtc_is_write && rtc_is_clock && $test$plusargs("rtctrace"))
	$display("[%0t] RTC: guest reads reg %h = %h", $time, rtc_addr, rtc_load);
`endif

// output bit for read transfers: bit (16 - phase) of the value
wire [7:0] rtc_val_cur = (next_phase == 5'd9 && !rtc_is_write) ? rtc_load : rtc_val;
wire [3:0] rtc_bit_idx = 5'd16 - next_phase;
wire       rtc_bit_out = rtc_is_write ? rtc_bit_in : rtc_val_cur[rtc_bit_idx[2:0]];

// 0 = Auto, 1 = Disk, 2 = Floppy, 3 = Network, 4 = ROM Default,
// 5 = Optical, 6 = CD-ROM.  nvram_init() in the reference spells the
// devices sd, fd, en and od, with an empty command for the ROM.  Auto
// prefers a mounted fixed SCSI disk, then a mounted floppy, and otherwise
// leaves the command empty for the ROM's own device order.
//
// A bare "sd" boots the first SCSI disk the ROM finds, which with a
// disk on target 0 and the CD-ROM on target 3 is always the disk.  The
// ROM's qualified form, "sd(unit,lun,part)" in its usage text, numbers
// disks in SCAN ORDER, not by SCSI target: the first disk found is unit
// 0, the next unit 1, and the second field is the LUN.  (Booting
// "sd(0,3,0)" therefore selects the FIRST disk and asks it for LUN 3,
// which a real single-LUN drive - and this model - answers with "LUN
// not supported"; NeXTSTEP itself reports a CD-ROM behind one disk as
// sd(1,0,0).)  So the CD-ROM entry spells "sd(N,0,0)" with N the number
// of SCSI disks mounted below target 3: sd(0,0,0) for a CD-ROM alone,
// sd(1,0,0) beside a disk on target 0, and so on.
wire [1:0] cd_unit = {1'b0, sd_lower_mounted[0]} + {1'b0, sd_lower_mounted[1]} +
                     {1'b0, sd_lower_mounted[2]};
wire       hdd_mounted = |sd_lower_mounted;
wire [2:0] bootdev = (boot_sel == 3'd0)
	                     ? (hdd_mounted    ? 3'd1 :
	                        floppy_mounted ? 3'd2 : 3'd4)
	                     : boot_sel;

// Bytes 18-29 are the monitor's boot command.  Keep their construction
// separate from the rest of NVRAM so applying an OSD choice cannot erase
// guest-owned volume, brightness, network or diagnostic state.
function automatic [7:0] boot_byte;
	input [4:0] a;
	input [2:0] dev;
	input [1:0] cdu;      // CD-ROM scan-order unit, the N of "sd(N,0,0)"
	begin
		case (a)
			5'd18: boot_byte = (dev == 3'd1) ? "s" :
			                 (dev == 3'd2) ? "f" :
			                 (dev == 3'd3) ? "e" :
			                 (dev == 3'd5) ? "o" :
			                 (dev == 3'd6) ? "s" : 8'h00;
			5'd19: boot_byte = (dev == 3'd1) ? "d" :
			                 (dev == 3'd2) ? "d" :
			                 (dev == 3'd3) ? "n" :
			                 (dev == 3'd5) ? "d" :
			                 (dev == 3'd6) ? "d" : 8'h00;
			// CD-ROM: the rest of "sd(N,0,0)", bytes 20-26; N is the digit
			// at byte 21 (0-3), and the LUN at byte 23 is always 0
			5'd20: boot_byte = (dev == 3'd6) ? "(" : 8'h00;
			5'd21: boot_byte = (dev == 3'd6) ? ("0" + {6'd0, cdu}) : 8'h00;
			5'd22: boot_byte = (dev == 3'd6) ? "," : 8'h00;
			5'd23: boot_byte = (dev == 3'd6) ? "0" : 8'h00;
			5'd24: boot_byte = (dev == 3'd6) ? "," : 8'h00;
			5'd25: boot_byte = (dev == 3'd6) ? "0" : 8'h00;
			5'd26: boot_byte = (dev == 3'd6) ? ")" : 8'h00;
			default: boot_byte = 8'h00;
		endcase
	end
endfunction

// Previous's nvram_checksum(): 16-bit one's-complement sum over bytes
// 0-29, complemented.  Single-pass sequencer writes OSD command bytes into
// the single-port M10K NVRAM while accumulating the checksum over bytes 0-29
// (33 clocks total, far inside the ROM's first RTC access).
reg         ck_run = 1'b0;
reg   [5:0] ck_idx = 6'd0;
reg  [19:0] ck_sum = 20'd0;
reg   [2:0] ck_bootdev = 3'd4;
reg   [1:0] ck_cdu = 2'd0;
reg         ck_verbose = 1'b0;
reg         ck_prev_valid = 1'b0;
reg         ck_prev_ovw = 1'b0;
reg         ck_prev_odd = 1'b0;
reg   [7:0] ck_prev_byte = 8'h00;
wire [16:0] ck_f1  = {1'b0, ck_sum[15:0]} + {13'd0, ck_sum[19:16]};
wire [16:0] ck_f2  = {1'b0, ck_f1[15:0]} + {16'd0, ck_f1[16]};
wire [15:0] ck_out = ~ck_f2[15:0];

// Full defaults exist only at FPGA configuration, just as battery-backed
// storage acquires an initial image only when the core itself starts.
`ifdef VERILATOR
reg force_4b = 1'b0;
`else
wire force_4b = 1'b0;
`endif
integer init_i;
initial begin
	for (init_i = 0; init_i < 32; init_i = init_i + 1) nvram[init_i] = 8'h00;
	nvram[0]  = 8'h94;
	nvram[1]  = 8'h0F;
	nvram[2]  = 8'h40;
	// POST options: the ROM's own factory default (written at $01000ac8 when
	// it finds an invalid NVRAM): self test on and the DRAM test, without
	// the verbose listing, the extended (SCSI) test and the sound test that
	// Previous's 0x4B enables.  The ROM `p` command can change it for a
	// session.
	nvram[14] = 8'h11;
`ifdef VERILATOR
	// +verbosepot: Previous's 0x4B (verbose, extended, sound test) so the
	// kernel boots in its text panel and its console lines can be read from
	// the framebuffer dump
	if ($test$plusargs("verbosepot")) begin nvram[14] = 8'h4B; force_4b = 1'b1; end
`endif
	nvram[30] = 8'hE0;
	nvram[31] = 8'hEF;
end

/* verilator lint_off UNUSEDSIGNAL */
wire unused_scr_sigs = &{1'b0, nv_active, nv_loaded};
/* verilator lint_on UNUSEDSIGNAL */

reg         boot_init      = 1'b1;
reg         boot_full_pend = 1'b1;
reg         cr_q           = 1'b1;

// Load-time 32-byte NVRAM validator (NI_RESET==9 + non-zero 16-bit checksum or blank 0x00/0xFF)
reg         ld_all00       = 1'b0;
reg         ld_allff       = 1'b0;
reg         ld_magic_ok    = 1'b0;
reg   [7:0] ld_ck_hi       = 8'h00;
reg  [19:0] ld_sum         = 20'd0;
wire [16:0] ld_f1          = {1'b0, ld_sum[15:0]} + {13'd0, ld_sum[19:16]};
wire [16:0] ld_f2          = {1'b0, ld_f1[15:0]}  + {16'd0, ld_f1[16]};
wire [15:0] ld_ck_calc     = ~ld_f2[15:0];

reg         nv_valid        = 1'b0;
reg         nv_need_rebuild = 1'b0;
reg         nv_blank_init   = 1'b0;

// Snapshot of OSD settings last reflected in a valid mounted NVRAM image
reg   [1:0] osd_ram_q  = 2'd0;
reg         osd_pot_q  = 1'b1;
reg         osd_vpot_q = 1'b0;
reg   [2:0] osd_bsel_q = 3'd0;
wire        d_simm     = (ram_cfg != osd_ram_q) && (ram_cfg != 2'd3);
wire        d_pot      = (pot_on != osd_pot_q) || (verbose_boot != osd_vpot_q);
wire        d_boot     = (boot_sel != osd_bsel_q);

reg         ck_full       = 1'b1;
reg         ck_pat_simm   = 1'b0;
reg         ck_pat_pot    = 1'b1;
reg         ck_pat_boot   = 1'b1;
reg         ck_emit_dirty = 1'b0;
reg         ck_pot        = 1'b1;
reg   [1:0] ck_ram_cfg    = 2'd0;
wire [15:0] ck_simm_word  = (ck_ram_cfg == 2'd0) ? 16'hFB6D :
                            (ck_ram_cfg == 2'd1) ? 16'h302D :
                            (ck_ram_cfg == 2'd2) ? 16'h1005 : 16'h0000;
wire  [7:0] ck_pot_byte   = force_4b ? 8'h4B :
                            ((ck_pot ? 8'h11 : 8'h00) | (ck_verbose ? 8'h08 : 8'h00));

wire       rtc_nvram_we = !reset && !(scr2_we && addr1 && be[1] && !w_scr2_2[0]) &&
                          rtc_step && (next_phase == 5'd16) && rtc_is_write && !rtc_is_clock;
wire       ck_active    = ck_run && !(boot_init || config_reset) && !nv_we;
wire       ck_is_ovw    = (ck_full && (ck_idx < 6'd18)) ||
                          (ck_pat_simm && ((ck_idx == 6'd10) || (ck_idx == 6'd11))) ||
                          (!force_4b && ck_pat_pot && (ck_idx == 6'd14)) ||
                          (ck_pat_boot && (ck_idx >= 6'd18) && (ck_idx < 6'd30));
wire [7:0] ck_ovw_byte  = (ck_idx == 6'd0)  ? 8'h94 :
                          (ck_idx == 6'd1)  ? 8'h0F :
                          (ck_idx == 6'd2)  ? 8'h40 :
                          (ck_idx == 6'd4)  ? rom_mac[47:40] :
                          (ck_idx == 6'd5)  ? rom_mac[39:32] :
                          (ck_idx == 6'd6)  ? rom_mac[31:24] :
                          (ck_idx == 6'd7)  ? rom_mac[23:16] :
                          (ck_idx == 6'd8)  ? rom_mac[15:8]  :
                          (ck_idx == 6'd9)  ? rom_mac[7:0]   :
                          (ck_idx == 6'd10) ? ck_simm_word[15:8] :
                          (ck_idx == 6'd11) ? ck_simm_word[7:0] :
                          (ck_idx == 6'd14) ? ck_pot_byte :
                          (ck_idx <  6'd18) ? 8'h00 :
                                              boot_byte(ck_idx[4:0], ck_bootdev, ck_cdu);
wire [7:0] ck_acc_byte  = ck_prev_ovw ? ck_prev_byte : nvram_q;
wire [4:0] nvram_addr   = nv_we     ? nv_addr :
                          ck_active ? ((ck_idx == 6'd31) ? 5'd30 :
                                       (ck_idx == 6'd32) ? 5'd31 : ck_idx[4:0])
                                    : rtc_addr[4:0];
wire       nvram_we     = nv_we     ? 1'b1 :
                          ck_active ? (((ck_idx < 6'd30) && ck_is_ovw) ||
                                       (ck_idx == 6'd31) || (ck_idx == 6'd32))
                                    : rtc_nvram_we;
wire [7:0] nvram_wdata  = nv_we     ? nv_wdata :
                          ck_active ? ((ck_idx == 6'd31) ? ck_out[15:8] :
                                       (ck_idx == 6'd32) ? ck_out[7:0]  : ck_ovw_byte)
                                    : rtc_wr_byte;

reg [7:0] nv_rdata_r;
always @(posedge clk) begin
	if (nvram_we) nvram[nvram_addr] <= nvram_wdata;
	nvram_q    <= nvram[nvram_addr];
	nv_rdata_r <= nvram[nv_addr];
end
assign nv_rdata = nv_rdata_r;

reg rtc_seeded = 1'b0;
reg ts_flag = 1'b0;
reg sec_pend = 1'b0;
// epoch -> calendar, one subtraction per clock (about 21,000 clocks for
// 2026, well inside the ROM's first RTC access): days and the weekday,
// then hours, minutes, seconds, then years from 1970, months and mday,
// advancing BCD outputs directly with one shared bcd_inc and shared carry chains.
localparam CV_IDLE   = 4'd0, CV_DAYS   = 4'd1, CV_HOURS = 4'd2, CV_MINS = 4'd3,
           CV_SECS   = 4'd4, CV_YEARS  = 4'd5, CV_MONTHS= 4'd6, CV_MDAY = 4'd7,
           CV_DONE   = 4'd8;
(* syn_encoding = "user" *) reg [3:0] cv_st = CV_IDLE;
reg [31:0] cv_secs = 0;
reg [15:0] cv_days = 0;
reg  [2:0] cv_wday = 0;    // 0 = Sunday
reg  [7:0] cv_year = 0;    // years since 1970
reg  [7:0] cv_sec_bcd = 0, cv_min_bcd = 0, cv_hour_bcd = 0;
reg  [7:0] cv_mday_bcd = 8'h01, cv_mon_bcd = 8'h01, cv_yy_bcd = 8'h70;
wire [11:0] cv_yfull = 12'd1970 + {4'd0, cv_year};
wire        cv_leap  = (cv_yfull[1:0] == 2'd0) && (cv_yfull != 12'd2100);
wire  [8:0] cv_ylen  = cv_leap ? 9'd366 : 9'd365;
reg   [4:0] cv_mlen;
always @(*) case (cv_mon_bcd)
	8'h02: cv_mlen = cv_leap ? 5'd29 : 5'd28;
	8'h04, 8'h06, 8'h09, 8'h11: cv_mlen = 5'd30;
	default: cv_mlen = 5'd31;
endcase

wire [31:0] cv_sec_step = (cv_st == CV_DAYS)  ? 32'd86400 :
                          (cv_st == CV_HOURS) ? 32'd3600  :
                          (cv_st == CV_MINS)  ? 32'd60    : 32'd1;
wire [32:0] cv_sec_sub  = {1'b0, cv_secs} - {1'b0, cv_sec_step};
wire        cv_sec_ge   = !cv_sec_sub[32];

wire [15:0] cv_day_step = (cv_st == CV_YEARS)  ? {7'd0, cv_ylen} :
                          (cv_st == CV_MONTHS) ? {11'd0, cv_mlen} : 16'd1;
wire [16:0] cv_day_sub  = {1'b0, cv_days} - {1'b0, cv_day_step};
wire        cv_day_ge   = !cv_day_sub[16];

wire  [7:0] cv_bcd_in   = (cv_st == CV_HOURS)  ? cv_hour_bcd :
                          (cv_st == CV_MINS)   ? cv_min_bcd  :
                          (cv_st == CV_SECS)   ? cv_sec_bcd  :
                          (cv_st == CV_YEARS)  ? cv_yy_bcd   :
                          (cv_st == CV_MONTHS) ? cv_mon_bcd  : cv_mday_bcd;
wire  [7:0] cv_bcd_next = bcd_inc(cv_bcd_in);

// BCD calendar leap-year & month-length decode for live midnight rollover:
// 2-digit BCD {tens, ones} is divisible by 4 iff !ones[0] && (tens[0] == ones[1]).
wire rtc_is_leap = !t_year[0] && (t_year[4] == t_year[1]);
reg  [7:0] rtc_last_mday;
always @(*) case (t_month)
	8'h02: rtc_last_mday = rtc_is_leap ? 8'h29 : 8'h28;
	8'h04, 8'h06, 8'h09, 8'h11: rtc_last_mday = 8'h30;
	default: rtc_last_mday = 8'h31;
endcase

always @(posedge clk) begin : scr_seq
	reg all00_fin, allff_fin, chk_ok_fin;
	//------------------------------------------------------------
	// The NVRAM is battery backed on the real machine: it survives a
	// reset, and dev_reset here carries the CPU's RESET instruction.
	// Apply OSD policy only at FPGA power-on or a user/config reset,
	// validating mounted .nvr images (magic 4'h9 + non-zero 16-bit checksum
	// or blank 0x00/0xFF -> nv_owned) and selectively patching only changed
	// OSD fields onto valid persisted images.
	//------------------------------------------------------------
	boot_init <= 1'b0;
	cr_q      <= config_reset;
	nv_dirty  <= 1'b0;

	if (!nv_present) begin
		nv_owned        <= 1'b0;
		nv_valid        <= 1'b0;
		nv_need_rebuild <= 1'b0;
		nv_blank_init   <= 1'b0;
	end

	if (nv_we) begin
		ck_run <= 1'b0;
		if (nv_addr == 5'd0) begin
			ld_all00    <= (nv_wdata == 8'h00);
			ld_allff    <= (nv_wdata == 8'hFF);
			ld_magic_ok <= (nv_wdata[7:4] == 4'h9);
			ld_sum      <= {4'd0, nv_wdata, 8'd0};
		end else begin
			if (nv_wdata != 8'h00) ld_all00 <= 1'b0;
			if (nv_wdata != 8'hFF) ld_allff <= 1'b0;
			if (nv_addr < 5'd30)
				ld_sum <= ld_sum + (nv_addr[0] ? {12'd0, nv_wdata} : {4'd0, nv_wdata, 8'd0});
			else if (nv_addr == 5'd30)
				ld_ck_hi <= nv_wdata;
			else if (nv_addr == 5'd31) begin
				all00_fin  = ld_all00 && (nv_wdata == 8'h00);
				allff_fin  = ld_allff && (nv_wdata == 8'hFF);
				chk_ok_fin = ld_magic_ok && (ld_ck_calc != 16'h0000) &&
				             ({ld_ck_hi, nv_wdata} == ld_ck_calc);
				nv_owned        <= nv_present && (chk_ok_fin || all00_fin || allff_fin);
				nv_valid        <= nv_present && chk_ok_fin;
				nv_need_rebuild <= nv_present && !chk_ok_fin;
				nv_blank_init   <= nv_present && (all00_fin || allff_fin);
				osd_ram_q       <= ram_cfg;
				osd_pot_q       <= pot_on;
				osd_vpot_q      <= verbose_boot;
				osd_bsel_q      <= boot_sel;
			end
		end
	end
	else if (boot_init || config_reset) begin
		ck_bootdev    <= bootdev;
		ck_cdu        <= cd_unit;
		ck_verbose    <= verbose_boot;
		ck_pot        <= pot_on;
		ck_ram_cfg    <= ram_cfg;
		ck_idx        <= 6'd0;
		ck_sum        <= 20'd0;
		ck_prev_valid <= 1'b0;
		if (boot_full_pend) begin
			ck_full       <= 1'b1;
			ck_pat_simm   <= (ram_cfg != 2'd3);
			ck_pat_pot    <= 1'b1;
			ck_pat_boot   <= 1'b1;
			ck_emit_dirty <= 1'b0;
			ck_run        <= 1'b1;
		end else if (nv_present && nv_need_rebuild) begin
			ck_full       <= 1'b1;
			ck_pat_simm   <= (ram_cfg != 2'd3);
			ck_pat_pot    <= 1'b1;
			ck_pat_boot   <= 1'b1;
			ck_emit_dirty <= nv_blank_init;
			ck_run        <= 1'b1;
		end else if (nv_present && nv_valid) begin
			ck_full       <= 1'b0;
			ck_pat_simm   <= d_simm;
			ck_pat_pot    <= d_pot;
			ck_pat_boot   <= d_boot;
			ck_emit_dirty <= (d_simm | d_pot | d_boot);
			ck_run        <= (d_simm | d_pot | d_boot);
		end else begin
			ck_full       <= 1'b0;
			ck_pat_simm   <= (ram_cfg != 2'd3);
			ck_pat_pot    <= 1'b1;
			ck_pat_boot   <= 1'b1;
			ck_emit_dirty <= 1'b0;
			ck_run        <= 1'b1;
		end
	end
	else begin
		if (cr_q) begin
			osd_ram_q  <= ram_cfg;
			osd_pot_q  <= pot_on;
			osd_vpot_q <= verbose_boot;
			osd_bsel_q <= boot_sel;
			if (nv_present && nv_need_rebuild) begin
				nv_need_rebuild <= 1'b0;
				nv_blank_init   <= 1'b0;
				if (nv_owned) nv_valid <= 1'b1;
			end
		end
		if (ck_run) begin
			if (ck_prev_valid)
				ck_sum <= ck_sum + (ck_prev_odd ? {12'd0, ck_acc_byte} : {4'd0, ck_acc_byte, 8'd0});
			if (ck_idx < 6'd30) begin
				ck_prev_valid <= 1'b1;
				ck_prev_ovw   <= ck_is_ovw;
				ck_prev_odd   <= ck_idx[0];
				ck_prev_byte  <= ck_ovw_byte;
				ck_idx        <= ck_idx + 6'd1;
			end
			else if (ck_idx == 6'd30) begin
				ck_prev_valid <= 1'b0;
				ck_idx        <= 6'd31;
			end
			else if (ck_idx == 6'd31) begin
				ck_idx <= 6'd32;
			end
			else begin
				ck_run         <= 1'b0;
				boot_full_pend <= 1'b0;
				if (ck_emit_dirty) begin
					ck_emit_dirty <= 1'b0;
					nv_dirty      <= 1'b1;
				end
			end
		end
	end

	// The time of day keeps counting across a reset when clkctrl[7] (RTC_START)
	// is enabled.  dev_reset carries the CPU's RESET instruction, and the ROM's
	// clock test waits up to 1100 milliseconds for the seconds register to
	// change: restarting the prescaler on every RESET stops it ever getting
	// there, which is POST error 91.
	if (clkctrl[7])
		sec_presc <= sec_tick ? 1'd0 : sec_presc + 1'd1;
	if (sec_tick && scr2_2[0]) sec_pend <= 1'b1;
	if ((sec_tick || sec_pend) && !scr2_2[0]) begin
		sec_pend <= 1'b0;
		if (t_sec == 8'h59) begin
			t_sec <= 8'h00;
			if (t_min == 8'h59) begin
				t_min <= 8'h00;
				if (t_hour[7] ? (t_hour == 8'hB1) : (t_hour == 8'h23)) begin
					t_hour <= t_hour[7] ? 8'h92 : 8'h00;
					t_wday <= (t_wday == 8'h07) ? 8'h01 : (t_wday + 8'h01);
					if (t_mday == rtc_last_mday) begin
						t_mday <= 8'h01;
						if (t_month == 8'h12) begin
							t_month <= 8'h01;
							t_year  <= (t_year == 8'h99 || t_year == 8'hF9) ? 8'h00 : bcd_inc(t_year);
						end
						else t_month <= bcd_inc(t_month);
					end
					else t_mday <= bcd_inc(t_mday);
				end
				else if (t_hour[7]) begin
					if (t_hour == 8'h91)      t_hour <= 8'hB2; // 11 AM -> 12 PM
					else if (t_hour == 8'h92) t_hour <= 8'h81; // 12 AM -> 01 AM
					else if (t_hour == 8'hB2) t_hour <= 8'hA1; // 12 PM -> 01 PM
					else                      t_hour <= {t_hour[7:5], 5'd0} | bcd_inc({3'd0, t_hour[4:0]});
				end
				else t_hour <= bcd_inc(t_hour);
			end
			else t_min <= bcd_inc(t_min);
		end
		else t_sec <= bcd_inc(t_sec);
	end

	// seed the clock from the host once (the first hps_io update), using
	// Previous rtcnvram.c toBCDyr hex-decade encoding (0xA0..0xD7 for 2000..2037)
	ts_flag <= ts_host[32];
	if (!rtc_seeded && cv_st == CV_IDLE && (ts_flag != ts_host[32])) begin
		cv_secs <= (ts_host[31:0] > 32'd2145916799) ? 32'd2145916799 : ts_host[31:0];
		cv_days <= 0; cv_wday <= 3'd4;   // 1970-01-01 was a Thursday
		cv_year <= 0;
		cv_sec_bcd <= 8'h00; cv_min_bcd <= 8'h00; cv_hour_bcd <= 8'h00;
		cv_mday_bcd <= 8'h01; cv_mon_bcd <= 8'h01; cv_yy_bcd <= 8'h70;
		cv_st <= CV_DAYS;
	end
	case (cv_st)
		CV_DAYS:   if (cv_sec_ge) begin
				cv_secs <= cv_sec_sub[31:0]; cv_days <= cv_days + 1'd1;
				cv_wday <= (cv_wday == 3'd6) ? 3'd0 : cv_wday + 1'd1;
			end else cv_st <= CV_HOURS;
		CV_HOURS:  if (cv_sec_ge) begin cv_secs <= cv_sec_sub[31:0]; cv_hour_bcd <= cv_bcd_next; end
		           else cv_st <= CV_MINS;
		CV_MINS:   if (cv_sec_ge) begin cv_secs <= cv_sec_sub[31:0]; cv_min_bcd <= cv_bcd_next; end
		           else cv_st <= CV_SECS;
		CV_SECS:   if (cv_sec_ge) begin cv_secs <= cv_sec_sub[31:0]; cv_sec_bcd <= cv_bcd_next; end
		           else cv_st <= CV_YEARS;
		CV_YEARS:  if (cv_day_ge) begin
				cv_days <= cv_day_sub[15:0]; cv_year <= cv_year + 1'd1;
				cv_yy_bcd <= cv_bcd_next;
			end else cv_st <= CV_MONTHS;
		CV_MONTHS: if (cv_day_ge) begin cv_days <= cv_day_sub[15:0]; cv_mon_bcd <= cv_bcd_next; end
		           else cv_st <= CV_MDAY;
		CV_MDAY:   if (cv_day_ge) begin cv_days <= cv_day_sub[15:0]; cv_mday_bcd <= cv_bcd_next; end
		           else cv_st <= CV_DONE;
		CV_DONE: begin
			rtc_seeded <= 1'b1;
			cv_st <= CV_IDLE;
			t_sec   <= cv_sec_bcd;
			t_min   <= cv_min_bcd;
			t_hour  <= cv_hour_bcd;
			t_mday  <= cv_mday_bcd;
			t_month <= cv_mon_bcd;
			t_year  <= cv_yy_bcd;
			t_wday  <= {5'd0, cv_wday} + 8'd1;   // NeXT counts Sunday as 1
`ifdef VERILATOR
			$display("[%0t] RTC: seeded from host epoch %0d -> %02x/%02x/%02x %02x:%02x:%02x wday %0d", $time, ts_host[31:0],
			         cv_yy_bcd, cv_mon_bcd, cv_mday_bcd, cv_hour_bcd, cv_min_bcd, cv_sec_bcd, cv_wday + 1);
`endif
		end
		default: ;
	endcase

	if (reset) begin
		scr2_0 <= 8'h00;
		scr2_1 <= 8'h00;
		scr2_2 <= 8'h04;   // non-turbo: RTDATA idles high when RTCE=0 (rtc_interface_reset)
		scr2_3 <= 8'h00;
		rtc_phase <= 0;
		rtc_addr <= 0;
		rtc_val <= 0;
		intctrl[6] <= 1'b0; // clear RTC_POWERDOWN while preserving battery-backed clkctrl
	end
	else begin

		// SCR2 writes
		if (scr2_we) begin
			if (!addr1) begin
				if (be[1]) scr2_0 <= wdata[15:8];
				if (be[0]) scr2_1 <= wdata[7:0];
			end
			else begin
				if (be[1]) scr2_2 <= w_scr2_2;
				if (be[0]) scr2_3 <= wdata[7:0];
			end
		end

		// RTC serial interface, oldrtc_interface_io() in rtcnvram.c
		if (scr2_we && addr1 && be[1] && !w_scr2_2[0]) begin
			// RTCE low resets the interface and pulls RTDATA high on non-Turbo
			rtc_phase <= 0;
			rtc_addr <= 0;
			rtc_val <= 0;
			scr2_2 <= {w_scr2_2[7:3], 1'b1, w_scr2_2[1:0]};
		end
		else if (rtc_step) begin
			if (next_phase <= 5'd8) begin
				rtc_addr <= {rtc_addr[6:0], rtc_bit_in};
				rtc_phase <= next_phase;
			end
			else begin
				if (rtc_is_write) rtc_val <= rtc_wr_byte;
				else              rtc_val <= rtc_val_cur;

				if ((next_phase == 5'd9) && !rtc_is_write && rtc_is_clock &&
				    (rtc_addr[6:0] == 7'h30))
					rtc_firstup <= 1'b0;

				// reflect the interface data bit in SCR2 byte 2 readback
				scr2_2 <= {w_scr2_2[7:3], rtc_bit_out, w_scr2_2[1:0]};

				if (next_phase == 5'd16) begin
					if (rtc_is_write) begin
						if (rtc_is_clock) begin
							if (rtc_addr[6:0] >= 7'h20 && rtc_addr[6:0] <= 7'h26)
								sec_pend <= 1'b0;
							case (rtc_addr[6:0])
								7'h20: t_sec  <= rtc_wr_byte;
								7'h21: t_min  <= rtc_wr_byte;
								7'h22: t_hour <= rtc_wr_byte & 8'hBF;
								7'h23: t_wday <= rtc_wr_byte & 8'h07;
								7'h24: t_mday <= rtc_wr_byte;
								7'h25: t_month<= rtc_wr_byte;
								7'h26: t_year <= rtc_wr_byte;
								7'h31: clkctrl<= rtc_wr_byte;
								7'h32: intctrl<= rtc_wr_byte;
								default: ;
							endcase
						end
						else nv_dirty <= 1'b1;
					end
					// address auto-increment with the wrap rules from
					// oldrtc_interface_io()
					case (rtc_addr)
						8'h1F, 8'h9F: rtc_addr <= 8'h00;
						8'h32, 8'hB2: rtc_addr <= 8'h20;
						default:      rtc_addr <= rtc_addr + 8'd1;
					endcase
					rtc_phase <= 5'd8;
				end
				else rtc_phase <= next_phase;
			end
		end
	end
end

endmodule
