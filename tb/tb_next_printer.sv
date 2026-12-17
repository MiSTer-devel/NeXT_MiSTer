//============================================================================
//  Printer testbench: exercises both disconnected ("Off") probe timeout and
//  online virtual Canon SX / NeXT 400/300 DPI Laser Printer ("COPY. NeXT 1987"
//  boot sequence, $C4 GPO odd-parity serial status for Letter & A4, $C5/$04
//  GPI mask/request, LP_TX_LOOP loopback, paced raster DMA, SUPDATE chaining,
//  LP_CMD_UNDERRUN INT_PRINTER, and BUSEXC error handling).
//============================================================================

`timescale 1ns/1ps

module tb_next_printer;

reg clk = 0;
always #5 clk = ~clk;

reg reset = 1;

reg         sel_lp = 0, sel_csr = 0, sel_ptr = 0, sel_ini = 0;
reg  [15:0] addr = 0;
reg         we = 0;
reg   [1:0] be = 0;
reg  [15:0] wdata = 0;
wire [15:0] rdata;

reg         printer_en = 0;
reg         paper_a4   = 0;

wire        m_req, m_we, m_ack;
wire [29:0] m_addr;
wire  [3:0] m_be;
wire [31:0] m_din;
reg  [31:0] m_dout;
wire        m_addr_valid = (m_addr[29:24] == 6'd1);   // 0x04000000..0x07ffffff
wire        m_err = m_req && !m_addr_valid;
integer     m_err_count = 0;

wire        int_printer, int_printer_dma;

next_printer #(.CLK_HZ(1000000), .WORD_CLKS(4), .UNDR_CLKS(32)) dut
(
	.clk(clk), .reset(reset),
	.sel_lp(sel_lp), .sel_csr(sel_csr), .sel_ptr(sel_ptr), .sel_ini(sel_ini),
	.addr(addr), .we(we), .be(be), .wdata(wdata), .rdata(rdata),
	.printer_en(printer_en), .paper_a4(paper_a4),
	.m_req(m_req), .m_we(m_we), .m_addr(m_addr), .m_be(m_be),
	.m_din(m_din), .m_dout(m_dout), .m_ack(m_ack), .m_err(m_err),
	.int_printer(int_printer), .int_printer_dma(int_printer_dma)
);

// RAM model: acknowledge reads with a value, count the raster words read
reg ack_r;
integer reads = 0;
assign m_ack = ack_r;
always @(posedge clk) begin
	if (m_err) m_err_count <= m_err_count + 1;
	if (reset) ack_r <= 0;
	else if (!m_req || !m_addr_valid) ack_r <= 0;
	else if (!ack_r) begin
		m_dout <= 32'hA5A5F00F;
		ack_r <= 1;
		reads <= reads + 1;
	end
	else ack_r <= 0;
end

task lp_wr16;
	input       hi;            // 1 = bytes 0/1 (addr[1]=0), 0 = bytes 2/3
	input [7:0] b_hi, b_lo;
	begin
		@(posedge clk);
		sel_lp <= 1; we <= 1; addr <= hi ? 16'h0 : 16'h2;
		be <= 2'b11; wdata <= {b_hi, b_lo};
		@(posedge clk);
		sel_lp <= 0; we <= 0;
	end
endtask

task lp_write;
	input [15:0] a;
	input [1:0] lanes;
	input [15:0] data;
	begin
		@(posedge clk);
		sel_lp <= 1; we <= 1; addr <= a;
		be <= lanes; wdata <= data;
		@(posedge clk);
		sel_lp <= 0; we <= 0;
		#1;
	end
endtask

task lp_read;
	input [15:0] a;
	output [15:0] data;
	begin
		@(posedge clk);
		sel_lp <= 1; we <= 0; addr <= a; be <= 2'b11;
		@(posedge clk);
		data = rdata;
		sel_lp <= 0;
		#1;
	end
endtask

task lp_rd16;
	input       hi;
	output [15:0] v;
	begin
		@(posedge clk);
		sel_lp <= 1; we <= 0; addr <= hi ? 16'h0 : 16'h2; be <= 2'b11;
		@(posedge clk);
		v = rdata;
		sel_lp <= 0;
		#1;
	end
endtask

task lp_cmd32;
	input  [7:0] cmd;
	input [31:0] d32;
	begin
		lp_write(16'hF002, 2'b01, {8'h00, cmd});
		lp_write(16'hF004, 2'b11, d32[31:16]);
		lp_write(16'hF006, 2'b11, d32[15:0]);
	end
endtask

task lp_data_rd32;
	output [31:0] d32;
	reg [15:0] hi16, lo16;
	begin
		lp_read(16'hF004, hi16);
		lp_read(16'hF006, lo16);
		d32 = {hi16, lo16};
	end
endtask

// Bit-bang an 8-bit Canon SX serial command via $C4 GPO and clock out 8 status bits
task lp_query_serial;
	input  [7:0] scmd;
	output [7:0] sresp;
	integer bit_i;
	reg [7:0] gpo_b;
	reg [31:0] gpi_w;
	begin
		sresp = 8'd0;
		// Assert GPO_BUSY (0x01) with CLOCK=0
		gpo_b = 8'h01;
		lp_cmd32(8'hC4, {~gpo_b, 24'hFF_FFFF});
		for (bit_i = 7; bit_i >= 0; bit_i = bit_i - 1) begin
			gpo_b = 8'h01 | (scmd[bit_i] ? 8'h02 : 8'h00);
			lp_cmd32(8'hC4, {~gpo_b, 24'hFF_FFFF});
			gpo_b = gpo_b | 8'h04; // rising GPO_CLOCK shifts CMD_BIT
			lp_cmd32(8'hC4, {~gpo_b, 24'hFF_FFFF});
			gpo_b = gpo_b & ~8'h04;
			lp_cmd32(8'hC4, {~gpo_b, 24'hFF_FFFF});
		end
		// Drop GPO_BUSY -> printer latches command and raises GPI_BUSY
		lp_cmd32(8'hC4, {~8'h00, 24'hFF_FFFF});
		lp_cmd32(8'h04, 32'd0); // GPI_REQ
		lp_data_rd32(gpi_w);
		if (((~gpi_w[31:24]) & 8'h02) == 8'd0)
			$display("WARN: GPI_BUSY not set before status shift");
		// Clock 8 response bits out on rising GPO_CLOCK
		for (bit_i = 7; bit_i >= 0; bit_i = bit_i - 1) begin
			lp_cmd32(8'hC4, {~8'h04, 24'hFF_FFFF}); // CLOCK=1
			lp_cmd32(8'h04, 32'd0);                 // GPI_REQ
			lp_data_rd32(gpi_w);
			sresp[bit_i] = (~gpi_w[24]);            // GPI_STAT_BIT (active-low bit 24)
			lp_cmd32(8'hC4, {~8'h00, 24'hFF_FFFF}); // CLOCK=0
		end
	end
endtask

task ptr_wr32;
	input [3:0] a;
	input [31:0] v;
	begin
		@(posedge clk);
		sel_ptr <= 1; addr <= {12'd0, a}; we <= 1; be <= 2'b11; wdata <= v[31:16];
		@(posedge clk);
		addr <= {12'd0, a + 4'd2}; wdata <= v[15:0];
		@(posedge clk);
		sel_ptr <= 0; we <= 0;
	end
endtask

task csr_cmd;
	input [7:0] v;
	begin
		@(posedge clk);
		sel_csr <= 1; addr <= 16'h0; we <= 1; be <= 2'b11; wdata <= {8'h00, v};
		@(posedge clk);
		addr <= 16'h2; wdata <= 16'h0000;
		@(posedge clk);
		sel_csr <= 0; we <= 0;
	end
endtask

integer errors = 0;
task check;
	input cond;
	input [639:0] name;
	begin
		if (cond) $display("PASS: %0s", name);
		else begin $display("FAIL: %0s", name); errors = errors + 1; end
	end
endtask

reg [15:0] v;
reg [31:0] d32;
reg  [7:0] st8;
integer offset;

initial begin
	repeat (10) @(posedge clk);
	reset = 0;
	repeat (10) @(posedge clk);

	//------------------------------------------------------------------------
	// 1. Disconnected ("Off") mode: probe times out cleanly without INT_PRINTER
	//------------------------------------------------------------------------
	printer_en = 1'b0;
	lp_rd16(1'b1, v); check(v == 0, "LP CSR: power and DMA disabled on reset");
	lp_rd16(1'b0, v); check(v == 0, "LP CSR: interface disabled on reset");

	lp_write(16'hF002, 2'b10, 16'h0200); // LP_TX_EN
	lp_write(16'hF000, 2'b01, 16'h0080); // LP_ON
	lp_write(16'hF002, 2'b01, 16'h00FF); // tx_cmd = $FF (rx_cmd remains $00)
	lp_write(16'hF004, 2'b11, 16'hFFFF);
	lp_write(16'hF006, 2'b11, 16'hFFFF);
	lp_rd16(1'b1, v);
	check(v == 16'h0080, "disconnected printer reset preserves LP_ON without LP_DATA");
	lp_rd16(1'b0, v);
	check((v & 16'h0800) == 0 && v == 16'h0200,
	      "disconnected printer leaves rx_cmd=0x00 and polling bits clear");

	for (offset = 8; offset < 16; offset = offset + 2) begin
		lp_write(16'hF000 + 16'(offset), 2'b10, 16'hA500);
		lp_write(16'hF000 + 16'(offset), 2'b01, 16'h005A);
		lp_read(16'hF000 + 16'(offset), v);
		check(v == 0, "unused F008..F00F window reads zero");
	end

	lp_write(16'hF000, 2'b01, 16'h00FF);
	lp_write(16'hF002, 2'b10, 16'hFF00);
	lp_rd16(1'b1, v); check(v == 16'h00C0, "status bits cannot be manufactured by CSR1 writes");
	lp_rd16(1'b0, v); check(v == 16'h0300, "TX status bits cannot be manufactured by CSR2 writes");
	lp_write(16'hF000, 2'b01, 16'h0000);
	lp_write(16'hF002, 2'b10, 16'h0000);
	check(!int_printer, "disconnected printer keeps INT_PRINTER clear");

	//------------------------------------------------------------------------
	// 2. LP_TX_LOOP loopback test ($C4 GPI loopback -> rx_cmd, lp_data, INT_PRINTER)
	//------------------------------------------------------------------------
	lp_write(16'hF002, 2'b10, 16'h0300); // LP_TX_EN | LP_TX_LOOP
	lp_cmd32(8'hC4, 32'hCAFE_BABE);
	check(int_printer, "LP_TX_LOOP raises INT_PRINTER on looped GPI packet");
	lp_rd16(1'b0, v); check(v[7:0] == 8'hC4, "LP_TX_LOOP sets rx_cmd == 0xC4");
	lp_data_rd32(d32);
	check(d32 == 32'hCAFE_BABE && !int_printer,
	      "32-bit LP_DATA read returns looped 0xCAFEBABE and releases INT_PRINTER");
	lp_write(16'hF002, 2'b10, 16'h0000); // disable interface -> clears state

	//------------------------------------------------------------------------
	// 3. Online virtual printer: "COPY. NeXT 1987" 4-word $E7 boot sequence
	//------------------------------------------------------------------------
	printer_en = 1'b1;
	paper_a4   = 1'b0; // US Letter
	lp_write(16'hF002, 2'b10, 16'h0200); // LP_TX_EN
	lp_write(16'hF000, 2'b01, 16'h0080); // LP_ON -> triggers 4-word boot sequence!
	check(int_printer, "LP_ON + LP_TX_EN asserts INT_PRINTER for boot word 0");
	lp_rd16(1'b0, v); check(v[7:0] == 8'hE7, "Boot handshake sets rx_cmd == 0xE7 (LP_CMD_COPY)");
	lp_data_rd32(d32); check(d32 == 32'h0043_4F50 && int_printer, "Boot word 0 == '\\0COP'");
	lp_data_rd32(d32); check(d32 == 32'h522E_204E && int_printer, "Boot word 1 == 'R. N'");
	lp_data_rd32(d32); check(d32 == 32'h6558_5420 && int_printer, "Boot word 2 == 'eXT '");
	lp_data_rd32(d32); check(d32 == 32'h3139_3837 && !int_printer, "Boot word 3 == '1987' and clears INT_PRINTER");

	//------------------------------------------------------------------------
	// 4. $FF Reset, $04 GPI_REQ, & $C4 GPO odd-parity Canon SX status (Letter vs A4)
	//------------------------------------------------------------------------
	lp_cmd32(8'hFF, 32'hFFFF_FFFF);      // LP_CMD_RESET preserves GPI_PWR_RDY|GPI_RDY ($18)
	lp_cmd32(8'h04, 32'd0);              // LP_CMD_GPI_REQ
	lp_data_rd32(d32);
	check((~d32[31:24] & 8'h1F) == 8'h18, "GPI_REQ reports PWR_RDY|RDY (0x18) after LP_CMD_RESET");

	lp_query_serial(8'h01, st8);         // CMD_STATUS0 -> 0x00 | odd parity = 0x01
	check(st8 == 8'h01, "Canon SX CMD_STATUS0 returns 0x01 (Ready + odd parity)");
	lp_query_serial(8'h0B, st8);         // CMD_STATUS5 (Letter) -> 0x08 | odd parity 0 = 0x08
	check(st8 == 8'h08, "Canon SX CMD_STATUS5 (Letter) returns 0x08 (STAT5_LETTER + odd parity)");
	paper_a4 = 1'b1;
	lp_query_serial(8'h0B, st8);         // CMD_STATUS5 (A4) -> 0x02 | odd parity 0 = 0x02
	check(st8 == 8'h02, "Canon SX CMD_STATUS5 (A4) returns 0x02 (STAT5_A4 + odd parity)");

	// $C5 GPI_MASK triggers async $C4 GPI interrupt when GPO_ENABLE raises GPI_VSREQ
	lp_cmd32(8'hC5, {~8'h04, 24'hFF_FFFF}); // unmask GPI_VSREQ (0x04)
	lp_cmd32(8'hC4, {~8'h10, 24'hFF_FFFF}); // GPO_ENABLE -> sets GPI_VSREQ -> fires $C4 GPI!
	check(int_printer, "Masked GPI_VSREQ transition raises INT_PRINTER");
	lp_data_rd32(d32);
	check((~d32[31:24] & 8'h04) == 8'h04 && !int_printer, "Async GPI packet reports GPI_VSREQ=1");
	lp_cmd32(8'hC5, 32'hFFFF_FFFF);         // mask = 0

	//------------------------------------------------------------------------
	// 5. Paced raster DMA ($0F start transfer), SUPDATE chaining, Underrun, & BUSEXC
	//------------------------------------------------------------------------
	reads = 0;
	ptr_wr32(4'h0, 32'h04002000);      // next
	ptr_wr32(4'h4, 32'h04002100);      // limit (64 words = 256 bytes)
	csr_cmd(8'h01);                    // SETENABLE
	lp_write(16'hF000, 2'b10, 16'h8000); // LP_DMA_OUT_EN
	lp_cmd32(8'hC2, 32'h0020_0000);    // LP_CMD_MARGINS
	lp_cmd32(8'h0F, 32'd0);            // LP_CMD_NODATA | LP_CMD_DATA_EN -> start paced raster!

	repeat (600) @(posedge clk);
	check(reads == 64, "paced printer DMA reads all 64 raster words from memory");
	check(int_printer_dma, "channel complete raises INT_PRINTER_DMA");
	check(dut.d_next == 32'h04002100, "next advanced to the limit");
	check(!dut.d_csr[0], "channel disabled at completion");

	// Because xfer_en remained active after DMA drained, UNDR_CLKS fires LP_CMD_UNDERRUN ($0F)!
	check(int_printer, "DMA buffer drain without disabling xfer_en fires LP_CMD_UNDERRUN INT_PRINTER");
	lp_rd16(1'b0, v); check(v[7:0] == 8'h0F, "Underrun sets rx_cmd == 0x0F (LP_CMD_UNDERRUN)");
	lp_rd16(1'b1, v); check(v[13] == 1'b1,   "Underrun sets LP_CSR0.DMA_OUT_UNDR");
	lp_write(16'hF000, 2'b10, 16'hA000);     // keep DMA_OUT_EN + W1C DMA_OUT_UNDR
	check(!int_printer, "W1C LP_DMA_OUT_UNDR releases INT_PRINTER");

	csr_cmd(8'h08);                    // CLRCOMPLETE
	repeat (2) @(posedge clk);
	check(!int_printer_dma, "CLRCOMPLETE releases the channel interrupt");

	// Chained buffer (SUPDATE): 16 + 16 = 32 words, then stop transfer with $07
	ptr_wr32(4'h8, 32'h04003000);      // start
	ptr_wr32(4'hC, 32'h04003040);      // stop (16 words)
	ptr_wr32(4'h0, 32'h04002200);
	ptr_wr32(4'h4, 32'h04002240);
	csr_cmd(8'h03);                    // SETENABLE | SETSUPDATE
	reads = 0;
	lp_cmd32(8'h0F, 32'd0);            // start paced raster
	repeat (260) @(posedge clk);
	lp_cmd32(8'h07, 32'd0);            // disable raster transfer before underrun
	check(int_printer_dma, "chained buffer completes");
	check(reads == 32 && dut.d_limit == 32'h04003040 && !dut.d_csr[1],
	      "SUPDATE reloaded limit from stop and streamed the chained buffer");
	csr_cmd(8'h08);

	// Invalid high channel address -> BUSEXC | COMPLETE
	m_err_count = 0;
	csr_cmd(8'h10);                    // RESET
	ptr_wr32(4'h0, 32'h08000000);
	ptr_wr32(4'h4, 32'h08000040);
	csr_cmd(8'h01);                    // SETENABLE
	lp_cmd32(8'h0F, 32'd0);
	repeat (40) @(posedge clk);
	lp_cmd32(8'h07, 32'd0);
	check(m_err_count != 0 && m_addr == 30'h02000000,
	      "printer DMA preserves the invalid high address to the master port");
	check(!dut.d_csr[0] && dut.d_csr[3] && dut.d_csr[4],
	      "rejected printer DMA completes with BUSEXC and disables the channel");

	// INITBUF and stopped SETSUPDATE|CLRCOMPLETE preserve COMPLETE
	csr_cmd(8'h20);                    // INITBUF
	csr_cmd(8'h0A);                    // SETSUPDATE | CLRCOMPLETE while ENABLE=0
	repeat (2) @(posedge clk);
	check(int_printer_dma && dut.d_csr[3] && dut.d_csr[1] && !dut.d_csr[0],
	      "printer INITBUF & stopped SETSUPDATE|CLRCOMPLETE preserve COMPLETE");

	// Misaligned SETENABLE|CLRCOMPLETE keeps COMPLETE|BUSEXC
	csr_cmd(8'h10);
	ptr_wr32(4'h0, 32'h04002002);
	ptr_wr32(4'h4, 32'h04002040);
	csr_cmd(8'h09);                    // SETENABLE | CLRCOMPLETE
	repeat (2) @(posedge clk);
	check(int_printer_dma && dut.d_csr[3] && dut.d_csr[4] && !dut.d_csr[0],
	      "misaligned printer SETENABLE|CLRCOMPLETE retains COMPLETE|BUSEXC");

	if (errors == 0) $display("ALL PASS");
	else             $fatal(1, "%0d FAILURES", errors);
	$finish;
end

endmodule
