//============================================================================
//  Directed Motorola DSP56001 + Host Port + CHANNEL_DSP DMA + SSI Testbench
//============================================================================

`timescale 1ns/1ps

module tb_next_dsp;

reg clk = 0;
always #5 clk = ~clk;

reg         reset = 1;
reg         sel_host = 0, sel_csr = 0, sel_ptr = 0, sel_ini = 0;
reg   [3:0] addr = 0;
reg         we = 0;
reg   [1:0] be = 0;
reg  [15:0] wdata = 0;
wire [15:0] rdata;

reg         scr2_dsp_reset_n = 0;
reg         scr2_dsp_blk_end = 0;
reg         scr2_dsp_unpkd   = 0;
reg   [1:0] scr2_dsp_mode    = 2'd1;
reg         scr2_dsp_int_en  = 0;
reg         scr2_dsp_mem_dis = 0;
reg         dsp_ram96        = 1;
reg         bmap_hreq_en     = 0;
reg         bmap_txdn_en     = 0;

wire        m_req, m_we, m_ack, m_err;
wire [29:0] m_addr;
wire  [3:0] m_be;
wire [31:0] m_din;
reg  [31:0] m_dout = 0;

reg  [15:0] audio_in = 16'h5A40;
wire signed [15:0] ssi_audio_l, ssi_audio_r;
wire        int_dsp_l3, int_dsp_l4, int_dsp_dma;

// Fast SSI clock for simulation (CLK_REAL_HZ = 88200 * 8 = 705600 -> 1 slot / 8 clks)
next_dsp56001 #(.CLK_REAL_HZ(705600), .EXT_AW(15)) dut
(
	.clk(clk),
	.reset(reset),
	.sel_host(sel_host),
	.sel_csr(sel_csr),
	.sel_ptr(sel_ptr),
	.sel_ini(sel_ini),
	.addr(addr),
	.we(we),
	.be(be),
	.wdata(wdata),
	.rdata(rdata),
	.scr2_dsp_reset_n(scr2_dsp_reset_n),
	.scr2_dsp_blk_end(scr2_dsp_blk_end),
	.scr2_dsp_unpkd(scr2_dsp_unpkd),
	.scr2_dsp_mode(scr2_dsp_mode),
	.scr2_dsp_int_en(scr2_dsp_int_en),
	.scr2_dsp_mem_dis(scr2_dsp_mem_dis),
	.dsp_ram96(dsp_ram96),
	.bmap_hreq_en(bmap_hreq_en),
	.bmap_txdn_en(bmap_txdn_en),
	.m_req(m_req),
	.m_we(m_we),
	.m_addr(m_addr),
	.m_be(m_be),
	.m_din(m_din),
	.m_dout(m_dout),
	.m_ack(m_ack),
	.m_err(m_err),
	.audio_in(audio_in),
	.ssi_audio_l(ssi_audio_l),
	.ssi_audio_r(ssi_audio_r),
	.int_dsp_l3(int_dsp_l3),
	.int_dsp_l4(int_dsp_l4),
	.int_dsp_dma(int_dsp_dma)
);

// 64 KB simulated Main RAM at physical 0x0400_0000
reg [31:0] ram [0:16383];
reg        ack_r = 0;
wire       m_addr_valid = (m_addr[29:24] == 6'b000001);
assign     m_ack = ack_r;
assign     m_err = m_req && !m_addr_valid;

always @(posedge clk) begin
	if (reset || !m_req || !m_addr_valid) begin
		ack_r <= 0;
	end
	else if (!ack_r) begin
		if (m_we) begin
			if (m_be[3]) ram[m_addr[13:0]][31:24] <= m_din[31:24];
			if (m_be[2]) ram[m_addr[13:0]][23:16] <= m_din[23:16];
			if (m_be[1]) ram[m_addr[13:0]][15:8]  <= m_din[15:8];
			if (m_be[0]) ram[m_addr[13:0]][7:0]   <= m_din[7:0];
		end
		else m_dout <= ram[m_addr[13:0]];
		ack_r <= 1;
	end
	else ack_r <= 0;
end

integer    errors = 0;
reg  [7:0] b8, csr_b;
reg [23:0] rxw;
task check;
	input cond;
	input [639:0] name;
	begin
		if (cond) $display("PASS: %0s", name);
		else begin $display("FAIL: %0s (rxw=%06x b8=%02x csr=%02x)", name, rxw, b8, csr_b); errors = errors + 1; end
	end
endtask

// Bus access helpers matching next_system 16-bit S_INT sub-cycles
task host_wr8;
	input [2:0] a;
	input [7:0] v;
	begin
		@(posedge clk);
		sel_host <= 1; addr <= {1'b0, a}; we <= 1;
		be <= a[0] ? 2'b01 : 2'b10;
		wdata <= a[0] ? {8'h00, v} : {v, 8'h00};
		@(posedge clk);
		sel_host <= 0; we <= 0;
	end
endtask

task host_rd8;
	input  [2:0] a;
	output [7:0] v;
	begin
		@(posedge clk);
		sel_host <= 1; addr <= {1'b0, a}; we <= 0;
		be <= a[0] ? 2'b01 : 2'b10;
		@(posedge clk);
		v = a[0] ? rdata[7:0] : rdata[15:8];
		sel_host <= 0;
	end
endtask

// Atomic 32-bit write to +4..+7 (two 16-bit sub-cycles: +4/+5 then +6/+7)
task host_tx24_atomic;
	input [23:0] w24;
	reg [7:0] isr;
	integer guard;
	begin
		guard = 0;
		host_rd8(3'd2, isr);
		while (!isr[1] && guard < 2000) begin
			host_rd8(3'd2, isr);
			guard = guard + 1;
		end
		@(posedge clk);
		sel_host <= 1; addr <= 4'h4; we <= 1; be <= 2'b11; wdata <= {8'h00, w24[23:16]};
		@(posedge clk);
		addr <= 4'h6; wdata <= w24[15:0];
		@(posedge clk);
		sel_host <= 0; we <= 0;
	end
endtask

// Atomic 32-bit read from +4..+7 (two 16-bit sub-cycles: +4/+5 then +6/+7)
task host_rx24_atomic;
	output [23:0] w24;
	reg [7:0] isr;
	integer guard;
	begin
		guard = 0;
		host_rd8(3'd2, isr);
		while (!isr[0] && guard < 5000) begin
			host_rd8(3'd2, isr);
			guard = guard + 1;
		end
		@(posedge clk);
		sel_host <= 1; addr <= 4'h4; we <= 0; be <= 2'b11;
		@(posedge clk);
		w24[23:16] = rdata[7:0];
		addr <= 4'h6;
		@(posedge clk);
		w24[15:0] = rdata;
		sel_host <= 0;
	end
endtask

task dma_csr_wr;
	input [7:0] cmd;
	begin
		@(posedge clk);
		sel_csr <= 1; addr <= 4'h0; we <= 1; be <= 2'b11; wdata <= {8'h00, cmd};
		@(posedge clk);
		addr <= 4'h2; wdata <= 16'h0000;
		@(posedge clk);
		sel_csr <= 0; we <= 0;
	end
endtask

task dma_csr_rd;
	output [7:0] csr_v;
	begin
		@(posedge clk);
		sel_csr <= 1; addr <= 4'h0; we <= 0; be <= 2'b11;
		@(posedge clk);
		csr_v = rdata[15:8];
		sel_csr <= 0;
	end
endtask

task dma_ptr_wr;
	input [3:0] off;
	input [31:0] v;
	begin
		@(posedge clk);
		sel_ptr <= 1; addr <= off; we <= 1; be <= 2'b11; wdata <= v[31:16];
		@(posedge clk);
		addr <= off + 4'd2; wdata <= v[15:0];
		@(posedge clk);
		sel_ptr <= 0; we <= 0;
	end
endtask

task dma_ini_wr;
	input [31:0] v;
	begin
		@(posedge clk);
		sel_ini <= 1; addr <= 4'h0; we <= 1; be <= 2'b11; wdata <= v[31:16];
		@(posedge clk);
		addr <= 4'h2; wdata <= v[15:0];
		@(posedge clk);
		sel_ini <= 0; we <= 0;
	end
endtask

reg [23:0] prog [0:511];
integer    prog_len;
integer    k;

initial begin
	for (k = 0; k < 16384; k = k + 1) ram[k] = 32'd0;
	for (k = 0; k < 512; k = k + 1)   prog[k[8:0]] = 24'h000000;

	//------------------------------------------------------------------------
	// Assemble DSP56001 Test Firmware (bootstrapped via factory p_rom Mode 1)
	//------------------------------------------------------------------------
	// Vectors
	prog[9'h000] = 24'h0C0040; // JMP $0040 (leave $0002..$003F vectors clear)
	prog[9'h00A] = 24'h205F00; // IRQB ($000A) Fast Interrupt: MOVE (R7)+
	prog[9'h00B] = 24'h000000; // NOP
	prog[9'h00C] = 24'h205A00; // SSI RX ($000C) Fast Interrupt: MOVE (R2)+
	prog[9'h00D] = 24'h08452F; // MOVEP X:$FFEF, X1 (pop RDF)
	prog[9'h00E] = 24'h205B00; // SSI RX Exc ($000E, ROE) Fast: MOVE (R3)+
	prog[9'h00F] = 24'h0AAD0F; // BCLR #15, X:$FFED (mask RIE after ROE observed)
	prog[9'h010] = 24'h205800; // SSI TX ($0010) Fast Interrupt: MOVE (R0)+
	prog[9'h011] = 24'h08CE2F; // MOVEP Y0, X:$FFEF (clear TDE)
	prog[9'h012] = 24'h205900; // SSI TX Exc ($0012, TUE) Fast: MOVE (R1)+
	prog[9'h013] = 24'h0AAD0E; // BCLR #14, X:$FFED (mask TIE after TUE observed)
	prog[9'h01C] = 24'h205D00; // SCI Timer ($001C) Fast Interrupt: MOVE (R5)+
	prog[9'h01D] = 24'h000000; // NOP
	prog[9'h024] = 24'h205E00; // Host Cmd default ($0024, CVR=$12) Fast: MOVE (R6)+
	prog[9'h025] = 24'h000000; // NOP
	prog[9'h028] = 24'h0D0130; // Host Cmd ($0028, CVR=$14) Long: JSR $0130
	prog[9'h029] = 24'h000000; // NOP
	prog[9'h02C] = 24'h000000; // Host Cmd ($002C, CVR=$16) Fast w/ 2-word inst at +1: NOP
	prog[9'h02D] = 24'h47F400; // MOVE #$55AA77, Y1 (2-word instruction spanning $002D..$002E!)
	prog[9'h02E] = 24'h55AA77;
	prog[9'h03E] = 24'h205C00; // ILLEGAL ($003E) Fast Interrupt: MOVE (R4)+
	prog[9'h03F] = 24'h000000; // NOP

	// Helper $0080: recv_x0 (wait HRDF, read X:$FFEB -> X0, RTS)
	prog[9'h120] = 24'h0AA980; // JCLR #0, X:$FFE9, $0120
	prog[9'h121] = 24'h000120;
	prog[9'h122] = 24'h08442B; // MOVEP X:$FFEB, X0
	prog[9'h123] = 24'h00000C; // RTS

	// Helper $0088: send_a1 (wait HTDE, write A1 -> X:$FFEB, RTS)
	prog[9'h128] = 24'h0AA981; // JCLR #1, X:$FFE9, $0128
	prog[9'h129] = 24'h000128;
	prog[9'h12A] = 24'h08CC2B; // MOVEP A1, X:$FFEB
	prog[9'h12B] = 24'h00000C; // RTS

	// Long ISR $0090: increment R6, send R6 to HTX, RTI
	prog[9'h130] = 24'h205E00; // MOVE (R6)+
	prog[9'h131] = 24'h0AA981; // JCLR #1, X:$FFE9, $0131
	prog[9'h132] = 24'h000131;
	prog[9'h133] = 24'h08D62B; // MOVEP R6, X:$FFEB
	prog[9'h134] = 24'h000004; // RTI

	// Main test sequence at $0040
	k = 32'h040;
	prog[k[8:0]] = 24'h340000; k = k + 1; // MOVE #0, R4
	prog[k[8:0]] = 24'h350000; k = k + 1; // MOVE #0, R5
	prog[k[8:0]] = 24'h360000; k = k + 1; // MOVE #0, R6
	prog[k[8:0]] = 24'h370000; k = k + 1; // MOVE #0, R7

	// 1) (-1.0)*(-1.0) = +1.0, limiting, and S0 scale-down
	prog[k[8:0]] = 24'h248000; k = k + 1; // MOVE #$80, X0 (-1.0)
	prog[k[8:0]] = 24'h200080; k = k + 1; // MPY +X0,X0,A  (A = +1.0 = 00:800000:000000)
	prog[k[8:0]] = 24'h0D0128; k = k + 1; // JSR send_a1   -> expect 0x800000
	prog[k[8:0]] = 24'h21C500; k = k + 1; // MOVE A, X1    (limited -> 0x7FFFFF)
	prog[k[8:0]] = 24'h20AC00; k = k + 1; // MOVE X1, A1
	prog[k[8:0]] = 24'h0D0128; k = k + 1; // JSR send_a1   -> expect 0x7FFFFF
	prog[k[8:0]] = 24'h0004F8; k = k + 1; // ORI #$04, MR  (S0 = 1 scale down)
	prog[k[8:0]] = 24'h200080; k = k + 1; // MPY +X0,X0,A
	prog[k[8:0]] = 24'h21C500; k = k + 1; // MOVE A, X1    (scaled down -> 0x400000)
	prog[k[8:0]] = 24'h00FBB8; k = k + 1; // ANDI #$FB, MR (S0 = 0)
	prog[k[8:0]] = 24'h20AC00; k = k + 1; // MOVE X1, A1
	prog[k[8:0]] = 24'h0D0128; k = k + 1; // JSR send_a1   -> expect 0x400000

	// 2) Convergent round-to-even + 24-step DIV
	prog[k[8:0]] = 24'h56F400; k = k + 1; // MOVE #$123450, A
	prog[k[8:0]] = 24'h123450; k = k + 1;
	prog[k[8:0]] = 24'h50F400; k = k + 1; // MOVE #$800000, A0
	prog[k[8:0]] = 24'h800000; k = k + 1;
	prog[k[8:0]] = 24'h200011; k = k + 1; // RND A         -> expect 0x123450 (even)
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h56F400; k = k + 1; // MOVE #$123451, A
	prog[k[8:0]] = 24'h123451; k = k + 1;
	prog[k[8:0]] = 24'h50F400; k = k + 1; // MOVE #$800000, A0
	prog[k[8:0]] = 24'h800000; k = k + 1;
	prog[k[8:0]] = 24'h200011; k = k + 1; // RND A         -> expect 0x123452 (odd->even)
	prog[k[8:0]] = 24'h0D0128; k = k + 1;

	prog[k[8:0]] = 24'h2E2000; k = k + 1; // MOVE #$20, A  (+0.25)
	prog[k[8:0]] = 24'h244000; k = k + 1; // MOVE #$40, X0 (+0.50)
	prog[k[8:0]] = 24'h00FEB9; k = k + 1; // ANDI #$FE, CCR
	prog[k[8:0]] = 24'h0618A0; k = k + 1; // REP #24
	prog[k[8:0]] = 24'h018040; k = k + 1; // DIV X0, A
	prog[k[8:0]] = 24'h210C00; k = k + 1; // MOVE A0, A1   -> expect 0x400000 (+0.50)
	prog[k[8:0]] = 24'h0D0128; k = k + 1;

	// 3) Factory Sine & Mu-law ROMs (OMR.DE=1) + 96 KB Unified/Split Ext SRAM + L: 48-bit
	prog[k[8:0]] = 24'h0004FA; k = k + 1; // ORI #$04, OMR (DE=1)
	prog[k[8:0]] = 24'h5CF000; k = k + 1; // MOVE Y:$0140, A1 (Sine[64] = +1.0)
	prog[k[8:0]] = 24'h000140; k = k + 1;
	prog[k[8:0]] = 24'h0D0128; k = k + 1; // -> expect 0x7FFFFF
	prog[k[8:0]] = 24'h54F000; k = k + 1; // MOVE X:$0100, A1 (Mulaw[0])
	prog[k[8:0]] = 24'h000100; k = k + 1;
	prog[k[8:0]] = 24'h0D0128; k = k + 1; // -> expect 0x7D7C00

	prog[k[8:0]] = 24'h54F400; k = k + 1; // MOVE #$CAFE42, A1
	prog[k[8:0]] = 24'hCAFE42; k = k + 1;
	prog[k[8:0]] = 24'h547000; k = k + 1; // MOVE A1, X:$1234 (unified ext SRAM)
	prog[k[8:0]] = 24'h001234; k = k + 1;
	prog[k[8:0]] = 24'h2C0000; k = k + 1; // MOVE #0, A1
	prog[k[8:0]] = 24'h5CF000; k = k + 1; // MOVE Y:$1234, A1
	prog[k[8:0]] = 24'h001234; k = k + 1;
	prog[k[8:0]] = 24'h0D0128; k = k + 1; // -> expect 0xCAFE42

	prog[k[8:0]] = 24'h54F400; k = k + 1; // MOVE #$112233, A1
	prog[k[8:0]] = 24'h112233; k = k + 1;
	prog[k[8:0]] = 24'h547000; k = k + 1; // MOVE A1, X:$8100 (upper 16K)
	prog[k[8:0]] = 24'h008100; k = k + 1;
	prog[k[8:0]] = 24'h54F400; k = k + 1; // MOVE #$445566, A1
	prog[k[8:0]] = 24'h445566; k = k + 1;
	prog[k[8:0]] = 24'h5C7000; k = k + 1; // MOVE A1, Y:$8100 (lower 16K)
	prog[k[8:0]] = 24'h008100; k = k + 1;
	prog[k[8:0]] = 24'h54F000; k = k + 1; // MOVE X:$8100, A1 -> expect 0x112233
	prog[k[8:0]] = 24'h008100; k = k + 1;
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h07F08C; k = k + 1; // MOVEM P:$4100, A1 -> expect 0x112233 (linear overlap)
	prog[k[8:0]] = 24'h004100; k = k + 1;
	prog[k[8:0]] = 24'h0D0128; k = k + 1;

	prog[k[8:0]] = 24'h45F400; k = k + 1; // MOVE #$ABCDEF, X1
	prog[k[8:0]] = 24'hABCDEF; k = k + 1;
	prog[k[8:0]] = 24'h44F400; k = k + 1; // MOVE #$654321, X0
	prog[k[8:0]] = 24'h654321; k = k + 1;
	prog[k[8:0]] = 24'h427000; k = k + 1; // MOVE X, L:$9000 (dual ext write C_WB2)
	prog[k[8:0]] = 24'h009000; k = k + 1;
	prog[k[8:0]] = 24'h43F000; k = k + 1; // MOVE L:$9000, Y (dual ext read C_MEM2)
	prog[k[8:0]] = 24'h009000; k = k + 1;
	prog[k[8:0]] = 24'h20EC00; k = k + 1; // MOVE Y1, A1 -> expect 0xABCDEF
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h20CC00; k = k + 1; // MOVE Y0, A1 -> expect 0x654321
	prog[k[8:0]] = 24'h0D0128; k = k + 1;

	// 3b) MOVE L: for A, B, AB, BA (saturation limiting + dual accumulator swap)
	prog[k[8:0]] = 24'h248000; k = k + 1; // MOVE #$80, X0 (-1.0)
	prog[k[8:0]] = 24'h200080; k = k + 1; // MPY +X0,X0,A (A = +1.0 = 00:800000:000000)
	prog[k[8:0]] = 24'h481000; k = k + 1; // MOVE A, L:$10 -> X:$10=7FFFFF, Y:$10=FFFFFF (limited!)
	prog[k[8:0]] = 24'h499000; k = k + 1; // MOVE L:$10, B -> B1=7FFFFF, B0=FFFFFF
	prog[k[8:0]] = 24'h21AC00; k = k + 1; // MOVE B1, A1 -> expect 0x7FFFFF
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h212C00; k = k + 1; // MOVE B0, A1 -> expect 0xFFFFFF
	prog[k[8:0]] = 24'h0D0128; k = k + 1;

	prog[k[8:0]] = 24'h56F400; k = k + 1; // MOVE #$13579B, A
	prog[k[8:0]] = 24'h13579B; k = k + 1;
	prog[k[8:0]] = 24'h57F400; k = k + 1; // MOVE #$2468AC, B
	prog[k[8:0]] = 24'h2468AC; k = k + 1;
	prog[k[8:0]] = 24'h4A1100; k = k + 1; // MOVE AB, L:$11 -> X:$11=13579B, Y:$11=2468AC
	prog[k[8:0]] = 24'h4B9100; k = k + 1; // MOVE L:$11, BA -> B=13579B, A=2468AC
	prog[k[8:0]] = 24'h0D0128; k = k + 1; // send A1 -> expect 0x2468AC
	prog[k[8:0]] = 24'h21AC00; k = k + 1; // MOVE B1, A1 -> expect 0x13579B
	prog[k[8:0]] = 24'h0D0128; k = k + 1;

	// 3c) Undefined parallel ALU opcode (0x04) traps to $003E (ILLEGAL -> R4++)
	prog[k[8:0]] = 24'h200004; k = k + 1; // undefined parallel ALU op 0x04 -> $003E
	prog[k[8:0]] = 24'h000000; k = k + 1; // NOP (allow fast vector $003E to run)
	prog[k[8:0]] = 24'h228C00; k = k + 1; // MOVE R4, A1 -> expect 0x000001
	prog[k[8:0]] = 24'h0D0128; k = k + 1;

	// 4) AGU Modulo (M0=4) & Bit-Reversed (M1=0, N1=4)
	prog[k[8:0]] = 24'h0504A0; k = k + 1; // MOVEC #4, M0
	prog[k[8:0]] = 24'h302300; k = k + 1; // MOVE #$23, R0
	prog[k[8:0]] = 24'h000000; k = k + 1; // NOP (AGU delay)
	prog[k[8:0]] = 24'h205800; k = k + 1; // MOVE (R0)+ -> $24
	prog[k[8:0]] = 24'h205800; k = k + 1; // MOVE (R0)+ -> $20 (modulo 5 wrap!)
	prog[k[8:0]] = 24'h205800; k = k + 1; // MOVE (R0)+ -> $21
	prog[k[8:0]] = 24'h220C00; k = k + 1; // MOVE R0, A1 -> expect 0x000021
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h05F420; k = k + 1; // MOVEC #$FFFF, M0
	prog[k[8:0]] = 24'h00FFFF; k = k + 1;

	prog[k[8:0]] = 24'h0500A1; k = k + 1; // MOVEC #0, M1 (bit-reversed)
	prog[k[8:0]] = 24'h390400; k = k + 1; // MOVE #4, N1
	prog[k[8:0]] = 24'h310000; k = k + 1; // MOVE #0, R1
	prog[k[8:0]] = 24'h000000; k = k + 1; // NOP
	prog[k[8:0]] = 24'h204900; k = k + 1; // MOVE (R1)+N1 -> 4
	prog[k[8:0]] = 24'h204900; k = k + 1; // MOVE (R1)+N1 -> 2
	prog[k[8:0]] = 24'h204900; k = k + 1; // MOVE (R1)+N1 -> 6
	prog[k[8:0]] = 24'h222C00; k = k + 1; // MOVE R1, A1 -> expect 0x000006
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h05F421; k = k + 1; // MOVEC #$FFFF, M1
	prog[k[8:0]] = 24'h00FFFF; k = k + 1;

	// 5) Enable Host Command (IPL 3) + SCI (IPL 2) + IRQB (IPL 2, edge) interrupts,
	//    test SCI Timer ($001C -> R5++), then run interactive loop at $0140
	prog[k[8:0]] = 24'h08F4BF; k = k + 1; // MOVEP #$8C30, X:$FFFF (IPR: SCI=2, HI=3, IRQB=2 edge)
	prog[k[8:0]] = 24'h008C30; k = k + 1;
	prog[k[8:0]] = 24'h08F4B2; k = k + 1; // MOVEP #$0000, X:$FFF2 (SCCR: CD=0, SCP=0, internal -> 64 clks)
	prog[k[8:0]] = 24'h000000; k = k + 1;
	prog[k[8:0]] = 24'h08F4B0; k = k + 1; // MOVEP #$2000, X:$FFF0 (SCR: TMIE=1 -> vector $001C)
	prog[k[8:0]] = 24'h002000; k = k + 1;
	prog[k[8:0]] = 24'h08F4A8; k = k + 1; // MOVEP #$0004, X:$FFE8 (HCR: HCIE=1)
	prog[k[8:0]] = 24'h000004; k = k + 1;
	prog[k[8:0]] = 24'h00FCB8; k = k + 1; // ANDI #$FC, MR (I1:I0 = 0)
	prog[k[8:0]] = 24'h0660A0; k = k + 1; // REP #96 (wait >= 1 SCI timer tick)
	prog[k[8:0]] = 24'h000000; k = k + 1; // NOP
	prog[k[8:0]] = 24'h08F4B0; k = k + 1; // MOVEP #$0000, X:$FFF0 (SCR: TMIE=0)
	prog[k[8:0]] = 24'h000000; k = k + 1;
	prog[k[8:0]] = 24'h22AC00; k = k + 1; // MOVE R5, A1 -> expect >= 1
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h0C0140; k = k + 1; // JMP $0140

	// Interactive command loop at $00B0:
	// Reads a count N from HRX; if N == 0x777777, tests Port C TXD + SSI;
	// else if N == 0x666666, sends {R6[7:0], R7[7:0]} counters;
	// else loops N times reading HRX (or generating ramp if top bit set) -> HTX!
	k = 32'h140;
	prog[k[8:0]] = 24'h0D0120; k = k + 1; // $00B0: JSR recv_x0 (command word in X0)
	prog[k[8:0]] = 24'h200041; k = k + 1; // TFR X0, A
	prog[k[8:0]] = 24'h45F400; k = k + 1; // MOVE #$777777, X1
	prog[k[8:0]] = 24'h777777; k = k + 1;
	prog[k[8:0]] = 24'h200065; k = k + 1; // CMP X1, A
	prog[k[8:0]] = 24'h0EA160; k = k + 1; // JEQ $00D0 (TXD + SSI test)
	prog[k[8:0]] = 24'h45F400; k = k + 1; // MOVE #$666666, X1
	prog[k[8:0]] = 24'h666666; k = k + 1;
	prog[k[8:0]] = 24'h200065; k = k + 1; // CMP X1, A
	prog[k[8:0]] = 24'h0EA158; k = k + 1; // JEQ $0158 (report R6 & R7)
	prog[k[8:0]] = 24'h45F400; k = k + 1; // MOVE #$888888, X1
	prog[k[8:0]] = 24'h888888; k = k + 1;
	prog[k[8:0]] = 24'h200065; k = k + 1; // CMP X1, A
	prog[k[8:0]] = 24'h0EA180; k = k + 1; // JEQ $0180 (Wave 5B parity tests)

	// Default command: X0 = count of words to echo (HRX + 0x10 -> HTX) using DO X0, $0156
	prog[k[8:0]] = 24'h45F400; k = k + 1; // MOVE #$000010, X1
	prog[k[8:0]] = 24'h000010; k = k + 1;
	prog[k[8:0]] = 24'h06C400; k = k + 1; // DO X0, $0156
	prog[k[8:0]] = 24'h000156; k = k + 1;
	prog[k[8:0]] = 24'h0D0120; k = k + 1; // $00BE: JSR recv_x0
	prog[k[8:0]] = 24'h200041; k = k + 1; // $00BF: TFR X0, A
	prog[k[8:0]] = 24'h200060; k = k + 1; // $00C0: ADD X1, A
	prog[k[8:0]] = 24'h0D0128; k = k + 1; // $00C1: JSR send_a1
	prog[k[8:0]] = 24'h000000; k = k + 1; // $00C2: NOP (LA of DO loop!)
	prog[k[8:0]] = 24'h0C0140; k = k + 1; // $00C3: JMP $00B0

	// $0158: send R6, R7, and Y1
	k = 32'h158;
	prog[k[8:0]] = 24'h22CC00; k = k + 1; // MOVE R6, A1
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h22EC00; k = k + 1; // MOVE R7, A1
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h20EC00; k = k + 1; // MOVE Y1, A1
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h0C0140; k = k + 1;

	// $00D0: Port C TXD interrupt assertion + SSI 16-bit TX & RX test
	k = 32'h160;
	prog[k[8:0]] = 24'h08F4A1; k = k + 1; // MOVEP #$0002, X:$FFE1 (PCC bit 1)
	prog[k[8:0]] = 24'h000002; k = k + 1;
	prog[k[8:0]] = 24'h08F4A3; k = k + 1; // MOVEP #$0002, X:$FFE3 (PCDDR bit 1)
	prog[k[8:0]] = 24'h000002; k = k + 1;
	prog[k[8:0]] = 24'h08F4A5; k = k + 1; // MOVEP #$0000, X:$FFE5 (PCD bit 1 = 0 -> TXD IRQ!)
	prog[k[8:0]] = 24'h000000; k = k + 1;
	prog[k[8:0]] = 24'h0D0120; k = k + 1; // wait for host ack word before releasing TXD
	prog[k[8:0]] = 24'h08F4A5; k = k + 1; // MOVEP #$0002, X:$FFE5 (PCD bit 1 = 1 -> release TXD)
	prog[k[8:0]] = 24'h000002; k = k + 1;
	prog[k[8:0]] = 24'h08F4AC; k = k + 1; // MOVEP #$4000, X:$FFEC (SSI_CRA: WL=2 -> 16-bit)
	prog[k[8:0]] = 24'h004000; k = k + 1;
	prog[k[8:0]] = 24'h08F4AD; k = k + 1; // MOVEP #$3000, X:$FFED (SSI_CRB: RE=1, TE=1)
	prog[k[8:0]] = 24'h003000; k = k + 1;
	prog[k[8:0]] = 24'h54F400; k = k + 1; // MOVE #$345600, A1
	prog[k[8:0]] = 24'h345600; k = k + 1;
	prog[k[8:0]] = 24'h08CC2F; k = k + 1; // $00DF: MOVEP A1, X:$FFEF (SSI_TX)
	prog[k[8:0]] = 24'h0AAE87; k = k + 1; // $00E0: JCLR #7, X:$FFEE, $00E0 (wait SSI_SR.RDF)
	prog[k[8:0]] = 24'h000170; k = k + 1; // $00E1
	prog[k[8:0]] = 24'h084C2F; k = k + 1; // MOVEP X:$FFEF, A1 (SSI_RX)
	prog[k[8:0]] = 24'h0D0128; k = k + 1; // send SSI_RX to host
	prog[k[8:0]] = 24'h0C0140; k = k + 1;

	// $0180: Wave 5B tests:
	//   (A) 24KB runtime ext SRAM A15=0 8K wrap & A15=1 4K X/Y/P aliasing
	//   (B) Side-effect-free $003E illegal traps (mode-6 PC+1, no Rn post-inc, unmapped opcodes8h)
	//   (C) SSI SCKD=1 internal clock, Network stereo L/R framing, SHFD=1, ROE ($000E) + TUE ($0012) + two-step clear
	k = 32'h180;
	// (A) dsp_ram96=0 (24 KB): X:$1234 aliases X:$3234; X:$8250 == P:$1250; Y:$8250 == P:$0250
	prog[k[8:0]] = 24'h54F400; k = k + 1; // MOVE #$DEAD24, A1
	prog[k[8:0]] = 24'hDEAD24; k = k + 1;
	prog[k[8:0]] = 24'h547000; k = k + 1; // MOVE A1, X:$1234
	prog[k[8:0]] = 24'h001234; k = k + 1;
	prog[k[8:0]] = 24'h54F000; k = k + 1; // MOVE X:$3234, A1 (8K wrap -> $DEAD24)
	prog[k[8:0]] = 24'h003234; k = k + 1;
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h54F400; k = k + 1; // MOVE #$AA2400, A1
	prog[k[8:0]] = 24'hAA2400; k = k + 1;
	prog[k[8:0]] = 24'h547000; k = k + 1; // MOVE A1, X:$8250 (upper 4K -> ext $1250)
	prog[k[8:0]] = 24'h008250; k = k + 1;
	prog[k[8:0]] = 24'h54F400; k = k + 1; // MOVE #$BB2400, A1
	prog[k[8:0]] = 24'hBB2400; k = k + 1;
	prog[k[8:0]] = 24'h5C7000; k = k + 1; // MOVE A1, Y:$8250 (lower 4K -> ext $0250)
	prog[k[8:0]] = 24'h008250; k = k + 1;
	prog[k[8:0]] = 24'h07F08C; k = k + 1; // MOVEM P:$1250, A1 -> expect $AA2400
	prog[k[8:0]] = 24'h001250; k = k + 1;
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h07F08C; k = k + 1; // MOVEM P:$0250, A1 -> expect $BB2400
	prog[k[8:0]] = 24'h000250; k = k + 1;
	prog[k[8:0]] = 24'h0D0128; k = k + 1;

	// (B) Side-effect-free $003E illegal traps: R4=0, R0=$55, R5=$33, X0=$77
	prog[k[8:0]] = 24'h340000; k = k + 1; // MOVE #0, R4
	prog[k[8:0]] = 24'h305500; k = k + 1; // MOVE #$55, R0
	prog[k[8:0]] = 24'h353300; k = k + 1; // MOVE #$33, R5
	prog[k[8:0]] = 24'h247700; k = k + 1; // MOVE #$77, X0
	prog[k[8:0]] = 24'h000000; k = k + 1; // NOP (AGU settle)
	prog[k[8:0]] = 24'h44F008; k = k + 1; // illegal parallel mode-6 + ALU op 0x08 (must NOT skip next word!)
	prog[k[8:0]] = 24'h44D80C; k = k + 1; // illegal parallel (R0)+ + ALU op 0x0C (must NOT inc R0 or clobber X0!)
	prog[k[8:0]] = 24'hC1D815; k = k + 1; // illegal dual PM_8 (R0)+,(R5)+ + ALU op 0x15 (must NOT inc R0 or R5!)
	prog[k[8:0]] = 24'h000009; k = k + 1; // unmapped non-parallel C_OPCODE8H_0 -> $003E
	prog[k[8:0]] = 24'h010000; k = k + 1; // unmapped non-parallel C_UNDEFINED  -> $003E
	prog[k[8:0]] = 24'h000000; k = k + 1; // NOP (allow last fast vector $003E to complete)
	prog[k[8:0]] = 24'h228C00; k = k + 1; // MOVE R4, A1 -> expect 5 ($003E traps)
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h220C00; k = k + 1; // MOVE R0, A1 -> expect $000055
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h22AC00; k = k + 1; // MOVE R5, A1 -> expect $000033
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h208C00; k = k + 1; // MOVE X0, A1 -> expect $770000
	prog[k[8:0]] = 24'h0D0128; k = k + 1;

	// (C1) SSI SCKD=1 internal clock + Network mode stereo L/R framing (CRA=$4100: WL=16b, DC=1, PM=0)
	prog[k[8:0]] = 24'h08F4AD; k = k + 1; // MOVEP #$0000, X:$FFED (disable SSI first)
	prog[k[8:0]] = 24'h000000; k = k + 1;
	prog[k[8:0]] = 24'h08F4AC; k = k + 1; // MOVEP #$4100, X:$FFEC (CRA: WL=2 16b, DC=1 2-slot, PM=0)
	prog[k[8:0]] = 24'h004100; k = k + 1;
	prog[k[8:0]] = 24'h54F400; k = k + 1; // MOVE #$135700, A1 (Left sample)
	prog[k[8:0]] = 24'h135700; k = k + 1;
	prog[k[8:0]] = 24'h08CC2F; k = k + 1; // preload TX before TE=1
	prog[k[8:0]] = 24'h08F4AD; k = k + 1; // MOVEP #$1820, X:$FFED (TE=1, MODE=1 Network, SCKD=1)
	prog[k[8:0]] = 24'h001820; k = k + 1;
	// Wait for TDE=1 (Left shifted out on TFS frame sync), load Right sample $246800, wait TDE=1 again
	prog[k[8:0]] = 24'h0AAE86; k = k + 1; // JCLR #6, X:$FFEE, self
	prog[k[8:0]] = {8'd0, k[15:0] - 16'd1}; k = k + 1;
	prog[k[8:0]] = 24'h54F400; k = k + 1; // MOVE #$246800, A1 (Right sample)
	prog[k[8:0]] = 24'h246800; k = k + 1;
	prog[k[8:0]] = 24'h08CC2F; k = k + 1; // MOVEP A1, X:$FFEF
	prog[k[8:0]] = 24'h0AAE86; k = k + 1; // JCLR #6, X:$FFEE, self (Right shifted out -> ssi_audio_l/r updated!)
	prog[k[8:0]] = {8'd0, k[15:0] - 16'd1}; k = k + 1;
	prog[k[8:0]] = 24'h0D0128; k = k + 1; // notify host stereo frame is latched!

	// (C2) SSI SHFD=1 + WL=0 (8-bit) RX bit-reversal + ROE/TUE vectors ($000E/$0012) + two-step clear
	prog[k[8:0]] = 24'h08F4AD; k = k + 1; // MOVEP #$0000, X:$FFED (reset RE/TE -> clears RDF/ROE)
	prog[k[8:0]] = 24'h000000; k = k + 1;
	prog[k[8:0]] = 24'h08F4AC; k = k + 1; // MOVEP #$0001, X:$FFEC (CRA: WL=0 8b, DC=0, PM=1 -> 32 clks/word)
	prog[k[8:0]] = 24'h000001; k = k + 1;
	prog[k[8:0]] = 24'h08F4AD; k = k + 1; // MOVEP #$2060, X:$FFED (RE=1, MODE=0, SHFD=1, SCKD=1)
	prog[k[8:0]] = 24'h002060; k = k + 1;
	// Let 2 words arrive without reading RX so 1st word is preserved and 2nd sets ROE=1!
	prog[k[8:0]] = 24'h0650A0; k = k + 1; // REP #80 (> 2 words = 64 clks)
	prog[k[8:0]] = 24'h000000; k = k + 1; // NOP
	// Enable SSI IPL=2 in IPR + RIE=1 -> should vector to P:$000E (R3++) because ROE=1!
	prog[k[8:0]] = 24'h320000; k = k + 1; // MOVE #0, R2 ($000C counter)
	prog[k[8:0]] = 24'h330000; k = k + 1; // MOVE #0, R3 ($000E ROE counter)
	prog[k[8:0]] = 24'h310000; k = k + 1; // MOVE #0, R1 ($0012 TUE counter)
	prog[k[8:0]] = 24'h08F4BF; k = k + 1; // MOVEP #$AC30, X:$FFFF (IPR: SSI=2, SCI=2, HI=3, IRQB=2)
	prog[k[8:0]] = 24'h00AC30; k = k + 1;
	prog[k[8:0]] = 24'h08F4AD; k = k + 1; // MOVEP #$A060, X:$FFED (RIE=1, RE=1, SHFD=1, SCKD=1)
	prog[k[8:0]] = 24'h00A060; k = k + 1;
	// Wait until ISR at $000E increments R3 and masks RIE (or stop RE now after 8 clks)
	prog[k[8:0]] = 24'h0608A0; k = k + 1; // REP #8
	prog[k[8:0]] = 24'h000000; k = k + 1; // NOP
	// Note: BCLR #15, X:$FFED is $0AFDAD? Wait: let's read RX without reading SSISR first: ROE must STAY 1!
	prog[k[8:0]] = 24'h084C2F; k = k + 1; // MOVEP X:$FFEF, A1 (read preserved 1st word; SSISR not read yet!)
	prog[k[8:0]] = 24'h0D0128; k = k + 1; // send preserved SHFD=1 8-bit RX word (expect $00005A for audio_in=$5A40)
	prog[k[8:0]] = 24'h084C2E; k = k + 1; // MOVEP X:$FFEE, A1 (1st step of two-step clear: read SSISR while ROE=1!)
	prog[k[8:0]] = 24'h0D0128; k = k + 1; // send SSISR (expect bit 5 ROE == 1!)
	prog[k[8:0]] = 24'h084C2F; k = k + 1; // MOVEP X:$FFEF, A1 (2nd step: read RX -> clears ROE!)
	prog[k[8:0]] = 24'h084C2E; k = k + 1; // MOVEP X:$FFEE, A1 (read SSISR again -> bit 5 ROE == 0!)
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h226C00; k = k + 1; // MOVE R3, A1 -> expect >= 1 ($000E ROE vector fired, not $000C!)
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h224C00; k = k + 1; // MOVE R2, A1 -> expect 0 ($000C did NOT fire while ROE=1!)
	prog[k[8:0]] = 24'h0D0128; k = k + 1;

	// (C3) Test TUE ($0012 -> R1++) + two-step SSISR -> TX clear
	prog[k[8:0]] = 24'h08F4AD; k = k + 1; // MOVEP #$1020, X:$FFED (TE=1, SCKD=1, TIE=0)
	prog[k[8:0]] = 24'h001020; k = k + 1;
	prog[k[8:0]] = 24'h0650A0; k = k + 1; // REP #80 (> 2 words without writing TX -> 1st shifts out, 2nd sets TUE=1!)
	prog[k[8:0]] = 24'h000000; k = k + 1; // NOP
	prog[k[8:0]] = 24'h08F4AD; k = k + 1; // MOVEP #$5020, X:$FFED (TIE=1, TE=1, SCKD=1 -> vectors to $0012 R1++!)
	prog[k[8:0]] = 24'h005020; k = k + 1;
	prog[k[8:0]] = 24'h0608A0; k = k + 1; // REP #8
	prog[k[8:0]] = 24'h000000; k = k + 1; // NOP
	prog[k[8:0]] = 24'h084C2E; k = k + 1; // MOVEP X:$FFEE, A1 (read SSISR while TUE=1 -> arms tue_seen)
	prog[k[8:0]] = 24'h0D0128; k = k + 1; // send SSISR (expect bit 4 TUE == 1)
	prog[k[8:0]] = 24'h08CC2F; k = k + 1; // MOVEP A1, X:$FFEF (write TX -> clears TUE!)
	prog[k[8:0]] = 24'h08F4AD; k = k + 1; // MOVEP #$0000, X:$FFED (disable SSI)
	prog[k[8:0]] = 24'h000000; k = k + 1;
	prog[k[8:0]] = 24'h084C2E; k = k + 1; // MOVEP X:$FFEE, A1 (verify TUE == 0)
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h222C00; k = k + 1; // MOVE R1, A1 -> expect >= 1 ($0012 TUE vector fired!)
	prog[k[8:0]] = 24'h0D0128; k = k + 1;
	prog[k[8:0]] = 24'h0C0140; k = k + 1;
	prog_len = k;

	//------------------------------------------------------------------------
	// Run Simulation & Assertions
	//------------------------------------------------------------------------
	repeat (10) @(posedge clk);
	reset = 0;
	repeat (10) @(posedge clk);

	// 1. Reset state checks
	host_rd8(3'd0, b8); check(b8 == 8'h00, "Reset ICR == 0x00");
	host_rd8(3'd1, b8); check(b8 == 8'h12, "Reset CVR == 0x12");
	host_rd8(3'd2, b8); check(b8 == 8'h06, "Reset ISR == 0x06 (TRDY|TXDE)");
	host_rd8(3'd3, b8); check(b8 == 8'h0F, "Reset IVR == 0x0F");

	// 2. Release SCR2_DSP_RESET in Mode 1 (factory p_rom bootstrap)
	scr2_dsp_mode    = 2'd1;
	scr2_dsp_reset_n = 1'b1;
	repeat (250) @(posedge clk);
	check(dut.per_pbc == 1'b1, "Factory p_rom bootstrap enabled PBC[0]=1");

	// Stream prog[0..prog_len-1] via atomic 32-bit Host Port writes, then set ICR.HF0=1
	for (k = 0; k < prog_len; k = k + 1) begin
		host_tx24_atomic(prog[k[8:0]]);
	end
	// Wait for bootstrap loop to consume last word, then set HF0=1 to exit p_rom early
	repeat (200) @(posedge clk);
	host_wr8(3'd0, 8'h08); // ICR.HF0 = 1 -> p_rom executes ENDDO; MOVEC #2,OMR; ANDI #0,CCR; JMP $0

	// 3. Collect and check all 13 self-test results from the DSP firmware!
	host_rx24_atomic(rxw); check(rxw == 24'h800000, "MPY (-1.0)*(-1.0) raw A1 == 0x800000 (+1.0)");
	host_rx24_atomic(rxw); check(rxw == 24'h7FFFFF, "Accumulator limiting saturates +1.0 -> 0x7FFFFF");
	host_rx24_atomic(rxw); check(rxw == 24'h400000, "S0=1 scale-down shifts +1.0 -> 0x400000 (+0.5)");
	host_rx24_atomic(rxw); check(rxw == 24'h123450, "Convergent RND preserves even midpoint 0x123450");
	host_rx24_atomic(rxw); check(rxw == 24'h123452, "Convergent RND rounds odd midpoint -> 0x123452");
	host_rx24_atomic(rxw); check(rxw == 24'h400000, "REP #24 + DIV computes 0.25 / 0.50 == 0x400000");
	host_rx24_atomic(rxw); check(rxw == 24'h7FFFFF, "Internal Sine Y-ROM[0x140] == 0x7FFFFF");
	host_rx24_atomic(rxw); check(rxw == 24'h7D7C00, "Internal Mu-law X-ROM[0x100] == 0x7D7C00");
	host_rx24_atomic(rxw); check(rxw == 24'hCAFE42, "Unified 96KB external SRAM X:$1234 -> Y:$1234");
	host_rx24_atomic(rxw); check(rxw == 24'h112233, "Split external SRAM X:$8100 isolated from Y:$8100");
	host_rx24_atomic(rxw); check(rxw == 24'h112233, "Linear P:$4100 overlaps upper-half X:$8100");
	host_rx24_atomic(rxw); check(rxw == 24'hABCDEF, "48-bit L:$9000 dual external SRAM X1 -> Y1");
	host_rx24_atomic(rxw); check(rxw == 24'h654321, "48-bit L:$9000 dual external SRAM X0 -> Y0");
	host_rx24_atomic(rxw); check(rxw == 24'h7FFFFF, "MOVE A, L:$10 + MOVE L:$10, B limits X: to 0x7FFFFF");
	host_rx24_atomic(rxw); check(rxw == 24'hFFFFFF, "MOVE A, L:$10 + MOVE L:$10, B saturates Y: to 0xFFFFFF");
	host_rx24_atomic(rxw); check(rxw == 24'h2468AC, "MOVE AB, L:$11 + MOVE L:$11, BA swaps B -> A (0x2468AC)");
	host_rx24_atomic(rxw); check(rxw == 24'h13579B, "MOVE AB, L:$11 + MOVE L:$11, BA swaps A -> B (0x13579B)");
	host_rx24_atomic(rxw); check(rxw == 24'h000001, "Undefined parallel ALU op 0x04 traps to $003E (ILLEGAL)");
	host_rx24_atomic(rxw); check(rxw == 24'h000021, "Modulo M0=4 ring buffer wraps $23+$3 -> $21");
	host_rx24_atomic(rxw); check(rxw == 24'h000006, "Bit-reversed M1=0,N1=4 steps 0->4->2->6");
	host_rx24_atomic(rxw); check(rxw >= 24'h000001, "SCI Timer divider fires vector $001C when SCR.TMIE=1");

	// Clear HF0 and verify HREQ -> INT_DSP_L3 vs INT_DSP_L4 routing
	host_wr8(3'd0, 8'h02); // TREQ=1 in PIO mode (HM=00), TXDE=1 -> HREQ=1!
	repeat (4) @(posedge clk);
	check(int_dsp_l3 && !int_dsp_l4, "SCR2_DSP_INT_EN=0 routes HREQ to INT_DSP_L3");
	scr2_dsp_int_en = 1'b1;
	repeat (2) @(posedge clk);
	check(!int_dsp_l3 && !int_dsp_l4, "SCR2_DSP_INT_EN=1 masks INT_DSP_L4 when BMAP_DSP_HREQ=0");
	bmap_hreq_en = 1'b1;
	repeat (2) @(posedge clk);
	check(!int_dsp_l3 && int_dsp_l4, "BMAP_DSP_HREQ=1 enables INT_DSP_L4");
	host_wr8(3'd0, 8'h00);
	repeat (2) @(posedge clk);
	check(!int_dsp_l4, "Clearing TREQ drops INT_DSP_L4");

	// 4. Test Fast Host Command ($12 -> P:$0024) and Long Host Command ($14 -> P:$0028 + RTI)
	host_wr8(3'd1, 8'h92); // HC=1, HV=0x12 (Fast Interrupt increments R6 -> 1)
	repeat (100) @(posedge clk);
	host_rd8(3'd1, b8);
	check(!b8[7], "Fast Host Command auto-cleared CVR.HC");

	host_wr8(3'd1, 8'h94); // HC=1, HV=0x14 (Long Interrupt JSR $0130 -> increments R6 -> 2, sends R6, RTI)
	host_rx24_atomic(rxw);
	check(rxw == 24'h000002, "Long Host Command JSR+RTI incremented R6 to 2 and returned");

	// Fast Host Command ($16 -> P:$002C) with a 2-word instruction at P:$002D..$002E
	host_wr8(3'd1, 8'h96); // HC=1, HV=0x16 -> NOP at $002C, MOVE #$55AA77, Y1 at $002D..$002E
	repeat (100) @(posedge clk);
	host_rd8(3'd1, b8);
	check(!b8[7], "2-word Fast Interrupt at irq_vec+1 auto-cleared CVR.HC and returned");

	// 5. Test CHANNEL_DSP DMA:
	//    (a) M2DEV 24-bit packed (4 words = 12 bytes) -> DSP DO loop adds 0x10 ->
	//    (b) DEV2M 16-bit MusicKit stereo chained DMA (2x 4 bytes = 8 bytes) + SCR2_DSP_BLK_END -> IRQB!
	host_tx24_atomic(24'h000004); // tell DSP loop to process 4 words
	// Place 4 packed 24-bit words (12 bytes) at 0x0400_0100:
	//   W0 = 0x001100, W1 = 0x002210, W2 = 0x003320, W3 = 0x004430
	ram[14'h0040] = 32'h001100_00;
	ram[14'h0041] = 32'h2210_0033;
	ram[14'h0042] = 32'h20_004430;
	dma_csr_wr(8'h30);                         // RESET | INITBUF
	dma_ini_wr(32'h0400_0100);                 // Next = 0x04000100
	dma_ptr_wr(4'h4, 32'h0400_010C);           // Limit = +12 bytes
	dma_csr_wr(8'h01);                         // SETENABLE (M2DEV)
	host_wr8(3'd0, 8'h22);                     // HM=01 (24-bit DMA), TREQ=1
	repeat (400) @(posedge clk);
	check(int_dsp_dma, "M2DEV 24-bit packed DMA completed 12 bytes and raised INT_DSP_DMA");

	// Now read the 4 processed 16-bit results (0x1110, 0x2220, 0x3330, 0x4440) into two chained 4-byte buffers
	// at 0x0400_0200..0204 and 0x0400_0204..0208 with SCR2_DSP_BLK_END=1 (2 IRQB pulses -> R7 == 2!)
	scr2_dsp_blk_end = 1'b1;
	dma_csr_wr(8'h38);                         // RESET | INITBUF | CLRCOMPLETE
	dma_ini_wr(32'h0400_0200);                 // Next  = 0x04000200
	dma_ptr_wr(4'h4, 32'h0400_0204);           // Limit = 0x04000204 (buf 1: 4 bytes)
	dma_ptr_wr(4'h8, 32'h0400_0204);           // Start = 0x04000204 (buf 2: 4 bytes)
	dma_ptr_wr(4'hC, 32'h0400_0208);           // Stop  = 0x04000208
	dma_csr_wr(8'h07);                         // SETENABLE | SETSUPDATE | DEV2M
	host_wr8(3'd0, 8'h41);                     // HM=10 (16-bit MusicKit mode), RREQ=1
	repeat (600) @(posedge clk);
	dma_csr_rd(csr_b);
	check(ram[14'h0080] == 32'h1110_2220 && ram[14'h0081] == 32'h3330_4440 &&
	      csr_b[3] && !csr_b[0],
	      "DEV2M 16-bit chained DMA wrote exact stereo samples across 2 chained buffers");
	scr2_dsp_blk_end = 1'b0;
	host_wr8(3'd0, 8'h00);                     // back to PIO mode
	dma_csr_wr(8'h38);

	// Check R6 (2), R7 (2 IRQB pulses from 2 DMA block ends), and Y1 (0x55AA77 from 2-word Fast IRQ!)
	host_tx24_atomic(24'h666666);
	host_rx24_atomic(rxw);
	check(rxw == 24'h000002, "R6 == 2 preserved after DMA");
	host_rx24_atomic(rxw);
	check(rxw == 24'h000002, "SCR2_DSP_BLK_END pulsed DSP IRQB Fast Interrupt twice (R7 == 2)");
	host_rx24_atomic(rxw);
	check(rxw == 24'h55AA77, "2-word instruction at irq_vec+1 loaded Y1=0x55AA77 and exited int_in_vec");

	// 6. Test Unpacked 24-bit DEV2M DMA (SCR2_DSP_UNPKD=1 -> {H, M, L, 0x00})
	host_tx24_atomic(24'h000001);
	host_tx24_atomic(24'hA5B6C7);              // DSP adds 0x10 -> 0xA5B6D7
	repeat (150) @(posedge clk);
	ram[14'h0090] = 32'hFFFF_FFFF;
	scr2_dsp_unpkd = 1'b1;
	dma_ini_wr(32'h0400_0240);
	dma_ptr_wr(4'h4, 32'h0400_0244);
	dma_csr_wr(8'h05);                         // SETENABLE | DEV2M
	host_wr8(3'd0, 8'h21);                     // HM=01 (24-bit) + UNPKD -> 4 bytes
	repeat (200) @(posedge clk);
	check(ram[14'h0090] == 32'hA5B6_D700, "Non-Turbo unpacked DEV2M DMA appended TRX0=0x00 pad byte");
	scr2_dsp_unpkd = 1'b0;
	host_wr8(3'd0, 8'h00);
	dma_csr_wr(8'h38);

	// 7. Test Invalid DMA physical address -> BUSEXC | COMPLETE
	dma_ini_wr(32'h3C00_0100);
	dma_ptr_wr(4'h4, 32'h3C00_0104);
	dma_csr_wr(8'h01);
	host_wr8(3'd0, 8'h22);
	repeat (50) @(posedge clk);
	dma_csr_rd(csr_b);
	check(csr_b[4] && csr_b[3] && !csr_b[0], "Invalid DMA pointer reports BUSEXC|COMPLETE and disables channel");
	host_wr8(3'd0, 8'h00);
	dma_csr_wr(8'h38);
	dma_csr_rd(csr_b);
	check(!csr_b[4] && !csr_b[3], "DMA_RESET clears CSR_BUSEXC (bit 4) and CSR_COMPLETE");

	// 8. Test Port C TXD -> INT_DSP_L4 + 44.1 kHz SSI TX & RX
	bmap_hreq_en = 1'b0;
	bmap_txdn_en = 1'b1;
	host_tx24_atomic(24'h777777);
	repeat (150) @(posedge clk);
	check(int_dsp_l4, "Port C PCD[1]=0 with PCC[1]&PCDDR[1]&BMAP_DSP_TXD asserts INT_DSP_L4");
	host_tx24_atomic(24'h000001);              // release TXD and run SSI 16-bit TX/RX
	host_rx24_atomic(rxw);
	repeat (40) @(posedge clk);
	check(!int_dsp_l4, "Port C PCD[1]=1 releases INT_DSP_L4");
	check(rxw == 24'h5A4000, "SSI 16-bit RX shifted audio_in=0x5A40 into upper 16 bits of 24-bit word");
	check(ssi_audio_l == 16'sh3456 && ssi_audio_r == 16'sh3456,
	      "SSI Normal-mode 16-bit TX duplicated 0x3456 across ssi_audio_l and ssi_audio_r");

	// 9. Wave 5B parity tests: runtime 24KB SRAM map, side-effect-free $003E traps,
	//    SCKD=1 Network stereo L/R framing, SHFD=1, ROE ($000E) & TUE ($0012) + two-step clear
	dsp_ram96 = 1'b0;
	audio_in  = 16'hB240; // non-palindromic upper byte 0xB2 (1011_0010) -> bitrev = 0x4D (0100_1101)
	host_tx24_atomic(24'h888888);
	host_rx24_atomic(rxw); check(rxw == 24'hDEAD24, "24KB runtime mode wraps A15=0 X:$3234 -> X:$1234 (8K words)");
	host_rx24_atomic(rxw); check(rxw == 24'hAA2400, "24KB runtime mode maps A15=1 X:$8250 to upper 4K (P:$1250)");
	host_rx24_atomic(rxw); check(rxw == 24'hBB2400, "24KB runtime mode maps A15=1 Y:$8250 to lower 4K (P:$0250)");
	dsp_ram96 = 1'b1;

	host_rx24_atomic(rxw); check(rxw == 24'h000005, "All 5 illegal parallel & non-parallel opcodes trapped to P:$003E");
	host_rx24_atomic(rxw); check(rxw == 24'h000055, "Illegal parallel (R0)+ and PM_8 left R0=0x0055 untouched");
	host_rx24_atomic(rxw); check(rxw == 24'h000033, "Illegal dual PM_8 (R5)+ left R5=0x0033 untouched");
	host_rx24_atomic(rxw); check(rxw == 24'h770000, "Illegal parallel moves left X0=0x770000 untouched");

	host_rx24_atomic(rxw);
	check(ssi_audio_l == 16'sh1357 && ssi_audio_r == 16'sh2468,
	      "SSI SCKD=1 Network mode framed Left=0x1357 and Right=0x2468 onto ssi_audio_l/r");

	host_rx24_atomic(rxw); check(rxw == 24'h00004D, "SSI SHFD=1 + WL=8b bit-reversed 0xB20000 -> 0x00004D and ROE preserved 1st word");
	host_rx24_atomic(rxw); check(rxw[5] == 1'b1,    "Single-step RX read without prior SSISR read kept ROE=1");
	host_rx24_atomic(rxw); check(rxw[5] == 1'b0,    "Two-step SSISR -> RX read cleared ROE=0");
	host_rx24_atomic(rxw); check(rxw >= 24'h000001, "SSI RX overrun vectored to P:$000E (R3 >= 1)");
	host_rx24_atomic(rxw); check(rxw == 24'h000000, "SSI RX overrun did not vector to normal P:$000C");

	host_rx24_atomic(rxw); check(rxw[4] == 1'b1,    "SSI TX underrun set SSISR.TUE=1");
	host_rx24_atomic(rxw); check(rxw[4] == 1'b0,    "Two-step SSISR -> TX write cleared TUE=0");
	host_rx24_atomic(rxw); check(rxw >= 24'h000001, "SSI TX underrun vectored to P:$0012 (R1 >= 1)");

	if (errors == 0) $display("ALL PASS");
	else             $display("%0d FAILURES", errors);
	$finish;
end

endmodule