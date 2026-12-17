//============================================================================
//  SCSI subsystem test: drives the real next_scsi through the command
//  sequences the boot ROM and NeXTSTEP use, with an SD-card model
//  serving a patterned disk image:
//    - select with ATN + TEST UNIT READY, ICCS status/message,
//      message accepted (the basic select/execute/complete loop)
//    - INQUIRY via DMA transfer info ("Previous" vendor data, partial
//      final word written with byte enables)
//    - READ CAPACITY (last LBA and blocksize)
//    - READ(6) of two sectors via the DMA channel into memory,
//      byte-exact against the disk image
//    - WRITE(6) of one sector, byte-exact in the SD model
//    - selection timeout on a target with no disk (disconnect irq)
//    - READ beyond the end: CHECK CONDITION, then REQUEST SENSE
//      reporting SC_INVALID_LBA with the failed LBA
//============================================================================

`timescale 1ns/1ps

module tb_next_scsi;

// The HPS side of the SCSI/MO windows: the real Main_MiSTer support/next
// code (tb/host/next_host_dpi.cpp, sources synced by tb/host/sync_main.sh).
import "DPI-C" function int  host_fill(input int slot, input int lba, input int sz);
import "DPI-C" function int  host_byte(input int i);
import "DPI-C" function void host_put(input int i, input int b);
import "DPI-C" function void host_exec(input int slot, input int lba, input int sz);
import "DPI-C" function int  host_mount_cd(input string path);
import "DPI-C" function int  host_mount_disk(input int slot, input longint bytes);

reg clk = 0;
always #5 clk = ~clk;

reg reset = 1;

reg         sel_esp = 0, sel_csr = 0, sel_sptr = 0, sel_ptr = 0, sel_ini = 0;
reg   [5:0] addr = 0;
reg         we = 0;
reg   [1:0] be = 0;
reg  [15:0] wdata = 0;
wire [15:0] rdata;

wire        m_req, m_we, m_ack;
wire [29:0] m_addr;
wire  [3:0] m_be;
wire [31:0] m_din;
reg  [31:0] m_dout;
wire        m_addr_valid = (m_addr[29:24] == 6'd0) ||
                           (m_addr[29:24] == 6'd1);
wire        m_err = m_req && !m_addr_valid;
integer     m_err_count = 0;

wire int_scsi, int_scsi_dma;

reg         img_mounted = 0;
reg  [63:0] img_size = 0;
reg         img_mounted2 = 0;
reg         img_mounted3 = 0;      // target 2, 3rd fixed disk SC2
reg         img_mounted_cd = 0;   // target 3, the CD-ROM
wire [31:0] sd_lba;
wire        sd_rd, sd_wr;
reg         sd_ack = 0;
reg   [8:0] sd_buff_addr = 0;
reg   [7:0] sd_buff_dout = 0;
wire  [7:0] sd_buff_din;
reg         sd_buff_wr = 0;

// The floppy shares this channel: it has no memory master of its own,
// so its sectors move through the very next/limit registers the SCSI
// driver is using.  A hand-over that happens while a SCSI command is
// still in flight would move floppy data with disk pointers.
reg         flp_select = 0, flp_req = 0;
reg         flp_wr = 1;   // 1 = floppy to memory, i.e. a sector read
reg  [10:0] flp_len = 11'd512;
wire  [9:0] flp_addr;
wire        flp_bwe, flp_done;
wire  [7:0] flp_bwdata;
reg   [7:0] fbuf [0:511];
reg   [7:0] flp_bq_r;
assign flp_bq = flp_bq_r;
wire  [7:0] flp_bq;
always @(posedge clk) begin
	flp_bq_r <= fbuf[flp_addr[8:0]];
	if (flp_bwe) fbuf[flp_addr[8:0]] <= flp_bwdata;
end

// the invariant: the floppy may not take the channel while a SCSI
// command is outstanding
reg     scsi_busy = 0;
integer seize = 0;
always @(posedge clk)
	if (!reset && scsi_busy && dut.flp_active) seize = seize + 1;

integer cd_rst_count = 0;
wire    cd_rst_stb_w;
always @(posedge clk) if (!reset && cd_rst_stb_w) cd_rst_count <= cd_rst_count + 1;

next_scsi #(.CLK_HZ(1000000), .CD_UNITS(6'b001000)) dut   // target 3 is a CD-ROM
(
	.clk(clk), .reset(reset),
	.sel_esp(sel_esp), .sel_csr(sel_csr), .sel_sptr(sel_sptr), .sel_ptr(sel_ptr), .sel_ini(sel_ini),
	.addr(addr), .we(we), .be(be), .wdata(wdata), .rdata(rdata),
	.m_req(m_req), .m_we(m_we), .m_addr(m_addr), .m_be(m_be),
	.m_din(m_din), .m_dout(m_dout), .m_ack(m_ack), .m_err(m_err),
	.int_scsi(int_scsi), .int_scsi_dma(int_scsi_dma),
	.img_mounted({2'b00, img_mounted_cd, img_mounted3, img_mounted2, img_mounted}), .img_readonly(1'b0), .img_size(img_size),
	.sd_unit(),
	.sd_lba(sd_lba), .sd_rd(sd_rd), .sd_wr(sd_wr), .sd_ack_in(sd_ack), .sd_hold(1'b0),
	.sd_buff_addr(sd_buff_addr), .sd_buff_dout(sd_buff_dout),
	.sd_buff_din(sd_buff_din), .sd_buff_wr(sd_buff_wr),
	.flp_select(flp_select), .flp_req(flp_req), .flp_wr(flp_wr),
	.flp_len(flp_len), .flp_addr(flp_addr), .flp_bwe(flp_bwe),
	.flp_bwdata(flp_bwdata), .flp_bq(flp_bq), .flp_done(flp_done),
	.sd_busy(), .cd_fwd_stb(), .cd_rst_stb(cd_rst_stb_w)
);

//----------------------------------------------------------------------------
// Invariant: the ESP must never present an interrupt with no cause.
//
// The driver's handler snapshots status, seqstep and then interrupt
// status, and that last read is the acknowledge.  A raised interrupt
// whose cause reads back as zero leaves the handler with nothing to
// dispatch on. PIO status and data input reproduced this defect, including
// status 0x90 / seqstep 4 / INTSTATUS 0. Matching those register values
// alone does not establish the cause of a particular hardware freeze.
//----------------------------------------------------------------------------
integer zero_cause = 0;
reg     int_scsi_d = 0;
always @(posedge clk) begin
	if (reset) int_scsi_d <= 0;
	else begin
		int_scsi_d <= int_scsi;
		if (int_scsi && !int_scsi_d && dut.intstatus == 8'h00) begin
			zero_cause = zero_cause + 1;
			$display("FAIL: interrupt raised with no cause (status=%02x seqstep=%02x) at %0t",
			         dut.status, dut.seqstep, $time);
		end
	end
end

//----------------------------------------------------------------------------
// RAM model
//----------------------------------------------------------------------------

reg [31:0] ram [0:16383];
reg        ack_r;
reg        hold_m_ack = 0;
assign m_ack = ack_r;

always @(posedge clk) begin
	if (m_err) m_err_count <= m_err_count + 1;
	if (reset) ack_r <= 0;
	else if (hold_m_ack) ack_r <= 0;
	else if (!m_req || !m_addr_valid) ack_r <= 0;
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
end

function [7:0] ram_byte;
	input [31:0] a;
	reg [31:0] w;
	begin
		w = ram[a[15:2]];
		ram_byte = (a[1:0] == 0) ? w[31:24] :
		           (a[1:0] == 1) ? w[23:16] :
		           (a[1:0] == 2) ? w[15:8] : w[7:0];
	end
endfunction

//----------------------------------------------------------------------------
// SD-card model: an 8 block disk with a recognizable pattern
//----------------------------------------------------------------------------

localparam DISK_BLOCKS = 32;

reg [7:0] disk  [0:DISK_BLOCKS*512-1];
reg [7:0] disk2 [0:DISK_BLOCKS*512-1];   // SCSI target 1
reg [7:0] disk3 [0:DISK_BLOCKS*512-1];   // SCSI target 2 (SC2)
localparam CD_SECTORS = 4;               // 4 x 2048-byte CD sectors = 16 host blocks
reg [7:0] cd [0:CD_SECTORS*2048-1];      // SCSI target 2, the CD-ROM

// disk byte pattern: block ^ offset, distinct per position
function [7:0] pat;
	input [31:0] blk;
	input [31:0] off;
	begin
		pat = blk[7:0] ^ off[7:0] ^ {off[10:8], 5'd0};
	end
endfunction

integer sdi;
initial begin
	for (sdi = 0; sdi < CD_SECTORS*2048; sdi = sdi + 1)
		cd[sdi] = sdi[7:0] ^ sdi[15:8] ^ 8'hA5;    // distinct CD content
	for (sdi = 0; sdi < DISK_BLOCKS*512; sdi = sdi + 1) begin
		disk[sdi]  = pat(sdi / 512, sdi % 512);
		disk2[sdi] = ~pat(sdi / 512, sdi % 512);   // the other disk
		disk3[sdi] = pat(sdi / 512, sdi % 512) ^ 8'h5C; // 3rd disk (target 2)
	end
end

// the mounts, as user_io's mount hook reports them to the HPS model
integer hr;
reg     sd_win = 0;     // the transaction is a window (served by the HPS model)
always @(negedge clk) begin   // the pulses are driven with blocking assignments around the posedge
	if (img_mounted)    hr = host_mount_disk(0, img_size);
	if (img_mounted2)   hr = host_mount_disk(1, img_size);
	if (img_mounted3)   hr = host_mount_disk(2, img_size);
	if (img_mounted_cd) hr = host_mount_disk(3, img_size);
end

// serve sd_rd / sd_wr with the hps_io handshake
always @(posedge clk) begin
	// hps_io registers sd_buff_wr separately from sd_ack.  Its final write
	// pulse is therefore observed by the device one clock after ack falls.
	sd_buff_wr <= 0;
	if (sd_rd && !sd_ack) begin
		sd_ack <= 1;
		sd_buff_addr <= 0;
		sd_win <= (sd_lba >= 32'h7C00_0000);
		if (sd_lba >= 32'h7C00_0000) hr = host_fill(3, sd_lba, 512);
	end
	else if (sd_ack && sd_rd_active) begin
		// one byte every other cycle
		if (!sd_buff_wr && sd_buff_addr <= 9'd511) begin
			sd_buff_dout <= sd_win ? host_byte(sd_buff_addr)
			              : (dut.sd_unit == 3'd3)
			              ? cd   [{sd_lba[3:0], 9'd0} + {23'd0, sd_buff_addr}]
			              : (dut.sd_unit == 3'd2)
			              ? disk3[{sd_lba[4:0], 9'd0} + {23'd0, sd_buff_addr}]
			              : (dut.sd_unit == 3'd1)
			              ? disk2[{sd_lba[4:0], 9'd0} + {23'd0, sd_buff_addr}]
			              : disk [{sd_lba[4:0], 9'd0} + {23'd0, sd_buff_addr}];
			sd_buff_wr <= 1;
			if (sd_buff_addr == 9'd511) begin
				sd_ack <= 0;
				sd_rd_active <= 0;
			end
		end
		else begin
			if (sd_buff_addr != 9'd511) sd_buff_addr <= sd_buff_addr + 1'd1;
		end
	end
	else if (sd_ack && sd_wr_active) begin
		// read a byte every other cycle (registered buffer read)
		if (rd_phase) begin
			if (sd_win) host_put(sd_buff_addr, sd_buff_din);
			else if (dut.sd_unit == 3'd2)
				disk3[{sd_lba[4:0], 9'd0} + {23'd0, sd_buff_addr}] <= sd_buff_din;
			else if (dut.sd_unit == 3'd1)
				disk2[{sd_lba[4:0], 9'd0} + {23'd0, sd_buff_addr}] <= sd_buff_din;
			else
				disk [{sd_lba[4:0], 9'd0} + {23'd0, sd_buff_addr}] <= sd_buff_din;
			rd_phase <= 0;
			if (sd_buff_addr == 9'd511) begin
				sd_ack <= 0;
				sd_wr_active <= 0;
				if (sd_win) host_exec(3, sd_lba, 512);
			end
			else sd_buff_addr <= sd_buff_addr + 1'd1;
		end
		else rd_phase <= 1;
	end
	else if (sd_wr && !sd_ack) begin
		sd_ack <= 1;
		sd_buff_addr <= 0;
		rd_phase <= 0;
		sd_wr_active <= 1;
		sd_win <= (sd_lba >= 32'h7C00_0000);
	end
	if (sd_rd && !sd_ack && !sd_rd_active) sd_rd_active <= 1;
end

reg sd_rd_active = 0, sd_wr_active = 0, rd_phase = 0;

//----------------------------------------------------------------------------
// register access helpers
//----------------------------------------------------------------------------

task esp_wr8;
	input [5:0] a;
	input [7:0] v;
	begin
		@(posedge clk);
		sel_esp <= 1; addr <= a; we <= 1;
		be <= a[0] ? 2'b01 : 2'b10;
		wdata <= a[0] ? {8'h00, v} : {v, 8'h00};
		@(posedge clk);
		sel_esp <= 0; we <= 0;
	end
endtask

task esp_rd8;
	input [5:0] a;
	output [7:0] v;
	begin
		@(posedge clk);
		sel_esp <= 1; addr <= a; we <= 0;
		be <= a[0] ? 2'b01 : 2'b10;
		@(posedge clk);
		v = a[0] ? rdata[7:0] : rdata[15:8];
		sel_esp <= 0;
	end
endtask

task ptr_wr32;
	input [5:0] a;
	input [31:0] v;
	begin
		@(posedge clk);
		sel_ptr <= 1; addr <= a; we <= 1; be <= 2'b11; wdata <= v[31:16];
		@(posedge clk);
		addr <= a + 6'd2; wdata <= v[15:0];
		@(posedge clk);
		sel_ptr <= 0; we <= 0;
	end
endtask

task sptr_wr32;
	input [5:0] a;
	input [31:0] v;
	begin
		@(posedge clk);
		sel_sptr <= 1; addr <= a; we <= 1; be <= 2'b11; wdata <= v[31:16];
		@(posedge clk);
		addr <= a + 6'd2; wdata <= v[15:0];
		@(posedge clk);
		sel_sptr <= 0; we <= 0;
	end
endtask

task rd_ptr32;
	input [5:0] a;
	output [31:0] v;
	begin
		@(posedge clk);
		sel_ptr <= 1; addr <= a; we <= 0; be <= 2'b11;
		@(posedge clk);
		#1 v[31:16] = rdata;
		addr <= a + 6'd2;
		@(posedge clk);
		#1 v[15:0] = rdata;
		sel_ptr <= 0;
		@(posedge clk);
	end
endtask

task sptr_rd32;
	input [5:0] a;
	output [31:0] v;
	begin
		@(posedge clk);
		sel_sptr <= 1; addr <= a; we <= 0; be <= 2'b11;
		@(posedge clk);
		v[31:16] = rdata;
		addr <= a + 6'd2;
		@(posedge clk);
		v[15:0] = rdata;
		sel_sptr <= 0;
	end
endtask

task ini_wr32;
	input [31:0] v;
	begin
		@(posedge clk);
		sel_ini <= 1; addr <= 6'h00; we <= 1; be <= 2'b11; wdata <= v[31:16];
		@(posedge clk);
		addr <= 6'h02; wdata <= v[15:0];
		@(posedge clk);
		sel_ini <= 0; we <= 0;
	end
endtask

task csr_cmd;
	input [7:0] v;
	begin
		@(posedge clk);
		sel_csr <= 1; addr <= 6'h00; we <= 1; be <= 2'b11; wdata <= {8'h00, v};
		@(posedge clk);
		// The real 68040 writes the 32-bit CSR in two 16-bit bus beats.
		// Its lower half is zero and must not be interpreted as a second
		// direction write that clears the upper beat's DEV2M bit.
		addr <= 6'h02; wdata <= 16'h0000;
		@(posedge clk);
		sel_csr <= 0; we <= 0;
	end
endtask

// wait for the DMA channel complete interrupt
task wait_dma_complete;
	integer n;
	begin
		n = 0;
		while (!int_scsi_dma && n < 4000000) begin
			@(posedge clk);
			n = n + 1;
		end
		if (!int_scsi_dma) begin
			$display("FAIL: dma complete timed out");
			errors = errors + 1;
		end
	end
endtask

// wait for the ESP interrupt (with the enable bit set in dma_control)
task wait_irq;
	integer n;
	begin
		n = 0;
		while (!int_scsi && n < 4000000) begin
			@(posedge clk);
			n = n + 1;
		end
		if (!int_scsi) begin
			$display("FAIL: interrupt timed out");
			errors = errors + 1;
		end
	end
endtask

// read interrupt status (clears the interrupt)
task read_intr;
	output [7:0] v;
	begin
		esp_rd8(6'h05, v);
	end
endtask

// select with ATN: identify + CDB through the FIFO, command 0x42
task select_atn6;
	input [7:0] c0, c1, c2, c3, c4, c5;
	begin
		esp_wr8(6'h02, 8'h80);       // identify, lun 0
		esp_wr8(6'h02, c0);
		esp_wr8(6'h02, c1);
		esp_wr8(6'h02, c2);
		esp_wr8(6'h02, c3);
		esp_wr8(6'h02, c4);
		esp_wr8(6'h02, c5);
		esp_wr8(6'h04, 8'h00);       // select bus id 0
		esp_wr8(6'h03, 8'h42);       // select with ATN
	end
endtask

task select_atn6_target;
	input [2:0] target;
	input [7:0] c0, c1, c2, c3, c4, c5;
	begin
		esp_wr8(6'h02, 8'h80);
		esp_wr8(6'h02, c0); esp_wr8(6'h02, c1);
		esp_wr8(6'h02, c2); esp_wr8(6'h02, c3);
		esp_wr8(6'h02, c4); esp_wr8(6'h02, c5);
		esp_wr8(6'h04, {5'd0, target});
		esp_wr8(6'h03, 8'h42);
	end
endtask

task select_atn10;
	input [7:0] c0, c1, c2, c3, c4, c5, c6, c7, c8, c9;
	begin
		esp_wr8(6'h02, 8'h80);
		esp_wr8(6'h02, c0);
		esp_wr8(6'h02, c1);
		esp_wr8(6'h02, c2);
		esp_wr8(6'h02, c3);
		esp_wr8(6'h02, c4);
		esp_wr8(6'h02, c5);
		esp_wr8(6'h02, c6);
		esp_wr8(6'h02, c7);
		esp_wr8(6'h02, c8);
		esp_wr8(6'h02, c9);
		esp_wr8(6'h04, 8'h00);
		esp_wr8(6'h03, 8'h42);
	end
endtask

task select_atn10_target;
	input [2:0] target;
	input [7:0] c0, c1, c2, c3, c4, c5, c6, c7, c8, c9;
	begin
		esp_wr8(6'h02, 8'h80);
		esp_wr8(6'h02, c0); esp_wr8(6'h02, c1); esp_wr8(6'h02, c2);
		esp_wr8(6'h02, c3); esp_wr8(6'h02, c4); esp_wr8(6'h02, c5);
		esp_wr8(6'h02, c6); esp_wr8(6'h02, c7); esp_wr8(6'h02, c8);
		esp_wr8(6'h02, c9);
		esp_wr8(6'h04, {5'd0, target});
		esp_wr8(6'h03, 8'h42);
	end
endtask

task select_atn12_target;
	input [2:0] target;
	input [7:0] c0, c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, c11;
	begin
		esp_wr8(6'h02, 8'h80);
		esp_wr8(6'h02, c0); esp_wr8(6'h02, c1);  esp_wr8(6'h02, c2);
		esp_wr8(6'h02, c3); esp_wr8(6'h02, c4);  esp_wr8(6'h02, c5);
		esp_wr8(6'h02, c6); esp_wr8(6'h02, c7);  esp_wr8(6'h02, c8);
		esp_wr8(6'h02, c9); esp_wr8(6'h02, c10); esp_wr8(6'h02, c11);
		esp_wr8(6'h04, {5'd0, target});
		esp_wr8(6'h03, 8'h42);
	end
endtask

// ICCS + message accepted, returns the status byte
task finish_command;
	output [7:0] sts;
	reg [7:0] v;
	begin
		esp_wr8(6'h03, 8'h11);       // initiator command complete
		wait_irq;
		read_intr(v);
		esp_rd8(6'h02, sts);         // status byte from the FIFO
		esp_rd8(6'h02, v);           // message byte (command complete)
		esp_wr8(6'h03, 8'h12);       // message accepted
		wait_irq;
		read_intr(v);
		check(v == 8'h20, "message accepted: disconnected interrupt");
	end
endtask

// DMA transfer info for n bytes into memory at "base"
task ti_dma_in;
	input [16:0] n;
	input [31:0] base;
	input [31:0] limit;
	begin
		ini_wr32(base);              // next and internal-buffer reset
		ptr_wr32(6'h14, limit);      // limit
		csr_cmd(8'h15);              // RESET | DEV2M | SETENABLE
		esp_wr8(6'h00, n[7:0]);      // transfer count low
		esp_wr8(6'h01, n[15:8]);     // transfer count high
		esp_wr8(6'h03, 8'h90);       // transfer info, DMA
		wait_irq;
	end
endtask

// ESPCTRL_FLUSH drains one padded longword per write on an enabled DEV2M
// channel.  Keep the wait bounded independently of DMA-complete, since a
// short response normally leaves next below the programmed channel limit.
task flush_dma_in_words;
	input integer words;
	integer fw;
	begin
		for (fw = 0; fw < words; fw = fw + 1) begin
			esp_wr8(6'h20, 8'h34);
			repeat (12) @(posedge clk);
		end
		esp_wr8(6'h20, 8'h30);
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

//----------------------------------------------------------------------------
// NeXTSTEP 3.3 (sdmach) sc driver model for a raw-device write, from the
// install CD kernel's disassembly (dma_start/dma_intr/dma_abort and the
// 53C90 chip-state handlers), on a board whose DMA chip reads 0x139 -
// which is what SCR1 board type 2, the NeXTcube, makes the kernel choose.
//----------------------------------------------------------------------------

reg [31:0] k_seg_start [0:3];
reg [31:0] k_seg_end   [0:3];
integer    k_nseg = 0;        // segments in the list
integer    k_armed = 0;       // segments handed to the channel so far
integer    k_dma_irqs = 0;    // DMA completion interrupts serviced
integer    k_late = 25;       // clocks before the DMA interrupt is serviced
integer    k_after_run_out = 0;  // 1 = service only once the channel is disabled
integer    k_restarts = 0;    // chains restarted through dma_start
integer    k_final = 0;       // completions that reset the channel
reg [31:0] k_csr, k_nxt;
integer    ki;

task csr_rd32;
	output [31:0] v;
	begin
		@(posedge clk);
		sel_csr <= 1; addr <= 6'h00; we <= 0; be <= 2'b11;
		@(posedge clk);
		#1 v[31:16] = rdata;
		addr <= 6'h02;
		@(posedge clk);
		#1 v[15:0] = rdata;
		sel_csr <= 0;
		@(posedge clk);
	end
endtask

task ini_rd32;
	output [31:0] v;
	begin
		@(posedge clk);
		sel_ini <= 1; addr <= 6'h00; we <= 0; be <= 2'b11;
		@(posedge clk);
		#1 v[31:16] = rdata;
		addr <= 6'h02;
		@(posedge clk);
		#1 v[15:0] = rdata;
		sel_ini <= 0;
		@(posedge clk);
	end
endtask

task ram_put;
	input [31:0] a;
	input [7:0] b;
	begin
		case (a[1:0])
			2'd0: ram[a[15:2]][31:24] = b;
			2'd1: ram[a[15:2]][23:16] = b;
			2'd2: ram[a[15:2]][15:8]  = b;
			2'd3: ram[a[15:2]][7:0]   = b;
		endcase
	end
endtask

// dma_start(): RESET, the first segment through the INIT register, LIMIT,
// the saved next/limit copies, the second segment into START/STOP and its
// saved copies, SETENABLE|SETSUPDATE.  On a 0x139 chip every pointer
// register is read back and rewritten until it matches - a register that
// never reads back what was written keeps the kernel in that loop with
// interrupts masked, so a mismatch here is a machine freeze.
task k_dma_start;
	reg [31:0] rb;
	begin
		csr_cmd(8'h10);
		ini_wr32(k_seg_start[0]);
		ini_rd32(rb);
		check(rb == k_seg_start[0], "sdmach write: INIT reads back what was written");
		ptr_wr32(6'h14, k_seg_end[0]);
		rd_ptr32(6'h14, rb);
		check(rb == k_seg_end[0], "sdmach write: LIMIT reads back what was written");
		sptr_wr32(6'h00, k_seg_start[0]);
		sptr_wr32(6'h04, k_seg_end[0]);
		sptr_rd32(6'h00, rb);
		check(rb == k_seg_start[0], "sdmach write: saved NEXT reads back what was written");
		sptr_rd32(6'h04, rb);
		check(rb == k_seg_end[0], "sdmach write: saved LIMIT reads back what was written");
		k_armed = 1;
		if (k_nseg > 1) begin
			ptr_wr32(6'h18, k_seg_start[1]);
			ptr_wr32(6'h1C, k_seg_end[1]);
			rd_ptr32(6'h18, rb);
			check(rb == k_seg_start[1], "sdmach write: START reads back what was written");
			rd_ptr32(6'h1C, rb);
			check(rb == k_seg_end[1], "sdmach write: STOP reads back what was written");
			sptr_wr32(6'h08, k_seg_start[1]);
			sptr_wr32(6'h0C, k_seg_end[1]);
			k_armed = 2;
			csr_cmd(8'h03);
		end
		else csr_cmd(8'h01);
	end
endtask

// dma_intr(): ENABLE|COMPLETE is a chained segment done with the channel
// already on the next one - hand it the one after that (SETSUPDATE|
// CLRCOMPLETE) or just CLRCOMPLETE; anything else is the last completion,
// which reads NEXT and RESETs the channel at once, before the ESP's own
// transfer-complete interrupt has been raised.
task k_dma_intr;
	begin
		k_dma_irqs = k_dma_irqs + 1;
		csr_rd32(k_csr);
		if ((k_csr & 32'h0b000000) == 32'h09000000) begin
			if (k_armed < k_nseg) begin
				ptr_wr32(6'h18, k_seg_start[k_armed]);
				ptr_wr32(6'h1C, k_seg_end[k_armed]);
				sptr_wr32(6'h08, k_seg_start[k_armed]);
				sptr_wr32(6'h0C, k_seg_end[k_armed]);
				k_armed = k_armed + 1;
				csr_cmd(8'h0A);
			end
			else csr_cmd(8'h08);
		end
		else if (k_armed < k_nseg) begin
			// COMPLETE without ENABLE and segments still queued: the
			// channel ran out before the driver could arm the next one.
			// The SCSI channel's dma flags carry bit 2, so dma_intr
			// recovers by calling dma_start again from the remaining
			// segment rather than finishing the transfer.
			k_restarts = k_restarts + 1;
			k_seg_start[0] = k_seg_start[k_armed];
			k_seg_end[0]   = k_seg_end[k_armed];
			k_nseg = k_nseg - k_armed;
			for (ki = 1; ki < k_nseg; ki = ki + 1) begin
				k_seg_start[ki] = k_seg_start[k_armed + ki];
				k_seg_end[ki]   = k_seg_end[k_armed + ki];
			end
			k_dma_start;
		end
		else begin
			rd_ptr32(6'h10, k_nxt);
			csr_cmd(8'h10);
			k_final = k_final + 1;
		end
	end
endtask

// the driver sleeps until the ESP interrupts; dma_intr runs from the
// channel's own interrupt meanwhile, after a realistic dispatch latency
task k_wait_esp;
	integer n;
	integer nn;
	begin
		n = 0;
		while (!int_scsi && n < 4000000) begin
			@(posedge clk);
			n = n + 1;
			if (int_scsi_dma) begin
				if (k_after_run_out) begin
					// Let the channel drain whatever it was chained
					// into, so the driver arms the next segment only
					// after the channel has already run out - the race
					// the driver's dma-flag bit 2 exists to recover.
					nn = 0;
					while (int_scsi_dma && dut.d_csr[0] &&
					       !int_scsi && nn < 400000) begin
						@(posedge clk);
						nn = nn + 1;
					end
				end
				repeat (k_late) @(posedge clk);
				k_dma_intr;
			end
		end
		if (!int_scsi) begin
			$display("FAIL: sdmach write: ESP never interrupted (scsi_timer would fire)");
			errors = errors + 1;
		end
	end
endtask

localparam BUF = 32'h00002000;
localparam BUF2 = 32'h00003000;

integer i, s;
reg [7:0] v, sts;
reg [31:0] d;
reg [7:0] intr;
reg ok;
reg [9:0] fifo_race_pos;
integer ti_i, ti_j;
reg ti_ok;
reg [16:0] fifo_race_count;

initial begin
	repeat (10) @(posedge clk);
	reset = 0;
	repeat (10) @(posedge clk);

	// mount an 8 block disk image
	img_size = DISK_BLOCKS*512;
	img_mounted = 1;
	@(posedge clk);
	img_mounted = 0;
	repeat (50) @(posedge clk);

	// Enable ESP interrupts and the external memory-DMA path.
	esp_wr8(6'h20, 8'h30);

	// The four undocumented ESP registers have a fixed readback in the
	// reference (0x0c is confirmed on hardware), rather than open-bus zero.
	ok = 1;
	for (i = 12; i < 16; i = i + 1) begin
		esp_rd8(i[5:0], v);
		if (v != 8'h01) ok = 0;
	end
	check(ok, "unknown ESP registers 0x0c..0x0f read as one");

	// Both DMA buffer-initialization paths clear the ESP DMA FIFO state and
	// DMA Init retains the low-nibble offset used by the real 16-byte buffer.
	esp_wr8(6'h21, 8'hC0);
	csr_cmd(8'h20);                         // DMA_INITBUF
	esp_rd8(6'h21, v);
	check(v == 0, "DMA INITBUF clears the ESP FIFO status");
	esp_wr8(6'h21, 8'hC0);
	ini_wr32(BUF);
	esp_rd8(6'h21, v);
	check(v == 0, "DMA init-register write clears the ESP FIFO status");
	ini_wr32(BUF + 32'd4);
	@(posedge clk);
	check(dut.dma_buf_fill == 4,
	      "DMA init-register write seeds the internal-buffer offset");
	csr_cmd(8'h20);
	@(posedge clk);
	check(dut.dma_buf_fill == 0, "DMA INITBUF clears the internal-buffer offset");

	// A two-byte response remains only in the internal DMA buffer.  FLUSH is
	// a no-op while disabled or in M2DEV, then DEV2M pads it to a longword,
	// writes it, advances next, and empties the residual buffer.
	ram[BUF >> 2] = 32'hDEADBEEF;
	select_atn6(8'h03, 0, 0, 0, 8'd2, 0);
	wait_irq; read_intr(intr);
	ini_wr32(BUF);
	ptr_wr32(6'h14, BUF + 32'd16);
	csr_cmd(8'h15);
	esp_wr8(6'h21, 8'h95);
	esp_wr8(6'h00, 8'd2);
	esp_wr8(6'h01, 8'h00);
	esp_wr8(6'h03, 8'h90);
	wait_irq; read_intr(intr);
	check(dut.d_next == BUF && ram[BUF >> 2] == 32'hDEADBEEF,
	      "short DMA data in retains bytes until FLUSH");
	csr_cmd(8'h14);                        // reset/disabled, DEV2M latched
	esp_wr8(6'h20, 8'h34);
	repeat (12) @(posedge clk);
	check(dut.d_next == BUF && dut.dma_buf_fill == 2,
	      "DMA FLUSH is a no-op while the channel is disabled");
	csr_cmd(8'h01);                        // enabled, memory-to-device
	esp_wr8(6'h20, 8'h34);
	repeat (12) @(posedge clk);
	check(dut.d_next == BUF && dut.dma_buf_fill == 2,
	      "DMA FLUSH is a no-op in memory-to-device direction");
	csr_cmd(8'h05);                        // enabled, device-to-memory
	flush_dma_in_words(1);
	esp_rd8(6'h21, v);
	check(dut.d_next == BUF + 4 && ram[BUF >> 2] == 32'h70000000,
	      "active DEV2M FLUSH pads, writes, and advances one longword");
	check(dut.dma_buf_fill == 0 && v == 8'h95,
	      "active DEV2M FLUSH empties residual bytes without toggling status");
	finish_command(sts);
	check(sts == 0, "short flushed data-in probe completes normally");
	csr_cmd(8'h30);                        // reset and initialize shared DMA

	// FLUSH is a standalone DMA-channel operation even when no ESP transfer
	// is awaiting a residual drain.  The reference pads an empty buffer to one
	// zero longword and returns without entering esp_transfer_done().
	ram[BUF >> 2] = 32'hDEADBEEF;
	ini_wr32(BUF);
	ptr_wr32(6'h14, BUF + 32'd16);
	csr_cmd(8'h15);
	flush_dma_in_words(1);
	repeat (150) @(posedge clk);
	check(dut.d_next == BUF + 4 && ram[BUF >> 2] == 32'h00000000,
	      "empty active DEV2M FLUSH writes exactly one padded longword");
	check(!int_scsi && dut.xst == 0,
	      "empty active DEV2M FLUSH does not start ESP transfer completion");
	csr_cmd(8'h30);

	// Previous toggles the ESP DMA FIFO state after each complete 16-byte
	// external-DMA buffer handoff.  Split an aligned 32-byte INQUIRY into
	// two channel segments.  dma.c's next<=limit loop fills the second
	// buffer before reporting the first channel completion.
	for (i = 0; i < 8; i = i + 1) ram[(BUF >> 2) + i] = 32'hDEADBEEF;
	select_atn6(8'h12, 0, 0, 0, 8'd32, 0);
	wait_irq; read_intr(intr);
	ini_wr32(BUF);
	ptr_wr32(6'h14, BUF + 32'd16);
	csr_cmd(8'h15);                    // RESET | DEV2M | SETENABLE
	esp_wr8(6'h21, 8'h15);            // lower status bits must survive
	esp_wr8(6'h00, 8'd32);
	esp_wr8(6'h01, 8'h00);
	esp_wr8(6'h03, 8'h90);
	wait_dma_complete;
	repeat (150) @(posedge clk);
	esp_rd8(6'h21, v);
	check(v == 8'hD5,
	      "DMA data in: limit equality prefetches the second 16-byte buffer");
	esp_rd8(6'h00, v);
	esp_rd8(6'h04, sts);
	check(v == 0 && sts[4] && sts[2:0] == 3'd3 && int_scsi,
	      "DMA data in: prefetch consumes the ESP count and reaches status");
	check(ram_byte(BUF + 8) == "P" && ram_byte(BUF + 15) == "s" &&
	      ram[(BUF >> 2) + 4] == 32'hDEADBEEF,
	      "DMA data in: prefetched second buffer is not yet in RAM");
	ptr_wr32(6'h14, BUF + 32'd32);
	csr_cmd(8'h0D);                    // DEV2M | clear complete | re-enable
	@(posedge clk);                    // observe completion low before re-waiting
	wait_dma_complete;
	wait_irq; read_intr(intr);
	esp_rd8(6'h21, v);
	check(v == 8'h55,
	      "DMA data in: draining the prefetched buffer selects state 0x40");
	check(ram_byte(BUF + 16) == "H" && ram_byte(BUF + 17) == "D" &&
	      ram_byte(BUF + 18) == "D" && ram_byte(BUF + 31) == " ",
	      "DMA data in: rearm drains retained bytes without re-reading target");
	csr_cmd(8'h0C);
	finish_command(sts);
	check(sts == 0, "DMA FIFO-state data-in probe completes normally");

	// Memory-to-device DMA fills a complete 16-byte internal buffer before
	// presenting bytes to the target.  A two-byte ESP count must retain the
	// other fourteen; the next TI consumes bytes 2 and 3 without fetching a
	// new memory word or skipping ahead.
	for (i = 0; i < 32; i = i + 1) begin
		case (i[1:0])
			0: ram[((BUF2 + i) >> 2)][31:24] = 8'h10 + i[7:0];
			1: ram[((BUF2 + i) >> 2)][23:16] = 8'h10 + i[7:0];
			2: ram[((BUF2 + i) >> 2)][15:8]  = 8'h10 + i[7:0];
			3: ram[((BUF2 + i) >> 2)][7:0]   = 8'h10 + i[7:0];
		endcase
	end
	select_atn6(8'h0A, 0, 0, 0, 8'h01, 0);
	wait_irq; read_intr(intr);
	ini_wr32(BUF2);
	ptr_wr32(6'h14, BUF2 + 32'd16);
	csr_cmd(8'h11);
	esp_wr8(6'h00, 8'd2);
	esp_wr8(6'h01, 8'h00);
	esp_wr8(6'h03, 8'h90);
	repeat (800) @(posedge clk);
	check(int_scsi_dma && dut.d_next == BUF2 + 32'd16,
	      "short DMA data out preloads one complete internal buffer");
	wait_irq; read_intr(intr);
	esp_rd8(6'h21, v);
	check(v == 8'h40, "short DMA data out selects the first buffer state");
	ptr_wr32(6'h14, BUF2 + 32'd32);
	csr_cmd(8'h09);
	esp_wr8(6'h00, 8'd2);
	esp_wr8(6'h01, 8'h00);
	esp_wr8(6'h03, 8'h90);
	wait_irq; read_intr(intr);
	esp_rd8(6'h21, v);
	check(dut.d_next == BUF2 + 32'd16 && dut.dbuf[0] == 8'h10 &&
	      dut.dbuf[1] == 8'h11 && dut.dbuf[2] == 8'h12 &&
	      dut.dbuf[3] == 8'h13,
	      "next DMA TI drains residual bytes without another memory fetch");
	check(v == 8'hC0, "residual DMA data out revisits the full buffer state");
	// Abort this deliberately short WRITE before it reaches the disk image.
	esp_wr8(6'h03, 8'h03);
	wait_irq; read_intr(intr);
	csr_cmd(8'h30);

	// Exercise the memory-to-device direction as well.  The first two
	// segments expose the transitions; the final segment completes the
	// ordinary full-sector WRITE without changing its data path.
	for (i = 0; i < 128; i = i + 1)
		ram[(BUF2 >> 2) + i] = 32'hA55AC33C;
	select_atn6(8'h0A, 0, 0, 0, 8'h01, 0);
	wait_irq; read_intr(intr);
	ini_wr32(BUF2);
	ptr_wr32(6'h14, BUF2 + 32'd16);
	csr_cmd(8'h11);
	esp_wr8(6'h00, 8'h00);
	esp_wr8(6'h01, 8'h02);
	esp_wr8(6'h03, 8'h90);
	wait_dma_complete;
	esp_rd8(6'h21, v);
	check(v == 8'h40, "DMA data out: first 16-byte handoff selects state 0x40");
	ptr_wr32(6'h14, BUF2 + 32'd32);
	csr_cmd(8'h09);
	@(posedge clk);
	wait_dma_complete;
	esp_rd8(6'h21, v);
	check(v == 8'hC0, "DMA data out: second 16-byte handoff selects state 0xC0");
	ptr_wr32(6'h14, BUF2 + 32'd512);
	csr_cmd(8'h09);
	wait_irq; read_intr(intr);
	check(intr == 8'h10, "DMA FIFO-state data-out probe reaches transfer count zero");
	ok = 1;
	for (i = 0; i < 512; i = i + 1)
		if (disk[i] !== ((i[1:0] == 0) ? 8'hA5 :
		                  (i[1:0] == 1) ? 8'h5A :
		                  (i[1:0] == 2) ? 8'hC3 : 8'h3C)) ok = 0;
	check(ok, "DMA FIFO-state data-out probe writes the sector byte exact");
	csr_cmd(8'h08);
	finish_command(sts);
	check(sts == 0, "DMA FIFO-state data-out probe completes normally");
	for (i = 0; i < 512; i = i + 1) disk[i] = pat(0, i);

	// Command bit 7 loads the ESP counter, but DMA control bit 4 chooses
	// external memory DMA versus the ESP's own FIFO.  With MODE_DMA clear,
	// a 16-byte INQUIRY must fill the FIFO and leave RAM untouched.
	esp_wr8(6'h20, 8'h20);
	for (i = 0; i < 4; i = i + 1) ram[(BUF >> 2) + i] = 32'hDEADBEEF;
	select_atn6(8'h12, 0, 0, 0, 8'd16, 0);
	wait_irq; read_intr(intr);
	ptr_wr32(6'h10, BUF);
	ptr_wr32(6'h14, BUF + 16);
	csr_cmd(8'h11);
	esp_wr8(6'h21, 8'h2A);
	esp_wr8(6'h00, 8'd16);
	esp_wr8(6'h01, 8'h00);
	esp_wr8(6'h03, 8'h90);
	wait_irq; read_intr(intr);
	esp_rd8(6'h07, v);
	check(intr == 8'h10 && v == 8'd16,
	      "DMA-tagged TI uses the ESP FIFO when MODE_DMA is clear");
	esp_rd8(6'h21, v);
	check(v == 8'h2A, "FIFO-routed data in does not toggle DMA FIFO state");
	check(ram[(BUF >> 2)] == 32'hDEADBEEF &&
	      ram[(BUF >> 2) + 1] == 32'hDEADBEEF &&
	      ram[(BUF >> 2) + 2] == 32'hDEADBEEF &&
	      ram[(BUF >> 2) + 3] == 32'hDEADBEEF,
	      "FIFO-mode transfer leaves the memory DMA window untouched");
	ok = 1;
	for (i = 0; i < 16; i = i + 1) begin
		esp_rd8(6'h02, v);
		if ((i == 0 && v != 8'h00) || (i == 8 && v != "P") ||
		    (i == 15 && v != "s")) ok = 0;
	end
	check(ok, "FIFO-mode inquiry returns the target bytes through ESP FIFO");
	finish_command(sts);
	check(sts == 0, "FIFO-mode inquiry completes normally");

	// Exercise the other FIFO-DMA direction for a complete disk sector.
	// Keep a valid memory-DMA descriptor armed as a canary: MODE_DMA is
	// clear, so every byte must instead be consumed from the ESP FIFO.
	for (i = 0; i < 128; i = i + 1)
		ram[(BUF2 >> 2) + i] = 32'hDEADBEEF;
	select_atn6(8'h0A, 0, 0, 0, 8'h01, 0);
	wait_irq; read_intr(intr);
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd0, "FIFO-mode write enters data out phase");
	ptr_wr32(6'h10, BUF2);
	ptr_wr32(6'h14, BUF2 + 32'd512);
	csr_cmd(8'h11);
	esp_wr8(6'h21, 8'h2B);
	esp_wr8(6'h00, 8'h00);
	esp_wr8(6'h01, 8'h02);
	esp_wr8(6'h03, 8'h90);
	// The target models its initial sector latency before accepting bytes.
	// Bound that wait, then stream 32 FIFO-sized chunks one byte at a time;
	// the engine drains between register writes, so no FIFO overflow is used.
	repeat (400) @(posedge clk);
	check(dut.gap_us == 0, "FIFO-mode write initial sector delay expires");
	for (s = 0; s < 32; s = s + 1)
		for (i = 0; i < 16; i = i + 1)
			esp_wr8(6'h02, 8'h5A ^ {s[3:0], i[3:0]});
	wait_irq; read_intr(intr);
	check(intr == 8'h10,
	      "FIFO-mode write transfer count zero requests bus service");
	esp_rd8(6'h21, v);
	check(v == 8'h2B, "FIFO-routed data out does not toggle DMA FIFO state");
	ok = 1;
	for (i = 0; i < 128; i = i + 1)
		if (ram[(BUF2 >> 2) + i] !== 32'hDEADBEEF) ok = 0;
	check(ok, "FIFO-mode write leaves the memory DMA window untouched");
	ok = 1;
	for (i = 0; i < 512; i = i + 1)
		if (disk[i] !== (8'h5A ^ i[7:0])) ok = 0;
	check(ok, "FIFO-mode write streams all 512 bytes to the disk image");
	finish_command(sts);
	check(sts == 0, "FIFO-mode write completes normally");
	for (i = 0; i < 512; i = i + 1) disk[i] = pat(0, i);
	esp_wr8(6'h20, 8'h30);

	// CPU FIFO accesses and an ESP I/O event can land on the same clock.
	// The C model serializes those calls; use CPU priority here and require
	// the engine to retry, rather than allowing two nonblocking helper calls
	// to update the FIFO from the same stale count.
	esp_wr8(6'h20, 8'h20);                 // FIFO-routed DMA
	select_atn6(8'h12, 0, 0, 0, 8'd32, 0);
	wait_irq; read_intr(intr);
	esp_wr8(6'h00, 8'd17);
	esp_wr8(6'h01, 8'h00);
	esp_wr8(6'h03, 8'h90);
	i = 0;
	while (dut.fifoflags != 5'd16 && i < 2000) begin
		@(posedge clk); i = i + 1;
	end
	check(dut.fifoflags == 5'd16,
	      "FIFO collision DI probe fills the controller FIFO");
	esp_rd8(6'h02, v);                     // make room for byte 16
	while (dut.xst != 5'd27) @(negedge clk); // X_FDI_GET
	fifo_race_pos = dut.buf_pos;
	fifo_race_count = dut.counter;
	// Align a CPU FIFO read with the engine's attempted push.
	sel_esp = 1; addr = 6'h02; we = 0; be = 2'b10; wdata = 0;
	@(posedge clk); #1;
	check(dut.buf_pos == fifo_race_pos &&
	      dut.counter == fifo_race_count && dut.fifoflags == 5'd14,
	      "simultaneous DI push/CPU read gives CPU priority and retries engine");
	sel_esp = 0; be = 0;
	repeat (4) @(posedge clk);
	check(dut.buf_pos == fifo_race_pos + 1'd1 &&
	      dut.counter == fifo_race_count - 1'd1 && dut.fifoflags == 5'd15,
	      "deferred DI FIFO push completes once after the CPU read");
	esp_wr8(6'h03, 8'h02);                 // abort the short probe
	repeat (8) @(posedge clk);

	select_atn6(8'h0A, 0, 0, 0, 8'h01, 0);
	wait_irq; read_intr(intr);
	esp_wr8(6'h02, 8'h31);                 // oldest target byte
	esp_wr8(6'h00, 8'd1);
	esp_wr8(6'h01, 8'h00);
	esp_wr8(6'h03, 8'h90);
	while (!(dut.xst == 5'd28 && dut.gap_us == 0 &&
	         dut.fifoflags == 1)) @(negedge clk); // X_FDO
	fifo_race_pos = dut.buf_pos;
	fifo_race_count = dut.counter;
	// Align a CPU append with the engine's attempted pop.
	sel_esp = 1; addr = 6'h02; we = 1; be = 2'b10; wdata = 16'hA200;
	@(posedge clk); #1;
	check(dut.buf_pos == fifo_race_pos &&
	      dut.counter == fifo_race_count && dut.fifoflags == 5'd2,
	      "simultaneous DO pop/CPU write gives CPU priority and retries engine");
	sel_esp = 0; we = 0; be = 0;
	repeat (3) @(posedge clk);
	check(dut.buf_pos == fifo_race_pos + 1'd1 && dut.counter == 0 &&
	      dut.fifoflags == 1 && dut.dbuf[fifo_race_pos[8:0]] == 8'h31,
	      "deferred DO FIFO pop consumes the original oldest byte once");
	esp_wr8(6'h03, 8'h02);
	repeat (8) @(posedge clk);
	csr_cmd(8'h30);

	// MODE_DMA is sampled on each reference I/O event, not latched by TI.
	// Begin an INQUIRY through the FIFO, then switch to external DMA while
	// the full FIFO is stalled.  Its queued bytes must reach RAM first.
	esp_wr8(6'h20, 8'h20);
	for (i = 0; i < 8; i = i + 1) ram[(BUF >> 2) + i] = 32'hDEADBEEF;
	select_atn6(8'h12, 0, 0, 0, 8'd32, 0);
	wait_irq; read_intr(intr);
	ini_wr32(BUF);
	ptr_wr32(6'h14, BUF + 32'd32);
	csr_cmd(8'h15);
	esp_wr8(6'h00, 8'd32);
	esp_wr8(6'h01, 8'h00);
	esp_wr8(6'h03, 8'h90);
	i = 0;
	while (dut.fifoflags != 5'd16 && i < 2000) begin
		@(posedge clk); i = i + 1;
	end
	check(dut.fifoflags == 5'd16 && dut.counter == 17'd16,
	      "live MODE_DMA DI probe stalls with sixteen queued bytes");
	esp_wr8(6'h20, 8'h30);                 // switch route while TI is active
	i = 0;
	while (!int_scsi && i < 5000) begin
		@(posedge clk); i = i + 1;
	end
	check(int_scsi && dut.counter == 0 && dut.fifoflags == 0,
	      "live MODE_DMA switch drains FIFO and completes the active TI");
	check(ram_byte(BUF) == 8'h00 && ram_byte(BUF + 8) == "P" &&
	      ram_byte(BUF + 15) == "s" && ram_byte(BUF + 16) == "H" &&
	      ram_byte(BUF + 31) == " ",
	      "live MODE_DMA DI preserves FIFO-first target byte order");
	if (int_scsi) begin
		read_intr(intr);
		csr_cmd(8'h0C);
		finish_command(sts);
	end
	else begin
		esp_wr8(6'h03, 8'h02);
		repeat (8) @(posedge clk);
		csr_cmd(8'h30);
	end

	// Data-out always consumes controller-FIFO bytes before invoking the
	// external DMA channel, even when MODE_DMA was already set at TI start.
	ram[(BUF2 >> 2)] = 32'h11121314;
	ram[(BUF2 >> 2) + 1] = 32'h15161718;
	ram[(BUF2 >> 2) + 2] = 32'h191A1B1C;
	ram[(BUF2 >> 2) + 3] = 32'h1D1E1F20;
	select_atn6(8'h0A, 0, 0, 0, 8'h01, 0);
	wait_irq; read_intr(intr);
	esp_wr8(6'h02, 8'hA0); esp_wr8(6'h02, 8'hA1);
	esp_wr8(6'h02, 8'hA2); esp_wr8(6'h02, 8'hA3);
	ini_wr32(BUF2);
	ptr_wr32(6'h14, BUF2 + 32'd16);
	csr_cmd(8'h11);
	esp_wr8(6'h00, 8'd8);
	esp_wr8(6'h01, 8'h00);
	esp_wr8(6'h03, 8'h90);
	i = 0;
	while (!int_scsi && i < 5000) begin
		@(posedge clk); i = i + 1;
	end
	check(int_scsi && dut.counter == 0 && dut.fifoflags == 0,
	      "external data-out drains the controller FIFO before RAM");
	check(dut.dbuf[0] == 8'hA0 && dut.dbuf[1] == 8'hA1 &&
	      dut.dbuf[2] == 8'hA2 && dut.dbuf[3] == 8'hA3 &&
	      dut.dbuf[4] == 8'h11 && dut.dbuf[5] == 8'h12 &&
	      dut.dbuf[6] == 8'h13 && dut.dbuf[7] == 8'h14,
	      "external data-out target stream is FIFO bytes followed by RAM bytes");
	if (int_scsi) read_intr(intr);
	esp_wr8(6'h03, 8'h02);                 // abort before sector commit
	repeat (8) @(posedge clk);
	csr_cmd(8'h30);

	// The command register is dual ranked.  TI remains active; the first
	// queued NOP is overwritten by ICCS, setting GE.  Acknowledging TI's
	// interrupt must then launch the newest pending command.
	esp_wr8(6'h20, 8'h30);
	select_atn6(8'h12, 0, 0, 0, 8'd16, 0);
	wait_irq; read_intr(intr);
	ini_wr32(BUF);
	ptr_wr32(6'h14, BUF + 32'd16);
	csr_cmd(8'h15);
	esp_wr8(6'h00, 8'd16);
	esp_wr8(6'h01, 8'h00);
	esp_wr8(6'h03, 8'h90);                 // active, delayed by gap_us
	esp_wr8(6'h03, 8'h00);                 // first pending command
	esp_wr8(6'h03, 8'h11);                 // replace pending and set GE
	wait_irq;
	esp_rd8(6'h04, v);
	check(v[7] && v[6], "third ESP command overwrites pending rank and sets GE");
	esp_rd8(6'h03, v);
	check(v == 8'h90, "queued commands do not replace the active command rank");
	read_intr(intr);
	check(intr == 8'h10, "delayed DMA TI completes before its queued command");
	if (intr == 8'h10) begin
		// Let the interrupt-read side effects settle before waiting for the
		// newly promoted ICCS command; otherwise int_scsi is still the old
		// asserted value in this NBA slot.
		@(negedge clk);
		wait_irq; read_intr(intr);
		check(intr == 8'h08,
		      "interrupt acknowledge launches replacement pending ICCS");
		esp_rd8(6'h02, sts);
		esp_rd8(6'h02, v);
		check(sts == 0 && v == 0,
		      "queued ICCS returns target status and command-complete message");
		esp_wr8(6'h03, 8'h12);
		wait_irq; read_intr(intr);
		check(intr == 8'h20,
		      "queued message accepted raises disconnected interrupt");
	end
	else begin
		esp_wr8(6'h03, 8'h02);
		repeat (8) @(posedge clk);
	end
	csr_cmd(8'h30);

	// Illegal commands clear the readable active rank immediately, while
	// retaining the delayed illegal-command interrupt for software to ack.
	esp_wr8(6'h03, 8'h7F);
	esp_rd8(6'h03, v);
	check(v == 0, "illegal ESP opcode clears command register zero");
	wait_irq; read_intr(intr);
	check(intr == 8'h40, "illegal ESP opcode reports INTR_ILL");

	//------------------------------------------------------------
	// TEST UNIT READY
	//------------------------------------------------------------
	select_atn6(8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00);
	wait_irq;
	read_intr(intr);
	check(intr == 8'h18, "select: bus service and function complete");
	esp_rd8(6'h03, v);
	check(v == 8'h00, "select completion clears the ESP command register");
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd3, "test unit ready: status phase");
	// PIO status and message input each deliver one byte and their own
	// cause. Reading a status byte advances to message-in.
	esp_wr8(6'h03, 8'h10);
	wait_irq; read_intr(intr);
	esp_rd8(6'h02, sts);
	esp_rd8(6'h04, v);
	check(intr == 8'h10 && sts == 0 && v[2:0] == 7,
	      "PIO status returns GOOD with BS and advances to message in");
	esp_wr8(6'h03, 8'h10);
	wait_irq; read_intr(intr);
	esp_rd8(6'h02, v);
	check(intr == 8'h08 && v == 0, "PIO command-complete message returns FC");
	esp_wr8(6'h03, 8'h12);
	wait_irq; read_intr(intr);
	check(intr == 8'h20, "accepting the PIO completion message disconnects");

	//------------------------------------------------------------
	// INQUIRY, 54 bytes via DMA
	//------------------------------------------------------------
	select_atn6(8'h12, 8'h00, 8'h00, 8'h00, 8'd54, 8'h00);
	wait_irq;
	read_intr(intr);
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd1, "inquiry: data in phase");
	for (i = 0; i < 16; i = i + 1) ram[(BUF >> 2) + i] = 32'hDEADBEEF;
	ti_dma_in(17'd54, BUF, BUF + 32'd64);
	read_intr(intr);
	check(intr == 8'h10, "inquiry: transfer count zero requests bus service");
	esp_rd8(6'h04, v);
	check(v[4], "inquiry: transfer count zero");
	check(v[2:0] == 3'd3, "inquiry: final data byte advances to status phase");
	check(dut.d_next == BUF + 32'd48 &&
	      ram[(BUF >> 2) + 12] == 32'hDEADBEEF,
	      "inquiry: DMA retains the final six bytes at the 48-byte boundary");
	flush_dma_in_words(1);
	check(dut.d_next == BUF + 32'd52 &&
	      ram[(BUF >> 2) + 12] == 32'h00000000 &&
	      ram[(BUF >> 2) + 13] == 32'hDEADBEEF,
	      "inquiry: first FLUSH drains four retained bytes");
	flush_dma_in_words(1);
	check(dut.d_next == BUF + 32'd56 &&
	      ram[(BUF >> 2) + 13] == 32'h00000000 &&
	      ram[(BUF >> 2) + 14] == 32'hDEADBEEF,
	      "inquiry: second FLUSH pads the final two bytes and stops at 56");
	check(ram_byte(BUF+8)  == "P" && ram_byte(BUF+9)  == "r" &&
	      ram_byte(BUF+15) == "s", "inquiry: vendor Previous");
	check(ram_byte(BUF+16) == "H" && ram_byte(BUF+17) == "D",
	      "inquiry: model HDD");
	check(ram_byte(BUF+3) == 8'h01 && ram_byte(BUF+32) == "B" &&
	      ram_byte(BUF+53) == 8'h00,
	      "inquiry: SCSI-1 format and reference revision bytes");
	finish_command(sts);
	check(sts == 8'h00, "inquiry: good status");

	//------------------------------------------------------------
	// MODE SENSE parity with the reference disk pages
	//------------------------------------------------------------
	select_atn6(8'h1A, 8'h08, 8'h03, 8'h00, 8'd28, 8'h00);
	wait_irq; read_intr(intr);
	ti_dma_in(17'd28, BUF, BUF + 32'd32); read_intr(intr);
	flush_dma_in_words(3);
	check(ram_byte(BUF) == 8'd27 && ram_byte(BUF+3) == 8,
	      "mode sense: DBD header matches reference");
	check(ram_byte(BUF+4) == 8'h03 && ram_byte(BUF+5) == 8'h16 &&
	      ram_byte(BUF+15) == 8'd32 && ram_byte(BUF+16) == 8'h02 &&
	      ram_byte(BUF+24) == 8'h80,
	      "mode sense: format-device page matches reference");
	finish_command(sts);
	check(sts == 8'h00, "mode sense: page 3 good status");
	select_atn6(8'h1A, 8'h08, 8'h04, 8'h00, 8'd24, 8'h00);
	wait_irq; read_intr(intr);
	ti_dma_in(17'd24, BUF, BUF + 32'd32); read_intr(intr);
	flush_dma_in_words(2);
	check(ram_byte(BUF+6) == 0 && ram_byte(BUF+7) == 0 &&
	      ram_byte(BUF+8) == 1 && ram_byte(BUF+9) == 4,
	      "mode sense: reference 4-head, 32-sector HDD geometry");
	finish_command(sts);

	select_atn6(8'h1A, 8'h00, 8'h40, 8'h00, 8'd64, 8'h00);
	wait_irq; read_intr(intr); finish_command(sts);
	check(sts == 8'h02, "mode sense: changeable values rejected");

	select_atn6(8'h1A, 8'h00, 8'hC0, 8'h00, 8'd64, 8'h00);
	wait_irq; read_intr(intr); finish_command(sts);
	check(sts == 8'h02, "mode sense: saved values rejected");
	select_atn6(8'h03, 0, 0, 0, 0, 0); // allocation zero means four bytes
	wait_irq; read_intr(intr);
	ti_dma_in(17'd4, BUF, BUF + 32'd16); read_intr(intr);
	flush_dma_in_words(1);
	check(ram_byte(BUF+2) == 8'h05,
	      "request sense: saved-values error has illegal-request key");
	finish_command(sts);
	check(sts == 8'h00, "request sense: zero allocation returns four bytes");

	select_atn6(8'h07, 0, 0, 0, 0, 0);
	wait_irq; read_intr(intr); finish_command(sts);
	check(sts == 8'h00, "reassign blocks: accepted as reference no-op");

	//------------------------------------------------------------
	// READ CAPACITY
	//------------------------------------------------------------
	select_atn10(8'h25, 0, 0, 0, 0, 0, 0, 0, 0, 0);
	wait_irq;
	read_intr(intr);
	ti_dma_in(17'd8, BUF, BUF + 32'd16);
	read_intr(intr);
	flush_dma_in_words(2);
	check(ram_byte(BUF+0) == 8'h00 && ram_byte(BUF+1) == 8'h00 &&
	      ram_byte(BUF+2) == 8'h00 && ram_byte(BUF+3) == DISK_BLOCKS - 1,
	      "read capacity: last lba is the block count less one");
	check(ram_byte(BUF+6) == 8'h02 && ram_byte(BUF+7) == 8'h00,
	      "read capacity: blocksize 512");
	finish_command(sts);

	//------------------------------------------------------------
	// READ(6): two blocks from LBA 2
	//------------------------------------------------------------
	select_atn6(8'h08, 8'h00, 8'h00, 8'h02, 8'h02, 8'h00);
	wait_irq;
	read_intr(intr);
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd1, "read: data in phase");
	ti_dma_in(17'd1024, BUF, BUF + 32'd1024);
	read_intr(intr);
	check(intr == 8'h10, "read: transfer count zero requests bus service");
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd3, "read: final data byte advances to status phase");
	check(int_scsi_dma, "read: dma channel complete interrupt");
	csr_cmd(8'h08);              // CLRCOMPLETE
	@(posedge clk);
	check(int_scsi_dma, "read: CLRCOMPLETE retains a stopped channel completion");
	csr_cmd(8'h10);              // RESET acknowledges the stopped channel
	@(posedge clk);
	check(!int_scsi_dma, "read: RESET clears the stopped DMA interrupt");
	ok = 1;
	for (i = 0; i < 1024; i = i + 1)
		if (ram_byte(BUF + i) != pat(2 + i/512, i % 512)) ok = 0;
	check(ok, "read: 1024 bytes match the disk image");
	finish_command(sts);
	check(sts == 8'h00, "read: good status");

	//------------------------------------------------------------
	// WRITE(6): one block to LBA 5
	//------------------------------------------------------------
	for (i = 0; i < 512; i = i + 1) begin
		case (i[1:0])
			0: ram[(BUF2[15:2]) + i/4][31:24] = ~pat(5, i);
			1: ram[(BUF2[15:2]) + i/4][23:16] = ~pat(5, i);
			2: ram[(BUF2[15:2]) + i/4][15:8]  = ~pat(5, i);
			3: ram[(BUF2[15:2]) + i/4][7:0]   = ~pat(5, i);
		endcase
	end
	select_atn6(8'h0A, 8'h00, 8'h00, 8'h05, 8'h01, 8'h00);
	wait_irq;
	read_intr(intr);
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd0, "write: data out phase");
	ptr_wr32(6'h10, BUF2);
	ptr_wr32(6'h14, BUF2 + 32'd512);
	csr_cmd(8'h11);
	esp_wr8(6'h00, 8'h00);
	esp_wr8(6'h01, 8'h02);       // 512 bytes
	esp_wr8(6'h03, 8'h90);       // transfer info, DMA
	wait_irq;
	read_intr(intr);
	check(intr == 8'h10, "write: transfer count zero requests bus service");
	ok = 1;
	for (i = 0; i < 512; i = i + 1)
		if (disk[5*512 + i] !== (~pat(5, i) & 8'hFF)) ok = 0;
	check(ok, "write: 512 bytes landed in the disk image");
	finish_command(sts);
	check(sts == 8'h00, "write: good status");

	//------------------------------------------------------------
	// The install-time hang (NeXTSTEP 3.3 newfs onto the disk, seen on
	// hardware 2026-09-07).  A DMA write whose channel window runs past
	// the ESP transfer count leaves part of a burst in the internal
	// buffer at terminal count (dma_irq_resume = 2).  The kernel's ESP
	// interrupt handler, for the DMA chip it identifies as revision
	// 0x139, writes the SCSI control register (0x3c, 0x38, then 0x20 -
	// which clears MODE_DMA) and only THEN reads status, seqstep and
	// INTSTATUS, back to back.  The engine must not re-raise the
	// completion while the first interrupt is unacknowledged: the RAM
	// dump of the hung machine held status 0x90 (INT|TC) with INTSTATUS
	// 0 - an interrupt whose cause the acknowledge had already erased -
	// and the driver parked in its completion state with no timeout.
	//------------------------------------------------------------
	begin : hang_race
		integer n;
		for (i = 0; i < 528; i = i + 1) begin
			case (i[1:0])
				0: ram[(BUF2[15:2]) + i/4][31:24] = pat(6, i);
				1: ram[(BUF2[15:2]) + i/4][23:16] = pat(6, i);
				2: ram[(BUF2[15:2]) + i/4][15:8]  = pat(6, i);
				3: ram[(BUF2[15:2]) + i/4][7:0]   = pat(6, i);
			endcase
		end
		select_atn6(8'h0A, 8'h00, 8'h00, 8'h06, 8'h01, 8'h00);   // WRITE(6) LBA 6
		wait_irq;
		read_intr(intr);
		esp_rd8(6'h04, v);
		check(v[2:0] == 3'd0, "hang: data out phase");
		ptr_wr32(6'h10, BUF2);
		ptr_wr32(6'h14, BUF2 + 32'd528);   // window 16 bytes past the count
		csr_cmd(8'h11);
		esp_wr8(6'h00, 8'h00);
		esp_wr8(6'h01, 8'h02);             // 512 bytes
		esp_wr8(6'h03, 8'h90);             // transfer info, DMA
		wait_irq;                          // terminal count, partial tail buffered
		// the driver's handler: control register first, with its delays ...
		esp_wr8(6'h20, 8'h3C); repeat (5) @(posedge clk);
		esp_wr8(6'h20, 8'h38); repeat (5) @(posedge clk);
		esp_wr8(6'h20, 8'h20);             // MODE_DMA off
		// ... then the register snapshot, INTSTATUS last: the acknowledge
		esp_rd8(6'h04, v);
		check(v[7] && v[4], "hang: status shows interrupt and terminal count");
		esp_rd8(6'h06, v);
		read_intr(intr);
		check(intr == 8'h10, "hang: the completion interrupt carries bus service");
		// The acknowledge lands on the next clock edge; a further interrupt
		// after it is only legitimate with a cause.  (This sequence does not
		// reproduce the hardware hang: the engine idles here.  It pins the
		// completion, the control register dance and the acknowledge.)
		@(posedge clk);
		n = 0;
		while (!int_scsi && n < 2000) begin @(posedge clk); n = n + 1; end
		if (int_scsi) begin
			read_intr(intr);
			check(intr != 8'h00,
			      "hang: no interrupt is raised whose cause the acknowledge erased");
		end
		esp_wr8(6'h20, 8'h30);             // ENABLE_INT | MODE_DMA back
		finish_command(sts);
		check(sts == 8'h00, "hang: the write completes with good status");
		ok = 1;
		for (i = 0; i < 512; i = i + 1)
			if (disk[6*512 + i] !== pat(6, i)) ok = 0;
		check(ok, "hang: 512 bytes landed in the disk image");
	end

	//------------------------------------------------------------
	// chained READ(6), the way the NeXTSTEP driver runs the channel:
	// double buffered 512 byte segments, the next segment programmed
	// into start/stop upon each buffer-complete interrupt.  The whole
	// RAM is a canary field: any DMA write outside the four programmed
	// windows is corruption of the kind that panics the kernel.
	//------------------------------------------------------------
	for (i = 0; i < 16384; i = i + 1) ram[i] = 32'hDEADBEEF;
	// the write test above inverted block 5 on the disk; restore it
	for (i = 0; i < 512; i = i + 1) disk[5*512 + i] = pat(5, i);

	select_atn6(8'h08, 8'h00, 8'h00, 8'h02, 8'h04, 8'h00);   // 4 blocks from LBA 2
	wait_irq;
	read_intr(intr);

	ptr_wr32(6'h10, 32'h00002000);           // segment A
	ptr_wr32(6'h14, 32'h00002200);
	ptr_wr32(6'h18, 32'h00002400);           // segment B armed in start/stop
	ptr_wr32(6'h1C, 32'h00002600);
	csr_cmd(8'h17);                          // DEV2M | SETENABLE | SETSUPDATE
	esp_wr8(6'h00, 8'h00);
	esp_wr8(6'h01, 8'h08);                   // 2048 bytes
	esp_wr8(6'h03, 8'h90);                   // transfer info, DMA

	// driver interrupt service: two more segments then let it finish
	wait_dma_complete;
	csr_cmd(8'h0C);                          // DEV2M | CLRCOMPLETE
	ptr_wr32(6'h18, 32'h00002800);           // segment C
	ptr_wr32(6'h1C, 32'h00002A00);
	csr_cmd(8'h06);                          // DEV2M | SETSUPDATE
	wait_dma_complete;
	csr_cmd(8'h0C);
	ptr_wr32(6'h18, 32'h00002C00);           // segment D
	ptr_wr32(6'h1C, 32'h00002E00);
	csr_cmd(8'h06);
	wait_dma_complete;
	csr_cmd(8'h0C);

	wait_irq;                                // ESP: counter reached zero
	read_intr(intr);
	check(intr == 8'h10, "chained read: transfer count zero requests bus service");
	ok = 1;
	for (i = 0; i < 512; i = i + 1) begin
		if (ram_byte(32'h00002000 + i) != pat(2, i)) ok = 0;
		if (ram_byte(32'h00002400 + i) != pat(3, i)) ok = 0;
		if (ram_byte(32'h00002800 + i) != pat(4, i)) ok = 0;
		if (ram_byte(32'h00002C00 + i) != pat(5, i)) ok = 0;
	end
	check(ok, "chained read: all four segments carry their block");
	ok = 1;
	for (i = 0; i < 16384; i = i + 1) begin
		if ((i < 'h800 || i >= 'h880) && (i < 'h900 || i >= 'h980) &&
		    (i < 'hA00 || i >= 'hA80) && (i < 'hB00 || i >= 'hB80) &&
		    ram[i] !== 32'hDEADBEEF) begin
			$display("  corrupted word at %08x = %08x", i*4, ram[i]);
			ok = 0;
		end
	end
	check(ok, "chained read: no DMA write outside the programmed windows");
	finish_command(sts);
	check(sts == 8'h00, "chained read: good status");

	//------------------------------------------------------------
	// chained WRITE(10), four blocks, the way fsck repairs a
	// filesystem: a ten byte CDB and a double buffered channel.
	// The modelled disk is 8 blocks, so this writes 2..5 and keeps
	// 1 and 6 as canaries.  Only
	// a single block WRITE(6) had ever been tested, so neither the
	// ten byte command nor a segment boundary in the data-out
	// direction had been driven at all.  A write that lands short, or
	// in the wrong block, is what turns a repair into corruption.
	//------------------------------------------------------------
	for (s = 0; s < 4; s = s + 1)
		for (i = 0; i < 512; i = i + 1) begin
			case (i[1:0])
				0: ram[((32'h00003000 + s*1024 + i) >> 2)][31:24] = ~pat(2+s, i);
				1: ram[((32'h00003000 + s*1024 + i) >> 2)][23:16] = ~pat(2+s, i);
				2: ram[((32'h00003000 + s*1024 + i) >> 2)][15:8]  = ~pat(2+s, i);
				3: ram[((32'h00003000 + s*1024 + i) >> 2)][7:0]   = ~pat(2+s, i);
			endcase
		end

	// WRITE(10) of 4 blocks at LBA 10
	select_atn10(8'h2A, 8'h00, 8'h00, 8'h00, 8'h00, 8'd2,
	             8'h00, 8'h00, 8'd4, 8'h00);
	wait_irq;
	read_intr(intr);
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd0, "chained write: data out phase");

	ptr_wr32(6'h10, 32'h00003000);           // segment A
	ptr_wr32(6'h14, 32'h00003200);
	ptr_wr32(6'h18, 32'h00003400);           // segment B armed
	ptr_wr32(6'h1C, 32'h00003600);
	csr_cmd(8'h13);                          // SETENABLE | SETSUPDATE
	esp_wr8(6'h00, 8'h00);
	esp_wr8(6'h01, 8'h08);                   // 2048 bytes
	esp_wr8(6'h03, 8'h90);                   // transfer info, DMA

	wait_dma_complete;
	csr_cmd(8'h08);
	ptr_wr32(6'h18, 32'h00003800);           // segment C
	ptr_wr32(6'h1C, 32'h00003A00);
	csr_cmd(8'h02);
	wait_dma_complete;
	csr_cmd(8'h08);
	ptr_wr32(6'h18, 32'h00003C00);           // segment D
	ptr_wr32(6'h1C, 32'h00003E00);
	csr_cmd(8'h02);
	wait_dma_complete;
	csr_cmd(8'h08);

	wait_irq;
	read_intr(intr);
	check(intr == 8'h10, "chained write: transfer count zero requests bus service");

	ok = 1;
	for (s = 0; s < 4; s = s + 1)
		for (i = 0; i < 512; i = i + 1)
			if (disk[(2+s)*512 + i] !== (~pat(2+s, i) & 8'hFF)) begin
				if (ok) $display("  block %0d byte %0d: got %02x want %02x",
				                 2+s, i, disk[(2+s)*512 + i],
				                 ~pat(2+s, i) & 8'hFF);
				ok = 0;
			end
	check(ok, "chained write: all four blocks landed byte exact");

	ok = 1;
	for (i = 0; i < 512; i = i + 1) begin
		if (disk[1*512 + i] !== pat(1, i)) ok = 0;
		if (disk[6*512 + i] !== pat(6, i)) ok = 0;
	end
	check(ok, "chained write: neighbouring blocks untouched");
	finish_command(sts);
	check(sts == 8'h00, "chained write: good status");

	// Unlike the six-byte commands, a zero transfer length in READ(10)
	// or WRITE(10) really means zero.  It is a successful no-op and must
	// not enter a data phase or touch the disk.
	select_atn10(8'h2A, 8'h00, 8'h00, 8'h00, 8'h00, 8'd2,
	             8'h00, 8'h00, 8'h00, 8'h00);
	wait_irq;
	read_intr(intr);
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd3 && !sd_wr,
	      "zero-length write(10): status phase with no disk transfer");
	finish_command(sts);
	check(sts == 8'h00, "zero-length write(10): good status");

	//------------------------------------------------------------
	// selection timeout on target 1 (no disk there)
	//------------------------------------------------------------
	esp_wr8(6'h05, 8'h01);       // short select timeout
	esp_wr8(6'h02, 8'h80);
	esp_wr8(6'h02, 8'h00);       // TEST UNIT READY
	esp_wr8(6'h02, 8'h00);
	esp_wr8(6'h02, 8'h00);
	esp_wr8(6'h02, 8'h00);
	esp_wr8(6'h02, 8'h00);
	esp_wr8(6'h02, 8'h00);
	esp_wr8(6'h04, 8'h01);       // select bus id 1
	esp_wr8(6'h03, 8'h42);
	wait_irq;
	read_intr(intr);
	check(intr == 8'h20, "selection timeout: disconnected interrupt");
	esp_wr8(6'h03, 8'h01);       // flush FIFO (identify + cdb are stale)

	//------------------------------------------------------------
	// READ beyond the end, then REQUEST SENSE
	//------------------------------------------------------------
	select_atn6(8'h08, 8'h00, 8'h00, 8'h20, 8'h01, 8'h00);
	wait_irq;
	read_intr(intr);
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd3, "read past end: status phase");
	finish_command(sts);
	check(sts == 8'h02, "read past end: check condition");

	select_atn6(8'h03, 8'h00, 8'h00, 8'h00, 8'd22, 8'h00);
	wait_irq;
	read_intr(intr);
	ti_dma_in(17'd22, BUF, BUF + 32'd32);
	read_intr(intr);
	flush_dma_in_words(2);
	check(ram_byte(BUF+0) == 8'hF0, "request sense: valid, format 0x70");
	check(ram_byte(BUF+2) == 8'h05, "request sense: illegal request key");
	check(ram_byte(BUF+12) == 8'h21, "request sense: invalid lba code");
	check(ram_byte(BUF+3) == 8'h00 && ram_byte(BUF+4) == 8'h00 &&
	      ram_byte(BUF+5) == 8'h00 && ram_byte(BUF+6) == 8'h20,
	      "request sense: info holds the failed lba");
	finish_command(sts);
	check(sts == 8'h00, "request sense: good status");

	// Establish a stale CHECK CONDITION, then prove a zero-length READ(10)
	// replaces it with GOOD/no-sense just like any successful read command.
	select_atn6(8'h08, 8'h00, 8'h00, 8'h20, 8'h01, 8'h00);
	wait_irq;
	read_intr(intr);
	finish_command(sts);
	check(sts == 8'h02, "zero-length read setup: stale check condition exists");
	select_atn10(8'h28, 8'h00, 8'h00, 8'h00, 8'h00, 8'h20,
	             8'h00, 8'h00, 8'h00, 8'h00);
	wait_irq;
	read_intr(intr);
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd3 && !sd_rd,
	      "zero-length read(10): status phase with no disk transfer");
	finish_command(sts);
	check(sts == 8'h00 && dut.sense_code[0] == 8'h00 && !dut.sense_valid[0],
	      "zero-length read(10): clears stale status and sense");

	// saved registers: plain storage the driver can use for residual
	// bookkeeping (dropping the write was worth a kernel panic)
	sptr_wr32(6'h00, 32'h04123450);
	sptr_wr32(6'h04, 32'h04123650);
	sptr_rd32(6'h00, d);
	check(d == 32'h04123450, "saved next holds a written value");
	sptr_rd32(6'h04, d);
	check(d == 32'h04123650, "saved limit holds a written value");

	//------------------------------------------------------------
	// The floppy asks for the channel while a SCSI command is in
	// flight.  Both devices move their sectors through the same
	// next/limit registers, so a hand-over mid-command would write
	// floppy data over the disk driver's buffer and advance the
	// driver's pointer under it.  The hand-over must wait for idle,
	// and the request must not be lost while it waits.
	//------------------------------------------------------------
	for (i = 0; i < 512; i = i + 1) fbuf[i] = 8'hA5 ^ i[7:0];
	for (s = 0; s < 4; s = s + 1)            // restore what we overwrote
		for (i = 0; i < 512; i = i + 1) disk[(2+s)*512 + i] = pat(2+s, i);
	for (i = 0; i < 16384; i = i + 1) ram[i] = 32'hDEADBEEF;
	seize = 0;

	select_atn6(8'h08, 8'h00, 8'h00, 8'h02, 8'h04, 8'h00);   // 4 blocks, LBA 2
	scsi_busy = 1;
	wait_irq;
	read_intr(intr);
	ptr_wr32(6'h10, 32'h00004000);
	ptr_wr32(6'h14, 32'h00004800);           // one 2048 byte window
	csr_cmd(8'h11);
	esp_wr8(6'h00, 8'h00);
	esp_wr8(6'h01, 8'h08);                   // 2048 bytes
	esp_wr8(6'h03, 8'h90);                   // transfer info, DMA

	// the drive raises its request in the middle of the disk transfer
	repeat (200) @(posedge clk);
	flp_select = 1;
	flp_req    = 1;

	wait_irq;
	read_intr(intr);
	check(intr == 8'h10, "shared channel: disk completion requests bus service");
	scsi_busy = 0;

	// The hand-over is only allowed at an idle moment, and a SCSI
	// command has idle moments - it waits there for the driver to
	// re-arm the channel.  So the floppy may well take it before the
	// command is over; the reference behaves the same way, because
	// floppy_select simply chooses which device fills the channel.
	// Excluding the two is the driver's job.  What the hardware must
	// still guarantee is that the disk's data is not damaged by the
	// request arriving.
	if (seize != 0)
		$display("  note: the floppy took the idle channel mid-command");
	ok = 1;
	for (s = 0; s < 4; s = s + 1)
		for (i = 0; i < 512; i = i + 1)
			if (ram_byte(32'h00004000 + s*512 + i) !== pat(2+s, i)) ok = 0;
	check(ok, "shared channel: a request mid-command leaves the disk data intact");
	finish_command(sts);
	check(sts == 8'h00, "shared channel: good status");

	// Drop the request the way a drive does once its sector is taken,
	// then run a clean floppy transfer: the channel must still work
	// for the floppy after a disk command has used it.
	flp_req = 0;
	repeat (50) @(posedge clk);
	for (i = 0; i < 16384; i = i + 1) ram[i] = 32'hDEADBEEF;
	ptr_wr32(6'h10, 32'h00005000);
	ptr_wr32(6'h14, 32'h00005200);
	csr_cmd(8'h11);
	flp_req = 1;
	i = 0;
	while (!flp_done && i < 2000000) begin
		@(posedge clk);
		i = i + 1;
	end
	check(flp_done, "shared channel: the floppy is served once the disk is done");
	check(int_scsi_dma,
	      "shared channel: exact floppy limit raises DMA completion");
	ok = 1;
	for (i = 0; i < 512; i = i + 1)
		if (ram_byte(32'h00005000 + i) !== (8'hA5 ^ i[7:0])) ok = 0;
	check(ok, "shared channel: the floppy sector lands in its own window");
	ok = 1;
	for (i = 0; i < 16384; i = i + 1)
		if ((i < 'h1400 || i >= 'h1480) && ram[i] !== 32'hDEADBEEF) ok = 0;
	check(ok, "shared channel: nothing written outside the floppy window");
	flp_req = 0;
	flp_select = 0;

	//------------------------------------------------------------
	// A second disk on target 1.  One engine serves both, so the
	// image it reads has to follow the target the command selected,
	// not the last one mounted.
	//------------------------------------------------------------
	img_size = DISK_BLOCKS*512;
	img_mounted2 = 1;
	@(posedge clk);
	img_mounted2 = 0;
	repeat (400) @(posedge clk);       // allow mount metadata to settle

	for (i = 0; i < 16384; i = i + 1) ram[i] = 32'hDEADBEEF;
	esp_wr8(6'h04, 8'h01);             // select bus id 1
	esp_wr8(6'h02, 8'h80);
	esp_wr8(6'h02, 8'h08); esp_wr8(6'h02, 8'h00);
	esp_wr8(6'h02, 8'h00); esp_wr8(6'h02, 8'h03);
	esp_wr8(6'h02, 8'h01); esp_wr8(6'h02, 8'h00);
	esp_wr8(6'h03, 8'h42);             // select with ATN
	wait_irq;
	read_intr(intr);
	check(intr != 8'h20, "target 1: selected, not a selection timeout");
	check(dut.sd_unit == 3'd1, "target 1: the SD request names slot 1");
	ptr_wr32(6'h10, 32'h00006000);
	ptr_wr32(6'h14, 32'h00006200);
	csr_cmd(8'h11);
	esp_wr8(6'h00, 8'h00);
	esp_wr8(6'h01, 8'h02);
	esp_wr8(6'h03, 8'h90);
	wait_irq;
	read_intr(intr);
	ok = 1;
	for (i = 0; i < 512; i = i + 1)
		if (ram_byte(32'h00006000 + i) !== (~pat(3, i) & 8'hFF)) ok = 0;
	check(ok, "target 1: the block comes from the second image");
	finish_command(sts);
	check(sts == 8'h00, "target 1: good status");

	//------------------------------------------------------------
	// Sense belongs to the target. An error on target 1 must not
	// overwrite an invalid-LBA sense retained by target 0.
	//------------------------------------------------------------
	select_atn6_target(3'd0, 8'h08, 0, 0, 8'h20, 8'h01, 0);
	wait_irq; read_intr(intr); finish_command(sts);
	check(sts == 8'h02, "per-target sense: target 0 records invalid LBA");
	select_atn6_target(3'd1, 8'hFF, 0, 0, 0, 0, 0);
	wait_irq; read_intr(intr); finish_command(sts);
	check(sts == 8'h02, "per-target sense: target 1 reports its own error");
	select_atn6_target(3'd0, 8'h03, 0, 0, 0, 8'd22, 0);
	wait_irq; read_intr(intr);
	ti_dma_in(17'd22, BUF, BUF + 32'd32); read_intr(intr);
	flush_dma_in_words(2);
	check(ram_byte(BUF+12) == 8'h21 && ram_byte(BUF+6) == 8'h20,
	      "per-target sense: target 0 invalid LBA survives target 1 command");
	finish_command(sts);

	// Replacement media starts with fresh status and sense state.  An
	// error retained from the previous image must not be attributed to
	// the newly inserted disk.
	img_size = DISK_BLOCKS*512;
	img_mounted = 1;
	@(posedge clk);
	img_mounted = 0;
	repeat (400) @(posedge clk);
	select_atn6_target(3'd0, 8'h03, 0, 0, 0, 8'd22, 0);
	wait_irq; read_intr(intr);
	ti_dma_in(17'd22, BUF, BUF + 32'd32); read_intr(intr);
	flush_dma_in_words(2);
	check(ram_byte(BUF+0) == 8'h70 && ram_byte(BUF+2) == 8'h00 &&
	      ram_byte(BUF+12) == 8'h00,
	      "media replacement: clears the previous image's retained sense");
	finish_command(sts);

	//------------------------------------------------------------
	// A programmed-I/O READ must return the currently addressed byte and
	// enter status phase as the final disk byte is delivered, just as
	// SCSIdisk_Send_Data() does.
	//------------------------------------------------------------
	select_atn6_target(3'd0, 8'h08, 0, 0, 8'h02, 8'h01, 0);
	wait_irq; read_intr(intr);
	ok = 1;
	for (i = 0; i < 512; i = i + 1) begin
		esp_wr8(6'h03, 8'h10);       // transfer information, PIO
		wait_irq; read_intr(intr);
		esp_rd8(6'h02, v);
		if (v !== pat(2, i)) begin
			if (ok) $display("  first PIO mismatch byte %0d got %02x want %02x",
			                 i, v, pat(2, i));
			ok = 0;
		end
	end
	check(ok, "pio read: all 512 bytes match the disk image");
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd3,
	      "pio read: final disk byte advances directly to status phase");
	finish_command(sts);
	check(sts == 8'h00, "pio read: good status");

	// Two-sector PIO read: the first boundary must refill and remain in
	// data-in; only the second boundary may advance to status.
	select_atn6_target(3'd0, 8'h08, 0, 0, 8'h02, 8'h02, 0);
	wait_irq; read_intr(intr);
	ok = 1;
	for (i = 0; i < 1024; i = i + 1) begin
		esp_wr8(6'h03, 8'h10);
		wait_irq; read_intr(intr);
		esp_rd8(6'h02, v);
		if (v !== pat(2 + i/512, i % 512)) ok = 0;
		if (i == 511) begin
			esp_rd8(6'h04, v);
			check(v[2:0] == 3'd1,
			      "multi-sector pio: first boundary remains data-in");
		end
	end
	check(ok, "multi-sector pio: both sectors are byte exact");
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd3,
	      "multi-sector pio: final boundary advances to status");
	finish_command(sts);
	check(sts == 8'h00, "multi-sector pio: good status");

	// The reference checks the following block while delivering the
	// current sector's final byte.  Crossing the image end must therefore
	// finish with CHECK CONDITION without one extra PIO command.
	select_atn6_target(3'd0, 8'h08, 0, 0, DISK_BLOCKS - 1, 8'h02, 0);
	wait_irq; read_intr(intr);
	ok = 1;
	for (i = 0; i < 512; i = i + 1) begin
		esp_wr8(6'h03, 8'h10);
		wait_irq; read_intr(intr);
		esp_rd8(6'h02, v);
		if (v !== pat(DISK_BLOCKS - 1, i)) ok = 0;
	end
	check(ok, "pio end crossing: final valid sector is byte exact");
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd3,
	      "pio end crossing: last valid byte discovers invalid next LBA");
	finish_command(sts);
	check(sts == 8'h02 && dut.sense_code[0] == 8'h21 &&
	      dut.sense_valid[0] && dut.sense_info[0] == DISK_BLOCKS,
	      "pio end crossing: check condition identifies the LBA past the end");

	// A transfer-count boundary exactly at byte 512 must not hide the
	// target's synchronous attempt to refill the requested second block.
	for (i = 0; i < 256; i = i + 1) ram[(BUF >> 2) + i] = 32'hDEADBEEF;
	select_atn6_target(3'd0, 8'h08, 0, 0, DISK_BLOCKS - 1, 8'h02, 0);
	wait_irq; read_intr(intr);
	ti_dma_in(17'd512, BUF, BUF + 32'd512);
	read_intr(intr);
	ok = 1;
	for (i = 0; i < 512; i = i + 1)
		if (ram_byte(BUF + i) !== pat(DISK_BLOCKS - 1, i)) ok = 0;
	check(ok, "dma end crossing: final valid sector is byte exact");
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd3,
	      "dma end crossing: 512-byte TI discovers invalid next LBA");
	finish_command(sts);
	check(sts == 8'h02 && dut.sense_code[0] == 8'h21 &&
	      dut.sense_valid[0] && dut.sense_info[0] == DISK_BLOCKS,
	      "dma end crossing: check condition identifies the LBA past the end");

	// esp_message_accepted() raises the disconnected interrupt in Previous.
	// The ROM boot path waits for this final completion indication after it
	// accepts the command-complete message.
	select_atn6(8'h00, 0, 0, 0, 0, 0);
	wait_irq; read_intr(intr);
	esp_wr8(6'h03, 8'h11);       // initiator command complete
	wait_irq; read_intr(intr);
	esp_rd8(6'h02, sts);
	esp_rd8(6'h02, v);           // command-complete message
	esp_wr8(6'h03, 8'h12);       // message accepted
	wait_irq; read_intr(intr);
	check(intr == 8'h20,
	      "message accepted: raises disconnected interrupt");
	esp_rd8(6'h04, v);
	check(!int_scsi,
	      "message accepted: interrupt status read lowers IRQ");

	// A SCSI bus reset reports reset-detected and leaves the disconnected
	// phase at data-out in esp_bus_reset().
	esp_wr8(6'h03, 8'h03);
	esp_rd8(6'h03, v);
	check(v == 0, "SCSI bus reset immediately clears command register zero");
	wait_irq; read_intr(intr);
	check(intr == 8'h80, "SCSI bus reset reports reset detected");
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd0, "SCSI bus reset leaves the data-out phase");

	//------------------------------------------------------------
	// The ROM's label read: a READ of a whole sector with the ESP
	// counter and the DMA window both cut to 0x50 - the ROM only
	// wants the first 80 bytes.  80 is five full 16 byte bursts, so
	// nothing here is unaligned; every byte the ESP passes must reach
	// memory and the transfer must complete, not stall part way with
	// the tail held in the channel.
	//------------------------------------------------------------
	for (i = 0; i < 16384; i = i + 1) ram[i] = 32'hDEADBEEF;
	select_atn6(8'h08, 8'h00, 8'h00, 8'h02, 8'h01, 8'h00);   // READ lba 2
	wait_irq;
	read_intr(intr);
	ptr_wr32(6'h10, 32'h00007000);
	ptr_wr32(6'h14, 32'h00007050);           // 80 byte window
	csr_cmd(8'h11);
	esp_wr8(6'h00, 8'h50);                   // ESP count 80
	esp_wr8(6'h01, 8'h00);
	esp_wr8(6'h03, 8'h90);                   // transfer info, DMA
	wait_irq;
	read_intr(intr);
	ok = 1;
	for (i = 0; i < 80; i = i + 1)
		if (ram_byte(32'h00007000 + i) !== pat(2, i)) begin
			if (ok) $display("  label byte %0d: got %02x want %02x",
			                 i, ram_byte(32'h00007000 + i), pat(2, i));
			ok = 0;
		end
	check(ok, "label read: all 80 bytes reach memory");
	rd_ptr32(6'h10, d);
	check(d == 32'h00007050, "label read: next rests on the limit");

	//------------------------------------------------------------
	// The same label read the way the v66 ROM drives it: ESPCTRL
	// written first with CLK20 | ENABLE_INT | MODE_DMA | DMA_READ
	// (0xB8), which routes transfer information down the memory DMA
	// path.  This is the route the ROM takes on every disk boot.
	//------------------------------------------------------------
	esp_wr8(6'h20, 8'hB8);                   // ESPCTRL, as the ROM sets it
	for (i = 0; i < 16384; i = i + 1) ram[i] = 32'hDEADBEEF;
	select_atn6(8'h08, 8'h00, 8'h00, 8'h02, 8'h01, 8'h00);
	wait_irq;
	read_intr(intr);
	ptr_wr32(6'h10, 32'h00007800);
	ptr_wr32(6'h14, 32'h00007850);           // 80 byte window
	csr_cmd(8'h11);
	esp_wr8(6'h00, 8'h50);
	esp_wr8(6'h01, 8'h00);
	esp_wr8(6'h03, 8'h90);
	wait_irq;
	read_intr(intr);
	ok = 1;
	for (i = 0; i < 80; i = i + 1)
		if (ram_byte(32'h00007800 + i) !== pat(2, i)) begin
			if (ok) $display("  ROM-route byte %0d: got %02x want %02x",
			                 i, ram_byte(32'h00007800 + i), pat(2, i));
			ok = 0;
		end
	check(ok, "ROM route: all 80 bytes reach memory with MODE_DMA set");
	rd_ptr32(6'h10, d);
	check(d == 32'h00007850, "ROM route: next rests on the limit");
	esp_wr8(6'h20, 8'h00);                   // back to the bench default

	//------------------------------------------------------------
	// READ CAPACITY the way the v66 ROM takes it: the response is 8
	// bytes, half a burst, so it sits in the channel until the ROM
	// pumps ESPCTRL FLUSH - each pump drains one longword, padded
	// with zeroes, as dma_esp_flush_buffer does.  The ROM builds its
	// label buffer from the block size in this response; a flush that
	// assembles the word wrongly hands it a wild pointer.
	//------------------------------------------------------------
	esp_wr8(6'h20, 8'hB8);
	for (i = 0; i < 16384; i = i + 1) ram[i] = 32'hDEADBEEF;
	select_atn10(8'h25, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00,
	             8'h00, 8'h00, 8'h00, 8'h00);
	wait_irq;
	read_intr(intr);
	ini_wr32(32'h00007900);                  // seed next via the init reg
	ptr_wr32(6'h14, 32'h00007910);           // a one-burst window
	csr_cmd(8'h15);                          // SETENABLE | DEV2M
	esp_wr8(6'h00, 8'h08);                   // ESP count 8
	esp_wr8(6'h01, 8'h00);
	esp_wr8(6'h03, 8'h90);
	wait_irq;
	read_intr(intr);

	// The real RAM path may be busy for several CPU writes.  Queue all four
	// ROM pumps while acknowledgements are held off, then ensure that each
	// one drains a distinct padded longword when RAM resumes.
	csr_cmd(8'h05);                          // enabled, DEV2M
	hold_m_ack = 1;
	for (i = 0; i < 4; i = i + 1) begin
		esp_wr8(6'h20, 8'h34);               // FLUSH set
		esp_wr8(6'h20, 8'h30);               // FLUSH clear
	end
	repeat (4) @(posedge clk);
	check(dut.dma_flush_count == 4 && m_req,
	      "capacity flush: all ROM pumps queue while RAM is stalled");
	hold_m_ack = 0;
	repeat (80) @(posedge clk);

	rd_ptr32(6'h10, d);
	$display("  after flush pumps: next=%08x  mem=%02x %02x %02x %02x %02x %02x %02x %02x",
	         d, ram_byte(32'h00007900), ram_byte(32'h00007901),
	         ram_byte(32'h00007902), ram_byte(32'h00007903),
	         ram_byte(32'h00007904), ram_byte(32'h00007905),
	         ram_byte(32'h00007906), ram_byte(32'h00007907));
	ok = (ram_byte(32'h00007900) == 8'h00) && (ram_byte(32'h00007901) == 8'h00) &&
	     (ram_byte(32'h00007902) == 8'h00) && (ram_byte(32'h00007903) == DISK_BLOCKS - 1) &&
	     (ram_byte(32'h00007904) == 8'h00) && (ram_byte(32'h00007905) == 8'h00) &&
	     (ram_byte(32'h00007906) == 8'h02) && (ram_byte(32'h00007907) == 8'h00);
	check(ok, "capacity flush: the 8 byte response lands intact");
	check(d == 32'h00007910, "capacity flush: every queued pump advances next");
	check(ram_byte(32'h00007908) == 0 && ram_byte(32'h00007909) == 0 &&
	      ram_byte(32'h0000790A) == 0 && ram_byte(32'h0000790B) == 0 &&
	      ram_byte(32'h0000790C) == 0 && ram_byte(32'h0000790D) == 0 &&
	      ram_byte(32'h0000790E) == 0 && ram_byte(32'h0000790F) == 0,
	      "capacity flush: surplus pumps write padded zero words");
	finish_command(sts);
	esp_wr8(6'h20, 8'h00);

	//------------------------------------------------------------
	// Bad channel windows must be visible errors, never truncated RAM
	// accesses.  The standalone bench treats address regions 0 and 1 as
	// RAM so its compact test pointers still work; region 2 exercises the
	// same high-bit rejection next_system applies to anything outside 0x04-
	// 0x07ffffff.
	//------------------------------------------------------------
	csr_cmd(8'h30);
	ini_wr32(BUF + 32'd1);
	ptr_wr32(6'h14, BUF + 32'd16);
	csr_cmd(8'h11);
	repeat (4) @(posedge clk);
	check(!dut.d_csr[0] && dut.d_csr[3] && dut.d_csr[4] &&
	      dut.d_next == BUF + 32'd1,
	      "misaligned SCSI DMA window completes with BUSEXC without moving next");

	csr_cmd(8'h30);
	ini_wr32(32'h08000000);
	ptr_wr32(6'h14, 32'h08000010);
	csr_cmd(8'h15);
	flush_dma_in_words(1);
	repeat (4) @(posedge clk);
	check(m_err_count != 0 && m_addr == 30'h02000000,
	      "SCSI DMA preserves invalid high address bits through its master port");
	check(!dut.d_csr[0] && dut.d_csr[3] && dut.d_csr[4] &&
	      dut.d_next == 32'h08000000,
	      "rejected SCSI DMA access completes with BUSEXC and cannot advance");

	//------------------------------------------------------------
	// CD-ROM target (target 3): always present on the bus even BEFORE any
	// image has been mounted at boot, answering INQUIRY (0x05) and reporting
	// NOT READY / medium not present (0x02 / 0x3A) on TEST UNIT READY.
	//------------------------------------------------------------
	select_atn6_target(3'd3, 8'h12, 8'h00, 8'h00, 8'h00, 8'd36, 8'h00);
	wait_irq; read_intr(intr);
	check(intr != 8'h20, "unmounted cold-boot CD-ROM target 3 answers selection without timeout");
	for (i = 0; i < 16; i = i + 1) ram[(BUF >> 2) + i] = 32'hDEADBEEF;
	ti_dma_in(17'd36, BUF, BUF + 32'd64);
	read_intr(intr);
	flush_dma_in_words(1);
	check(ram_byte(BUF) == 8'h05 && ram_byte(BUF + 1) == 8'h80,
	      "unmounted cold-boot CD-ROM target 3 INQUIRY reports removable type 0x05");
	finish_command(sts);

	select_atn6_target(3'd3, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h02, "unmounted cold-boot CD-ROM target 3 TEST UNIT READY returns CHECK CONDITION");

	select_atn6_target(3'd3, 8'h03, 8'h00, 8'h00, 8'h00, 8'd22, 8'h00);
	wait_irq; read_intr(intr);
	ti_dma_in(17'd22, BUF, BUF + 32'd32);
	read_intr(intr);
	flush_dma_in_words(2);
	check(ram_byte(BUF + 2) == 8'h02 && ram_byte(BUF + 12) == 8'h3A,
	      "unmounted cold-boot CD-ROM target 3 REQUEST SENSE reports NOT READY / medium not present");
	finish_command(sts);

	img_size = CD_SECTORS * 2048;            // 8192 bytes = 16 host blocks
	img_mounted_cd = 1; @(posedge clk); img_mounted_cd = 0;
	repeat (4) @(posedge clk);

	// INQUIRY: device type 0x05, removable, product "CD-ROM"
	select_atn6_target(3'd3, 8'h12, 8'h00, 8'h00, 8'h00, 8'd54, 8'h00);
	wait_irq; read_intr(intr);
	for (i = 0; i < 16; i = i + 1) ram[(BUF >> 2) + i] = 32'hDEADBEEF;
	ti_dma_in(17'd54, BUF, BUF + 32'd64);
	read_intr(intr);
	flush_dma_in_words(2);
	check(ram_byte(BUF) == 8'h05, "cd inquiry: device type 0x05 (CD-ROM)");
	check(ram_byte(BUF + 1) == 8'h80, "cd inquiry: removable media bit set");
	check(ram_byte(BUF + 16) == "C" && ram_byte(BUF + 17) == "D" &&
	      ram_byte(BUF + 18) == "-" && ram_byte(BUF + 19) == "R" &&
	      ram_byte(BUF + 20) == "O" && ram_byte(BUF + 21) == "M",
	      "cd inquiry: product id CD-ROM");
	finish_command(sts);

	// READ CAPACITY: 512-byte blocks like a disk
	select_atn10_target(3'd3, 8'h25, 0, 0, 0, 0, 0, 0, 0, 0, 0);
	wait_irq; read_intr(intr);
	for (i = 0; i < 4; i = i + 1) ram[(BUF >> 2) + i] = 32'hDEADBEEF;
	ti_dma_in(17'd8, BUF, BUF + 32'd16);
	read_intr(intr);
	flush_dma_in_words(2);
	check(ram_byte(BUF + 3) == (CD_SECTORS*4 - 1),
	      "cd read capacity: last 512-byte block");
	check(ram_byte(BUF + 6) == 8'h02, "cd read capacity: block length 512");
	finish_command(sts);

	// READ(10) four 512-byte blocks at lba 4 and verify (disk-style)
	select_atn10_target(3'd3, 8'h28, 8'h00, 8'h00, 8'h00, 8'h00, 8'h04,
	                    8'h00, 8'h00, 8'h04, 8'h00);   // lba 4, count 4
	wait_irq; read_intr(intr);
	for (i = 0; i < 512; i = i + 1) ram[(BUF >> 2) + i] = 32'hDEADBEEF;
	ti_dma_in(17'd2048, BUF, BUF + 32'd2048);
	read_intr(intr);
	ok = 1;
	for (i = 0; i < 2048; i = i + 1)
		if (ram_byte(BUF + i) !== cd[4*512 + i]) begin
			if (ok) $display("  cd read byte %0d: got %02x want %02x",
			                 i, ram_byte(BUF + i), cd[4*512 + i]);
			ok = 0;
		end
	check(ok, "cd read(10): four 512-byte blocks reach memory (disk-style)");
	check(dut.d_next == BUF + 32'd2048, "cd read(10): 2048-byte read reaches limit");
	finish_command(sts);

	//------------------------------------------------------------
	// CD audio through the HPS: the transport commands are forwarded
	// through the command window, READ SUB-CHANNEL and READ TOC come
	// back through the response window, so the playhead's state is read
	// exactly as NeXTSTEP would read it.
	//------------------------------------------------------------
	// READ TOC, MSF, 32 bytes: one data track at 00:02:00, leadout 0xAA
	select_atn10_target(3'd3, 8'h43, 8'h02, 8'h00, 8'h00, 8'h00, 8'h00,
	                    8'h00, 8'h00, 8'h20, 8'h00);
	wait_irq; read_intr(intr);
	for (i = 0; i < 8; i = i + 1) ram[(BUF >> 2) + i] = 32'hDEADBEEF;
	ti_dma_in(17'd32, BUF, BUF + 32'd64);
	read_intr(intr);
	flush_dma_in_words(2);
	check(ram_byte(BUF + 1) == 8'd18 && ram_byte(BUF + 2) == 8'd1 && ram_byte(BUF + 3) == 8'd1,
	      "cd read toc: header, tracks 1..1");
	check(ram_byte(BUF + 6) == 8'd1 && ram_byte(BUF + 10) == 8'd2 && ram_byte(BUF + 11) == 8'd0,
	      "cd read toc: track 1 starts at 00:02:00");
	check(ram_byte(BUF + 14) == 8'hAA && ram_byte(BUF + 18) == 8'd2 && ram_byte(BUF + 19) == 8'd4,
	      "cd read toc: lead-out 0xAA at 00:02:04 (16 blocks)");
	finish_command(sts);
	check(sts == 0, "cd read toc completes normally");

	// PLAY AUDIO MSF 00:02:00 .. 00:05:00
	select_atn10_target(3'd3, 8'h47, 8'h00, 8'h00, 8'h00, 8'h02, 8'h00,
	                    8'h00, 8'h05, 8'h00, 8'h00);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 0, "cd play audio msf: forwarded, status GOOD");

	// READ SUB-CHANNEL, MSF, SubQ, current position, 16 bytes: playing
	select_atn10_target(3'd3, 8'h42, 8'h02, 8'h40, 8'h01, 8'h00, 8'h00,
	                    8'h00, 8'h00, 8'h10, 8'h00);
	wait_irq; read_intr(intr);
	for (i = 0; i < 4; i = i + 1) ram[(BUF >> 2) + i] = 32'hDEADBEEF;
	ti_dma_in(17'd16, BUF, BUF + 32'd32);
	read_intr(intr);
	flush_dma_in_words(2);
	check(ram_byte(BUF + 1) == 8'h11 && ram_byte(BUF + 4) == 8'h01 && ram_byte(BUF + 6) == 8'd1,
	      "cd read sub-channel: audio status 0x11 (playing), track 1");
	finish_command(sts);

	// PAUSE, then the status reads paused
	select_atn10_target(3'd3, 8'h4B, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00,
	                    8'h00, 8'h00, 8'h00, 8'h00);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 0, "cd pause: forwarded, status GOOD");
	select_atn10_target(3'd3, 8'h42, 8'h02, 8'h40, 8'h01, 8'h00, 8'h00,
	                    8'h00, 8'h00, 8'h10, 8'h00);
	wait_irq; read_intr(intr);
	ti_dma_in(17'd16, BUF, BUF + 32'd32);
	read_intr(intr);
	flush_dma_in_words(2);
	check(ram_byte(BUF + 1) == 8'h12, "cd read sub-channel: audio status 0x12 (paused)");
	finish_command(sts);

	// STOP PLAY/SCAN, then the status reads idle
	select_atn10_target(3'd3, 8'h4E, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00,
	                    8'h00, 8'h00, 8'h00, 8'h00);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 0, "cd stop play: forwarded, status GOOD");
	select_atn10_target(3'd3, 8'h42, 8'h02, 8'h40, 8'h01, 8'h00, 8'h00,
	                    8'h00, 8'h00, 8'h10, 8'h00);
	wait_irq; read_intr(intr);
	ti_dma_in(17'd16, BUF, BUF + 32'd32);
	read_intr(intr);
	flush_dma_in_words(2);
	check(ram_byte(BUF + 1) == 8'h15, "cd read sub-channel: audio status 0x15 (no status) after stop");
	finish_command(sts);

	// PLAY AUDIO MSF followed by SCSI Bus Reset (0x03) stops HPS CD-DA playback
	select_atn10_target(3'd3, 8'h47, 8'h00, 8'h00, 8'h00, 8'h02, 8'h00,
	                    8'h00, 8'h02, 8'h04, 8'h00);
	wait_irq; read_intr(intr);
	finish_command(sts);
	esp_wr8(6'h03, 8'h03); // Reset SCSI Bus
	wait_irq; read_intr(intr);
	select_atn10_target(3'd3, 8'h42, 8'h02, 8'h40, 8'h01, 8'h00, 8'h00,
	                    8'h00, 8'h00, 8'h10, 8'h00);
	wait_irq; read_intr(intr);
	ti_dma_in(17'd16, BUF, BUF + 32'd32);
	read_intr(intr);
	flush_dma_in_words(2);
	check(ram_byte(BUF + 1) == 8'h15, "cd read sub-channel: SCSI bus reset (0x03) stops CD-DA playhead");
	finish_command(sts);

	// a transport command to a disk target is an invalid command
	select_atn10_target(3'd0, 8'h47, 8'h00, 8'h00, 8'h00, 8'h02, 8'h00,
	                    8'h00, 8'h05, 8'h00, 8'h00);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h02, "play audio on a disk target: CHECK CONDITION");

	//------------------------------------------------------------
	// Eject.  NeXTSTEP's Workspace "Eject" sends PREVENT ALLOW MEDIUM
	// REMOVAL (allow) and START STOP UNIT with LoEj; the medium must then
	// be gone (NOT READY, medium not present) while the drive stays on
	// the bus, until the OSD mounts an image again.  An OSD unmount is
	// the same removal.
	//------------------------------------------------------------
	select_atn6_target(3'd3, 8'h1E, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h00, "cd prevent/allow medium removal: good status");
	select_atn6_target(3'd3, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h00, "cd test unit ready with medium: good status");
	select_atn6_target(3'd3, 8'h1B, 8'h00, 8'h00, 8'h00, 8'h02, 8'h00);   // LoEj, stop
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h00, "cd eject: good status");
	select_atn6_target(3'd3, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h02, "cd test unit ready after eject: CHECK CONDITION");
	select_atn6_target(3'd3, 8'h03, 8'h00, 8'h00, 8'h00, 8'd22, 8'h00);
	wait_irq; read_intr(intr);
	ti_dma_in(17'd22, BUF, BUF + 32'd32);
	read_intr(intr);
	flush_dma_in_words(2);
	check(ram_byte(BUF + 2) == 8'h02, "cd sense after eject: not ready key");
	check(ram_byte(BUF + 12) == 8'h3A, "cd sense after eject: medium not present");
	finish_command(sts);
	check(sts == 8'h00, "cd request sense after eject: good status");
	select_atn10_target(3'd3, 8'h28, 8'h00, 8'h00, 8'h00, 8'h00, 8'h04,
	                    8'h00, 8'h00, 8'h01, 8'h00);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h02, "cd read after eject: CHECK CONDITION");
	select_atn10_target(3'd3, 8'h43, 8'h02, 8'h00, 8'h00, 8'h00, 8'h00,
	                    8'h00, 8'h00, 8'd12, 8'h00);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h02, "cd read toc after eject: CHECK CONDITION");
	select_atn6_target(3'd3, 8'h12, 8'h00, 8'h00, 8'h00, 8'd54, 8'h00);
	wait_irq; read_intr(intr);
	ti_dma_in(17'd54, BUF, BUF + 32'd64);
	read_intr(intr);
	flush_dma_in_words(14);
	check(ram_byte(BUF + 0) == 8'h05, "cd inquiry after eject: still a CD-ROM");
	finish_command(sts);
	check(sts == 8'h00, "cd inquiry after eject: good status");
	// the OSD mounts an image again: the medium is back
	img_mounted_cd = 1; @(posedge clk); img_mounted_cd = 0;
	repeat (4) @(posedge clk);
	select_atn6_target(3'd3, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h00, "cd test unit ready after remount: good status");
	// an OSD unmount: the drive stays on the bus, the medium is gone
	img_size = 0;
	img_mounted_cd = 1; @(posedge clk); img_mounted_cd = 0;
	repeat (4) @(posedge clk);
	select_atn6_target(3'd3, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00);
	wait_irq; read_intr(intr);
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd3, "cd unmounted: the drive still answers selection (status phase)");
	finish_command(sts);
	check(sts == 8'h02, "cd test unit ready after unmount: CHECK CONDITION");
	img_size = CD_SECTORS * 2048;
	img_mounted_cd = 1; @(posedge clk); img_mounted_cd = 0;
	repeat (4) @(posedge clk);
	select_atn6_target(3'd3, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h00, "cd test unit ready after the second mount: good status");

	//------------------------------------------------------------
	// NeXTSTEP 3.3 raw-device WRITE(10), driven exactly as sdmach's
	// sc driver does it (disassembled from the install CD kernel):
	// newfs writes from an unaligned static buffer, so dma_list shifts
	// the data up to 16-byte alignment, splits it at the 8 KB page
	// boundary and puts the last 16 bytes in a kernel bounce buffer -
	// three chained segments for one 8192 byte transfer.  The ESP gets
	// NOP and TI|DMA before ESPCTRL turns MODE_DMA on; each DMA
	// completion is serviced from its own interrupt (the last one
	// RESETs the channel before the ESP has finished); the TC handler
	// clears MODE_DMA before reading the interrupt status.  This is
	// the transfer that timed out on hardware during disk
	// initialisation ("scsi_timer: timeout op:0x2a", 2026-09-08).
	//------------------------------------------------------------
	// user buffer at 0x1804: bytes 0..8175 shifted to 0x1810..0x37FF,
	// bytes 8176..8191 in the bounce buffer at 0x4000; blocks 8..23
	for (i = 0; i < 8176; i = i + 1)
		ram_put(32'h1810 + i, ~pat(8 + i/512, i%512));
	for (i = 8176; i < 8192; i = i + 1)
		ram_put(32'h4000 + (i - 8176), ~pat(8 + i/512, i%512));
	k_seg_start[0] = 32'h1810; k_seg_end[0] = 32'h2000;
	k_seg_start[1] = 32'h2000; k_seg_end[1] = 32'h3800;
	k_seg_start[2] = 32'h4000; k_seg_end[2] = 32'h4010;
	k_nseg = 3; k_armed = 0; k_dma_irqs = 0; k_final = 0;

	esp_wr8(6'h20, 8'h20);       // as the last TC handler left it: INT on, no DMA mode
	esp_wr8(6'h03, 8'h01);       // flush FIFO
	esp_wr8(6'h04, 8'h00);       // target 0
	esp_wr8(6'h02, 8'hC0);       // identify, lun 0, disconnect privilege
	esp_wr8(6'h02, 8'h2A); esp_wr8(6'h02, 8'h00);
	esp_wr8(6'h02, 8'h00); esp_wr8(6'h02, 8'h00);
	esp_wr8(6'h02, 8'h00); esp_wr8(6'h02, 8'h08);      // lba 8
	esp_wr8(6'h02, 8'h00); esp_wr8(6'h02, 8'h00);
	esp_wr8(6'h02, 8'h10); esp_wr8(6'h02, 8'h00);      // 16 blocks
	esp_wr8(6'h03, 8'h42);
	wait_irq;
	esp_rd8(6'h04, v);
	esp_rd8(6'h06, sts);
	read_intr(intr);
	check(intr == 8'h18 && sts == 8'h04,
	      "sdmach write: select completes with bus service and function complete at step 4");
	check(v[2:0] == 3'd0, "sdmach write: data out phase");
	esp_wr8(6'h03, 8'h01);       // phase handler: flush FIFO first
	k_dma_start;
	esp_wr8(6'h00, 8'h00);
	esp_wr8(6'h01, 8'h20);       // 8192 bytes
	esp_wr8(6'h03, 8'h00);       // NOP
	esp_wr8(6'h03, 8'h90);       // transfer info, DMA - MODE_DMA still off
	esp_wr8(6'h20, 8'h30);       // now ENABLE_INT | MODE_DMA
	k_wait_esp;

	// the TC handler
	repeat (20) @(posedge clk);
	esp_wr8(6'h20, 8'h20);       // MODE_DMA off before the status is read
	esp_rd8(6'h04, v);
	esp_rd8(6'h06, sts);
	read_intr(intr);
	check(intr == 8'h10 && v[4], "sdmach write: transfer complete with bus service");
	esp_rd8(6'h00, v);
	esp_rd8(6'h01, sts);
	check({sts, v} == 16'd0, "sdmach write: residual transfer count zero");
	esp_rd8(6'h07, v);
	check(v[4:0] == 5'd0, "sdmach write: nothing left in the FIFO");
	check(k_dma_irqs == 3, "sdmach write: three segment completions serviced");
	check(k_final == 1, "sdmach write: the last completion found the channel disabled");
	check(k_nxt == 32'h4010, "sdmach write: NEXT rests at the end of the bounce segment");
	// dma_cleanup -> dma_abort: CSR and NEXT snapshot, RESET
	csr_rd32(k_csr);
	rd_ptr32(6'h10, k_nxt);
	csr_cmd(8'h10);
	esp_wr8(6'h03, 8'h01);       // flush FIFO
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd3, "sdmach write: status phase");
	esp_wr8(6'h03, 8'h11);
	wait_irq;
	read_intr(intr);
	check(intr == 8'h08, "sdmach write: initiator command complete");
	esp_rd8(6'h07, v);
	check(v[4:0] == 5'd2, "sdmach write: status and message in the FIFO");
	esp_rd8(6'h02, sts);
	esp_rd8(6'h02, v);
	check(sts == 8'h00 && v == 8'h00, "sdmach write: good status, command complete");
	esp_wr8(6'h03, 8'h12);
	wait_irq;
	read_intr(intr);
	check(intr == 8'h20, "sdmach write: disconnected after message accepted");
	esp_wr8(6'h03, 8'h44);       // enable selection, chip idle

	ok = 1;
	for (i = 0; i < 8192; i = i + 1)
		if (disk[8*512 + i] !== (~pat(8 + i/512, i%512) & 8'hFF)) begin
			if (ok) $display("  byte %0d: got %02x want %02x", i,
			                 disk[8*512 + i], ~pat(8 + i/512, i%512) & 8'hFF);
			ok = 0;
		end
	check(ok, "sdmach write: all 8192 bytes landed byte exact across the three segments");
	ok = 1;
	for (i = 0; i < 512; i = i + 1) begin
		if (disk[7*512 + i] !== pat(7, i)) ok = 0;
		if (disk[24*512 + i] !== pat(24, i)) ok = 0;
	end
	check(ok, "sdmach write: neighbouring blocks untouched");

	// The other shape sdmach produces: an already aligned buffer (a
	// kernel page, or a lucky user buffer).  The SCSI channel carries
	// dma flag bit 1, so dma_list still rounds the last segment's end
	// up to 16 and appends a 48-byte bounce segment the ESP count never
	// reaches: the transfer count expires with the channel still
	// enabled and chained into the bounce.  dma_intr sees a chained
	// completion, the TC handler's dma_abort reads a non-zero CSR (a
	// zero would spin the 0x139 driver forever) and RESETs.
	for (i = 0; i < 4096; i = i + 1)
		ram_put(32'h2000 + i, pat(24 + i/512, i%512) ^ 8'h5A);
	k_seg_start[0] = 32'h2000; k_seg_end[0] = 32'h3000;
	k_seg_start[1] = 32'h5000; k_seg_end[1] = 32'h5030;
	k_nseg = 2; k_armed = 0; k_dma_irqs = 0; k_final = 0;
	esp_wr8(6'h03, 8'h01);
	esp_wr8(6'h04, 8'h00);
	esp_wr8(6'h02, 8'hC0);
	esp_wr8(6'h02, 8'h2A); esp_wr8(6'h02, 8'h00);
	esp_wr8(6'h02, 8'h00); esp_wr8(6'h02, 8'h00);
	esp_wr8(6'h02, 8'h00); esp_wr8(6'h02, 8'h18);      // lba 24
	esp_wr8(6'h02, 8'h00); esp_wr8(6'h02, 8'h00);
	esp_wr8(6'h02, 8'h08); esp_wr8(6'h02, 8'h00);      // 8 blocks: 24..31
	esp_wr8(6'h03, 8'h42);
	wait_irq;
	esp_rd8(6'h04, v);
	read_intr(intr);
	check(intr == 8'h18 && v[2:0] == 3'd0, "sdmach aligned write: selected, data out");
	esp_wr8(6'h03, 8'h01);
	k_dma_start;
	esp_wr8(6'h00, 8'h00);
	esp_wr8(6'h01, 8'h10);       // 4096 bytes
	esp_wr8(6'h03, 8'h00);
	esp_wr8(6'h03, 8'h90);
	esp_wr8(6'h20, 8'h30);
	k_wait_esp;
	repeat (20) @(posedge clk);
	esp_wr8(6'h20, 8'h20);
	esp_rd8(6'h04, v);
	read_intr(intr);
	check(intr == 8'h10 && v[4], "sdmach aligned write: transfer complete");
	esp_rd8(6'h00, v);
	esp_rd8(6'h01, sts);
	check({sts, v} == 16'd0, "sdmach aligned write: residual count zero");
	if (k_dma_irqs != 1 || k_final != 0)
		$display("  dma irqs %0d, final resets %0d", k_dma_irqs, k_final);
	check(k_dma_irqs == 1 && k_final == 0,
	      "sdmach aligned write: one chained completion, channel left running into the bounce");
	csr_rd32(k_csr);
	check(k_csr[24] && !k_csr[27],
	      "sdmach aligned write: dma_abort finds the channel enabled, not a zero CSR");
	rd_ptr32(6'h10, k_nxt);
	if (k_nxt != 32'h5000) $display("  NEXT = %08x", k_nxt);
	check(k_nxt == 32'h5000, "sdmach aligned write: NEXT chained to the bounce segment untouched");
	csr_cmd(8'h10);
	esp_wr8(6'h03, 8'h01);
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd3, "sdmach aligned write: status phase");
	esp_wr8(6'h03, 8'h11);
	wait_irq;
	read_intr(intr);
	esp_rd8(6'h02, sts);
	esp_rd8(6'h02, v);
	check(intr == 8'h08 && sts == 8'h00 && v == 8'h00,
	      "sdmach aligned write: good status, command complete");
	esp_wr8(6'h03, 8'h12);
	wait_irq;
	read_intr(intr);
	check(intr == 8'h20, "sdmach aligned write: disconnected");
	esp_wr8(6'h03, 8'h44);
	ok = 1;
	for (i = 0; i < 4096; i = i + 1)
		if (disk[24*512 + i] !== (pat(24 + i/512, i%512) ^ 8'h5A)) ok = 0;
	check(ok, "sdmach aligned write: 4096 bytes landed byte exact");
	check(dut.xst == 0, "sdmach aligned write: engine idle afterwards");

	//------------------------------------------------------------
	// The same chained write with the DMA interrupt serviced far too
	// late - after the channel has already drained the segment it was
	// chained into.  The driver arms a segment only from the previous
	// segment's completion interrupt, so under load it always loses
	// this race eventually; its recovery is the dma flags' bit 2 path,
	// which calls dma_start again instead of finishing the transfer.
	// The controller must still finish the command and interrupt: a
	// channel that goes quiet here is what "scsi_timer: timeout
	// op:0x2a" reports, because the ESP then never interrupts at all.
	//------------------------------------------------------------
	for (i = 0; i < 8176; i = i + 1)
		ram_put(32'h1810 + i, pat(8 + i/512, i%512) ^ 8'h3C);
	for (i = 8176; i < 8192; i = i + 1)
		ram_put(32'h4000 + (i - 8176), pat(8 + i/512, i%512) ^ 8'h3C);
	k_seg_start[0] = 32'h1810; k_seg_end[0] = 32'h2000;
	k_seg_start[1] = 32'h2000; k_seg_end[1] = 32'h3800;
	k_seg_start[2] = 32'h4000; k_seg_end[2] = 32'h4010;
	k_nseg = 3; k_armed = 0; k_dma_irqs = 0; k_final = 0; k_restarts = 0;
	k_after_run_out = 1;

	esp_wr8(6'h03, 8'h01);
	esp_wr8(6'h04, 8'h00);
	esp_wr8(6'h02, 8'hC0);
	esp_wr8(6'h02, 8'h2A); esp_wr8(6'h02, 8'h00);
	esp_wr8(6'h02, 8'h00); esp_wr8(6'h02, 8'h00);
	esp_wr8(6'h02, 8'h00); esp_wr8(6'h02, 8'h08);      // lba 8
	esp_wr8(6'h02, 8'h00); esp_wr8(6'h02, 8'h00);
	esp_wr8(6'h02, 8'h10); esp_wr8(6'h02, 8'h00);      // 16 blocks
	esp_wr8(6'h03, 8'h42);
	wait_irq;
	esp_rd8(6'h04, v);
	read_intr(intr);
	check(intr == 8'h18 && v[2:0] == 3'd0, "late chain: selected, data out");
	esp_wr8(6'h03, 8'h01);
	k_dma_start;
	esp_wr8(6'h00, 8'h00);
	esp_wr8(6'h01, 8'h20);       // 8192 bytes
	esp_wr8(6'h03, 8'h00);
	esp_wr8(6'h03, 8'h90);
	esp_wr8(6'h20, 8'h30);
	k_wait_esp;
	repeat (20) @(posedge clk);
	esp_wr8(6'h20, 8'h20);
	esp_rd8(6'h04, v);
	read_intr(intr);
	check(intr == 8'h10 && v[4],
	      "late chain: the transfer still completes and interrupts");
	esp_rd8(6'h00, v);
	esp_rd8(6'h01, sts);
	check({sts, v} == 16'd0, "late chain: residual transfer count zero");
	csr_rd32(k_csr);
	rd_ptr32(6'h10, k_nxt);
	csr_cmd(8'h10);
	esp_wr8(6'h03, 8'h01);
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd3, "late chain: status phase");
	esp_wr8(6'h03, 8'h11);
	wait_irq;
	read_intr(intr);
	esp_rd8(6'h02, sts);
	esp_rd8(6'h02, v);
	check(intr == 8'h08 && sts == 8'h00,
	      "late chain: good status, command complete");
	esp_wr8(6'h03, 8'h12);
	wait_irq;
	read_intr(intr);
	esp_wr8(6'h03, 8'h44);
	$display("  late chain: %0d dma interrupts, %0d restarts", k_dma_irqs, k_restarts);
	ok = 1;
	for (i = 0; i < 8192; i = i + 1)
		if (disk[8*512 + i] !== ((pat(8 + i/512, i%512) ^ 8'h3C) & 8'hFF)) begin
			if (ok) $display("  late chain byte %0d: got %02x want %02x", i,
			                 disk[8*512 + i], (pat(8 + i/512, i%512) ^ 8'h3C) & 8'hFF);
			ok = 0;
		end
	check(ok, "late chain: all 8192 bytes still landed byte exact");
	k_after_run_out = 0;


	`include "tb_next_scsi_ti.svh"
	`include "tb_next_scsi_irq.svh"
	`include "tb_next_scsi_dma_csr.svh"

	//------------------------------------------------------------
	// Phase 1 regressions:
	//  1. Shared floppy/SCSI DMA overrun (flp_active poison) + 0x45
	//     DISABLE SELECTION/RESELECTION -> immediate WRITE(10)
	//  2. FORMAT UNIT (0x04) FmtData=0, FmtData=1 empty & non-empty
	//     defect lists, and invalid !FmtData && CmpLst
	//  3. Disk MODE SELECT (6/10) (0x15/0x55) valid 512B vs invalid 1024B
	//  4. MODE SENSE (10) (0x5A), page 0x08, READ DEFECT DATA (10) (0x37)
	//  5. VERIFY (10) (0x2F BytChk=0/1 & OOR), WRITE AND VERIFY (0x2E),
	//     REZERO (0x01), SEEK (10) (0x2B), SEND DIAGNOSTIC (0x1D),
	//     RESERVE/RELEASE (0x16/0x17), SYNCHRONIZE CACHE (0x35)
	//  6. Multi-sector TRANSFER PAD (0x98) with ESPCTRL_MODE_DMA=0
	//     and single-byte non-DMA TRANSFER PAD (0x18)
	//  7. SELECT WITH ATN + DMA (0xC2), immediate MESSAGE REJECT on
	//     extended SDTR before ti_out_last, SET ATN (0x1A) + MSG_ABORT
	//     (0x06), and DISCONNECT (0x27)
	//------------------------------------------------------------
	esp_wr8(6'h20, 8'h30);

	// 1. Floppy overrun mid-sector -> drop flp_req/flp_select -> 0x45 -> WRITE(10)
	ini_wr32(BUF);
	ptr_wr32(6'h14, BUF + 32'd256);   // only 256 bytes for a 512B floppy sector
	csr_cmd(8'h15);
	flp_wr = 1; flp_len = 11'd512;
	flp_select = 1; flp_req = 1;
	repeat (400) @(posedge clk);
	check(dut.flp_active == 1'b1, "flp overrun setup: floppy owns stalled DMA channel");
	flp_req = 0; flp_select = 0;      // 82077 ST1_OR timeout + sf_access handover
	repeat (8) @(posedge clk);
	check(dut.flp_active == 1'b0 && dut.xst == 0,
	      "flp overrun handover: dropping flp_req/flp_select releases flp_active");
	esp_wr8(6'h03, 8'h45);            // DISABLE SELECTION/RESELECTION
	wait_irq; read_intr(intr);
	check(intr == 8'h08, "ESP 0x45 DISABLE SELECTION completes with INTR_FC (no INTR_ILL)");
	for (i = 0; i < 512; i = i + 1) ram_put(BUF + i, 8'hC3 ^ i[7:0]);
	select_atn10(8'h2A, 0, 0, 0, 0, 8'd2, 0, 0, 8'd1, 0);
	wait_irq; read_intr(intr);
	ini_wr32(BUF); ptr_wr32(6'h14, BUF + 32'd512); csr_cmd(8'h11);
	esp_wr8(6'h00, 8'h00); esp_wr8(6'h01, 8'h02); esp_wr8(6'h03, 8'h90);
	wait_irq; read_intr(intr);
	finish_command(sts);
	ok = (sts == 8'h00);
	for (i = 0; i < 512; i = i + 1) if (disk[2*512 + i] !== (8'hC3 ^ i[7:0])) ok = 0;
	check(ok, "WRITE(10) immediately after floppy overrun completes cleanly without timeout");

	// 2. FORMAT UNIT (0x04)
	select_atn6(8'h04, 8'h00, 0, 0, 0, 0);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h00, "FORMAT UNIT (FmtData=0): GOOD status");

	select_atn6(8'h04, 8'h08, 0, 0, 0, 0);   // FmtData=0, CmpLst=1 -> illegal
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h02, "FORMAT UNIT (!FmtData && CmpLst): CHECK CONDITION");

	select_atn6(8'h04, 8'h10, 0, 0, 0, 0);   // FmtData=1, 4-byte header (len=0)
	wait_irq; read_intr(intr);
	ram_put(BUF+0, 0); ram_put(BUF+1, 0); ram_put(BUF+2, 0); ram_put(BUF+3, 0);
	ini_wr32(BUF); ptr_wr32(6'h14, BUF + 32'd16); csr_cmd(8'h11);
	esp_wr8(6'h00, 4); esp_wr8(6'h01, 0); esp_wr8(6'h03, 8'h90);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h00, "FORMAT UNIT (FmtData=1, empty defect list): GOOD status");

	select_atn6(8'h04, 8'h18, 0, 0, 0, 0);   // FmtData=1, CmpLst=1, 4+8 bytes
	wait_irq; read_intr(intr);
	ram_put(BUF+0, 0); ram_put(BUF+1, 0); ram_put(BUF+2, 0); ram_put(BUF+3, 8);
	for (i = 4; i < 12; i = i + 1) ram_put(BUF + i, i[7:0]);
	ini_wr32(BUF); ptr_wr32(6'h14, BUF + 32'd16); csr_cmd(8'h11);
	esp_wr8(6'h00, 12); esp_wr8(6'h01, 0); esp_wr8(6'h03, 8'h90);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h00, "FORMAT UNIT (FmtData=1, 8-byte defect list): GOOD status");

	// 3. Disk MODE SELECT (6) & (10)
	for (i = 0; i < 16; i = i + 1) ram_put(BUF + i, 0);
	ram_put(BUF + 3, 8);                     // 8-byte block descriptor
	ram_put(BUF + 10, 8'h02);                // block length = 512
	select_atn6(8'h15, 8'h10, 0, 0, 8'd12, 0);
	wait_irq; read_intr(intr);
	ini_wr32(BUF); ptr_wr32(6'h14, BUF + 32'd16); csr_cmd(8'h11);
	esp_wr8(6'h00, 12); esp_wr8(6'h01, 0); esp_wr8(6'h03, 8'h90);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h00, "disk MODE SELECT (6) with 512B block length: GOOD status");

	ram_put(BUF + 10, 8'h04);                // block length = 1024 -> reject
	select_atn6(8'h15, 8'h10, 0, 0, 8'd12, 0);
	wait_irq; read_intr(intr);
	ini_wr32(BUF); ptr_wr32(6'h14, BUF + 32'd16); csr_cmd(8'h11);
	esp_wr8(6'h00, 12); esp_wr8(6'h01, 0); esp_wr8(6'h03, 8'h90);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h02, "disk MODE SELECT (6) with 1024B block length: CHECK CONDITION");

	for (i = 0; i < 16; i = i + 1) ram_put(BUF + i, 0);
	ram_put(BUF + 7, 8);                     // MODE SELECT (10) bd_len = 8
	ram_put(BUF + 14, 8'h02);                // block length = 512
	select_atn10(8'h55, 8'h10, 0, 0, 0, 0, 0, 0, 8'd16, 0);
	wait_irq; read_intr(intr);
	ini_wr32(BUF); ptr_wr32(6'h14, BUF + 32'd16); csr_cmd(8'h11);
	esp_wr8(6'h00, 16); esp_wr8(6'h01, 0); esp_wr8(6'h03, 8'h90);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h00, "disk MODE SELECT (10) with 512B block length: GOOD status");

	// 4. MODE SENSE (10) (0x5A), page 0x08, READ DEFECT DATA (10) (0x37)
	select_atn10(8'h5A, 0, 8'h3F, 0, 0, 0, 0, 0, 8'd68, 0);
	wait_irq; read_intr(intr);
	ti_dma_in(17'd68, BUF, BUF + 32'd80); read_intr(intr);
	flush_dma_in_words(2);
	finish_command(sts);
	check(sts == 8'h00 && ram_byte(BUF+1) == 8'd66 && ram_byte(BUF+7) == 8'd8,
	      "MODE SENSE (10) page 3F returns 68 bytes and GOOD status");

	select_atn6(8'h1A, 0, 8'h08, 0, 8'd24, 0);
	wait_irq; read_intr(intr);
	ti_dma_in(17'd24, BUF, BUF + 32'd32); read_intr(intr);
	flush_dma_in_words(2);
	finish_command(sts);
	check(sts == 8'h00 && ram_byte(BUF+12) == 8'h08 && ram_byte(BUF+14) == 8'h04,
	      "MODE SENSE (6) caching page 0x08 returns WCE=1 and GOOD status");

	select_atn10(8'h37, 0, 8'h15, 0, 0, 0, 0, 0, 8'd4, 0);
	wait_irq; read_intr(intr);
	ti_dma_in(17'd4, BUF, BUF + 32'd16); read_intr(intr);
	flush_dma_in_words(1);
	finish_command(sts);
	check(sts == 8'h00 && ram_byte(BUF+1) == 8'h15 && ram_byte(BUF+2) == 0 && ram_byte(BUF+3) == 0,
	      "READ DEFECT DATA (10) returns empty 4-byte defect header");

	// 5. VERIFY (10), WRITE AND VERIFY (10), REZERO, SEEK (10), SEND DIAG, RESERVE/RELEASE, SYNC CACHE
	select_atn10(8'h2F, 0, 0, 0, 0, 8'd4, 0, 0, 8'd8, 0);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h00, "VERIFY (10) BytChk=0 in range: GOOD status");

	select_atn10(8'h2F, 0, 0, 0, 0, 8'd30, 0, 0, 8'd4, 0);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h02, "VERIFY (10) out of range: CHECK CONDITION");

	select_atn10(8'h2F, 8'h02, 0, 0, 0, 8'd4, 0, 0, 8'd1, 0);
	wait_irq; read_intr(intr);
	ini_wr32(BUF); ptr_wr32(6'h14, BUF + 32'd512); csr_cmd(8'h11);
	esp_wr8(6'h00, 0); esp_wr8(6'h01, 2); esp_wr8(6'h03, 8'h90);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h00, "VERIFY (10) BytChk=1 consumes 512B DATA OUT: GOOD status");

	for (i = 0; i < 512; i = i + 1) ram_put(BUF + i, 8'h5A ^ i[7:0]);
	select_atn10(8'h2E, 0, 0, 0, 0, 8'd3, 0, 0, 8'd1, 0);
	wait_irq; read_intr(intr);
	ini_wr32(BUF); ptr_wr32(6'h14, BUF + 32'd512); csr_cmd(8'h11);
	esp_wr8(6'h00, 0); esp_wr8(6'h01, 2); esp_wr8(6'h03, 8'h90);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h00 && disk[3*512] == 8'h5A && disk[3*512 + 511] == (8'h5A ^ 8'hFF),
	      "WRITE AND VERIFY (10) writes sector and returns GOOD status");

	select_atn6(8'h01, 0, 0, 0, 0, 0);
	wait_irq; read_intr(intr); finish_command(sts);
	check(sts == 8'h00, "REZERO UNIT (0x01) on HDD: GOOD status");

	select_atn10(8'h2B, 0, 0, 0, 0, 8'd10, 0, 0, 0, 0);
	wait_irq; read_intr(intr); finish_command(sts);
	check(sts == 8'h00, "SEEK (10) in range on HDD: GOOD status");

	select_atn10(8'h2B, 0, 0, 0, 0, 8'd99, 0, 0, 0, 0);
	wait_irq; read_intr(intr); finish_command(sts);
	check(sts == 8'h02, "SEEK (10) out of range on HDD: CHECK CONDITION");

	select_atn6(8'h1D, 8'h04, 0, 0, 8'd8, 0);
	wait_irq; read_intr(intr);
	ini_wr32(BUF); ptr_wr32(6'h14, BUF + 32'd16); csr_cmd(8'h11);
	esp_wr8(6'h00, 8); esp_wr8(6'h01, 0); esp_wr8(6'h03, 8'h90);
	wait_irq; read_intr(intr); finish_command(sts);
	check(sts == 8'h00, "SEND DIAGNOSTIC with 8B payload: GOOD status");

	select_atn6(8'h16, 0, 0, 0, 0, 0);
	wait_irq; read_intr(intr); finish_command(sts);
	select_atn6(8'h17, 0, 0, 0, 0, 0);
	wait_irq; read_intr(intr); finish_command(sts);
	check(sts == 8'h00, "RESERVE / RELEASE (6): GOOD status");

	select_atn10(8'h35, 0, 0, 0, 0, 0, 0, 0, 0, 0);
	wait_irq; read_intr(intr); finish_command(sts);
	check(sts == 8'h00, "SYNCHRONIZE CACHE (10) forwards flush and returns GOOD status");

	// 6. Multi-sector TRANSFER PAD (0x98) with ESPCTRL_MODE_DMA=0 & single-byte 0x18
	select_atn10(8'h28, 0, 0, 0, 0, 8'd0, 0, 0, 8'd3, 0); // READ(10) 3 sectors
	wait_irq; read_intr(intr);
	esp_wr8(6'h20, 8'h20);   // MODE_DMA=0 (as Mach S5CSTATE_PADDING leaves it)
	esp_wr8(6'h03, 8'h18);   // single-byte non-DMA TRANSFER PAD
	wait_irq; read_intr(intr);
	check(intr == 8'h10 && dut.buf_pos == 10'd1,
	      "non-DMA TRANSFER PAD (0x18) consumes exactly 1 byte");
	esp_wr8(6'h00, 8'hFF); esp_wr8(6'h01, 8'h05); // remaining 1535 bytes across 3 sectors
	esp_wr8(6'h03, 8'h98);   // DMA TRANSFER PAD with MODE_DMA=0
	wait_irq; read_intr(intr);
	esp_rd8(6'h04, v);
	finish_command(sts);
	check(v[4] && (v[2:0] == 3'd3) && sts == 8'h00,
	      "multi-sector DMA TRANSFER PAD (0x98) with MODE_DMA=0 drains 3 sectors without deadlock");

	select_atn10(8'h2A, 0, 0, 0, 0, 8'd5, 0, 0, 8'd2, 0); // WRITE(10) 2 sectors
	wait_irq; read_intr(intr);
	esp_wr8(6'h00, 8'h00); esp_wr8(6'h01, 8'h04); // 1024 bytes
	esp_wr8(6'h03, 8'h98);   // DMA TRANSFER PAD with MODE_DMA=0
	wait_irq; read_intr(intr);
	esp_rd8(6'h04, v);
	finish_command(sts);
	check(v[4] && (v[2:0] == 3'd3) && sts == 8'h00 && disk[5*512] == 0 && disk[6*512 + 511] == 0,
	      "multi-sector DATA OUT TRANSFER PAD (0x98) with MODE_DMA=0 zero-pads 2 sectors cleanly");
	esp_wr8(6'h20, 8'h30);

	// 7. SELECT WITH ATN + DMA (0xC2), immediate MESSAGE REJECT, SET ATN + MSG_ABORT, DISCONNECT
	ram_put(BUF+0, 8'h80);
	for (i = 1; i < 7; i = i + 1) ram_put(BUF + i, 8'h00); // TEST UNIT READY
	ini_wr32(BUF); ptr_wr32(6'h14, BUF + 32'd16); csr_cmd(8'h11);
	esp_wr8(6'h04, 8'h00);
	esp_wr8(6'h00, 7); esp_wr8(6'h01, 0);
	esp_wr8(6'h03, 8'hC2);   // SELECT WITH ATN | DMA
	wait_irq; read_intr(intr);
	esp_rd8(6'h04, v);
	finish_command(sts);
	check(intr == 8'h18 && (v[2:0] == 3'd3) && sts == 8'h00,
	      "SELECT WITH ATN + DMA (0xC2) streams IDENTIFY+CDB from RAM and reaches STATUS phase");

	// Extended SDTR (5 bytes) inside a 6-byte FIFO TI: target must raise PHASE_MI
	// (MESSAGE REJECT) immediately after byte 5 without waiting for byte 6
	esp_wr8(6'h02, 8'h80);
	esp_wr8(6'h04, 8'h00);
	esp_wr8(6'h03, 8'h43);   // SELECT WITH ATN AND STOP
	wait_irq; read_intr(intr);
	esp_wr8(6'h02, 8'h01); esp_wr8(6'h02, 8'h03); esp_wr8(6'h02, 8'h01);
	esp_wr8(6'h02, 8'h32); esp_wr8(6'h02, 8'h0F); esp_wr8(6'h02, 8'h08); // 6th byte left in FIFO
	esp_wr8(6'h03, 8'h10);
	wait_irq; read_intr(intr);
	esp_rd8(6'h04, v);
	esp_rd8(6'h07, sts);
	check((v[2:0] == 3'd7) && (sts[4:0] == 5'd1),
	      "extended SDTR enters PHASE_MI (MESSAGE REJECT) immediately before trailing FIFO byte");
	esp_wr8(6'h03, 8'h01);   // flush unsent 6th byte
	esp_wr8(6'h03, 8'h10);   // receive MESSAGE REJECT byte
	wait_irq; read_intr(intr);
	esp_rd8(6'h02, v);
	check(v == 8'h07, "MESSAGE REJECT byte is 0x07");
	esp_wr8(6'h03, 8'h12);   // message accepted -> resumes PHASE_CD
	wait_irq; read_intr(intr);
	esp_wr8(6'h03, 8'h27);   // ESP DISCONNECT command (0x27)
	wait_irq; read_intr(intr);
	check(intr == 8'h20, "ESP DISCONNECT (0x27) cleanly disconnects with INTR_DC");

	// SET ATN (0x1A) during PHASE_DI + MSG_ABORT (0x06)
	select_atn6(8'h12, 0, 0, 0, 8'd54, 0);
	wait_irq; read_intr(intr);
	esp_wr8(6'h03, 8'h1A);   // SET ATN
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd6, "ESP SET ATN (0x1A) transitions target to PHASE_MO");
	esp_wr8(6'h02, 8'h06);   // MSG_ABORT
	esp_wr8(6'h03, 8'h10);
	wait_irq; read_intr(intr);
	check(intr == 8'h20, "MSG_ABORT (0x06) aborts in-flight command and disconnects with INTR_DC");

	// 53C90A CFG2 (0x0B) write/readback & DMA_RESET clearing BUSEXC
	esp_wr8(6'h0B, 8'hEA);
	esp_rd8(6'h0B, v);
	check(v == 8'h6A, "53C90A conf2 (0x0B) writes and reads back masked to 0x7F");
	esp_wr8(6'h0B, 8'h00);
	ini_wr32(BUF + 32'd1); ptr_wr32(6'h14, BUF + 32'd16);
	csr_cmd(8'h01); // misaligned -> BUSEXC
	check(dut.d_csr[4] && dut.d_csr[3], "misaligned SCSI DMA sets BUSEXC|COMPLETE");
	csr_cmd(8'h10); // DMA_RESET
	check(!dut.d_csr[4] && !dut.d_csr[3], "SCSI DMA_RESET clears BUSEXC and COMPLETE");

	//------------------------------------------------------------
	// 8. 3rd SCSI Disk SC2 (Target 2): selection timeout while unmounted,
	//    then independent INQUIRY, READ(6), and WRITE(6) once mounted
	//------------------------------------------------------------
	select_atn6_target(3'd2, 8'h00, 0, 0, 0, 0, 0);
	wait_irq; read_intr(intr);
	check(intr == 8'h20, "unmounted target 2 (SC2) times out with INTR_DC");
	esp_wr8(6'h03, 8'h01); // FLUSH FIFO after selection timeout

	img_size = DISK_BLOCKS * 512;
	img_mounted3 = 1; @(posedge clk); img_mounted3 = 0;
	repeat (4) @(posedge clk);

	select_atn6_target(3'd2, 8'h12, 0, 0, 0, 8'd36, 0);
	wait_irq; read_intr(intr);
	for (i = 0; i < 16; i = i + 1) ram[(BUF >> 2) + i] = 32'hDEADBEEF;
	ti_dma_in(17'd36, BUF, BUF + 32'd64);
	read_intr(intr);
	flush_dma_in_words(1);
	check(ram_byte(BUF) == 8'h00, "mounted target 2 (SC2) INQUIRY reports direct-access disk (0x00)");
	finish_command(sts);

	select_atn6_target(3'd2, 8'h08, 0, 0, 8'd3, 8'd1, 0); // READ(6) LBA 3, 1 sector
	wait_irq; read_intr(intr);
	for (i = 0; i < 128; i = i + 1) ram[(BUF >> 2) + i] = 32'hDEADBEEF;
	ti_dma_in(17'd512, BUF, BUF + 32'd512);
	read_intr(intr);
	ok = 1;
	for (i = 0; i < 512; i = i + 1)
		if (ram_byte(BUF + i) !== (pat(3, i) ^ 8'h5C)) ok = 0;
	check(ok, "mounted target 2 (SC2) READ(6) returns target-2 disk data without aliasing target 0/1");
	finish_command(sts);

	for (i = 0; i < 512; i = i + 1) begin
		disk[9*512 + i] = 8'h55;
		ram_put(BUF + i, i[7:0] ^ 8'hC3);
	end
	select_atn6_target(3'd2, 8'h0A, 0, 0, 8'd9, 8'd1, 0); // WRITE(6) LBA 9, 1 sector
	wait_irq; read_intr(intr);
	ini_wr32(BUF);
	ptr_wr32(6'h14, BUF + 32'd512);
	csr_cmd(8'h11);
	esp_wr8(6'h00, 8'h00);
	esp_wr8(6'h01, 8'h02);
	esp_wr8(6'h03, 8'h90);
	wait_irq;
	read_intr(intr);
	finish_command(sts);
	ok = 1;
	for (i = 0; i < 512; i = i + 1)
		if (disk3[9*512 + i] !== (i[7:0] ^ 8'hC3) || disk[9*512 + i] !== 8'h55) ok = 0;
	check(ok && sts == 8'h00, "mounted target 2 (SC2) WRITE(6) updates disk3 without touching disk0");

	//------------------------------------------------------------
	// 9. Wave 5E: WRITE(12) (0xAA) & READ(12) (0xA8) with dual-bank M10K
	//    ping-pong read-ahead cache, FORMAT UNIT (0x04) FmtData=1 IP=1,
	//    and cd_rst_stb pulses on data READ to CD target 3 & ESPCTRL_RESET
	//------------------------------------------------------------
	for (i = 0; i < 1536; i = i + 1)
		ram_put(BUF + i, (i[7:0] ^ 8'h6D) + i[10:8]);
	select_atn12_target(3'd0, 8'hAA, 8'h00,
	                    8'h00, 8'h00, 8'h00, 8'd10,   // LBA 10
	                    8'h00, 8'h00, 8'h00, 8'd3,    // 3 sectors (1536 B)
	                    8'h00, 8'h00);
	wait_irq; read_intr(intr);
	ini_wr32(BUF);
	ptr_wr32(6'h14, BUF + 32'd1536);
	csr_cmd(8'h11);
	esp_wr8(6'h00, 8'h00);
	esp_wr8(6'h01, 8'h06);
	esp_wr8(6'h03, 8'h90);
	wait_irq; read_intr(intr);
	finish_command(sts);
	check(sts == 8'h00, "WRITE(12) 3-sector write completes with GOOD status");

	for (i = 0; i < 384; i = i + 1) ram[(BUF2 >> 2) + i] = 32'hDEADBEEF;
	select_atn12_target(3'd0, 8'hA8, 8'h00,
	                    8'h00, 8'h00, 8'h00, 8'd10,   // LBA 10
	                    8'h00, 8'h00, 8'h00, 8'd3,    // 3 sectors (1536 B)
	                    8'h00, 8'h00);
	wait_irq; read_intr(intr);
	ti_dma_in(17'd1536, BUF2, BUF2 + 32'd1536);
	read_intr(intr);
	finish_command(sts);
	ok = 1;
	for (i = 0; i < 1536; i = i + 1)
		if (ram_byte(BUF2 + i) !== ((i[7:0] ^ 8'h6D) + i[10:8])) ok = 0;
	check(ok && sts == 8'h00 && dut.cache_valid == 2'b11,
	      "READ(12) 3-sector read exercises dual-bank ping-pong prefetch and returns exact bytes");
	for (i = 0; i < 1536; i = i + 1) disk[10*512 + i] = pat(10 + (i / 512), i % 512);

	// FORMAT UNIT (0x04) with FmtData=1 (cdb1[4]=1): 4B defect list header with IP=1 (byte1[3]=1, dl_len=8)
	// + 4B initialization pattern modifier header (pat_len=4) + 12B payload = 20 bytes total
	ram_put(BUF + 0, 8'h00); ram_put(BUF + 1, 8'h08); // IP=1!
	ram_put(BUF + 2, 8'h00); ram_put(BUF + 3, 8'd8);  // defect list length = 8
	ram_put(BUF + 4, 8'h01); ram_put(BUF + 5, 8'h00);
	ram_put(BUF + 6, 8'h00); ram_put(BUF + 7, 8'd4);  // pattern length = 4
	for (i = 8; i < 20; i = i + 1) ram_put(BUF + i, 8'hAA);
	select_atn6_target(3'd0, 8'h04, 8'h10, 8'h00, 8'h00, 8'h00, 8'h00);
	wait_irq; read_intr(intr);
	ini_wr32(BUF);
	ptr_wr32(6'h14, BUF + 32'd32);
	csr_cmd(8'h11);
	esp_wr8(6'h00, 8'd20);
	esp_wr8(6'h01, 8'h00);
	esp_wr8(6'h03, 8'h90);
	wait_irq; read_intr(intr);
	esp_rd8(6'h04, v);
	check(v[2:0] == 3'd3 && dut.cache_valid == 2'b00,
	      "FORMAT UNIT with FmtData=1 and IP=1 consumes 4B+4B+12B payload, invalidates cache, and enters PHASE_ST");
	finish_command(sts);
	check(sts == 8'h00, "FORMAT UNIT with IP=1 completes with GOOD status");

	// cd_rst_stb pulses on data READ to CD target 3 (stopping active CD-DA) and on ESPCTRL_RESET
	img_size = CD_SECTORS * 2048;
	img_mounted_cd = 1; @(posedge clk); img_mounted_cd = 0;
	repeat (4) @(posedge clk);
	i = cd_rst_count;
	select_atn10_target(3'd3, 8'h28, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00,
	                    8'h00, 8'h00, 8'h01, 8'h00);
	wait_irq; read_intr(intr);
	check(cd_rst_count == i + 1, "data READ(10) on CD target 3 pulses cd_rst_stb to stop CD-DA");
	ti_dma_in(17'd512, BUF, BUF + 32'd512);
	read_intr(intr);
	finish_command(sts);

	i = cd_rst_count;
	esp_wr8(6'h20, 8'h02); // ESPCTRL_RESET -> hard_reset
	repeat (4) @(posedge clk);
	esp_wr8(6'h20, 8'h20);
	check(cd_rst_count == i + 1, "ESPCTRL_RESET (hard_reset) pulses cd_rst_stb");

	check(zero_cause == 0,
	      "the ESP never raised an interrupt whose cause reads back as zero");

	if (errors == 0) $display("ALL PASS");
	else             $fatal(1, "%0d FAILURES", errors);
	$finish;
end

endmodule
