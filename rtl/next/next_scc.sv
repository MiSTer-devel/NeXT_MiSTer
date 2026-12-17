//============================================================================
//  NeXTcube Z8530H SCC + Clock Select + ISP CHANNEL_SCC DMA
//
//  Device registers (0x02018000-0x02018007, BMAP mirror 0x02118000-0x02118007):
//    0x02018000  Control B          0x02018002  Data B
//    0x02018001  Control A          0x02018003  Data A
//    0x02018004  Serial Interface Clock Select (byte/longword port):
//                  bits [5:4] PCLK  : 0 = 3.6864 MHz, 1/2 = 4 MHz, 3 = 10 MHz
//                  bit  [3]   RTxCB : 1 = 4 MHz, 0 = 3.6864 MHz
//                  bit  [1]   RTxCA : 1 = 4 MHz, 0 = 3.6864 MHz
//                  bit  [7]   1 -> 0 edge triggers SCC hardware reset
//
//  ISP CHANNEL_SCC DMA (byte-granular TX/RX memory <-> Z8530 data port):
//    0x020000C0  DMA CSR            (INT_SCC_DMA bit 21, IPL 6)
//    0x020040C0  Next / Limit / Start / Stop pointers (0x40C0..0x40CF)
//    0x020042C0  DMA Init           (writes Next)
//============================================================================

module next_scc #(
	parameter CLK_HZ = 28000000
)
(
	input             clk,
	input             reset,

	// SCC + Clock Select IO window (0x02018000-0x02018007)
	input             sel,
	input             addr2,         // cpu_addr[2]: 0 = Z8530, 1 = clock select
	input             addr1,         // cpu_addr[1]: 0 = ctrl / hi, 1 = data / lo
	input             we,
	input       [1:0] be,            // [1] = even byte (B), [0] = odd byte (A)
	input      [15:0] wdata,

	// ISP CHANNEL_SCC DMA register windows
	input             sel_csr,       // 0x020000C0
	input             sel_ptr,       // 0x020040C0-0x020040CF
	input             sel_ini,       // 0x020042C0
	input       [3:2] dma_reg,       // cpu_addr[3:2]: 0=next, 1=limit, 2=start, 3=stop

	output     [15:0] rdata,

	// 32-bit RAM master port (for CHANNEL_SCC DMA)
	output reg        m_req,
	output reg        m_we,
	output     [29:0] m_addr,
	output      [3:0] m_be,
	output     [31:0] m_din,
	input      [31:0] m_dout,
	input             m_ack,
	input             m_err,

	// Interrupts
	output            int_scc,       // INT_SCC (bit 17, IPL 5)
	output            int_scc_dma,   // INT_SCC_DMA (bit 21, IPL 6)

	// External serial lines (Channel A = ttya / MIDI 0, Channel B = ttyb / MIDI 1)
	output            txd_a,
	input             rxd_a,
	input             ctsa_n,
	input             dcda_n,
	output            rtsa_n,
	output            dtra_n,
	output            txd_b,
	input             rxd_b,
	input             ctsb_n,
	input             dcdb_n,
	output            rtsb_n,
	output            dtrb_n
);

