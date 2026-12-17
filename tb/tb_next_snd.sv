//============================================================================
//  KMS / sound out test: drives the real next_kms_snd the way the boot
//  ROM sound test does: program the sound out DMA channel, enable the
//  DMA via the KMS command/data pair (KMSCMD_SND_OUT | SIO_ENABLE),
//  expect the buffer to be consumed and the channel to complete with
//  INT_SND_OUT_DMA; once the buffer is exhausted with no chain, expect
//  the underrun status bits and INT_SOUND_OVRUN, released by the
//  control write and the sound out disable command.
//============================================================================

`timescale 1ns/1ps

module tb_next_snd;

reg clk = 0;
always #5 clk = ~clk;

reg reset = 1;

reg         sel_kms = 0, sel_csr = 0, sel_sptr = 0, sel_ptr = 0, sel_ini = 0;
reg   [3:0] addr = 0;
reg         we = 0;
reg   [1:0] be = 0;
reg  [15:0] wdata = 0;
wire [15:0] rdata;

wire        m_req, m_we, m_ack;
wire [29:0] m_addr;
wire  [3:0] m_be;
wire [31:0] m_din;
reg  [31:0] m_dout;
wire        m_addr_valid = (m_addr[29:24] == 6'd1);
wire        m_err = m_req && !m_addr_valid;
integer     m_err_count = 0;

wire int_snd_ovrun, int_snd_out_dma;

// 1 MHz "clock" so a microsecond is one cycle
next_kms_snd #(.CLK_HZ(1000000)) dut
	(
		.clk(clk), .reset(reset),
		.ps2_key(11'd0),
		.ps2_mouse(25'd0),
		.swap_cmd_alt(1'b0),
		.osd_power(1'b0),
		.osd_nmi(1'b0),
		.sel_kms(sel_kms), .sel_csr(sel_csr), .sel_sptr(sel_sptr),
		.sel_ptr(sel_ptr), .sel_ini(sel_ini),
		.addr(addr), .we(we), .be(be), .wdata(wdata), .rdata(rdata),
		.m_req(m_req), .m_we(m_we), .m_addr(m_addr), .m_be(m_be),
		.m_din(m_din), .m_dout(m_dout), .m_ack(m_ack), .m_err(m_err),
	.int_snd_ovrun(int_snd_ovrun), .int_snd_out_dma(int_snd_out_dma),
	.int_keymouse(), .int_nmi(), .int_power(), .soft_reset(),
	.sndin_active(), .sndin_clear(), .sndin_request(1'b0), .sndin_overrun(1'b0),
	.audio_l(audio_l), .audio_r(audio_r)
);
wire signed [15:0] audio_l, audio_r;

// simple RAM ack
reg ack_r;
assign m_ack = ack_r;
always @(posedge clk) begin
	if (reset) begin
		ack_r <= 0;
		m_err_count <= 0;
	end
	else if (m_err) begin
		m_err_count <= m_err_count + 1;
		ack_r <= 0;
	end
	else if (!m_req || !m_addr_valid) ack_r <= 0;
	else if (!ack_r) begin
		m_dout <= 32'h55aa1234;
		ack_r <= 1;
	end
end

task kms_wr8;
	input [3:0] a;
	input [7:0] v;
	begin
		@(posedge clk);
		sel_kms <= 1; addr <= a; we <= 1;
		be <= a[0] ? 2'b01 : 2'b10;
		wdata <= a[0] ? {8'h00, v} : {v, 8'h00};
		@(posedge clk);
		sel_kms <= 0; we <= 0;
	end
endtask

task kms_rd8;
	input [3:0] a;
	output [7:0] v;
	begin
		@(posedge clk);
		sel_kms <= 1; addr <= a; we <= 0;
		be <= a[0] ? 2'b01 : 2'b10;
		@(posedge clk);
		v = a[0] ? rdata[7:0] : rdata[15:8];
		sel_kms <= 0;
	end
endtask

// KMS command with data, like the ROM helper at 0x3e44
task kms_cmd;
	input [7:0] cmd;
	input [31:0] data;
	begin
		kms_wr8(4'h3, cmd);
		kms_wr8(4'h4, data[31:24]);
		kms_wr8(4'h5, data[23:16]);
		kms_wr8(4'h6, data[15:8]);
		kms_wr8(4'h7, data[7:0]);
	end
endtask

task ptr_wr32;
	input [3:0] a;
	input [31:0] v;
	begin
		@(posedge clk);
		sel_ptr <= 1; addr <= a; we <= 1; be <= 2'b11; wdata <= v[31:16];
		@(posedge clk);
		addr <= a + 4'd2; wdata <= v[15:0];
		@(posedge clk);
		sel_ptr <= 0; we <= 0;
	end
endtask

task csr_cmd;
	input [7:0] v;
	begin
		@(posedge clk);
		sel_csr <= 1; addr <= 4'h0; we <= 1; be <= 2'b11; wdata <= {8'h00, v};
		@(posedge clk);
		addr <= 4'h2; wdata <= 16'h0000;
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

reg [7:0] v;
reg [31:0] l;
integer err_before;

initial begin
	repeat (10) @(posedge clk);
	reset = 0;
	repeat (10) @(posedge clk);

	// TX status polls as idle; enable KMS_ENABLE before issuing commands
	kms_rd8(4'h2, v);
	check(v == 8'h00, "KMS TX status reads idle");
	kms_wr8(4'h2, 8'h02);        // KMS_ENABLE = 1

	// program the channel: 256 byte buffer
	ptr_wr32(4'h0, 32'h04002000);
	ptr_wr32(4'h4, 32'h04002100);
	csr_cmd(8'h11);              // RESET | SETENABLE

	// sound out enable through the command/data pair
	kms_wr8(4'h0, 8'h80);        // SNDOUT_DMA_ENABLE
	kms_cmd(8'h0F, 32'h0);       // KMSCMD_SND_OUT | SIO_ENABLE

	// the DMA fills the audio FIFO and the 44.1 kHz drain pushes the stereo
	// frame (the model returns 0x55aa1234) out to audio_l/r while it plays
	repeat (500) @(posedge clk);
	check(audio_l == 16'h55aa && audio_r == 16'h1234,
	      "audio out: the stereo frame reaches audio_l/r as the FIFO drains");

	// the buffer is consumed and the channel completes
	repeat (2500) @(posedge clk);
	check(int_snd_out_dma, "channel complete raised INT_SND_OUT_DMA");
	@(posedge clk);
	csr_cmd(8'h08);              // DMA_CLRCOMPLETE
	repeat (2) @(posedge clk);
	check(!int_snd_out_dma, "CLRCOMPLETE releases the channel interrupt");

	// with no more buffers the engine underruns
	repeat (300) @(posedge clk);
	kms_rd8(4'h0, v);
	check(v[5] && v[6], "underrun and request status bits set");
	check(int_snd_ovrun, "INT_SOUND_OVRUN raised");

	// sound out disable clears the underrun state
		kms_cmd(8'h07, 32'h0);       // KMSCMD_SND_OUT without SIO_ENABLE
		repeat (2) @(posedge clk);
		kms_rd8(4'h0, v);
		check(!v[5] && !v[6], "disable clears underrun and request");
		check(!int_snd_ovrun, "INT_SOUND_OVRUN released");

		// Invalid high DMA pointers are channel bus exceptions, not low-RAM
		// aliases.  This guards the same 24-bit truncation class as Ethernet.
		err_before = m_err_count;
		ptr_wr32(4'h0, 32'h3C014D9C);
		ptr_wr32(4'h4, 32'h3C014DA0);
		csr_cmd(8'h11);              // RESET | SETENABLE
		kms_wr8(4'h0, 8'h80);
		kms_cmd(8'h0F, 32'h0);
		repeat (100) @(posedge clk);
		kms_cmd(8'h07, 32'h0);
		l = {dut.s_csr, 24'h000000};
		check(m_err_count > err_before && m_addr == 30'h0F005367,
		      "sound DMA invalid high address reports BUSEXC without 24-bit wrap");
		check(l[28] && l[27] && !l[24],
		      "sound CSR: BUSEXC and COMPLETE set, ENABLE clear");

		// 0xC7 (KMSCMD_ASNDOUT) direct stereo sample playback + KMS_ENABLE 1->0 reset
		csr_cmd(8'h10); // DMA_RESET (no DMA armed)
		kms_wr8(4'h2, 8'h02); // KMS_ENABLE = 1
		kms_cmd(8'h0F, 32'h0); // enable sound out
		repeat (6) kms_cmd(8'hC7, 32'h2345_6789);
		repeat (16) @(posedge clk);
		check(audio_l == 16'sh2345 && audio_r == 16'sh6789,
		      "KMS 0xC7 (KMSCMD_ASNDOUT) streams direct stereo sample to audio_l/r");
		kms_wr8(4'h2, 8'h00); // KMS_ENABLE 1 -> 0 resets KMS
		repeat (4) @(posedge clk);
		check(!dut.sndout_active, "KMS_ENABLE 1->0 transition resets KMS sound output");

		// Fresh SIO_ENABLE (0x0F) while !sndout_active must flush residual afifo
		// samples even when st_cmd was set to 0xC6 (st_cmd[3]==0) by a KMS/mouse IRQ.
		kms_wr8(4'h2, 8'h02); // KMS_ENABLE = 1
		kms_cmd(8'h0F, 32'h0); // enable sound out
		repeat (4) kms_cmd(8'hC7, 32'h1111_2222);
		kms_cmd(8'h07, 32'h0); // ordinary stop leaves queued samples in afifo
		repeat (2) @(posedge clk);
		check(dut.af_cnt != 0, "ordinary sound-out stop preserves buffered afifo frames");
		kms_cmd(8'hC5, 32'h0000_0000); // triggers kms_interrupt -> st_cmd <= 0xC6
		repeat (2) @(posedge clk);
		check(dut.st_cmd == 8'hC6, "KMS response sets st_cmd readback to 0xC6");
		kms_cmd(8'h0F, 32'h0); // fresh start must inspect cmd_reg[3], not st_cmd[3]
		repeat (2) @(posedge clk);
		check(dut.af_cnt == 0, "fresh sound-out start flushes afifo when st_cmd is 0xC6");
		kms_cmd(8'h07, 32'h0);

		// Direct non-DMA 0xC7 (ASNDOUT) playback when !sndout_active + TX_LOOP codes
		repeat (4) kms_cmd(8'hC7, 32'h3456_789A);
		repeat (16) @(posedge clk);
		check(audio_l == 16'sh3456 && audio_r == 16'sh789A,
		      "non-DMA 0xC7 (ASNDOUT) plays direct stereo sample when !sndout_active");

		kms_wr8(4'h2, 8'h03); // KMS_ENABLE | TX_LOOP
		kms_cmd(8'h0B, 32'h0);
		kms_rd8(4'h0, v);
		check(v[2] && v[1] && int_snd_ovrun && dut.st_cmd == 8'h0B,
		      "TX_LOOP 0x0B sets SNDIN_DMA_REQUEST|OVERRUN, INT_SOUND_OVRUN, and st_cmd=0x0B");
		kms_wr8(4'h0, 8'h02); // W1C SNDIN_DMA_OVERRUN
		kms_wr8(4'h2, 8'h02); // exit TX_LOOP
		check(!int_snd_ovrun, "W1C SNDIN_DMA_OVERRUN clears looped sound-in overrun");

		if (errors == 0) $display("ALL PASS");
	else             $display("%0d FAILURES", errors);
	$finish;
end

endmodule
