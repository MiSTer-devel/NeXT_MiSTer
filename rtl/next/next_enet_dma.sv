//============================================================================
//  Ethernet controller (Fujitsu MB8795) with its two DMA channels
//
//  MB8795 registers 0x02006000-0x0200600F, DMA channel registers for
//  Ethernet Transmit (CSR 0x02000110, pointers 0x02004100-0x0200411C,
//  init 0x02004310) and Ethernet Receive (CSR 0x02000150, pointers
//  0x02004140-0x0200415C, init 0x02004350).
//
//  Modeled on Previous src/ethernet.c and the ethernet parts of
//  src/dma.c.  Implemented: the register set, the CSR command protocol
//  (the 68040 command byte placement is handled by ORing the byte lanes
//  of the 32-bit write, exactly like DMA_CSR_Write in dma.c), the DMA
//  chaining bits (SUPDATE reloads next/limit from start/stop), and a
//  transfer engine that performs local loopback: when the transmitter
//  is started with TXMODE_DIS_LOOP clear, the packet is read from
//  memory through the EN_TX channel (next up to limit, EN_EOP flag in
//  the limit register ends the packet), padded to the 60 byte minimum,
//  a 4 byte place-holder CRC is appended, and it is delivered back
//  through the EN_RX channel with RXSTAT_PKT_OK and TXSTAT_TX_RECVD
//  raised.  This is the path the boot ROM ethernet system test
//  exercises.  The engine ticks every 500 microseconds, the enet_io
//  rate Previous uses for the hardware test.
//
//  Real network connectivity is a TODO (docs/PORTING.md).
//============================================================================

module next_enet_dma #(parameter CLK_HZ = 100000000)
(
	input         clk,
	input         reset,

	// register access
	input         sel,
	input  [14:0] addr,          // io_off[14:0]
	input         we,
	input   [1:0] be,
	input  [15:0] wdata,
	output [15:0] rdata,

	// RAM master port (32-bit, level req / level ack)
	output reg        m_req,
	output reg        m_we,
	output reg [29:0] m_addr,
	output reg  [3:0] m_be,
	output     [31:0] m_din,
	input      [31:0] m_dout,
	input             m_ack,
	input             m_err,

	// BMAP twisted-pair select and external link state.  Loopback remains
	// local even when the cable is disconnected; only wire modes fail.
	input         tpe_select,
	input         cable_connected,

	// frame bridge (next_enet_bridge): when the guest runs with the
	// loopback disabled, transmitted frames stream out here and
	// received frames stream in, taking the place of the wire
	output reg        btx_req,       // a transmitted frame is ready
	output reg [10:0] btx_len,
	input      [10:0] btx_addr,      // byte fetch within the frame
	input             btx_rd,
	output      [7:0] btx_q,
	output reg        btx_ack,
	input             btx_done,      // bridge finished with the frame

	input             brx_start,     // bridge starts delivering a frame
	input      [10:0] brx_len,
	input             brx_valid,     // one byte per cycle while high
	input       [7:0] brx_data,
	output            brx_ready,     // engine can accept the stream
	output     [47:0] enet_mac,      // station address (NodeID registers)
	output      [1:0] enet_rx_mode,  // MB8795 rx_mode[1:0] filter mode
	output reg        enet_mac_valid,// high once NodeID5 (0x600D) written
	output reg        enet_mac_stb,  // 1-cycle pulse on MAC/rx_mode change

	// interrupt levels
	output        int_en_tx,     // MB8795 transmitter
	output        int_en_rx,     // MB8795 receiver
	output        int_en_tx_dma, // EN_TX channel complete
	output        int_en_rx_dma  // EN_RX channel complete
);

//----------------------------------------------------------------------------
// MB8795 registers
//----------------------------------------------------------------------------

localparam TXSTAT_READY    = 8'h80, TXSTAT_NET_BUSY = 8'h40,
           TXSTAT_TX_RECVD = 8'h20, TXSTAT_UNDERFLOW = 8'h08,
           TXSTAT_16COLLS  = 8'h02;
localparam RXSTAT_PKT_OK   = 8'h80, RXSTAT_SHORT_PKT = 8'h08,
           RXSTAT_OVERFLOW = 8'h01;
localparam TXMODE_DIS_LOOP = 8'h02;
localparam RXMODE_ENA_SHORT= 8'h08;

reg [7:0] tx_status, tx_mask, rx_status, rx_mask;
reg [7:0] tx_mode, rx_mode;
reg       en_stopped;
reg [7:0] mac0, mac1, mac2, mac3, mac4, mac5;

