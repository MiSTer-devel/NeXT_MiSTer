//============================================================================
//  NeXT ISP Memory-to-Memory DMA Engine (CHANNEL_R2M + CHANNEL_M2R)
//
//  Implements the paired 16-byte line-buffered M2M DMA channels from
//  Previous src/dma.c (dma_m2m / dma_m2m_write_memory) and ioMemTabNEXT.c:
//    - CHANNEL_R2M (write to RAM): CSR 0x020001C0, Ptrs 0x020041C0..CF, Init 0x020043C0
//    - CHANNEL_M2R (read from RAM): CSR 0x020001D0, Ptrs 0x020041D0..DF, Init 0x020043D0
//    - 16-byte (4 x 32-bit) internal burst buffer in M10K block RAM, with
//      hardware pattern-fill reuse when M2R finishes before R2M
//    - SUPDATE scatter/gather chaining, BUSEXC reporting, INT_R2M_DMA (bit 18)
//      and INT_M2R_DMA (bit 19) at IPL 6
//============================================================================

module next_m2m_dma
(
	input             clk,
	input             reset,

	input             sel_csr,       // 0x01C0..01C3 (ch=0) or 0x01D0..01D3 (ch=1)
	input             sel_ptr,       // 0x41C0..41DF (addr[4]=ch, addr[3:2]=reg)
	input             sel_ini,       // 0x43C0..43C3 (ch=0) or 0x43D0..43D3 (ch=1)
	input       [4:0] addr,          // io_off[4:0]
	input             we,
	input       [1:0] be,
	input      [15:0] wdata,
	output     [15:0] rdata,

	output            int_r2m_dma,   // INT_R2M_DMA (bit 18, IPL 6)
	output            int_m2r_dma,   // INT_M2R_DMA (bit 19, IPL 6)

	output reg        m_req,
	output reg        m_we,
	output     [29:0] m_addr,
	output      [3:0] m_be,
	output     [31:0] m_din,
	input      [31:0] m_dout,
	input             m_ack,
	input             m_err
);

assign m_be = 4'hF;

// CSR bits: [0]=ENABLE, [1]=SUPDATE, [3]=COMPLETE, [4]=BUSEXC
reg  [7:0] r2m_csr, m2r_csr;
reg [31:0] r2m_next, r2m_limit, r2m_start, r2m_stop;
reg [31:0] m2r_next, m2r_limit, m2r_start, m2r_stop;

assign int_r2m_dma = r2m_csr[3];
assign int_m2r_dma = m2r_csr[3];

wire ch = addr[4]; // 0 = CHANNEL_R2M, 1 = CHANNEL_M2R

