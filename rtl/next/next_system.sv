//============================================================================
//  NeXT system glue: AP68040 CPU, address decode, devices
//
//  Target machine: NeXTcube 68040 25MHz, monochrome (SCR1 0x00012052),
//  the machine Previous calls NEXT_CUBE040 (non-turbo).
//
//  Memory map, from Previous src/cpu/memory.c:
//    0x00000000-0x0001FFFF  boot ROM (128 KB)
//    0x01000000-0x0101FFFF  boot ROM mirror (reset vectors point here)
//    0x02000000-0x0201FFFF  device space
//    0x020C0000-0x020CFFFF  BMAP chip (also aliased at 0x820C0000)
//    0x02100000-0x0211FFFF  device space mirror (BMAP access path)
//    0x04000000-0x07FFFFFF  main RAM, 4 banks (served by the ram_* port)
//    0x0B000000-0x0B03FFFF  VRAM
//    0x0C000000-0x0F03FFFF  VRAM mirrors for memory write functions 0-3
//    0x10000000-0x1FFFFFFF  RAM mirrors for memory write functions 0-3
//    everything else        bus error (empty NeXTbus slots and so on)
//
//  MWF0-3 implement the 2-bit Porter-Duff raster ops (AB, ceil(A+B),
//  (1-A)B, A+B-AB) and constant readbacks (MWF0 = all-ones, MWF1-3 = 0).
//
//  The CPU bus is the 32-bit beat port of ap040_tg68k_compat with
//  AP040_BUS32 (ap040_bus32_adapter.v: aligned longword beats with byte
//  enables, b_req level-held per beat, b_ack a one-clock pulse, berr
//  aborts).  Main RAM takes a beat as one ram_* transaction; the ROM,
//  VRAM, BMAP and the device registers are 16-bit and take it as one or
//  two 16-bit sub-cycles (upper half first), which is exactly the access
//  sequence the old 16-bit CPU bus produced, so every device keeps its
//  16-bit register file (docs/PERF_PLAN.md stage 3).  The core's clock
//  enable stays high while a beat is in flight (the mode the CPU tree is
//  validated in); only idle clocks are gated, by the DBcc floor below.
//============================================================================

module next_system #(
	parameter CLK_HZ      = 25000000,
	// CPU speed calibration.  The boot ROM's delay() is a calibrated
	// bare "dbf d0,*" loop, self-checked by the POST event counter test
	// against a 899..1100 us window for delay(1000): 6.25 loop
	// iterations per microsecond TICK of this module, i.e. the ROM
	// assumes a real 68040's 4 clocks per taken DBcc.  The AP68040 runs
	// that loop in 2 clocks through its DBcc fast path, so the host
	// prices DBcc the way the real chip (and Previous's 68040 timing
	// model, gencpu.c adjust_cycles: DBcc = 4 cycles) does: consecutive
	// executions of DBcc are kept at least DBCC_FLOOR enabled clocks
	// apart by gating the core's clock enable on idle clocks only, and
	// no other instruction is slowed.  The calibration invariant is
	//     (CLK_HZ / 1e6) = 6.25 * DBCC_FLOOR
	// clocks per microsecond tick (25 MHz for a floor of 4).  CLK_HZ
	// defines the microsecond of every timer in this system, so it may
	// be a VIRTUAL microsecond: the FPGA build runs the 28 MHz clock with
	// CLK_HZ = 25 MHz, making the machine uniformly 112 percent of real
	// time but internally consistent with the calibration.
	//
	// DBCC_FLOOR is the count of enabled clocks between entries into the
	// core's S_DBCC1 state (read from debug_status[231:224]; the encoding
	// 8'd53 must be re-checked on every CPU drop, docs/CPU_NEXT_PORT.md);
	// 0 turns the floor off.  A DBcc followed by a bus cycle hides its
	// stall under the bus wait, so memcpy-shaped loops are not affected.
	parameter DBCC_FLOOR   = 4,
	// The older, coarser calibration: internal (cached) CPU cycles
	// advance NUM of every DEN clocks (bus cycles are never gated), i.e.
	// the whole CPU is slowed.  1/1 = off, the default; 1/2 with a floor
	// of 0 is the previous 25 MHz configuration, kept selectable for
	// comparison.
	parameter CPU_PACE_NUM = 1,
	parameter CPU_PACE_DEN = 1,
	// physical clock rate, for the battery backed time of day
	parameter CLK_REAL_HZ = CLK_HZ,
	parameter ROM_INIT_EN = 0,
	parameter ROM_INIT    = "rom.hex",
	parameter DEBUG_EXCEPTIONS = 0,
	parameter POST_STORES = 0,
	parameter CPU2X       = 0,
	parameter ROM_IN_DDR  = 0,
	// 0 leaves the sound input (the codec input DMA channel and its
	// registers) out of the build: ~340 ALMs here plus the ADC in the emu
	// top.  The registers then read as zero and the channel never runs.
	parameter SND_IN_EN = 1
)
(
	input         clk,            // system clock: devices, bus, RAM (28 MHz)
	input         clk_cpu,        // processor clock: 2 x clk when CPU2X=1 (56 MHz)
	input  [10:0] ps2_key,       // MiSTer keyboard events (to the KMS)
	input  [24:0] ps2_mouse,     // MiSTer mouse packet (to the KMS)
	input         swap_cmd_alt,  // 1 = Alt is NeXT Command, Win is NeXT Alt
	input         osd_power,     // OSD Power key
	input         osd_nmi,       // OSD NMI (monitor)

	// boot device & SIMM configuration (to NVRAM, see next_scr)
	input   [2:0] boot_sel,
	input         verbose_boot,
	input         pot_on,
	input   [1:0] ram_cfg,        // 0 = 64MB, 1 = 32MB, 2 = 16MB, 3 = ROM auto-probe
	input  [47:0] rom_mac,
	input         dsp_ram96,      // 0 = 24KB (8Kx24), 1 = 96KB (32Kx24) external DSP SRAM
	input         printer_en,     // 1 = virtual NeXT Laser Printer online, 0 = disconnected
	input         paper_a4,       // 0 = US Letter ($08), 1 = A4 ($02)
	input  [32:0] ts_host,       // host clock from hps_io TIMESTAMP (see next_scr)

	// persistent 32-byte NVRAM host load/save interface (SD slot 6)
	input         nv_present,
	input         nv_active,
	input   [4:0] nv_addr,
	input   [7:0] nv_wdata,
	input         nv_we,
	output  [7:0] nv_rdata,
	input         nv_loaded,
	output        nv_dirty,
	output        nv_owned,

	// external ethernet cable/backend state.  Internal loopback remains
	// available inside next_enet_dma when this is false.
	input         enet_connected,


	// floppy image (MiSTer SD block interface, slot 1)
	// optical drives (od0, od1)
	input   [1:0] oimg_mounted,
	input         oimg_readonly,
	input  [63:0] oimg_size,
	output        osd_unit,
	output [31:0] osd_lba,
	output        osd_rd,
	output        osd_wr,
	input         osd_ack,
	output  [7:0] osd_buff_din,

	input   [1:0] fimg_mounted,    // one per floppy drive (fd0, fd1)
	input         fimg_readonly,
	input  [63:0] fimg_size,
	output        fsd_unit,
	output [31:0] fsd_lba,
	output        fsd_rd,
	output        fsd_wr,
	input         fsd_ack,
	input   [8:0] fsd_buff_addr,
	input   [7:0] fsd_buff_dout,
	output  [7:0] fsd_buff_din,
	input         fsd_buff_wr,

	// SCSI disk image (MiSTer SD block interface)
	input   [5:0] img_mounted,     // one per SCSI target (0..5)
	input         img_readonly,
	input  [63:0] img_size,
	output  [2:0] sd_unit,         // which target's slot sd_* addresses
	output [31:0] sd_lba,
	output        sd_rd,
	output        sd_wr,
	output  [5:0] sd_blk_cnt,      // hps_io blocks-1 for the CD-ROM slot (audio frames)
	output  [5:0] osd_blk_cnt,     // ... for the MO slot (the ECC exchange)
	input         sd_ack,
	input  [12:0] sd_buff_addr,    // multi-block transfers reach 2560 bytes
	input   [7:0] sd_buff_dout,
	output  [7:0] sd_buff_din,
	input         sd_buff_wr,
	input         clk_vid,        // video clock: scan-out (100 MHz for
	                              // the 1600x912 pixel timing)
	input         reset,          // active high, synchronous

	// boot ROM download (byte stream)
	input         rom_wr,
	input  [16:0] rom_waddr,
	input   [7:0] rom_wdata,

	// video output (one pixel per clk)
	output        hsync,
	output        vsync,
	output        hblank,
	output        vblank,
	output  [7:0] gray,

	// main RAM port, 32 bit, 64 MB (level req, level ack; see NeXT.sv
	// and tb/ for the two implementations)
	output reg        ram_req,
	output reg        ram_rom,    // 0 = Main RAM (0x30000000), 1 = Boot ROM (0x34000000)
	output reg        ram_we,
	output reg  [3:0] ram_be,     // [3] = MSB byte lane
	output reg [23:0] ram_addr,   // 32-bit word index
	output reg [31:0] ram_din,
	input      [31:0] ram_dout,
	input             ram_ack,
	// the line next_ddram retains (docs/PERF_PLAN.md stage 2b), offered
	// to the CPU cache's fills through next_ap68040's LINE_BURST sideband
	input             ram_line_valid,
	input             ram_line_rom,
	input      [21:0] ram_line_tag,    // ram_addr[23:2]
	input     [127:0] ram_line_data,   // word 0 in [127:96]
	input             ram_line_pending,
	input             ram_line_pending_rom,
	input      [21:0] ram_line_pending_tag,

	output        led,

	// signed 16-bit stereo audio out (44.1 kHz sample rate, registered in clk domain)
	output reg signed [15:0] audio_l,
	output reg signed [15:0] audio_r,
	input signed [15:0] audio_in,
	input signed [15:0] audio_in_wb,

	// ethernet frame bridge (next_enet_bridge in the emu top)
	output        btx_req,
	output [10:0] btx_len,
	input  [10:0] btx_addr,
	input         btx_rd,
	output  [7:0] btx_q,
	output        btx_ack,
	input         btx_done,
	input         brx_start,
	input  [10:0] brx_len,
	input         brx_valid,
	input   [7:0] brx_data,
	output        brx_ready,
	output [47:0] enet_mac,
	output  [1:0] enet_rx_mode,
	output        enet_mac_valid,
	output        enet_mac_stb,

	// Z8530 SCC serial / MIDI channels
	output        scc_txd_a,
	input         scc_rxd_a,
	input         scc_cts_a_n,
	input         scc_dcd_a_n,
	output        scc_rts_a_n,
	output        scc_dtr_a_n,
	output        scc_txd_b,
	input         scc_rxd_b,
	input         scc_cts_b_n,
	input         scc_dcd_b_n,
	output        scc_rts_b_n,
	output        scc_dtr_b_n,

	// debug
	output [31:0] dbg_pc,
	output        dbg_halted,
	output  [2:0] dbg_ipl,
	output        dbg_exception_valid,
	output [511:0] dbg_exception
);

//----------------------------------------------------------------------------
// CPU
//----------------------------------------------------------------------------

