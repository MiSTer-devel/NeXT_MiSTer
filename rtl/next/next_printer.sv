//============================================================================
//  next_printer -- NeXT 400/300 DPI Laser Printer controller ($0200F000..F007),
//  virtual Canon SX / NeXT serial printer engine, and CHANNEL_PRINTER DMA
//  ($02000090 / $02004090..9C / $02004290).
//
//  Reference: Previous src/printer.c, src/dma.c (dma_printer_read_memory).
//
//  Registers ($0200F000..$0200F007, 16-bit two-sub-cycle device bus):
//    +$0 LP_CSR0 (byte): [7] DMA_OUT_EN (rw), [6] DMA_OUT_REQ (r),
//                        [5] DMA_OUT_UNDR (rw1c), [3] DMA_IN_EN (rw),
//                        [2] DMA_IN_REQ (r), [1] DMA_IN_OVR (rw1c)
//    +$1 LP_CSR1 (byte): [7] LP_ON (rw), [6] LP_NDI (rw), [3] LP_INT (r),
//                        [2] LP_DATA (r), [1] LP_DATA_OVR (rw1c)
//    +$2 LP_CSR2 (byte): [7:4] TX status (r), [1] LP_TX_EN (rw), [0] LP_TX_LOOP (rw)
//    +$3 LP_CSR3 (byte): read = last printer->CPU cmd; write = next CPU->printer cmd
//    +$4 LP_DATA (long): read = 32-bit printer->CPU data (low-byte read clears
//                        LP_DATA and advances "COPY. NeXT 1987" boot sequence);
//                        write = transmit {tx_cmd, wdata32} to printer (or
//                        loopback if LP_TX_LOOP=1) on low-byte commit
//============================================================================

module next_printer #(
	parameter CLK_HZ = 28000000,
	parameter integer WORD_CLKS = 256,
	parameter integer UNDR_CLKS = 4096
)
(
	input         clk,
	input         reset,

	// 16-bit CPU register access
	input         sel_lp,          // 0x0200F000-0x0200F00F  LP CSR/data window
	input         sel_csr,         // 0x02000090 DMA CSR
	input         sel_ptr,         // 0x02004090-0x0200409F next/limit/start/stop
	input         sel_ini,         // 0x02004290 init (writes NEXT + buffer offset)
	input  [15:0] addr,            // low bits of the access (addr[3:0] used)
	input         we,
	input   [1:0] be,              // [1] upper byte, [0] lower byte
	input  [15:0] wdata,
	output [15:0] rdata,

	// Virtual printer presence & loaded cassette paper size
	input         printer_en,      // 1 = online, 0 = disconnected/off
	input         paper_a4,        // 0 = US Letter ($08), 1 = A4 ($02)

	// RAM master port (32-bit, level req / level ack), memory -> device
	output reg        m_req,
	output            m_we,
	output     [29:0] m_addr,
	output      [3:0] m_be,
	output     [31:0] m_din,
	input      [31:0] m_dout,
	input             m_ack,
	input             m_err,

	output        int_printer,     // INT_PRINTER level (bit 11)
	output        int_printer_dma  // INT_PRINTER_DMA level (bit 24)
);

