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

assign {SD_SCK, SD_MOSI, SD_CS} = 'Z;
assign {SDRAM_DQ, SDRAM_A, SDRAM_BA, SDRAM_CLK, SDRAM_CKE, SDRAM_DQML, SDRAM_DQMH, SDRAM_nWE, SDRAM_nCAS, SDRAM_nRAS, SDRAM_nCS} = 'Z;

assign VGA_SL = 0;
assign VGA_F1 = 0;
assign VGA_SCALER  = 0;
assign VGA_DISABLE = 0;
assign HDMI_FREEZE = 0;
assign HDMI_BLACKOUT = 0;
assign HDMI_BOB_DEINT = 0;

wire signed [15:0] audio_l, audio_r;   // from the KMS/DSP/CD sound-out mixer
assign AUDIO_S = 1;                    // signed samples
assign AUDIO_MIX = 0;

assign LED_POWER = 0;
assign BUTTONS = 0;

//////////////////////////////////////////////////////////////////

// The MegaPixel display is 1120 x 832, which is 35:26 exactly (not 4:3:
// declaring 4:3 makes the scaler squeeze 1120 columns into 1109 at 1x
// integer scaling and blurs the one-pixel font strokes).  video_freak drives
// VIDEO_ARX/VIDEO_ARY and VGA_DE below (V-Integer default: 1:1 1120x832).
wire [1:0] ar = status[122:121];