// the CPU's beat port (wombat_bus32 aligned longword beats)
wire        b_req, b_write;
wire [31:2] b_addr;
wire  [3:0] b_be;
wire [31:0] b_wdata;
reg         b_ack;
reg  [31:0] b_rdata;
wire        nresetout;

wire        bus_req, bus_write, bus_instr;
wire  [1:0] bus_size;
wire [31:0] bus_addr, bus_wdata, bus_rdata;
wire  [2:0] bus_fc;
wire        bus_ack;
reg         cpu_berr;

// DMA line flush (next_ap68040 SNOOP = 2): flushes & invalidates dirty/clean
// 68040 cache lines before DMA reads or writes Main RAM.
reg         fl_req;
reg  [31:4] fl_addr;
reg         fl_wait, fl_ok, fl_stale;
wire        fl_done, fl_dirty;
wire [127:0] fl_line;
wire        fill_stb;
wire [31:4] fill_line;
wire        sb_pending;
wire        lb_ok, lb_wait;
wire [127:0] lb_data;
reg         wb_pend;
reg   [1:0] wb_k;
reg         dma_turn;

wire [3:0]  ram_bank_en = (ram_cfg == 2'd1) ? 4'b0011 :
                          (ram_cfg == 2'd2) ? 4'b0001 : 4'b1111;

// ethernet DMA master port (driven by next_enet_dma below)
wire        en_m_req, en_m_we;
wire [29:0] en_m_addr;
wire  [3:0] en_m_be;
wire [31:0] en_m_din;
wire        en_m_ack, en_m_err;
wire        int_en_tx, int_en_rx, int_en_tx_dma, int_en_rx_dma;

// MO/ECC DMA master port (driven by next_mo below)
wire        mo_m_req, mo_m_we;
wire [29:0] mo_m_addr;
wire  [3:0] mo_m_be;
wire [31:0] mo_m_din;
wire        mo_m_ack, mo_m_err;
wire        int_disk, int_disk_dma;

// SCSI DMA master port (driven by next_scsi below)
wire        sc_m_req, sc_m_we;
wire [29:0] sc_m_addr;
wire  [3:0] sc_m_be;
wire [31:0] sc_m_din;
wire        sc_m_ack, sc_m_err;

// KMS/sound DMA master port (driven by next_kms_snd below)
wire        sn_m_req, sn_m_we;
wire [29:0] sn_m_addr;
wire  [3:0] sn_m_be;
wire [31:0] sn_m_din;
wire        sn_m_ack, sn_m_err;
wire        int_snd_ovrun, int_snd_out_dma, int_keymouse, int_nmi, int_power;

// Codec input DMA uses the same RAM arbiter and CPU cache snoop path.
wire        si_m_req, si_m_we, si_m_ack, si_m_err;
wire [29:0] si_m_addr;
wire [3:0]  si_m_be;
wire [31:0] si_m_din;
wire [15:0] sndin_rdata;
wire        sndin_active, sndin_clear, sndin_request, sndin_overrun;
wire        int_snd_in_dma;

// Printer DMA master port (driven by next_printer below)
wire        pr_m_req, pr_m_we;
wire [29:0] pr_m_addr;
wire  [3:0] pr_m_be;
wire [31:0] pr_m_din;
wire        pr_m_ack, pr_m_err;
wire        int_printer, int_printer_dma;
wire [15:0] pr_rdata;

// DSP56001 + CHANNEL_DSP DMA master port
wire        ds_m_req, ds_m_we;
wire [29:0] ds_m_addr;
wire  [3:0] ds_m_be;
wire [31:0] ds_m_din;
wire        ds_m_ack, ds_m_err;
wire        int_dsp_l3, int_dsp_l4, int_dsp_dma;
wire [15:0] dsp_rdata;

// Memory-to-Memory DMA master port (CHANNEL_R2M 0x1C0 + CHANNEL_M2R 0x1D0)
wire        mm_m_req, mm_m_we;
wire [29:0] mm_m_addr;
wire  [3:0] mm_m_be;
wire [31:0] mm_m_din;
wire        mm_m_ack, mm_m_err;
wire        int_r2m_dma, int_m2r_dma;
wire [15:0] m2m_rdata;

// SCC DMA master port (driven by next_scc below)
wire        scc_m_req, scc_m_we;
wire [29:0] scc_m_addr;
wire  [3:0] scc_m_be;
wire [31:0] scc_m_din;
wire        scc_m_ack, scc_m_err;
wire        int_scc, int_scc_dma;

wire  [2:0] ipl_level;

wire [255:0] debug_status;
wire [127:0] debug_status2;
wire bmap_soft_reset, kms_soft_reset, rtc_powerdown;
reg  [3:0] warm_rst_cnt = 4'd0;
reg        sys_reset    = 1'b1;
always @(posedge clk) begin
	if (reset) warm_rst_cnt <= 4'd0;
	else if (bmap_soft_reset | kms_soft_reset | rtc_powerdown) warm_rst_cnt <= 4'hF;
	else if (warm_rst_cnt != 4'd0) warm_rst_cnt <= warm_rst_cnt - 4'd1;
	sys_reset <= reset | (warm_rst_cnt != 4'd0);
end

assign dbg_ipl = ipl_level;
assign dbg_exception_valid = 1'b0;
assign dbg_exception       = 512'd0;

next_ap68040 #(
	.FPU_REVISION(8'h40),
	.SNOOP(2),
	.CPU2X(CPU2X),
	.NEXT_MWF(1),
	.ROM_IN_DDR(ROM_IN_DDR),
	.DBCC_CALIB((DBCC_FLOOR == 0) ? 0 : (CPU2X ? 2 : 1)),
	.WT_PG_LO(8'h0B),
	.WT_PG_HI(8'h0C),
	.POST_LO(32'h0400_0000),
	.POST_HI(32'h0C00_0000),
	.LINE_BURST(1)
) cpu (
	.clk(clk),
	.clk_cpu(clk_cpu),
	.nreset(~sys_reset),
	.post_ram_en(ram_bank_en),

	.ipl(~ipl_level),
	.berr(cpu_berr),

	.bus_req(bus_req),
	.bus_write(bus_write),
	.bus_instr(bus_instr),
	.bus_size(bus_size),
	.bus_addr(bus_addr),
	.bus_wdata(bus_wdata),
	.bus_fc(bus_fc),
	.bus_ack(bus_ack),
	.bus_rdata(bus_rdata),

	.lb_ok(lb_ok),
	.lb_wait(lb_wait),
	.lb_data(lb_data),

	.snoop_stb(1'b0),
	.snoop_addr(32'd0),
	.snoop_full(),

	.fl_req(fl_req),
	.fl_addr(fl_addr),
	.fl_done(fl_done),
	.fl_dirty(fl_dirty),
	.fl_line(fl_line),
	.fill_stb(fill_stb),
	.fill_line(fill_line),
	.sb_pending(sb_pending),

	.nresetout(nresetout),
	.cacr_out(),
	.vbr_out(),
	.dbg_pc(dbg_pc),
	.debug_fault(),
	.debug_halted(dbg_halted),
	.debug_status(debug_status),
	.debug_status2(debug_status2)
);

wombat_bus32 bus32 (
	.clk(clk),
	.nreset(~sys_reset),
	.ce(1'b1),

	.t_req(bus_req),
	.t_write(bus_write),
	.t_size(bus_size),
	.t_addr(bus_addr),
	.t_wdata(bus_wdata),
	.t_berr(cpu_berr),
	.t_ack(bus_ack),
	.t_rdata(bus_rdata),
	.t_active(),

	.b_req(b_req),
	.b_write(b_write),
	.b_addr(b_addr),
	.b_be(b_be),
	.b_wdata(b_wdata),
	.b_ack(b_ack),
	.b_rdata(b_rdata)
);

// devices also see the RESET instruction and software/KMS/RTC warm resets
// registered: a global-routed net (NeXT.qsf), ~4,000 device registers
reg  dev_reset = 1;
always @(posedge clk) dev_reset <= sys_reset | ~nresetout;

//----------------------------------------------------------------------------
// address decode
//----------------------------------------------------------------------------

localparam S_IDLE = 3'd0, S_INT = 3'd1, S_RAM = 3'd2, S_RAM_E = 3'd3, S_GAP = 3'd4,
           S_RAM_MWF_R = 3'd5, S_RAM_MWF_W = 3'd6, S_RAM_WB = 3'd7;
reg  [2:0] state;

// The 16-bit view of the beat for the ROM, VRAM, BMAP and the device
// registers: a beat is served to them as one or two 16-bit sub-cycles
// (S_INT), the upper half (bytes 0-1, b_be[3:2]) first, then after an
// idle clock (S_GAP) the lower half (b_be[1:0]); a half with no byte
// enabled is skipped.  cpu_addr/lanes/cpu_dout/is_write are the same
// signals the old 16-bit CPU bus drove, so the devices see the same
// accesses in the same order (a longword read of the event counter still
// latches on its first half, the ESP FIFO still sees one 16-bit access
// per half).  The address is valid in the clock before S_INT for the
// ROM's and the VRAM's synchronous read.
reg         half_r;
wire        half     = half_r | ((state == S_IDLE) && (b_be[3:2] == 2'b00));
wire [31:0] cpu_addr = {b_addr, half, 1'b0};
wire  [1:0] lanes    = half ? b_be[1:0] : b_be[3:2];
wire [15:0] cpu_dout = half ? b_wdata[15:0] : b_wdata[31:16];
wire        is_write = b_write;

wire d_rom      = ((cpu_addr[31:17] == 15'h0000) || (cpu_addr[31:17] == {8'h01, 7'd0})) && !b_write;
wire d_io_space = (cpu_addr[31:24] == 8'h02) &&
                  ((cpu_addr[23:17] == 7'd0) || (cpu_addr[23:17] == 7'd8));
wire d_bmap     = ((cpu_addr[31:16] == 16'h020C) || (cpu_addr[31:16] == 16'h820C)) &&
                  (cpu_addr[15:6] == 10'd0);
wire d_nbic_reg = (cpu_addr[31:16] == 16'h0202) && (cpu_addr[15:3] == 13'd0) &&
                  (!cpu_addr[2] || b_write);
wire d_nbic_slt = (cpu_addr[31:5] == 27'h787F_FFF) && (cpu_addr[4:3] != 2'b00) &&
                  (!b_write || (cpu_addr[4:2] == 3'b011));
wire d_nbic     = d_nbic_reg | d_nbic_slt;
wire d_ram_mwf  = (cpu_addr[31:28] == 4'h1);          // 0x10-0x1F MWF mirrors
wire d_ram      = (cpu_addr[31:26] == 6'b000001) ||   // 0x04-0x07
                  d_ram_mwf;
wire d_vram_mwf = (cpu_addr[31:26] == 6'b000011);     // 0x0C-0x0F MWF mirrors
wire d_vram     = (cpu_addr[31:24] == 8'h0B) ||
                  d_vram_mwf;

// NeXT monochrome 2-bit Porter-Duff Memory Write Functions (2bpp gray values
// {0, 1, 2, 3} represent normalized coverage {0, 1/3, 2/3, 1}):
//   MWF0 = round(A * B)          (multiply / mask; reads back 0xFFFFFFFF)
//   MWF1 = min(1, A + B)         (saturating add / ceiling; reads back 0)
//   MWF2 = round((1 - A) * B)    (erase / punch-out; reads back 0)
//   MWF3 = round(A + B - A * B)  (Porter-Duff source-over; reads back 0)
function automatic [1:0] mwf_ab;
	input [1:0] a, b;
	begin
		case ({a, b})
			4'b01_10, 4'b01_11,
			4'b10_01, 4'b10_10,
			4'b11_01: mwf_ab = 2'd1;
			4'b10_11, 4'b11_10: mwf_ab = 2'd2;
			4'b11_11: mwf_ab = 2'd3;
			default:  mwf_ab = 2'd0;
		endcase
	end
endfunction

function automatic [1:0] mwf_pix;
	input [1:0] fn, old_p, new_p;
	reg [2:0] sum;
	begin
		sum = {1'b0, old_p} + {1'b0, new_p};
		case (fn)
			2'd0: mwf_pix = mwf_ab(old_p, new_p);
			2'd1: mwf_pix = (sum >= 3'd3) ? 2'd3 : sum[1:0];
			2'd2: mwf_pix = mwf_ab(old_p, ~new_p);
			2'd3: mwf_pix = ~mwf_ab(~old_p, ~new_p);
		endcase
	end
endfunction

function automatic [15:0] mwf16;
	input [15:0] old_w, new_w;
	input  [1:0] fn;
	integer k;
	begin
		for (k = 0; k < 8; k = k + 1)
			mwf16[k*2 +: 2] = mwf_pix(fn, old_w[k*2 +: 2], new_w[k*2 +: 2]);
	end
endfunction

function automatic [31:0] mwf32;
	input [31:0] old_l, new_l;
	input  [1:0] fn;
	begin
		mwf32 = {mwf16(old_l[31:16], new_l[31:16], fn),
		         mwf16(old_l[15:0],  new_l[15:0],  fn)};
	end
endfunction

wire io_mapped;
wire d_io   = d_io_space && io_mapped;
wire d_any  = d_rom | d_io | d_bmap | d_nbic | d_ram | d_vram;

//----------------------------------------------------------------------------
// bus cycle state machine
//----------------------------------------------------------------------------

localparam G_ENET = 4'd0, G_MO = 4'd1, G_SND = 4'd2, G_SCSI = 4'd3, G_PRINT = 4'd4, G_SNDIN = 4'd5, G_DSP = 4'd6, G_M2M = 4'd7, G_SCC = 4'd8;
(* syn_encoding = "user" *) reg [3:0] dma_grant;
reg        sel_rom, sel_vram, sel_io, sel_bmap, sel_nbic;

// a beat to serve: not the retire clock of the one just acknowledged,
// not while a bus error pulse is out
wire cpu_req = b_req && !b_ack && !cpu_berr;

// Retained-line burst sideband (next_ap68040 LINE_BURST = 1) for both
// 64 MB Main RAM (ram_line_rom == 0) and 128 KB DDR3 Boot ROM (ram_line_rom == 1).
wire        lb_is_ram   = (bus_addr[31:26] == 6'b000001) && ram_bank_en[bus_addr[25:24]];
wire        lb_is_rom   = (ROM_IN_DDR != 0) &&
                          ((bus_addr[31:17] == 15'h0000) || (bus_addr[31:17] == {8'h01, 7'd0}));
wire [21:0] lb_tag_want = lb_is_rom ? {9'd0, bus_addr[16:4]} : bus_addr[25:4];
wire        lb_hit      = (lb_is_ram || lb_is_rom) && ram_line_valid &&
                          (ram_line_rom == lb_is_rom) && (ram_line_tag == lb_tag_want);
wire        lb_pend_hit = (lb_is_ram || lb_is_rom) && ram_line_pending &&
                          (ram_line_pending_rom == lb_is_rom) && (ram_line_pending_tag == lb_tag_want);
wire        lb_quiet    = (state == S_IDLE) && !wb_pend;
assign      lb_ok       = lb_hit && lb_quiet;
assign      lb_wait     = (lb_hit && !lb_quiet) || lb_pend_hit;
assign      lb_data     = ram_line_data;

// internal read data mux (valid in cycle S_INT)
wire [15:0] rom_q, vram_q, io_rdata, bmap_rdata, nbic_rdata;
wire        bmap_tpe_select, bmap_busy;
// NeXT MWF mirror reads return hardware constants (MWF0 = all-ones, MWF1..3 = 0).
wire [15:0] vram_rdata = d_vram_mwf ? ((cpu_addr[25:24] == 2'd0) ? 16'hFFFF : 16'h0000) : vram_q;
wire [15:0] int_rdata = sel_rom  ? rom_q :
                        sel_vram ? vram_rdata :
                        sel_bmap ? bmap_rdata :
                        sel_nbic ? nbic_rdata : io_rdata;

assign en_m_ack = (state == S_RAM_E) && (dma_grant == G_ENET) && ram_ack;
assign mo_m_ack = (state == S_RAM_E) && (dma_grant == G_MO) && ram_ack;
assign sn_m_ack = (state == S_RAM_E) && (dma_grant == G_SND) && ram_ack;
assign sc_m_ack = (state == S_RAM_E) && (dma_grant == G_SCSI) && ram_ack;
assign pr_m_ack = (state == S_RAM_E) && (dma_grant == G_PRINT) && ram_ack;
assign si_m_ack = (state == S_RAM_E) && (dma_grant == G_SNDIN) && ram_ack;
assign ds_m_ack = (state == S_RAM_E) && (dma_grant == G_DSP) && ram_ack;
assign mm_m_ack = (state == S_RAM_E) && (dma_grant == G_M2M) && ram_ack;
assign scc_m_ack = (state == S_RAM_E) && (dma_grant == G_SCC) && ram_ack;

// DMA can reach populated physical main RAM banks only.  Keep the six high
// address bits emitted by the controller until here; otherwise any invalid
// pointer aliases modulo 64 MB and can overwrite unrelated data or MMU tables.
wire en_m_is_ram  = (en_m_addr[29:24]  == 6'b000001) && ram_bank_en[en_m_addr[23:22]];
wire mo_m_is_ram  = (mo_m_addr[29:24]  == 6'b000001) && ram_bank_en[mo_m_addr[23:22]];
wire sn_m_is_ram  = (sn_m_addr[29:24]  == 6'b000001) && ram_bank_en[sn_m_addr[23:22]];
wire sc_m_is_ram  = (sc_m_addr[29:24]  == 6'b000001) && ram_bank_en[sc_m_addr[23:22]];
wire pr_m_is_ram  = (pr_m_addr[29:24]  == 6'b000001) && ram_bank_en[pr_m_addr[23:22]];
wire si_m_is_ram  = (si_m_addr[29:24]  == 6'b000001) && ram_bank_en[si_m_addr[23:22]];
wire ds_m_is_ram  = (ds_m_addr[29:24]  == 6'b000001) && ram_bank_en[ds_m_addr[23:22]];
wire mm_m_is_ram  = (mm_m_addr[29:24]  == 6'b000001) && ram_bank_en[mm_m_addr[23:22]];
wire scc_m_is_ram = (scc_m_addr[29:24] == 6'b000001) && ram_bank_en[scc_m_addr[23:22]];
assign en_m_err = en_m_req && !en_m_is_ram;
assign mo_m_err = mo_m_req && !mo_m_is_ram;
assign sn_m_err = sn_m_req && !sn_m_is_ram;
assign sc_m_err = sc_m_req && !sc_m_is_ram;
assign pr_m_err = pr_m_req && !pr_m_is_ram;
assign si_m_err = si_m_req && !si_m_is_ram;
assign ds_m_err = ds_m_req && !ds_m_is_ram;
assign mm_m_err = mm_m_req && !mm_m_is_ram;
assign scc_m_err = scc_m_req && !scc_m_is_ram;

reg        dm_any;
reg  [3:0] dm_grant_w;
reg        dm_we_w;
reg  [3:0] dm_be_w;
reg [23:0] dm_addr_w;
reg [31:0] dm_din_w;
always @(*) begin
	dm_any     = 1'b1;
	dm_grant_w = G_ENET;
	dm_we_w    = en_m_we;
	dm_be_w    = en_m_be;
	dm_addr_w  = en_m_addr[23:0];
	dm_din_w   = en_m_din;
	if      (en_m_req  && en_m_is_ram)  begin dm_grant_w = G_ENET;  dm_we_w = en_m_we;  dm_be_w = en_m_be;  dm_addr_w = en_m_addr[23:0];  dm_din_w = en_m_din;  end
	else if (mo_m_req  && mo_m_is_ram)  begin dm_grant_w = G_MO;    dm_we_w = mo_m_we;  dm_be_w = mo_m_be;  dm_addr_w = mo_m_addr[23:0];  dm_din_w = mo_m_din;  end
	else if (sn_m_req  && sn_m_is_ram)  begin dm_grant_w = G_SND;   dm_we_w = sn_m_we;  dm_be_w = sn_m_be;  dm_addr_w = sn_m_addr[23:0];  dm_din_w = sn_m_din;  end
	else if (sc_m_req  && sc_m_is_ram)  begin dm_grant_w = G_SCSI;  dm_we_w = sc_m_we;  dm_be_w = sc_m_be;  dm_addr_w = sc_m_addr[23:0];  dm_din_w = sc_m_din;  end
	else if (pr_m_req  && pr_m_is_ram)  begin dm_grant_w = G_PRINT; dm_we_w = pr_m_we;  dm_be_w = pr_m_be;  dm_addr_w = pr_m_addr[23:0];  dm_din_w = pr_m_din;  end
	else if (ds_m_req  && ds_m_is_ram)  begin dm_grant_w = G_DSP;   dm_we_w = ds_m_we;  dm_be_w = ds_m_be;  dm_addr_w = ds_m_addr[23:0];  dm_din_w = ds_m_din;  end
	else if (si_m_req  && si_m_is_ram)  begin dm_grant_w = G_SNDIN; dm_we_w = si_m_we;  dm_be_w = si_m_be;  dm_addr_w = si_m_addr[23:0];  dm_din_w = si_m_din;  end
	else if (mm_m_req  && mm_m_is_ram)  begin dm_grant_w = G_M2M;   dm_we_w = mm_m_we;  dm_be_w = mm_m_be;  dm_addr_w = mm_m_addr[23:0];  dm_din_w = mm_m_din;  end
	else if (scc_m_req && scc_m_is_ram) begin dm_grant_w = G_SCC;   dm_we_w = scc_m_we; dm_be_w = scc_m_be; dm_addr_w = scc_m_addr[23:0]; dm_din_w = scc_m_din; end
	else                                dm_any = 1'b0;
end

wire [31:4] dm_line_w  = {6'b000001, dm_addr_w[23:2]};
wire        dm_line_ok = fl_ok && (fl_addr == dm_line_w);
wire        dm_flushed = dm_line_ok && !wb_pend && !sb_pending;
wire        fill_hit   = fill_stb && (fill_line == fl_addr);

always @(posedge clk) begin
	b_ack    <= 0;
	cpu_berr <= 0;
	fl_req   <= 0;
	if (sys_reset) begin
		state    <= S_IDLE;
		cpu_berr <= 0;
		{sel_rom, sel_vram, sel_io, sel_bmap, sel_nbic} <= 0;
		ram_req  <= 0;
		ram_rom  <= 0;
		half_r   <= 0;
		fl_req   <= 0;
		fl_addr  <= 0;
		fl_wait  <= 0;
		fl_ok    <= 0;
		fl_stale <= 0;
		wb_pend  <= 0;
		wb_k     <= 0;
		dma_turn <= 0;
	end
	else begin
		if (fill_hit) begin
			fl_ok    <= 0;
			fl_stale <= 1;
		end
		if (fl_done) begin
			fl_wait <= 0;
			if (fl_dirty) begin
				wb_pend <= 1;
				wb_k    <= 0;
			end
			else fl_ok <= !fl_stale && !fill_hit;
		end
		else if (!fl_wait && !wb_pend && dm_any && !dm_line_ok) begin
			fl_req   <= 1;
			fl_wait  <= 1;
			fl_addr  <= dm_line_w;
			fl_ok    <= 0;
			fl_stale <= 0;
		end

		case (state)
		S_IDLE: begin
			{sel_rom, sel_vram, sel_io, sel_bmap, sel_nbic} <= 0;
			if (wb_pend) begin
				ram_req  <= 1;
				ram_rom  <= 0;
				ram_we   <= 1;
				ram_be   <= 4'b1111;
				ram_addr <= {fl_addr[25:4], wb_k};
				ram_din  <= fl_line[127 - 32 * wb_k -: 32];
				state    <= S_RAM_WB;
			end
			else if (dm_any && dm_flushed && !cpu_berr && (dma_turn || !cpu_req)) begin
				dma_turn  <= 0;
				ram_req   <= 1;
				ram_rom   <= 0;
				ram_we    <= dm_we_w;
				ram_be    <= dm_be_w;
				ram_addr  <= dm_addr_w;
				ram_din   <= dm_din_w;
				dma_grant <= dm_grant_w;
				state     <= S_RAM_E;
			end
			else if (cpu_req) begin
				dma_turn <= 1;
				if (!d_any) cpu_berr <= 1;
				else if ((ROM_IN_DDR != 0) && d_rom) begin
					ram_req  <= 1;
					ram_rom  <= 1;
					ram_we   <= 0;
					ram_be   <= 4'b1111;
					ram_addr <= {9'd0, b_addr[16:2]};
					state    <= S_RAM;
				end
				else if (d_ram) begin
					if (!ram_bank_en[b_addr[25:24]]) begin
						b_rdata <= (d_ram_mwf && (b_addr[27:26] == 2'd0)) ? 32'hFFFF_FFFF :
						           d_ram_mwf ? 32'h0000_0000 : {b_addr, 2'b00};
						b_ack   <= 1;
					end
					else if (d_ram_mwf && !b_write) begin
						b_rdata <= (b_addr[27:26] == 2'd0) ? 32'hFFFF_FFFF : 32'h0000_0000;
						b_ack   <= 1;
					end
					else if (d_ram_mwf) begin
						ram_req  <= 1;
						ram_rom  <= 0;
						ram_we   <= 0;
						ram_be   <= 4'b1111;
						ram_addr <= b_addr[25:2];
						state    <= S_RAM_MWF_R;
					end
					else begin
						ram_req  <= 1;
						ram_rom  <= 0;
						ram_we   <= b_write;
						ram_be   <= b_be;
						ram_addr <= b_addr[25:2];
						ram_din  <= b_wdata;
						state    <= S_RAM;
					end
				end
				else if (!(d_bmap && bmap_busy)) begin
					// 16-bit target: first sub-cycle (the upper half unless
					// it has no byte enabled)
					sel_rom  <= d_rom;
					sel_vram <= d_vram;
					sel_io   <= d_io_space;
					sel_bmap <= d_bmap;
					sel_nbic <= d_nbic;
					half_r   <= half;
					state    <= S_INT;
				end
			end
		end

		S_INT: begin
			// the sub-cycle: the selected target sees sel/we/lanes/wdata
			// in this clock and its read data is taken at the end of it
			{sel_rom, sel_vram, sel_io, sel_bmap, sel_nbic} <= 0;
			if (half_r) b_rdata[15:0]  <= int_rdata;
			else        b_rdata[31:16] <= int_rdata;
			if (!half_r && (b_be[1:0] != 2'b00)) begin
				half_r <= 1;
				state  <= S_GAP;
			end
			else begin
				half_r <= 0;
				b_ack  <= 1;
				state  <= S_IDLE;
			end
		end

		S_GAP: begin
			// one idle clock between the two halves (the address of the
			// lower half settles for the ROM's and the VRAM's read)
			sel_rom  <= d_rom;
			sel_vram <= d_vram;
			sel_io   <= d_io_space;
			sel_bmap <= d_bmap;
			sel_nbic <= d_nbic;
			state    <= S_INT;
		end

		S_RAM: begin
			if (ram_ack) begin
				ram_req <= 0;
				b_rdata <= ram_dout;
				b_ack   <= 1;
				state   <= S_IDLE;
			end
		end

		// Two-beat main-RAM MWF write: read full 32-bit word, apply 2bpp Porter-Duff
		// function across all 16 pixels, then write back under b_be byte enables.
		// (ap68040_dmu NEXT_MWF already pushed & invalidated any cached canonical line.)
		S_RAM_MWF_R: begin
			if (ram_ack) begin
				ram_req <= 0;
				ram_din <= mwf32(ram_dout, b_wdata, b_addr[27:26]);
				state   <= S_RAM_MWF_W;
			end
		end

		S_RAM_MWF_W: begin
			ram_req  <= 1;
			ram_rom  <= 0;
			ram_we   <= 1;
			ram_be   <= b_be;
			ram_addr <= b_addr[25:2];
			state    <= S_RAM;
		end

		S_RAM_E: begin
			if (ram_ack) begin
				ram_req <= 0;
				state   <= S_IDLE;
			end
		end

		S_RAM_WB: begin
			if (ram_ack) begin
				ram_req <= 0;
				state   <= S_IDLE;
				if (wb_k == 2'd3) begin
					wb_pend <= 0;
					fl_ok   <= !fl_stale && !fill_hit;
				end
				else wb_k <= wb_k + 2'd1;
			end
		end

		default: state <= S_IDLE;
		endcase
	end
end

//----------------------------------------------------------------------------
// boot ROM
//----------------------------------------------------------------------------

next_rom #(.ROM_INIT_EN(ROM_INIT_EN), .ROM_INIT(ROM_INIT), .ROM_IN_DDR(ROM_IN_DDR)) rom
(
	.clk(clk),
	.a_addr(cpu_addr[16:1]),
	.a_q(rom_q),
	.wr(rom_wr),
	.w_addr(rom_waddr),
	.w_din(rom_wdata)
);

//----------------------------------------------------------------------------
// VRAM and video
//----------------------------------------------------------------------------

wire [16:0] scan_addr;
wire [15:0] scan_q;

next_vram vram
(
	.clk_a(clk),
	.a_addr(cpu_addr[17:1]),
	.a_we({2{sel_vram & is_write}} & lanes),
	// cpu_addr is set up on Port A during S_IDLE/S_GAP, so synchronous BRAM output
	// vram_q already holds the old 16-bit word in S_INT for zero-wait RMW writes.
	.a_din(d_vram_mwf ? mwf16(vram_q, cpu_dout, cpu_addr[25:24]) : cpu_dout),
	.a_q(vram_q),
	.clk_b(clk_vid),
	.b_addr(scan_addr),
	.b_q(scan_q)
);

reg [6:0] bright_reg = 7'h50;
reg [1:0] bright_pend = 2'd0;
reg       bright_hi_nz = 1'b0;

next_video video
(
	.clk(clk_vid),
	.bright(bright_reg),
	.hsync(hsync),
	.vsync(vsync),
	.hblank(hblank),
	.vblank(vblank),
	.gray(gray),
	.vbl(),
	.vram_addr(scan_addr),
	.vram_q(scan_q)
);

// vertical blank and scanline counter synchronized into the system clock domain
reg [2:0] vblank_sync, hsync_sync;
always @(posedge clk) begin
	vblank_sync <= {vblank_sync[1:0], vblank};
	hsync_sync  <= {hsync_sync[1:0],  hsync};
end
wire vbl        =  vblank_sync[1] & ~vblank_sync[2];
wire vbl_end    = ~vblank_sync[1] &  vblank_sync[2];
wire hsync_rise =  hsync_sync[1]  & ~hsync_sync[2];

reg  [9:0] sys_vcnt = 10'd0;
reg        vid_blk_stb = 1'b0;
reg  [7:0] vid_blk = 8'd0;
always @(posedge clk) begin
	vid_blk_stb <= 1'b0;
	if (reset) begin
		sys_vcnt <= 10'd0;
		vid_blk  <= 8'd0;
	end else if (vbl) begin
		sys_vcnt <= 10'd832;
	end else if (vbl_end) begin
		sys_vcnt    <= 10'd0;
		vid_blk     <= 8'h1A;
		vid_blk_stb <= 1'b1;
	end else if (hsync_rise) begin
		sys_vcnt <= sys_vcnt + 10'd1;
		if (sys_vcnt[1:0] == 2'd3) begin
			vid_blk_stb <= 1'b1;
			if (sys_vcnt < 10'd831)
				vid_blk <= sys_vcnt[9:2] + 8'h1B;
			else
				vid_blk <= {3'd0, (sys_vcnt - 10'd831) >> 2} + 8'd1;
		end
	end
end

//----------------------------------------------------------------------------
// device space
//----------------------------------------------------------------------------

wire [16:0] io_off  = cpu_addr[16:0];
wire [14:0] dma_off = {io_off[14:13], 1'b0, io_off[11:0]};
wire        in_dma  = !io_off[16] && !io_off[15];

// Hardware I/O address decode matching Previous ioMemTabNEXT.c on monochrome
// NeXTcube 68040 (unmapped gaps and color-only 0x18100/0x18180 Bus-Error).
reg io_mapped_r;
assign io_mapped = io_mapped_r;
always @(*) begin
	io_mapped_r = 1'b0;
	case (io_off[16:13])
	4'h0: begin // 0x00000..0x01FFF: ISP DMA CSRs (mask 0x1efff)
		case (io_off[11:2])
		10'h004, 10'h010, 10'h014, 10'h020, 10'h024, 10'h030,
		10'h034, 10'h044, 10'h054, 10'h060, 10'h070, 10'h074: io_mapped_r = 1'b1;
		default: io_mapped_r = 1'b0;
		endcase
	end
	4'h2: begin // 0x04000..0x05FFF: ISP DMA pointers & init (mask 0x1efff)
		if (io_off[11:9] == 3'b000) begin
			case (io_off[8:4])
			5'h00, 5'h01, 5'h03, 5'h04, 5'h05, 5'h07, 5'h08, 5'h09,
			5'h0C, 5'h0D, 5'h10, 5'h11, 5'h14, 5'h15, 5'h18, 5'h1C, 5'h1D: io_mapped_r = 1'b1;
			default: io_mapped_r = 1'b0;
			endcase
		end else if ((io_off[11:9] == 3'b001) && (io_off[3:2] == 2'b00)) begin
			case (io_off[8:4])
			5'h01, 5'h04, 5'h05, 5'h08, 5'h09, 5'h0C, 5'h0D,
			5'h11, 5'h15, 5'h1C, 5'h1D: io_mapped_r = 1'b1;
			default: io_mapped_r = 1'b0;
			endcase
		end
	end
	4'h3: begin // 0x06000..0x07FFF
		if (!io_off[12])
			io_mapped_r = (io_off[4:1] < 4'hA) || ((io_off[4:1] == 4'hA) && lanes[1]);
		else
			io_mapped_r = 1'b1;
	end
	4'h4: io_mapped_r = 1'b1; // 0x08000..0x09FFF: DSP Host Port
	4'h6: io_mapped_r = 1'b1; // 0x0C000..0x0DFFF: SCR1, SID, SCR2
	4'h7: io_mapped_r = !io_off[12] || !io_off[3]; // 0x0E000 KMS, 0x0F000 Printer (0..7)
	4'h8: io_mapped_r = !io_off[1] && lanes[1];    // 0x10000..0x11FFF: Brightness (+0)
	4'h9: io_mapped_r = (io_off[4:1] < 4'hB) || ((io_off[4:1] == 4'hB) && lanes[1]); // 0x12000 MO (0..0x16)
	4'hA: begin // 0x14000..0x15FFF: ESP (!bit8) & Floppy (bit8), mask 0x1e12f
		if (!io_off[8])
			io_mapped_r = !io_off[5] || (io_off[3:1] == 3'b000);
		else
			io_mapped_r = !io_off[5] && (!io_off[3] || ((io_off[2:1] == 2'b00) && lanes[1]));
	end
	4'hB: io_mapped_r = !io_off[1] && (!io_off[2] || lanes[1]); // 0x16000 Hardclock (+0..+1, +4)
	4'hC: io_mapped_r = (io_off[8:3] == 6'd0);                  // 0x18000 SCC (0x181xx color Bus-Errors)
	4'hD: io_mapped_r = 1'b1;                                   // 0x1A000 Event Counter
	default: io_mapped_r = 1'b0;
	endcase
end

wire io_enet  = sel_io && (((io_off[16:12] == 5'h06) && !io_off[4]) || (in_dma && (
                (dma_off[14:2] == 13'h044)  ||                  // 0x0110 EN_TX CSR
                (dma_off[14:2] == 13'h054)  ||                  // 0x0150 EN_RX CSR
                (dma_off[14:2] == 13'h1040) ||                  // 0x4100-0x4103 EN_TX saved next
                (dma_off[14:4] == 11'h411)  ||                  // 0x4110-0x411f EN_TX active
                (dma_off[14:2] == 13'h1050) ||                  // 0x4140-0x4143 EN_RX saved next
                (dma_off[14:2] == 13'h1051) ||                  // 0x4144-0x4147 EN_RX saved limit
                (dma_off[14:4] == 11'h415)  ||                  // 0x4150-0x415f EN_RX active
                (dma_off[14:2] == 13'h10C4) ||                  // 0x4310
                (dma_off[14:2] == 13'h10D4))));                 // 0x4350
wire io_memtim = sel_io && (io_off[16:12] == 5'h06) && io_off[4]; // 0x6010-0x6014 Memory Timing
wire io_mo_osp = sel_io && (io_off[16:13] == 4'h9);              // 0x12000-0x1201f (mask 0x1e01f)
wire io_mo_csr = sel_io && in_dma && (dma_off[14:2] == 13'h0014);// 0x00050-0x00053
wire io_mo_ptr = sel_io && in_dma && (dma_off[14:4] == 11'h405); // 0x04050-0x0405f
wire io_mo_ini = sel_io && in_dma && (dma_off[14:2] == 13'h1094);// 0x04250-0x04253
wire io_mo     = io_mo_osp | io_mo_csr | io_mo_ptr | io_mo_ini;
wire io_kms    = sel_io && (io_off[16:12] == 5'h0E);             // 0x0e000-0x0e00f (mask 0x1f00f)
wire io_sn_csr = sel_io && in_dma && (dma_off[14:2] == 13'h0010);// 0x00040-0x00043
wire io_sn_ptr = sel_io && in_dma && (dma_off[14:4] == 11'h404); // 0x04040-0x0404f
wire io_sn_ini = sel_io && in_dma && (dma_off[14:2] == 13'h1090);// 0x04240-0x04243
wire io_snd    = io_kms | io_sn_csr | io_sn_ptr | io_sn_ini;
wire io_si_csr = sel_io && in_dma && (dma_off[14:2] == 13'h0020);// 0x00080-0x00083
wire io_si_sptr= sel_io && in_dma && (dma_off[14:2] == 13'h101d);// 0x04074-0x04077 (saved limit; others use next_dma_stub)
wire io_si_ptr = sel_io && in_dma && (dma_off[14:4] == 11'h408); // 0x04080-0x0408f
wire io_si_ini = sel_io && in_dma && (dma_off[14:2] == 13'h10a0);// 0x04280-0x04283
wire io_sndin  = io_si_csr | io_si_sptr | io_si_ptr | io_si_ini;
wire io_sc_csr = sel_io && in_dma && (dma_off[14:2] == 13'h0004);// 0x00010-0x00013
wire io_sc_ptr = sel_io && in_dma && (dma_off[14:4] == 11'h401); // 0x04010-0x0401f
wire io_sc_ini = sel_io && in_dma && (dma_off[14:2] == 13'h1084);// 0x04210-0x04213
wire io_scsi   = io_sc_csr | io_sc_ptr | io_sc_ini;
wire io_lp     = sel_io && (io_off[16:12] == 5'h0F) && !io_off[3];// 0x0f000-0x0f007 LP CSR/Data
wire io_pr_csr = sel_io && in_dma && (dma_off[14:2] == 13'h0024);// 0x00090-0x00093
wire io_pr_ptr = sel_io && in_dma && (dma_off[14:4] == 11'h409); // 0x04090-0x0409f
wire io_pr_ini = sel_io && in_dma && (dma_off[14:2] == 13'h10A4);// 0x04290-0x04293
wire io_printer= io_lp | io_pr_csr | io_pr_ptr | io_pr_ini;
wire io_dsp_hst= sel_io && (io_off[16:13] == 4'h4);              // 0x08000-0x09fff DSP Host Port
wire io_ds_csr = sel_io && in_dma && (dma_off[14:2] == 13'h0034);// 0x000d0-0x000d3 CHANNEL_DSP CSR
wire io_ds_ptr = sel_io && in_dma && (dma_off[14:4] == 11'h40D); // 0x040d0-0x040df CHANNEL_DSP ptrs
wire io_ds_ini = sel_io && in_dma && (dma_off[14:2] == 13'h10B4);// 0x042d0-0x042d3 CHANNEL_DSP init
wire io_dsp    = io_dsp_hst | io_ds_csr | io_ds_ptr | io_ds_ini;
wire io_mm_csr = sel_io && in_dma && (dma_off[14:5] == 10'h00E) && (dma_off[3:2] == 2'b00); // 0x001C0/0x001D0
wire io_mm_ptr = sel_io && in_dma && (dma_off[14:5] == 10'h20E);                            // 0x041C0-0x041DF
wire io_mm_ini = sel_io && in_dma && (dma_off[14:5] == 10'h21E) && (dma_off[3:2] == 2'b00); // 0x043C0/0x043D0
wire io_m2m    = io_mm_csr | io_mm_ptr | io_mm_ini;
wire io_scc_csr= sel_io && in_dma && (dma_off[14:2] == 13'h0030);// 0x000c0-0x000c3
wire io_scc_ptr= sel_io && in_dma && (dma_off[14:4] == 11'h40C); // 0x040c0-0x040cf
wire io_scc_ini= sel_io && in_dma && (dma_off[14:2] == 13'h10B0);// 0x042c0-0x042c3
wire io_scc_dma= io_scc_csr | io_scc_ptr | io_scc_ini;
wire io_dma   = sel_io && in_dma && !io_off[13] && !io_enet && !io_mo && !io_snd && !io_sndin && !io_scsi && !io_printer && !io_dsp && !io_m2m && !io_scc_dma; // 0x00000-0x01FFF & 0x04000-0x05FFF
wire io_intc  = sel_io && (io_off[16:12] == 5'h07);              // 0x07000-0x07FFF
wire io_scr1  = sel_io && (io_off[16:11] == 6'h18);              // 0x0c000-0x0c7ff
wire io_sid   = sel_io && (io_off[16:11] == 6'h19);              // 0x0c800-0x0cfff
wire io_scr2  = sel_io && (io_off[16:12] == 5'h0D);              // 0x0d000-0x0dfff
wire io_bright= sel_io && (io_off[16:13] == 4'h8);               // 0x10000-0x11fff Brightness (mask 0x1e003)
wire io_timer = sel_io && (io_off[16:13] == 4'hB);               // 0x16000-0x17fff
wire io_scc   = sel_io && (io_off[16:13] == 4'hC) && (io_off[8:3] == 6'd0); // 0x18000-0x18007 (mask 0x1e1ff)
wire io_esp   = sel_io && (io_off[16:13] == 4'hA) && !io_off[8] && (!io_off[5] || (io_off[3:1] == 3'b000)); // 0x14000-0x14031
wire io_flp   = sel_io && (io_off[16:13] == 4'hA) && io_off[8] && !io_off[5]; // 0x14100-0x14108
wire io_evt   = sel_io && (io_off[16:13] == 4'hD);               // 0x1a000-0x1bfff
wire io_scr   = io_scr1 | io_sid | io_scr2;

wire [15:0] scr_rdata, intc_rdata, timer_rdata, dma_rdata, scc_rdata, esp_rdata, enet_rdata, mo_rdata, snd_rdata;
wire [15:0] flp_rdata;

// event counter: 20-bit microsecond counter, latched when its first byte
// is read, reset by a write (System_Timer_Read/Write in Previous
// src/sysReg.c: value is (host_time_us() - offset) & 0xFFFFF)
localparam US_DIV = CLK_HZ / 1000000;
reg [$clog2(US_DIV)-1:0] us_presc;
wire us_tick = (us_presc == US_DIV-1);
reg [19:0] us_counter;
reg [19:0] evt_latch;

always @(posedge clk) begin
	if (reset) begin
		us_presc <= 0;
		us_counter <= 0;
		evt_latch <= 0;
	end
	else begin
		us_presc <= us_tick ? 1'd0 : us_presc + 1'd1;
		if (us_tick) us_counter <= us_counter + 1'd1;
		if (io_evt && !is_write && !cpu_addr[1] && lanes[1]) evt_latch <= us_counter;
		if (io_evt && is_write) us_counter <= 0;
	end
end

wire [7:0] bright_wbyte = (lanes[1] ? cpu_dout[15:8] : 8'h00) | (lanes[0] ? cpu_dout[7:0] : 8'h00);
always @(posedge clk) begin
	if (dev_reset) begin
		bright_reg   <= 7'h50;
		bright_pend  <= 2'd0;
		bright_hi_nz <= 1'b0;
	end else if (io_bright && is_write) begin
		if (!cpu_addr[1]) begin
			if (lanes == 2'b11 && bright_wbyte == 8'h00) begin
				bright_pend  <= 2'd3;
				bright_hi_nz <= 1'b0;
			end else begin
				bright_pend  <= 2'd0;
				bright_hi_nz <= (lanes == 2'b11);
				bright_reg   <= bright_wbyte[6:0];
			end
		end else begin
			bright_pend <= 2'd0;
			if (!bright_hi_nz) bright_reg <= bright_wbyte[6:0];
			else               bright_reg <= bright_reg | bright_wbyte[6:0];
			bright_hi_nz <= 1'b0;
		end
	end else if (bright_pend != 2'd0) begin
		bright_pend <= bright_pend - 2'd1;
		if (bright_pend == 2'd1) bright_reg <= 7'd0;
	end
end

wire [15:0] bright_rdata = cpu_addr[1] ? {8'h00, 1'b0, bright_reg} : {1'b0, bright_reg, 8'h00};
wire [15:0] evt_rdata = cpu_addr[1] ? evt_latch[15:0] :
                        {12'd0, (lanes[1] ? us_counter[19:16] : evt_latch[19:16])};

// Memory Timing registers (0x02006010..0x02006014, written by Boot ROM POST)
reg [7:0] mem_tim [0:4];
always @(posedge clk) begin
	if (dev_reset) begin
		mem_tim[0] <= 8'h00; mem_tim[1] <= 8'h00; mem_tim[2] <= 8'h00;
		mem_tim[3] <= 8'h00; mem_tim[4] <= 8'h00;
	end else if (io_memtim && is_write) begin
		case (io_off[3:1])
		3'd0: begin
			if (lanes[1]) mem_tim[0] <= cpu_dout[15:8];
			if (lanes[0]) mem_tim[1] <= cpu_dout[7:0];
		end
		3'd1: begin
			if (lanes[1]) mem_tim[2] <= cpu_dout[15:8];
			if (lanes[0]) mem_tim[3] <= cpu_dout[7:0];
		end
		3'd2: if (lanes[1]) mem_tim[4] <= cpu_dout[15:8];
		default: ;
		endcase
	end
end
wire [15:0] memtim_rdata = (io_off[3:1] == 3'd0) ? {mem_tim[0], mem_tim[1]} :
                           (io_off[3:1] == 3'd1) ? {mem_tim[2], mem_tim[3]} :
                           (io_off[3:1] == 3'd2) ? {mem_tim[4], 8'h00} : 16'h0000;

// NeXTbus Interface Chip (NBIC, Previous src/nbic.c):
//   0x02020000..3 : Control (R/W, reset 0x00000000)
//   0x02020004..7 : ID (W-only, reset 0x80000000 = NBIC_ID_VALID; reads Bus-Error)
//   0xF0FFFFE8..B : Slot 0 Interrupt Status (R-only, 0x00; writes Bus-Error)
//   0xF0FFFFEC..F : Slot 0 Interrupt Mask (R/W byte 0)
//   0xF0FFFFF0..F : Slot 0 Board ID bytes 0..3 at +0, +4, +8, +12 (R-only; writes Bus-Error)
reg [31:0] nbic_ctrl;
reg [31:0] nbic_id;
reg  [7:0] nbic_intmask;
always @(posedge clk) begin
	if (dev_reset) begin
		nbic_ctrl    <= 32'h0000_0000;
		nbic_id      <= 32'h8000_0000;
		nbic_intmask <= 8'h00;
	end else if (sel_nbic && is_write) begin
		if (cpu_addr[31:16] == 16'h0202) begin
			if (!cpu_addr[2]) begin
				if (!cpu_addr[1]) begin
					if (lanes[1]) nbic_ctrl[31:24] <= cpu_dout[15:8];
					if (lanes[0]) nbic_ctrl[23:16] <= cpu_dout[7:0];
				end else begin
					if (lanes[1]) nbic_ctrl[15:8]  <= cpu_dout[15:8];
					if (lanes[0]) nbic_ctrl[7:0]   <= cpu_dout[7:0];
				end
			end else begin
				if (!cpu_addr[1]) begin
					if (lanes[1]) nbic_id[31:24] <= cpu_dout[15:8];
					if (lanes[0]) nbic_id[23:16] <= cpu_dout[7:0];
				end else begin
					if (lanes[1]) nbic_id[15:8]  <= cpu_dout[15:8];
					if (lanes[0]) nbic_id[7:0]   <= cpu_dout[7:0];
				end
			end
		end else if ((cpu_addr[4:2] == 3'b011) && !cpu_addr[1] && lanes[1]) begin
			nbic_intmask <= cpu_dout[15:8];
		end
	end
end
wire [7:0] nbic_slot_b0 = (cpu_addr[4:2] == 3'b011) ? nbic_intmask   :
                          (cpu_addr[4:2] == 3'b100) ? nbic_id[31:24] :
                          (cpu_addr[4:2] == 3'b101) ? nbic_id[23:16] :
                          (cpu_addr[4:2] == 3'b110) ? nbic_id[15:8]  :
                          (cpu_addr[4:2] == 3'b111) ? nbic_id[7:0]   : 8'h00;
assign nbic_rdata = (cpu_addr[31:16] == 16'h0202)
                    ? (cpu_addr[1] ? nbic_ctrl[15:0] : nbic_ctrl[31:16])
                    : (cpu_addr[1] ? 16'h0000 : {nbic_slot_b0, 8'h00});

assign io_rdata = io_enet  ? enet_rdata :
                  io_memtim ? memtim_rdata :
                  io_mo    ? mo_rdata :
                  io_snd   ? snd_rdata :
                  io_sndin ? sndin_rdata :
                  io_printer ? pr_rdata :
                  io_dsp   ? dsp_rdata :
                  io_m2m   ? m2m_rdata :
                  io_scsi  ? esp_rdata :
                  io_dma   ? dma_rdata :
                  io_intc  ? intc_rdata :
                  io_scr   ? scr_rdata :
                  io_bright ? bright_rdata :
                  io_timer ? timer_rdata :
                  (io_scc | io_scc_dma) ? scc_rdata :
                  io_esp   ? esp_rdata :
                  io_flp   ? flp_rdata :
                  io_evt   ? evt_rdata :
                  16'h0000;

// system control registers and RTC
wire timer_ipl7, softint1, softint2;
wire [7:0] scr2_0, scr2_3;
wire bmap_dsp_hreq_en, bmap_dsp_txdn_en;

// SCSI disks mounted below the CD-ROM's target 3 (OSD slots S0-S2 are
// targets 0-2).  The ROM's "sd(unit,lun,part)" numbers disks in scan
// order, so the CD-ROM's unit is the count of these; next_scr uses it
// to spell the CD-ROM boot command.  This state survives reset: the
// mount pulse fires once at OSD time, usually before the user resets into
// the new configuration.  It is also the authoritative Auto-boot HDD
// presence, so target 3's CD-ROM can never be mistaken for a fixed disk.
reg [2:0] sd_lower_mounted = 3'b000;
integer smk;
always @(posedge clk)
	for (smk = 0; smk < 3; smk = smk + 1)
		if (img_mounted[smk]) sd_lower_mounted[smk] <= (img_size != 0);

// Keep each floppy's insertion state independently.  A mount event names
// only the drive that changed, and a later eject from the other drive must
// not clear Auto's view of this one.  Match next_floppy's accepted media
// exactly; a nonzero file of an unsupported size is still an empty drive.
wire floppy_image_valid = (fimg_size == 64'd737280)  ||
                           (fimg_size == 64'd1474560) ||
                           (fimg_size == 64'd2949120);
wire [1:0] flp_eject_stb;
reg  [1:0] floppy_mounted_v = 2'b00;
integer fmk;
always @(posedge clk)
	for (fmk = 0; fmk < 2; fmk = fmk + 1) begin
		if (fimg_mounted[fmk]) floppy_mounted_v[fmk] <= floppy_image_valid;
		else if (flp_eject_stb[fmk]) floppy_mounted_v[fmk] <= 1'b0;
	end

wire floppy_mounted = |floppy_mounted_v;

next_scr #(.CLK_HZ(CLK_HZ), .CLK_REAL_HZ(CLK_REAL_HZ)) scr
(
	.clk(clk),
	.reset(dev_reset),
	.config_reset(reset),
	.sel(io_scr),
	.reg_id(io_scr1 ? 2'd0 : io_sid ? 2'd1 : 2'd2),
	.addr1(cpu_addr[1]),
	.we(is_write),
	.be(lanes),
	.wdata(cpu_dout),
	.rdata(scr_rdata),
	.scr1(32'h00012002),         // 25MHz NeXTcube 68040, 100ns memory (sysReg.c:54)
	.boot_sel(boot_sel),
	.verbose_boot(verbose_boot),
	.pot_on(pot_on),
	.ram_cfg(ram_cfg),
	.rom_mac(rom_mac),
	.ts_host(ts_host),
	.floppy_mounted(floppy_mounted),
	.sd_lower_mounted(sd_lower_mounted),
	.timer_ipl7(timer_ipl7),
	.led(led),
	.rom_overlay(),
	.softint1(softint1),
	.softint2(softint2),
	.scr2_0_out(scr2_0),
	.scr2_3_out(scr2_3),
	.rtc_powerdown(rtc_powerdown),
	.nv_present(nv_present),
	.nv_active(nv_active),
	.nv_addr(nv_addr),
	.nv_wdata(nv_wdata),
	.nv_we(nv_we),
	.nv_rdata(nv_rdata),
	.nv_loaded(nv_loaded),
	.nv_dirty(nv_dirty),
	.nv_owned(nv_owned)
);

// hardclock
wire timer_set, timer_clr;

next_timer #(.CLK_HZ(CLK_HZ)) timer
(
	.clk(clk),
	.reset(dev_reset),
	.sel(io_timer),
	.addr(cpu_addr[2:0]),
	.we(is_write),
	.be(lanes),
	.wdata(cpu_dout),
	.rdata(timer_rdata),
	.rd(~is_write),
	.int_set(timer_set),
	.int_clr(timer_clr)
);

// DMA stub with the frame interrupt path
wire vid_int_set, vid_int_clr;

next_dma_stub dma
(
	.clk(clk),
	.reset(dev_reset),
	.sel(io_dma),
	.addr(dma_off),
	.we(is_write),
	.be(lanes),
	.wdata(cpu_dout),
	.rdata(dma_rdata),
	.vbl(vbl),
	.vid_blk_stb(vid_blk_stb),
	.vid_blk(vid_blk),
	.vid_int_set(vid_int_set),
	.vid_int_clr(vid_int_clr)
);

next_enet_dma #(.CLK_HZ(CLK_HZ)) enet
(
	.clk(clk),
	.reset(dev_reset),
	.sel(io_enet),
	.addr((io_off[16:12] == 5'h06) ? {10'h300, io_off[4:0]} : dma_off),
	.we(is_write),
	.be(lanes),
	.wdata(cpu_dout),
	.rdata(enet_rdata),
	.m_req(en_m_req),
	.m_we(en_m_we),
	.m_addr(en_m_addr),
	.m_be(en_m_be),
	.m_din(en_m_din),
	.m_dout(ram_dout),
	.m_ack(en_m_ack),
	.m_err(en_m_err),
	.tpe_select(bmap_tpe_select),
	.cable_connected(enet_connected),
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
	.int_en_tx(int_en_tx),
	.int_en_rx(int_en_rx),
	.int_en_tx_dma(int_en_tx_dma),
	.int_en_rx_dma(int_en_rx_dma)
);

// MO drive controller with the ECC buffer engine (a RAM bus master)
next_mo #(.CLK_HZ(CLK_HZ), .DRIVE_CONNECTED(2'b01)) mo
(
	.clk(clk),
	.reset(dev_reset),
	.sel_osp(io_mo_osp),
	.sel_csr(io_mo_csr),
	.sel_ptr(io_mo_ptr),
	.sel_ini(io_mo_ini),
	.addr(io_off[4:0]),
	.we(is_write),
	.be(lanes),
	.wdata(cpu_dout),
	.rdata(mo_rdata),
	.m_req(mo_m_req),
	.m_we(mo_m_we),
	.m_addr(mo_m_addr),
	.m_be(mo_m_be),
	.m_din(mo_m_din),
	.m_dout(ram_dout),
	.m_ack(mo_m_ack),
	.m_err(mo_m_err),
	.int_disk(int_disk),
	.int_disk_dma(int_disk_dma),
	.mo_gpo(),
	.img_mounted(oimg_mounted),
	.img_readonly(oimg_readonly),
	.img_size(oimg_size),
	.sd_unit(osd_unit),
	.sd_lba(osd_lba),
	.sd_rd(osd_rd),
	.sd_wr(osd_wr),
	.sd_ack(osd_ack),
	.sd_buff_addr(sd_buff_addr[10:0]),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_din(osd_buff_din),
	.sd_buff_wr(sd_buff_wr),
	.sd_blk_cnt(osd_blk_cnt)
);

// KMS and sound out DMA (a RAM bus master)
next_kms_snd #(.CLK_HZ(CLK_HZ), .CLK_REAL_HZ(CLK_REAL_HZ)) kms_snd
(
	.clk(clk),
	.reset(dev_reset),
	.ps2_key(ps2_key),
	.ps2_mouse(ps2_mouse),
	.swap_cmd_alt(swap_cmd_alt),
	.osd_power(osd_power),
	.osd_nmi(osd_nmi),
	.sel_kms(io_kms),
	.sel_csr(io_sn_csr),
	.sel_sptr(1'b0),
	.sel_ptr(io_sn_ptr),
	.sel_ini(io_sn_ini),
	.addr(io_off[3:0]),
	.we(is_write),
	.be(lanes),
	.wdata(cpu_dout),
	.rdata(snd_rdata),
	.m_req(sn_m_req),
	.m_we(sn_m_we),
	.m_addr(sn_m_addr),
	.m_be(sn_m_be),
	.m_din(sn_m_din),
	.m_dout(ram_dout),
	.m_ack(sn_m_ack),
	.m_err(sn_m_err),
	.int_snd_ovrun(int_snd_ovrun),
	.int_snd_out_dma(int_snd_out_dma),
	.sndin_active(sndin_active), .sndin_clear(sndin_clear),
	.sndin_request(sndin_request), .sndin_overrun(sndin_overrun),
	.int_keymouse(int_keymouse),
	.int_nmi(int_nmi),
	.int_power(int_power),
	.soft_reset(kms_soft_reset),
	.audio_l(kms_l),
	.audio_r(kms_r)
);

// the CD-ROM's and optional DSP SSI audio are summed into the sound output with saturation
wire signed [15:0] kms_l, kms_r, cd_l, cd_r, dsp_ssi_l, dsp_ssi_r;
wire signed [17:0] mix_l = {{2{kms_l[15]}}, kms_l} + {{2{cd_l[15]}}, cd_l} + {{2{dsp_ssi_l[15]}}, dsp_ssi_l};
wire signed [17:0] mix_r = {{2{kms_r[15]}}, kms_r} + {{2{cd_r[15]}}, cd_r} + {{2{dsp_ssi_r[15]}}, dsp_ssi_r};
always @(posedge clk) begin
	audio_l <= (mix_l > 18'sd32767) ? 16'sh7FFF : (mix_l < -18'sd32768) ? 16'sh8000 : mix_l[15:0];
	audio_r <= (mix_r > 18'sd32767) ? 16'sh7FFF : (mix_r < -18'sd32768) ? 16'sh8000 : mix_r[15:0];
end

generate if (SND_IN_EN != 0) begin : g_snd_in
	next_snd_in #(.CLK_REAL_HZ(CLK_REAL_HZ)) snd_in
	(
		.clk(clk), .reset(dev_reset),
		.active(sndin_active), .clear_status(sndin_clear),
		.audio_in(audio_in),
		.request_status(sndin_request), .overrun(sndin_overrun),
		.sel_csr(io_si_csr), .sel_sptr(io_si_sptr), .sel_ptr(io_si_ptr), .sel_ini(io_si_ini),
		.addr(io_off[3:0]), .we(is_write), .be(lanes), .wdata(cpu_dout), .rdata(sndin_rdata),
		.int_dma(int_snd_in_dma),
		.m_req(si_m_req), .m_we(si_m_we), .m_addr(si_m_addr), .m_be(si_m_be), .m_din(si_m_din),
		.m_ack(si_m_ack), .m_err(si_m_err)
	);
end
else begin : g_no_snd_in
	// no sound input: its registers read as zero, no DMA, no interrupt
	assign sndin_rdata    = 16'd0;
	assign sndin_request  = 1'b0;
	assign sndin_overrun  = 1'b0;
	assign int_snd_in_dma = 1'b0;
	assign si_m_req  = 1'b0;
	assign si_m_we   = 1'b0;
	assign si_m_addr = 30'd0;
	assign si_m_be   = 4'd0;
	assign si_m_din  = 32'd0;
	wire unused_snd_in = sndin_active | sndin_clear | (|audio_in) | si_m_ack | si_m_err;
end
endgenerate

// Laser printer interface and its memory-to-device DMA channel
next_printer #(.CLK_HZ(CLK_HZ)) printer
(
	.clk(clk),
	.reset(dev_reset),
	.sel_lp(io_lp),
	.sel_csr(io_pr_csr),
	.sel_ptr(io_pr_ptr),
	.sel_ini(io_pr_ini),
	.addr(io_off[15:0]),
	.we(is_write),
	.be(lanes),
	.wdata(cpu_dout),
	.rdata(pr_rdata),
	.printer_en(printer_en),
	.paper_a4(paper_a4),
	.m_req(pr_m_req),
	.m_we(pr_m_we),
	.m_addr(pr_m_addr),
	.m_be(pr_m_be),
	.m_din(pr_m_din),
	.m_dout(ram_dout),
	.m_ack(pr_m_ack),
	.m_err(pr_m_err),
	.int_printer(int_printer),
	.int_printer_dma(int_printer_dma)
);

next_m2m_dma m2m_dma
(
	.clk(clk),
	.reset(dev_reset),
	.sel_csr(io_mm_csr),
	.sel_ptr(io_mm_ptr),
	.sel_ini(io_mm_ini),
	.addr(io_off[4:0]),
	.we(is_write),
	.be(lanes),
	.wdata(cpu_dout),
	.rdata(m2m_rdata),
	.int_r2m_dma(int_r2m_dma),
	.int_m2r_dma(int_m2r_dma),
	.m_req(mm_m_req),
	.m_we(mm_m_we),
	.m_addr(mm_m_addr),
	.m_be(mm_m_be),
	.m_din(mm_m_din),
	.m_dout(ram_dout),
	.m_ack(mm_m_ack),
	.m_err(mm_m_err)
);

// Floppy drive: an 82077 whose sector data rides the SCSI DMA channel
wire        int_floppy, flp_select;
wire        flp_req, flp_wr, flp_bwe, flp_done;
wire [10:0] flp_len;
wire  [9:0] flp_addr;
wire  [7:0] flp_bwdata, flp_bq;

next_floppy #(.CLK_HZ(CLK_HZ)) floppy
(
	.clk(clk),
	.reset(dev_reset),
	.sel(io_flp),
	.addr(io_off[3:0]),
	.we(is_write),
	.be(lanes),
	.wdata(cpu_dout),
	.rdata(flp_rdata),
	.int_floppy(int_floppy),
	.flp_select(flp_select),
	// This system is the Cube040.  Previous routes the OSP GPO to the
	// shared floppy/SCSI DMA select only on a Cube030.
	.mo_gpo(1'b0),
	.buf_addr(flp_addr),
	.buf_we(flp_bwe),
	.buf_wdata(flp_bwdata),
	.buf_q(flp_bq),
	.buf_len(flp_len),
	.dma_req(flp_req),
	.dma_wr(flp_wr),
	.dma_done(flp_done),
	.img_mounted(fimg_mounted),
	.img_readonly(fimg_readonly),
	.img_size(fimg_size),
	.sd_unit(fsd_unit),
	.sd_lba(fsd_lba),
	.sd_rd(fsd_rd),
	.sd_wr(fsd_wr),
	.sd_ack(fsd_ack),
	.sd_buff_addr(fsd_buff_addr),
	.sd_buff_dout(fsd_buff_dout),
	.sd_buff_din(fsd_buff_din),
	.sd_buff_wr(fsd_buff_wr),
	.eject_stb(flp_eject_stb)
);

// SCSI controller, disk target and DMA channel
wire esp_int_scsi, int_scsi_dma;

next_scsi #(.CLK_HZ(CLK_HZ), .CD_UNITS(6'b001000)) scsi   // target 3 is the CD-ROM (NeXT convention)
(
	.clk(clk),
	.reset(dev_reset),
	.sel_esp(io_esp),
	.sel_csr(io_sc_csr),
	.sel_sptr(1'b0),
	.sel_ptr(io_sc_ptr),
	.sel_ini(io_sc_ini),
	.addr(io_esp ? {io_off[5], 1'b0, io_off[3:0]} : io_off[5:0]),
	.we(is_write),
	.be(lanes),
	.wdata(cpu_dout),
	.rdata(esp_rdata),
	.m_req(sc_m_req),
	.m_we(sc_m_we),
	.m_addr(sc_m_addr),
	.m_be(sc_m_be),
	.m_din(sc_m_din),
	.m_dout(ram_dout),
	.m_ack(sc_m_ack),
	.m_err(sc_m_err),
	.flp_select(flp_select),
	.flp_req(flp_req),
	.flp_wr(flp_wr),
	.flp_len(flp_len),
	.flp_addr(flp_addr),
	.flp_bwe(flp_bwe),
	.flp_bwdata(flp_bwdata),
	.flp_bq(flp_bq),
	.flp_done(flp_done),
	.int_scsi(esp_int_scsi),
	.int_scsi_dma(int_scsi_dma),
	.img_mounted(img_mounted),
	.img_readonly(img_readonly),
	.img_size(img_size),
	.sd_unit(scsi_sd_unit),
	.sd_lba(scsi_sd_lba),
	.sd_rd(scsi_sd_rd),
	.sd_wr(sd_wr),
	.sd_ack_in(sd_ack),
	.sd_buff_addr(sd_buff_addr[8:0]),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_din(sd_buff_din),
	.sd_buff_wr(sd_buff_wr),
	.sd_busy(scsi_sd_busy),
	.sd_hold(ca_req | ca_act),
	.cd_fwd_stb(cd_fwd_stb),
	.cd_rst_stb(cd_rst_stb)
);

// The CD-ROM's audio front end shares the CD-ROM slot with the target:
// while it owns the channel the slot sees its frame request.
wire  [2:0] scsi_sd_unit;
wire [31:0] scsi_sd_lba, ca_lba;
wire        scsi_sd_rd, scsi_sd_busy, ca_req, ca_act, ca_rd, cd_fwd_stb, cd_rst_stb;
wire  [5:0] ca_blk_cnt;
assign sd_unit    = ca_act ? 3'd3 : scsi_sd_unit;
assign sd_lba     = ca_act ? ca_lba : scsi_sd_lba;
assign sd_rd      = scsi_sd_rd | ca_rd;
assign sd_blk_cnt = ca_act ? ca_blk_cnt : 6'd0;

next_cd_audio #(.CLK_HZ(CLK_REAL_HZ)) cd_audio
(
	.clk(clk),
	.rst(dev_reset),
	.mounted(cd_mounted),
	.fwd_stb(cd_fwd_stb),
	.stop_stb(cd_rst_stb),
	.scsi_busy(scsi_sd_busy),
	.ch_req(ca_req),
	.ch_act(ca_act),
	.io_rd(ca_rd),
	.io_lba(ca_lba),
	.io_blk_cnt(ca_blk_cnt),
	.io_ack(sd_ack),
	.sd_buff_addr(sd_buff_addr),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_wr(sd_buff_wr),
	.snd_l(cd_l),
	.snd_r(cd_r)
);

// the CD-ROM slot's mount state, from its mount pulses
reg cd_mounted = 0;
always @(posedge clk) if (img_mounted[3]) cd_mounted <= (img_size != 0);

// Motorola DSP56001 + Host Port + CHANNEL_DSP DMA + 24/96 KB (32Kx24) external SRAM
next_dsp56001 #(.CLK_REAL_HZ(CLK_REAL_HZ), .EXT_AW(15)) dsp
(
	.clk(clk),
	.reset(dev_reset),
	.sel_host(io_dsp_hst),
	.sel_csr(io_ds_csr),
	.sel_ptr(io_ds_ptr),
	.sel_ini(io_ds_ini),
	.addr(io_off[3:0]),
	.we(is_write),
	.be(lanes),
	.wdata(cpu_dout),
	.rdata(dsp_rdata),
	.scr2_dsp_reset_n(scr2_0[7]),
	.scr2_dsp_blk_end(scr2_0[6]),
	.scr2_dsp_unpkd(scr2_0[5]),
	.scr2_dsp_mode(~scr2_0[4:3]),
	.scr2_dsp_int_en(scr2_3[6]),
	.scr2_dsp_mem_dis(scr2_3[5]),
	.dsp_ram96(dsp_ram96),
	.bmap_hreq_en(bmap_dsp_hreq_en),
	.bmap_txdn_en(bmap_dsp_txdn_en),
	.m_req(ds_m_req),
	.m_we(ds_m_we),
	.m_addr(ds_m_addr),
	.m_be(ds_m_be),
	.m_din(ds_m_din),
	.m_dout(ram_dout),
	.m_ack(ds_m_ack),
	.m_err(ds_m_err),
	.audio_in(audio_in_wb),
	.ssi_audio_l(dsp_ssi_l),
	.ssi_audio_r(dsp_ssi_r),
	.int_dsp_l3(int_dsp_l3),
	.int_dsp_l4(int_dsp_l4),
	.int_dsp_dma(int_dsp_dma)
);

// SCC serial controller + clock select + CHANNEL_SCC DMA
next_scc #(.CLK_HZ(CLK_REAL_HZ)) scc_dev
(
	.clk(clk),
	.reset(dev_reset),
	.sel(io_scc),
	.addr2(cpu_addr[2]),
	.addr1(cpu_addr[1]),
	.we(is_write),
	.be(lanes),
	.wdata(cpu_dout),
	.sel_csr(io_scc_csr),
	.sel_ptr(io_scc_ptr),
	.sel_ini(io_scc_ini),
	.dma_reg(cpu_addr[3:2]),
	.rdata(scc_rdata),
	.m_req(scc_m_req),
	.m_we(scc_m_we),
	.m_addr(scc_m_addr),
	.m_be(scc_m_be),
	.m_din(scc_m_din),
	.m_dout(ram_dout),
	.m_ack(scc_m_ack),
	.m_err(scc_m_err),
	.int_scc(int_scc),
	.int_scc_dma(int_scc_dma),
	.txd_a(scc_txd_a),
	.rxd_a(scc_rxd_a),
	.ctsa_n(scc_cts_a_n),
	.dcda_n(scc_dcd_a_n),
	.rtsa_n(scc_rts_a_n),
	.dtra_n(scc_dtr_a_n),
	.txd_b(scc_txd_b),
	.rxd_b(scc_rxd_b),
	.ctsb_n(scc_cts_b_n),
	.dcdb_n(scc_dcd_b_n),
	.rtsb_n(scc_rts_b_n),
	.dtrb_n(scc_dtr_b_n)
);

// BMAP
next_bmap bmap
(
	.clk(clk),
	.reset(dev_reset),
	.sel(sel_bmap),
	.addr(cpu_addr[5:0]),
	.we(is_write),
	.be(lanes),
	.wdata(cpu_dout),
	.rdata(bmap_rdata),
	.tpe_link(enet_connected),
	.tpe_select(bmap_tpe_select),
	.dsp_hreq_en(bmap_dsp_hreq_en),
	.dsp_txdn_en(bmap_dsp_txdn_en),
	.soft_reset(bmap_soft_reset),
	.busy(bmap_busy)
);

// interrupt controller
reg soft1_d, soft2_d, scsi_d, flp_d, power_d;
reg entx_d, enrx_d, entxd_d, enrxd_d, disk_d, diskd_d, sndo_d, sndd_d, km_d, nmi_d;
reg scsid_d;
reg pr_d, prd_d, sndi_d, r2md_d, m2rd_d, scc_d, sccd_d, rem_d;
reg dspl3_d, dspl4_d, dspd_d;
wire int_remote = scr2_0[2];
always @(posedge clk) begin
	soft1_d <= softint1;
	soft2_d <= softint2;
	rem_d   <= int_remote;
	power_d <= dev_reset ? 1'b0 : int_power;
	scsi_d  <= esp_int_scsi;
	flp_d   <= int_floppy;
	scsid_d <= int_scsi_dma;
	entx_d  <= int_en_tx;
	enrx_d  <= int_en_rx;
	entxd_d <= int_en_tx_dma;
	enrxd_d <= int_en_rx_dma;
	disk_d  <= int_disk;
	diskd_d <= int_disk_dma;
	sndo_d  <= int_snd_ovrun;
	sndd_d  <= int_snd_out_dma;
	sndi_d  <= int_snd_in_dma;
	km_d    <= int_keymouse;
	// KMS NMI_RECEIVED drives intc bit 31 (INT_NMI, IPL 7) until cleared at KMS_Ctrl_KM.
	nmi_d   <= dev_reset ? 1'b0 : int_nmi;
	pr_d    <= int_printer;
	prd_d   <= int_printer_dma;
	dspl3_d <= int_dsp_l3;
	dspl4_d <= int_dsp_l4;
	dspd_d  <= int_dsp_dma;
	r2md_d  <= int_r2m_dma;
	m2rd_d  <= int_m2r_dma;
	scc_d   <= int_scc;
	sccd_d  <= int_scc_dma;
end

wire [31:0] int_set =
	(32'd1  & {31'd0,  softint1 & ~soft1_d}) |
	({31'd0, softint2 & ~soft2_d} << 1) |
	({31'd0, int_power & ~power_d} << 2) |
	({31'd0, int_keymouse & ~km_d} << 3) |
	({31'd0, vid_int_set} << 5) |
	({31'd0, int_dsp_l3 & ~dspl3_d} << 6) |
	({31'd0, int_floppy & ~flp_d} << 7) |
	({31'd0, int_snd_ovrun & ~sndo_d} << 8) |
	({31'd0, int_en_rx & ~enrx_d} << 9) |
	({31'd0, int_en_tx & ~entx_d} << 10) |
	({31'd0, int_printer & ~pr_d} << 11) |
	({31'd0, esp_int_scsi & ~scsi_d} << 12) |
	({31'd0, int_disk & ~disk_d} << 13) |
	({31'd0, int_dsp_l4 & ~dspl4_d} << 14) |
	({31'd0, int_remote & ~rem_d} << 16) |
	({31'd0, int_scc & ~scc_d} << 17) |
	({31'd0, int_r2m_dma & ~r2md_d} << 18) |
	({31'd0, int_m2r_dma & ~m2rd_d} << 19) |
	({31'd0, int_dsp_dma & ~dspd_d} << 20) |
	({31'd0, int_scc_dma & ~sccd_d} << 21) |
	({31'd0, int_snd_in_dma & ~sndi_d} << 22) |
	({31'd0, int_snd_out_dma & ~sndd_d} << 23) |
	({31'd0, int_printer_dma & ~prd_d} << 24) |
	({31'd0, int_disk_dma & ~diskd_d} << 25) |
	({31'd0, int_scsi_dma & ~scsid_d} << 26) |
	({31'd0, int_en_rx_dma & ~enrxd_d} << 27) |
	({31'd0, int_en_tx_dma & ~entxd_d} << 28) |
	({31'd0, timer_set} << 29) |
	({31'd0, int_nmi & ~nmi_d} << 31);

wire [31:0] int_clr =
	({31'd0, ~softint1 & soft1_d}) |
	({31'd0, ~softint2 & soft2_d} << 1) |
	({31'd0, ~int_power & power_d} << 2) |
	({31'd0, ~int_keymouse & km_d} << 3) |
	({31'd0, vid_int_clr} << 5) |
	({31'd0, ~int_dsp_l3 & dspl3_d} << 6) |
	({31'd0, ~int_floppy & flp_d} << 7) |
	({31'd0, ~int_snd_ovrun & sndo_d} << 8) |
	({31'd0, ~int_en_rx & enrx_d} << 9) |
	({31'd0, ~int_en_tx & entx_d} << 10) |
	({31'd0, ~int_printer & pr_d} << 11) |
	({31'd0, ~esp_int_scsi & scsi_d} << 12) |
	({31'd0, ~int_disk & disk_d} << 13) |
	({31'd0, ~int_dsp_l4 & dspl4_d} << 14) |
	({31'd0, ~int_remote & rem_d} << 16) |
	({31'd0, ~int_scc & scc_d} << 17) |
	({31'd0, ~int_r2m_dma & r2md_d} << 18) |
	({31'd0, ~int_m2r_dma & m2rd_d} << 19) |
	({31'd0, ~int_dsp_dma & dspd_d} << 20) |
	({31'd0, ~int_scc_dma & sccd_d} << 21) |
	({31'd0, ~int_snd_in_dma & sndi_d} << 22) |
	({31'd0, ~int_snd_out_dma & sndd_d} << 23) |
	({31'd0, ~int_printer_dma & prd_d} << 24) |
	({31'd0, ~int_disk_dma & diskd_d} << 25) |
	({31'd0, ~int_scsi_dma & scsid_d} << 26) |
	({31'd0, ~int_en_rx_dma & enrxd_d} << 27) |
	({31'd0, ~int_en_tx_dma & entxd_d} << 28) |
	({31'd0, timer_clr} << 29) |
	({31'd0, ~int_nmi & nmi_d} << 31);

next_intc intc
(
	.clk(clk),
	.reset(dev_reset),
	.int_set(int_set),
	.int_clr(int_clr),
	.timer_ipl7(timer_ipl7),
	.sel(io_intc),
	.reg_mask(io_off[11]),
	.addr1(cpu_addr[1]),
	.we(is_write),
	.be(lanes),
	.wdata(cpu_dout),
	.rdata(intc_rdata),
	.ipl(ipl_level)
);

endmodule