wire [31:0] r2m_ptr_q = (addr[3:2] == 2'd0) ? r2m_next  :
                        (addr[3:2] == 2'd1) ? r2m_limit :
                        (addr[3:2] == 2'd2) ? r2m_start : r2m_stop;
wire [31:0] m2r_ptr_q = (addr[3:2] == 2'd0) ? m2r_next  :
                        (addr[3:2] == 2'd1) ? m2r_limit :
                        (addr[3:2] == 2'd2) ? m2r_start : m2r_stop;
wire [31:0] ptr_q = sel_ini ? (ch ? m2r_next : r2m_next) :
                              (ch ? m2r_ptr_q : r2m_ptr_q);

assign rdata = sel_csr ? (addr[1] ? 16'h0000 : {(ch ? m2r_csr : r2m_csr), 8'h00}) :
               (sel_ptr || sel_ini) ? (addr[1] ? ptr_q[15:0] : ptr_q[31:16]) :
               16'h0000;

wire [7:0] csr_cmd = (be[1] ? wdata[15:8] : 8'h00) |
                     (be[0] ? wdata[7:0]  : 8'h00);
wire csr_wr_r2m = sel_csr && we && !addr[1] && !ch;
wire csr_wr_m2r = sel_csr && we && !addr[1] &&  ch;
wire rst_r2m    = csr_wr_r2m && csr_cmd[4];
wire rst_m2r    = csr_wr_m2r && csr_cmd[4];

// 16-byte (4 x 32-bit) internal burst buffer in synchronous M10K
(* ramstyle = "M10K, no_rw_check" *) reg [31:0] lbuf [0:3];
reg [31:0] lbuf_q;
reg  [1:0] widx;
reg        buf_zero;
reg        m2m_running;
reg        cancelled;

localparam [2:0]
	M_IDLE   = 3'd0,
	M_RD_REQ = 3'd1,
	M_RD_ACK = 3'd2,
	M_WR_PRE = 3'd3,
	M_WR_REQ = 3'd4,
	M_WR_ACK = 3'd5;
(* syn_encoding = "user" *) reg [2:0] mst;

assign m_addr = m_we ? r2m_next[31:2] : m2r_next[31:2];
assign m_din  = buf_zero ? 32'd0 : lbuf_q;

wire lbuf_we = (mst == M_RD_ACK) && m_ack && !m_err && !cancelled && !rst_m2r;
always @(posedge clk) begin
	if (lbuf_we) lbuf[widx] <= m_dout;
	lbuf_q <= lbuf[widx];
end

function automatic [31:0] merge_word;
	input [31:0] old;
	input        low_half;
	input  [1:0] lanes;
	input [15:0] data;
	begin
		merge_word = old;
		if (low_half) begin
			if (lanes[1]) merge_word[15:8]  = data[15:8];
			if (lanes[0]) merge_word[7:0]   = data[7:0];
		end else begin
			if (lanes[1]) merge_word[31:24] = data[15:8];
			if (lanes[0]) merge_word[23:16] = data[7:0];
		end
	end
endfunction

wire [31:0] m2r_next_p4 = m2r_next + 32'd4;
wire [31:0] r2m_next_p4 = r2m_next + 32'd4;
wire r2m_aligned = (r2m_next[1:0] == 2'b00) && (r2m_limit[3:0] == r2m_next[3:0]);
wire m2r_aligned = (m2r_next[1:0] == 2'b00) && (m2r_limit[3:0] == m2r_next[3:0]);
wire r2m_start_bad = (r2m_start[1:0] != 2'b00) || (r2m_stop[3:0] != r2m_start[3:0]) || (r2m_start > r2m_stop);
wire m2r_start_bad = (m2r_start[1:0] != 2'b00) || (m2r_stop[3:0] != m2r_start[3:0]) || (m2r_start > m2r_stop);

always @(posedge clk) begin : m2m_seq
	reg r2m_comp_ev, m2r_comp_ev;
	reg next_r2m_en, next_m2r_en;
	r2m_comp_ev = 1'b0;
	m2r_comp_ev = 1'b0;

	if (reset) begin
		r2m_csr     <= 8'd0;
		m2r_csr     <= 8'd0;
		r2m_next    <= 32'd0; r2m_limit <= 32'd0; r2m_start <= 32'd0; r2m_stop <= 32'd0;
		m2r_next    <= 32'd0; m2r_limit <= 32'd0; m2r_start <= 32'd0; m2r_stop <= 32'd0;
		widx        <= 2'd0;
		buf_zero    <= 1'b1;
		m2m_running <= 1'b0;
		cancelled   <= 1'b0;
		mst         <= M_IDLE;
		m_req       <= 1'b0;
		m_we        <= 1'b0;
	end else begin
		case (mst)
			M_IDLE: begin
				if (m2m_running && r2m_csr[0] && !rst_r2m) begin
					if (r2m_next >= r2m_limit) begin
						r2m_comp_ev = 1'b1;
						r2m_csr[3] <= 1'b1;
						if (r2m_csr[1]) begin
							r2m_next   <= r2m_start;
							r2m_limit  <= r2m_stop;
							r2m_csr[1] <= 1'b0;
							if (r2m_start_bad) begin
								r2m_csr[0]  <= 1'b0;
								r2m_csr[4]  <= 1'b1;
								m2m_running <= 1'b0;
							end else if (r2m_start == r2m_stop) begin
								r2m_csr[0]  <= 1'b0;
								m2m_running <= 1'b0;
							end
						end else begin
							r2m_csr[0]  <= 1'b0;
							m2m_running <= 1'b0;
						end
					end else if (m2r_csr[0] && !rst_m2r && (m2r_next < m2r_limit)) begin
						widx <= 2'd0;
						mst  <= M_RD_REQ;
					end else begin
						// M2R completed: reuse 16-byte line buffer for pattern fill
						widx <= 2'd0;
						mst  <= M_WR_PRE;
					end
				end else if (!r2m_csr[0]) begin
					m2m_running <= 1'b0;
				end
			end

			M_RD_REQ: begin
				if (!m2m_running || !m2r_csr[0] || rst_m2r || rst_r2m) begin
					mst <= M_IDLE;
				end else begin
					m_req     <= 1'b1;
					m_we      <= 1'b0;
					cancelled <= 1'b0;
					mst       <= M_RD_ACK;
				end
			end

			M_RD_ACK: begin
				if (m_ack || m_err) begin
					m_req     <= 1'b0;
					cancelled <= 1'b0;
					if (cancelled || rst_m2r || rst_r2m) begin
						mst <= M_IDLE;
					end else if (m_err) begin
						m2r_comp_ev = 1'b1;
						m2r_csr[0]  <= 1'b0;
						m2r_csr[3]  <= 1'b1;
						m2r_csr[4]  <= 1'b1;
						m2m_running <= 1'b0;
						mst         <= M_IDLE;
					end else begin
						buf_zero <= 1'b0;
						m2r_next <= m2r_next_p4;
						if (widx == 2'd3) begin
							if (m2r_next_p4 == m2r_limit) begin
								m2r_comp_ev = 1'b1;
								m2r_csr[3] <= 1'b1;
								if (m2r_csr[1]) begin
									m2r_next   <= m2r_start;
									m2r_limit  <= m2r_stop;
									m2r_csr[1] <= 1'b0;
									if (m2r_start_bad) begin
										m2r_csr[0]  <= 1'b0;
										m2r_csr[4]  <= 1'b1;
										m2m_running <= 1'b0;
									end else if (m2r_start == m2r_stop) begin
										m2r_csr[0] <= 1'b0;
									end
								end else begin
									m2r_csr[0] <= 1'b0;
								end
							end
							widx <= 2'd0;
							mst  <= M_WR_PRE;
						end else begin
							widx <= widx + 2'd1;
							mst  <= M_RD_REQ;
						end
					end
				end
			end

			M_WR_PRE: begin
				mst <= M_WR_REQ;
			end

			M_WR_REQ: begin
				if (!m2m_running || !r2m_csr[0] || rst_r2m) begin
					mst <= M_IDLE;
				end else begin
					m_req     <= 1'b1;
					m_we      <= 1'b1;
					cancelled <= 1'b0;
					mst       <= M_WR_ACK;
				end
			end

			M_WR_ACK: begin
				if (m_ack || m_err) begin
					m_req     <= 1'b0;
					cancelled <= 1'b0;
					if (cancelled || rst_r2m) begin
						mst <= M_IDLE;
					end else if (m_err) begin
						r2m_comp_ev = 1'b1;
						r2m_csr[0]  <= 1'b0;
						r2m_csr[3]  <= 1'b1;
						r2m_csr[4]  <= 1'b1;
						m2m_running <= 1'b0;
						mst         <= M_IDLE;
					end else begin
						r2m_next <= r2m_next_p4;
						if (widx == 2'd3) begin
							if (r2m_next_p4 == r2m_limit) begin
								r2m_comp_ev = 1'b1;
								r2m_csr[3] <= 1'b1;
								if (r2m_csr[1]) begin
									r2m_next   <= r2m_start;
									r2m_limit  <= r2m_stop;
									r2m_csr[1] <= 1'b0;
									if (r2m_start_bad) begin
										r2m_csr[0]  <= 1'b0;
										r2m_csr[4]  <= 1'b1;
										m2m_running <= 1'b0;
									end else if (r2m_start == r2m_stop) begin
										r2m_csr[0]  <= 1'b0;
										m2m_running <= 1'b0;
									end
								end else begin
									r2m_csr[0]  <= 1'b0;
									m2m_running <= 1'b0;
								end
							end
							mst <= M_IDLE;
						end else begin
							widx <= widx + 2'd1;
							mst  <= M_WR_PRE;
						end
					end
				end
			end

			default: mst <= M_IDLE;
		endcase

		// Pointer & Init writes
		if (sel_ptr && we) begin
			if (!ch) begin
				case (addr[3:2])
					2'd0: r2m_next  <= merge_word(r2m_next,  addr[1], be, wdata);
					2'd1: r2m_limit <= merge_word(r2m_limit, addr[1], be, wdata);
					2'd2: r2m_start <= merge_word(r2m_start, addr[1], be, wdata);
					2'd3: r2m_stop  <= merge_word(r2m_stop,  addr[1], be, wdata);
				endcase
			end else begin
				case (addr[3:2])
					2'd0: m2r_next  <= merge_word(m2r_next,  addr[1], be, wdata);
					2'd1: m2r_limit <= merge_word(m2r_limit, addr[1], be, wdata);
					2'd2: m2r_start <= merge_word(m2r_start, addr[1], be, wdata);
					2'd3: m2r_stop  <= merge_word(m2r_stop,  addr[1], be, wdata);
				endcase
			end
		end
		if (sel_ini && we) begin
			if (!ch) r2m_next <= merge_word(r2m_next, addr[1], be, wdata);
			else     m2r_next <= merge_word(m2r_next, addr[1], be, wdata);
		end

		// CSR command writes
		next_r2m_en = r2m_csr[0];
		next_m2r_en = m2r_csr[0];

		if (csr_wr_r2m && (csr_cmd != 8'd0)) begin
			if (csr_cmd[4]) begin
				r2m_csr     <= r2m_csr & ~8'b0001_1011;
				next_r2m_en = 1'b0;
				m2m_running <= 1'b0;
				if (m_req && !m_ack && !m_err) cancelled <= 1'b1;
			end
			if (csr_cmd[5]) buf_zero <= 1'b1;
			if (csr_cmd[1]) r2m_csr[1] <= 1'b1;
			if (csr_cmd[0]) begin
				if (r2m_next == r2m_limit) begin
					r2m_csr[0]  <= 1'b0;
					next_r2m_en = 1'b0;
				end else if (!r2m_aligned || (r2m_next > r2m_limit)) begin
					r2m_csr[0]  <= 1'b0;
					r2m_csr[3]  <= 1'b1;
					r2m_csr[4]  <= 1'b1;
					next_r2m_en = 1'b0;
					r2m_comp_ev = 1'b1;
				end else begin
					r2m_csr[0]  <= 1'b1;
					next_r2m_en = 1'b1;
				end
			end
			if (csr_cmd[3] && (r2m_csr[0] || csr_cmd[0]) && !r2m_comp_ev) r2m_csr[3] <= 1'b0;
		end

		if (csr_wr_m2r && (csr_cmd != 8'd0)) begin
			if (csr_cmd[4]) begin
				m2r_csr     <= m2r_csr & ~8'b0001_1011;
				next_m2r_en = 1'b0;
				if (m_req && !m_we && !m_ack && !m_err) cancelled <= 1'b1;
			end
			if (csr_cmd[5]) buf_zero <= 1'b1;
			if (csr_cmd[1]) m2r_csr[1] <= 1'b1;
			if (csr_cmd[0]) begin
				if (m2r_next == m2r_limit) begin
					m2r_csr[0]  <= 1'b0;
					next_m2r_en = 1'b0;
				end else if (!m2r_aligned || (m2r_next > m2r_limit)) begin
					m2r_csr[0]  <= 1'b0;
					m2r_csr[3]  <= 1'b1;
					m2r_csr[4]  <= 1'b1;
					next_m2r_en = 1'b0;
					m2r_comp_ev = 1'b1;
				end else begin
					m2r_csr[0]  <= 1'b1;
					next_m2r_en = 1'b1;
				end
			end
			if (csr_cmd[3] && (m2r_csr[0] || csr_cmd[0]) && !m2r_comp_ev) m2r_csr[3] <= 1'b0;
		end

		// Arm M2M burst engine when both channels are enabled and 16-byte burst aligned
		if (((csr_wr_r2m && csr_cmd[0]) || (csr_wr_m2r && csr_cmd[0])) &&
		    next_r2m_en && next_m2r_en && r2m_aligned && m2r_aligned &&
		    (r2m_next < r2m_limit) && (m2r_next < m2r_limit)) begin
			m2m_running <= 1'b1;
		end
	end
end

endmodule