//----------------------------------------------------------------------------
// Fractional clock-enable generators (3.6864 MHz, 4.0 MHz, 10.0 MHz)
// Reduced-fraction accumulators at 28 MHz (576/4375, 1/7, 5/14) save 61 FFs
// and six 28-bit adders while producing bit-exact strobes.
//----------------------------------------------------------------------------
reg en_3684, en_4000, en_10m;
generate if (CLK_HZ == 28000000) begin : g_clk28m
	reg [12:0] acc_3684;
	reg  [2:0] cnt_4000;
	reg  [3:0] acc_10m;
	always @(posedge clk) begin
		if (reset) begin
			acc_3684 <= 13'd0; cnt_4000 <= 3'd0; acc_10m <= 4'd0;
			en_3684  <= 1'b0;  en_4000  <= 1'b0; en_10m  <= 1'b0;
		end else begin
			if (acc_3684 >= 13'd3799) begin
				acc_3684 <= acc_3684 - 13'd3799;
				en_3684  <= 1'b1;
			end else begin
				acc_3684 <= acc_3684 + 13'd576;
				en_3684  <= 1'b0;
			end

			if (cnt_4000 == 3'd6) begin
				cnt_4000 <= 3'd0;
				en_4000  <= 1'b1;
			end else begin
				cnt_4000 <= cnt_4000 + 3'd1;
				en_4000  <= 1'b0;
			end

			if (acc_10m >= 4'd9) begin
				acc_10m <= acc_10m - 4'd9;
				en_10m  <= 1'b1;
			end else begin
				acc_10m <= acc_10m + 4'd5;
				en_10m  <= 1'b0;
			end
		end
	end
end else begin : g_clk_gen
	localparam [26:0] HZ_3684 = 27'd3686400;
	localparam [26:0] HZ_4000 = 27'd4000000;
	localparam [26:0] HZ_10M  = 27'd10000000;
	localparam [26:0] HZ_CLK  = CLK_HZ;
	reg [26:0] acc_3684, acc_4000, acc_10m;
	always @(posedge clk) begin
		if (reset) begin
			acc_3684 <= 27'd0; acc_4000 <= 27'd0; acc_10m <= 27'd0;
			en_3684  <= 1'b0;  en_4000  <= 1'b0;  en_10m  <= 1'b0;
		end else begin
			if (acc_3684 + HZ_3684 >= HZ_CLK) begin
				acc_3684 <= acc_3684 + HZ_3684 - HZ_CLK;
				en_3684  <= 1'b1;
			end else begin
				acc_3684 <= acc_3684 + HZ_3684;
				en_3684  <= 1'b0;
			end
			if (acc_4000 + HZ_4000 >= HZ_CLK) begin
				acc_4000 <= acc_4000 + HZ_4000 - HZ_CLK;
				en_4000  <= 1'b1;
			end else begin
				acc_4000 <= acc_4000 + HZ_4000;
				en_4000  <= 1'b0;
			end
			if (acc_10m + HZ_10M >= HZ_CLK) begin
				acc_10m <= acc_10m + HZ_10M - HZ_CLK;
				en_10m  <= 1'b1;
			end else begin
				acc_10m <= acc_10m + HZ_10M;
				en_10m  <= 1'b0;
			end
		end
	end
end endgenerate

// 2-FF sub-divider off 4.0 MHz produces exact 2.0 MHz and 1.0 MHz external
// MIDI ESCLK strobes and 50% duty-cycle TRxC square waves.
reg [1:0] div_4m;
always @(posedge clk) begin
	if (reset) div_4m <= 2'd0;
	else if (en_4000) div_4m <= div_4m + 2'd1;
end
wire en_2000   = en_4000 && div_4m[0];
wire clk_2m_sq = div_4m[0];
wire clk_1m_sq = div_4m[1];

//----------------------------------------------------------------------------
// Serial Interface Clock Select register (0x02018004)
// Supports both byte accesses at +4 and 32-bit longword accesses at +4..+7
// (matching IoMem_ReadBytePort() in Previous src/ioMem.c).
//----------------------------------------------------------------------------
reg  [7:0] clksel;
reg  [1:0] clksel_pend;
reg        clksel_hi_nz;
reg        clk_rst;
reg        scc_rst_n;

wire [7:0] clk_wbyte = (be[1] ? wdata[15:8] : 8'h00) | (be[0] ? wdata[7:0] : 8'h00);

always @(posedge clk) begin
	scc_rst_n <= !reset;
	clk_rst   <= 1'b0;
	if (reset) begin
		clksel       <= 8'h00;
		clksel_pend  <= 2'd0;
		clksel_hi_nz <= 1'b0;
	end else if (sel && addr2 && we) begin
		if (!addr1) begin
			if (be == 2'b11 && clk_wbyte == 8'h00) begin
				// Defer all-zero upper 16-bit beat until lower beat of 32-bit write arrives
				clksel_pend  <= 2'd3;
				clksel_hi_nz <= 1'b0;
			end else begin
				clksel_pend  <= 2'd0;
				clksel_hi_nz <= (be == 2'b11);
				if (clksel[7] && !clk_wbyte[7]) clk_rst <= 1'b1;
				clksel <= clk_wbyte;
			end
		end else begin
			clksel_pend <= 2'd0;
			if (!clksel_hi_nz) begin
				if (clksel[7] && !clk_wbyte[7]) clk_rst <= 1'b1;
				clksel <= clk_wbyte;
			end else begin
				clksel <= clksel | clk_wbyte;
			end
			clksel_hi_nz <= 1'b0;
		end
	end else if (clksel_pend != 2'd0) begin
		clksel_pend <= clksel_pend - 2'd1;
		if (clksel_pend == 2'd1) begin
			if (clksel[7]) clk_rst <= 1'b1;
			clksel <= 8'h00;
		end
	end
end

wire pclk_en  = (clksel[5:4] == 2'd3) ? en_10m  :
                (clksel[5:4] != 2'd0) ? en_4000 : en_3684;
wire rtxca_en = (clksel[1:0] == 2'd0) ? en_3684 :
                (clksel[1:0] == 2'd1) ? en_10m  :
                (clksel[1:0] == 2'd2) ? en_4000 : en_2000;
wire rtxcb_en = (clksel[3:2] == 2'd0) ? en_3684 :
                (clksel[3:2] == 2'd1) ? en_10m  :
                (clksel[3:2] == 2'd2) ? en_4000 : en_2000;
wire trxc_a   = (clksel[1:0] == 2'd1) ? clk_1m_sq :
                (clksel[1:0] == 2'd3) ? clk_2m_sq : 1'b0;
wire trxc_b   = (clksel[3:2] == 2'd1) ? clk_1m_sq :
                (clksel[3:2] == 2'd3) ? clk_2m_sq : 1'b0;

//----------------------------------------------------------------------------
// ISP CHANNEL_SCC DMA state & registers
//----------------------------------------------------------------------------
localparam D_IDLE    = 2'd0;
localparam D_TX_RD   = 2'd1;
localparam D_TX_PUSH = 2'd2;
localparam D_RX_WR   = 2'd3;

reg  [1:0] dst;
reg  [7:0] d_csr;                      // [0] enable [1] supdate [3] complete [4] busexc
reg        d_dir;                      // 0 = mem->SCC (TX), 1 = SCC->mem (RX)
reg [31:0] d_next, d_limit, d_start, d_stop;
reg        dma_ch_a;
reg  [7:0] dma_byte;

wire       dma_tx_req_a, dma_tx_req_b;
wire       dma_rx_req_a, dma_rx_req_b;

wire       cpu_chip = sel && !addr2;
wire [7:0] csr_or   = (be[1] ? wdata[15:8] : 8'h00) | (be[0] ? wdata[7:0] : 8'h00);
wire       csr_rst  = sel_csr && we && !addr1 && csr_or[4];

wire       dma_push = (dst == D_TX_PUSH) && !cpu_chip && !csr_rst;
wire       dma_pop  = (dst == D_IDLE) && d_csr[0] && (d_next < d_limit) &&
                      d_dir && (dma_rx_req_a || dma_rx_req_b) && !cpu_chip && !csr_rst;

//----------------------------------------------------------------------------
// Z8530 chip mux (CPU IO cycle vs CHANNEL_SCC DMA byte transfer)
//----------------------------------------------------------------------------
wire       cpu_ch_is_b = be[1];
wire [7:0] cpu_byte    = cpu_ch_is_b ? wdata[15:8] : wdata[7:0];

wire       scc_cs_n = !(cpu_chip || dma_push || dma_pop);
wire       scc_rd_n = !((cpu_chip && !we) || dma_pop);
wire       scc_wr_n = !((cpu_chip &&  we) || dma_push);
wire       scc_a_b  = cpu_chip ? ~cpu_ch_is_b :
                      dma_push ? dma_ch_a : dma_rx_req_a;
wire       scc_d_c  = cpu_chip ? addr1 : 1'b1;
wire [7:0] scc_din  = cpu_chip ? cpu_byte : dma_byte;
wire [7:0] scc_dout;
wire       scc_int_n;

assign int_scc     = ~scc_int_n;
assign int_scc_dma = d_csr[3];

z8530_scc #(
	.SOFT_RESET_EN(1),
	.RR8_CTRL_POP(1),
	.UNIPLUS_BAUD_PATCH_B(0),
	.AUTO_ENABLES_EN(1),
	.RTXC_XTAL_FULLRATE_A(1),
	.RTXC_XTAL_FULLRATE_B(1),
	.BRG_SRC_RUNTIME(1),
	.SHARED_WR2_WR9_B(1),
	.IP_DATASHEET(1),
	.TX_DATASHEET(1),
	.SINGLE_CLOCK(1),
	.SINGLE_PULSE_BUS(1)
) scc (
	.clk(clk), .pclk(clk), .sclk(clk),
	.pclk_en(pclk_en), .sclk_en(pclk_en),
	.rtxca_en(rtxca_en), .rtxcb_en(rtxcb_en),
	.reset_n(scc_rst_n),
	.ext_hard_rst(clk_rst),

	.cs_n(scc_cs_n), .rd_n(scc_rd_n), .wr_n(scc_wr_n),
	.a_b(scc_a_b), .d_c(scc_d_c),
	.data_in(scc_din), .data_out(scc_dout), .data_oe(),

	.int_n(scc_int_n), .intack_n(1'b1),
	.dma_tx_req_a(dma_tx_req_a), .dma_tx_req_b(dma_tx_req_b),
	.dma_rx_req_a(dma_rx_req_a), .dma_rx_req_b(dma_rx_req_b),

	.rxca(trxc_a), .txca(trxc_a), .rxda(rxd_a), .txda(txd_a),
	.ctsa_n(ctsa_n), .dcda_n(dcda_n), .synca_n(1'b1), .rtsa_n(rtsa_n), .dtra_n(dtra_n),

	.rxcb(trxc_b), .txcb(trxc_b), .rxdb(rxd_b), .txdb(txd_b),
	.ctsb_n(ctsb_n), .dcdb_n(dcdb_n), .syncb_n(1'b1), .rtsb_n(rtsb_n), .dtrb_n(dtrb_n)
);

//----------------------------------------------------------------------------
// Read data mux
//----------------------------------------------------------------------------
wire [31:0] ptr_q = (dma_reg == 2'd0) ? d_next  :
                    (dma_reg == 2'd1) ? d_limit :
                    (dma_reg == 2'd2) ? d_start : d_stop;

assign rdata = sel     ? (addr2 ? {clksel, clksel} : {scc_dout, scc_dout}) :
               sel_csr ? (addr1 ? 16'h0000 : {d_csr, 8'h00}) :
               sel_ptr ? (addr1 ? ptr_q[15:0] : ptr_q[31:16]) :
               sel_ini ? (addr1 ? d_next[15:0] : d_next[31:16]) : 16'h0000;

//----------------------------------------------------------------------------
// CHANNEL_SCC DMA register & transfer engine
//----------------------------------------------------------------------------
assign m_addr = d_next[31:2];
assign m_be   = m_we ? (4'b1000 >> d_next[1:0]) : 4'hF;
assign m_din  = {4{dma_byte}};

wire [31:0] next_plus1 = d_next + 32'd1;

task automatic dma_finish_or_chain;
	begin
		d_csr[3] <= 1'b1;              // COMPLETE
		if (d_csr[1]) begin            // SUPDATE chain
			d_next   <= d_start;
			d_limit  <= d_stop;
			d_csr[1] <= 1'b0;
		end else begin
			d_csr[0] <= 1'b0;          // clear ENABLE
		end
	end
endtask

task automatic dma_bus_exception;
	begin
		d_csr[0] <= 1'b0;
		d_csr[3] <= 1'b1;
		d_csr[4] <= 1'b1;
		m_req    <= 1'b0;
		dst      <= D_IDLE;
	end
endtask

always @(posedge clk) begin
	if (reset) begin
		d_csr    <= 8'h00;
		d_dir    <= 1'b0;
		d_next   <= 32'd0;
		d_limit  <= 32'd0;
		d_start  <= 32'd0;
		d_stop   <= 32'd0;
		dst      <= D_IDLE;
		dma_ch_a <= 1'b1;
		dma_byte <= 8'h00;
		m_req    <= 1'b0;
		m_we     <= 1'b0;
	end else begin
		//----------------------------------------------------------------
		// DMA engine
		//----------------------------------------------------------------
		case (dst)
			D_IDLE: begin
				if (d_csr[0] && !csr_rst) begin
					if (d_next >= d_limit) begin
						dma_finish_or_chain;
					end else if (!d_dir && (dma_tx_req_a || dma_tx_req_b)) begin
						dma_ch_a <= dma_tx_req_a;
						m_req    <= 1'b1;
						m_we     <= 1'b0;
						dst      <= D_TX_RD;
					end else if (dma_pop) begin
						m_req    <= 1'b1;
						m_we     <= 1'b1;
						dma_byte <= scc_dout;
						dst      <= D_RX_WR;
					end
				end
			end

			D_TX_RD: begin
				if (m_err) begin
					dma_bus_exception;
				end else if (m_ack) begin
					m_req <= 1'b0;
					case (d_next[1:0])
						2'd0: dma_byte <= m_dout[31:24];
						2'd1: dma_byte <= m_dout[23:16];
						2'd2: dma_byte <= m_dout[15:8];
						2'd3: dma_byte <= m_dout[7:0];
					endcase
					dst <= D_TX_PUSH;
				end
			end

			D_TX_PUSH: begin
				if (dma_push) begin
					d_next <= next_plus1;
					if (next_plus1 >= d_limit) dma_finish_or_chain;
					dst <= D_IDLE;
				end
			end

			D_RX_WR: begin
				if (m_err) begin
					dma_bus_exception;
				end else if (m_ack) begin
					m_req  <= 1'b0;
					d_next <= next_plus1;
					if (next_plus1 >= d_limit) dma_finish_or_chain;
					dst <= D_IDLE;
				end
			end
		endcase

		//----------------------------------------------------------------
		// DMA CSR write (0x020000C0)
		//----------------------------------------------------------------
		if (sel_csr && we && !addr1) begin
			d_dir <= csr_or[2];                    // DMA_DEV2M (0x04)
			if (csr_or != 8'h00) begin
				if (csr_or[4]) begin               // DMA_RESET (0x10)
					d_csr <= d_csr & ~8'b00011011;
					m_req <= 1'b0;
					dst   <= D_IDLE;
				end
				if (csr_or[1]) d_csr[1] <= 1'b1;   // DMA_SETSUPDATE (0x02)
				if (csr_or[0]) d_csr[0] <= 1'b1;   // DMA_SETENABLE (0x01)
				if (csr_or[3] && !(csr_or[1] && !d_csr[0] && !csr_or[0]))
					d_csr[3] <= 1'b0;              // DMA_CLRCOMPLETE (0x08)
			end
		end

		//----------------------------------------------------------------
		// DMA pointer writes (0x020040C0-0x020040CF) & Init (0x020042C0)
		//----------------------------------------------------------------
		if (sel_ptr && we) begin
			case (dma_reg)
				2'd0: if (!addr1) begin
					if (be[1]) d_next[31:24]  <= wdata[15:8];
					if (be[0]) d_next[23:16]  <= wdata[7:0];
				end else begin
					if (be[1]) d_next[15:8]   <= wdata[15:8];
					if (be[0]) d_next[7:0]    <= wdata[7:0];
				end
				2'd1: if (!addr1) begin
					if (be[1]) d_limit[31:24] <= wdata[15:8];
					if (be[0]) d_limit[23:16] <= wdata[7:0];
				end else begin
					if (be[1]) d_limit[15:8]  <= wdata[15:8];
					if (be[0]) d_limit[7:0]   <= wdata[7:0];
				end
				2'd2: if (!addr1) begin
					if (be[1]) d_start[31:24] <= wdata[15:8];
					if (be[0]) d_start[23:16] <= wdata[7:0];
				end else begin
					if (be[1]) d_start[15:8]  <= wdata[15:8];
					if (be[0]) d_start[7:0]   <= wdata[7:0];
				end
				2'd3: if (!addr1) begin
					if (be[1]) d_stop[31:24]  <= wdata[15:8];
					if (be[0]) d_stop[23:16]  <= wdata[7:0];
				end else begin
					if (be[1]) d_stop[15:8]   <= wdata[15:8];
					if (be[0]) d_stop[7:0]    <= wdata[7:0];
				end
			endcase
		end

		if (sel_ini && we) begin
			if (!addr1) begin
				if (be[1]) d_next[31:24] <= wdata[15:8];
				if (be[0]) d_next[23:16] <= wdata[7:0];
			end else begin
				if (be[1]) d_next[15:8]  <= wdata[15:8];
				if (be[0]) d_next[7:0]   <= wdata[7:0];
			end
		end
	end
end

endmodule
