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
	output reg    dsp_txdn_en
);

// Store the 16 x 32-bit (32 x 16-bit) BMAP register image in two 32x8 MLABs
// with a 1-cycle deferred write + combinational collision bypass so Cyclone V
// MLAB write pulses never race an asynchronous read.
(* ramstyle = "MLAB, no_rw_check" *) reg [7:0] bmap_hi [0:31];
(* ramstyle = "MLAB, no_rw_check" *) reg [7:0] bmap_lo [0:31];
reg [31:0] hi_valid, lo_valid;
reg        hi_pwe, lo_pwe;
reg  [4:0] pwa;
reg  [7:0] hi_pwd, lo_pwd;

`ifdef VERILATOR
integer mi;
initial begin
	for (mi = 0; mi < 32; mi = mi + 1) begin
		bmap_hi[mi] = 8'd0;
		bmap_lo[mi] = 8'd0;
	end
end
`endif

wire [4:0] hidx   = addr[5:1];
wire [7:0] hi_raw = (hi_pwe && (pwa == hidx)) ? hi_pwd :
                    (hi_valid[hidx] ? bmap_hi[hidx] : 8'h00);
wire [7:0] lo_raw = (lo_pwe && (pwa == hidx)) ? lo_pwd :
                    (lo_valid[hidx] ? bmap_lo[hidx] : 8'h00);
wire [7:0] hi_d   = (hi_raw & ~8'h30) | (tpe_link ? 8'h10 : 8'h20);

assign rdata = {((hidx == 5'h1A) ? hi_d : hi_raw), lo_raw};

always @(posedge clk) begin
	if (reset) begin
		hi_valid    <= 32'd0;
		lo_valid    <= 32'd0;
		hi_pwe      <= 1'b0;
		lo_pwe      <= 1'b0;
		pwa         <= 5'd0;
		hi_pwd      <= 8'd0;
		lo_pwd      <= 8'd0;
		tpe_select  <= 1'b0;
		dsp_hreq_en <= 1'b0;
		dsp_txdn_en <= 1'b0;
	end
	else begin
		if (hi_pwe) begin bmap_hi[pwa] <= hi_pwd; hi_valid[pwa] <= 1'b1; end
		if (lo_pwe) begin bmap_lo[pwa] <= lo_pwd; lo_valid[pwa] <= 1'b1; end
		hi_pwe <= 1'b0;
		lo_pwe <= 1'b0;

		if (sel & we) begin
			pwa    <= hidx;
			hi_pwe <= be[1];
			lo_pwe <= be[0];
			hi_pwd <= wdata[15:8];
			lo_pwd <= wdata[7:0];
			if (be[1]) begin
				if (hidx == 5'h06) begin
					dsp_hreq_en <= wdata[13];
					dsp_txdn_en <= wdata[12];
				end
				if (hidx == 5'h1A) begin
					if ((wdata[15:8] & 8'h90) == 8'h90)      tpe_select <= 1'b1;
					else if ((wdata[15:8] & 8'h90) == 8'h00) tpe_select <= 1'b0;
				end
			end
		end
	end
end

endmodule