`include "build_id.v"
localparam CONF_STR = {
	"NeXT;UART9600:19200:38400:57600:115200,MIDI;",
	// SC slots: main remembers the mounted image in config/NeXT.s<n> and
	// re-mounts it at core start, so the ROM auto-boots from the disk.
	// The removable media (CD-ROM, floppy, MO) stay plain S slots.
	"F1,BINROM,Boot ROM;",
	"SC0,HDAVHDIMG,SCSI Disk 0;",
	"SC1,HDAVHDIMG,SCSI Disk 1;",
	"SC2,HDAVHDIMG,SCSI Disk 2;",
	"SC3,ISOCUEBINCHD,CD-ROM;",
	"SC4,IMGIMAFLPVFDFD ,Floppy;",
	"SC5,IMGMO OD ,Magneto-optical;",
	"SC6,NVRRAM,NVRAM;",
	"-;",
	"O[122:121],Aspect ratio,Original,Full Screen,[ARC1],[ARC2];",
	"O[125:123],Scale,V-Integer,Normal,Narrower HV-Integer,Wider HV-Integer;",
	"O[4:3],Memory,64MB,32MB,16MB;",
	"O[15],DSP memory,24KB,96KB;",
	"O[19:18],Laser Printer,Letter,A4,Off;",
	"O[54:52],Network,Off,eth0,eth1,macvlan,tap0;",
	"O[58],Ethernet cable,Connected,Disconnected;",
	"O[16],Audio input,Silence,ADC;",
	"O[21:20],ADC gain,0 dB,+6 dB,+12 dB,-6 dB;",
	"O[62],Serial UART,Port A,Port B;",
	"h1-;",
	"h1-,MT32-pi:;",
	"h1O[24],Use MT32-pi,Yes,No;",
	"h1O[25],MT32-pi on port,B,A;",
	"h1O[42:41],Show Info,No,Yes;",
	"h1O[26],Synth,Munt,FluidSynth;",
	"h1O[28:27],Munt ROM,MT-32 v1,MT-32 v2,CM-32L;",
	"h1O[31:29],SoundFont,0,1,2,3,4,5,6,7;",
	"h1R[40],Reset Hanging Notes;",
	"h1-;",
	"O[57:55],Boot device,Auto,Disk,Floppy,Network,ROM Default,Optical,CD-ROM probe;",
	"O[60],Boot display,Graphical,Verbose;",
	"O[5],Self test,On,Off;",
	"O[61],Command key,Win (PC),Alt (NeXT);",
	"-;",
	"T[10],Power key;",
	"T[11],NMI (monitor);",
	"R[63],Save NVRAM;",
	"R[14],Load NVRAM;",
	"T[0],Reset;",
	"R[0],Reset and close OSD;",
	"I,",
	"MT32-pi: SoundFont #0,",
	"MT32-pi: SoundFont #1,",
	"MT32-pi: SoundFont #2,",
	"MT32-pi: SoundFont #3,",
	"MT32-pi: SoundFont #4,",
	"MT32-pi: SoundFont #5,",
	"MT32-pi: SoundFont #6,",
	"MT32-pi: SoundFont #7,",
	"MT32-pi: MT-32 v1,",
	"MT32-pi: MT-32 v2,",
	"MT32-pi: CM-32L,",
	"MT32-pi: Unknown mode;",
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
wire  [5:0] img_mounted   = {2'b00, img_mounted_v[3:0]};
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

wire        mt32_available, mt32_newmode;
reg   [1:0] mt32_avail_s   = 2'b00;
reg   [2:0] mt32_newmode_s = 3'b000;
reg         mt32_info_req  = 1'b0;
reg   [7:0] mt32_info_disp = 8'd0;

hps_io #(.CONF_STR(CONF_STR), .VDNUM(7)) hps_io
(
	.clk_sys(clk_sys),
	.HPS_BUS(HPS_BUS),
	.EXT_BUS(),
	.gamma_bus(),

	.forced_scandoubler(forced_scandoubler),

	.buttons(buttons),
	.status(status),
	.status_menumask({13'd0, mt32_newmode_s[1], mt32_avail_s[1], 1'b0}),
	.info_req(mt32_info_req),
	.info(mt32_info_disp),
	.TIMESTAMP(TIMESTAMP),

	.ioctl_download(ioctl_download),
	.ioctl_index(ioctl_index),
	.ioctl_wr(ioctl_wr),
	.ioctl_addr(ioctl_addr),
	.ioctl_dout(ioctl_dout),
	.ioctl_wait(rom_dl_req),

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

// Main PLL generates phase-aligned 28 MHz clk_sys (bus/devices/DDR3) and
// 56 MHz clk_cpu (2x pipelined AP68040); pll_vid generates 100 MHz clk_vid.
wire clk_sys;   // 28 MHz: bus, devices, DDR3
wire clk_cpu;   // 56 MHz: 2x AP68040 processor clock
wire pll_locked;
pll pll
(
	.refclk(CLK_50M),
	.rst(0),
	.outclk_0(clk_sys),
	.outclk_1(clk_cpu),
	.locked(pll_locked)
);

wire clk_vid;   // 100 MHz: pixel clock
wire pllv_locked;
pll_vid pllv
(
	.refclk(CLK_50M),
	.rst(0),
	.outclk_0(clk_vid),
	.locked(pllv_locked)
);

// Boot ROM download (128 KB): accepts boot0.rom (index 0), legacy boot1.rom
// ($0040), or manual OSD Load ROM (index[5:0]==1), rejecting boot2/3.rom,
// captures station MAC from bytes 8..13, and streams 16-bit big-endian words
// into HPS DDR3 at 0x34000000 (saving 96 on-chip M10K blocks).
wire rom_download = ioctl_download &&
                    ((ioctl_index == 16'd0) || (ioctl_index == 16'h0040) ||
                     (ioctl_index[5:0] == 6'd1));
reg        rom_loaded  = 0;
reg        rom_dl_d    = 0;
reg  [7:0] rom_even    = 0;
reg [47:0] rom_mac     = 48'd0;
reg        rom_dl_req  = 0;
reg [23:0] rom_dl_addr = 24'd0;
reg  [3:0] rom_dl_be   = 4'd0;
reg [31:0] rom_dl_din  = 32'd0;
always @(posedge clk_sys) begin
	rom_dl_d <= rom_download;
	if (rom_dl_req && ram_ack) rom_dl_req <= 1'b0;
	if (rom_download && ioctl_wr) begin
		if (!ioctl_addr[0]) begin
			rom_even <= ioctl_dout;
		end else begin
			rom_dl_req  <= 1'b1;
			rom_dl_addr <= {9'd0, ioctl_addr[16:2]};
			rom_dl_be   <= ioctl_addr[1] ? 4'b0011 : 4'b1100;
			rom_dl_din  <= {2{rom_even, ioctl_dout}};
		end
		case (ioctl_addr)
			27'd8:  rom_mac[47:40] <= ioctl_dout;
			27'd9:  rom_mac[39:32] <= ioctl_dout;
			27'd10: rom_mac[31:24] <= ioctl_dout;
			27'd11: rom_mac[23:16] <= ioctl_dout;
			27'd12: rom_mac[15:8]  <= ioctl_dout;
			27'd13: rom_mac[7:0]   <= ioctl_dout;
			default: ;
		endcase
	end
	if (rom_dl_d && !rom_download) rom_loaded <= 1'b1;
end

// Persistent 32-byte NVRAM controller (SD slot 6): accepts only 32..512-byte
// images, auto-loads block 0 on mount, auto-saves ~1 s after guest writes or
// selective OSD delta patches only when nv_owned (valid NI_RESET==9 + 16-bit
// checksum or blank 0x00/0xFF) or after manual Save NVRAM, and supports manual
// Save/Load NVRAM (status[63]/status[14]).
wire       nv_dirty, nv_owned;
wire       nv_size_ok = (img_size >= 64'd32) && (img_size <= 64'd512);
reg        nv_mounted = 0, nv_ro = 0, nv_loaded = 0, nv_saved = 0;
reg        nv_busy = 0, nv_loading = 0;
reg        nv_old_ack = 0, nv_old_save = 0, nv_old_load = 0, nv_old_mnt = 0;
reg        nv_save_pend = 0;
reg [24:0] nv_save_tmr = 0;
reg  [4:0] nv_rst_cnt = 0;
wire       nv_we = nv_busy && nv_loading && sd_ack_v[6] && sd_buff_wr &&
                   (sd_buff_addr[13:5] == 9'd0);

always @(posedge clk_sys) begin
	nv_old_ack  <= sd_ack_v[6];
	nv_old_save <= status[63];
	nv_old_load <= status[14];
	nv_old_mnt  <= nvimg_mounted[0];
	if (nv_rst_cnt != 5'd0) nv_rst_cnt <= nv_rst_cnt - 5'd1;

	if (nvimg_mounted[0] && !nv_old_mnt) begin
		nv_mounted   <= nv_size_ok;
		nv_ro        <= img_readonly;
		nv_loaded    <= 1'b0;
		nv_saved     <= 1'b0;
		nv_save_pend <= 1'b0;
		nv_save_tmr  <= 25'd0;
	end

	if (nv_dirty && nv_mounted && !nv_ro && (nv_owned || nv_saved)) begin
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
		if ((nvimg_mounted[0] && !nv_old_mnt && nv_size_ok) ||
		    (status[14] && !nv_old_load && nv_mounted)) begin
			nv_busy    <= 1'b1;
			nv_loading <= 1'b1;
			nv_sd_rd   <= 1'b1;
		end else if (((status[63] && !nv_old_save) ||
		              (nv_save_pend && (nv_save_tmr == 25'd0))) &&
		             nv_mounted && !nv_ro) begin
			nv_busy      <= 1'b1;
			nv_loading   <= 1'b0;
			nv_sd_wr     <= 1'b1;
			nv_save_pend <= 1'b0;
			if (status[63] && !nv_old_save) nv_saved <= 1'b1;
		end
	end else if (nv_old_ack && !sd_ack_v[6]) begin
		nv_busy <= 1'b0;
		if (!nv_loading) begin
			nv_loaded <= 1'b1;
		end else begin
			nv_loading <= 1'b0;
			nv_loaded  <= nv_owned;
			nv_rst_cnt <= 5'h1F;
		end
	end
end

reg       osd_nmi_d   = 1'b0;
reg [1:0] rst_sync   = 2'b11;
reg [1:0] pll_lock_s = 2'b00;
reg       ddram_reset = 1;
reg       reset       = 1;
reg [1:0] ram_cfg_r   = 2'd0;
reg       pot_on_r    = 1'b1;
wire      osd_nmi_stb = status[11] & ~osd_nmi_d;
always @(posedge clk_sys) begin
	osd_nmi_d   <= status[11];
	rst_sync    <= {rst_sync[0], RESET};
	pll_lock_s  <= {pll_lock_s[0], pll_locked};
	ddram_reset <= rst_sync[1] | ~pll_lock_s[1];
	reset       <= rst_sync[1] | ~pll_lock_s[1] | status[0] | buttons[1] |
	               rom_download | rom_dl_req | ~rom_loaded | (nv_rst_cnt != 5'd0);
	if (reset) begin
		ram_cfg_r <= status[4:3];
		pot_on_r  <= ~status[5];
	end
end

// Codec sound input (CHANNEL_SOUNDIN 0x80 + LTC2308 ADC 321-tap M10K FIR) is
// enabled by default; define NEXT_NO_SND_IN=1 only for stripped area builds.
wire signed [15:0] adc_audio_in, adc_audio_in_wb;
`ifdef NEXT_NO_SND_IN
localparam SND_IN_EN = 0;
assign adc_audio_in    = 16'sd0;
assign adc_audio_in_wb = 16'sd0;
`else
localparam SND_IN_EN = 1;
next_audio_adc #(.CLK_REAL_HZ(28000000)) adc_input
(
	.clk(clk_sys), .reset(reset), .boost(status[21:20]),
	.ADC_BUS(ADC_BUS), .audio_in(adc_audio_in), .audio_in_wb(adc_audio_in_wb)
);
`endif

