//============================================================================
//  Directed Verilator Suite for NeXT ISP Memory-to-Memory DMA (next_m2m_dma)
//
//  Verifies CHANNEL_R2M (0x1C0) + CHANNEL_M2R (0x1D0):
//    1. 64-byte block copy (4 x 16B bursts) + INT_M2R_DMA & INT_R2M_DMA
//    2. 16-byte hardware pattern fill (16B M2R -> 64B R2M line-buffer reuse)
//    3. SUPDATE scatter/gather chaining on both M2R and R2M
//    4. Reverse enable order (R2M first, then M2R)
//    5. Zero-length SETENABLE (next == limit clears ENABLE immediately)
//    6. Misaligned burst length ((limit - next) % 16 != 0) rejected safely
//    7. Physical-RAM BUSEXC on invalid high address bits (read & write)
//    8. Mid-flight DMA RESET cancels pending memory beat cleanly
//============================================================================

`timescale 1ns/1ps

module tb_next_m2m_dma;

reg clk = 0;
always #5 clk = ~clk;

reg         reset = 1;
reg         sel = 0, we = 0;
reg  [14:0] addr = 0;
reg   [1:0] be = 2'b11;
reg  [15:0] wdata = 0;
wire [15:0] rdata;

wire sel_csr = sel && (addr[14:5] == 10'h00E) && (addr[3:2] == 2'b00);
wire sel_ptr = sel && (addr[14:5] == 10'h20E);
wire sel_ini = sel && (addr[14:5] == 10'h21E) && (addr[3:2] == 2'b00);

wire        int_r2m_dma, int_m2r_dma;
wire        m_req, m_we;
wire [29:0] m_addr;
wire  [3:0] m_be;
wire [31:0] m_din;
reg  [31:0] m_dout = 0;
reg         m_ack = 0;
reg         hold_ack = 0;
wire        m_is_ram = (m_addr[29:24] == 6'b000001);
wire        m_err    = m_req && !m_is_ram;

next_m2m_dma dut (
	.clk(clk), .reset(reset),
	.sel_csr(sel_csr), .sel_ptr(sel_ptr), .sel_ini(sel_ini),
	.addr(addr[4:0]), .we(we), .be(be), .wdata(wdata), .rdata(rdata),
	.int_r2m_dma(int_r2m_dma), .int_m2r_dma(int_m2r_dma),
	.m_req(m_req), .m_we(m_we), .m_addr(m_addr), .m_be(m_be), .m_din(m_din),
	.m_dout(m_dout), .m_ack(m_ack), .m_err(m_err)
);

reg [31:0] ram [0:4095];
integer    ram_dly = 0;
always @(posedge clk) begin
	if (reset || !m_req) begin
		m_ack   <= 0;
		ram_dly <= 0;
	end else if (!m_ack && m_is_ram && !hold_ack) begin
		if (ram_dly == 1) begin
			if (m_we) begin
				if (m_be != 4'hF) $fatal(1, "expected full-word m_be=0xF");
				ram[m_addr[11:0]] <= m_din;
			end else begin
				m_dout <= ram[m_addr[11:0]];
			end
			m_ack <= 1;
		end else ram_dly <= ram_dly + 1;
	end
end

integer errors = 0;
task check(input bit ok, input string msg);
	if (ok) $display("PASS: %s", msg);
	else begin $display("FAIL: %s", msg); errors = errors + 1; end
endtask

task wr32(input [14:0] a, input [31:0] v);
	@(negedge clk); sel = 1; we = 1; be = 2'b11; addr = a;         wdata = v[31:16];
	@(negedge clk);                              addr = a + 15'd2; wdata = v[15:0];
	@(negedge clk); sel = 0; we = 0;
endtask

task rd32(input [14:0] a, output [31:0] v);
	@(negedge clk); sel = 1; we = 0; be = 2'b11; addr = a;
	@(negedge clk); v[31:16] = rdata;            addr = a + 15'd2;
	@(negedge clk); v[15:0]  = rdata;            sel = 0;
endtask

task csr_cmd(input [14:0] a, input [7:0] c);
	wr32(a, {8'h00, c, 16'h0000});
endtask

task wait_done;
	integer t;
	begin
		t = 0;
		while (!int_r2m_dma && t < 5000) begin @(negedge clk); t = t + 1; end
	end
endtask

integer i;
bit ok_flag;
reg [31:0] v1, v2;

initial begin
	for (i = 0; i < 4096; i = i + 1) ram[i] = 32'h0;
	repeat (8) @(negedge clk);
	reset = 0;

	// 1. 64-byte M2R -> R2M block copy (0x04000100 -> 0x04000200)
	for (i = 0; i < 16; i = i + 1) ram[64 + i] = 32'hA500_0000 | i;
	wr32(15'h43D0, 32'h0400_0100); // M2R init -> next
	wr32(15'h41D4, 32'h0400_0140); // M2R limit (+64B)
	wr32(15'h43C0, 32'h0400_0200); // R2M init -> next
	wr32(15'h41C4, 32'h0400_0240); // R2M limit (+64B)
	csr_cmd(15'h01D0, 8'h31);      // M2R: INITBUF | RESET | SETENABLE
	csr_cmd(15'h01C0, 8'h11);      // R2M: RESET | SETENABLE
	wait_done;
	rd32(15'h01D0, v1); rd32(15'h01C0, v2);
	check(int_m2r_dma && int_r2m_dma && v1 == 32'h0800_0000 && v2 == 32'h0800_0000,
	      "64B M2M copy completes both M2R and R2M with COMPLETE=1, ENABLE=0");
	ok_flag = 1;
	for (i = 0; i < 16; i = i + 1) if (ram[128 + i] != (32'hA500_0000 | i)) ok_flag = 0;
	check(ok_flag, "64B M2M copy transferred all 16 longwords accurately");
	csr_cmd(15'h01C0, 8'h08); // bare CLRCOMPLETE while ENABLE=0 must NOT clear COMPLETE
	check(int_r2m_dma, "bare CLRCOMPLETE while ENABLE=0 retains COMPLETE for late ISR checks");
	csr_cmd(15'h01D0, 8'h18); csr_cmd(15'h01C0, 8'h18);
	check(!int_m2r_dma && !int_r2m_dma, "RESET|CLRCOMPLETE clears both M2M interrupts");

	// 2. 16-byte pattern fill (16B M2R -> 64B R2M, R2M enabled BEFORE M2R)
	ram[200] = 32'hDEAD_BEEF; ram[201] = 32'hCAFE_BABE;
	ram[202] = 32'h1234_5678; ram[203] = 32'h9ABC_DEF0;
	wr32(15'h41C0, 32'h0400_0400); wr32(15'h41C4, 32'h0400_0440); // R2M 64B
	wr32(15'h41D0, 32'h0400_0320); wr32(15'h41D4, 32'h0400_0330); // M2R 16B
	csr_cmd(15'h01C0, 8'h01); // Enable R2M first
	repeat (10) @(negedge clk);
	check(!int_r2m_dma && ram[256] == 32'h0, "R2M waits idle until M2R is also enabled");
	csr_cmd(15'h01D0, 8'h01); // Enable M2R second -> triggers 64B pattern fill!
	wait_done;
	ok_flag = 1;
	for (i = 0; i < 16; i = i + 1)
		if (ram[256 + i] != ram[200 + (i & 3)]) ok_flag = 0;
	check(int_m2r_dma && int_r2m_dma && ok_flag,
	      "16B -> 64B M2M pattern-fill repeats the 16-byte burst buffer 4 times");
	csr_cmd(15'h01D0, 8'h10); csr_cmd(15'h01C0, 8'h10);

	// 3. SUPDATE scatter/gather chaining on both M2R and R2M (2 x 16B -> 2 x 16B)
	for (i = 0; i < 4; i = i + 1) begin
		ram[300 + i] = 32'h1111_0000 | i;
		ram[320 + i] = 32'h2222_0000 | i;
	end
	wr32(15'h41D0, 32'h0400_04B0); wr32(15'h41D4, 32'h0400_04C0); // M2R seg 1 (300..303)
	wr32(15'h41D8, 32'h0400_0500); wr32(15'h41DC, 32'h0400_0510); // M2R seg 2 (320..323)
	wr32(15'h41C0, 32'h0400_0600); wr32(15'h41C4, 32'h0400_0610); // R2M seg 1 (384..387)
	wr32(15'h41C8, 32'h0400_0640); wr32(15'h41CC, 32'h0400_0650); // R2M seg 2 (400..403)
	csr_cmd(15'h01D0, 8'h03); // SETENABLE | SETSUPDATE
	csr_cmd(15'h01C0, 8'h03); // SETENABLE | SETSUPDATE
	repeat (200) @(negedge clk);
	rd32(15'h41D0, v1); rd32(15'h41C0, v2);
	ok_flag = (v1 == 32'h0400_0510) && (v2 == 32'h0400_0650);
	for (i = 0; i < 4; i = i + 1) begin
		if (ram[384 + i] != (32'h1111_0000 | i)) ok_flag = 0;
		if (ram[400 + i] != (32'h2222_0000 | i)) ok_flag = 0;
	end
	check(ok_flag, "SUPDATE chaining copies across discontiguous source and destination windows");
	csr_cmd(15'h01D0, 8'h10); csr_cmd(15'h01C0, 8'h10);

	// 4. Zero-length SETENABLE & misaligned burst rejection
	wr32(15'h41C0, 32'h0400_0700); wr32(15'h41C4, 32'h0400_0700);
	csr_cmd(15'h01C0, 8'h01);
	rd32(15'h01C0, v1);
	check(v1 == 32'h0, "SETENABLE with next == limit immediately clears ENABLE");

	wr32(15'h41D0, 32'h0400_0100); wr32(15'h41D4, 32'h0400_0108); // 8B (!%16)
	wr32(15'h41C0, 32'h0400_0700); wr32(15'h41C4, 32'h0400_0710);
	csr_cmd(15'h01D0, 8'h01); csr_cmd(15'h01C0, 8'h01);
	repeat (40) @(negedge clk);
	rd32(15'h01D0, v1);
	check(!int_r2m_dma && int_m2r_dma && v1 == 32'h1800_0000 && ram[448] == 32'h0,
	      "misaligned (<16B multiple) M2M window raises BUSEXC|COMPLETE without hanging ENABLE");
	csr_cmd(15'h01D0, 8'h10); csr_cmd(15'h01C0, 8'h10);

	// 5. Invalid physical RAM address -> BUSEXC | COMPLETE
	wr32(15'h41D0, 32'h1400_0100); wr32(15'h41D4, 32'h1400_0110);
	wr32(15'h41C0, 32'h0400_0700); wr32(15'h41C4, 32'h0400_0710);
	csr_cmd(15'h01D0, 8'h01); csr_cmd(15'h01C0, 8'h01);
	repeat (40) @(negedge clk);
	rd32(15'h01D0, v1);
	check(int_m2r_dma && v1 == 32'h1800_0000 && ram[448] == 32'h0,
	      "invalid M2R source pointer faults with BUSEXC|COMPLETE without writing R2M");
	csr_cmd(15'h01D0, 8'h10); csr_cmd(15'h01C0, 8'h10);

	// 6. Mid-flight RESET while RAM ack is held
	hold_ack = 1;
	wr32(15'h41D0, 32'h0400_0100); wr32(15'h41D4, 32'h0400_0110);
	wr32(15'h41C0, 32'h0400_0700); wr32(15'h41C4, 32'h0400_0710);
	csr_cmd(15'h01D0, 8'h01); csr_cmd(15'h01C0, 8'h01);
	wait (m_req);
	csr_cmd(15'h01C0, 8'h10); csr_cmd(15'h01D0, 8'h10);
	hold_ack = 0;
	repeat (20) @(negedge clk);
	rd32(15'h41D0, v1);
	check(!int_m2r_dma && !int_r2m_dma && v1 == 32'h0400_0100,
	      "mid-flight RESET retires stalled RAM beat without advancing pointers");

	// 7. Misaligned SUPDATE chained window raises BUSEXC|COMPLETE and stops
	wr32(15'h41D0, 32'h0400_0100); wr32(15'h41D4, 32'h0400_0110);
	wr32(15'h41D8, 32'h0400_0200); wr32(15'h41DC, 32'h0400_0208); // misaligned stop (!%16)
	wr32(15'h41C0, 32'h0400_0700); wr32(15'h41C4, 32'h0400_0720);
	csr_cmd(15'h01D0, 8'h03); csr_cmd(15'h01C0, 8'h01);
	repeat (60) @(negedge clk);
	rd32(15'h01D0, v1);
	check(int_m2r_dma && v1 == 32'h1800_0000,
	      "misaligned SUPDATE chained window raises BUSEXC|COMPLETE and disables channel");
	csr_cmd(15'h01D0, 8'h10); csr_cmd(15'h01C0, 8'h10);

	if (errors == 0) $display("ALL PASS");
	else $fatal(1, "%0d errors", errors);
	$finish;
end

initial begin
	#2000000;
	$fatal(1, "tb_next_m2m_dma timeout");
end

endmodule
