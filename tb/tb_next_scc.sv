//============================================================================
//  SCC testbench: verifies Z8530H SCC, 0x02018004 clock select, external
//  UART/MIDI serial framing, interrupts/vectors, and ISP CHANNEL_SCC DMA.
//
//  1. Boot ROM POST sequence (ROM offset 0x31fa, init table 0x15344) on
//     Channel A and Channel B + exact 9600-baud character timing check
//  2. Point-high pointer arithmetic (WR12/WR13) and WR9 channel/shared resets
//  3. Clock select 0x02018004 (byte & 32-bit longword IoMem_ReadBytePort
//     accesses, 4 MHz RTxC -> 31,250 baud MIDI timing, bit 7 1->0 reset)
//  4. External full-duplex serial cross-wire (txd_a <-> rxd_b, 4-byte RX FIFO)
//  5. Z8530 interrupts (INT_SCC, RR3 IP_DATASHEET, RR2B status low/high,
//     TxIP clear on data write)
//  6. ISP CHANNEL_SCC DMA: unaligned byte TX DMA + SUPDATE chaining,
//     unaligned byte RX DMA (DMA_DEV2M), and out-of-RAM BUSEXC fault
//============================================================================

`timescale 1ns/1ps

module tb_next_scc;

localparam CLK_HZ = 28000000;

reg clk = 0;
always #5 clk = ~clk;

reg reset = 1;

reg         sel     = 0;
reg         addr2   = 0;
reg         addr1   = 0;
reg         we      = 0;
reg   [1:0] be      = 0;
reg  [15:0] wdata   = 0;
reg         sel_csr = 0;
reg         sel_ptr = 0;
reg         sel_ini = 0;
reg   [3:2] dma_reg = 0;
wire [15:0] rdata;

wire        m_req, m_we;
wire [29:0] m_addr;
wire  [3:0] m_be;
wire [31:0] m_din;
reg  [31:0] m_dout = 0;
reg         m_ack  = 0;
wire        m_err;

wire        int_scc, int_scc_dma;
wire        txd_a, txd_b;
wire        rtsa_n, dtra_n, rtsb_n, dtrb_n;
reg         ext_cross = 0;
wire        rxd_a  = ext_cross ? txd_b  : 1'b1;
wire        rxd_b  = ext_cross ? txd_a  : 1'b1;
wire        ctsa_n = ext_cross ? rtsb_n : 1'b0;
wire        dcda_n = ext_cross ? dtrb_n : 1'b0;
wire        ctsb_n = ext_cross ? rtsa_n : 1'b0;
wire        dcdb_n = ext_cross ? dtra_n : 1'b0;

// Physical RAM aperture model (0x04000000..0x04000FFF)
reg [31:0] ram [0:1023];
wire m_is_ram = (m_addr[29:24] == 6'b000001);
assign m_err  = m_req && !m_is_ram;

always @(posedge clk) begin
	m_ack <= 1'b0;
	if (!reset && m_req && m_is_ram && !m_ack) begin
		m_ack  <= 1'b1;
		m_dout <= ram[m_addr[9:0]];
		if (m_we) begin
			if (m_be[3]) ram[m_addr[9:0]][31:24] <= m_din[31:24];
			if (m_be[2]) ram[m_addr[9:0]][23:16] <= m_din[23:16];
			if (m_be[1]) ram[m_addr[9:0]][15:8]  <= m_din[15:8];
			if (m_be[0]) ram[m_addr[9:0]][7:0]   <= m_din[7:0];
		end
	end
end

next_scc #(.CLK_HZ(CLK_HZ)) dut
(
	.clk(clk), .reset(reset),
	.sel(sel), .addr2(addr2), .addr1(addr1), .we(we), .be(be), .wdata(wdata),
	.sel_csr(sel_csr), .sel_ptr(sel_ptr), .sel_ini(sel_ini), .dma_reg(dma_reg),
	.rdata(rdata),
	.m_req(m_req), .m_we(m_we), .m_addr(m_addr), .m_be(m_be), .m_din(m_din),
	.m_dout(m_dout), .m_ack(m_ack), .m_err(m_err),
	.int_scc(int_scc), .int_scc_dma(int_scc_dma),
	.txd_a(txd_a), .rxd_a(rxd_a),
	.ctsa_n(ctsa_n), .dcda_n(dcda_n), .rtsa_n(rtsa_n), .dtra_n(dtra_n),
	.txd_b(txd_b), .rxd_b(rxd_b),
	.ctsb_n(ctsb_n), .dcdb_n(dcdb_n), .rtsb_n(rtsb_n), .dtrb_n(dtrb_n)
);

// Z8530 byte write: a = 0(ctrlB), 1(ctrlA), 2(dataB), 3(dataA)
task wr8;
	input [1:0] a;
	input [7:0] v;
	begin
		@(posedge clk);
		sel <= 1; addr2 <= 0; addr1 <= a[1]; we <= 1;
		be <= a[0] ? 2'b01 : 2'b10;
		wdata <= a[0] ? {8'h00, v} : {v, 8'h00};
		@(posedge clk);
		sel <= 0; we <= 0;
	end
endtask

task rd8;
	input  [1:0] a;
	output [7:0] v;
	begin
		@(posedge clk);
		sel <= 1; addr2 <= 0; addr1 <= a[1]; we <= 0;
		be <= a[0] ? 2'b01 : 2'b10;
		@(posedge clk);
		v = a[0] ? rdata[7:0] : rdata[15:8];
		sel <= 0;
	end
endtask

task wr_reg;
	input [1:0] ctrl;
	input [7:0] regno;
	input [7:0] val;
	begin
		wr8(ctrl, regno);
		wr8(ctrl, val);
	end
endtask

task rd_reg;
	input  [1:0] ctrl;
	input  [7:0] regno;
	output [7:0] val;
	begin
		wr8(ctrl, regno);
		rd8(ctrl, val);
	end
endtask

// Clock select 0x02018004 byte & 32-bit longword helpers
task wr_clk8;
	input [7:0] v;
	begin
		@(posedge clk);
		sel <= 1; addr2 <= 1; addr1 <= 0; we <= 1; be <= 2'b10;
		wdata <= {v, 8'h00};
		@(posedge clk);
		sel <= 0; addr2 <= 0; we <= 0;
	end
endtask

task wr_clk32;
	input [31:0] v;
	begin
		@(posedge clk);
		sel <= 1; addr2 <= 1; addr1 <= 0; we <= 1; be <= 2'b11;
		wdata <= v[31:16];
		@(posedge clk);
		sel <= 0; we <= 0;
		@(posedge clk);
		sel <= 1; addr2 <= 1; addr1 <= 1; we <= 1; be <= 2'b11;
		wdata <= v[15:0];
		@(posedge clk);
		sel <= 0; addr2 <= 0; addr1 <= 0; we <= 0;
	end
endtask

task rd_clk8;
	output [7:0] v;
	begin
		@(posedge clk);
		sel <= 1; addr2 <= 1; addr1 <= 0; we <= 0; be <= 2'b10;
		@(posedge clk);
		v = rdata[15:8];
		sel <= 0; addr2 <= 0;
	end
endtask

// DMA CSR & pointer helpers (simulating next_system two-half 32-bit beats)
task wr_dma_csr;
	input [31:0] v;
	begin
		@(posedge clk);
		sel_csr <= 1; addr1 <= 0; we <= 1; be <= 2'b11; wdata <= v[31:16];
		@(posedge clk);
		sel_csr <= 0; we <= 0;
		@(posedge clk);
		sel_csr <= 1; addr1 <= 1; we <= 1; be <= 2'b11; wdata <= v[15:0];
		@(posedge clk);
		sel_csr <= 0; addr1 <= 0; we <= 0;
	end
endtask

task rd_dma_csr;
	output [7:0] v;
	begin
		@(posedge clk);
		sel_csr <= 1; addr1 <= 0; we <= 0; be <= 2'b11;
		@(posedge clk);
		v = rdata[15:8];
		sel_csr <= 0;
	end
endtask

task wr_dma_ptr;
	input [1:0]   idx;
	input [31:0] v;
	begin
		@(posedge clk);
		sel_ptr <= 1; dma_reg <= idx; addr1 <= 0; we <= 1; be <= 2'b11; wdata <= v[31:16];
		@(posedge clk);
		sel_ptr <= 0; we <= 0;
		@(posedge clk);
		sel_ptr <= 1; dma_reg <= idx; addr1 <= 1; we <= 1; be <= 2'b11; wdata <= v[15:0];
		@(posedge clk);
		sel_ptr <= 0; addr1 <= 0; we <= 0;
	end
endtask

task rd_dma_ptr;
	input  [1:0]  idx;
	output [31:0] v;
	reg [15:0] hi, lo;
	begin
		@(posedge clk);
		sel_ptr <= 1; dma_reg <= idx; addr1 <= 0; we <= 0; be <= 2'b11;
		@(posedge clk);
		hi = rdata;
		sel_ptr <= 0;
		@(posedge clk);
		sel_ptr <= 1; dma_reg <= idx; addr1 <= 1; we <= 0; be <= 2'b11;
		@(posedge clk);
		lo = rdata;
		sel_ptr <= 0; addr1 <= 0;
		v = {hi, lo};
	end
endtask

// init table from ROM offset 0x15344 (9600 baud, 8N1, x16, local loopback)
reg [7:0] init_tab [0:19];
initial begin
	init_tab[0]=8'h04;  init_tab[1]=8'h44;
	init_tab[2]=8'h0b;  init_tab[3]=8'h50;
	init_tab[4]=8'h0e;  init_tab[5]=8'h10;
	init_tab[6]=8'h0c;  init_tab[7]=8'h0a;
	init_tab[8]=8'h0d;  init_tab[9]=8'h00;
	init_tab[10]=8'h0e; init_tab[11]=8'h11;
	init_tab[12]=8'h0a; init_tab[13]=8'h00;
	init_tab[14]=8'h03; init_tab[15]=8'hc1;
	init_tab[16]=8'h05; init_tab[17]=8'hea;
	init_tab[18]=8'h0f; init_tab[19]=8'h00;
end

integer errors = 0;

task check;
	input cond;
	input [639:0] name;
	begin
		if (cond) $display("PASS: %0s", name);
		else begin $display("FAIL: %0s", name); errors = errors + 1; end
	end
endtask

// ROM loopback pass (on real 68040 each poll iteration is ~18 us = ~500 clks;
// here we pace 16 clks per poll so 5000 polls spans ~3.2 ms > 1.04 ms @ 9600)
task loopback;
	input  [1:0] ctrl;
	input  [1:0] data;
	output integer code;
	output integer elapsed_clks;
	integer n;
	reg [7:0] v;
	begin
		code = 0;
		elapsed_clks = 0;
		n = 0; v = 0;
		while (n <= 4999 && ((v & 8'h04) == 8'h00)) begin
			wr8(ctrl, 8'h00);
			rd8(ctrl, v);
			n = n + 1;
		end
		if ((v & 8'h04) == 8'h00) code = 1;
		else begin
			wr8(data, 8'h40);
			n = 0; v = 0;
			while (n <= 4999 && ((v & 8'h01) == 8'h00)) begin
				repeat (12) @(posedge clk);
				wr8(ctrl, 8'h00);
				rd8(ctrl, v);
				elapsed_clks = elapsed_clks + 16;
				n = n + 1;
			end
			if ((v & 8'h01) == 8'h00) code = 2;
			else begin
				rd8(data, v);
				if (v != 8'h40) code = 3;
			end
		end
	end
endtask

integer i, code_a, code_b, clks_a, clks_b, midi_clks, wait_n;
reg [7:0]  v, v2, csr_v;
reg [31:0] ptr_v;

initial begin
	for (i = 0; i < 1024; i = i + 1) ram[i] = 32'd0;

	repeat (10) @(posedge clk);
	reset = 0;
	repeat (10) @(posedge clk);

	//--------------------------------------------------------------------
	// 1. Boot ROM POST sequence & 9600-baud timing check
	//--------------------------------------------------------------------
	rd8(2'd1, v);
	wr8(2'd1, 8'h09);
	wr8(2'd1, 8'hca);

	for (i = 0; i < 20; i = i + 1) wr8(2'd1, init_tab[i]);
	rd8(2'd0, v);
	for (i = 0; i < 20; i = i + 1) wr8(2'd0, init_tab[i]);
	rd8(2'd1, v);

	loopback(2'd1, 2'd3, code_a, clks_a);
	check(code_a == 0, "channel A loopback (ROM error code 0)");
	// 10 bits @ 9600 baud on 28 MHz = ~29,167 clks
	check(clks_a >= 27000 && clks_a <= 32000, "channel A 9600-baud frame duration (~1.04 ms)");

	loopback(2'd0, 2'd2, code_b, clks_b);
	check(code_b == 0, "channel B loopback (ROM error code 0)");
	check(clks_b >= 27000 && clks_b <= 32000, "channel B 9600-baud frame duration (~1.04 ms)");

	//--------------------------------------------------------------------
	// 2. Point-high pointer & WR9 channel reset
	//--------------------------------------------------------------------
	wr_reg(2'd1, 8'h0c, 8'h5a);
	rd_reg(2'd1, 8'h0c, v);
	check(v == 8'h5a, "WR12 write/readback through point-high pointer");

	wr_reg(2'd1, 8'h09, 8'h80); // reset channel A
	rd8(2'd1, v);
	check((v & 8'h04) != 0, "RR0 TX empty set after channel reset");

	//--------------------------------------------------------------------
	// 3. Clock select 0x02018004 + 31,250-baud MIDI timing + bit-7 reset
	//--------------------------------------------------------------------
	wr_clk32(32'h0000000A); // SCLKA_4_MHZ | SCLKB_4_MHZ via 32-bit port write
	rd_clk8(v);
	check(v == 8'h0A, "clock select 0x02018004 32-bit IoMem_ReadBytePort write/readback");

	// Configure Channel A for MIDI 31,250 baud: 4 MHz RTxC, x16, TC = 2, loopback
	wr_reg(2'd1, 8'h04, 8'h44); // x16, 8N1
	wr_reg(2'd1, 8'h0b, 8'h50); // RX/TX from BRG
	wr_reg(2'd1, 8'h0c, 8'h02); // TC = 2 -> 4e6 / (2*(2+2)*16) = 31,250 baud
	wr_reg(2'd1, 8'h0d, 8'h00);
	wr_reg(2'd1, 8'h0e, 8'h11); // loopback, RTxC source, BRG on
	wr_reg(2'd1, 8'h03, 8'hc1); // RX 8b enable
	wr_reg(2'd1, 8'h05, 8'hea); // TX 8b enable

	wr8(2'd3, 8'h90); // MIDI Note On status byte
	midi_clks = 0; v = 0;
	while (midi_clks < 20000 && ((v & 8'h01) == 8'h00)) begin
		repeat (12) @(posedge clk);
		rd8(2'd1, v);
		midi_clks = midi_clks + 14;
	end
	rd8(2'd3, v2);
	// 10 bits @ 31,250 baud on 28 MHz = 8,960 clks (320 us)
	check((v & 8'h01) != 0 && v2 == 8'h90 && midi_clks >= 8200 && midi_clks <= 9800,
	      "MIDI 31,250-baud byte (0x90) loopback & exact 320 us timing");

	// Bit 7 falling-edge hard reset on 0x02018004, plus 32-bit write with
	// bit 7=1 (0x0000009A while clksel=0x8A) must NOT fire a false reset!
	wr_clk8(8'h8A);
	wr_reg(2'd1, 8'h0c, 8'h33);
	wr_clk32(32'h0000009A);
	rd_clk8(v);
	rd_reg(2'd1, 8'h0c, v2);
	check(v == 8'h9A && v2 == 8'h33,
	      "32-bit write 0x0000009A with clksel[7]=1 updates clksel without false clk_rst");
	wr_clk8(8'h0A); // 1 -> 0 on bit 7 resets SCC (clears WR3/WR5/WR14)
	rd_reg(2'd1, 8'h0f, v);
	check(v == 8'hF8, "clock select bit-7 falling edge triggers SCC hardware reset");

	//--------------------------------------------------------------------
	// 4. External full-duplex cross-wire (txd_a -> rxd_b, 4-byte RX FIFO)
	//    & 5. Z8530 interrupts (INT_SCC, RR3, RR2B status low/high)
	//--------------------------------------------------------------------
	ext_cross = 1;
	// Fast baud for external framing & DMA tests: 10 MHz PCLK, x16, TC = 0 -> 156,250 baud
	wr_clk8(8'h30); // PCLK = 10 MHz

	// Set shared WR2 = 0x70, WR9 = 0x08 (MIE=1, Status Low)
	wr_reg(2'd0, 8'h02, 8'h70); // written via Channel B (SHARED_WR2_WR9_B)
	wr_reg(2'd1, 8'h09, 8'h08);

	// Configure A & B: x16, 8N1, BRG from PCLK (WR14=0x03, loopback OFF!)
	for (i = 0; i < 2; i = i + 1) begin
		wr_reg(i[1:0], 8'h04, 8'h44);
		wr_reg(i[1:0], 8'h0b, 8'h50);
		wr_reg(i[1:0], 8'h0c, 8'h00);
		wr_reg(i[1:0], 8'h0d, 8'h00);
		wr_reg(i[1:0], 8'h0e, 8'h03); // BRG enable + PCLK source, no loopback
		wr_reg(i[1:0], 8'h03, 8'hc1);
		wr_reg(i[1:0], 8'h05, 8'hea);
	end

	// Enable TxIE on A (WR1=0x02) and RxAllIE on B (WR1=0x10)
	wr_reg(2'd1, 8'h01, 8'h02);
	wr_reg(2'd0, 8'h01, 8'h10);

	check(!int_scc, "INT_SCC idle before transmission");

	// Send 0xA5 on Channel A -> triggers TxIP on A when TX FSM grabs it,
	// then arrives on Channel B RX -> triggers RxIP on B!
	wr8(2'd3, 8'hA5);
	wait_n = 0;
	while (wait_n < 500 && !int_scc) begin @(posedge clk); wait_n = wait_n + 1; end
	rd_reg(2'd1, 8'h03, v);  // RR3 on Channel A
	rd_reg(2'd0, 8'h02, v2); // RR2 on Channel B (status low: Ch A TxIP = 100 -> 0x78)
	check(int_scc && v == 8'h10 && v2 == 8'h78,
	      "TxIP raises INT_SCC, RR3=0x10, RR2B=0x78 (Ch A Tx)");

	// Writing a second byte (0x5A) clears Ch A TxIP immediately (IP_DATASHEET)
	wr8(2'd3, 8'h5A);
	@(posedge clk);
	rd_reg(2'd1, 8'h03, v);
	check((v & 8'h10) == 0, "data write clears TxIP (IP_DATASHEET)");

	// Disable Ch A TxIE, switch WR9 to Status High (0x18), wait for both bytes on Ch B RX FIFO
	wr_reg(2'd1, 8'h01, 8'h00);
	wr_reg(2'd1, 8'h09, 8'h18);

	// Wait for 2 bytes to finish arriving on Channel B (~3,600 clks at 156,250 baud)
	repeat (5000) @(posedge clk);
	rd_reg(2'd1, 8'h03, v);  // RR3: Ch B RxIP = 0x04
	rd_reg(2'd0, 8'h02, v2); // RR2B Status High: Ch B RxIP = 010 reversed -> bits [6:4]=010 -> 0x20 | 0x70? wr2[7]=0, 010, wr2[3:0]=0 -> 0x20!
	check(int_scc && v == 8'h04 && v2 == 8'h20,
	      "Ch B RxIP raises INT_SCC, RR3=0x04, RR2B Status High=0x20");

	rd8(2'd2, v);
	rd8(2'd2, v2);
	@(posedge clk);
	check(v == 8'hA5 && v2 == 8'h5A && !int_scc,
	      "external txd_a->rxd_b 2-byte FIFO receive & auto-clear INT_SCC on drain");

	//--------------------------------------------------------------------
	// 6. ISP CHANNEL_SCC DMA: unaligned TX chaining + RX DMA + BUSEXC
	//--------------------------------------------------------------------
	// Prepare 6 bytes in RAM at unaligned offset 0x04000011..0x04000017:
	//   word 0x04 (0x04000010): xx 4E 65 58  ("NeX")
	//   word 0x05 (0x04000014): 54 21 0A xx  ("T!\n")
	ram[4] = 32'hAA4E6558;
	ram[5] = 32'h54210ABB;
	ram[8] = 32'h00000000;
	ram[9] = 32'h00000000;

	// Enable RX DMA on Channel B (WR1 = 0xE0: REQENABLE | REQFUNC | REQRX)?
	// First test TX DMA on Channel A -> buffered into Channel B's 4-byte RX FIFO!
	// Segment 1: 0x04000011..0x04000013 (2 bytes: 'N','e'), chained to
	// Segment 2: 0x04000013..0x04000015 (2 bytes: 'X','T') -> total 4 bytes!
	wr_reg(2'd0, 8'h01, 8'h00); // disable Ch B CPU interrupts
	wr_dma_csr(32'h00100000);   // DMA_RESET
	wr_dma_ptr(2'd0, 32'h04000011); // next
	wr_dma_ptr(2'd1, 32'h04000013); // limit (2 bytes)
	wr_dma_ptr(2'd2, 32'h04000013); // start
	wr_dma_ptr(2'd3, 32'h04000015); // stop  (2 bytes)

	wr_reg(2'd1, 8'h01, 8'hC0); // Ch A WR1 = W/REQ Enable + DMA Function + TX
	wr_dma_csr(32'h00030000);   // SETENABLE | SETSUPDATE (mem -> dev)

	// Wait for segment 1 COMPLETE (int_scc_dma)
	wait_n = 0;
	while (wait_n < 10000 && !int_scc_dma) begin @(posedge clk); wait_n = wait_n + 1; end
	rd_dma_csr(csr_v);
	check(int_scc_dma && (csr_v & 8'h09) == 8'h09,
	      "CHANNEL_SCC TX DMA segment 1 COMPLETE + SUPDATE chained (ENABLE still 1)");

	// Clear COMPLETE and wait for segment 2 COMPLETE
	wr_dma_csr(32'h00080000); // CLRCOMPLETE
	wait_n = 0;
	while (wait_n < 10000 && !int_scc_dma) begin @(posedge clk); wait_n = wait_n + 1; end
	rd_dma_csr(csr_v);
	rd_dma_ptr(2'd0, ptr_v);
	check(int_scc_dma && (csr_v & 8'h09) == 8'h08 && ptr_v == 32'h04000015,
	      "CHANNEL_SCC TX DMA segment 2 COMPLETE at 0x04000015");

	wr_reg(2'd1, 8'h01, 8'h00); // turn off Ch A W/REQ
	// Wait for the final 2 bytes in TX shift/buffer to finish arriving at Ch B RX FIFO
	repeat (6000) @(posedge clk);

	// Now use CHANNEL_SCC RX DMA (DMA_DEV2M = 0x04) on Channel B to drain all
	// 4 received bytes ('N','e','X','T') into unaligned RAM 0x04000021..0x04000025!
	wr_dma_csr(32'h00100000);       // DMA_RESET
	wr_dma_ptr(2'd0, 32'h04000021); // next (unaligned)
	wr_dma_ptr(2'd1, 32'h04000025); // limit (4 bytes)
	wr_reg(2'd0, 8'h01, 8'hE0);     // Ch B WR1 = W/REQ Enable + DMA + RX
	wr_dma_csr(32'h00050000);       // SETENABLE | DEV2M

	wait_n = 0;
	while (wait_n < 2000 && !int_scc_dma) begin @(posedge clk); wait_n = wait_n + 1; end
	check(int_scc_dma && ram[8] == 32'h004E6558 && ram[9] == 32'h54000000,
	      "CHANNEL_SCC RX DMA drained 4 serial bytes ('NeXT') to unaligned RAM");

	// Out-of-RAM BUSEXC check
	wr_reg(2'd0, 8'h01, 8'h00);
	wr_reg(2'd1, 8'h01, 8'hC0);     // Ch A TX DMA request active
	wr_dma_csr(32'h00100000);       // DMA_RESET
	wr_dma_ptr(2'd0, 32'h08000000); // outside 64 MB main RAM aperture
	wr_dma_ptr(2'd1, 32'h08000004);
	wr_dma_csr(32'h00010000);       // SETENABLE
	repeat (20) @(posedge clk);
	rd_dma_csr(csr_v);
	check(int_scc_dma && (csr_v & 8'h19) == 8'h18,
	      "CHANNEL_SCC BUSEXC fault on non-RAM DMA pointer");
	wr_dma_csr(32'h00100000);
	wr_reg(2'd1, 8'h01, 8'h00);

	//--------------------------------------------------------------------
	// 7. RTS/CTS & DTR/DCD modem handshaking (external cross-wire & WR14[4] loopback)
	//--------------------------------------------------------------------
	ext_cross = 1;
	wr_reg(2'd1, 8'h05, 8'h68); // Ch A: DTR=0, RTS=0 -> rtsa_n=1, dtra_n=1 -> Ch B ctsb_n=1, dcdb_n=1
	repeat (8) @(posedge clk);
	rd8(2'd0, v);
	check((v & 8'h28) == 8'h00, "external RTS=0/DTR=0 on Ch A clears CTS/DCD in Ch B RR0");
	wr_reg(2'd0, 8'h0f, 8'h28); // Ch B WR15: CTSIE | DCDIE
	wr8(2'd0, 8'h10);           // Ch B Reset Ext/Status
	wr_reg(2'd0, 8'h01, 8'h01); // Ch B WR1: EXTIE
	wr_reg(2'd1, 8'h09, 8'h08); // MIE=1
	wr_reg(2'd1, 8'h05, 8'hEA); // Ch A: DTR=1, RTS=1 -> asserts Ch B CTS & DCD + raises Ext/Status IRQ!
	repeat (8) @(posedge clk);
	rd8(2'd0, v);
	check(int_scc && (v & 8'h28) == 8'h28,
	      "external RTS=1/DTR=1 on Ch A sets Ch B RR0 CTS|DCD and raises Ext/Status INT_SCC");
	wr8(2'd0, 8'h10);           // Reset Ext/Status
	wr_reg(2'd0, 8'h01, 8'h00);

	// WR14[4] local loopback loops Channel A's own RTS->CTS and DTR->DCD
	wr_reg(2'd0, 8'h05, 8'h68); // keep external Ch B RTS=0/DTR=0 so Ch A external pins are deasserted
	wr_reg(2'd1, 8'h0e, 8'h10); // Ch A local loopback ON
	wr_reg(2'd1, 8'h05, 8'h68); // Ch A RTS=0, DTR=0
	repeat (8) @(posedge clk);
	rd8(2'd1, v);
	wr_reg(2'd1, 8'h05, 8'hEA); // Ch A RTS=1, DTR=1
	repeat (8) @(posedge clk);
	rd8(2'd1, v2);
	check(((v & 8'h28) == 8'h00) && ((v2 & 8'h28) == 8'h28),
	      "WR14[4] local loopback internally loops RTS->CTS and DTR->DCD");

	//--------------------------------------------------------------------
	// 8. External MIDI ESCLK (1.0 MHz x32 on TRxC and 2.0 MHz x64 on RTxC -> 31,250 baud)
	//--------------------------------------------------------------------
	ext_cross = 0;
	wr_clk8(8'h01);             // SCLKA_ESCLK = 1.0 MHz, PCLK = 3.6864 MHz
	wr_reg(2'd1, 8'h04, 8'h84); // x32 clock mode, 8N1 (1.0 MHz / 32 = 31,250 baud)
	wr_reg(2'd1, 8'h0b, 8'h28); // RX & TX clock = TRxC pin (Mac/NeXT external MIDI adapter mode!)
	wr_reg(2'd1, 8'h0e, 8'h10); // local loopback, BRG off
	wr_reg(2'd1, 8'h03, 8'hc1);
	wr_reg(2'd1, 8'h05, 8'hea);
	wr8(2'd3, 8'h91);
	midi_clks = 0; v = 0;
	while (midi_clks < 20000 && ((v & 8'h01) == 8'h00)) begin
		repeat (12) @(posedge clk);
		rd8(2'd1, v);
		midi_clks = midi_clks + 14;
	end
	rd8(2'd3, v2);
	check((v & 8'h01) != 0 && v2 == 8'h91 && midi_clks >= 8200 && midi_clks <= 9800,
	      "1.0 MHz ESCLK TRxC x32 external MIDI mode frames 0x91 at exact 31,250 baud (320 us)");

	wr_clk8(8'h03);             // 2.0 MHz ESCLK
	wr_reg(2'd1, 8'h04, 8'hc4); // x64 clock mode, 8N1 (2.0 MHz / 64 = 31,250 baud)
	wr_reg(2'd1, 8'h0b, 8'h00); // RX & TX clock = RTxC
	wr8(2'd3, 8'h92);
	midi_clks = 0; v = 0;
	while (midi_clks < 20000 && ((v & 8'h01) == 8'h00)) begin
		repeat (12) @(posedge clk);
		rd8(2'd1, v);
		midi_clks = midi_clks + 14;
	end
	rd8(2'd3, v2);
	check((v & 8'h01) != 0 && v2 == 8'h92 && midi_clks >= 8200 && midi_clks <= 9800,
	      "2.0 MHz ESCLK RTxC x64 external MIDI mode frames 0x92 at exact 31,250 baud (320 us)");

	// 9. Z8530 7E1 & 8O1 TX->RX parity generation across odd/even popcounts
	wr_reg(2'd1, 8'h09, 8'hc0); // clean SCC reset after 31.25 kbaud stop bit
	repeat (20) @(posedge clk);
	ext_cross = 1;
	wr_clk8(8'h30);
	wr_reg(2'd1, 8'h01, 8'h00);
	wr_reg(2'd0, 8'h01, 8'h00);
	// Configure A -> B external cross-wire for 7E1 (WR4=0x47: x16, 1 stop, even parity; WR3=0x41 7b RX; WR5=0xAA 7b TX)
	for (i = 0; i < 2; i = i + 1) begin
		wr_reg(i[1:0], 8'h04, 8'h47);
		wr_reg(i[1:0], 8'h0b, 8'h50);
		wr_reg(i[1:0], 8'h0c, 8'h00);
		wr_reg(i[1:0], 8'h0d, 8'h00);
		wr_reg(i[1:0], 8'h0e, 8'h03);
		wr_reg(i[1:0], 8'h03, 8'h41);
		wr_reg(i[1:0], 8'h05, 8'hAA);
		wr8(i[1:0], 8'h30); // Error Reset command
	end
	wr8(2'd3, 8'h41); // 'A' (popcount 2 = even -> parity bit 0; MSB bit 7 ignored in 7-bit mode)
	repeat (40) @(posedge clk); // wait for 1-byte TX holding buffer to move into tx_shift_a
	wr8(2'd3, 8'hC3); // 'C' | 0x80 (7-bit 'C' = 0x43, popcount 3 = odd -> parity bit 1!)
	repeat (6000) @(posedge clk);
	rd_reg(2'd0, 8'h01, v);  // RR1[4] = parity error
	rd8(2'd2, v2);
	check((v & 8'h10) == 8'h00 && v2 == 8'h41,
	      "Z8530 7E1 TX parity: 'A' (0x41) received with zero RR1[4] parity error");
	rd_reg(2'd0, 8'h01, v);
	rd8(2'd2, v2);
	check((v & 8'h10) == 8'h00 && v2 == 8'h43,
	      "Z8530 7E1 TX parity: 'C'|0x80 masks bit 7 and passes even parity");

	// 8O1 (WR4=0x45: x16, 1 stop, odd parity; WR3=0xC1 8b RX; WR5=0xEA 8b TX)
	for (i = 0; i < 2; i = i + 1) begin
		wr_reg(i[1:0], 8'h04, 8'h45);
		wr_reg(i[1:0], 8'h03, 8'hC1);
		wr_reg(i[1:0], 8'h05, 8'hEA);
		wr8(i[1:0], 8'h30);
	end
	wr8(2'd3, 8'h81); // popcount 2 (even -> odd parity bit = 1)
	repeat (40) @(posedge clk);
	wr8(2'd3, 8'h07); // popcount 3 (odd  -> odd parity bit = 0)
	repeat (6000) @(posedge clk);
	rd_reg(2'd0, 8'h01, v); rd8(2'd2, v2);
	check((v & 8'h10) == 8'h00 && v2 == 8'h81,
	      "Z8530 8O1 TX parity: 0x81 (even popcount) passes odd parity check");
	rd_reg(2'd0, 8'h01, v); rd8(2'd2, v2);
	check((v & 8'h10) == 8'h00 && v2 == 8'h07,
	      "Z8530 8O1 TX parity: 0x07 (odd popcount) passes odd parity check");

	// 10. 2.0 MHz ESCLK on TRxC x64 with default 3.6864 MHz PCLK (no Nyquist alias)
	//     and unconditional TxIP latch when WR1[1]=0 at tx_byte_grab
	ext_cross = 0;
	wr_reg(2'd1, 8'h09, 8'hc0);
	repeat (20) @(posedge clk);
	wr_clk8(8'h03);             // 2.0 MHz ESCLK on TRxCA, PCLK = 3.6864 MHz
	wr_reg(2'd1, 8'h04, 8'hc4); // x64 clock mode, 8N1 (2.0 MHz / 64 = 31,250 baud)
	wr_reg(2'd1, 8'h0b, 8'h28); // RX & TX clock = TRxC pin
	wr_reg(2'd1, 8'h0e, 8'h10); // local loopback, BRG off
	wr_reg(2'd1, 8'h03, 8'hc1);
	wr_reg(2'd1, 8'h05, 8'hea);
	wr_reg(2'd1, 8'h01, 8'h00); // TxIE=0 during byte grab
	wr_reg(2'd1, 8'h09, 8'h08); // MIE=1
	rd8(2'd1, v);
	check((v & 8'h40) != 8'h00, "Z8530 RR0[6] Tx Underrun/EOM set to 1 in async mode");
	wr8(2'd3, 8'h93);
	midi_clks = 0; v = 0;
	while (midi_clks < 20000 && ((v & 8'h01) == 8'h00)) begin
		repeat (12) @(posedge clk);
		rd8(2'd1, v);
		midi_clks = midi_clks + 14;
	end
	rd8(2'd3, v2);
	check((v & 8'h01) != 0 && v2 == 8'h93 && midi_clks >= 8200 && midi_clks <= 9800,
	      "2.0 MHz ESCLK TRxC x64 external MIDI mode frames 0x93 at exact 31,250 baud");
	check(!int_scc, "TxIP stays masked while WR1[1]=0");
	wr_reg(2'd1, 8'h01, 8'h02); // enable TxIE after tx_byte_grab already occurred
	repeat (4) @(posedge clk);
	rd_reg(2'd1, 8'h03, v);
	check(int_scc && (v & 8'h10) != 8'h00,
	      "enabling WR1[1] exposes TxIP latched during earlier unenabled tx_byte_grab");
	wr8(2'd1, 8'h28);           // Reset Tx Int Pending

	// CHANNEL_SCC DMA_INITBUF & stopped SETSUPDATE|CLRCOMPLETE race checks
	wr_dma_csr(32'h00100000);
	wr_dma_ptr(2'd0, 32'h3C000000);
	wr_dma_ptr(2'd1, 32'h3C000004);
	wr_reg(2'd1, 8'h01, 8'hC0);
	wr_dma_csr(32'h00010000);
	repeat (30) @(posedge clk);
	wr_dma_csr(32'h00200000);   // DMA_INITBUF must not clear COMPLETE
	wr_dma_csr(32'h000A0000);   // SETSUPDATE|CLRCOMPLETE on stopped channel must retain COMPLETE
	rd_dma_csr(csr_v);
	check(int_scc_dma && (csr_v & 8'h0B) == 8'h0A,
	      "CHANNEL_SCC INITBUF & stopped SETSUPDATE|CLRCOMPLETE preserve CSR_COMPLETE");
	wr_reg(2'd1, 8'h01, 8'h00);
	wr_dma_csr(32'h00100000);

	// 11. Wave 5D SCC parity:
	//   (a) 0x02018004..7 byte replication & 10 MHz RTxC mode 1
	//   (b) BRG Zero-Count (RR0[1] + WR15[1] Ext/Status IRQ)
	//   (c) Special Receive Condition IRQ (WR1[4:3]=11, RR2B vector 111) + sticky RR1
	//   (d) 64-byte M10K RX FIFO + WR3[5] /RTS watermark (>=48 deassert, <=16 release)
	wr_clk8(8'h05); // RTxCA = mode 1 (10 MHz), RTxCB = mode 1 (10 MHz)
	@(posedge clk);
	sel <= 1; addr2 <= 1; addr1 <= 1; we <= 0; be <= 2'b11;
	@(posedge clk);
	check(rdata == 16'h0505, "0x02018004..7 replicates clksel across all 4 byte lanes");
	sel <= 0; addr2 <= 0; addr1 <= 0;

	// (b) BRG Zero-Count on 10 MHz RTxCA: WR14[1]=0 (RTxC), WR14[0]=1, TC=1, WR15[1]=1, WR1[0]=1, MIE=1
	wr_reg(2'd1, 8'h09, 8'hC0);
	repeat (4) @(posedge clk);
	wr_reg(2'd1, 8'h0C, 8'h01);
	wr_reg(2'd1, 8'h0D, 8'h00);
	wr_reg(2'd1, 8'h0F, 8'h02); // ZC IE = 1
	wr_reg(2'd1, 8'h01, 8'h01); // Ext/Status IE = 1
	wr_reg(2'd1, 8'h09, 8'h08); // MIE = 1
	wr_reg(2'd1, 8'h0E, 8'h01); // BRG on, source = RTxC (10 MHz)
	repeat (40) @(posedge clk);
	rd8(2'd1, v);
	check(int_scc && (v & 8'h02) != 8'h00, "10 MHz RTxC BRG Zero-Count latches RR0[1] and raises Ext/Status INT_SCC");
	wr_reg(2'd1, 8'h0F, 8'h00);
	wr8(2'd1, 8'h10);           // Reset Ext/Status Interrupts

	// (c) Special RX Condition IRQ (WR1[4:3]=11 + WR1[2]=1 parity special) + sticky RR1[4]
	//     Ch A transmits 8E1 (even parity) -> Ch B expects 8O1 (odd parity) -> parity error!
	ext_cross = 1;
	wr_clk8(8'h30);             // PCLK = 10 MHz
	wr_reg(2'd1, 8'h09, 8'hC0);
	repeat (4) @(posedge clk);
	wr_reg(2'd1, 8'h04, 8'h47); // Ch A: x16, 1 stop, EVEN parity enabled
	wr_reg(2'd1, 8'h0B, 8'h50);
	wr_reg(2'd1, 8'h0C, 8'h00);
	wr_reg(2'd1, 8'h0D, 8'h00);
	wr_reg(2'd1, 8'h0E, 8'h03);
	wr_reg(2'd1, 8'h05, 8'hEA);

	wr_reg(2'd0, 8'h04, 8'h45); // Ch B: x16, 1 stop, ODD parity enabled
	wr_reg(2'd0, 8'h0B, 8'h50);
	wr_reg(2'd0, 8'h0C, 8'h00);
	wr_reg(2'd0, 8'h0D, 8'h00);
	wr_reg(2'd0, 8'h0E, 8'h03);
	wr_reg(2'd0, 8'h03, 8'hC1);
	wr_reg(2'd0, 8'h01, 8'h1C); // WR1[4:3]=11 (Special RX only), WR1[2]=1 (Parity is Special)
	wr_reg(2'd1, 8'h02, 8'h40); // base vector 0x40
	wr_reg(2'd1, 8'h09, 8'h08); // MIE=1, status low

	wr8(2'd3, 8'h55);           // send 0x55 with EVEN parity -> Ch B sees ODD parity error!
	repeat (2500) @(posedge clk);
	rd_reg(2'd0, 8'h02, v);     // RR2B status low: Ch B Special RX = 3'b011 -> 0x46
	rd_reg(2'd0, 8'h01, v2);    // RR1B bit 4 = parity error
	check(int_scc && v == 8'h46 && (v2 & 8'h10) != 8'h00,
	      "Special RX Condition (WR1=0x1C) raises INT_SCC with RR2B=0x46 and RR1[4]=1");
	rd8(2'd2, v);               // drain byte
	// Switch Ch A to ODD parity and send clean byte: sticky RR1[4] must remain 1 until WR0 Error Reset!
	wr_reg(2'd1, 8'h04, 8'h45);
	wr8(2'd3, 8'h33);
	repeat (2500) @(posedge clk);
	rd8(2'd2, v);
	rd_reg(2'd0, 8'h01, v2);
	check((v2 & 8'h10) != 8'h00, "RR1[4] parity error remains sticky across subsequent clean character");
	wr8(2'd0, 8'h30);           // WR0 Error Reset (3'b110)
	rd_reg(2'd0, 8'h01, v2);
	check((v2 & 8'h10) == 8'h00 && !int_scc, "WR0 Error Reset clears sticky RR1[4] and releases Special RX INT_SCC");

	// (d) 64-byte M10K RX FIFO + WR3[5] Auto-Enable /RTS watermark (>=48 deassert, <=16 release)
	wr_reg(2'd1, 8'h04, 8'h44); // 8N1
	wr_reg(2'd0, 8'h04, 8'h44);
	wr_reg(2'd0, 8'h01, 8'h00);
	wr_reg(2'd0, 8'h03, 8'hE1); // RX 8b + Auto Enables (WR3[5]=1) + Rx Enable
	wr_reg(2'd0, 8'h05, 8'hE2); // RTS=1 -> rtsb_n starts active-low (0)
	repeat (4) @(posedge clk);
	check(rtsb_n == 1'b0, "Auto-Enable /RTS asserted (0) while 64B RX FIFO is below high-water mark");
	begin : fifo64_blk
		integer bi;
		for (bi = 0; bi < 50; bi = bi + 1) begin
			wr8(2'd3, bi[7:0]);
			repeat (2000) @(posedge clk);
		end
		check(rtsb_n == 1'b1, "64B RX FIFO >= 48 bytes auto-deasserts /RTS (1) for hardware flow control");
		for (bi = 0; bi < 34; bi = bi + 1) begin
			rd8(2'd2, v);
			if (v != bi[7:0]) errors = errors + 1;
		end
		repeat (4) @(posedge clk);
		check(rtsb_n == 1'b0, "Draining 64B RX FIFO to <= 16 bytes re-asserts /RTS (0) with zero data loss");
		for (bi = 34; bi < 50; bi = bi + 1) rd8(2'd2, v);
	end

	if (errors == 0) $display("ALL PASS");
	else             $display("%0d FAILURES", errors);
	$finish;
end

endmodule
