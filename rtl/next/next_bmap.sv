//============================================================================
//  NeXT BMAP chip, 16 x 32-bit registers at 0x020C0000 (mask 0x3F,
//  decoded over a 64 KB window as in Previous memory.c)
//
//  Modeled on Previous src/bmap.c: plain read/write registers, except
//  register 0xD where bit 29 (BMAP_HEARTBEAT) reads as 1 when no
//  twisted-pair ethernet transceiver is connected, and bit 28
//  (BMAP_TPE_ILBC) reads as 1 when the external twisted-pair link is
//  present.
//============================================================================

module next_bmap
(
	input         clk,
	input         reset,

	input         sel,
	input   [5:0] addr,          // byte address within the register file
	input         we,
	input   [1:0] be,
	input  [15:0] wdata,
	output [15:0] rdata,

	input         tpe_link,

	// bmap_tpe_select in bmap.c: set when both TPE bits (31 and 28) of
	// register 0xD are written set, cleared when both are written clear
	output reg    tpe_select,

	// BMAP_BURWREN (reg 3) bits 29 and 28: DSP HREQ and TXD interrupt enables
	output reg    dsp_hreq_en,
	output reg    dsp_txdn_en,

	// BMAP_DDIR (reg 0xC, 0x30) bit 30: BMAP_RESET warm reboot pulse
	output reg    soft_reset,
	output        busy
);

// Store the 16 x 32-bit (32 x 16-bit) BMAP register image in a single
// byte-enabled 32x16 M10K block RAM (cpu_addr settles 1 clock before S_INT in
// next_system, freeing 2 dedicated MLAB LABs and 87 valid/bypass FFs).
(* ramstyle = "M10K, no_rw_check" *) reg [1:0][7:0] bmap_ram [0:31];
reg [15:0] bmap_q;
reg        clr_act = 1'b1;
reg  [4:0] clr_idx = 5'd0;
reg        rst_d   = 1'b0;
reg        ddir_30;
reg        drw_30;
assign busy = clr_act;

integer mi;
initial begin
	for (mi = 0; mi < 32; mi = mi + 1)
		bmap_ram[mi] = (mi == 2) ? 16'h4000 : 16'h0000;
end

wire [4:0] hidx   = addr[5:1];
wire [4:0] ram_a  = clr_act ? clr_idx : hidx;
wire [7:0] hi_raw = bmap_q[15:8];
wire [7:0] lo_raw = bmap_q[7:0];
wire [7:0] hi_d   = (hi_raw & ~8'h30) | (tpe_link ? 8'h10 : 8'h20);

assign rdata = {((hidx == 5'h1A) ? hi_d : hi_raw), lo_raw};

always @(posedge clk) begin
	soft_reset <= 1'b0;
	if (clr_act) begin
		bmap_ram[ram_a][1] <= (ram_a == 5'h02) ? 8'h40 : 8'h00; // BMAP_RCNTL resets to BMAP_LO (0x40000000)
		bmap_ram[ram_a][0] <= 8'h00;
	end else if (sel & we) begin
		if (be[1]) bmap_ram[ram_a][1] <= wdata[15:8];
		if (be[0]) bmap_ram[ram_a][0] <= wdata[7:0];
	end
	bmap_q <= bmap_ram[ram_a];

	rst_d <= reset;
	if (reset && !rst_d) begin
		clr_act <= 1'b1;
		clr_idx <= 5'd0;
	end
	else if (clr_act) begin
		if (clr_idx == 5'd31) clr_act <= 1'b0;
		clr_idx <= clr_idx + 5'd1;
	end

	if (reset) begin
		tpe_select  <= 1'b0;
		dsp_hreq_en <= 1'b0;
		dsp_txdn_en <= 1'b0;
		ddir_30     <= 1'b0;
		drw_30      <= 1'b0;
	end
	else if (!clr_act && sel && we && be[1]) begin
		if (hidx == 5'h06) begin
			dsp_hreq_en <= wdata[13];
			dsp_txdn_en <= wdata[12];
		end
		if (hidx == 5'h18) begin
			ddir_30 <= wdata[14];
			if (wdata[14] && !drw_30) soft_reset <= 1'b1;
		end
		if (hidx == 5'h1A) begin
			drw_30 <= wdata[14];
			if (ddir_30 && drw_30 && !wdata[14]) soft_reset <= 1'b1;
			if ((wdata[15:8] & 8'h90) == 8'h90)      tpe_select <= 1'b1;
			else if ((wdata[15:8] & 8'h90) == 8'h00) tpe_select <= 1'b0;
		end
	end
end

endmodule