assign enet_mac     = {mac0, mac1, mac2, mac3, mac4, mac5};
assign enet_rx_mode = rx_mode[1:0];

assign int_en_tx = |(tx_status & tx_mask & 8'h2F);
assign int_en_rx = |(rx_status & rx_mask & 8'h8F);

//----------------------------------------------------------------------------
// DMA channel registers (EN_TX and EN_RX)
//----------------------------------------------------------------------------

localparam CSR_ENABLE = 0, CSR_SUPDATE = 1, CSR_COMPLETE = 3, CSR_BUSEXC = 4;

reg  [7:0] tx_csr, rx_csr;
reg [31:0] tx_next, tx_limit, tx_start, tx_stop;
reg [31:0] rx_next, rx_limit, rx_start, rx_stop;
reg [31:0] tx_snext, rx_snext, rx_slimit;
reg        rx_hold_once, rx_reirq;

assign int_en_tx_dma = tx_csr[CSR_COMPLETE];
assign int_en_rx_dma = rx_csr[CSR_COMPLETE] & ~rx_reirq;

// EN_EOP 0x80000000, EN_BOP 0x40000000
wire [31:0] tx_limit_addr = tx_limit & 32'h3FFFFFFF;

//----------------------------------------------------------------------------
// register read mux
//----------------------------------------------------------------------------

wire is_mb     = (addr[14:4] == 11'h600);      // 0x6000-0x600F
wire is_txcsr  = (addr[14:2] == 13'h044);      // 0x0110-0x0113
wire is_rxcsr  = (addr[14:2] == 13'h054);      // 0x0150-0x0153
wire is_txsnxt = (addr[14:2] == 13'h1040);     // 0x4100-0x4103
wire is_txptr  = (addr[14:4] == 11'h411);      // 0x4110-0x411F
wire is_rxsnxt = (addr[14:2] == 13'h1050);     // 0x4140-0x4143
wire is_rxslim = (addr[14:2] == 13'h1051);     // 0x4144-0x4147
wire is_rxptr  = (addr[14:4] == 11'h415);      // 0x4150-0x415F
wire is_txini  = (addr[14:2] == 13'h10C4);     // 0x4310-0x4313
wire is_rxini  = (addr[14:2] == 13'h10D4);     // 0x4350-0x4353

wire [7:0] mb_rd_even =
	(addr[3:1] == 3'h0) ? tx_status :
	(addr[3:1] == 3'h1) ? rx_status :
	(addr[3:1] == 3'h2) ? tx_mode :
	(addr[3:1] == 3'h4) ? mac0 :
	(addr[3:1] == 3'h5) ? mac2 :
	(addr[3:1] == 3'h6) ? mac4 : 8'h00;

wire [7:0] mb_rd_odd =
	(addr[3:1] == 3'h0) ? (tx_mask & 8'hAF) :
	(addr[3:1] == 3'h1) ? (rx_mask & 8'h9F) :
	(addr[3:1] == 3'h2) ? rx_mode :
	(addr[3:1] == 3'h4) ? mac1 :
	(addr[3:1] == 3'h5) ? mac3 :
	(addr[3:1] == 3'h6) ? mac5 : 8'h00;

// pointer register long read (word offset addr[3:2] within the active group)
wire [31:0] tx_ptr_q =
	(addr[3:2] == 2'd0) ? tx_next :
	(addr[3:2] == 2'd1) ? tx_limit :
	(addr[3:2] == 2'd2) ? tx_start : tx_stop;

wire [31:0] rx_ptr_q =
	(addr[3:2] == 2'd0) ? rx_next :
	(addr[3:2] == 2'd1) ? rx_limit :
	(addr[3:2] == 2'd2) ? rx_start : rx_stop;

wire [31:0] long_q = is_txcsr  ? {tx_csr, 24'h000000} :
                     is_rxcsr  ? {rx_csr, 24'h000000} :
                     is_txsnxt ? tx_snext :
                     is_txptr  ? tx_ptr_q :
                     is_rxsnxt ? rx_snext :
                     is_rxslim ? rx_slimit :
                     is_rxptr  ? rx_ptr_q :
                     is_txini  ? tx_next :
                     is_rxini  ? rx_next : 32'h00000000;

assign rdata = is_mb ? {mb_rd_even, mb_rd_odd} :
               (addr[1] ? long_q[15:0] : long_q[31:16]);

//----------------------------------------------------------------------------
// packet buffer (single, loopback only)
//----------------------------------------------------------------------------

reg  [7:0] pkt [0:2047];
reg  [7:0] pkt_q;
reg        pkt_pad_zero;
reg [10:0] pkt_valid_len;
reg [31:0] rx_crc;
wire [7:0] pkt_out     = pkt_pad_zero ? 8'h00 : pkt_q;
wire       in_rx_fcs   = (rx_len >= 12'd4) && (rx_pos >= (rx_len - 12'd4));
wire [7:0] rx_byte_out = in_rx_fcs ? ~rx_crc[7:0] : pkt_out;
assign btx_q = pkt_out;
assign m_din = {4{rx_byte_out}};

function automatic [31:0] crc32_step;
	input [31:0] c_in;
	input  [7:0] b_in;
	reg [31:0] c;
	integer k;
	begin
		c = c_in ^ {24'd0, b_in};
		for (k = 0; k < 8; k = k + 1)
			c = c[0] ? ((c >> 1) ^ 32'hEDB8_8320) : (c >> 1);
		crc32_step = c;
	end
endfunction

reg [11:0] tx_len;               // bytes gathered from memory
reg [11:0] rx_len;               // bytes pending delivery to memory
reg [11:0] rx_pos;
reg        rx_from_loop;
reg        rx_chained;

// destination address filter evaluated on the fly during byte 0..5 capture
// so the buffer array keeps a single read port without 48 FFs of dst bytes
reg        dst_me04, dst_me5, dst_bc, dst_mc, dst_lmc;

function automatic [7:0] mac_at;
	input [2:0] idx;
	case (idx)
		3'd0: mac_at = mac0;
		3'd1: mac_at = mac1;
		3'd2: mac_at = mac2;
		3'd3: mac_at = mac3;
		3'd4: mac_at = mac4;
		default: mac_at = mac5;
	endcase
endfunction

// enet_packet_for_me() in ethernet.c (non-turbo)
wire match_me  = dst_me04 && (dst_me5 || rx_mode[4]);   // RXMODE_ADDR_SIZE
wire match_bc  = dst_bc;
wire match_mc  = dst_mc;
wire match_lmc = dst_lmc;
wire pkt_for_me =
	(rx_mode[1:0] == 2'd0) ? 1'b0 :                      // RX_NOPACKETS
	(rx_mode[1:0] == 2'd1) ? (match_bc | match_me | match_lmc) :
	(rx_mode[1:0] == 2'd2) ? (match_bc | match_me | match_mc) :
	1'b1;                                                // RX_PROMISCUOUS

//----------------------------------------------------------------------------
// engine
//----------------------------------------------------------------------------

localparam US_TICK = CLK_HZ / 1000000 * 500;   // 500 us
reg [$clog2(US_TICK)-1:0] tickcnt;
wire tick = (tickcnt == US_TICK-1);

localparam E_IDLE   = 4'd0,
           E_TX_RD  = 4'd1,     // issue memory read for one byte
           E_TX_ACK = 4'd2,
           E_TX_END = 4'd3,
           E_RX_WR  = 4'd4,
           E_RX_ACK = 4'd5,
           E_RX_END = 4'd6,
           E_BTX    = 4'd7,     // frame parked for the bridge to fetch
           E_BRX    = 4'd8,
           E_RX_PRE = 4'd9;     // buffer read data settles     // frame streaming in from the bridge

(* syn_encoding = "user" *) reg [3:0] est;

assign brx_ready = cable_connected && (est == E_IDLE) &&
                   (rx_len == 0) && !en_stopped && !rx_reirq;

wire loopback = !tpe_select && !(tx_mode & TXMODE_DIS_LOOP);
wire wire_connected = cable_connected && !loopback;

// helper: byte lane select for a byte address
function [3:0] be_of;
	input [1:0] b;
	be_of = 4'b1000 >> b;
endfunction

integer i;

// register writes and engine share the always block so the DMA registers
// have one driver

wire mb_we  = sel & we & is_mb;
wire [7:0] mb_wv_e = wdata[15:8];
wire [7:0] mb_wv_o = wdata[7:0];

task automatic mb_write_even;
	input [2:0] a;
	input [7:0] v;
	begin
		case (a)
			3'h0: tx_status <= tx_status & ~(v & 8'h0F);
			3'h1: rx_status <= rx_status & ~(v & 8'h8F);
			3'h2: tx_mode <= v;
			3'h3: begin
				if (v[7]) begin
					en_stopped <= 1;
					tx_status <= TXSTAT_READY;
					rx_status <= 0;
					tx_len <= 0;
					rx_len <= 0;
					rx_pos <= 0;
					btx_req <= 0;
					btx_ack <= 0;
					m_req <= 0;
					est <= E_IDLE;
				end
				else en_stopped <= 0;
			end
			3'h4: begin mac0 <= v; if (enet_mac_valid) enet_mac_stb <= 1'b1; end
			3'h5: begin mac2 <= v; if (enet_mac_valid) enet_mac_stb <= 1'b1; end
			3'h6: begin mac4 <= v; if (enet_mac_valid) enet_mac_stb <= 1'b1; end
			default: ;
		endcase
	end
endtask

task automatic mb_write_odd;
	input [2:0] a;
	input [7:0] v;
	begin
		case (a)
			3'h0: tx_mask <= v;
			3'h1: rx_mask <= v;
			3'h2: begin rx_mode <= v; if (enet_mac_valid) enet_mac_stb <= 1'b1; end
			3'h4: begin mac1 <= v; if (enet_mac_valid) enet_mac_stb <= 1'b1; end
			3'h5: begin mac3 <= v; if (enet_mac_valid) enet_mac_stb <= 1'b1; end
			3'h6: begin mac5 <= v; enet_mac_valid <= 1'b1; enet_mac_stb <= 1'b1; end
			default: ;
		endcase
	end
endtask

// CSR command, DMA_CSR_Write() in dma.c: command byte is the OR of all
// byte lanes of the long
task automatic csr_cmd_tx;
	input [7:0] cmd;
	begin
		if (cmd[4]) tx_csr <= tx_csr & ~8'b00011011;         // RESET (clears BUSEXC too)
		if (cmd[1]) tx_csr[CSR_SUPDATE] <= 1;                // SETSUPDATE
		if (cmd[0]) tx_csr[CSR_ENABLE] <= 1;                 // SETENABLE
		if (cmd[3]) tx_csr[CSR_COMPLETE] <= 0;               // CLRCOMPLETE
	end
endtask

task automatic csr_cmd_rx;
	input [7:0] cmd;
	begin
		if (cmd[4]) begin
			rx_csr <= rx_csr & ~8'b00011011;
		end
		else if (cmd[1] && cmd[3] && !cmd[0] && rx_csr[CSR_COMPLETE] && !rx_csr[CSR_ENABLE]) begin
			// Late ISR chain race recovery: share dma_done_rx pointer load in E_IDLE
			rx_csr[CSR_ENABLE] <= 1'b1;
			rx_csr[CSR_SUPDATE] <= 1'b1;
			rx_reirq <= 1'b1;
		end
		else begin
			if (cmd[1]) rx_csr[CSR_SUPDATE] <= 1;
			if (cmd[0]) rx_csr[CSR_ENABLE] <= 1;
			if (cmd[3]) rx_csr[CSR_COMPLETE] <= 0;
		end
	end
endtask

// dma_enet_interrupt(): complete, chain reload or disable
task automatic dma_done_tx;
	begin
		tx_csr[CSR_COMPLETE] <= 1;
		if (tx_csr[CSR_SUPDATE]) begin
			tx_next <= tx_start;
			tx_limit <= tx_stop;
			tx_csr[CSR_SUPDATE] <= 0;
		end
		else tx_csr[CSR_ENABLE] <= 0;
	end
endtask

task automatic dma_done_rx;
	begin
		rx_csr[CSR_COMPLETE] <= 1;
		if (rx_csr[CSR_SUPDATE]) begin
			rx_next <= rx_start;
			rx_limit <= rx_stop;
			rx_csr[CSR_SUPDATE] <= 0;
		end
		else rx_csr[CSR_ENABLE] <= 0;
	end
endtask

// Previous catches DMA memory faults as channel errors.  Keep the full
// programmed pointer through the master port so invalid/virtual addresses
// become BUSEXC instead of aliasing modulo the 64 MB RAM aperture.
task automatic dma_bus_exception_tx;
	begin
		tx_csr[CSR_ENABLE] <= 0;
		tx_csr[CSR_COMPLETE] <= 1;
		tx_csr[CSR_BUSEXC] <= 1;
		tx_len <= 0;
		btx_req <= 0;
		est <= E_IDLE;
		m_req <= 0;
	end
endtask

task automatic dma_bus_exception_rx;
	begin
		rx_csr[CSR_ENABLE] <= 0;
		rx_csr[CSR_COMPLETE] <= 1;
		rx_csr[CSR_BUSEXC] <= 1;
		rx_len <= 0;
		rx_pos <= 0;
		tx_status <= tx_status & ~TXSTAT_NET_BUSY;
		est <= E_IDLE;
		m_req <= 0;
	end
endtask

wire [7:0] csr_or = (be[1] ? wdata[15:8] : 8'h00) | (be[0] ? wdata[7:0] : 8'h00);

wire [7:0] tx_mem_b =
	(tx_next[1:0] == 2'd0) ? m_dout[31:24] :
	(tx_next[1:0] == 2'd1) ? m_dout[23:16] :
	(tx_next[1:0] == 2'd2) ? m_dout[15:8]  : m_dout[7:0];
wire        pkt_we    = ((est == E_TX_ACK) && m_ack && !m_err && (tx_len < 12'd2047)) ||
                        ((est == E_BRX)    && brx_valid && (rx_pos[10:0] < 11'd2047));
wire [10:0] pkt_waddr = (est == E_BRX) ? rx_pos[10:0] : tx_len[10:0];
wire  [7:0] pkt_wdata = (est == E_BRX) ? brx_data : tx_mem_b;
wire [10:0] pkt_raddr = (est == E_BTX) ? btx_addr : rx_pos[10:0];

always @(posedge clk) begin
	if (pkt_we) pkt[pkt_waddr] <= pkt_wdata;
	pkt_q <= pkt[pkt_raddr];
	pkt_pad_zero <= (pkt_raddr >= pkt_valid_len);
end

always @(posedge clk) begin
	if (reset) begin
		tx_status <= TXSTAT_READY;
		tx_mask <= 0; rx_status <= 0; rx_mask <= 0;
		tx_mode <= 0; rx_mode <= 0;
		en_stopped <= 1;
		mac0 <= 0; mac1 <= 0; mac2 <= 0; mac3 <= 0; mac4 <= 0; mac5 <= 0;
		enet_mac_valid <= 0; enet_mac_stb <= 0;
		dst_me04 <= 0; dst_me5 <= 0; dst_bc <= 0; dst_mc <= 0; dst_lmc <= 0;
		tx_csr <= 0; rx_csr <= 0;
		tx_next <= 0; tx_limit <= 0; tx_start <= 0; tx_stop <= 0;
		rx_next <= 0; rx_limit <= 0; rx_start <= 0; rx_stop <= 0;
		tx_snext <= 0; rx_snext <= 0; rx_slimit <= 0;
		rx_hold_once <= 0; rx_reirq <= 0;
		pkt_valid_len <= 0;
		rx_crc <= 32'hFFFF_FFFF;
		tx_len <= 0; rx_len <= 0; rx_pos <= 0;
		rx_from_loop <= 0; rx_chained <= 0;
		btx_req <= 0; btx_len <= 0; btx_ack <= 0;
		est <= E_IDLE;
		m_req <= 0;
		tickcnt <= 0;
	end
	else begin
		enet_mac_stb <= 1'b0;
		rx_reirq <= 1'b0;
		if (!rx_csr[CSR_COMPLETE] || rx_csr[CSR_SUPDATE]) rx_hold_once <= 1'b0;
		tickcnt <= tick ? 1'd0 : tickcnt + 1'd1;

		//------------------------------------------------------------
		// CPU register writes
		//------------------------------------------------------------
		if (mb_we) begin
			if (be[1]) mb_write_even(addr[3:1], mb_wv_e);
			if (be[0]) mb_write_odd(addr[3:1], mb_wv_o);
		end

		if (sel & we & is_txcsr & !addr[1] & (csr_or != 0)) csr_cmd_tx(csr_or);
		if (sel & we & is_rxcsr & !addr[1] & (csr_or != 0)) csr_cmd_rx(csr_or);

		if (sel & we & is_txsnxt) begin
			if (!addr[1]) begin if (be[1]) tx_snext[31:24] <= wdata[15:8]; if (be[0]) tx_snext[23:16] <= wdata[7:0]; end
			else          begin if (be[1]) tx_snext[15:8]  <= wdata[15:8]; if (be[0]) tx_snext[7:0]  <= wdata[7:0]; end
		end
		if (sel & we & is_rxsnxt) begin
			if (!addr[1]) begin if (be[1]) rx_snext[31:24] <= wdata[15:8]; if (be[0]) rx_snext[23:16] <= wdata[7:0]; end
			else          begin if (be[1]) rx_snext[15:8]  <= wdata[15:8]; if (be[0]) rx_snext[7:0]  <= wdata[7:0]; end
		end

		if (sel & we & is_txptr) begin
			case (addr[3:2])
				2'd0: begin if (!addr[1]) begin if (be[1]) tx_next[31:24] <= wdata[15:8]; if (be[0]) tx_next[23:16] <= wdata[7:0]; end else begin if (be[1]) tx_next[15:8] <= wdata[15:8]; if (be[0]) tx_next[7:0] <= wdata[7:0]; end end
				2'd1: begin if (!addr[1]) begin if (be[1]) tx_limit[31:24] <= wdata[15:8]; if (be[0]) tx_limit[23:16] <= wdata[7:0]; end else begin if (be[1]) tx_limit[15:8] <= wdata[15:8]; if (be[0]) tx_limit[7:0] <= wdata[7:0]; end end
				2'd2: begin if (!addr[1]) begin if (be[1]) tx_start[31:24] <= wdata[15:8]; if (be[0]) tx_start[23:16] <= wdata[7:0]; end else begin if (be[1]) tx_start[15:8] <= wdata[15:8]; if (be[0]) tx_start[7:0] <= wdata[7:0]; end end
				2'd3: begin if (!addr[1]) begin if (be[1]) tx_stop[31:24] <= wdata[15:8]; if (be[0]) tx_stop[23:16] <= wdata[7:0]; end else begin if (be[1]) tx_stop[15:8] <= wdata[15:8]; if (be[0]) tx_stop[7:0] <= wdata[7:0]; end end
			endcase
		end
		if (sel & we & is_rxslim) begin
			if (!addr[1]) begin if (be[1]) rx_slimit[31:24] <= wdata[15:8]; if (be[0]) rx_slimit[23:16] <= wdata[7:0]; end
			else          begin if (be[1]) rx_slimit[15:8]  <= wdata[15:8]; if (be[0]) rx_slimit[7:0]  <= wdata[7:0]; end
		end
		if (sel & we & is_rxptr) begin
			case (addr[3:2])
				2'd0: begin if (!addr[1]) begin if (be[1]) rx_next[31:24] <= wdata[15:8]; if (be[0]) rx_next[23:16] <= wdata[7:0]; end else begin if (be[1]) rx_next[15:8] <= wdata[15:8]; if (be[0]) rx_next[7:0] <= wdata[7:0]; end end
				2'd1: begin if (!addr[1]) begin if (be[1]) rx_limit[31:24] <= wdata[15:8]; if (be[0]) rx_limit[23:16] <= wdata[7:0]; end else begin if (be[1]) rx_limit[15:8] <= wdata[15:8]; if (be[0]) rx_limit[7:0] <= wdata[7:0]; end end
				2'd2: begin if (!addr[1]) begin if (be[1]) rx_start[31:24] <= wdata[15:8]; if (be[0]) rx_start[23:16] <= wdata[7:0]; end else begin if (be[1]) rx_start[15:8] <= wdata[15:8]; if (be[0]) rx_start[7:0] <= wdata[7:0]; end end
				2'd3: begin if (!addr[1]) begin if (be[1]) rx_stop[31:24] <= wdata[15:8]; if (be[0]) rx_stop[23:16] <= wdata[7:0]; end else begin if (be[1]) rx_stop[15:8] <= wdata[15:8]; if (be[0]) rx_stop[7:0] <= wdata[7:0]; end end
			endcase
		end
		// DMA_Init_Write in dma.c: a write to the init register loads the
		// channel's next pointer
		if (sel & we & is_txini) begin
			if (!addr[1]) begin if (be[1]) tx_next[31:24] <= wdata[15:8]; if (be[0]) tx_next[23:16] <= wdata[7:0]; end
			else begin if (be[1]) tx_next[15:8] <= wdata[15:8]; if (be[0]) tx_next[7:0] <= wdata[7:0]; end
		end
		if (sel & we & is_rxini) begin
			if (!addr[1]) begin if (be[1]) rx_next[31:24] <= wdata[15:8]; if (be[0]) rx_next[23:16] <= wdata[7:0]; end
			else begin if (be[1]) rx_next[15:8] <= wdata[15:8]; if (be[0]) rx_next[7:0] <= wdata[7:0]; end
		end

		//------------------------------------------------------------
		// transfer engine
		//------------------------------------------------------------
		// Shared destination MAC filter step during byte 0..5 capture
		if (pkt_we && (pkt_waddr < 11'd6)) begin
			if (pkt_waddr[2:0] == 3'd0) begin
				dst_me04 <= (pkt_wdata == mac0);
				dst_me5  <= 1'b0;
				dst_bc   <= (pkt_wdata == 8'hFF);
				dst_mc   <= pkt_wdata[0];
				dst_lmc  <= pkt_wdata[0] && ((pkt_wdata & 8'hFE) == mac0);
			end
			else begin
				if (pkt_waddr[2:0] < 3'd5) dst_me04 <= dst_me04 && (pkt_wdata == mac_at(pkt_waddr[2:0]));
				else                       dst_me5  <= (pkt_wdata == mac5);
				dst_bc <= dst_bc && (pkt_wdata == 8'hFF);
				if (pkt_waddr[2:0] < 3'd3) dst_lmc <= dst_lmc && (pkt_wdata == mac_at(pkt_waddr[2:0]));
			end
		end

		if (!(mb_we && be[1] && (addr[3:1] == 3'h3) && mb_wv_e[7]))
		case (est)
		E_IDLE: if (rx_reirq) begin
			dma_done_rx;
		end
		else if (brx_start && brx_ready) begin
			rx_pos <= 0;
			est <= E_BRX;
		end
		else if (!en_stopped) begin
			if (rx_len != 0) begin
				// deliver the pending packet immediately once RX DMA is armed;
				// retain 500 us tick only for unarmed overflow timeout & 1-tick late-ISR holdoff
				if (!rx_csr[CSR_ENABLE]) begin
					if (tick) begin
						rx_status <= (rx_status | RXSTAT_OVERFLOW) & ~RXSTAT_PKT_OK;
						rx_len <= 0;
						rx_chained <= 0;
						tx_status <= tx_status & ~TXSTAT_NET_BUSY;
					end
				end
				else if (rx_csr[CSR_COMPLETE] && !rx_csr[CSR_SUPDATE] && (rx_pos == 0) && !rx_hold_once) begin
					if (tick) rx_hold_once <= 1'b1;
				end
				else if (!rx_csr[CSR_COMPLETE] || rx_csr[CSR_SUPDATE] || (rx_pos != 0) || tick) begin
					rx_hold_once <= 1'b0;
					if (rx_pos == 0) begin
						rx_snext <= rx_next;
						rx_crc   <= 32'hFFFF_FFFF;
					end
					rx_status <= rx_status & ~RXSTAT_PKT_OK;
					est <= E_RX_PRE;
				end
			end
			else if (tx_status[7]) begin
				if (tx_csr[CSR_ENABLE]) begin
					// start transmit DMA immediately without waiting for 500 us tick
					if (tx_len == 0) tx_snext <= tx_next;
					est <= E_TX_RD;
				end
				else if (tx_len != 0 && tick) begin
					// DMA stayed disabled across full 500 us tick without EN_EOP: TXSTAT_UNDERFLOW
					tx_status <= (tx_status | TXSTAT_UNDERFLOW) & ~TXSTAT_TX_RECVD;
					tx_len <= 0;
				end
			end
		end

			E_TX_RD: begin
				if (tx_next >= tx_limit_addr) est <= E_TX_END;
				else begin
					m_req <= 1;
					m_we <= 0;
					m_be <= 4'hF;
					m_addr <= tx_next[31:2];
					est <= E_TX_ACK;
				end
			end

			E_TX_ACK: if (m_err) begin
				dma_bus_exception_tx;
			end
			else if (m_ack) begin
				m_req <= 0;
				if (tx_len < 12'd2047) tx_len <= tx_len + 1'd1;
				tx_next <= tx_next + 1'd1;
				est <= E_TX_RD;
			end

		E_TX_END: begin : tx_end
			reg [11:0] eff_len;
			dma_done_tx;
			if (tx_limit[31]) begin
				// EN_EOP: packet complete.  The channel gathers 15 bytes
				// past the packet end (the host programs limit + 15, the
				// ISP discards them; enet_io does size -= 15).
				tx_status <= tx_status & ~TXSTAT_TX_RECVD;
				if (tx_len <= 12'd15) begin
					// Early EOP: discard burst (ethernet.c:562-566)
					tx_len <= 0;
					est <= E_IDLE;
				end
				else begin
					eff_len = tx_len - 12'd15;
					pkt_valid_len <= eff_len[10:0];
					if (loopback) begin
						if (pkt_for_me) begin
							// enet_receive(): the address filter accepts it
							tx_status <= (tx_status | TXSTAT_NET_BUSY) & ~TXSTAT_TX_RECVD;
							rx_len <= ((eff_len < 12'd60) ? 12'd60 : eff_len) + 12'd4;
							rx_pos <= 0;
							rx_from_loop <= 1'b1;
							rx_chained <= 1'b0;
							tickcnt <= 0;
						end
						tx_len <= 0;
						est <= E_IDLE;
					end
					else if (!cable_connected) begin
						tx_status <= (tx_status | TXSTAT_16COLLS) &
						             ~(TXSTAT_TX_RECVD | TXSTAT_NET_BUSY);
						tx_len <= 0;
						est <= E_IDLE;
					end
					else begin
						// hand the frame to the bridge (zero-padded to >= 60 bytes)
						btx_req <= 1;
						btx_len <= (eff_len < 12'd60) ? 11'd60 : eff_len[10:0];
						est <= E_BTX;
					end
				end
			end
			else begin
				// Non-EOP segment complete: arm full 500 us window for chained buffer
				tickcnt <= 0;
				est <= E_IDLE;
			end
		end

		E_BTX: begin
			// serve the bridge's byte fetches out of the packet buffer;
			// pkt_q settles one cycle after btx_addr applies
			btx_ack <= 0;
			if (!cable_connected) begin
				btx_req <= 0;
				tx_status <= (tx_status | TXSTAT_16COLLS) &
				             ~(TXSTAT_TX_RECVD | TXSTAT_NET_BUSY);
				tx_len <= 0;
				est <= E_IDLE;
			end
			else if (btx_rd && !btx_ack && !btx_done) begin
				btx_ack <= 1;
			end
			if (btx_done) begin
				btx_req <= 0;
				btx_ack <= 0;
				tx_len <= 0;
				est <= E_IDLE;
			end
		end

		E_BRX: begin
			// frame streaming in from the bridge into the packet buffer
			if (brx_valid && rx_pos[10:0] < 11'd2047)
				rx_pos <= rx_pos + 1'd1;
			if (rx_pos[10:0] >= brx_len) begin
				if (pkt_for_me && !loopback && wire_connected) begin
					if ((rx_pos < 12'd60) && !rx_mode[3]) begin
						rx_status <= (rx_status | RXSTAT_SHORT_PKT) & ~RXSTAT_PKT_OK;
					end
					else begin
						tx_status <= tx_status | TXSTAT_NET_BUSY;
						pkt_valid_len <= rx_pos[10:0];
						rx_len <= rx_pos + 12'd4;
						rx_from_loop <= 1'b0;
						rx_chained <= 1'b0;
						tickcnt <= 0;
					end
				end
				rx_pos <= 0;
				est <= E_IDLE;
			end
		end

			E_RX_WR: begin
			// packet done takes precedence: when the packet ends exactly
			// at the window limit (the ROM sizes its ring slots to the
			// frame length) this must be a completed packet, not a full
			// buffer (dma_enet_write_memory checks size == 0 first)
			if (rx_pos >= rx_len) est <= E_RX_END;
			else if (rx_next >= rx_limit) begin
				// buffer full before packet done: chain (arm full 500 us window if !SUPDATE)
				rx_chained <= 1'b1;
				dma_done_rx;
				tickcnt <= 0;
				est <= E_IDLE;
			end
				else begin
					m_req <= 1;
					m_we <= 1;
					m_be <= be_of(rx_next[1:0]);
					m_addr <= rx_next[31:2];
					est <= E_RX_ACK;
				end
			end

			E_RX_ACK: if (m_err) begin
				dma_bus_exception_rx;
			end
			else if (m_ack) begin
				m_req <= 0;
				if (in_rx_fcs) rx_crc <= {8'hFF, rx_crc[31:8]};
				else           rx_crc <= crc32_step(rx_crc, rx_byte_out);
				rx_next <= rx_next + 1'd1;
				rx_pos <= rx_pos + 1'd1;
				est <= E_RX_PRE;
			end

		E_RX_PRE: est <= E_RX_WR;   // pkt_q settles for the new rx_pos

		E_RX_END: begin
			// packet delivered completely; the EN_BOP marker lands in the
			// final address the ISR reads back (dma_enet_write_memory)
			rx_slimit <= rx_next | 32'h40000000;
			dma_done_rx;
			if (rx_chained && !rx_csr[CSR_SUPDATE])
				rx_next <= rx_next | 32'h40000000;
			rx_status <= rx_status | RXSTAT_PKT_OK;
			tx_status <= (rx_from_loop ? (tx_status | TXSTAT_TX_RECVD) : tx_status) & ~TXSTAT_NET_BUSY;
			rx_len <= 0;
			rx_pos <= 0;
			rx_chained <= 0;
			est <= E_IDLE;
		end

		default: est <= E_IDLE;
		endcase
	end
end

endmodule