///////////////////////   SYSTEM    //////////////////////////////

wire        hsync, vsync, hblank, vblank;
wire  [7:0] gray;
wire        led;

wire        sys_ram_req, sys_ram_rom, sys_ram_we, ram_ack;
wire  [3:0] sys_ram_be;
wire [23:0] sys_ram_addr;
wire [31:0] sys_ram_din, ram_dout;
wire        ram_req  = rom_dl_req ? 1'b1        : sys_ram_req;
wire        ram_rom  = rom_dl_req ? 1'b1        : sys_ram_rom;
wire        ram_we   = rom_dl_req ? 1'b1        : sys_ram_we;
wire  [3:0] ram_be   = rom_dl_req ? rom_dl_be   : sys_ram_be;
wire [23:0] ram_addr = rom_dl_req ? rom_dl_addr : sys_ram_addr;
wire [31:0] ram_din  = rom_dl_req ? rom_dl_din  : sys_ram_din;
wire        ram_line_valid, ram_line_rom;
wire [21:0] ram_line_tag;
wire [127:0] ram_line_data;
wire        ram_line_pending, ram_line_pending_rom;
wire [21:0] ram_line_pending_tag;

wire        btx_req, btx_rd, btx_ack, btx_done;
wire [10:0] btx_len, btx_addr;
wire  [7:0] btx_q;
wire        brx_start, brx_valid, brx_ready;
wire [10:0] brx_len;
wire  [7:0] brx_data;
wire [47:0] enet_mac;
wire  [1:0] enet_rx_mode;
wire        enet_mac_valid, enet_mac_stb;

