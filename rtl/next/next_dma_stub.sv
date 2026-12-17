//============================================================================
//  NeXT DMA controller stub (Fujitsu MB610313)
//
//  Address layout from Previous src/ioMemTabNEXT.c and src/dma.c:
//    0x02000000-0x020003FF  channel CSRs (one long per channel, video
//                           channel CSR at offset 0x180)
//    0x02004000-0x02004FFF  channel next/limit/start/stop/init registers
//
//  No DMA engine yet: the pointer registers are plain storage so the ROM
//  can write and read them back, the CSRs read as 0 (all channels idle).
//
//  The one piece of real behavior is the frame interrupt path from
//  Previous dma.c dma_video_interrupt(): when the video channel limit
//  register (0x02004184) holds the magic value 0xEA, the vertical blank
//  raises INT_VIDEO; any write to the video channel CSR (0x02000180)
//  releases it.
//============================================================================

module next_dma_stub
(
	input         clk,
	input         reset,

	input         sel,
	input  [14:0] addr,          // offset within 0x02000000-0x02004FFF
	input         we,
	input   [1:0] be,
	input  [15:0] wdata,
	output [15:0] rdata,

	input         vbl,           // frame pulse from the video timing
	input         vid_blk_stb,   // 4-scanline block boundary strobe
	input   [7:0] vid_blk,       // current 4-scanline block index (0x00..0xEA)
	output reg    vid_int_set,   // raise INT_VIDEO
	output reg    vid_int_clr    // release INT_VIDEO
);

// pointer register storage, 0x4000-0x4FFF, split into byte arrays so
// each maps onto block RAM (byte lane writes on a single 16-bit array
// do not infer)
reg [7:0] regs_hi [0:2047];
reg [7:0] regs_lo [0:2047];

integer init_i;
initial begin
	for (init_i = 0; init_i < 2048; init_i = init_i + 1) begin
		regs_hi[init_i] = 8'h00;
		regs_lo[init_i] = 8'h00;
	end
end

wire is_regs = addr[14];         // 0x4000 and up
wire [10:0] rindex = addr[11:1];

reg [7:0] q_hi, q_lo;
always @(posedge clk) begin
	if (sel & we & is_regs & be[1]) begin
		regs_hi[rindex] <= wdata[15:8];
		q_hi <= wdata[15:8];
	end
	else q_hi <= regs_hi[rindex];
end
always @(posedge clk) begin
	if (sel & we & is_regs & be[0]) begin
		regs_lo[rindex] <= wdata[7:0];
		q_lo <= wdata[7:0];
	end
	else q_lo <= regs_lo[rindex];
end

// CHANNEL_VIDEO CSR (0x0180) and limit register (long at 0x4184)
reg  [7:0] vid_csr;
reg [31:0] vid_limit;
wire is_vid_csr = !is_regs && (addr[13:2] == 12'h060);
wire is_vid_lim =  is_regs && (addr[13:2] == 12'h061);
wire [7:0] csr_or = (be[1] ? wdata[15:8] : 8'h00) | (be[0] ? wdata[7:0] : 8'h00);

assign rdata = is_vid_lim ? (addr[1] ? vid_limit[15:0] : vid_limit[31:16]) :
               is_regs    ? {q_hi, q_lo} :
               (is_vid_csr && !addr[1]) ? {vid_csr, 8'h00} : 16'h0000;

wire vid_hit = (vid_limit == 32'h000000EA) ? vbl :
               (vid_blk_stb && (vid_limit != 32'd0) &&
                (vid_limit < 32'h000000EA) && (vid_limit[7:0] == vid_blk));

always @(posedge clk) begin
	vid_int_set <= 0;
	vid_int_clr <= 0;

	if (reset) begin
		vid_csr   <= 8'd0;
		vid_limit <= 32'd0;
	end
	else begin
		if (sel & we & is_vid_lim) begin // 0x4184
			if (!addr[1]) begin
				if (be[1]) vid_limit[31:24] <= wdata[15:8];
				if (be[0]) vid_limit[23:16] <= wdata[7:0];
			end
			else begin
				if (be[1]) vid_limit[15:8] <= wdata[15:8];
				if (be[0]) vid_limit[7:0]  <= wdata[7:0];
			end
		end

		if (sel & we & is_vid_csr & !addr[1] & (csr_or != 8'd0)) begin
			if (csr_or[4]) vid_csr    <= vid_csr & ~8'b00011011;
			if (csr_or[1]) vid_csr[1] <= 1'b1;
			if (csr_or[0]) vid_csr[0] <= 1'b1;
			if (csr_or[3]) vid_csr[3] <= 1'b0;
			if (csr_or[4] || csr_or[3] || !vid_csr[3]) vid_int_clr <= 1'b1;
		end

		// dma_video_interrupt() in Previous src/dma.c
		if (vid_hit) begin
			vid_csr[3] <= 1'b1;
			if (vid_csr[1]) vid_csr[1] <= 1'b0;
			else            vid_csr[0] <= 1'b0;
			vid_int_set <= 1'b1;
		end
	end
end

endmodule