/* verilator lint_off UNUSEDSIGNAL */
wire unused_prn_sigs = &{1'b0, CLK_HZ, addr[15:4], addr[0], m_dout};
/* verilator lint_on UNUSEDSIGNAL */

// Commands CPU -> Printer
localparam [7:0] LP_CMD_RESET    = 8'hFF,
                 LP_CMD_DATA_OUT = 8'hC7,
                 LP_CMD_GPI_MASK = 8'hC5,
                 LP_CMD_GPO      = 8'hC4,
                 LP_CMD_MARGINS  = 8'hC2,
                 LP_CMD_GPI_REQ  = 8'h04;

// Commands Printer -> CPU
localparam [7:0] LP_CMD_DATA_IN  = 8'hC7,
                 LP_CMD_GPI      = 8'hC4,
                 LP_CMD_COPY     = 8'hE7,
                 LP_CMD_DATA_REQ = 8'h07,
                 LP_CMD_UNDERRUN = 8'h0F;

// GPI bits (active-low on wire: ~lp_stat << 24)
localparam [4:0] GPI_PWR_RDY  = 5'h10,
                 GPI_RDY      = 5'h08,
                 GPI_VSREQ    = 5'h04,
                 GPI_BUSY     = 5'h02,
                 GPI_STAT_BIT = 5'h01;

// GPO bits (active-low on wire: (~wdata32) >> 24)
localparam [7:0] GPO_VSYNC    = 8'h20,
                 GPO_ENABLE   = 8'h10,
                 GPO_CLOCK    = 8'h04,
                 GPO_CMD_BIT  = 8'h02,
                 GPO_BUSY     = 8'h01;

localparam integer WT_W = (WORD_CLKS > 2) ? $clog2(WORD_CLKS) : 1;
localparam integer UT_W = (UNDR_CLKS > 2) ? $clog2(UNDR_CLKS) : 1;
localparam [WT_W-1:0] WT_LOAD = WT_W'(WORD_CLKS - 1);
localparam [UT_W-1:0] UT_LOAD = UT_W'(UNDR_CLKS - 1);

// Host-visible CSR & data state
reg        dma_out_en, dma_out_req, dma_out_undr;
reg        dma_in_en,  dma_in_req,  dma_in_ovr;
reg        lp_on, lp_ndi, lp_data_avail, lp_data_ovr;
reg        tx_en, tx_loop;
reg  [7:0] rx_cmd, tx_cmd;
reg [31:0] lp_data;
reg [31:0] lp_wbuf;

// Printer internal state
reg  [4:0] lp_stat;
reg  [7:0] lp_statmask;
reg  [7:0] old_gpo, ser_cmd, ser_resp;
reg  [3:0] ser_phase;
reg  [2:0] boot_seq;
reg        xfer_en;
reg        printer_en_d;
reg        lp_req;
reg [WT_W-1:0] word_tmr;
reg [UT_W-1:0] undr_tmr;

// CHANNEL_PRINTER DMA registers
reg  [7:0] d_csr;                     // [0] enable [1] supdate [3] complete [4] busexc
reg [31:0] d_next, d_limit, d_start, d_stop;
reg        prn_cancel;

wire [7:0] csr_or  = (be[1] ? wdata[15:8] : 8'h00) | (be[0] ? wdata[7:0] : 8'h00);
wire       csr_rst = sel_csr && we && !addr[1] && csr_or[4];

wire [30:0] l_d      = {1'b0, d_limit[31:2]} - {1'b0, d_next[31:2]};
wire        l_bad    = (d_next[1:0] != 2'd0) || (d_limit[1:0] != 2'd0) || l_d[30];
wire        l_lt     = !l_bad && (l_d[29:0] != 30'd0);
wire        l_last   = (l_d[29:0] == 30'd1);
wire        lp_avail = d_csr[0] && !csr_rst && l_lt;
wire        lp_ack   = m_req && m_ack && !m_err && !prn_cancel && !csr_rst && lp_req;

wire lp_int         = lp_data_avail | lp_data_ovr | dma_out_undr | dma_in_ovr;
assign int_printer     = lp_int;
assign int_printer_dma = d_csr[3];
assign m_we            = 1'b0;
assign m_be            = 4'hF;
assign m_din           = 32'd0;
assign m_addr          = d_next[31:2];

//----------------------------------------------------------------------------
// Read mux ($0200F000..7 LP registers + CHANNEL_PRINTER DMA registers)
//----------------------------------------------------------------------------
wire [7:0] csr0_rd = {dma_out_en, dma_out_req, dma_out_undr, 1'b0,
                      dma_in_en,  dma_in_req,  dma_in_ovr,   1'b0};
wire [7:0] csr1_rd = {lp_on, lp_ndi, 2'b00, lp_int, lp_data_avail, lp_data_ovr, 1'b0};
wire [7:0] csr2_rd = {xfer_en & dma_out_en, lp_req, 2'b00, 2'b00, tx_en, tx_loop};

wire        lp_valid   = sel_lp && !addr[3];
wire        lp_csr_sel = lp_valid && !addr[2];
wire        lp_dat_sel = lp_valid &&  addr[2];

wire [31:0] ptr_q = (addr[3:2] == 2'd0) ? d_next  :
                    (addr[3:2] == 2'd1) ? d_limit :
                    (addr[3:2] == 2'd2) ? d_start : d_stop;

assign rdata = lp_csr_sel ? (addr[1] ? {csr2_rd, rx_cmd}  : {csr0_rd, csr1_rd}) :
               lp_dat_sel ? (addr[1] ? lp_data[15:0]      : lp_data[31:16]) :
               sel_csr    ? (addr[1] ? 16'h0000           : {d_csr, 8'h00}) :
               sel_ptr    ? (addr[1] ? ptr_q[15:0]        : ptr_q[31:16]) :
               sel_ini    ? (addr[1] ? d_next[15:0]       : d_next[31:16]) : 16'h0000;

function automatic [31:0] copy_word(input [2:0] rem);
	begin
		case (rem)
			3'd4:    copy_word = 32'h0043_4F50; // "\0COP"
			3'd3:    copy_word = 32'h522E_204E; // "R. N"
			3'd2:    copy_word = 32'h6558_5420; // "eXT "
			default: copy_word = 32'h3139_3837; // "1987"
		endcase
	end
endfunction

function automatic [7:0] status_with_parity(input [7:0] cmd_byte, input a4);
	reg [7:1] raw;
	begin
		if (cmd_byte == 8'h0B) raw = a4 ? 7'h01 : 7'h04; // CMD_STATUS5: A4 ($02) or Letter ($08)
		else                   raw = 7'h00;              // Ready / no errors / toner OK
		status_with_parity = {raw, ~(^raw)};             // odd parity in bit 0
	end
endfunction

// Working copies for combinational single-cycle LP + DMA state evaluation
reg        v_dma_out_en, v_dma_out_req, v_dma_out_undr;
reg        v_dma_in_en,  v_dma_in_req,  v_dma_in_ovr;
reg        v_lp_on, v_lp_ndi, v_lp_data_avail, v_lp_data_ovr;
reg        v_tx_en, v_tx_loop;
reg  [7:0] v_rx_cmd, v_tx_cmd;
reg [31:0] v_lp_data, v_lp_wbuf;
reg  [4:0] v_stat;
reg  [7:0] v_statmask, v_old_gpo, v_ser_cmd, v_ser_resp;
reg  [3:0] v_ser_phase;
reg  [2:0] v_boot_seq;
reg        v_xfer_en;
reg        v_lp_req;
reg [WT_W-1:0] v_word_tmr;
reg [UT_W-1:0] v_undr_tmr;

reg        prst_fire, prst_keep_pwr;
reg        stat_upd, stat_tx_ok, stat_gpi_fire;
reg  [4:0] stat_next, eff_stat;
reg        boot_start, boot_step, copy_fire;
reg  [2:0] copy_idx;
reg        gpi_req_fire, loop_fire, dma_cmd_fire, dma_cmd_undr;
reg        tx_clr, csr1_w1c_post, be1_boot_start;
reg        cmd_fire;
reg  [7:0] cmd_c;
reg [31:0] cmd_d;

task automatic handle_gpo(input [7:0] gpo);
	reg [7:0] chg;
	reg [4:0] ns;
	begin
		ns  = v_stat;
		if ((gpo & GPO_VSYNC)  != 8'd0) ns = ns & ~GPI_VSREQ;
		if ((gpo & GPO_ENABLE) != 8'd0) ns = ns |  GPI_VSREQ;

		chg = gpo ^ v_old_gpo;
		if ((chg & GPO_BUSY) != 8'd0) begin
			if ((gpo & GPO_BUSY) != 8'd0) begin
				v_ser_cmd = 8'd0;
			end else begin
				v_ser_phase = 4'd8;
				ns          = ns | GPI_BUSY;
				v_ser_resp  = status_with_parity(v_ser_cmd, paper_a4);
			end
		end
		if ((gpo & GPO_BUSY) != 8'd0) begin
			if (((chg & GPO_CLOCK) != 8'd0) && ((gpo & GPO_CLOCK) != 8'd0))
				v_ser_cmd = {v_ser_cmd[6:0], (gpo & GPO_CMD_BIT) != 8'd0};
		end else if ((ns & GPI_BUSY) != 5'd0) begin
			if (((chg & GPO_CLOCK) != 8'd0) && ((gpo & GPO_CLOCK) != 8'd0)) begin
				v_ser_phase = v_ser_phase - 4'd1;
				if (v_ser_phase == 4'd0) ns = ns & ~GPI_BUSY;
				if (v_ser_resp[v_ser_phase[2:0]]) ns = ns |  GPI_STAT_BIT;
				else                              ns = ns & ~GPI_STAT_BIT;
			end
		end
		v_old_gpo  = gpo;
		stat_upd   = 1'b1;
		stat_tx_ok = v_tx_en;
		stat_next  = ns;
	end
endtask

always @(*) begin
	v_dma_out_en    = dma_out_en;
	v_dma_out_req   = dma_out_req;
	v_dma_out_undr  = dma_out_undr;
	v_dma_in_en     = dma_in_en;
	v_dma_in_req    = dma_in_req;
	v_dma_in_ovr    = dma_in_ovr;
	v_lp_on         = lp_on;
	v_lp_ndi        = lp_ndi;
	v_lp_data_avail = lp_data_avail;
	v_lp_data_ovr   = lp_data_ovr;
	v_tx_en         = tx_en;
	v_tx_loop       = tx_loop;
	v_rx_cmd        = rx_cmd;
	v_tx_cmd        = tx_cmd;
	v_lp_data       = lp_data;
	v_lp_wbuf       = lp_wbuf;
	v_stat          = lp_stat;
	v_statmask      = lp_statmask;
	v_old_gpo       = old_gpo;
	v_ser_cmd       = ser_cmd;
	v_ser_resp      = ser_resp;
	v_ser_phase     = ser_phase;
	v_boot_seq      = boot_seq;
	v_xfer_en       = xfer_en;
	v_lp_req        = lp_req;
	v_word_tmr      = word_tmr;
	v_undr_tmr      = undr_tmr;

	prst_fire       = 1'b0;
	prst_keep_pwr   = 1'b0;
	stat_upd        = 1'b0;
	stat_tx_ok      = 1'b0;
	stat_gpi_fire   = 1'b0;
	stat_next       = lp_stat;
	eff_stat        = lp_stat;
	boot_start      = 1'b0;
	boot_step       = 1'b0;
	copy_fire       = 1'b0;
	copy_idx        = boot_seq;
	gpi_req_fire    = 1'b0;
	loop_fire       = 1'b0;
	dma_cmd_fire    = 1'b0;
	dma_cmd_undr    = 1'b0;
	tx_clr          = 1'b0;
	csr1_w1c_post   = 1'b0;
	be1_boot_start  = 1'b0;
	cmd_fire        = 1'b0;
	cmd_c           = 8'd0;
	cmd_d           = 32'd0;

	// Live OSD connect/disconnect while LP_ON is asserted (deferred 1 clock on LP access)
	if (!lp_valid && (printer_en != printer_en_d) && v_lp_on) begin
		if (printer_en) begin
			stat_upd   = 1'b1;
			stat_tx_ok = v_tx_en;
			stat_next  = v_stat | GPI_PWR_RDY | GPI_RDY;
			if (v_tx_en && v_statmask == 8'd0) boot_start = 1'b1;
		end else begin
			prst_fire     = 1'b1;
			prst_keep_pwr = 1'b0;
		end
	end

	// Paced raster print DMA engine
	if (v_lp_req && lp_ack) begin
		v_lp_req   = 1'b0;
		v_word_tmr = WT_LOAD;
		v_undr_tmr = UT_LOAD;
	end else if (v_lp_req && !lp_avail) begin
		v_lp_req   = 1'b0;
	end else if (v_xfer_en && v_tx_en) begin
		if (v_word_tmr != {WT_W{1'b0}}) begin
			v_word_tmr = v_word_tmr - {{(WT_W-1){1'b0}}, 1'b1};
		end else if (!v_lp_req && !lp_valid && (printer_en == printer_en_d)) begin
			dma_cmd_fire = 1'b1;
			if (v_dma_out_en && lp_avail) begin
				v_lp_req   = 1'b1;
				v_undr_tmr = UT_LOAD;
			end else if (v_undr_tmr != {UT_W{1'b0}}) begin
				v_undr_tmr = v_undr_tmr - {{(UT_W-1){1'b0}}, 1'b1};
			end else begin
				dma_cmd_undr = 1'b1;
				v_xfer_en    = 1'b0;
			end
		end
	end else begin
		v_lp_req = 1'b0;
	end

	// 16-bit CPU bus access to $0200F000..7
	if (lp_valid) begin
		if (we) begin
			if (!addr[2]) begin
				if (!addr[1]) begin
					if (be[1]) begin // $0200F000 LP_CSR0
						v_dma_out_en = wdata[15];
						v_dma_in_en  = wdata[11];
						if (wdata[13]) begin
							v_dma_out_undr = 1'b0;
							v_dma_out_req  = 1'b0;
						end
						if (wdata[9]) begin
							v_dma_in_ovr = 1'b0;
							v_dma_in_req = 1'b0;
						end
					end
					if (be[0]) begin // $0200F001 LP_CSR1
						if ((wdata[7] != v_lp_on) && printer_en) begin
							if (wdata[7]) begin
								stat_upd   = 1'b1;
								stat_tx_ok = v_tx_en;
								stat_next  = v_stat | GPI_PWR_RDY | GPI_RDY;
								if (v_tx_en && v_statmask == 8'd0) boot_start = 1'b1;
							end else begin
								prst_fire     = 1'b1;
								prst_keep_pwr = 1'b0;
							end
						end
						v_lp_on  = wdata[7];
						v_lp_ndi = wdata[6];
						if (wdata[1]) begin
							v_lp_data_ovr   = 1'b0;
							v_lp_data_avail = 1'b0;
							csr1_w1c_post   = 1'b1;
						end
					end
				end else begin
					eff_stat = prst_fire ? (prst_keep_pwr ? (v_stat & (GPI_PWR_RDY | GPI_RDY)) : 5'd0) :
					           stat_upd  ? stat_next : v_stat;
					if (be[1]) begin // $0200F002 LP_CSR2
						v_tx_loop = wdata[8];
						if (wdata[9] != v_tx_en) begin
							v_tx_en = wdata[9];
							if (wdata[9]) begin
								if ((eff_stat & GPI_PWR_RDY) != 5'd0) begin
									boot_start     = 1'b1;
									be1_boot_start = 1'b1;
								end
							end else begin
								tx_clr = 1'b1;
							end
						end
					end
					if (be[0]) begin // $0200F003 LP_CSR3
						v_tx_cmd = wdata[7:0];
					end
				end
			end else begin // $0200F004..7 LP_DATA write (executes on low byte $F007)
				if (!addr[1]) begin
					if (be[1]) v_lp_wbuf[31:24] = wdata[15:8];
					if (be[0]) v_lp_wbuf[23:16] = wdata[7:0];
				end else begin
					if (be[1]) v_lp_wbuf[15:8] = wdata[15:8];
					if (be[0]) begin
						v_lp_wbuf[7:0] = wdata[7:0];
						if (v_tx_loop) begin
							loop_fire = 1'b1;
						end else if (v_tx_en && ((v_stat & GPI_PWR_RDY) != 5'd0)) begin
							case (v_tx_cmd)
								LP_CMD_RESET: if (v_lp_wbuf == 32'hFFFF_FFFF) begin
									prst_fire     = 1'b1;
									prst_keep_pwr = 1'b1;
								end
								LP_CMD_DATA_OUT,
								LP_CMD_MARGINS: ;
								LP_CMD_GPO:      handle_gpo(~v_lp_wbuf[31:24]);
								LP_CMD_GPI_MASK: v_statmask = ~v_lp_wbuf[31:24];
								LP_CMD_GPI_REQ:  gpi_req_fire = 1'b1;
								default: begin
									if ((v_tx_cmd & 8'hC7) == 8'h07) begin
										if (v_tx_cmd[3]) begin
											v_xfer_en  = 1'b1;
											v_word_tmr = {WT_W{1'b0}};
											v_undr_tmr = UT_LOAD;
										end else begin
											v_xfer_en     = 1'b0;
											v_lp_req      = 1'b0;
											v_dma_out_req = 1'b0;
										end
									end
								end
							endcase
						end
					end
				end
			end
		end else begin
			// 32-bit LP_DATA read completes on low halfword/byte ($0200F006..7)
			if (addr[2] && addr[1] && be[0]) begin
				v_lp_data_avail = 1'b0;
				boot_step       = 1'b1;
			end
		end
	end

	// Single printer reset / status / boot / command_out resolution
	if (prst_fire) begin
		v_ser_phase = 4'd0;
		v_old_gpo   = 8'd0;
		v_ser_cmd   = 8'd0;
		v_ser_resp  = 8'd0;
		v_boot_seq  = 3'd0;
		v_xfer_en   = 1'b0;
		v_lp_req    = 1'b0;
		if (!prst_keep_pwr) begin
			v_statmask = 8'd0;
			v_stat     = 5'd0;
		end else begin
			v_stat     = v_stat & (GPI_PWR_RDY | GPI_RDY);
		end
	end

	if (stat_upd) begin
		stat_gpi_fire = stat_tx_ok && (({3'b000, (v_stat ^ stat_next)} & v_statmask) != 8'd0);
		v_stat        = stat_next;
	end

	if (boot_start) begin
		copy_idx  = 3'd4;
		copy_fire = 1'b1;
	end else if (boot_step && (v_boot_seq != 3'd0)) begin
		copy_idx  = v_boot_seq;
		copy_fire = 1'b1;
	end
	if (copy_fire) v_boot_seq = copy_idx - 3'd1;

	if (loop_fire) begin
		cmd_fire = 1'b1;
		cmd_c    = v_tx_cmd;
		cmd_d    = v_lp_wbuf;
	end else if (copy_fire) begin
		cmd_fire = 1'b1;
		cmd_c    = LP_CMD_COPY;
		cmd_d    = copy_word(copy_idx);
	end else if (stat_gpi_fire || gpi_req_fire) begin
		cmd_fire = 1'b1;
		cmd_c    = LP_CMD_GPI;
		cmd_d    = {~{3'b000, v_stat}, 24'd0};
	end else if (dma_cmd_fire) begin
		cmd_fire = 1'b1;
		cmd_c    = dma_cmd_undr ? LP_CMD_UNDERRUN : LP_CMD_DATA_REQ;
		if (dma_cmd_undr) v_dma_out_req = 1'b1;
	end

	if (cmd_fire && v_tx_en) begin
		case (cmd_c)
			LP_CMD_DATA_IN: ;
			LP_CMD_GPI,
			LP_CMD_COPY: begin
				v_rx_cmd  = cmd_c;
				v_lp_data = cmd_d;
				if (v_lp_data_avail) v_lp_data_ovr   = 1'b1;
				else                 v_lp_data_avail = 1'b1;
			end
			LP_CMD_DATA_REQ: begin
				v_rx_cmd      = cmd_c;
				v_dma_out_req = 1'b1;
			end
			LP_CMD_UNDERRUN: begin
				v_rx_cmd       = cmd_c;
				v_dma_out_undr = 1'b1;
			end
			default: ;
		endcase
	end

	if (csr1_w1c_post && !be1_boot_start) begin
		v_lp_data_ovr   = 1'b0;
		v_lp_data_avail = 1'b0;
	end

	if (tx_clr) begin
		v_boot_seq      = 3'd0;
		v_xfer_en       = 1'b0;
		v_lp_req        = 1'b0;
		v_dma_out_en    = 1'b0;
		v_dma_out_req   = 1'b0;
		v_dma_out_undr  = 1'b0;
		v_dma_in_en     = 1'b0;
		v_dma_in_req    = 1'b0;
		v_dma_in_ovr    = 1'b0;
		v_lp_data_avail = 1'b0;
		v_lp_data_ovr   = 1'b0;
		v_tx_loop       = 1'b0;
		v_rx_cmd        = 8'd0;
		v_tx_cmd        = 8'd0;
		v_lp_data       = 32'd0;
		v_lp_wbuf       = 32'd0;
	end

	if (csr_rst) begin
		v_dma_out_req = 1'b0;
	end
end

task automatic dma_bus_exception;
	begin
		d_csr[0] <= 1'b0;
		d_csr[3] <= 1'b1;
		d_csr[4] <= 1'b1;
		m_req    <= 1'b0;
	end
endtask

always @(posedge clk) begin : seq_blk
	reg set_busexc;
	reg ev_done;

	if (reset) begin
		dma_out_en    <= 1'b0;
		dma_out_req   <= 1'b0;
		dma_out_undr  <= 1'b0;
		dma_in_en     <= 1'b0;
		dma_in_req    <= 1'b0;
		dma_in_ovr    <= 1'b0;
		lp_on         <= 1'b0;
		lp_ndi        <= 1'b0;
		lp_data_avail <= 1'b0;
		lp_data_ovr   <= 1'b0;
		tx_en         <= 1'b0;
		tx_loop       <= 1'b0;
		rx_cmd        <= 8'd0;
		tx_cmd        <= 8'd0;
		lp_data       <= 32'd0;
		lp_wbuf       <= 32'd0;
		lp_stat       <= 5'd0;
		lp_statmask   <= 8'd0;
		old_gpo       <= 8'd0;
		ser_cmd       <= 8'd0;
		ser_resp      <= 8'd0;
		ser_phase     <= 4'd0;
		boot_seq      <= 3'd0;
		xfer_en       <= 1'b0;
		printer_en_d  <= printer_en;
		lp_req        <= 1'b0;
		word_tmr      <= {WT_W{1'b0}};
		undr_tmr      <= {UT_W{1'b0}};

		d_csr         <= 8'd0;
		d_next        <= 32'd0;
		d_limit       <= 32'd0;
		d_start       <= 32'd0;
		d_stop        <= 32'd0;
		m_req         <= 1'b0;
		prn_cancel    <= 1'b0;
	end else begin
		dma_out_en    <= v_dma_out_en;
		dma_out_req   <= v_dma_out_req;
		dma_out_undr  <= v_dma_out_undr;
		dma_in_en     <= v_dma_in_en;
		dma_in_req    <= v_dma_in_req;
		dma_in_ovr    <= v_dma_in_ovr;
		lp_on         <= v_lp_on;
		lp_ndi        <= v_lp_ndi;
		lp_data_avail <= v_lp_data_avail;
		lp_data_ovr   <= v_lp_data_ovr;
		tx_en         <= v_tx_en;
		tx_loop       <= v_tx_loop;
		rx_cmd        <= v_rx_cmd;
		tx_cmd        <= v_tx_cmd;
		lp_data       <= v_lp_data;
		lp_wbuf       <= v_lp_wbuf;
		lp_stat       <= v_stat;
		lp_statmask   <= v_statmask;
		old_gpo       <= v_old_gpo;
		ser_cmd       <= v_ser_cmd;
		ser_resp      <= v_ser_resp;
		ser_phase     <= v_ser_phase;
		boot_seq      <= v_boot_seq;
		xfer_en       <= v_xfer_en;
		if (!lp_valid) printer_en_d <= printer_en;
		lp_req        <= v_lp_req;
		word_tmr      <= v_word_tmr;
		undr_tmr      <= v_undr_tmr;

		ev_done = 1'b0;

		// Integrated CHANNEL_PRINTER 32-bit RAM master
		if (m_req) begin
			if (!v_lp_req) prn_cancel <= 1'b1;
			if (m_ack || m_err) begin
				m_req      <= 1'b0;
				prn_cancel <= 1'b0;
				if (!prn_cancel && !csr_rst) begin
					if (m_err) begin
						dma_bus_exception;
						ev_done = 1'b1;
					end else if (lp_req) begin
						d_next <= {d_next[31:2] + 30'd1, 2'b00};
						if (l_last) begin
							ev_done  = 1'b1;
							d_csr[3] <= 1'b1;
							if (d_csr[1]) begin
								d_csr[1] <= 1'b0;
								if (d_start[1:0] != 2'd0 || d_stop[1:0] != 2'd0) begin
									d_csr[0] <= 1'b0;
									d_csr[4] <= 1'b1;
								end else begin
									d_next  <= d_start;
									d_limit <= d_stop;
								end
							end else begin
								d_csr[0] <= 1'b0;
							end
						end
					end
				end
			end
		end else if (v_lp_req && lp_avail) begin
			m_req      <= 1'b1;
			prn_cancel <= 1'b0;
		end

		// CHANNEL_PRINTER DMA CSR write ($02000090)
		if (sel_csr && we && !addr[1]) begin
			set_busexc = 1'b0;
			if (csr_or != 8'd0) begin
				if (csr_or[4]) begin
					d_csr <= d_csr & ~8'b00011011;
					if (m_req && !m_ack && !m_err) prn_cancel <= 1'b1;
				end
				if (csr_or[1]) d_csr[1] <= 1'b1;
				if (csr_or[0]) begin
					if (d_next[1:0] != 2'd0 || d_limit[1:0] != 2'd0) begin
						dma_bus_exception;
						set_busexc = 1'b1;
					end else begin
						d_csr[0] <= 1'b1;
					end
				end
				if (csr_or[3] && !set_busexc && !ev_done &&
				    !(csr_or[1] && !d_csr[0] && !csr_or[0]))
					d_csr[3] <= 1'b0;
			end
		end

		// Pointer register writes ($02004090..9F)
		if (sel_ptr && we) begin
			case (addr[3:2])
				2'd0: begin
					if (!addr[1]) begin if (be[1]) d_next[31:24]  <= wdata[15:8]; if (be[0]) d_next[23:16]  <= wdata[7:0]; end
					else          begin if (be[1]) d_next[15:8]   <= wdata[15:8]; if (be[0]) d_next[7:0]    <= wdata[7:0]; end
				end
				2'd1: begin
					if (!addr[1]) begin if (be[1]) d_limit[31:24] <= wdata[15:8]; if (be[0]) d_limit[23:16] <= wdata[7:0]; end
					else          begin if (be[1]) d_limit[15:8]  <= wdata[15:8]; if (be[0]) d_limit[7:0]   <= wdata[7:0]; end
				end
				2'd2: begin
					if (!addr[1]) begin if (be[1]) d_start[31:24] <= wdata[15:8]; if (be[0]) d_start[23:16] <= wdata[7:0]; end
					else          begin if (be[1]) d_start[15:8]  <= wdata[15:8]; if (be[0]) d_start[7:0]   <= wdata[7:0]; end
				end
				2'd3: begin
					if (!addr[1]) begin if (be[1]) d_stop[31:24]  <= wdata[15:8]; if (be[0]) d_stop[23:16]  <= wdata[7:0]; end
					else          begin if (be[1]) d_stop[15:8]   <= wdata[15:8]; if (be[0]) d_stop[7:0]    <= wdata[7:0]; end
				end
			endcase
		end

		// Init register write ($02004290)
		if (sel_ini && we) begin
			if (!addr[1]) begin if (be[1]) d_next[31:24] <= wdata[15:8]; if (be[0]) d_next[23:16] <= wdata[7:0]; end
			else          begin if (be[1]) d_next[15:8]  <= wdata[15:8]; if (be[0]) d_next[7:0]   <= wdata[7:0]; end
		end
	end
end

endmodule
