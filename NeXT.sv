//============================================================================
//
//  NeXT for MiSTer  --  NeXTcube 68040
//
//  Based on the MiSTer core template, the Previous emulator
//  (reference/previous) as the hardware reference, and the AP68040
//  CPU core (rtl/AP68040).
//
//  This program is free software; you can redistribute it and/or modify it
//  under the terms of the GNU General Public License as published by the Free
//  Software Foundation; either version 2 of the License, or (at your option)
//  any later version.
//
//  This program is distributed in the hope that it will be useful, but WITHOUT
//  ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
//  FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public License for
//  more details.
//
//  You should have received a copy of the GNU General Public License along
//  with this program; if not, write to the Free Software Foundation, Inc.,
//  51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.
//
//============================================================================

module emu
(
	`include "sys/emu_ports.vh"
);

///////// Default values for ports not used in this core /////////

assign USER_OUT = '1;
assign {UART_RTS, UART_DTR} = 0;
assign {SD_SCK, SD_MOSI, SD_CS} = 'Z;
assign {SDRAM_DQ, SDRAM_A, SDRAM_BA, SDRAM_CLK, SDRAM_CKE, SDRAM_DQML, SDRAM_DQMH, SDRAM_nWE, SDRAM_nCAS, SDRAM_nRAS, SDRAM_nCS} = 'Z;

assign VGA_SL = 0;
assign VGA_F1 = 0;
assign VGA_SCALER  = 0;
assign VGA_DISABLE = 0;
assign HDMI_FREEZE = 0;
assign HDMI_BLACKOUT = 0;
assign HDMI_BOB_DEINT = 0;

wire signed [15:0] audio_l, audio_r;   // from the KMS sound-out engine
assign AUDIO_S = 1;                    // signed samples
assign AUDIO_L = audio_l;
assign AUDIO_R = audio_r;
assign AUDIO_MIX = 0;

assign LED_POWER = 0;
assign BUTTONS = 0;

//////////////////////////////////////////////////////////////////

// The MegaPixel display is 1120 x 832, which is 35:26 exactly (not 4:3:
// declaring 4:3 makes the scaler squeeze 1120 columns into 1109 at 1x
// integer scaling and blurs the one-pixel font strokes).
wire [1:0] ar = status[122:121];

assign VIDEO_ARX = (!ar) ? 12'd35 : (ar - 1'd1);
assign VIDEO_ARY = (!ar) ? 12'd26 : 12'd0;

`include "build_id.v"
localparam CONF_STR = {
	"NeXT;UART9600:19200:38400:57600,MIDI;",
	// SC slots: main remembers the mounted image in config/NeXT.s<n> and
	// re-mounts it at core start, so the ROM auto-boots from the disk.
	// The removable media (CD-ROM, floppy, MO) stay plain S slots.
	"F1,BINROM,Boot ROM;",
	"SC0,VHDIMG,SCSI Disk 0;",
	"SC1,VHDIMG,SCSI Disk 1;",
	"S3,ISOCUEBINCHD,CD-ROM;",
	"S4,IMGIMAFLPVFDFD ,Floppy;",
	"S5,IMGMO OD ,Magneto-optical;",
	"SC6,NVRBINRAM,NVRAM;",
	"-;",
	"O[122:121],Aspect ratio,Original,Full Screen,[ARC1],[ARC2];",
	"O[54:52],Network,Off,eth0,eth1,macvlan,tap0;",
	"O[58],Ethernet cable,Connected,Disconnected;",
	"O[59],Audio input,Silence,ADC;",
	"O[62],Serial UART,Port A,Port B;",
	"O[57:55],Boot device,Auto,Disk,Floppy,Network,ROM Default,Optical,CD-ROM probe;",
	"O[60],Boot display,Graphical,Verbose;",
	"O[61],Command key,Win (PC),Alt (NeXT);",
	"-;",
	"R[63],Save NVRAM;",
	"T[0],Reset;",
	"R[0],Reset and close OSD;",
	"v,0;",
	"V,v",`BUILD_DATE
};

wire forced_scandoubler;
wire   [1:0] buttons;
wire [127:0] status;
wire  [32:0] TIMESTAMP;      // the HPS clock (Unix seconds), seeds the NeXT RTC
wire  [10:0] ps2_key;
wire  [24:0] ps2_mouse;
wire        enet_connected = |status[54:52] && !status[58];

wire        ioctl_download;
wire [15:0] ioctl_index;
wire        ioctl_wr;
wire [26:0] ioctl_addr;
wire  [7:0] ioctl_dout;

// Seven slots is the ceiling, and it is the host that sets it, not
// hps_io's VDNUM: the mount is announced in a single byte,
// (1 << slot) | (read only ? 0x80), and hps_io reads bit 7 of that
// byte as the read-only flag.  Slot 7 collides with it, and slots 8
// and 9 shift clean out of the byte - leaving a mask of zero, which
// hps_io treats as "no slot given" and turns into slot 0.  An optical
// image mounted at S8 therefore arrived as a mount of SCSI target 0,
// carrying the wrong size.  VDNUM 7 uses slots 0..6 (0..3 SCSI/CD-ROM,
// 4 Floppy, 5 Magneto-optical, 6 persistent 32-byte NVRAM), keeping bit 7
// strictly as the host read-only flag.
//
// Four SCSI targets, one floppy, one magneto-optical drive, and NVRAM.  ISO
// is deliberately not accepted by the MO slot: this controller consumes
// NeXT's 1296-byte encoded MO sectors, while a CD-ROM is a 2048-byte SCSI
// target and needs a different target implementation.
wire  [6:0] img_mounted_v, sd_ack_v;
wire  [0:0] nvimg_mounted = img_mounted_v[6:6];
wire  [1:0] oimg_mounted  = {1'b0, img_mounted_v[5]};
wire        osd_unit;
wire [31:0] osd_lba;
wire        osd_rd, osd_wr;
wire  [7:0] osd_buff_din;
wire        osd_ack       = sd_ack_v[5];
wire  [5:0] img_mounted   = {2'b00, img_mounted_v[3], 1'b0, img_mounted_v[1:0]};
wire  [1:0] fimg_mounted  = {1'b0, img_mounted_v[4]};
wire  [2:0] sd_unit;
wire        fsd_unit;
// One engine, six possible targets: only targets 0..3 have host slots in
// this build.  Keep the complete target number until this final routing
// point so target 2/3 cannot alias target 0/1.
wire        sd_ack        = (sd_unit < 3'd4) ? sd_ack_v[sd_unit] : 1'b0;
wire        fsd_ack       = sd_ack_v[4];
// the engine serves one target at a time: its request goes to that slot
wire  [5:0] scsi_onehot   = 6'd1 << sd_unit;
wire [31:0] fsd_lba;
wire        fsd_rd, fsd_wr, fsd_buff_wr;
wire  [7:0] fsd_buff_din;
wire        img_readonly;
wire [63:0] img_size;
wire [31:0] sd_lba;
wire        sd_rd, sd_wr;
wire [13:0] sd_buff_addr;
wire  [5:0] sd_blk_cnt, osd_blk_cnt;
wire  [7:0] sd_buff_dout, sd_buff_din;
wire        sd_buff_wr;

reg         nv_sd_rd = 0, nv_sd_wr = 0;
wire  [7:0] nv_rdata;
wire  [7:0] nv_sd_din = (sd_buff_addr[13:5] == 9'd0) ? nv_rdata : 8'h00;

hps_io #(.CONF_STR(CONF_STR), .VDNUM(7)) hps_io
(
	.clk_sys(clk_sys),
	.HPS_BUS(HPS_BUS),
	.EXT_BUS(),
	.gamma_bus(),

	.forced_scandoubler(forced_scandoubler),

	.buttons(buttons),
	.status(status),
	.status_menumask(0),
	.TIMESTAMP(TIMESTAMP),

	.ioctl_download(ioctl_download),
	.ioctl_index(ioctl_index),
	.ioctl_wr(ioctl_wr),
	.ioctl_addr(ioctl_addr),
	.ioctl_dout(ioctl_dout),

	.img_mounted(img_mounted_v),
	.img_readonly(img_readonly),
	.img_size(img_size),
	.sd_lba('{sd_lba, sd_lba, sd_lba, sd_lba, fsd_lba, osd_lba, 32'd0}),
	.sd_rd({nv_sd_rd, osd_rd, fsd_rd, {4{sd_rd}} & scsi_onehot[3:0]}),
	.sd_wr({nv_sd_wr, osd_wr, fsd_wr, {4{sd_wr}} & scsi_onehot[3:0]}),
	.sd_ack(sd_ack_v),
	.sd_blk_cnt('{6'd0, 6'd0, 6'd0, sd_blk_cnt, 6'd0, osd_blk_cnt, 6'd0}),
	.sd_buff_addr(sd_buff_addr),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_din('{sd_buff_din, sd_buff_din, sd_buff_din, sd_buff_din,
	               fsd_buff_din, osd_buff_din, nv_sd_din}),
	.sd_buff_wr(sd_buff_wr),

	.ps2_key(ps2_key),
	.ps2_mouse(ps2_mouse)
);

///////////////////////   CLOCKS   ///////////////////////////////

// The AP68040 closes timing around 30 MHz on this device (the proven
// Minimig-AGA integration runs it at 28.7 MHz), so the system runs at
// 28 MHz and the 1600x912 pixel timing gets its own 100 MHz clock.
wire clk_sys;   // 28 MHz: CPU, devices, DDR3
wire clk_vid;   // 100 MHz: pixel clock
pll pll
(
	.refclk(CLK_50M),
	.rst(0),
	.outclk_0(clk_sys),
	.outclk_1(clk_vid)
);

// hold the machine in reset until a boot ROM has been loaded
wire rom_download = ioctl_download && (ioctl_index[5:0] <= 6'd1);
reg  rom_loaded = 0;
always @(posedge clk_sys) if (rom_download) rom_loaded <= 1;

// Persistent 32-byte NVRAM controller (SD slot 6): auto-loads block 0 on
// mount, preserves persisted NVRAM across resets when non-empty (or auto-
// initializes and saves a blank mounted .nvr file), auto-saves ~1 s after
// guest NVRAM writes, and supports manual OSD Save NVRAM (status[63]).
wire       nv_dirty;
reg        nv_mounted = 0, nv_ro = 0, nv_loaded = 0, nv_seen_nz = 0;
reg        nv_busy = 0, nv_loading = 0;
reg        nv_old_ack = 0, nv_old_save = 0, nv_old_mnt = 0;
reg        nv_save_pend = 0;
reg [24:0] nv_save_tmr = 0;
reg  [4:0] nv_rst_cnt = 0;
wire       nv_we = nv_busy && nv_loading && sd_ack_v[6] && sd_buff_wr &&
                   (sd_buff_addr[13:5] == 9'd0);

always @(posedge clk_sys) begin
	nv_old_ack  <= sd_ack_v[6];
	nv_old_save <= status[63];
	nv_old_mnt  <= nvimg_mounted[0];
	if (nv_rst_cnt != 5'd0) nv_rst_cnt <= nv_rst_cnt - 5'd1;

	if (nvimg_mounted[0] && !nv_old_mnt) begin
		nv_mounted   <= (img_size >= 64'd32);
		nv_ro        <= img_readonly;
		nv_loaded    <= 1'b0;
		nv_save_pend <= 1'b0;
		nv_save_tmr  <= 25'd0;
	end

	if (nv_we && (sd_buff_dout != 8'h00)) nv_seen_nz <= 1'b1;

	if (nv_dirty && nv_mounted && !nv_ro) begin
		nv_save_pend <= 1'b1;
		nv_save_tmr  <= 25'd28000000;
	end else if (nv_save_pend && (nv_save_tmr != 25'd0)) begin
		nv_save_tmr  <= nv_save_tmr - 25'd1;
	end

	if (sd_ack_v[6] && !nv_old_ack) begin
		nv_sd_rd <= 1'b0;
		nv_sd_wr <= 1'b0;
	end

	if (!nv_busy) begin
		if (nvimg_mounted[0] && !nv_old_mnt && (img_size >= 64'd32)) begin
			nv_busy    <= 1'b1;
			nv_loading <= 1'b1;
			nv_sd_rd   <= 1'b1;
			nv_seen_nz <= 1'b0;
		end else if (((status[63] && !nv_old_save) ||
		              (nv_save_pend && (nv_save_tmr == 25'd0))) &&
		             nv_mounted && !nv_ro) begin
			nv_busy      <= 1'b1;
			nv_loading   <= 1'b0;
			nv_sd_wr     <= 1'b1;
			nv_save_pend <= 1'b0;
		end
	end else if (nv_old_ack && !sd_ack_v[6]) begin
		nv_busy <= 1'b0;
		if (nv_loading) begin
			nv_loading <= 1'b0;
			nv_loaded  <= nv_seen_nz;
			nv_rst_cnt <= 5'h1F;
			if (!nv_seen_nz && nv_mounted && !nv_ro) begin
				nv_save_pend <= 1'b1;
				nv_save_tmr  <= 25'd28000000;
			end
		end
	end
end

// Registered so the net can ride a global network (NeXT.qsf GLOBAL_SIGNAL):
// it fans out to some 5,500 registers and was the largest net on ordinary
// routing in a design whose peak interconnect usage sits at 95%.
reg  reset = 1;
always @(posedge clk_sys) reset <= RESET | status[0] | buttons[1] | rom_download | ~rom_loaded | (nv_rst_cnt != 5'd0);

// Codec sound input (CHANNEL_SOUNDIN 0x80 + LTC2308 ADC 321-tap M10K FIR) is
// enabled by default; define NEXT_NO_SND_IN=1 only for stripped area builds.
wire signed [15:0] adc_audio_in;
`ifdef NEXT_NO_SND_IN
localparam SND_IN_EN = 0;
assign adc_audio_in = 16'sd0;
`else
localparam SND_IN_EN = 1;
next_audio_adc #(.CLK_REAL_HZ(28000000)) adc_input
(
	.clk(clk_sys), .reset(reset), .ADC_BUS(ADC_BUS), .audio_in(adc_audio_in)
);
`endif

///////////////////////   SYSTEM    //////////////////////////////

wire        hsync, vsync, hblank, vblank;
wire  [7:0] gray;
wire        led;

wire        ram_req, ram_we, ram_ack;
wire  [3:0] ram_be;
wire [23:0] ram_addr;
wire [31:0] ram_din, ram_dout;
wire        ram_line_valid;
wire [21:0] ram_line_tag;
wire [127:0] ram_line_data;

wire        btx_req, btx_rd, btx_ack, btx_done;
wire [10:0] btx_len, btx_addr;
wire  [7:0] btx_q;
wire        brx_start, brx_valid, brx_ready;
wire [10:0] brx_len;
wire  [7:0] brx_data;
wire [47:0] enet_mac;

`ifdef NEXT_EXCEPTION_DIAG
localparam DEBUG_EXCEPTIONS = 2;
`else
localparam DEBUG_EXCEPTIONS = 0;
`endif
wire dbg_exception_valid;
wire [511:0] dbg_exception;

// Route MiSTer UART (Console / PPP / midilink MIDI) to Z8530 Port A (ttya /
// MIDI unit 0) or Port B (ttyb / MIDI unit 1).  Idle serial RX line is mark.
wire scc_txd_a, scc_rxd_a, scc_txd_b, scc_rxd_b;
wire uart_on_b  = status[62];
assign UART_TXD  = uart_on_b ? scc_txd_b : scc_txd_a;
assign scc_rxd_a = uart_on_b ? 1'b1      : UART_RXD;
assign scc_rxd_b = uart_on_b ? UART_RXD  : 1'b1;

// CLK_HZ sets the machine's microsecond tick: with the 28 MHz system
// clock this is a virtual microsecond (the machine runs at 112 percent
// of real time, uniformly), chosen to satisfy the boot ROM's CPU-speed
// calibration invariant (see DBCC_FLOOR in next_system.sv):
//     (CLK_HZ / 1e6) = 6.25 * DBCC_FLOOR
// The ROM's delay() loop is a bare dbf, which the Quadra 800 AP68040
// tree runs in 2 clocks per iteration (measured, docs/CPU_NEXT_PORT.md);
// the host keeps consecutive DBcc executions 4 enabled clocks apart, as
// on a real 68040, so 6.25 iterations per microsecond need 25 clocks.
// Nothing else is slowed (CPU_PACE 1/1).
next_system #(
	.CLK_HZ(25000000),
	.DBCC_FLOOR(4),
	.CPU_PACE_NUM(1),
	.CPU_PACE_DEN(1),
	.CLK_REAL_HZ(28000000),   // the real clk_sys, so the clock keeps time
	.DEBUG_EXCEPTIONS(DEBUG_EXCEPTIONS),
	.SND_IN_EN(SND_IN_EN)
) system
(
	.clk(clk_sys),
	.clk_vid(clk_vid),
	.reset(reset),

	.ps2_key(ps2_key),
	.ps2_mouse(ps2_mouse),
	.swap_cmd_alt(status[61]),
	.boot_sel(status[57:55]),
	.verbose_boot(status[60]),
	.ts_host(TIMESTAMP),
	.nv_active(nv_busy),
	.nv_addr(sd_buff_addr[4:0]),
	.nv_wdata(sd_buff_dout),
	.nv_we(nv_we),
	.nv_rdata(nv_rdata),
	.nv_loaded(nv_loaded),
	.nv_dirty(nv_dirty),
	.enet_connected(enet_connected),

	.oimg_mounted(oimg_mounted),
	.oimg_readonly(img_readonly),
	.oimg_size(img_size),
	.osd_unit(osd_unit),
	.osd_lba(osd_lba),
	.osd_rd(osd_rd),
	.osd_wr(osd_wr),
	.osd_ack(osd_ack),
	.osd_buff_din(osd_buff_din),

	.fimg_mounted(fimg_mounted),
	.fsd_unit(fsd_unit),
	.fimg_readonly(img_readonly),
	.fimg_size(img_size),
	.fsd_lba(fsd_lba),
	.fsd_rd(fsd_rd),
	.fsd_wr(fsd_wr),
	.fsd_ack(fsd_ack),
	.fsd_buff_addr(sd_buff_addr[8:0]),
	.fsd_buff_dout(sd_buff_dout),
	.fsd_buff_din(fsd_buff_din),
	.fsd_buff_wr(sd_buff_wr),

	.img_mounted(img_mounted),
	.img_readonly(img_readonly),
	.img_size(img_size),
	.sd_unit(sd_unit),
	.sd_blk_cnt(sd_blk_cnt),
	.osd_blk_cnt(osd_blk_cnt),
	.sd_lba(sd_lba),
	.sd_rd(sd_rd),
	.sd_wr(sd_wr),
	.sd_ack(sd_ack),
	.sd_buff_addr(sd_buff_addr[12:0]),   // multi-block: the ECC exchange (3) and audio frames (5)
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_din(sd_buff_din),
	.sd_buff_wr(sd_buff_wr),

	.rom_wr(ioctl_wr & rom_download),
	.rom_waddr(ioctl_addr[16:0]),
	.rom_wdata(ioctl_dout),

	.hsync(hsync),
	.vsync(vsync),
	.hblank(hblank),
	.vblank(vblank),
	.gray(gray),

	.ram_req(ram_req),
	.ram_we(ram_we),
	.ram_be(ram_be),
	.ram_addr(ram_addr),
	.ram_din(ram_din),
	.ram_dout(ram_dout),
	.ram_ack(ram_ack),
	.ram_line_valid(ram_line_valid),
	.ram_line_tag(ram_line_tag),
	.ram_line_data(ram_line_data),

	.led(led),
	.audio_in(status[59] ? adc_audio_in : 16'sd0),
	.audio_l(audio_l),
	.audio_r(audio_r),

	.btx_req(btx_req),
	.btx_len(btx_len),
	.btx_addr(btx_addr),
	.btx_rd(btx_rd),
	.btx_q(btx_q),
	.btx_ack(btx_ack),
	.btx_done(btx_done),
	.brx_start(brx_start),
	.brx_len(brx_len),
	.brx_valid(brx_valid),
	.brx_data(brx_data),
	.brx_ready(brx_ready),
	.enet_mac(enet_mac),

	.scc_txd_a(scc_txd_a),
	.scc_rxd_a(scc_rxd_a),
	.scc_txd_b(scc_txd_b),
	.scc_rxd_b(scc_rxd_b),

	.dbg_pc(),
	.dbg_halted(),
	.dbg_ipl(),
	.dbg_exception_valid(dbg_exception_valid),
	.dbg_exception(dbg_exception)
);

//////////////////////////////   DRIVE LIGHTS   /////////////////////////////
//
//  A card access lasts a few hundred microseconds and no eye would
//  catch it, so each light is held on for a moment after the last one -
//  the way a drive's own lamp lingers rather than strobing.  The floppy
//  keeps its own light, as it does on a real machine and as Minimig
//  wires it; the disk light covers the SCSI targets and the optical
//  drives together, which is what the front of a cube shows.
//
//  b[1] = 0 leaves the framework's own status OR'd in, per sys/.

localparam [21:0] LED_HOLD = 22'd1400000;   // ~50 ms at 28 MHz

reg [21:0] disk_lamp = 0;
reg [21:0] flp_lamp  = 0;

always @(posedge clk_sys) begin
	if (sd_rd | sd_wr | osd_rd | osd_wr | nv_sd_rd | nv_sd_wr) disk_lamp <= LED_HOLD;
	else if (disk_lamp != 0)             disk_lamp <= disk_lamp - 1'd1;

	if (fsd_rd | fsd_wr)                 flp_lamp <= LED_HOLD;
	else if (flp_lamp != 0)              flp_lamp <= flp_lamp - 1'd1;
end

// the machine drives its own light through SCR2; the drives add theirs
assign LED_USER = led | (flp_lamp != 0);
assign LED_DISK = {1'b0, disk_lamp != 0};

///////////////////////   DDR3 RAM   /////////////////////////////

assign DDRAM_CLK = clk_sys;

// guest RAM and the ethernet bridge mailbox share the DDRAM port
wire        ga_rd, ga_we, ga_busy, ga_dout_ready;
wire [28:0] ga_addr;
wire [63:0] ga_din, ga_dout;
wire  [7:0] ga_be, ga_burst;

wire        eb_req, eb_we, eb_ack;
wire [28:0] eb_addr;
wire [63:0] eb_wdata, eb_rdata;

wire mb_req, mb_we, mb_ack;
wire [28:0] mb_addr;
wire [63:0] mb_wdata, mb_rdata;
generate if (DEBUG_EXCEPTIONS) begin : g_exception_diag
	wire capture_valid;
	wire [511:0] capture_data;
	next_exception_trigger exception_trigger (
		.clk(clk_sys), .reset(reset),
		.event_valid(dbg_exception_valid), .event_data(dbg_exception),
		.capture_valid(capture_valid), .capture_data(capture_data)
	);
	next_exception_mailbox #(.INPUT_HELD(1)) exception_mailbox (
		.clk(clk_sys), .reset(reset),
		.event_valid(capture_valid), .event_data(capture_data),
		.b_req(eb_req), .b_we(eb_we), .b_addr(eb_addr),
		.b_wdata(eb_wdata), .b_rdata(eb_rdata), .b_ack(eb_ack),
		.m_req(mb_req), .m_we(mb_we), .m_addr(mb_addr),
		.m_wdata(mb_wdata), .m_rdata(mb_rdata), .m_ack(mb_ack)
	);
end else begin : g_no_exception_diag
	assign mb_req = eb_req;
	assign mb_we = eb_we;
	assign mb_addr = eb_addr;
	assign mb_wdata = eb_wdata;
	assign eb_rdata = mb_rdata;
	assign eb_ack = mb_ack;
end endgenerate

next_ddram ddram
(
	.clk(clk_sys),
	.reset(reset),

	.ram_req(ram_req),
	.ram_we(ram_we),
	.ram_be(ram_be),
	.ram_addr(ram_addr),
	.ram_din(ram_din),
	.ram_dout(ram_dout),
	.ram_ack(ram_ack),
	.ram_line_valid(ram_line_valid),
	.ram_line_tag(ram_line_tag),
	.ram_line_data(ram_line_data),

	.DDRAM_BUSY(ga_busy),
	.DDRAM_BURSTCNT(ga_burst),
	.DDRAM_ADDR(ga_addr),
	.DDRAM_DOUT(ga_dout),
	.DDRAM_DOUT_READY(ga_dout_ready),
	.DDRAM_RD(ga_rd),
	.DDRAM_DIN(ga_din),
	.DDRAM_BE(ga_be),
	.DDRAM_WE(ga_we)
);

next_ddram_arb ddram_arb
(
	.clk(clk_sys),
	.reset(reset),

	.a_rd(ga_rd),
	.a_we(ga_we),
	.a_addr(ga_addr),
	.a_din(ga_din),
	.a_be(ga_be),
	.a_burst(ga_burst),
	.a_busy(ga_busy),
	.a_dout(ga_dout),
	.a_dout_ready(ga_dout_ready),

	.b_req(mb_req),
	.b_we(mb_we),
	.b_addr(mb_addr),
	.b_wdata(mb_wdata),
	.b_rdata(mb_rdata),
	.b_ack(mb_ack),

	.DDRAM_BUSY(DDRAM_BUSY),
	.DDRAM_BURSTCNT(DDRAM_BURSTCNT),
	.DDRAM_ADDR(DDRAM_ADDR),
	.DDRAM_DOUT(DDRAM_DOUT),
	.DDRAM_DOUT_READY(DDRAM_DOUT_READY),
	.DDRAM_RD(DDRAM_RD),
	.DDRAM_DIN(DDRAM_DIN),
	.DDRAM_BE(DDRAM_BE),
	.DDRAM_WE(DDRAM_WE)
);

next_enet_bridge #(.CLK_HZ(32000000)) enet_bridge
(
	.clk(clk_sys),
	.reset(reset),
	.enable(enet_connected),

	.btx_req(btx_req),
	.btx_len(btx_len),
	.btx_addr(btx_addr),
	.btx_rd(btx_rd),
	.btx_q(btx_q),
	.btx_ack(btx_ack),
	.btx_done(btx_done),

	.brx_start(brx_start),
	.brx_len(brx_len),
	.brx_valid(brx_valid),
	.brx_data(brx_data),
	.brx_ready(brx_ready),

	.guest_mac(enet_mac),

	.m_req(eb_req),
	.m_we(eb_we),
	.m_addr(eb_addr),
	.m_wdata(eb_wdata),
	.m_rdata(eb_rdata),
	.m_ack(eb_ack)
);

///////////////////////   VIDEO    ///////////////////////////////

assign CLK_VIDEO = clk_vid;
assign CE_PIXEL  = 1;

assign VGA_DE = ~(hblank | vblank);
assign VGA_HS = hsync;
assign VGA_VS = vsync;
assign VGA_R  = gray;
assign VGA_G  = gray;
assign VGA_B  = gray;

endmodule