`ifdef NEXT_EXCEPTION_DIAG
localparam DEBUG_EXCEPTIONS = 2;
`else
localparam DEBUG_EXCEPTIONS = 0;
`endif
wire dbg_exception_valid;
wire [511:0] dbg_exception;

// Route MiSTer UART (Console / PPP / midilink MIDI) to Z8530 Port A (ttya /
// MIDI unit 0) or Port B (ttyb / MIDI unit 1), and route an attached USER-port
// MT32-pi to Port B or Port A (status[25]).  Idle serial RX line is mark, and
// unselected channel CTS/DCD are held asserted (active-low 0).
wire scc_txd_a, scc_rxd_a, scc_txd_b, scc_rxd_b;
wire scc_cts_a_n, scc_dcd_a_n, scc_rts_a_n, scc_dtr_a_n;
wire scc_cts_b_n, scc_dcd_b_n, scc_rts_b_n, scc_dtr_b_n;
wire        uart_on_b      = status[62];
wire        mt32_on_a      = status[25];
wire        mt32_reset_req = status[40] | reset;
reg   [1:0] mt32_rst_aud_s = 2'b11;
always @(posedge CLK_AUDIO) mt32_rst_aud_s <= {mt32_rst_aud_s[0], mt32_reset_req};
wire        mt32_reset     = mt32_rst_aud_s[1];
wire        mt32_disable   = status[24];
wire        mt32_use       = mt32_avail_s[1] & ~mt32_disable;
wire        mt32_mute      = mt32_avail_s[1] &  mt32_disable;
wire        mt32_midi_rx;
wire [15:0] mt32_i2s_l, mt32_i2s_r;
wire  [7:0] mt32_mode, mt32_rom, mt32_sf;

assign UART_TXD    =  uart_on_b ? scc_txd_b   : scc_txd_a;
assign UART_RTS    =  uart_on_b ? scc_rts_b_n : scc_rts_a_n;
assign UART_DTR    =  uart_on_b ? scc_dtr_b_n : scc_dtr_a_n;
assign scc_rxd_a   = !uart_on_b ? UART_RXD    : (mt32_use &&  mt32_on_a) ? mt32_midi_rx : 1'b1;
assign scc_rxd_b   =  uart_on_b ? UART_RXD    : (mt32_use && !mt32_on_a) ? mt32_midi_rx : 1'b1;
assign scc_cts_a_n = !uart_on_b ? UART_CTS    : 1'b0;
assign scc_dcd_a_n = !uart_on_b ? UART_DSR    : 1'b0;
assign scc_cts_b_n =  uart_on_b ? UART_CTS    : 1'b0;
assign scc_dcd_b_n =  uart_on_b ? UART_DSR    : 1'b0;

mt32pi mt32pi
(
	.CLK_AUDIO(CLK_AUDIO),
	.CLK_VIDEO(clk_vid),
	.CE_PIXEL(1'b1),
	.VGA_VS(vsync),
	.VGA_DE(VGA_DE),

	.USER_IN(USER_IN),
	.USER_OUT(USER_OUT),

	.reset(mt32_reset),
	.midi_tx((mt32_on_a ? scc_txd_a : scc_txd_b) | mt32_mute),
	.midi_rx(mt32_midi_rx),

	.mt32_i2s_r(mt32_i2s_r),
	.mt32_i2s_l(mt32_i2s_l),
	.mt32_available(mt32_available),

	.mt32_mode_req(status[26]),
	.mt32_rom_req(status[28:27]),
	.mt32_sf_req({5'd0, status[31:29]}),

	.mt32_mode(mt32_mode),
	.mt32_rom(mt32_rom),
	.mt32_sf(mt32_sf),
	.mt32_newmode(mt32_newmode),

	.mt32_lcd_en(),
	.mt32_lcd_pix(),
	.mt32_lcd_update()
);

always @(posedge clk_sys) begin
	mt32_avail_s   <= {mt32_avail_s[0], mt32_available};
	mt32_newmode_s <= {mt32_newmode_s[1:0], mt32_newmode};
	mt32_info_req  <= (mt32_newmode_s[2] ^ mt32_newmode_s[1]) && (status[42:41] == 2'd1);

	mt32_info_disp <= (mt32_mode == 8'hA2) ? (8'd1 + mt32_sf[2:0]) :
	                  (mt32_mode == 8'hA1 && mt32_rom == 8'd0) ? 8'd9  :
	                  (mt32_mode == 8'hA1 && mt32_rom == 8'd1) ? 8'd10 :
	                  (mt32_mode == 8'hA1 && mt32_rom == 8'd2) ? 8'd11 : 8'd12;
end

// Resample 44.1 kHz clk_sys NeXT stereo audio into CLK_AUDIO (24.576 MHz /
// 48 kHz I2S) via linear interpolation and mix with MT32-pi I2S with saturation.
localparam [31:0] CLK_SYS_HZ    = 32'd28000000;
localparam [31:0] AUD_RESAMP_SR = 32'd44100;
reg [31:0]  aud_sr_acc;
wire [32:0] aud_sr_sum  = {1'b0, aud_sr_acc} + {1'b0, AUD_RESAMP_SR};
wire        aud_sr_tick = (aud_sr_sum >= {1'b0, CLK_SYS_HZ});
reg [31:0]  aud_hold;
reg         aud_tgl;
always @(posedge clk_sys) begin
	if (reset) begin
		aud_sr_acc <= 32'd0;
		aud_hold   <= 32'd0;
		aud_tgl    <= 1'b0;
	end else begin
		aud_sr_acc <= aud_sr_tick ? (aud_sr_sum[31:0] - CLK_SYS_HZ) : aud_sr_sum[31:0];
		if (aud_sr_tick) begin
			aud_hold <= {audio_l, audio_r};
			aud_tgl  <= ~aud_tgl;
		end
	end
end

reg        aud_tgl_meta;
reg  [1:0] aud_tgl_s;
reg signed [15:0] aud_prev_l, aud_curr_l, aud_prev_r, aud_curr_r;
reg signed [15:0] kms_aud_l, kms_aud_r;
reg [23:0] aud_ph;
reg [15:0] mix_l, mix_r;
always @(posedge CLK_AUDIO) begin : aud_mix_blk
	reg signed [16:0] diff_l, diff_r;
	reg signed [32:0] prod_l, prod_r;
	reg        [16:0] sum_l, sum_r;

	aud_tgl_meta <= aud_tgl;
	aud_tgl_s    <= {aud_tgl_s[0], aud_tgl_meta};
	if (aud_tgl_s[1] ^ aud_tgl_s[0]) begin
		aud_prev_l <= aud_curr_l;
		aud_prev_r <= aud_curr_r;
		{aud_curr_l, aud_curr_r} <= aud_hold;
		aud_ph <= 24'd0;
	end else if (aud_ph <= (24'hFFFFFF - 24'd30105)) begin
		aud_ph <= aud_ph + 24'd30105;
	end else begin
		aud_ph <= 24'hFFFFFF;
	end

	diff_l = $signed({aud_curr_l[15], aud_curr_l}) - $signed({aud_prev_l[15], aud_prev_l});
	diff_r = $signed({aud_curr_r[15], aud_curr_r}) - $signed({aud_prev_r[15], aud_prev_r});
	prod_l = diff_l * $signed({1'b0, aud_ph[23:9]});
	prod_r = diff_r * $signed({1'b0, aud_ph[23:9]});
	kms_aud_l <= aud_prev_l + 16'(prod_l >>> 15);
	kms_aud_r <= aud_prev_r + 16'(prod_r >>> 15);

	sum_l = {kms_aud_l[15], kms_aud_l} + (mt32_use ? {mt32_i2s_l[15], mt32_i2s_l} : 17'd0);
	sum_r = {kms_aud_r[15], kms_aud_r} + (mt32_use ? {mt32_i2s_r[15], mt32_i2s_r} : 17'd0);
	mix_l <= (^sum_l[16:15]) ? {sum_l[16], {15{sum_l[15]}}} : sum_l[15:0];
	mix_r <= (^sum_r[16:15]) ? {sum_r[16], {15{sum_r[15]}}} : sum_r[15:0];
end
assign AUDIO_L = mix_l;
assign AUDIO_R = mix_r;

// CLK_HZ sets the machine's microsecond tick: with the 28 MHz system
// CLK_HZ = 28 MHz matches the real clk_sys 1:1 (US_DIV = 28 -> exact
// 1.000000 us microsecond tick across hardclock, Event Counter, SCSI, MO,
// Floppy, Ethernet, and KMS, with zero wall-clock drift against RTC/audio).
// next_system applies a 12/25 fractional 4/5-clock DBCC floor (4.48 clks/dbf
// -> 28 / 4.48 = 6.25 iterations/us exact) so Boot ROM delay() calibration
// passes identically to a real 25 MHz 68040.
next_system #(
	.CLK_HZ(28000000),
	.DBCC_FLOOR(4),
	.CPU_PACE_NUM(1),
	.CPU_PACE_DEN(1),
	.CLK_REAL_HZ(28000000),
	.DEBUG_EXCEPTIONS(DEBUG_EXCEPTIONS),
	.CPU2X(1),
	.ROM_IN_DDR(1),
	.SND_IN_EN(SND_IN_EN)
) system
(
	.clk(clk_sys),
	.clk_cpu(clk_cpu),
	.clk_vid(clk_vid),
	.reset(reset),

	.ps2_key(ps2_key),
	.ps2_mouse(ps2_mouse),
	.swap_cmd_alt(status[61]),
	.osd_power(status[10]),
	.osd_nmi(osd_nmi_stb),
	.boot_sel(status[57:55]),
	.verbose_boot(status[60]),
	.pot_on(pot_on_r),
	.ram_cfg(ram_cfg_r),
	.rom_mac(rom_mac),
	.dsp_ram96(status[15]),
	.printer_en(status[19:18] != 2'd2),
	.paper_a4(status[19:18] == 2'd1),
	.ts_host(TIMESTAMP),
	.nv_present(nv_mounted),
	.nv_active(nv_busy),
	.nv_addr(sd_buff_addr[4:0]),
	.nv_wdata(sd_buff_dout),
	.nv_we(nv_we),
	.nv_rdata(nv_rdata),
	.nv_loaded(nv_loaded),
	.nv_dirty(nv_dirty),
	.nv_owned(nv_owned),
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

	.ram_req(sys_ram_req),
	.ram_rom(sys_ram_rom),
	.ram_we(sys_ram_we),
	.ram_be(sys_ram_be),
	.ram_addr(sys_ram_addr),
	.ram_din(sys_ram_din),
	.ram_dout(ram_dout),
	.ram_ack(ram_ack),
	.ram_line_valid(ram_line_valid),
	.ram_line_rom(ram_line_rom),
	.ram_line_tag(ram_line_tag),
	.ram_line_data(ram_line_data),
	.ram_line_pending(ram_line_pending),
	.ram_line_pending_rom(ram_line_pending_rom),
	.ram_line_pending_tag(ram_line_pending_tag),

	.led(led),
	.audio_in(status[16] ? adc_audio_in : 16'sd0),
	.audio_in_wb(status[16] ? adc_audio_in_wb : 16'sd0),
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
	.enet_rx_mode(enet_rx_mode),
	.enet_mac_valid(enet_mac_valid),
	.enet_mac_stb(enet_mac_stb),

	.scc_txd_a(scc_txd_a),
	.scc_rxd_a(scc_rxd_a),
	.scc_cts_a_n(scc_cts_a_n),
	.scc_dcd_a_n(scc_dcd_a_n),
	.scc_rts_a_n(scc_rts_a_n),
	.scc_dtr_a_n(scc_dtr_a_n),
	.scc_txd_b(scc_txd_b),
	.scc_rxd_b(scc_rxd_b),
	.scc_cts_b_n(scc_cts_b_n),
	.scc_dcd_b_n(scc_dcd_b_n),
	.scc_rts_b_n(scc_rts_b_n),
	.scc_dtr_b_n(scc_dtr_b_n),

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
	.reset(ddram_reset),

	.ram_req(ram_req),
	.ram_rom(ram_rom),
	.ram_we(ram_we),
	.ram_be(ram_be),
	.ram_addr(ram_addr),
	.ram_din(ram_din),
	.ram_dout(ram_dout),
	.ram_ack(ram_ack),
	.ram_line_valid(ram_line_valid),
	.ram_line_rom(ram_line_rom),
	.ram_line_tag(ram_line_tag),
	.ram_line_data(ram_line_data),
	.ram_line_pending(ram_line_pending),
	.ram_line_pending_rom(ram_line_pending_rom),
	.ram_line_pending_tag(ram_line_pending_tag),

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
	.reset(ddram_reset),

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

next_enet_bridge #(.CLK_HZ(28000000)) enet_bridge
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
	.guest_rx_mode(enet_rx_mode),
	.guest_mac_valid(enet_mac_valid),
	.guest_mac_stb(enet_mac_stb),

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

wire vga_de_in   = ~(hblank | vblank);
wire [2:0] scale = (status[125:123] == 3'd0) ? 3'd1 :
                   (status[125:123] == 3'd1) ? 3'd0 : status[125:123];

video_freak video_freak
(
	.CLK_VIDEO(clk_vid),
	.CE_PIXEL(1'b1),
	.VGA_VS(vsync),
	.HDMI_WIDTH(HDMI_WIDTH),
	.HDMI_HEIGHT(HDMI_HEIGHT),
	.VGA_DE(VGA_DE),
	.VIDEO_ARX(VIDEO_ARX),
	.VIDEO_ARY(VIDEO_ARY),
	.VGA_DE_IN(vga_de_in),
	.ARX((!ar) ? 12'd35 : (ar - 1'd1)),
	.ARY((!ar) ? 12'd26 : 12'd0),
	.CROP_SIZE(12'd0),
	.CROP_OFF(5'd0),
	.SCALE(scale)
);

assign VGA_HS = hsync;
assign VGA_VS = vsync;
assign VGA_R  = gray;
assign VGA_G  = gray;
assign VGA_B  = gray;

endmodule
