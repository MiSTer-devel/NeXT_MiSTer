//============================================================================
//  BMAP ethernet cable/select test.
//
//  Register D reports the external transceiver state: connected twisted-pair
//  sets BMAP_TPE_ILBC, disconnected sets BMAP_HEARTBEAT.  Writes to the TPE
//  select bits still choose twisted-pair/thinwire independently of link.
//============================================================================

`timescale 1ns/1ps

module tb_next_bmap;

reg clk = 0;
always #5 clk = ~clk;

reg reset = 1;
reg sel = 0;
reg we = 0;
reg [5:0] addr = 0;
reg [1:0] be = 0;
reg [15:0] wdata = 0;
reg tpe_link = 0;
wire [15:0] rdata;
wire tpe_select;
wire soft_reset;
reg  saw_soft_reset = 0;
always @(posedge clk) if (soft_reset) saw_soft_reset <= 1'b1;

next_bmap dut
(
	.clk(clk),
	.reset(reset),
	.sel(sel),
	.addr(addr),
	.we(we),
	.be(be),
	.wdata(wdata),
	.rdata(rdata),
	.tpe_link(tpe_link),
	.tpe_select(tpe_select),
	.dsp_hreq_en(),
	.dsp_txdn_en(),
	.soft_reset(soft_reset),
	.busy()
);

integer errors = 0;
reg [15:0] v;

task check;
	input cond;
	input [511:0] name;
	begin
		if (cond) $display("PASS: %0s", name);
		else begin $display("FAIL: %0s", name); errors = errors + 1; end
	end
endtask

task wr16;
	input [5:0] a;
	input [15:0] v_in;
	begin
		@(posedge clk);
		sel <= 1; we <= 1; addr <= a; be <= 2'b11; wdata <= v_in;
		@(posedge clk);
		sel <= 0; we <= 0;
	end
endtask

task rd16;
	input [5:0] a;
	output [15:0] v_out;
	begin
		// Match next_system S_IDLE/S_GAP -> S_INT 1-clock address setup
		@(posedge clk);
		addr <= a; be <= 2'b11; we <= 0; sel <= 0;
		@(posedge clk);
		sel <= 1;
		@(posedge clk);
		v_out = rdata;
		sel <= 0;
	end
endtask

initial begin
	repeat (4) @(posedge clk);
	reset = 0;
	repeat (36) @(posedge clk);

	// Register D high half contains TPE_RXSEL, HEARTBEAT and TPE_ILBC.
	rd16(6'h34, v);
	check(v[13] && !v[12],
	      "disconnected cable reports heartbeat and no TPE ILBC");

	tpe_link = 1;
	repeat (2) @(posedge clk);
	rd16(6'h34, v);
	check(!v[13] && v[12],
	      "connected twisted-pair reports TPE ILBC and no heartbeat");

	wr16(6'h34, 16'h9000);
	@(posedge clk);
	check(tpe_select, "writing both TPE bits selects twisted pair");

	wr16(6'h34, 16'h0000);
	@(posedge clk);
	check(!tpe_select, "clearing both TPE bits selects thinwire");

	tpe_link = 0;
	repeat (2) @(posedge clk);
	rd16(6'h34, v);
	check(v[13] && !v[12],
	      "dropping cable switches readback to disconnected");

	wr16(6'h08, 16'hCAFE);
	rd16(6'h08, v);
	check(v == 16'hCAFE, "general BMAP register read/write via M10K");

	// BMAP_RCNTL (0x04) resets to 0x4000_0000 (BMAP_LO), and driving bit 30
	// low via BMAP_DDIR (0x30) / BMAP_DRW (0x34) pulses soft_reset
	rd16(6'h04, v);
	check(v == 16'h4000, "BMAP_RCNTL (0x04) resets to 0x40000000 (BMAP_LO)");
	saw_soft_reset = 0;
	wr16(6'h34, 16'h4000); // DRW[30]=1 (inactive high) before enabling DDIR[30]
	wr16(6'h30, 16'h4000); // DDIR[30]=1 while DRW[30]=1 does not reset
	repeat (2) @(posedge clk);
	check(!saw_soft_reset, "enabling DDIR[30] with DRW[30]=1 does not falsely reset");
	wr16(6'h34, 16'h0000); // pulling DRW[30] low while DDIR[30]=1 resets
	repeat (2) @(posedge clk);
	check(saw_soft_reset && !soft_reset, "pulling DRW[30] low with DDIR[30]=1 emits soft_reset");
	wr16(6'h30, 16'h0000);
	saw_soft_reset = 0;
	wr16(6'h30, 16'h4000); // enabling DDIR[30] with DRW[30]=0 emits soft_reset (bmap.c)
	repeat (2) @(posedge clk);
	check(saw_soft_reset && !soft_reset, "BMAP_DDIR[30] with DRW[30]=0 emits one-shot soft_reset");

	if (errors == 0) $display("ALL PASS");
	else             $display("%0d FAILURES", errors);
	$finish;
end

endmodule
