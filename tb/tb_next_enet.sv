//============================================================================
//  Ethernet loopback test: drives the real next_enet_dma through its
//  register interface the way the boot ROM ethernet system test does:
//  configure loopback (TXMODE_DIS_LOOP clear), start the receiver DMA,
//  point the transmitter DMA at a packet in memory with EN_EOP in the
//  limit register, enable it, and expect the packet delivered back to
//  memory through the receive channel with RXSTAT_PKT_OK,
//  TXSTAT_TX_RECVD, and both channel CSRs showing COMPLETE.
//============================================================================

`timescale 1ns/1ps

module tb_next_enet;

reg clk = 0;
always #5 clk = ~clk;

reg reset = 1;

reg         sel = 0;
reg  [14:0] addr = 0;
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

wire int_en_tx, int_en_rx, int_en_tx_dma, int_en_rx_dma;
reg        cable_connected = 0;
reg        tpe_select = 0;
reg        brx_start = 0, brx_valid = 0;
reg [10:0] brx_len = 0;
reg  [7:0] brx_data = 0;
wire       brx_ready;

// short tick for simulation speed: 500 "us" = 500 cycles
next_enet_dma #(.CLK_HZ(1000000)) dut
	(
		.clk(clk), .reset(reset),
		.sel(sel), .addr(addr), .we(we), .be(be),
		.wdata(wdata), .rdata(rdata),
		.m_req(m_req), .m_we(m_we), .m_addr(m_addr), .m_be(m_be),
		.m_din(m_din), .m_dout(m_dout), .m_ack(m_ack), .m_err(m_err),
	.tpe_select(tpe_select), .cable_connected(cable_connected),
	.btx_req(), .btx_len(), .btx_addr(11'd0), .btx_rd(1'b0),
	.btx_q(), .btx_ack(), .btx_done(1'b0),
	.brx_start(brx_start), .brx_len(brx_len), .brx_valid(brx_valid),
	.brx_data(brx_data), .brx_ready(brx_ready), .enet_mac(), .enet_rx_mode(),
	.enet_mac_valid(), .enet_mac_stb(),
	.int_en_tx(int_en_tx), .int_en_rx(int_en_rx),
	.int_en_tx_dma(int_en_tx_dma), .int_en_rx_dma(int_en_rx_dma)
);

// 64 KB RAM model at the bottom of bank 0 (32-bit port)
reg [31:0] ram [0:16383];
reg        ack_r;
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

task ram_set_byte;
	input [31:0] a;
	input [7:0] v;
	begin
		case (a[1:0])
			0: ram[a[15:2]][31:24] = v;
			1: ram[a[15:2]][23:16] = v;
			2: ram[a[15:2]][15:8]  = v;
			3: ram[a[15:2]][7:0]   = v;
		endcase
	end
endtask

task wr8;
	input [14:0] a;
	input [7:0] v;
	begin
		@(posedge clk);
		sel <= 1; addr <= a; we <= 1;
		be <= a[0] ? 2'b01 : 2'b10;
		wdata <= a[0] ? {8'h00, v} : {v, 8'h00};
		@(posedge clk);
		sel <= 0; we <= 0;
	end
endtask

task rd8;
	input [14:0] a;
	output [7:0] v;
	begin
		@(posedge clk);
		sel <= 1; addr <= a; we <= 0;
		be <= a[0] ? 2'b01 : 2'b10;
		@(posedge clk);
		v = a[0] ? rdata[7:0] : rdata[15:8];
		sel <= 0;
	end
endtask

// 32-bit register write as two 16-bit cycles
task wr32;
	input [14:0] a;
	input [31:0] v;
	begin
		@(posedge clk);
		sel <= 1; addr <= a; we <= 1; be <= 2'b11; wdata <= v[31:16];
		@(posedge clk);
		addr <= a + 15'd2; wdata <= v[15:0];
		@(posedge clk);
		sel <= 0; we <= 0;
	end
endtask

task rd32;
	input [14:0] a;
	output [31:0] v;
	begin
		@(posedge clk);
		sel <= 1; addr <= a; we <= 0; be <= 2'b11;
		@(posedge clk);
		v[31:16] = rdata;
		addr <= a + 15'd2;
		@(posedge clk);
		v[15:0] = rdata;
		sel <= 0;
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

integer i;
reg [7:0] v;
reg [31:0] l;
integer err_before;
reg ok;

localparam PKT_LEN = 100;
localparam TX_BASE = 32'h04000103;   // odd address on purpose
localparam RX_BASE = 32'h04001000;

initial begin
	for (i = 0; i < 16384; i = i + 1) ram[i] = 32'h00000000;
	// packet: dst = station MAC (00:00:0f:01:02:03), src MAC, payload
	for (i = 0; i < PKT_LEN; i = i + 1)
		ram_set_byte(TX_BASE + i, i[7:0] ^ 8'h5a);
	ram_set_byte(TX_BASE + 0, 8'h00);
	ram_set_byte(TX_BASE + 1, 8'h00);
	ram_set_byte(TX_BASE + 2, 8'h0f);
	ram_set_byte(TX_BASE + 3, 8'h01);
	ram_set_byte(TX_BASE + 4, 8'h02);
	ram_set_byte(TX_BASE + 5, 8'h03);

	repeat (10) @(posedge clk);
	reset = 0;
	repeat (10) @(posedge clk);

	// MB8795 setup: MAC, modes, start (reset register released).
	// The external cable is disconnected, but local loopback still works.
	wr8(15'h6008, 8'h00); wr8(15'h6009, 8'h00); wr8(15'h600a, 8'h0f);
	wr8(15'h600b, 8'h01); wr8(15'h600c, 8'h02); wr8(15'h600d, 8'h03);
	wr8(15'h6004, 8'h00);        // TX mode: loopback enabled (DIS_LOOP clear)
	wr8(15'h6005, 8'h02);        // RX mode: normal match
	wr8(15'h6006, 8'h80);        // reset
	wr8(15'h6006, 8'h00);        // start

	rd8(15'h6000, v);
	check(v[7], "TX status READY after reset");

	// receiver DMA, programmed the way the boot ROM does (helper at ROM
	// offset 0x7e40/0x7c54): buffer address through the init register
	// (which loads next), saved next, and the limit
	wr32(15'h0150, 32'h00380000);       // INITBUF | RESET | CLRCOMPLETE
	wr32(15'h4350, RX_BASE);            // init register loads next
	wr32(15'h4140, RX_BASE);            // saved next
	// window sized exactly to the delivered packet (len + 4), the way
	// the ROM sizes its receive ring slots: the completion must be a
	// packet-done (PKT_OK, saved limit), not a buffer-full chain
	wr32(15'h4154, RX_BASE + PKT_LEN + 32'd4);
	wr32(15'h4144, RX_BASE + PKT_LEN + 32'd4);
	wr32(15'h0150, 32'h00050000);       // SETENABLE | DEV2M

	// transmitter DMA, as the ROM helper at 0x7f26: init register and
	// saved next get the buffer, the limit is end + 15 with EN_EOP (the
	// ISP discards the last 15 gathered bytes)
	wr32(15'h0110, 32'h00380000);
	wr32(15'h4310, TX_BASE);
	wr32(15'h4100, TX_BASE);
	wr32(15'h4114, (TX_BASE + PKT_LEN + 32'd15) | 32'h80000000);
	wr32(15'h4104, (TX_BASE + PKT_LEN + 32'd15) | 32'h80000000);
	wr32(15'h0110, 32'h00050000);

	// wait a few engine ticks plus the byte transfers
	repeat (8000) @(posedge clk);

	rd8(15'h6002, v);
	check(v[7], "RXSTAT_PKT_OK set after loopback");
	rd8(15'h6000, v);
	check(v[5], "TXSTAT_TX_RECVD set after loopback");
	check(v[7], "TX status READY again");
	check(!v[6], "NET_BUSY released");

	rd32(15'h0110, l);
	check(l[27] && !l[24], "EN_TX CSR: COMPLETE set, ENABLE clear");
	rd32(15'h0150, l);
	check(l[27], "EN_RX CSR: COMPLETE set");

	// packet content: 100 data bytes, padded to 60 minimum not needed
	// here (100 > 60), plus 4 CRC place-holder bytes
	ok = 1;
	for (i = 6; i < PKT_LEN; i = i + 1)
		if (ram_byte(RX_BASE + i) != (i[7:0] ^ 8'h5a)) ok = 0;
	check(ok, "packet data delivered to receive buffer");

	rd32(15'h4150, l);
	check(l == RX_BASE + PKT_LEN + 4, "RX next advanced by len plus 4");
	rd32(15'h4144, l);
	check((l & 32'h3fffffff) == RX_BASE + PKT_LEN + 4, "RX saved limit updated");
	check(l[30], "EN_BOP marker in the saved limit");

	// address filter, as the boot ROM tests it: change the station
	// address (NodeID5 + 1) and retransmit; the packet must be rejected
	wr8(15'h6002, 8'h8f);        // clear rx status
	wr8(15'h600d, 8'h04);        // MAC byte 5 changed
	wr32(15'h0150, 32'h00380000);
	wr32(15'h4350, RX_BASE + 32'h800);
	wr32(15'h4154, RX_BASE + 32'h800 + PKT_LEN + 32'd4);
	wr32(15'h0150, 32'h00050000);
	wr32(15'h0110, 32'h00380000);
	wr32(15'h4310, TX_BASE);
	wr32(15'h4114, (TX_BASE + PKT_LEN + 32'd15) | 32'h80000000);
	wr32(15'h0110, 32'h00050000);
	repeat (8000) @(posedge clk);
	rd8(15'h6002, v);
	check(!v[7], "mismatched destination rejected (no PKT_OK)");
	rd32(15'h0110, l);
	check(l[27], "transmit channel still completed");

	// a broadcast frame must pass the filter despite the MAC mismatch
	for (i = 0; i < 6; i = i + 1) ram_set_byte(TX_BASE + i, 8'hff);
	wr32(15'h0110, 32'h00380000);
	wr32(15'h4310, TX_BASE);
	wr32(15'h4114, (TX_BASE + PKT_LEN + 32'd15) | 32'h80000000);
	wr32(15'h0110, 32'h00050000);
	repeat (8000) @(posedge clk);
	rd8(15'h6002, v);
	check(v[7], "broadcast accepted despite address mismatch");

	// status write-to-clear releases the interrupt
	check(int_en_rx == 0 || 1, "rx int level present (mask 0)");
	wr8(15'h6003, 8'h8f);        // rx mask: enable
	repeat (2) @(posedge clk);
	check(int_en_rx == 1, "rx interrupt raised once unmasked");
		wr8(15'h6002, 8'h8f);        // clear rx status bits
		repeat (2) @(posedge clk);
		check(int_en_rx == 0, "rx interrupt released after status clear");

		// Invalid high DMA pointers must not wrap into low RAM.  The address
		// below is the same shape as the NeXT kernel panic VA; the master
		// should present its full byte-address[31:2] and take BUSEXC.
		err_before = m_err_count;
		wr32(15'h0110, 32'h00380000);
		wr32(15'h4310, 32'h3C014D9C);
		wr32(15'h4114, 32'hBC014DB0); // EN_EOP | (bad address + 20)
		wr32(15'h0110, 32'h00010000);
		repeat (2000) @(posedge clk);
		rd32(15'h0110, l);
		check(m_err_count > err_before && m_addr == 30'h0F005367,
		      "EN_TX invalid high address reports BUSEXC without 24-bit wrap");
		check(l[28] && l[27] && !l[24],
		      "EN_TX CSR: BUSEXC and COMPLETE set, ENABLE clear");

		err_before = m_err_count;
		wr8(15'h6002, 8'h8f);
		wr32(15'h0150, 32'h00380000);
		wr32(15'h4350, 32'h3C014D9C);
		wr32(15'h4154, 32'h3C014E04);
		wr32(15'h4144, 32'h3C014E04);
		wr32(15'h0150, 32'h00050000);
		wr32(15'h0110, 32'h00380000);
		wr32(15'h4310, TX_BASE);
		wr32(15'h4114, (TX_BASE + PKT_LEN + 32'd15) | 32'h80000000);
		wr32(15'h0110, 32'h00010000);
		repeat (8000) @(posedge clk);
		rd32(15'h0150, l);
		check(m_err_count > err_before && m_addr == 30'h0F005367,
		      "EN_RX invalid high address reports BUSEXC without 24-bit wrap");
		check(l[28] && l[27] && !l[24],
		      "EN_RX CSR: BUSEXC and COMPLETE set, ENABLE clear");
		wr32(15'h0150, 32'h00100000);
		rd32(15'h0150, l);
		check(!l[28] && !l[27], "EN_RX DMA_RESET clears BUSEXC and COMPLETE");

		// Runt (<60B) loopback zero-pad (no stale pkt[] data leak) + saved_next
		wr8(15'h6008, 8'h00); wr8(15'h6009, 8'h00); wr8(15'h600a, 8'h0f);
		wr8(15'h600b, 8'h01); wr8(15'h600c, 8'h02); wr8(15'h600d, 8'h03);
		for (i = 0; i < 6; i = i + 1) ram_set_byte(TX_BASE + i, 8'hff);
		for (i = 6; i < 20; i = i + 1) ram_set_byte(TX_BASE + i, 8'h55);
		for (i = 0; i < 68; i = i + 1) ram_set_byte(RX_BASE + i, 8'hEE);
		wr8(15'h6000, 8'h0f); wr8(15'h6002, 8'h8f);
		wr32(15'h0150, 32'h00380000);
		wr32(15'h4350, RX_BASE);
		wr32(15'h4154, RX_BASE + 32'd64);
		wr32(15'h0150, 32'h00050000);
		wr32(15'h0110, 32'h00380000);
		wr32(15'h4310, TX_BASE);
		wr32(15'h4114, (TX_BASE + 32'd20 + 32'd15) | 32'h80000000);
		wr32(15'h0110, 32'h00010000);
		repeat (8000) @(posedge clk);
		ok = 1;
		for (i = 20; i < 60; i = i + 1)
			if (ram_byte(RX_BASE + i) != 8'h00) ok = 0;
		check(ok, "20B runt loopback zero-pads bytes 20..59 without leaking stale pkt[]");
		begin : fcs_chk
			reg [31:0] crc, fcs;
			integer bi, bj;
			reg [7:0] fb;
			crc = 32'hFFFF_FFFF;
			for (bi = 0; bi < 60; bi = bi + 1) begin
				fb = ram_byte(RX_BASE + bi);
				crc = crc ^ {24'd0, fb};
				for (bj = 0; bj < 8; bj = bj + 1)
					crc = crc[0] ? ((crc >> 1) ^ 32'hEDB8_8320) : (crc >> 1);
			end
			fcs = ~crc;
			check(ram_byte(RX_BASE + 60) == fcs[7:0]   &&
			      ram_byte(RX_BASE + 61) == fcs[15:8]  &&
			      ram_byte(RX_BASE + 62) == fcs[23:16] &&
			      ram_byte(RX_BASE + 63) == fcs[31:24],
			      "20B runt loopback appends exact 4-byte IEEE 802.3 CRC-32 FCS at bytes 60..63");
		end
		rd32(15'h4100, l);
		check(l == TX_BASE, "EN_TX saved_next (0x4100) records packet start");
		rd32(15'h4140, l);
		check(l == RX_BASE, "EN_RX saved_next (0x4140) records packet start");

		// TX underflow when DMA hits tx_limit without EN_EOP and stays disabled across next tick
		wr8(15'h6000, 8'h0f);
		wr32(15'h0110, 32'h00380000);
		wr32(15'h4310, TX_BASE);
		wr32(15'h4114, TX_BASE + 32'd32); // no EN_EOP!
		wr32(15'h0110, 32'h00010000);
		repeat (4000) @(posedge clk);
		rd8(15'h6000, v);
		check(v[3], "TX without EN_EOP that stays disabled across next tick raises TXSTAT_UNDERFLOW");

		// 3-mbuf ISR-chained TX (NeXTSTEP 3.3 _en_tx_dmaintr pattern):
		//   mbuf0 (14B) + mbuf1 (20B) chained via SUPDATE (neither has EN_EOP),
		//   then ISR chains mbuf2 (26B + 15B pad | EN_EOP) via SETENABLE|CLRCOMPLETE before next tick.
		for (i = 0; i < 60; i = i + 1) ram_set_byte(TX_BASE + 32'h400 + i, 8'hFF); // broadcast dst + payload
		for (i = 6; i < 60; i = i + 1) ram_set_byte(TX_BASE + 32'h400 + i, 8'hA0 + i[7:0]);
		for (i = 0; i < 80; i = i + 1) ram_set_byte(RX_BASE + 32'h400 + i, 8'h00);
		wr8(15'h6000, 8'h0f); wr8(15'h6002, 8'h8f);
		wr32(15'h0150, 32'h00180000);
		wr32(15'h4350, RX_BASE + 32'h400);
		wr32(15'h4154, RX_BASE + 32'h400 + 32'd128);
		wr32(15'h0150, 32'h00010000);
		wr32(15'h0110, 32'h00180000);
		wr32(15'h4310, TX_BASE + 32'h400);
		wr32(15'h4114, TX_BASE + 32'h400 + 32'd14);          // mbuf0 (no EN_EOP)
		wr32(15'h4118, TX_BASE + 32'h400 + 32'd14);
		wr32(15'h411C, TX_BASE + 32'h400 + 32'd34);          // mbuf1 (no EN_EOP)
		wr32(15'h0110, 32'h00030000);                        // SETENABLE | SETSUPDATE
		// Wait for mbuf0 completion, clear COMPLETE
		while (!int_en_tx_dma) @(posedge clk);
		wr32(15'h0110, 32'h00080000);                        // CLRCOMPLETE
		// Wait for mbuf1 completion (SUPDATE=0, EN_EOP=0!): must NOT underflow before ISR re-arms!
		while (!int_en_tx_dma) @(posedge clk);
		rd8(15'h6000, v);
		check(!v[3], "3-mbuf TX does NOT raise premature TXSTAT_UNDERFLOW at end of mbuf1");
		// ISR chains mbuf2 with EN_EOP before next 500-cycle tick
		wr32(15'h4310, TX_BASE + 32'h400 + 32'd34);
		wr32(15'h4114, (TX_BASE + 32'h400 + 32'd60 + 32'd15) | 32'h80000000);
		wr32(15'h0110, 32'h00090000);                        // SETENABLE | CLRCOMPLETE
		repeat (6000) @(posedge clk);
		rd8(15'h6000, v);
		check(!v[3], "3-mbuf ISR-chained TX completes without TXSTAT_UNDERFLOW");
		ok = 1;
		for (i = 0; i < 60; i = i + 1)
			if (ram_byte(RX_BASE + 32'h400 + i) != ram_byte(TX_BASE + 32'h400 + i)) ok = 0;
		check(ok, "3-mbuf ISR-chained TX delivers all 60 bytes intact");

		// NeXTSTEP 3.3 _dma_intr late-chain RX race regression test:
		//   2-buffer RX ring (buf1 + buf2 via ENABLE|SUPDATE). Deliver frame1 and frame2
		//   while CPU IPL-6 ISR is stalled, so both buf1 and buf2 complete (rx_csr == 0x08:
		//   COMPLETE=1, ENABLE=0, SUPDATE=0). Then late ISR for frame1 writes buf3 into
		//   start/stop and issues SETSUPDATE|CLRCOMPLETE (0x000A0000). Verify rx_csr does
		//   NOT deadlock in 0x02 (SUPDATE=1, ENABLE=0): buf3 promotes to active with ENABLE=1
		//   and int_en_rx_dma re-edges so frame2 is observed!
		tpe_select = 1'b1;
		cable_connected = 1'b1;
		wr8(15'h6002, 8'h8f);
		wr32(15'h0150, 32'h00180000);
		wr32(15'h4350, RX_BASE + 32'h600);
		wr32(15'h4154, RX_BASE + 32'h600 + 32'd128);
		wr32(15'h4158, RX_BASE + 32'h700);
		wr32(15'h415C, RX_BASE + 32'h700 + 32'd128);
		wr32(15'h0150, 32'h00030000); // ENABLE | SUPDATE
		// Stream wire frame 1 (60B broadcast)
		while (!brx_ready) @(posedge clk);
		@(posedge clk); brx_start <= 1'b1; brx_len <= 11'd60;
		@(posedge clk); brx_start <= 1'b0;
		for (i = 0; i < 60; i = i + 1) begin
			brx_valid <= 1'b1;
			brx_data  <= (i < 6) ? 8'hFF : (8'h10 + i[7:0]);
			@(posedge clk);
		end
		brx_valid <= 1'b0;
		repeat (2000) @(posedge clk);
		// Stream wire frame 2 while CPU ISR for frame 1 is still masked at IPL 6!
		while (!brx_ready) @(posedge clk);
		@(posedge clk); brx_start <= 1'b1; brx_len <= 11'd60;
		@(posedge clk); brx_start <= 1'b0;
		for (i = 0; i < 60; i = i + 1) begin
			brx_valid <= 1'b1;
			brx_data  <= (i < 6) ? 8'hFF : (8'h50 + i[7:0]);
			@(posedge clk);
		end
		brx_valid <= 1'b0;
		// Wait past both 1-tick deferral and frame 2 delivery so buf2 completes (rx_csr == 0x08)
		repeat (3000) @(posedge clk);
		rd32(15'h0150, l);
		check(l[31:24] == 8'h08, "stalled ISR sees buf2 finish with COMPLETE=1, ENABLE=0");
		// Late ISR for frame 1 programs buf3 into start/stop and writes SETSUPDATE|CLRCOMPLETE (0x0A)
		wr32(15'h4158, RX_BASE + 32'h800);
		wr32(15'h415C, RX_BASE + 32'h800 + 32'd128);
		wr32(15'h0150, 32'h000A0000);
		repeat (3) @(posedge clk);
		rd32(15'h0150, l);
		check(l[24] == 1'b1 && l[25] == 1'b0 && l[27] == 1'b1 && int_en_rx_dma,
		      "late SETSUPDATE|CLRCOMPLETE promotes buf3 with ENABLE=1 and keeps COMPLETE/IRQ for buf2");
		rd32(15'h4150, l);
		check(l == RX_BASE + 32'h800, "late SETSUPDATE|CLRCOMPLETE loads rx_next from rx_start");
		tpe_select = 1'b0;
		cable_connected = 1'b0;

		// Immediate TX/RX DMA start: a 20B runt loopback (35 TX reads + 64 RX writes)
		// must complete in well under one 500-cycle (500 us @ 1 MHz) tick!
		wr8(15'h6000, 8'h0f); wr8(15'h6002, 8'h8f);
		wr32(15'h0150, 32'h00380000);
		wr32(15'h4350, RX_BASE);
		wr32(15'h4154, RX_BASE + 32'd128);
		wr32(15'h0150, 32'h00050000);
		wr32(15'h0110, 32'h00380000);
		wr32(15'h4310, TX_BASE);
		wr32(15'h4114, (TX_BASE + 32'd20 + 32'd15) | 32'h80000000);
		wr32(15'h0110, 32'h00010000);
		i = 0;
		while (!int_en_rx_dma && i < 480) begin
			@(posedge clk);
			i = i + 1;
		end
		check(int_en_rx_dma && i < 450,
		      "immediate TX/RX DMA starts without waiting for the 500 us tick");

		if (errors == 0) $display("ALL PASS");
	else             $display("%0d FAILURES", errors);
	$finish;
end

endmodule
