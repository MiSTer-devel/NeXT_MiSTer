//============================================================================
//  Motorola DSP56001 + NeXT Host Interface + CHANNEL_DSP DMA Engine
//
//  Implements the NeXTcube (68040 non-Turbo) DSP56001 subsystem:
//    - 24-bit P/X/Y Harvard architecture with 56-bit dual accumulators (A, B)
//    - Internal 512x24 P RAM, 256x24 X RAM, 256x24 Y RAM (M10K)
//    - Internal 32x24 Bootstrap P ROM, 256x24 Mu/A-law X ROM, 256x24 Sine Y ROM
//    - External 32Kx24 (96 KB) unified/split P/X/Y SRAM (48 M10Ks, SCR2 gated)
//    - Single-cycle 24x24->56 fractional MAC on Cyclone V 27x27 DSP blocks
//    - Linear, Modulo, and Bit-Reversed AGU addressing + 1-inst AGU delay
//    - Hardware DO loops, REP, 16x32 hardware stack, Fast & Long interrupts
//    - Double-buffered Host Port (0x02008000 / 0x02108000) + Command Vectors
//    - NeXT CHANNEL_DSP DMA (CSR 0x020000D0, Ptrs 0x020040D0, Init 0x020042D0)
//      with 8/16/24-bit packed & non-Turbo unpacked (+4 TRX0) modes and IRQB
//    - Port B/C, TXD interrupt, SCI & 44.1 kHz SSI audio serial interface
//============================================================================

module next_dsp56001 #(
	parameter CLK_REAL_HZ = 28000000,
	parameter EXT_AW      = 15        // 15 = 32Kx24 (96 KB); 13 = 8Kx24 (24 KB)
)
(
	input         clk,
	input         reset,

	// 68040 CPU 16-bit device bus
	input         sel_host,           // 0x02008000-9FFF / 0x02108000-9FFF
	input         sel_csr,            // 0x020000D0-00D3
	input         sel_ptr,            // 0x020040D0-40DF
	input         sel_ini,            // 0x020042D0-42D3
	input   [3:0] addr,               // byte offset [3:0]
	input         we,
	input   [1:0] be,                 // {even byte, odd byte}
	input  [15:0] wdata,
	output [15:0] rdata,

	// SCR2 & BMAP controls
	input         scr2_dsp_reset_n,   // scr2_0[7]: 0 = hold DSP in reset, 1 = run
	input         scr2_dsp_blk_end,   // scr2_0[6]: pulse IRQB on DMA limit
	input         scr2_dsp_unpkd,     // scr2_0[5]: unpacked 4-byte DMA mode
	input   [1:0] scr2_dsp_mode,      // (~scr2_0[4:3]) & 2'b11 -> MODB:MODA
	input         scr2_dsp_int_en,    // scr2_3[6]: 0 -> INT_DSP_L3, 1 -> INT_DSP_L4
	input         scr2_dsp_mem_dis,   // scr2_3[5]: 0 -> ext SRAM enabled, 1 -> disabled
	input         dsp_ram96,          // 0 = 24 KB (8Kx24), 1 = 96 KB (32Kx24) external SRAM
	input         bmap_hreq_en,       // bmap reg 3 bit 29 (BMAP_DSP_HREQ)
	input         bmap_txdn_en,       // bmap reg 3 bit 28 (BMAP_DSP_TXD)

	// 32-bit Main RAM DMA master port
	output reg        m_req,
	output reg        m_we,
	output     [29:0] m_addr,
	output      [3:0] m_be,
	output     [31:0] m_din,
	input      [31:0] m_dout,
	input             m_ack,
	input             m_err,

	// SSI 44.1 kHz audio input & optional SSI TX monitor
	input      [15:0] audio_in,
	output reg signed [15:0] ssi_audio_l,
	output reg signed [15:0] ssi_audio_r,

	// Interrupt levels to next_intc
	output        int_dsp_l3,         // INT_DSP_L3  (bit 6,  IPL 3)
	output        int_dsp_l4,         // INT_DSP_L4  (bit 14, IPL 4)
	output        int_dsp_dma         // INT_DSP_DMA (bit 20, IPL 6)
);

localparam [1:0] SPACE_X = 2'd0, SPACE_Y = 2'd1, SPACE_P = 2'd2;

// Register indices (Motorola 6-bit encoding)
localparam [5:0]
	REG_X0  = 6'h04, REG_X1  = 6'h05, REG_Y0  = 6'h06, REG_Y1  = 6'h07,
	REG_A0  = 6'h08, REG_B0  = 6'h09, REG_A2  = 6'h0A, REG_B2  = 6'h0B,
	REG_A1  = 6'h0C, REG_B1  = 6'h0D, REG_A   = 6'h0E, REG_B   = 6'h0F,
	REG_SR  = 6'h39, REG_OMR = 6'h3A, REG_SP  = 6'h3B,
	REG_SSH = 6'h3C, REG_SSL = 6'h3D, REG_LA  = 6'h3E, REG_LC  = 6'h3F;

// SR bit indices
localparam SR_C = 0, SR_V = 1, SR_Z = 2, SR_N = 3, SR_U = 4, SR_E = 5, SR_L = 6,
           SR_T = 13, SR_LF = 15;

//----------------------------------------------------------------------------
// Memories (pure synchronous single-port M10K inference)
//----------------------------------------------------------------------------
(* ramstyle = "M10K" *) reg [23:0] p_ram   [0:511];
(* ramstyle = "M10K" *) reg [23:0] x_ram   [0:255];
(* ramstyle = "M10K" *) reg [23:0] y_ram   [0:255];
(* ramstyle = "M10K" *) reg [23:0] ext_ram [0:(1<<EXT_AW)-1];

`ifdef VERILATOR
integer mi;
initial begin
	for (mi = 0; mi < 512; mi = mi + 1) p_ram[mi] = 24'd0;
	for (mi = 0; mi < 256; mi = mi + 1) begin x_ram[mi] = 24'd0; y_ram[mi] = 24'd0; end
	for (mi = 0; mi < (1<<EXT_AW); mi = mi + 1) ext_ram[mi] = 24'd0;
end
`endif

wire [8:0]        p_ram_addr;
wire              p_ram_we;
wire [23:0]       p_ram_wdata;
reg  [23:0]       p_ram_q;

wire [7:0]        x_ram_addr;
wire              x_ram_we;
wire [23:0]       x_ram_wdata;
reg  [23:0]       x_ram_q;

wire [7:0]        y_ram_addr;
wire              y_ram_we;
wire [23:0]       y_ram_wdata;
reg  [23:0]       y_ram_q;

wire [EXT_AW-1:0] ext_ram_addr;
wire              ext_ram_we;
wire [23:0]       ext_ram_wdata;
reg  [23:0]       ext_ram_q;

always @(posedge clk) begin
	if (p_ram_we) p_ram[p_ram_addr] <= p_ram_wdata;
	p_ram_q <= p_ram[p_ram_addr];
end

always @(posedge clk) begin
	if (x_ram_we) x_ram[x_ram_addr] <= x_ram_wdata;
	x_ram_q <= x_ram[x_ram_addr];
end

always @(posedge clk) begin
	if (y_ram_we) y_ram[y_ram_addr] <= y_ram_wdata;
	y_ram_q <= y_ram[y_ram_addr];
end

always @(posedge clk) begin
	if (ext_ram_we) ext_ram[ext_ram_addr] <= ext_ram_wdata;
	ext_ram_q <= ext_ram[ext_ram_addr];
end

wire [23:0] p_rom_q, x_rom_q, y_rom_q;
next_dsp_rom dsp_rom
(
	.clk(clk),
	.p_addr(p_ram_addr[4:0]),
	.p_q(p_rom_q),
	.x_addr(x_ram_addr),
	.x_q(x_rom_q),
	.y_addr(y_ram_addr),
	.y_q(y_rom_q)
);

function automatic [EXT_AW-1:0] ext_map;
	input [1:0]  space;
	input [15:0] a16;
	input        ram96;
	begin
		if (EXT_AW == 15 && !ram96) begin
			if (space != SPACE_P && a16[15])
				ext_map = {2'b00, (space == SPACE_X), a16[11:0]};
			else
				ext_map = {2'b00, a16[12:0]};
		end
		else begin
			if (space != SPACE_P && a16[15])
				ext_map = {(space == SPACE_X), a16[EXT_AW-2:0]};
			else
				ext_map = a16[EXT_AW-1:0];
		end
	end
endfunction

wire ext_mem_en = ~scr2_dsp_mem_dis;

//----------------------------------------------------------------------------
// Architectural Registers & Peripherals
//----------------------------------------------------------------------------
reg [23:0] reg_x0, reg_x1, reg_y0, reg_y1;
reg  [7:0] reg_a2, reg_b2;
reg [23:0] reg_a1, reg_b1, reg_a0, reg_b0;

(* ramstyle = "MLAB, no_rw_check" *) reg [15:0] r_mlab [0:15];
(* ramstyle = "MLAB, no_rw_check" *) reg [15:0] n_mlab [0:15];
(* ramstyle = "MLAB, no_rw_check" *) reg [15:0] m_mlab [0:15];
reg  [7:0] r_valid, n_valid, m_valid;
reg        r_pwe, n_pwe, m_pwe;
reg  [2:0] r_pwa, n_pwa, m_pwa;
reg [15:0] r_pwd, n_pwd, m_pwd;

reg        agu_p_we;
reg  [5:0] agu_p_reg;
reg [15:0] agu_p_val;

reg [15:0] pc, sr, la, lc, lc_save;
reg  [7:0] omr;
reg  [5:0] sp;
reg [15:0] ssh, ssl;
(* ramstyle = "M10K, no_rw_check" *) reg [15:0] stack_ram_h [0:15];
(* ramstyle = "M10K, no_rw_check" *) reg [15:0] stack_ram_l [0:15];
reg [15:0] stk_qh, stk_ql;
wire [31:0] stk_q = {stk_qh, stk_ql};
reg  [3:0] stk_ridx_q;
reg [15:1] stk_h_valid, stk_l_valid;
reg  [1:0] stk2_mode;
reg        stk2_rdy;
reg        pend_stk2;
reg        stk2_lf;

`ifdef VERILATOR
initial begin
	for (mi = 0; mi < 16; mi = mi + 1) begin
		stack_ram_h[mi] = 16'd0;
		stack_ram_l[mi] = 16'd0;
		r_mlab[mi]      = 16'd0;
		n_mlab[mi]      = 16'd0;
		m_mlab[mi]      = 16'hFFFF;
	end
end
`endif

reg  [1:0] cur_mode;
reg  [1:0] mode_wait;
reg        loop_rep;
reg        running;
reg        halted_wait;
reg        halted_stop;
reg        dsp_rst_d;

// Interrupt state
reg        pend_stk_err, pend_trace, pend_swi, pend_irqb, pend_illegal;
reg        int_in_vec, int_holdoff, trace_arm;
reg [15:0] int_save_pc, int_vec_end;
reg  [1:0] int_ipl_new;

// On-chip peripherals (X:$FFE0..$FFFF): store full readback image in a
// 32x16 single-port M10K and retain only the 24 control bits with hardware fanout.
(* ramstyle = "M10K" *) reg [15:0] per_ram [0:31];
reg [15:0] per_ram_q;
reg [31:0] per_valid;
reg        per_pcc1, per_pcddr1, per_pcd1;
reg  [4:0] per_hcr;              // [4:3]=HF3:2, [2]=HCIE, [1]=HTIE, [0]=HRIE
reg  [1:0] ipr_b, ipr_hi, ipr_ssi, ipr_sci;
reg [15:0] ssi_cra;              // [15]=PSR [14:13]=WL [12:8]=DC [7:0]=PM
reg  [4:0] ssi_crb_hi;           // [15:11]: RIE, TIE, RE, TE, MODE
reg        ssi_crb_shfd;         // CRB[6]: SHFD
reg        ssi_crb_sckd;         // CRB[5]: SCKD
reg  [7:0] ssi_sr;               // [7]=RDF [6]=TDE [5]=ROE [4]=TUE [3]=RFS [2]=TFS
reg [23:0] ssi_tx;
reg [23:0] ssi_rx;
reg        ssi_wait_tx, ssi_wait_rx, ssi_tx_active;
reg        ssi_roe_seen, ssi_tue_seen;
reg [11:0] ssi_int_div;
reg  [4:0] ssi_int_bit, ssi_int_slot;
reg signed [15:0] ssi_stg_l;
reg               ssi_got_l;
reg        sci_scr12, sci_tmie, pend_sci_tmr;
reg [11:0] sci_cd;
reg        sci_scp, sci_ext;
reg [20:0] sci_cnt;
`ifdef VERILATOR
wire       per_pbc = per_valid[0] & per_ram[0][0];
`endif

// Host Interface (CPU + DSP double-buffered)
reg  [7:0] host_icr;             // [6:5]=HM1:0, [4:3]=HF1:0, [1]=TREQ, [0]=RREQ
reg  [7:0] host_cvr;             // [7]=HC, [4:0]=HV
reg  [7:0] host_ivr;
reg [23:0] host_tx;              // Host TXH/TXM/TXL staging
reg [23:0] dsp_hrx;              // DSP HRX receive latch
reg [23:0] dsp_htx;              // DSP HTX transmit staging
reg [23:0] host_rx;              // Host RXH/RXM/RXL latch
reg        isr_txde, hsr_hrdf;
reg        hsr_htde, isr_rxdf;

wire       isr_trdy  = isr_txde & ~hsr_hrdf;
wire       isr_dma   = (host_icr[6:5] != 2'b00);
wire       isr_hreq  = ((host_icr[1] & isr_txde) | (host_icr[0] & isr_rxdf));
wire [7:0] host_isr  = {isr_hreq, isr_dma, 1'b0, per_hcr[4:3], isr_trdy, isr_txde, isr_rxdf};
wire [7:0] dsp_hsr   = {isr_dma, 2'b00, host_icr[4:3], host_cvr[7], hsr_htde, hsr_hrdf};

// NeXT host interrupt routing (sysReg.c scr_check_dsp_interrupt)
wire dsp_hreq_intr = scr2_dsp_reset_n && !isr_dma && isr_hreq;
wire dsp_txdn_intr = scr2_dsp_reset_n && per_pcc1 && per_pcddr1 && !per_pcd1;
assign int_dsp_l3  = !scr2_dsp_int_en ? dsp_hreq_intr : 1'b0;
assign int_dsp_l4  =  scr2_dsp_int_en ? ((dsp_hreq_intr & bmap_hreq_en) |
                                         (dsp_txdn_intr & bmap_txdn_en)) : 1'b0;

//----------------------------------------------------------------------------
// CHANNEL_DSP DMA registers (0x020000D0, 0x020040D0..40DC, 0x020042D0)
//----------------------------------------------------------------------------
reg  [7:0] d_csr;                // [0]=ENABLE [1]=SUPDATE [3]=COMPLETE [4]=BUSEXC
reg        d_dev2m;              // last DMA CSR write bit 2 (DMA_DEV2M)
reg [31:0] d_next, d_limit, d_start, d_stop;
reg  [7:0] m_din_b;

assign m_din       = {4{m_din_b}};
assign int_dsp_dma = d_csr[3];
wire unused_dsp_sigs = addr[0];

//----------------------------------------------------------------------------
// CPU Bus Read Mux (Host Port + CHANNEL_DSP CSR / Pointers / Init)
//----------------------------------------------------------------------------
function automatic [7:0] host_reg_read;
	input [2:0] ha;
	case (ha)
		3'd0: host_reg_read = host_icr;
		3'd1: host_reg_read = host_cvr;
		3'd2: host_reg_read = host_isr;
		3'd3: host_reg_read = host_ivr;
		3'd4: host_reg_read = 8'h00;          // TRX0
		3'd5: host_reg_read = host_rx[23:16]; // RXH
		3'd6: host_reg_read = host_rx[15:8];  // RXM
		3'd7: host_reg_read = host_rx[7:0];   // RXL
	endcase
endfunction

wire [31:0] ptr_q = (addr[3:2] == 2'd0) ? d_next  :
                    (addr[3:2] == 2'd1) ? d_limit :
                    (addr[3:2] == 2'd2) ? d_start : d_stop;

assign rdata = sel_host ? {host_reg_read({addr[2:1], 1'b0}), host_reg_read({addr[2:1], 1'b1})} :
               sel_csr  ? (addr[1] ? 16'h0000 : {d_csr, 8'h00}) :
               sel_ptr  ? (addr[1] ? ptr_q[15:0] : ptr_q[31:16]) :
               sel_ini  ? (addr[1] ? d_next[15:0] : d_next[31:16]) : 16'h0000;

//----------------------------------------------------------------------------
// Pure Combinational Helpers: AGU, Condition Codes, Scaling/Limiting, Rounding
//----------------------------------------------------------------------------
function automatic [15:0] bitrev16;
	input [15:0] x;
	integer k;
	begin
		for (k = 0; k < 16; k = k + 1) bitrev16[k] = x[15 - k];
	end
endfunction

function automatic [15:0] agu_step;
	input [15:0] rn;
	input [15:0] delta;
	input [15:0] mn;
	reg [15:0] neg_d, lsb_d, bmask, lob, hib, abs_d, add_a, add_b, wrap_sum;
	reg signed [17:0] sum_s;
	reg        is_brev, wrap_hi, wrap_lo;
	integer k;
	begin
		neg_d   = 16'd0 - delta;
		is_brev = (mn == 16'h0000);
		lsb_d   = delta & neg_d;
		add_a   = is_brev ? bitrev16(rn)    : rn;
		add_b   = is_brev ? bitrev16(lsb_d) : delta;
		sum_s   = $signed({2'b00, add_a}) + $signed({{2{add_b[15] & ~is_brev}}, add_b});

		bmask = mn;
		for (k = 14; k >= 0; k = k - 1)
			bmask[k] = bmask[k] | bmask[k + 1];
		lob      = rn & ~bmask;
		hib      = lob | mn;
		abs_d    = delta[15] ? neg_d : delta;
		wrap_hi  = (sum_s > $signed({2'b00, hib}));
		wrap_lo  = (sum_s < $signed({2'b00, lob}));
		wrap_sum = sum_s[15:0] + (wrap_hi ? ~mn : mn) + {15'd0, ~wrap_hi};

		if (mn == 16'hFFFF)
			agu_step = sum_s[15:0];
		else if (is_brev)
			agu_step = bitrev16(sum_s[15:0]);
		else if (!mn[15]) begin
			if ((abs_d & bmask) == 16'd0 || (!wrap_hi && !wrap_lo))
				agu_step = sum_s[15:0];
			else
				agu_step = wrap_sum;
		end
		else
			agu_step = rn;
	end
endfunction

function automatic eval_cc;
	input  [3:0] cc;
	input [15:0] s;
	reg base;
	begin
		case (cc[2:0])
			3'd0: base = ~s[SR_C];                                    // CC / CS
			3'd1: base = ~(s[SR_N] ^ s[SR_V]);                        // GE / LT
			3'd2: base = ~s[SR_Z];                                    // NE / EQ
			3'd3: base = ~s[SR_N];                                    // PL / MI
			3'd4: base = ~(s[SR_Z] | (~s[SR_U] & ~s[SR_E]));          // NN / NR
			3'd5: base = ~s[SR_E];                                    // EC / ES
			3'd6: base = ~s[SR_L];                                    // LC / LS
			3'd7: base = ~(s[SR_Z] | (s[SR_N] ^ s[SR_V]));            // GT / LE
		endcase
		eval_cc = cc[3] ? ~base : base;
	end
endfunction

function automatic [24:0] accu_lim24;
	input  [7:0] r2;
	input [23:0] r1;
	input        r0_msb;
	input  [1:0] sc;
	reg [32:0] sh33;
	begin
		case (sc)
			2'b01:   sh33 = {{2{r2[7]}}, r2, r1[23:1]};
			2'b10:   sh33 = {r2, r1, r0_msb};
			default: sh33 = {r2[7], r2, r1};
		endcase
		if (sh33[32:23] == 10'h000 || sh33[32:23] == 10'h3FF)
			accu_lim24 = {1'b0, sh33[23:0]};
		else
			accu_lim24 = {1'b1, r2[7] ? 24'h800000 : 24'h7FFFFF};
	end
endfunction

function automatic [3:0] ccr_eunz;
	input  [7:0] r2;
	input [23:0] r1;
	input [23:0] r0;
	input  [1:0] sc;
	reg e_b, u_b, n_b, z_b;
	begin
		z_b = ({r2, r1, r0} == 56'd0);
		n_b = r2[7];
		case (sc)
			2'b00: begin
				e_b = ({r2, r1[23]} != 9'h000) && ({r2, r1[23]} != 9'h1FF);
				u_b = (r1[23:22] == 2'b00) || (r1[23:22] == 2'b11);
			end
			2'b01: begin
				e_b = (r2 != 8'h00) && (r2 != 8'hFF);
				u_b = ({r2[0], r1[23]} == 2'b00) || ({r2[0], r1[23]} == 2'b11);
			end
			2'b10: begin
				e_b = ({r2, r1[23:22]} != 10'h000) && ({r2, r1[23:22]} != 10'h3FF);
				u_b = (r1[22:21] == 2'b00) || (r1[22:21] == 2'b11);
			end
			default: begin
				e_b = 1'b0;
				u_b = 1'b0;
			end
		endcase
		ccr_eunz = {e_b, u_b, n_b, z_b};
	end
endfunction

function automatic [56:0] rnd56_fn;
	input [55:0] v;
	input  [1:0] sc;
	reg [33:0] rc_hi, s_hi;
	reg [55:0] s;
	reg        ovf, low22_z;
	begin
		rc_hi   = (sc == 2'b01) ? 34'd4 :
		          (sc == 2'b10) ? 34'd1 : 34'd2;
		s_hi    = v[55:22] + rc_hi;
		s       = {s_hi, v[21:0]};
		ovf     = (~v[55] & s[55]);
		low22_z = (v[21:0] == 22'd0);
		if (sc == 2'b01) begin
			if (low22_z && s[24:22] == 3'd0) s[25] = 1'b0;
			s[24:0] = 25'd0;
		end
		else if (sc == 2'b10) begin
			if (low22_z && !s[22]) s[23] = 1'b0;
			s[22:0] = 23'd0;
		end
		else begin
			if (low22_z && s[23:22] == 2'd0) s[24] = 1'b0;
			s[23:0] = 24'd0;
		end
		rnd56_fn = {ovf, s};
	end
endfunction

//----------------------------------------------------------------------------
// FSM States, Pipeline Registers, Hardware 24x24->56 Multiplier & Data ALU
//----------------------------------------------------------------------------
localparam [3:0]
	C_RESET  = 4'd0,
	C_FETCH  = 4'd1,
	C_DECODE = 4'd2,
	C_AGU2   = 4'd3,
	C_EXT    = 4'd4,
	C_MEM2   = 4'd5,
	C_EXEC   = 4'd6,
	C_WB2    = 4'd7,
	C_STK2   = 4'd8;

(* syn_encoding = "user" *) reg [3:0] cstate;

reg [23:0] ir;
reg [23:0] ext_word;
reg        inst_2w;
reg [15:0] ea1_addr, ea2_addr;
reg        ea1_is_imm, ea1_is_abs;
reg        rd_x_en, rd_y_en, rd_p_en, dual_ext_rd;
reg [23:0] x_ext_latch;
reg [15:0] wb2_addr;
reg [23:0] wb2_data;

// Registered inputs to Cyclone V 27x27 hardware DSP multiplier
reg signed [23:0] mul_a, mul_b;
wire signed [47:0] prod48 = mul_a * mul_b;
wire        [55:0] prod56 = {{7{prod48[47]}}, prod48, 1'b0};

// Live P-space read mux (valid in C_DECODE after C_FETCH, in C_EXT after C_DECODE,
// and in C_EXEC after P-data read)
function automatic [23:0] p_read_mux;
	input [15:0] a16;
	begin
		if (cur_mode == 2'd1)
			p_read_mux = p_rom_q;
		else if (a16 < 16'h0200)
			p_read_mux = p_ram_q;
		else
			p_read_mux = ext_mem_en ? ext_ram_q : 24'd0;
	end
endfunction

// Live X / Y peripheral + RAM + ROM + External SRAM read mux (valid in C_EXEC)
function automatic [23:0] periph_x_read;
	input  [5:0] pa;
	input [15:0] pram_val;
	begin
		if (!pa[5])
			periph_x_read = 24'd0;
		else case (pa[4:0])
			5'h09:   periph_x_read = {16'd0, dsp_hsr};
			5'h0B:   periph_x_read = dsp_hrx;
			5'h0E:   periph_x_read = {16'd0, ssi_sr};
			5'h0F:   periph_x_read = ssi_rx;
			5'h11:   periph_x_read = 24'h000003;
			default: periph_x_read = {8'd0, pram_val};
		endcase
	end
endfunction

function automatic [23:0] y_read_mux;
	input [15:0] a16;
	begin
		if (a16 >= 16'hFFC0)
			y_read_mux = 24'd0;
		else if (a16 < 16'h0100)
			y_read_mux = y_ram_q;
		else if (a16 < 16'h0200 && omr[2])
			y_read_mux = y_rom_q;
		else
			y_read_mux = ext_mem_en ? ext_ram_q : 24'd0;
	end
endfunction

function automatic is_ext_xy;
	input [15:0] a16;
	begin
		is_ext_xy = (a16 < 16'hFFC0) &&
		            ((a16 >= 16'h0200) || ((a16 >= 16'h0100) && !omr[2]));
	end
endfunction

//----------------------------------------------------------------------------
// Shared Accumulator Limiters, MLAB AGU Register Banks & Single Read Port
//----------------------------------------------------------------------------
wire [24:0] lim_a_w = accu_lim24(reg_a2, reg_a1, reg_a0[23], sr[11:10]);
wire [24:0] lim_b_w = accu_lim24(reg_b2, reg_b1, reg_b0[23], sr[11:10]);

wire [15:0] p_mux_a   = (cstate == C_EXEC) ? ea1_addr :
                        (cstate == C_EXT)  ? (pc + 16'd1) : pc;
wire [23:0] p_mux_q   = p_read_mux(p_mux_a);
wire [23:0] ir_w      = p_mux_q;
wire  [5:0] agu2_mode = {(ir[21:20] == 2'b00), ir[21:20], ~ir[10], ir[14:13]};

reg [5:0] rp1_sel;
always @(*) begin
	if (ir[23]) begin
		if (!ir[15])
			rp1_sel = (ir[19:18] == 2'd0) ? REG_X0 :
			          (ir[19:18] == 2'd1) ? REG_X1 :
			          (ir[19:18] == 2'd2) ? REG_A  : REG_B;
		else
			rp1_sel = (ir[17:16] == 2'd0) ? REG_Y0 :
			          (ir[17:16] == 2'd1) ? REG_Y1 :
			          (ir[17:16] == 2'd2) ? REG_A  : REG_B;
	end
	else if (ir[23:20] == 4'h1) begin
		case (ir[14] ? ir[17:16] : ir[19:18])
			2'd0: rp1_sel = ir[14] ? REG_Y0 : REG_X0;
			2'd1: rp1_sel = ir[14] ? REG_Y1 : REG_X1;
			2'd2: rp1_sel = REG_A;
			2'd3: rp1_sel = REG_B;
		endcase
	end
	else if (ir[23:20] == 4'h4 && !ir[18]) begin
		case ({ir[19], ir[17:16]})
			3'd0: rp1_sel = REG_A1;
			3'd1: rp1_sel = REG_B1;
			3'd2: rp1_sel = REG_X1;
			3'd3: rp1_sel = REG_Y1;
			3'd4, 3'd6: rp1_sel = REG_A;
			default:    rp1_sel = REG_B;
		endcase
	end
	else if (ir[23:22] == 2'b01)
		rp1_sel = {1'b0, ir[21:20], ir[18:16]};      // PM_5
	else if (ir[23:20] == 4'h2)
		rp1_sel = {1'b0, ir[17:13]};                 // PM_2_2
	else if (ir[23:17] == 7'b0000_100 && !ir[14])
		rp1_sel = ir[16] ? REG_B : REG_A;            // PM_0 store A/B
	else if (ir[23:17] == 7'b0000_010)
		rp1_sel = (!ir[16] && ir[15]) ? ir[13:8] : ir[5:0]; // MOVEC
	else if (ir[23:16] == 8'h07)
		rp1_sel = ir[5:0];                           // MOVEM
	else if (ir[23:20] == 4'h0 &&
	         (ir[19:17] == 3'b001 || (ir[19:14] == 6'b000_111 && ir[7:5] == 3'b000)))
		rp1_sel = {3'b010, ir[10:8]};                // Tcc / NORM Rn
	else
		rp1_sel = ir[13:8];                          // DO/REP reg, MOVEP_0, Bxxx/Jxxx reg
end

wire  [2:0] rnm_ridx     = (cstate == C_EXEC) ? rp1_sel[2:0] :
                           (cstate == C_AGU2) ? agu2_mode[2:0] : ir_w[10:8];
wire [15:0] r_mlab_raw   = r_mlab[{1'b0, rnm_ridx}];
wire [15:0] n_mlab_raw   = n_mlab[{1'b0, rnm_ridx}];
wire [15:0] m_mlab_raw   = m_mlab[{1'b0, rnm_ridx}];
wire [15:0] r_base_q     = (r_pwe && r_pwa == rnm_ridx) ? r_pwd :
                           (r_valid[rnm_ridx] ? r_mlab_raw : 16'h0000);
wire [15:0] n_base_q     = (n_pwe && n_pwa == rnm_ridx) ? n_pwd :
                           (n_valid[rnm_ridx] ? n_mlab_raw : 16'h0000);
wire [15:0] m_base_q     = (m_pwe && m_pwa == rnm_ridx) ? m_pwd :
                           (m_valid[rnm_ridx] ? m_mlab_raw : 16'hFFFF);
wire        exec_agu_hit = (cstate == C_EXEC) && agu_p_we && (agu_p_reg[2:0] == rnm_ridx);
wire [15:0] r_q          = (exec_agu_hit && agu_p_reg[5:3] == 3'b010) ? agu_p_val : r_base_q;
wire [15:0] n_q          = (exec_agu_hit && agu_p_reg[5:3] == 3'b011) ? agu_p_val : n_base_q;
wire [15:0] m_q          = (exec_agu_hit && agu_p_reg[5:3] == 3'b100) ? agu_p_val : m_base_q;

function automatic [23:0] read_reg24;
	input [5:0] rn;
	reg [23:0] g0;
	reg [15:0] g3;
	begin
		case (rn[3:0])
			4'h4: g0 = reg_x0;
			4'h5: g0 = reg_x1;
			4'h6: g0 = reg_y0;
			4'h7: g0 = reg_y1;
			4'h8: g0 = reg_a0;
			4'h9: g0 = reg_b0;
			4'hA: g0 = {16'd0, reg_a2};
			4'hB: g0 = {16'd0, reg_b2};
			4'hC: g0 = reg_a1;
			4'hD: g0 = reg_b1;
			4'hE: g0 = lim_a_w[23:0];
			4'hF: g0 = lim_b_w[23:0];
			default: g0 = 24'd0;
		endcase
		case (rn[2:0])
			3'd1: g3 = sr;
			3'd2: g3 = {8'd0, omr};
			3'd3: g3 = {10'd0, sp};
			3'd4: g3 = ssh;
			3'd5: g3 = ssl;
			3'd6: g3 = la;
			3'd7: g3 = lc;
			default: g3 = 16'd0;
		endcase
		case (rn[5:4])
			2'b00: read_reg24 = g0;
			2'b01: read_reg24 = {8'd0, (rn[3] ? n_q : r_q)};
			2'b10: read_reg24 = rn[3] ? 24'd0 : {8'd0, m_q};
			2'b11: read_reg24 = rn[3] ? {8'd0, g3} : 24'd0;
		endcase
	end
endfunction

(* keep = 1 *) wire [23:0] rp1_out = read_reg24(rp1_sel);
wire rp1_lim = ((rp1_sel == REG_A) && lim_a_w[24]) ||
               ((rp1_sel == REG_B) && lim_b_w[24]);

wire  [1:0] xy_mux_sel = (cstate == C_DECODE) ? ir_w[5:4] : ir[5:4];
wire [23:0] xy_reg_q   = (xy_mux_sel == 2'd0) ? reg_x0 :
                         (xy_mux_sel == 2'd1) ? reg_y0 :
                         (xy_mux_sel == 2'd2) ? reg_x1 : reg_y1;

//----------------------------------------------------------------------------
// Single Shared AGU Effective Address Calculation (1 agu_step total!)
//----------------------------------------------------------------------------
function automatic [32:0] calc_ea;
	input [5:0] mode6;
	reg [2:0] m;
	reg [15:0] rv, nv, mv, delta, stepped, ea_out, r_out;
	reg        wr_r;
	begin
		m       = mode6[5:3];
		rv      = r_q;
		nv      = n_q;
		mv      = m_q;
		delta   = (m == 3'd0) ? (16'd0 - nv) :
		          (m == 3'd1 || m == 3'd5) ? nv :
		          (m == 3'd3) ? 16'h0001 : 16'hFFFF;
		stepped = agu_step(rv, delta, mv);
		wr_r    = (m <= 3'd3) || (m == 3'd7);
		r_out   = wr_r ? stepped : rv;
		ea_out  = (m == 3'd6) ? 16'd0 :
		          (m == 3'd5 || m == 3'd7) ? stepped : rv;
		calc_ea = {wr_r, r_out, ea_out};
	end
endfunction

//----------------------------------------------------------------------------
// Unified 56-bit Data ALU (1 shared 57-bit adder, 1 rnd56_fn, 1 ccr_eunz)
// spec_mode: 2'd0 = parallel op[7:0], 2'd1 = DIV, 2'd2 = NORM
//----------------------------------------------------------------------------
function automatic [73:0] exec_alu;
	input  [1:0] spec_mode;
	input  [7:0] op;
	input [55:0] acc_a, acc_b;
	input [23:0] s24, x0_v, y0_v;
	input [55:0] mac_p;
	input [15:0] sr_in;
	reg          dst_b, wr_d, is_sub, eff_sub, cin, abs_a_en, abs_b_en, use_xy_lo;
	reg          use_add, do_rnd, do_eunz, upd_v, upd_c, v_pre, b_sign;
	reg    [1:0] opa_sel, opb_sel, res_sel;
	reg   [55:0] d_in, o_in, s24_xy_56, op_a, op_b, a_eff, b_xor, res;
	reg   [56:0] sum57, rnd_res;
	reg   [23:0] log24;
	reg   [15:0] sr_o;
	reg          c_b, v_b, n_e, n_euz;
	reg    [3:0] eunz;
	begin
		dst_b     = op[3];
		d_in      = dst_b ? acc_b : acc_a;
		o_in      = dst_b ? acc_a : acc_b;
		sr_o      = sr_in;
		wr_d      = 1'b0;
		is_sub    = 1'b0;
		cin       = 1'b0;
		abs_a_en  = 1'b0;
		abs_b_en  = 1'b0;
		use_xy_lo = 1'b0;
		use_add   = 1'b0;
		do_rnd    = 1'b0;
		do_eunz   = 1'b0;
		upd_v     = 1'b0;
		upd_c     = 1'b0;
		v_pre     = 1'b0;
		c_b       = sr_in[SR_C];
		v_b       = 1'b0;
		opa_sel   = 2'd0;
		opb_sel   = 2'd0;
		res_sel   = 2'd0;
		log24     = 24'd0;

		if (spec_mode == 2'd1) begin
			// DIV S, D
			wr_d    = 1'b1;
			opa_sel = 2'd1;
			opb_sel = 2'd1;
			is_sub  = ~(d_in[55] ^ s24[23]);
			use_add = 1'b1;
			v_pre   = d_in[55] ^ d_in[54];
		end
		else if (spec_mode == 2'd2) begin
			// NORM Rn, D
			wr_d  = 1'b1;
			n_e   = sr_in[SR_E];
			n_euz = (~sr_in[SR_E]) & sr_in[SR_U] & (~sr_in[SR_Z]);
			if (n_euz) begin
				opa_sel = 2'd1;
				v_b     = d_in[55] ^ d_in[54];
				c_b     = d_in[55];
			end
			else if (n_e) begin
				opa_sel = 2'd2;
				c_b     = d_in[0];
			end
			else c_b = 1'b0;
			do_eunz = 1'b1;
			upd_v   = 1'b1;
			upd_c   = 1'b1;
		end
		else if (op[7]) begin
			// MPY / MPYR / MAC / MACR
			wr_d    = 1'b1;
			is_sub  = op[2];
			opa_sel = op[1] ? 2'd0 : 2'd3;
			opb_sel = 2'd0;
			use_add = 1'b1;
			do_rnd  = op[0];
			do_eunz = 1'b1;
			upd_v   = 1'b1;
		end
		else if (op[6]) begin
			case (op[2:0])
				3'd0, 3'd4, 3'd5, 3'd7: begin // ADD, SUB, CMP, CMPM
					wr_d     = ~op[0];
					is_sub   = op[2];
					abs_a_en = (op[2:0] == 3'd7);
					abs_b_en = (op[2:0] == 3'd7);
					opb_sel  = 2'd1;
					use_add  = 1'b1;
					do_eunz  = 1'b1;
					upd_v    = 1'b1;
					upd_c    = 1'b1;
				end
				3'd1: begin // TFR S,D
					wr_d    = 1'b1;
					opb_sel = 2'd1;
					res_sel = 2'd2;
				end
				default: begin // OR, EOR, AND
					wr_d  = 1'b1;
					log24 = (op[2:0] == 3'd2) ? (d_in[47:24] | s24) :
					        (op[2:0] == 3'd3) ? (d_in[47:24] ^ s24) :
					                            (d_in[47:24] & s24);
					res_sel    = 2'd3;
					sr_o[SR_N] = log24[23];
					sr_o[SR_Z] = (log24 == 24'd0);
					sr_o[SR_V] = 1'b0;
				end
			endcase
		end
		else begin
			case ({op[5:4], op[2:0]})
				5'b00_000: ; // MOVE
				5'b00_001: begin wr_d = 1'b1; opb_sel = 2'd2; res_sel = 2'd2; end // TFR
				5'b00_011: begin do_eunz = 1'b1; upd_v = 1'b1; end // TST
				5'b01_001: begin wr_d = 1'b1; do_rnd = 1'b1; do_eunz = 1'b1; upd_v = 1'b1; end // RND
				5'b01_011: begin // CLR
					wr_d = 1'b1; opa_sel = 2'd3;
					sr_o[SR_E] = 1'b0; sr_o[SR_U] = 1'b1;
					sr_o[SR_N] = 1'b0; sr_o[SR_Z] = 1'b1; sr_o[SR_V] = 1'b0;
				end
				5'b01_111: begin // NOT
					wr_d = 1'b1; log24 = ~d_in[47:24]; res_sel = 2'd3;
					sr_o[SR_N] = log24[23]; sr_o[SR_Z] = (log24 == 24'd0); sr_o[SR_V] = 1'b0;
				end
				5'b10_010: begin // ASR
					wr_d = 1'b1; opa_sel = 2'd2;
					c_b = d_in[0]; do_eunz = 1'b1; upd_v = 1'b1; upd_c = 1'b1;
				end
				5'b11_010: begin // ASL
					wr_d = 1'b1; opa_sel = 2'd1;
					c_b = d_in[55]; v_b = d_in[55] ^ d_in[54];
					do_eunz = 1'b1; upd_v = 1'b1; upd_c = 1'b1;
				end
				5'b10_011, 5'b11_011, 5'b10_111, 5'b11_111: begin // LSR, LSL, ROR, ROL
					wr_d = 1'b1;
					case ({op[4], op[2]})
						2'b00: begin log24 = {1'b0, d_in[47:25]};         c_b = d_in[24]; end // LSR
						2'b10: begin log24 = {d_in[46:24], 1'b0};         c_b = d_in[47]; end // LSL
						2'b01: begin log24 = {sr_in[SR_C], d_in[47:25]};  c_b = d_in[24]; end // ROR
						2'b11: begin log24 = {d_in[46:24], sr_in[SR_C]};  c_b = d_in[47]; end // ROL
					endcase
					res_sel    = 2'd3;
					sr_o[SR_C] = c_b;
					sr_o[SR_N] = ({op[4], op[2]} == 2'b00) ? 1'b0 : log24[23];
					sr_o[SR_Z] = (log24 == 24'd0);
					sr_o[SR_V] = 1'b0;
				end
				5'b10_110, 5'b11_110: begin // ABS / NEG
					wr_d    = 1'b1;
					v_pre   = (d_in == 56'h80_000000_000000);
					use_add = op[4] || d_in[55]; // NEG always subtracts; ABS only when d_in < 0
					opa_sel = use_add ? 2'd3 : 2'd0;
					opb_sel = 2'd3;
					is_sub  = 1'b1;
					do_eunz = 1'b1;
					upd_v   = 1'b1;
					upd_c   = op[4];             // NEG updates C; ABS preserves C
				end
				5'b00_010, 5'b00_110, 5'b01_010, 5'b01_110,
				5'b00_101, 5'b00_111, 5'b01_000, 5'b01_100,
				5'b10_000, 5'b10_001, 5'b10_100, 5'b10_101,
				5'b11_000, 5'b11_001, 5'b11_100, 5'b11_101: begin
					wr_d      = !(!op[5] && !op[4] && op[0]);
					is_sub    = op[2];
					cin       = (op[5] && op[0]) ? sr_in[SR_C] : 1'b0;
					abs_a_en  = ({op[5:4], op[2:0]} == 5'b00_111);
					abs_b_en  = ({op[5:4], op[2:0]} == 5'b00_111);
					use_xy_lo = op[5];
					if (!op[5] && op[1]) begin
						opa_sel = op[4] ? 2'd1 : 2'd2;
						v_pre   = op[4] ? (d_in[55] ^ d_in[54]) : 1'b0;
					end
					opb_sel = op[5] ? 2'd1 : 2'd2;
					use_add = 1'b1;
					do_eunz = 1'b1;
					upd_v   = 1'b1;
					upd_c   = 1'b1;
				end
				default: ;
			endcase
		end

		if (use_add) res_sel = 2'd1;

		s24_xy_56 = {{8{s24[23]}}, s24, use_xy_lo ? (op[4] ? y0_v : x0_v) : 24'd0};
		case (opa_sel)
			2'd0: op_a = d_in;
			2'd1: op_a = {d_in[54:0], (spec_mode == 2'd1) ? sr_in[SR_C] : 1'b0};
			2'd2: op_a = {d_in[55], d_in[55:1]};
			2'd3: op_a = 56'd0;
		endcase
		case (opb_sel)
			2'd0: op_b = mac_p;
			2'd1: op_b = s24_xy_56;
			2'd2: op_b = o_in;
			2'd3: op_b = d_in;
		endcase

		// Stage 2: Single shared 57-bit adder/subtractor (CMPM |b| folded via eff_sub)
		a_eff   = (abs_a_en && op_a[55]) ? (56'd0 - op_a) : op_a;
		eff_sub = is_sub ^ (abs_b_en & op_b[55]);
		b_sign  = (abs_b_en && op_b[55]) ? (op_b == 56'h80_000000_000000) : op_b[55];
		b_xor   = eff_sub ? ~op_b : op_b;
		sum57   = {1'b0, a_eff} + {1'b0, b_xor} + {56'd0, (eff_sub ? ~cin : cin)};

		case (res_sel)
			2'd0: res = op_a;
			2'd1: res = sum57[55:0];
			2'd2: res = op_b;
			2'd3: res = {d_in[55:48], log24, d_in[23:0]};
		endcase

		if (use_add) begin
			c_b = is_sub ? ~sum57[56] : sum57[56];
			if (spec_mode == 2'd1) begin
				v_b = v_pre;
			end
			else if (op[7] && !op[1]) begin
				v_b = 1'b0; // MPY / MPYR
			end
			else if (!op[7] && !op[6] && ({op[5:4], op[2:0]} == 5'b10_110 || {op[5:4], op[2:0]} == 5'b11_110)) begin
				v_b = v_pre; // ABS / NEG
			end
			else begin
				v_b = v_pre | (is_sub ? ((a_eff[55] ^ b_sign) & (a_eff[55] ^ res[55]))
				                      : ((~(a_eff[55] ^ b_sign)) & (a_eff[55] ^ res[55])));
			end
		end
		else v_b = v_b | v_pre;

		// Stage 3: Single shared convergent rounder
		rnd_res = rnd56_fn(res, sr_in[11:10]);
		if (do_rnd) begin
			res = rnd_res[55:0];
			v_b = v_b | rnd_res[56];
		end

		// Stage 4: Single shared E/U/N/Z flag generator
		eunz = ccr_eunz(res[55:48], res[47:24], res[23:0], sr_in[11:10]);
		if (spec_mode == 2'd1) begin
			sr_o[SR_C] = ~res[55];
			sr_o[SR_V] = v_b;
			sr_o[SR_L] = sr_in[SR_L] | v_b;
		end
		else begin
			if (do_eunz) begin
				sr_o[SR_E] = eunz[3]; sr_o[SR_U] = eunz[2];
				sr_o[SR_N] = eunz[1]; sr_o[SR_Z] = eunz[0];
			end
			if (upd_v) begin
				sr_o[SR_V] = v_b;
				sr_o[SR_L] = sr_in[SR_L] | v_b;
			end
			if (upd_c) sr_o[SR_C] = c_b;
		end

		exec_alu = {wr_d, dst_b, res, sr_o};
	end
endfunction

//----------------------------------------------------------------------------
// Interrupt Priority Encoder
//----------------------------------------------------------------------------
reg        irq_valid;
reg [15:0] irq_vec;
reg  [1:0] irq_ipl;
reg  [3:0] irq_clr_id; // 1=illegal, 2=stk, 3=trace, 4=swi, 5=irqa, 6=irqb, 7=hcmd

always @(*) begin : irq_arb
	reg [1:0] ipl_b, ipl_hi, ipl_ssi, ipl_sci, lvl;
	reg       m_irqb, m_hcmd, m_hrx, m_htx, m_srx, m_stx, m_scitx, m_scitmr;
	integer   lv;
	irq_valid  = 1'b0;
	irq_vec    = 16'd0;
	irq_ipl    = 2'd0;
	irq_clr_id = 4'd0;

	ipl_b   = ipr_b;
	ipl_hi  = ipr_hi;
	ipl_ssi = ipr_ssi;
	ipl_sci = ipr_sci;

	// Level 3 non-maskable exceptions first
	if (pend_illegal) begin
		irq_valid = 1'b1; irq_vec = 16'h003E; irq_ipl = 2'd3; irq_clr_id = 4'd1;
	end
	else if (pend_stk_err) begin
		irq_valid = 1'b1; irq_vec = 16'h0002; irq_ipl = 2'd3; irq_clr_id = 4'd2;
	end
	else if (pend_trace) begin
		irq_valid = 1'b1; irq_vec = 16'h0004; irq_ipl = 2'd3; irq_clr_id = 4'd3;
	end
	else if (pend_swi) begin
		irq_valid = 1'b1; irq_vec = 16'h0006; irq_ipl = 2'd3; irq_clr_id = 4'd4;
	end
	else begin
		for (lv = 3; lv >= 1; lv = lv - 1) begin
			lvl = lv[1:0];
			if (!irq_valid && (lvl > sr[9:8])) begin
				m_irqb  = (ipl_b   == lvl) && pend_irqb;
				m_hcmd  = (ipl_hi  == lvl) && host_cvr[7] && per_hcr[2];
				m_hrx   = (ipl_hi  == lvl) && hsr_hrdf    && per_hcr[0];
				m_htx   = (ipl_hi  == lvl) && hsr_htde    && per_hcr[1];
				m_srx   = (ipl_ssi == lvl) && ssi_sr[7]   && ssi_crb_hi[4];
				m_stx    = (ipl_ssi == lvl) && ssi_sr[6]   && ssi_crb_hi[3];
				m_scitx  = (ipl_sci == lvl) && sci_scr12;
				m_scitmr = (ipl_sci == lvl) && sci_tmie && pend_sci_tmr;
				if (m_irqb) begin
					irq_valid = 1'b1; irq_vec = 16'h000A; irq_ipl = lvl; irq_clr_id = 4'd6;
				end
				else if (m_hcmd) begin
					irq_valid = 1'b1; irq_vec = {10'd0, host_cvr[4:0], 1'b0}; irq_ipl = lvl; irq_clr_id = 4'd7;
				end
				else if (m_hrx) begin
					irq_valid = 1'b1; irq_vec = 16'h0020; irq_ipl = lvl;
				end
				else if (m_htx) begin
					irq_valid = 1'b1; irq_vec = 16'h0022; irq_ipl = lvl;
				end
				else if (m_srx) begin
					irq_valid = 1'b1; irq_vec = ssi_sr[5] ? 16'h000E : 16'h000C; irq_ipl = lvl;
				end
				else if (m_stx) begin
					irq_valid = 1'b1; irq_vec = ssi_sr[4] ? 16'h0012 : 16'h0010; irq_ipl = lvl;
				end
				else if (m_scitx) begin
					irq_valid = 1'b1; irq_vec = 16'h0018; irq_ipl = lvl;
				end
				else if (m_scitmr) begin
					irq_valid = 1'b1; irq_vec = 16'h001C; irq_ipl = lvl; irq_clr_id = 4'd8;
				end
			end
		end
	end
end

//----------------------------------------------------------------------------
// Illegal Opcode Classifier (Motorola DSP56001 / Hatari opcodes8h + ALU table)
//----------------------------------------------------------------------------
function automatic is_illegal_op;
	input [23:0] inst;
	reg is_par, alu_und, ok;
	begin
		is_par  = (inst[23:20] != 4'h0) || (inst[19:17] == 3'b100 && !inst[14]);
		alu_und = (inst[7:0] == 8'h04) || (inst[7:0] == 8'h08) ||
		          (inst[7:0] == 8'h0C) || (inst[7:0] == 8'h15) || (inst[7:0] == 8'h1D);
		if (is_par) begin
			is_illegal_op = alu_und;
		end
		else begin
			ok = 1'b0;
			case (inst[19:17])
				3'b000: begin
					if (inst[16:14] == 3'b000 && (inst[7:5] == 3'b000 || inst[7:5] == 3'b100)) begin
						case (inst)
							24'h000000, 24'h000004, 24'h000006, 24'h00000C,
							24'h000084, 24'h000086, 24'h000087, 24'h00008C: ok = 1'b1;
							default: ok = 1'b0;
						endcase
					end
					else if (!inst[16] && (inst[7:5] == 3'b101 || inst[7:5] == 3'b111))
						ok = 1'b1;
					else if (inst[16:14] == 3'b110 && inst[7:6] == 2'b01)
						ok = 1'b1;
					else if (inst[16:14] == 3'b111 && inst[7:5] == 3'b000)
						ok = 1'b1;
				end
				3'b001: ok = !inst[7];
				3'b010: begin
					if (!inst[16]) begin
						if (inst[15:14] == 2'b01 && inst[7:5] == 3'b000) ok = 1'b1;
						else if (inst[14] && inst[7:5] == 3'b101)        ok = 1'b1;
					end
					else begin
						if (inst[7:5] == 3'b101)      ok = 1'b1;
						else if (!inst[7] && inst[5]) ok = 1'b1;
					end
				end
				3'b011: begin
					if (!inst[16]) begin
						if (inst[7:6] == 2'b10)                              ok = 1'b1;
						else if (!inst[7] && !inst[15])                      ok = 1'b1;
						else if (inst[7:6] == 2'b00 && inst[15:14] == 2'b11) ok = 1'b1;
					end
					else begin
						if (!inst[14] && inst[7:6] == 2'b00)     ok = 1'b1;
						else if (inst[14] && inst[7:6] == 2'b10) ok = 1'b1;
					end
				end
				3'b100: ok = 1'b1; // inst[14] == 1 (MOVEP_0/1/23)
				3'b101: ok = (inst[15:14] != 2'b11) || (inst[7:6] != 2'b11);
				3'b110: ok = (inst[15:14] == 2'b00);
				3'b111: ok = 1'b1;
			endcase
			is_illegal_op = !ok;
		end
	end
endfunction

//----------------------------------------------------------------------------
// Combinational Instruction Pre-Decoder (active in C_DECODE on fetched ir_w)
//----------------------------------------------------------------------------
wire       dec_illegal = is_illegal_op(ir_w);
reg        dec_use_ea1, dec_ea1_nowb;
reg  [5:0] dec_ea1_mode;
reg        dec_need_ext, dec_ea1_imm, dec_ea1_abs;
reg        dec_rd_x, dec_rd_y, dec_rd_p;
reg [15:0] dec_addr;
reg [15:0] dec_ea1_rnew;
reg        dec_ea1_rwr;
reg [15:0] dec_ea1_eff;

always @(*) begin : pre_decode
	reg [32:0] c1;
	reg        is_pm4x, is_do_rep, is_b_j;

	dec_use_ea1  = 1'b0;
	dec_ea1_nowb = 1'b0;
	dec_ea1_mode = ir_w[13:8];
	dec_need_ext = 1'b0;
	dec_rd_x     = 1'b0;
	dec_rd_y     = 1'b0;
	dec_rd_p     = 1'b0;
	is_pm4x      = (ir_w[23:20] == 4'h4) && !ir_w[18];
	is_do_rep    = (ir_w[23:16] == 8'h06);
	is_b_j       = (ir_w[23:17] == 7'b0000_101);

	if (ir_w[23]) begin
		// PM_8: X address in C_DECODE, Y address in C_AGU2
		dec_use_ea1  = 1'b1;
		dec_ea1_mode = {(ir_w[12:11] == 2'b00), ir_w[12:8]};
	end
	else case (ir_w[23:20])
		4'h1: begin // PM_1
			dec_use_ea1  = 1'b1;
			dec_ea1_mode = ir_w[13:8];
		end
		4'h2: begin // PM_2 R-update
			if ((ir_w & 24'hFFE000) == 24'h204000) begin
				dec_use_ea1  = 1'b1;
				dec_ea1_mode = {1'b0, ir_w[12:8]};
			end
		end
		4'h4, 4'h5, 4'h6, 4'h7: begin // PM_4x / PM_5
			if (ir_w[14]) begin
				dec_use_ea1  = 1'b1;
				dec_ea1_mode = ir_w[13:8];
			end
		end
		4'h0: begin
			case (ir_w[19:17])
				3'b010: begin
					if (ir_w[16:14] == 3'b001 && ir_w[7:5] == 3'b000) begin // LUA
						dec_use_ea1  = 1'b1;
						dec_ea1_nowb = 1'b1;
						dec_ea1_mode = {1'b0, ir_w[12:8]};
					end
					else if (ir_w[16] && ir_w[14] && !ir_w[7] && ir_w[5]) begin // MOVEC ea
						dec_use_ea1  = 1'b1;
						dec_ea1_mode = ir_w[13:8];
					end
				end
				3'b011: begin
					if (!ir_w[16] && !ir_w[7] && ir_w[15:14] == 2'b01) begin // DO/REP ea
						dec_use_ea1  = 1'b1;
						dec_ea1_mode = ir_w[13:8];
					end
					else if (ir_w[16] && ir_w[14] && ir_w[7:6] == 2'b10) begin // MOVEM ea
						dec_use_ea1  = 1'b1;
						dec_ea1_mode = ir_w[13:8];
					end
				end
				3'b100: begin
					if (!ir_w[14]) begin // PM_0
						dec_use_ea1  = 1'b1;
						dec_ea1_mode = ir_w[13:8];
					end
					else if (ir_w[7:6] == 2'b01 || ir_w[7]) begin // MOVEP_1 / MOVEP_23
						dec_use_ea1  = 1'b1;
						dec_ea1_mode = ir_w[13:8];
					end
				end
				3'b101: begin
					if (ir_w[15:14] == 2'b01) begin // Bxxx / Jxxx / JSxxx ea
						dec_use_ea1  = 1'b1;
						dec_ea1_mode = ir_w[13:8];
					end
					else if (ir_w[15:14] == 2'b11 && ir_w[7:6] == 2'b10 && !ir_w[6]) begin
						// handled below
					end
					if (ir_w[15:14] == 2'b11 && (ir_w[7:5] == 3'b100 || ir_w[7:5] == 3'b101)) begin
						dec_use_ea1  = 1'b1;
						dec_ea1_mode = ir_w[13:8];
					end
				end
				default: ;
			endcase
		end
		default: ;
	endcase

	c1 = calc_ea((cstate == C_AGU2) ? agu2_mode : dec_ea1_mode);
	dec_ea1_rwr  = ((cstate == C_AGU2) || (dec_use_ea1 && !dec_ea1_nowb)) && c1[32];
	dec_ea1_rnew = c1[31:16];
	dec_ea1_eff  = c1[15:0];

	dec_ea1_imm  = dec_use_ea1 && (dec_ea1_mode[5:3] == 3'd6) && (dec_ea1_mode[2:0] != 3'd0);
	dec_ea1_abs  = dec_use_ea1 && (dec_ea1_mode == 6'b110_000);
	dec_need_ext = (dec_use_ea1 && (dec_ea1_mode[5:3] == 3'd6)) ||
	               (is_do_rep && !ir_w[5]) ||
	               (is_b_j && ((ir_w[15:14] != 2'b11 && ir_w[7]) ||
	                           (ir_w[15:14] == 2'b11 && ir_w[7:6] == 2'b00)));

	dec_addr = dec_use_ea1 ? dec_ea1_eff : {10'd0, ir_w[13:8]};

	// Memory read classification
	if (ir_w[23]) begin
		dec_rd_x = ir_w[15];
		dec_rd_y = ir_w[22];
	end
	else if (ir_w[23:20] == 4'h1) begin
		if (ir_w[15] && !dec_ea1_imm) begin
			dec_rd_x = !ir_w[14];
			dec_rd_y =  ir_w[14];
		end
	end
	else if (is_pm4x) begin
		if (ir_w[15]) begin dec_rd_x = 1'b1; dec_rd_y = 1'b1; end
	end
	else if (ir_w[23:22] == 2'b01) begin // PM_5
		if (ir_w[15] && !dec_ea1_imm) begin
			dec_rd_x = !ir_w[19];
			dec_rd_y =  ir_w[19];
		end
	end
	else if (ir_w[23:20] == 4'h0) begin
		case (ir_w[19:17])
			3'b010: if (ir_w[16] && !ir_w[7] && ir_w[5] && ir_w[15] && !dec_ea1_imm) begin
				dec_rd_x = !ir_w[6];
				dec_rd_y =  ir_w[6];
			end
			3'b011: begin
				if (!ir_w[16] && !ir_w[7] && ir_w[15:14] != 2'b11) begin // DO/REP aa,ea
					dec_rd_x = !ir_w[6];
					dec_rd_y =  ir_w[6];
				end
				else if (ir_w[16] && ir_w[15]) begin // MOVEM P->reg
					dec_rd_p = 1'b1;
				end
			end
			3'b100: if (ir_w[14]) begin
				if (ir_w[7:6] == 2'b01 && ir_w[15]) dec_rd_p = 1'b1; // MOVEP_1 P:ea -> pp
				else if (ir_w[7] && ir_w[15] && !dec_ea1_imm) begin  // MOVEP_23 X/Y:ea -> pp
					dec_rd_x = !ir_w[6];
					dec_rd_y =  ir_w[6];
				end
			end
			3'b101: if (ir_w[15:14] == 2'b00 || ir_w[15:14] == 2'b01) begin
				dec_rd_x = !ir_w[6];
				dec_rd_y =  ir_w[6];
			end
			default: ;
		endcase
	end

	if (dec_illegal) begin
		dec_use_ea1  = 1'b0;
		dec_ea1_rwr  = 1'b0;
		dec_ea1_imm  = 1'b0;
		dec_ea1_abs  = 1'b0;
		dec_need_ext = 1'b0;
		dec_rd_x     = 1'b0;
		dec_rd_y     = 1'b0;
		dec_rd_p     = 1'b0;
	end
end

//----------------------------------------------------------------------------
// M10K Address & Write Muxes (single shared write bus across P/X/Y/Ext RAMs)
//----------------------------------------------------------------------------
reg        wr_p_en, wr_x_en, wr_y_en, wr_wb2_en, wr_use_mv;
reg [15:0] exec_waddr, wb2_y_addr;
reg [23:0] wb2_y_data;
wire [23:0] exec_wdata;

wire [15:0] wr_addr = (cstate == C_WB2) ? wb2_addr : exec_waddr;
wire [23:0] wr_data = (cstate == C_WB2) ? wb2_data : exec_wdata;

wire [23:0] ext_w       = p_mux_q;
wire [15:0] ext_rw_addr = ea1_is_abs ? ext_w[15:0] : ea1_addr;

assign p_ram_we    = (cstate == C_EXEC) && wr_p_en && (exec_waddr < 16'h0200);
assign p_ram_wdata = wr_data;
assign p_ram_addr  = (cstate == C_FETCH)  ? pc[8:0] :
                     (cstate == C_DECODE) ? (dec_need_ext ? (pc[8:0] + 9'd1) : dec_addr[8:0]) :
                     (cstate == C_EXT)    ? ext_rw_addr[8:0] :
                                            wr_addr[8:0];

assign x_ram_we    = (cstate == C_EXEC) && wr_x_en && (exec_waddr < 16'h0100);
assign x_ram_wdata = wr_data;
assign x_ram_addr  = (cstate == C_DECODE) ? dec_addr[7:0] :
                     (cstate == C_EXT)    ? ext_rw_addr[7:0] :
                     (cstate == C_AGU2 || cstate == C_MEM2) ? ea1_addr[7:0] :
                                            wr_addr[7:0];

assign y_ram_we    = (((cstate == C_EXEC) && wr_y_en) || (cstate == C_WB2)) && (wr_addr < 16'h0100);
assign y_ram_wdata = wr_data;
assign y_ram_addr  = (cstate == C_DECODE) ? dec_addr[7:0]    :
                     (cstate == C_AGU2)   ? dec_ea1_eff[7:0] :
                     (cstate == C_EXT)    ? ext_rw_addr[7:0] :
                     (cstate == C_MEM2)   ? ea1_addr[7:0]    :
                                            wr_addr[7:0];

wire wr_p_is_ext = wr_p_en && (exec_waddr >= 16'h0200);
wire wr_x_is_ext = wr_x_en && is_ext_xy(exec_waddr);
wire wr_y_is_ext = wr_y_en && is_ext_xy(exec_waddr);

assign ext_ram_we = ext_mem_en && (
	((cstate == C_EXEC) && (wr_p_is_ext || wr_x_is_ext || wr_y_is_ext)) ||
	((cstate == C_WB2)  && is_ext_xy(wb2_addr))
);
assign ext_ram_wdata = wr_data;

reg [1:0]  ext_sp_sel;
reg [15:0] ext_a_sel;
always @(*) begin
	ext_sp_sel = SPACE_Y;
	ext_a_sel  = exec_waddr;
	if (cstate == C_FETCH) begin
		ext_sp_sel = SPACE_P;
		ext_a_sel  = pc;
	end
	else if (cstate == C_DECODE) begin
		if (dec_need_ext) begin
			ext_sp_sel = SPACE_P;
			ext_a_sel  = pc + 16'd1;
		end
		else begin
			ext_a_sel  = dec_addr;
			ext_sp_sel = dec_rd_p ? SPACE_P :
			             (dec_rd_x && is_ext_xy(dec_addr)) ? SPACE_X : SPACE_Y;
		end
	end
	else if (cstate == C_EXT) begin
		ext_a_sel  = ext_rw_addr;
		ext_sp_sel = rd_p_en ? SPACE_P :
		             (rd_x_en && is_ext_xy(ext_rw_addr)) ? SPACE_X : SPACE_Y;
	end
	else if (cstate == C_AGU2)
		ext_a_sel = dec_ea1_eff;
	else if (cstate == C_MEM2)
		ext_a_sel = ea1_addr;
	else if (cstate == C_WB2)
		ext_a_sel = wb2_addr;
	else begin
		ext_sp_sel = wr_p_is_ext ? SPACE_P : (wr_x_is_ext ? SPACE_X : SPACE_Y);
	end
end
assign ext_ram_addr = ext_map(ext_sp_sel, ext_a_sel, dsp_ram96);

//----------------------------------------------------------------------------
// DMA & SSI State Declarations
//----------------------------------------------------------------------------
localparam [2:0]
	DM_IDLE    = 3'd0,
	DM_M2D_RD  = 3'd1,
	DM_M2D_ACK = 3'd2,
	DM_D2M_WR  = 3'd3,
	DM_D2M_ACK = 3'd4;

(* syn_encoding = "user" *) reg [2:0] dmst;
reg  [2:0] dma_hreg;

// 44.1 kHz external NCO & CRA internal SSI serial clock / frame sync
function automatic [23:0] ssi_rev24;
	input [23:0] v;
	integer k;
	begin
		for (k = 0; k < 24; k = k + 1) ssi_rev24[23 - k] = v[k];
	end
endfunction

function automatic [23:0] ssi_wl_mask;
	input [23:0] v;
	input  [1:0] w;
	begin
		case (w)
			2'd0:    ssi_wl_mask = {v[23:16], 16'd0};
			2'd1:    ssi_wl_mask = {v[23:12], 12'd0};
			2'd2:    ssi_wl_mask = {v[23:8],   8'd0};
			default: ssi_wl_mask = v;
		endcase
	end
endfunction

wire        ssi_cra_psr   = ssi_cra[15];
wire  [1:0] ssi_cra_wl    = ssi_cra[14:13];
wire  [4:0] ssi_cra_dc    = ssi_cra[12:8];
wire  [7:0] ssi_cra_pm    = ssi_cra[7:0];
wire        ssi_crb_mode  = ssi_crb_hi[0];
wire        ssi_crb_te    = ssi_crb_hi[1];
wire        ssi_crb_re    = ssi_crb_hi[2];
wire        ssi_act       = ssi_crb_te | ssi_crb_re;

localparam [25:0] SSI_SLOT_W = 26'd88200;
localparam [25:0] SSI_CLK_W  = CLK_REAL_HZ;
reg [25:0] ssi_acc;
reg        ssi_lr;
wire [25:0] ssi_acc_nx    = ssi_acc + SSI_SLOT_W;
wire        ssi_tick      = (ssi_acc_nx >= SSI_CLK_W);
wire        ssi_ext_stb   = ssi_tick && (ssi_crb_mode || !ssi_lr);
wire        ssi_ext_frame = !ssi_lr;

wire [11:0] ssi_div_top   = ssi_cra_psr ? {ssi_cra_pm, 4'b1111} : {3'b000, ssi_cra_pm, 1'b1};
wire  [4:0] ssi_wl_top    = (ssi_cra_wl == 2'd0) ? 5'd7  :
                            (ssi_cra_wl == 2'd1) ? 5'd11 :
                            (ssi_cra_wl == 2'd2) ? 5'd15 : 5'd23;
wire        ssi_sck_tick  = (ssi_int_div == 12'd0);
wire        ssi_word_tick = ssi_sck_tick && (ssi_int_bit == 5'd0);
wire        ssi_int_stb   = ssi_word_tick && (ssi_crb_mode || (ssi_int_slot == 5'd0));
wire        ssi_int_frame = (ssi_int_slot == 5'd0);

wire        ssi_slot_stb  = scr2_dsp_reset_n && ssi_act && (ssi_crb_sckd ? ssi_int_stb : ssi_ext_stb);
wire        ssi_frame     = ssi_crb_sckd ? ssi_int_frame : ssi_ext_frame;

wire [23:0] ssi_tx_wire   = ssi_wl_mask(ssi_crb_shfd ? ssi_rev24(ssi_tx) : ssi_tx, ssi_cra_wl);
wire [23:0] ssi_rx_masked = ssi_wl_mask({audio_in, 8'd0}, ssi_cra_wl);
wire [23:0] ssi_rx_wire   = ssi_crb_shfd ? ssi_rev24(ssi_rx_masked) : ssi_rx_masked;
wire  [7:0] csr_or     = (be[1] ? wdata[15:8] : 8'h00) | (be[0] ? wdata[7:0] : 8'h00);

assign m_addr = d_next[31:2];
assign m_be   = m_we ? (4'b1000 >> d_next[1:0]) : 4'hF;

// Pre-C_EXEC peripheral M10K address & write decode
wire [23:0] ir_pre     = (cstate == C_DECODE) ? ir_w : ir;
wire  [5:0] ea_pre     = (cstate == C_DECODE) ? dec_addr[5:0] :
                         (cstate == C_EXT)    ? ext_rw_addr[5:0] : ea1_addr[5:0];
wire        use_pp_pre = (ir_pre[23:20] == 4'h0) &&
                         ((ir_pre[19:17] == 3'b100 && ir_pre[14] && !ir_pre[15]) ||
                          (ir_pre[19:17] == 3'b101 && ir_pre[15:14] == 2'b10));
wire  [5:0] pp_idx_pre = use_pp_pre ? ((ir_pre[19:17] == 3'b101) ? ir_pre[13:8] : ir_pre[5:0])
                                    : ea_pre;

reg         per_ram_slot_ok;
reg  [15:0] per_ram_wdata;
always @(*) begin
	per_ram_slot_ok = 1'b1;
	per_ram_wdata   = exec_wdata[15:0];
	case (exec_waddr[4:0])
		5'h00:                   per_ram_wdata = {15'd0, exec_wdata[0]};
		5'h01, 5'h03, 5'h05:     per_ram_wdata = {7'd0,  exec_wdata[8:0]};
		5'h02, 5'h04:            per_ram_wdata = {1'b0,  exec_wdata[14:0]};
		5'h08:                   per_ram_wdata = {11'd0, exec_wdata[4:0]};
		5'h0C, 5'h0D, 5'h10,
		5'h12, 5'h1E, 5'h1F:     per_ram_wdata = exec_wdata[15:0];
		default:                 per_ram_slot_ok = 1'b0;
	endcase
end
wire        per_ram_we   = (cstate == C_EXEC) && wr_x_en && (exec_waddr >= 16'hFFE0) && per_ram_slot_ok;
wire  [4:0] per_ram_addr = (cstate == C_EXEC) ? exec_waddr[4:0] : pp_idx_pre[4:0];
always @(posedge clk) begin
	if (per_ram_we) per_ram[per_ram_addr] <= per_ram_wdata;
	per_ram_q <= per_ram[per_ram_addr];
end

//----------------------------------------------------------------------------
// Combinational Memory-Write & Peripheral-Access Decode for C_EXEC
//----------------------------------------------------------------------------
wire [15:0] eff_y_rda = ir[23] ? ea2_addr : ea1_addr;

wire        ir_illegal = is_illegal_op(ir);
wire        use_pp_idx = (ir[23:20] == 4'h0) &&
                         ((ir[19:17] == 3'b100 && ir[14] && !ir[15]) ||
                          (ir[19:17] == 3'b101 && ir[15:14] == 2'b10));
wire  [5:0] pp_mux_idx = use_pp_idx ? ((ir[19:17] == 3'b101) ? ir[13:8] : ir[5:0])
                                    : ea1_addr[5:0];
wire        x_periph_rd = !ir_illegal &&
                          ((use_pp_idx && !(ir[17] ? ir[6] : ir[16])) ||
                           (rd_x_en && (ea1_addr >= 16'hFFC0)));
wire [15:0] per_ram_eff = per_valid[pp_mux_idx[4:0]] ? per_ram_q :
                          (pp_mux_idx[4:0] == 5'h1E) ? 16'hFFFF : 16'h0000;
(* keep = 1 *) wire [23:0] pp_rd_val = periph_x_read(pp_mux_idx, per_ram_eff);
(* keep = 1 *) wire [23:0] x_rd_val  = (ea1_addr >= 16'hFFC0)           ? pp_rd_val :
                                       (ea1_addr < 16'h0100)            ? x_ram_q :
                                       (ea1_addr < 16'h0200 && omr[2])  ? x_rom_q :
                                       (!ext_mem_en)                    ? 24'd0 :
                                       (dual_ext_rd ? x_ext_latch : ext_ram_q);
(* keep = 1 *) wire [23:0] y_rd_val  = y_read_mux(eff_y_rda);
wire [23:0] p_rd_val = p_mux_q;

//----------------------------------------------------------------------------
// Single Shared Bit-Manipulation Unit & 10:1 Move/Store Data Bus (mv_data)
//----------------------------------------------------------------------------
wire [23:0] bop_in         = (ir[15:14] == 2'b11) ? rp1_out[23:0] :
                             (ir[15:14] == 2'b10) ? (ir[6] ? 24'd0 : pp_rd_val) :
                                                    (ir[6] ? y_rd_val : x_rd_val);
wire        bop_tested_bit = (ir[4:0] < 5'd24) ? bop_in[ir[4:0]] : 1'b0;
wire [23:0] bop_mask       = 24'd1 << ir[4:0];
wire [23:0] bop_raw        = ir[16] ? (bop_in ^ bop_mask) :
                             ir[5]  ? (bop_in | bop_mask) :
                                      (bop_in & ~bop_mask);
wire [23:0] bop_mod        = (ir[15:14] == 2'b11 && ir[13:8] == REG_SR) ?
                             {bop_raw[23:1], bop_tested_bit} : bop_raw;

wire        norm_euz_w = (~sr[SR_E]) & sr[SR_U] & (~sr[SR_Z]);
wire        pm3_hi     = ir[21] && ((ir[20:18] == 3'b001) || (ir[20:17] == 4'b0111));
wire [15:0] norm_lua16 = (ir[19:17] == 3'b000) ?
                         (rp1_out[15:0] + (norm_euz_w ? 16'hFFFF : 16'h0001)) : ea2_addr;

reg  [3:0] mv_sel;
always @(*) begin
	if (ir[23])
		mv_sel = 4'd2;
	else if (ir[23:20] == 4'h1)
		mv_sel = ea1_is_imm ? 4'd5 : (ir[14] ? 4'd2 : 4'd1);
	else if (ir[23:21] == 3'b001)
		mv_sel = ((ir & 24'hFC0000) == 24'h200000) ? 4'd0 : 4'd8;
	else if (ir[23:22] == 2'b01)
		mv_sel = ea1_is_imm ? 4'd5 : (ir[19] ? 4'd2 : 4'd1);
	else case (ir[19:17])
		3'b000:  mv_sel = 4'd9;
		3'b001:  mv_sel = 4'd0;
		3'b010: begin
			if (ir[16:14] == 3'b001 && ir[7:5] == 3'b000)
				mv_sel = 4'd9;
			else if (!ir[16] && ir[7:5] == 3'b101)
				mv_sel = 4'd0;
			else if (ir[16] && ir[7:5] == 3'b101)
				mv_sel = 4'd8;
			else
				mv_sel = ea1_is_imm ? 4'd5 : (ir[6] ? 4'd2 : 4'd1);
		end
		3'b011:  mv_sel = 4'd3;
		3'b100: begin
			if (!ir[14])
				mv_sel = 4'd7;
			else if (ir[7:6] == 2'b00)
				mv_sel = 4'd4;
			else if (ir[7:6] == 2'b01)
				mv_sel = ir[15] ? 4'd3 : 4'd4;
			else
				mv_sel = ir[15] ? (ea1_is_imm ? 4'd5 : (ir[6] ? 4'd2 : 4'd1)) : 4'd4;
		end
		default: mv_sel = 4'd6;
	endcase
end

reg [23:0] mv_data_r;
always @(*) begin
	case (mv_sel)
		4'd0:    mv_data_r = rp1_out[23:0];
		4'd1:    mv_data_r = x_rd_val;
		4'd2:    mv_data_r = y_rd_val;
		4'd3:    mv_data_r = p_rd_val;
		4'd4:    mv_data_r = ir[16] ? 24'd0 : pp_rd_val;
		4'd5:    mv_data_r = ext_word;
		4'd6:    mv_data_r = bop_mod;
		4'd7:    mv_data_r = ir[15] ? reg_y0 : reg_x0;
		4'd8:    mv_data_r = pm3_hi ? {ir[15:8], 16'd0} : {16'd0, ir[15:8]};
		default: mv_data_r = {8'd0, norm_lua16};
	endcase
end
(* keep = 1 *) wire [23:0] mv_data = mv_data_r;
assign exec_wdata = wr_use_mv ? mv_data : rp1_out;

always @(*) begin
	if (ir[23]) begin
		case (ir[17:16])
			2'd0: wb2_y_data = reg_y0;
			2'd1: wb2_y_data = reg_y1;
			2'd2: wb2_y_data = lim_a_w[23:0];
			2'd3: wb2_y_data = lim_b_w[23:0];
		endcase
	end
	else begin
		case ({ir[19], ir[17:16]})
			3'd0: wb2_y_data = reg_a0;
			3'd1: wb2_y_data = reg_b0;
			3'd2: wb2_y_data = reg_x0;
			3'd3: wb2_y_data = reg_y0;
			3'd4: wb2_y_data = lim_a_w[24] ? (lim_a_w[23] ? 24'h000000 : 24'hFFFFFF) : reg_a0;
			3'd5: wb2_y_data = lim_b_w[24] ? (lim_b_w[23] ? 24'h000000 : 24'hFFFFFF) : reg_b0;
			3'd6: wb2_y_data = lim_b_w[23:0];
			3'd7: wb2_y_data = lim_a_w[23:0];
		endcase
	end
end

reg exec_lim_set;

always @(*) begin : mem_write_decode
	reg is_pm4x;

	wr_p_en      = 1'b0;
	wr_x_en      = 1'b0;
	wr_y_en      = 1'b0;
	wr_wb2_en    = 1'b0;
	wr_use_mv    = 1'b0;
	exec_waddr   = ea1_addr;
	wb2_y_addr   = ir[23] ? ea2_addr : ea1_addr;
	exec_lim_set = 1'b0;

	is_pm4x = (ir[23:20] == 4'h4) && !ir[18];

	if (ir_illegal) begin
		// Undefined parallel or non-parallel opcodes trap to $003E without side effects
	end
	else if (ir[23]) begin
		if (!ir[15]) begin
			wr_x_en      = 1'b1;
			exec_lim_set = rp1_lim;
			if (!ir[22]) begin
				wr_wb2_en    = 1'b1;
				exec_lim_set = exec_lim_set |
				               ((ir[17:16] == 2'd2) && lim_a_w[24]) |
				               ((ir[17:16] == 2'd3) && lim_b_w[24]);
			end
		end
		else if (!ir[22]) begin
			wr_y_en      = 1'b1;
			exec_waddr   = ea2_addr;
			exec_lim_set = rp1_lim;
		end
	end
	else if (ir[23:20] == 4'h1) begin
		exec_lim_set = (ir[14] ? ir[19] : ir[17]) ? lim_b_w[24] : lim_a_w[24];
		if (!ir[15]) begin
			exec_lim_set = exec_lim_set | rp1_lim;
			wr_x_en      = !ir[14];
			wr_y_en      =  ir[14];
		end
	end
	else if (is_pm4x) begin
		if (!ir[15]) begin
			wr_x_en      = 1'b1;
			wr_wb2_en    = 1'b1;
			exec_lim_set = rp1_lim | (ir[19] && ir[17] && (lim_a_w[24] | lim_b_w[24]));
		end
	end
	else if (ir[23:22] == 2'b01) begin
		if (!ir[15]) begin
			exec_lim_set = rp1_lim;
			wr_x_en      = !ir[19];
			wr_y_en      =  ir[19];
		end
	end
	else if (ir[23:20] == 4'h2 && (ir & 24'hFC0000) == 24'h200000 &&
	         (ir & 24'hFFFF00) != 24'h200000 && (ir & 24'hFFE000) != 24'h204000) begin
		exec_lim_set = rp1_lim;
	end
	else if (ir[23:20] == 4'h0) begin
		case (ir[19:17])
			3'b010: begin
				if (ir[16:14] == 3'b001 || ir[16:14] == 3'b011) begin
					if (ir[7:5] == 3'b101 && ir[15])
						exec_lim_set = rp1_lim;
				end
				else if (ir[16] && !ir[7] && ir[5] && !ir[15]) begin
					exec_lim_set = rp1_lim;
					wr_x_en      = !ir[6];
					wr_y_en      =  ir[6];
				end
			end
			3'b011: begin
				if (!ir[16] && !ir[7] && ir[15:14] == 2'b11) begin
					exec_lim_set = rp1_lim;
				end
				else if (ir[16] && !ir[15]) begin
					exec_lim_set = rp1_lim;
					wr_p_en      = 1'b1;
				end
			end
			3'b100: begin
				if (!ir[14]) begin // PM_0: A/B -> X/Y:ea
					exec_lim_set = rp1_lim;
					wr_x_en      = !ir[15];
					wr_y_en      =  ir[15];
				end
				else if (ir[7:6] == 2'b00) begin // MOVEP_0
					if (ir[15]) begin
						exec_lim_set = rp1_lim;
						exec_waddr   = {10'h3FF, ir[5:0]};
						wr_x_en      = !ir[16];
						wr_y_en      =  ir[16];
					end
				end
				else if (ir[7:6] == 2'b01) begin // MOVEP_1
					wr_use_mv = 1'b1;
					if (ir[15]) begin
						exec_waddr = {10'h3FF, ir[5:0]};
						wr_x_en    = !ir[16];
						wr_y_en    =  ir[16];
					end
					else wr_p_en = 1'b1;
				end
				else if (ir[7]) begin // MOVEP_23
					wr_use_mv = 1'b1;
					if (ir[15]) begin
						exec_waddr = {10'h3FF, ir[5:0]};
						wr_x_en    = !ir[16];
						wr_y_en    =  ir[16];
					end
					else begin
						wr_x_en = !ir[6];
						wr_y_en =  ir[6];
					end
				end
			end
			3'b101: begin
				if (ir[15:14] != 2'b11) begin
					wr_use_mv  = 1'b1;
					exec_waddr = (ir[15:14] == 2'b10) ? {10'h3FF, ir[13:8]} : ea1_addr;
					if (!ir[7] && !(ir[16] && ir[5])) begin // BCLR / BSET / BCHG
						wr_x_en = !ir[6];
						wr_y_en =  ir[6];
					end
				end
				else if (ir[7:6] == 2'b00 || ir[7:6] == 2'b01) begin // Jxxx/Bxxx reg
					exec_lim_set = rp1_lim;
				end
			end
			default: ;
		endcase
	end
end

//----------------------------------------------------------------------------
// Synchronous 16x32 M10K Hardware Stack (Frees 2 MLAB LABs + 16:1 Read Muxes)
//----------------------------------------------------------------------------
wire [4:0]  sp_inc1  = {1'b0, sp[3:0]} + 5'd1;
wire [4:0]  sp_dec1  = {1'b0, sp[3:0]} - 5'd1;
wire [3:0]  stk_ridx = (cstate == C_STK2 && stk2_mode[1]) ? sp[3:0] : sp_dec1[3:0];
wire [15:0] stk_rh   = (stk_ridx_q == 4'd0 || !stk_h_valid[stk_ridx_q]) ? 16'd0 : stk_q[31:16];
wire [15:0] stk_rl   = (stk_ridx_q == 4'd0 || !stk_l_valid[stk_ridx_q]) ? 16'd0 : stk_q[15:0];

task automatic cpu_write_reg;
	input  [5:0] rn;
	input [23:0] val;
	input        is_indirect;
	reg          nse;
	begin
		case (rn)
			REG_X0: reg_x0 <= val;
			REG_X1: reg_x1 <= val;
			REG_Y0: reg_y0 <= val;
			REG_Y1: reg_y1 <= val;
			6'h10, 6'h11, 6'h12, 6'h13, 6'h14, 6'h15, 6'h16, 6'h17,
			6'h18, 6'h19, 6'h1A, 6'h1B, 6'h1C, 6'h1D, 6'h1E, 6'h1F,
			6'h20, 6'h21, 6'h22, 6'h23, 6'h24, 6'h25, 6'h26, 6'h27: begin
				if (is_indirect) begin
					agu_p_we  <= 1'b1;
					agu_p_reg <= rn;
					agu_p_val <= val[15:0];
				end
			end
			REG_OMR: begin
				omr       <= val[7:0] & 8'hC7;
				mode_wait <= 2'd3;
			end
			REG_SR: begin
				sr <= val[15:0] & 16'hAF7F;
			end
			REG_SP: begin
				if ((sp[5:4] == 2'b00) && (val[5:4] != 2'b00)) begin
					pend_stk_err <= 1'b1;
					sp <= val[5:0] & 6'h30;
				end
				else sp <= val[5:0];
			end
			REG_SSH: begin
				nse = sp[4] | sp_inc1[4];
				if (!sp[4] && sp_inc1[4]) pend_stk_err <= 1'b1;
				sp  <= {sp[5], nse, sp_inc1[3:0]};
				ssh <= (sp_inc1[3:0] != 4'd0) ? val[15:0] : 16'd0;
			end
			REG_SSL: begin
				ssl <= (sp[3:0] == 4'd0) ? 16'd0 : val[15:0];
			end
			REG_LA: la <= val[15:0];
			REG_LC: lc <= val[15:0];
			default: ;
		endcase
	end
endtask

task automatic reset_dsp_core;
	begin
		reg_x0 <= 24'd0; reg_x1 <= 24'd0; reg_y0 <= 24'd0; reg_y1 <= 24'd0;
		reg_a2 <= 8'd0;  reg_a1 <= 24'd0; reg_a0 <= 24'd0;
		reg_b2 <= 8'd0;  reg_b1 <= 24'd0; reg_b0 <= 24'd0;
		r_valid <= 8'd0; n_valid <= 8'd0; m_valid <= 8'd0;
		r_pwe <= 1'b0; r_pwa <= 3'd0; r_pwd <= 16'd0;
		n_pwe <= 1'b0; n_pwa <= 3'd0; n_pwd <= 16'd0;
		m_pwe <= 1'b0; m_pwa <= 3'd0; m_pwd <= 16'd0;
		agu_p_we <= 1'b0; agu_p_reg <= 6'd0; agu_p_val <= 16'd0;
		pc <= 16'd0; sr <= 16'd0; la <= 16'd0; lc <= 16'd0; lc_save <= 16'd0;
		omr <= 8'd0; sp <= 6'd0; ssh <= 16'd0; ssl <= 16'd0;
		stk_h_valid <= 15'd0; stk_l_valid <= 15'd0;
		stk2_mode <= 2'd0; stk2_rdy <= 1'b0; pend_stk2 <= 1'b0; stk2_lf <= 1'b0;
		cur_mode <= 2'd0; mode_wait <= 2'd0;
		loop_rep <= 1'b0; running <= 1'b0;
		halted_wait <= 1'b0; halted_stop <= 1'b0;
		pend_stk_err <= 1'b0; pend_trace <= 1'b0; pend_swi <= 1'b0;
		pend_irqb <= 1'b0; pend_illegal <= 1'b0;
		int_in_vec <= 1'b0; int_holdoff <= 1'b0; trace_arm <= 1'b0;
		int_save_pc <= 16'd0; int_vec_end <= 16'd0; int_ipl_new <= 2'd0;

		per_valid <= 32'd0;
		per_pcc1 <= 1'b0; per_pcddr1 <= 1'b0; per_pcd1 <= 1'b0;
		per_hcr  <= 5'd0;
		ipr_b    <= 2'd0; ipr_hi <= 2'd0; ipr_ssi <= 2'd0; ipr_sci <= 2'd0;
		ssi_cra  <= 16'd0; ssi_crb_hi <= 5'd0;
		ssi_crb_shfd <= 1'b0; ssi_crb_sckd <= 1'b0;
		ssi_sr   <= 8'h40;
		ssi_tx   <= 24'd0; ssi_rx <= 24'd0;
		ssi_wait_tx <= 1'b1; ssi_wait_rx <= 1'b1; ssi_tx_active <= 1'b0;
		ssi_roe_seen <= 1'b0; ssi_tue_seen <= 1'b0;
		ssi_int_div <= 12'd1; ssi_int_bit <= 5'd7; ssi_int_slot <= 5'd0;
		ssi_stg_l <= 16'sd0; ssi_got_l <= 1'b0;
		sci_scr12 <= 1'b0; sci_tmie <= 1'b0; pend_sci_tmr <= 1'b0;
		sci_cd <= 12'd0; sci_scp <= 1'b0; sci_ext <= 1'b0; sci_cnt <= 21'd0;

		host_icr <= 8'h00; host_cvr <= 8'h12; host_ivr <= 8'h0F;
		host_tx <= 24'd0; dsp_hrx <= 24'd0; dsp_htx <= 24'd0; host_rx <= 24'd0;
		isr_txde <= 1'b1; hsr_hrdf <= 1'b0;
		hsr_htde <= 1'b1; isr_rxdf <= 1'b0;

		cstate <= C_RESET;
	end
endtask

wire cc_hit = eval_cc((ir[19:17] == 3'b101) ? ir[3:0] : ir[15:12], sr);

always @(posedge clk) begin : main_seq
	reg        h_tx_commit, h_rx_pop, d_hrx_pop, d_htx_push;
	reg        h_init_rx, h_init_tx, soft_rst_periph;
	reg  [7:0] next_txh, next_txm, next_txl, dma_rx_byte, b_mem;
	reg [23:0] h_tx_word, pm1_val;
	reg [15:0] next_pc, next_sr, jmp_tgt, do_cnt;
	reg        pc_jumped, is_call_vec, is_jmp_vec, go_stk2, take_irq;
	reg [55:0] acc_a_in, acc_b_in, cur_acc, oth_acc, mv_acc56;
	reg        mv_acc_en, mv_acc_b, x_acc_en, x_acc_b, alu_acc_en;
	reg  [2:0] mv_acc_mode;
	reg [73:0] alu_out;
	reg  [1:0] p_s1, alu_spec;
	reg  [2:0] l_sel;
	reg  [5:0] r_dst, r_src;
	reg        b_cond, nse_t, is_par_alu;
	reg        rw_en, rw_ind;
	reg        r_mem_we, n_mem_we, m_mem_we, r_use_dec, r_use_mv;
	reg  [2:0] r_mem_wa, n_mem_wa, m_mem_wa;
	reg [15:0] r_mem_wd, n_mem_wd, m_mem_wd;
	reg  [5:0] rw_dst;
	reg        stk_push, stk_pop, stk_pop_do;
	reg        stk_h_we, stk_l_we;
	reg  [3:0] stk_wa;
	reg [15:0] stk_ph, stk_pl, stk_h_wd, stk_l_wd;
	reg [31:0] d_next_p1;
	reg  [7:0] v_ssi_sr;
	reg        v_wait_tx, v_wait_rx, v_tx_active, v_roe_seen, v_tue_seen;

	v_ssi_sr        = ssi_sr;
	v_wait_tx       = ssi_wait_tx;
	v_wait_rx       = ssi_wait_rx;
	v_tx_active     = ssi_tx_active;
	v_roe_seen      = ssi_roe_seen;
	v_tue_seen      = ssi_tue_seen;
	h_tx_commit     = 1'b0;
	h_rx_pop        = 1'b0;
	d_hrx_pop       = 1'b0;
	d_htx_push      = 1'b0;
	h_init_rx       = 1'b0;
	h_init_tx       = 1'b0;
	soft_rst_periph = 1'b0;
	dma_rx_byte     = 8'd0;
	b_mem           = 8'd0;
	h_tx_word       = 24'd0;
	pm1_val         = 24'd0;
	next_pc         = pc;
	next_sr         = sr;
	jmp_tgt         = 16'd0;
	do_cnt          = 16'd0;
	pc_jumped       = 1'b0;
	is_call_vec     = 1'b0;
	is_jmp_vec      = 1'b0;
	go_stk2         = 1'b0;
	take_irq        = 1'b0;
	acc_a_in        = 56'd0;
	acc_b_in        = 56'd0;
	cur_acc         = 56'd0;
	oth_acc         = 56'd0;
	mv_acc56        = 56'd0;
	mv_acc_en       = 1'b0;
	mv_acc_b        = 1'b0;
	x_acc_en        = 1'b0;
	x_acc_b         = 1'b0;
	alu_acc_en      = 1'b0;
	mv_acc_mode     = 3'd0;
	alu_out         = 74'd0;
	p_s1            = 2'd0;
	alu_spec        = 2'd0;
	l_sel           = 3'd0;
	r_dst           = 6'd0;
	r_src           = 6'd0;
	b_cond          = 1'b0;
	nse_t           = 1'b0;
	is_par_alu      = 1'b0;
	rw_en           = 1'b0;
	rw_ind          = 1'b0;
	rw_dst          = 6'd0;
	stk_push        = 1'b0;
	stk_pop         = 1'b0;
	stk_pop_do      = 1'b0;
	stk_ph          = 16'd0;
	stk_pl          = 16'd0;
	stk_h_we        = 1'b0;
	stk_l_we        = 1'b0;
	stk_wa          = 4'd0;
	stk_h_wd        = 16'd0;
	stk_l_wd        = 16'd0;
	r_mem_we        = 1'b0;
	n_mem_we        = 1'b0;
	m_mem_we        = 1'b0;
	r_use_dec       = 1'b0;
	r_use_mv        = 1'b0;
	r_mem_wa        = 3'd0;
	n_mem_wa        = 3'd0;
	m_mem_wa        = 3'd0;
	r_mem_wd        = 16'd0;
	n_mem_wd        = 16'd0;
	m_mem_wd        = 16'd0;
	d_next_p1       = 32'd0;
	next_txh        = host_tx[23:16];
	next_txm        = host_tx[15:8];
	next_txl        = host_tx[7:0];

	if (reset) begin
		dsp_rst_d   <= 1'b0;
		d_csr       <= 8'd0;
		d_dev2m     <= 1'b0;
		d_next      <= 32'd0;
		d_limit     <= 32'd0;
		d_start     <= 32'd0;
		d_stop      <= 32'd0;
		dmst        <= DM_IDLE;
		dma_hreg    <= 3'd0;
		m_req       <= 1'b0;
		m_we        <= 1'b0;
		m_din_b     <= 8'd0;
		ssi_acc     <= 26'd0;
		ssi_lr      <= 1'b0;
		ssi_audio_l <= 16'sd0;
		ssi_audio_r <= 16'sd0;
		ir          <= 24'd0;
		ext_word    <= 24'd0;
		inst_2w     <= 1'b0;
		ea1_addr    <= 16'd0;
		ea2_addr    <= 16'd0;
		ea1_is_imm  <= 1'b0;
		ea1_is_abs  <= 1'b0;
		rd_x_en     <= 1'b0;
		rd_y_en     <= 1'b0;
		rd_p_en     <= 1'b0;
		dual_ext_rd <= 1'b0;
		x_ext_latch <= 24'd0;
		wb2_addr    <= 16'd0;
		wb2_data    <= 24'd0;
		mul_a       <= 24'sd0;
		mul_b       <= 24'sd0;
		reset_dsp_core;
	end
	else begin
		dsp_rst_d <= scr2_dsp_reset_n;

		//--------------------------------------------------------------------
		// 1. 44.1 kHz External / CRA Internal Stereo SSI Serial Clock & Frame Sync
		//--------------------------------------------------------------------
		if (!scr2_dsp_reset_n) begin
			ssi_acc <= 26'd0;
			ssi_lr  <= 1'b0;
		end
		else if (ssi_tick) begin
			ssi_acc <= ssi_acc_nx - SSI_CLK_W;
			ssi_lr  <= ~ssi_lr;
		end
		else begin
			ssi_acc <= ssi_acc_nx;
		end

		if (!scr2_dsp_reset_n || !ssi_crb_te) begin
			ssi_audio_l <= 16'sd0;
			ssi_audio_r <= 16'sd0;
			ssi_stg_l   <= 16'sd0;
			ssi_got_l   <= 1'b0;
		end

		if (ssi_slot_stb) begin
			// Transmit frame sync (SC2) & shift
			if (ssi_crb_mode) begin
				if (ssi_frame) begin v_ssi_sr[2] = 1'b1; v_wait_tx = 1'b0; end
				else v_ssi_sr[2] = 1'b0;
			end
			else begin
				v_ssi_sr[2] = 1'b1;
				if (ssi_frame) v_wait_tx = 1'b0;
			end
			if (ssi_crb_te && !v_wait_tx) begin
				if (v_tx_active && v_ssi_sr[6]) v_ssi_sr[4] = 1'b1; // TUE
				if (!ssi_crb_mode || (ssi_crb_sckd && ssi_cra_dc == 5'd0)) begin
					ssi_audio_l <= $signed(ssi_tx_wire[23:8]);
					ssi_audio_r <= $signed(ssi_tx_wire[23:8]);
				end
				else if (ssi_frame) begin
					ssi_stg_l <= $signed(ssi_tx_wire[23:8]);
					ssi_got_l <= 1'b1;
				end
				else if (ssi_got_l) begin
					ssi_audio_l <= ssi_stg_l;
					ssi_audio_r <= $signed(ssi_tx_wire[23:8]);
					ssi_got_l   <= 1'b0;
				end
				v_ssi_sr[6] = 1'b1; // TDE
				v_tx_active = 1'b1;
			end

			// Receive frame sync (SC1) & shift
			if (ssi_crb_mode) begin
				if (ssi_frame) begin v_ssi_sr[3] = 1'b1; v_wait_rx = 1'b0; end
				else v_ssi_sr[3] = 1'b0;
			end
			else begin
				v_ssi_sr[3] = 1'b1;
				if (ssi_frame) v_wait_rx = 1'b0;
			end
			if (ssi_crb_re && !v_wait_rx) begin
				if (v_ssi_sr[7]) begin
					v_ssi_sr[5] = 1'b1; // ROE (preserve unread ssi_rx)
				end
				else begin
					ssi_rx      <= ssi_rx_wire;
					v_ssi_sr[7] = 1'b1; // RDF
				end
			end
		end

		if (scr2_dsp_reset_n && running && !halted_stop && !sci_ext) begin
			if (sci_cnt >= (sci_scp ? {sci_cd, 9'h1FF} : {3'd0, sci_cd, 6'h3F})) begin
				sci_cnt <= 21'd0;
				if (sci_tmie) pend_sci_tmr <= 1'b1;
			end
			else begin
				sci_cnt <= sci_cnt + 21'd1;
			end
		end

		//--------------------------------------------------------------------
		// 2. 68040 CPU Accesses to CHANNEL_DSP DMA & Host Port
		//--------------------------------------------------------------------
		if (sel_csr && we && !addr[1]) begin
			d_dev2m <= csr_or[2];
			if (csr_or != 8'd0) begin
				if (csr_or[4]) begin
					d_csr    <= d_csr & ~8'b00011011;
					dma_hreg <= 3'd0;
				end
				if (csr_or[5]) dma_hreg <= 3'd0;
				if (csr_or[1]) d_csr[1] <= 1'b1;
				if (csr_or[0]) d_csr[0] <= 1'b1;
				if (csr_or[3]) d_csr[3] <= 1'b0;
			end
		end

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

		if (sel_ini && we) begin
			if (!addr[1]) begin if (be[1]) d_next[31:24] <= wdata[15:8]; if (be[0]) d_next[23:16] <= wdata[7:0]; end
			else          begin if (be[1]) d_next[15:8]  <= wdata[15:8]; if (be[0]) d_next[7:0]   <= wdata[7:0]; end
		end

		if (sel_host && scr2_dsp_reset_n) begin
			if (we) begin
				case (addr[2:1])
					2'd0: begin
						if (be[1]) begin // +0 ICR
							host_icr <= wdata[15:8] & 8'h7B; // INIT auto-clears
							if (wdata[15]) begin
								dma_hreg  <= 3'd0;
								h_init_rx = wdata[8];
								h_init_tx = wdata[9];
							end
						end
						if (be[0]) begin // +1 CVR
							host_cvr <= wdata[7:0] & 8'h9F;
						end
					end
					2'd1: begin
						if (be[0]) host_ivr <= wdata[7:0]; // +3 IVR (+2 ISR is RO)
					end
					2'd2: begin
						if (be[0]) begin // +5 TXH (+4 TRX0 is RO)
							next_txh = wdata[7:0];
							host_tx[23:16] <= wdata[7:0];
						end
					end
					2'd3: begin
						if (be[1]) begin // +6 TXM
							next_txm = wdata[15:8];
							host_tx[15:8] <= wdata[15:8];
						end
						if (be[0]) begin // +7 TXL (commits 24-bit word)
							next_txl    = wdata[7:0];
							host_tx[7:0] <= wdata[7:0];
							h_tx_commit = 1'b1;
						end
					end
				endcase
			end
			else begin
				if (addr[2:1] == 2'd3 && be[0]) h_rx_pop = 1'b1; // +7 RXL read pops RXDF
			end
		end

		//--------------------------------------------------------------------
		// 3. CHANNEL_DSP DMA Transfer Engine
		//--------------------------------------------------------------------
		d_next_p1 = d_next + 32'd1;
		case (dmst)
			DM_IDLE: begin
				if (scr2_dsp_reset_n && isr_dma && d_csr[0] && (d_next < d_limit) && !sel_host) begin
					if (dma_hreg != 3'd0) begin
						if (!d_dev2m && host_icr[1]) dmst <= DM_M2D_RD;
						else if (d_dev2m && host_icr[0]) dmst <= DM_D2M_WR;
						else dma_hreg <= 3'd0;
					end
					else if (!d_dev2m && host_icr[1] && isr_txde) begin
						dma_hreg <= 3'd4 + {1'b0, host_icr[6:5]};
						dmst     <= DM_M2D_RD;
					end
					else if (d_dev2m && host_icr[0] && isr_rxdf) begin
						dma_hreg <= 3'd4 + {1'b0, host_icr[6:5]};
						dmst     <= DM_D2M_WR;
					end
				end
			end

			DM_M2D_RD, DM_D2M_WR: begin
				if (!d_csr[0] || !(d_next < d_limit)) dmst <= DM_IDLE;
				else if (!sel_host) begin
					dma_rx_byte = host_reg_read(dma_hreg);
					m_req <= 1'b1;
					if (dmst == DM_D2M_WR) begin
						m_we    <= 1'b1;
						m_din_b <= dma_rx_byte;
						dmst    <= DM_D2M_ACK;
					end
					else begin
						m_we <= 1'b0;
						dmst <= DM_M2D_ACK;
					end
				end
			end

			DM_M2D_ACK, DM_D2M_ACK: begin
				if (m_err) begin
					m_req    <= 1'b0;
					d_csr[0] <= 1'b0;
					d_csr[3] <= 1'b1;
					d_csr[4] <= 1'b1;
					dma_hreg <= 3'd0;
					dmst     <= DM_IDLE;
				end
				else if (m_ack) begin
					m_req <= 1'b0;
					b_mem = (d_next[1:0] == 2'd0) ? m_dout[31:24] :
					        (d_next[1:0] == 2'd1) ? m_dout[23:16] :
					        (d_next[1:0] == 2'd2) ? m_dout[15:8]  : m_dout[7:0];
					case (dma_hreg)
						3'd5: begin
							if (dmst == DM_M2D_ACK) begin next_txh = b_mem; host_tx[23:16] <= b_mem; end
							dma_hreg <= 3'd6;
						end
						3'd6: begin
							if (dmst == DM_M2D_ACK) begin next_txm = b_mem; host_tx[15:8]  <= b_mem; end
							dma_hreg <= 3'd7;
						end
						3'd7: begin
							if (dmst == DM_M2D_ACK) begin
								next_txl     = b_mem;
								host_tx[7:0] <= b_mem;
								h_tx_commit  = 1'b1;
							end
							else h_rx_pop = 1'b1;
							dma_hreg <= scr2_dsp_unpkd ? 3'd4 : 3'd0;
						end
						default: dma_hreg <= 3'd0;
					endcase

					if (d_next_p1 == d_limit) begin
						if (scr2_dsp_blk_end) pend_irqb <= 1'b1;
						d_csr[3] <= 1'b1;
						if (d_csr[1]) begin
							d_next   <= d_start;
							d_limit  <= d_stop;
							d_csr[1] <= 1'b0;
						end
						else begin
							d_next   <= d_next_p1;
							d_csr[0] <= 1'b0;
						end
					end
					else d_next <= d_next_p1;
					dmst <= DM_IDLE;
				end
			end

			default: dmst <= DM_IDLE;
		endcase

		//--------------------------------------------------------------------
		// 4. DSP56001 Core Execution FSM
		//--------------------------------------------------------------------
		if (!scr2_dsp_reset_n) begin
			reset_dsp_core;
		end
		else begin
			case (cstate)
				C_RESET: begin
					if (!dsp_rst_d && scr2_dsp_reset_n) begin
						omr       <= {6'd0, scr2_dsp_mode};
						cur_mode  <= scr2_dsp_mode;
						mode_wait <= 2'd0;
						pc        <= (scr2_dsp_mode == 2'd2) ? 16'hE000 : 16'h0000;
						running   <= 1'b1;
						cstate    <= C_FETCH;
					end
				end

				C_FETCH: begin
					take_irq = irq_valid && (halted_wait || (!loop_rep && !int_in_vec && !int_holdoff));
					if (!running || halted_stop || (halted_wait && !irq_valid)) begin
						// stay parked
					end
					else if (take_irq) begin
						halted_wait <= 1'b0;
						int_save_pc <= pc;
						int_vec_end <= irq_vec + 16'd2;
						int_ipl_new <= irq_ipl;
						int_in_vec  <= 1'b1;
						pc          <= irq_vec;
						case (irq_clr_id)
							4'd1: pend_illegal <= 1'b0;
							4'd2: pend_stk_err <= 1'b0;
							4'd3: pend_trace   <= 1'b0;
							4'd4: pend_swi     <= 1'b0;
							4'd6: pend_irqb     <= 1'b0;
							4'd7: host_cvr[7]   <= 1'b0;
							4'd8: pend_sci_tmr  <= 1'b0;
							default: ;
						endcase
					end
					else begin
						int_holdoff <= 1'b0;
						if (mode_wait != 2'd0) begin
							if (mode_wait == 2'd1) cur_mode <= omr[1:0];
							mode_wait <= mode_wait - 2'd1;
						end
						trace_arm <= sr[SR_T];
						cstate    <= C_DECODE;
					end
				end

				C_DECODE: begin
					ir          <= ir_w;
					inst_2w     <= dec_need_ext;
					ea1_addr    <= dec_addr;
					ea2_addr    <= dec_ea1_rnew;
					ea1_is_imm  <= dec_ea1_imm;
					ea1_is_abs  <= dec_ea1_abs;
					rd_x_en     <= dec_rd_x;
					rd_y_en     <= dec_rd_y;
					rd_p_en     <= dec_rd_p;
					dual_ext_rd <= dec_rd_x && dec_rd_y && is_ext_xy(dec_addr);

					if (dec_ea1_rwr) begin
						r_mem_we = 1'b1;
						if (!ir_w[23] && agu_p_we && agu_p_reg == {3'b010, dec_ea1_mode[2:0]})
							agu_p_we <= 1'b0;
					end
					if ((!ir_w[23] || dec_illegal) && agu_p_we) begin
						if (agu_p_reg[5:3] == 3'b011)      begin n_mem_we = 1'b1; agu_p_we <= 1'b0; end
						else if (agu_p_reg[5:3] == 3'b100) begin m_mem_we = 1'b1; agu_p_we <= 1'b0; end
						else if (!dec_ea1_rwr && agu_p_reg[5:3] == 3'b010) begin r_mem_we = 1'b1; agu_p_we <= 1'b0; end
					end

					// Latch MAC operands for 27x27 hardware DSP block (mul_a shares xy_reg_q)
					mul_a <= xy_reg_q;
					case (ir_w[6:4])
						3'd0, 3'd2, 3'd5: mul_b <= reg_x0;
						3'd1, 3'd3, 3'd6: mul_b <= reg_y0;
						3'd4:             mul_b <= reg_y1;
						3'd7:             mul_b <= reg_x1;
					endcase

					if (!dec_illegal && ir_w[23])
						cstate <= C_AGU2;
					else if (dec_need_ext)
						cstate <= C_EXT;
					else if (dec_rd_x && dec_rd_y && is_ext_xy(dec_addr))
						cstate <= C_MEM2;
					else
						cstate <= C_EXEC;
				end

				C_AGU2: begin
					if (dec_ea1_rwr) begin
						r_mem_we = 1'b1;
						if (agu_p_we && agu_p_reg == {3'b010, agu2_mode[2:0]})
							agu_p_we <= 1'b0;
					end
					if (agu_p_we) begin
						if (agu_p_reg[5:3] == 3'b011)      begin n_mem_we = 1'b1; agu_p_we <= 1'b0; end
						else if (agu_p_reg[5:3] == 3'b100) begin m_mem_we = 1'b1; agu_p_we <= 1'b0; end
						else if (!dec_ea1_rwr && agu_p_reg[5:3] == 3'b010) begin r_mem_we = 1'b1; agu_p_we <= 1'b0; end
					end
					ea2_addr    <= dec_ea1_eff;
					x_ext_latch <= ext_ram_q;
					dual_ext_rd <= rd_x_en && is_ext_xy(ea1_addr);
					cstate      <= C_EXEC;
				end

				C_EXT: begin
					if (agu_p_we && agu_p_reg[5:3] == 3'b010) begin
						r_mem_we = 1'b1; agu_p_we <= 1'b0;
					end
					ext_word <= ext_w;
					if (ea1_is_abs) ea1_addr <= ext_w[15:0];
					dual_ext_rd <= rd_x_en && rd_y_en && is_ext_xy(ext_rw_addr);
					if (rd_x_en && rd_y_en && is_ext_xy(ext_rw_addr))
						cstate <= C_MEM2;
					else
						cstate <= C_EXEC;
				end

				C_MEM2: begin
					if (agu_p_we && agu_p_reg[5:3] == 3'b010) begin
						r_mem_we = 1'b1; agu_p_we <= 1'b0;
					end
					x_ext_latch <= ext_ram_q;
					cstate      <= C_EXEC;
				end

				C_EXEC: begin
					if (trace_arm) pend_trace <= 1'b1;

					// Peripheral read side-effects (HRX $FFEB, SSISR $FFEE, SSI_RX $FFEF)
					if (x_periph_rd && pp_mux_idx == 6'h2B)
						d_hrx_pop = 1'b1;
					if (x_periph_rd && pp_mux_idx == 6'h2E) begin
						if (ssi_sr[5]) v_roe_seen = 1'b1;
						if (ssi_sr[4]) v_tue_seen = 1'b1;
					end
					if (x_periph_rd && pp_mux_idx == 6'h2F) begin
						v_ssi_sr[7] = 1'b0;
						if (v_roe_seen) begin
							v_ssi_sr[5] = 1'b0;
							v_roe_seen  = 1'b0;
						end
					end

					// Peripheral write side-effects (X:$FFE0..$FFFF)
					if (per_ram_we) per_valid[exec_waddr[4:0]] <= 1'b1;
					if (wr_x_en && (exec_waddr >= 16'hFFC0)) begin
						case (exec_waddr[5:0])
							6'h21: per_pcc1   <= exec_wdata[1];
							6'h23: per_pcddr1 <= exec_wdata[1];
							6'h25: per_pcd1   <= exec_wdata[1];
							6'h28: per_hcr    <= exec_wdata[4:0];
							6'h2B: d_htx_push  = 1'b1;
							6'h2C: ssi_cra    <= exec_wdata[15:0];
							6'h2D: begin
								if (!exec_wdata[12] || !ssi_crb_te) begin
									v_wait_tx   = 1'b1;
									v_tx_active = 1'b0;
								end
								if (!exec_wdata[13]) begin
									v_wait_rx   = 1'b1;
									v_ssi_sr[7] = 1'b0;
									v_ssi_sr[5] = 1'b0;
									v_roe_seen  = 1'b0;
								end
								else if (!ssi_crb_re) begin
									v_wait_rx   = 1'b1;
								end
								ssi_crb_hi   <= exec_wdata[15:11];
								ssi_crb_shfd <= exec_wdata[6];
								ssi_crb_sckd <= exec_wdata[5];
							end
							6'h2E: begin // dummy write TSR clears TDE (+ TUE if SSISR read)
								v_ssi_sr[6] = 1'b0;
								if (v_tue_seen) begin
									v_ssi_sr[4] = 1'b0;
									v_tue_seen  = 1'b0;
								end
							end
							6'h2F: begin
								ssi_tx      <= exec_wdata;
								v_ssi_sr[6] = 1'b0;
								if (v_tue_seen) begin
									v_ssi_sr[4] = 1'b0;
									v_tue_seen  = 1'b0;
								end
							end
							6'h30: begin
								sci_scr12 <= exec_wdata[12];
								sci_tmie  <= exec_wdata[13];
								if (!exec_wdata[13]) pend_sci_tmr <= 1'b0;
							end
							6'h32: begin
								sci_cd  <= exec_wdata[11:0];
								sci_scp <= exec_wdata[13];
								sci_ext <= exec_wdata[15] & exec_wdata[14];
								sci_cnt <= 21'd0;
							end
							6'h3F: begin
								ipr_b   <= exec_wdata[4:3];
								ipr_hi  <= exec_wdata[11:10];
								ipr_ssi <= exec_wdata[13:12];
								ipr_sci <= exec_wdata[15:14];
							end
							default: ;
						endcase
					end

					acc_a_in    = {reg_a2, reg_a1, reg_a0};
					acc_b_in    = {reg_b2, reg_b1, reg_b0};
					mv_acc_en   = 1'b0;
					mv_acc_b    = 1'b0;
					mv_acc_mode = 3'd0;
					x_acc_en    = 1'b0;
					x_acc_b     = 1'b0;
					alu_acc_en  = 1'b0;
					next_sr     = sr;
					if (exec_lim_set) next_sr[SR_L] = 1'b1;
					next_pc     = pc + (inst_2w ? 16'd2 : 16'd1);
					pc_jumped   = 1'b0;
					is_call_vec = 1'b0;
					is_jmp_vec  = 1'b0;
					go_stk2     = 1'b0;
					jmp_tgt     = (ir[19:17] == 3'b000) ? ssh :
					              (ir[19:18] == 2'b11)  ? {4'd0, ir[11:0]} :
					              ((ir[15:14] == 2'b11) && ir[7]) ? ea1_addr : ext_word[15:0];

					//--------------------------------------------------------
					// Execute Instruction Body (Single Shared 56-bit Data ALU)
					//--------------------------------------------------------
					is_par_alu = (ir >= 24'h100000) || (ir[23:17] == 7'b0000_100 && !ir[14]);
					if (!is_par_alu && ir[19:14] == 6'b000_110 && ir[7:6] == 2'b01)
						alu_spec = 2'd1; // DIV S,D
					else if (!is_par_alu && ir[19:14] == 6'b000_111 && ir[7:5] == 3'b000)
						alu_spec = 2'd2; // NORM Rn,D
					else
						alu_spec = 2'd0;

					alu_out = exec_alu(alu_spec, ir[7:0], acc_a_in, acc_b_in,
					                   xy_reg_q, reg_x0, reg_y0, prod56, next_sr);
					if (!ir_illegal && (is_par_alu || (alu_spec != 2'd0))) begin
						next_sr    = alu_out[15:0];
						alu_acc_en = alu_out[73];
					end
					sr <= next_sr;

					if (ir_illegal) begin
						pend_illegal <= 1'b1;
					end
					else if (is_par_alu) begin
						if (ir[23]) begin
							// PM_8
							if (ir[15]) begin
								case (ir[19:18])
									2'd0: reg_x0 <= x_rd_val;
									2'd1: reg_x1 <= x_rd_val;
									default: begin x_acc_en = 1'b1; x_acc_b = ir[18]; end
								endcase
							end
							if (ir[22]) begin
								p_s1   = ir[17:16];
								rw_en  = 1'b1;
								rw_ind = 1'b0;
								rw_dst = (p_s1 == 2'd0) ? REG_Y0 :
								         (p_s1 == 2'd1) ? REG_Y1 :
								         (p_s1 == 2'd2) ? REG_A  : REG_B;
							end
						end
						else if (ir[23:20] == 4'h0) begin
							// PM_0: X0/Y0 -> A/B
							rw_en  = 1'b1;
							rw_ind = 1'b0;
							rw_dst = ir[16] ? REG_B : REG_A;
						end
						else if (ir[23:20] == 4'h1) begin
							// PM_1: S2->D2 (always), plus optional X/Y/# -> D1
							pm1_val = (ir[14] ? ir[19] : ir[17]) ? lim_b_w[23:0] : lim_a_w[23:0];
							if (ir[14]) begin
								if (ir[18]) reg_x1 <= pm1_val; else reg_x0 <= pm1_val;
							end
							else begin
								if (ir[16]) reg_y1 <= pm1_val; else reg_y0 <= pm1_val;
							end
							if (ir[15]) begin
								p_s1   = ir[14] ? ir[17:16] : ir[19:18];
								rw_en  = 1'b1;
								rw_ind = 1'b0;
								rw_dst = (p_s1 == 2'd0) ? (ir[14] ? REG_Y0 : REG_X0) :
								         (p_s1 == 2'd1) ? (ir[14] ? REG_Y1 : REG_X1) :
								         (p_s1 == 2'd2) ? REG_A : REG_B;
							end
						end
						else if (ir[23:21] == 3'b001) begin
							if ((ir & 24'hFFFF00) == 24'h200000 || (ir & 24'hFFE000) == 24'h204000) begin
								// parallel NOP or R-update (already stepped in C_DECODE)
							end
							else if ((ir & 24'hFC0000) == 24'h200000) begin
								// PM_2_2: S -> D
								rw_en  = 1'b1;
								rw_ind = 1'b1;
								rw_dst = {1'b0, ir[12:8]};
							end
							else begin
								// PM_3: #xx -> D
								rw_en  = 1'b1;
								rw_ind = 1'b1;
								rw_dst = {1'b0, ir[20:16]};
							end
						end
						else if (ir[23:20] == 4'h4 && !ir[18]) begin
							// PM_4x: L: -> D
							if (ir[15]) begin
								l_sel = {ir[19], ir[17:16]};
								case (l_sel)
									3'd2: begin reg_x1 <= x_rd_val; reg_x0 <= y_rd_val; end
									3'd3: begin reg_y1 <= x_rd_val; reg_y0 <= y_rd_val; end
									3'd0, 3'd1, 3'd4, 3'd5: begin
										mv_acc_en   = 1'b1;
										mv_acc_b    = l_sel[0];
										mv_acc_mode = 3'd4;
									end
									default: begin // 3'd6 (AB) or 3'd7 (BA)
										x_acc_en    = 1'b1;
										x_acc_b     = l_sel[0];
										mv_acc_en   = 1'b1;
										mv_acc_b    = ~l_sel[0];
										mv_acc_mode = 3'd5;
									end
								endcase
							end
						end
						else begin
							// PM_5: X/Y/# -> D
							if (ir[15]) begin
								rw_en  = 1'b1;
								rw_ind = 1'b1;
								rw_dst = {1'b0, ir[21:20], ir[18:16]};
							end
						end
					end
					else begin
						//----------------------------------------------------
						// Non-Parallel Instructions (ir[23:20] == 4'h0)
						//----------------------------------------------------
						case (ir[19:17])
							3'b000: begin
								if (ir[16:14] == 3'b000 && (ir[7:5] == 3'b000 || ir[7:5] == 3'b100)) begin
									case (ir)
										24'h000000: ; // NOP
										24'h000004: begin // RTI
											pc_jumped = 1'b1;
											sr        <= ssl & 16'hAF7F;
											stk_pop   = 1'b1;
										end
										24'h000005: pend_illegal <= 1'b1; // ILLEGAL
										24'h000006: pend_swi     <= 1'b1; // SWI
										24'h00000C: begin // RTS
											pc_jumped = 1'b1;
											stk_pop   = 1'b1;
										end
										24'h000084: begin // RESET (on-chip peripherals)
											soft_rst_periph = 1'b1;
											per_valid <= per_valid & 32'h4000_003F;
											ipr_b    <= 2'd0; ipr_hi <= 2'd0; ipr_ssi <= 2'd0; ipr_sci <= 2'd0;
											per_hcr  <= 5'd0;
											host_icr <= 8'h00;
											host_cvr <= 8'h12;
											host_ivr <= 8'h0F;
											dma_hreg <= 3'd0;
											ssi_cra  <= 16'd0;
											ssi_crb_hi <= 5'd0;
											ssi_crb_shfd <= 1'b0;
											ssi_crb_sckd <= 1'b0;
											v_ssi_sr     = 8'h40;
											v_wait_tx    = 1'b1;
											v_wait_rx    = 1'b1;
											v_tx_active  = 1'b0;
											v_roe_seen   = 1'b0;
											v_tue_seen   = 1'b0;
											ssi_audio_l <= 16'sd0;
											ssi_audio_r <= 16'sd0;
											ssi_stg_l   <= 16'sd0;
											ssi_got_l   <= 1'b0;
											sci_scr12 <= 1'b0; sci_tmie <= 1'b0; pend_sci_tmr <= 1'b0;
											sci_cd <= 12'd0; sci_scp <= 1'b0; sci_ext <= 1'b0; sci_cnt <= 21'd0;
										end
										24'h000086: halted_wait <= 1'b1; // WAIT
										24'h000087: halted_stop <= 1'b1; // STOP
										24'h00008C: begin // ENDDO
											sr[SR_LF]  <= ssl[SR_LF];
											stk_pop    = 1'b1;
											stk_pop_do = 1'b1;
											stk2_mode  <= 2'd0;
											go_stk2    = 1'b1;
										end
										default: ;
									endcase
								end
								else if (!ir[16] && ir[7:5] == 3'b101) begin // ANDI
									case (ir[1:0])
										2'd0: sr[15:8] <= sr[15:8] & ir[15:8];
										2'd1: sr[7:0]  <= sr[7:0]  & ir[15:8];
										2'd2: begin omr <= omr & ir[15:8]; mode_wait <= 2'd3; end
										default: ;
									endcase
								end
								else if (!ir[16] && ir[7:5] == 3'b111) begin // ORI
									case (ir[1:0])
										2'd0: sr[15:8] <= (sr[15:8] | ir[15:8]) & 8'hAF;
										2'd1: sr[7:0]  <= (sr[7:0]  | ir[15:8]) & 8'h7F;
										2'd2: begin omr <= omr | ir[15:8]; mode_wait <= 2'd3; end
										default: ;
									endcase
								end
								else if (alu_spec == 2'd2) begin // NORM Rn,D
									if (norm_euz_w || sr[SR_E]) begin
										rw_en  = 1'b1;
										rw_ind = 1'b0;
										rw_dst = {3'b010, ir[10:8]};
									end
								end
							end

							3'b001: begin // Tcc
								if (cc_hit) begin
									if (ir[6:3] == 4'h0 || ir[6:3] == 4'h1) begin
										mv_acc_en   = 1'b1;
										mv_acc_b    = ir[3];
										mv_acc_mode = 3'd6;
									end
									else if (ir[6]) begin
										mv_acc_en   = 1'b1;
										mv_acc_b    = ir[3];
										mv_acc_mode = 3'd7;
									end
									if (ir[16]) begin
										rw_en  = 1'b1;
										rw_ind = 1'b1;
										rw_dst = {3'b010, ir[2:0]};
									end
								end
							end

							3'b010: begin // LUA / MOVEC
								if (ir[16:14] == 3'b001 && ir[7:5] == 3'b000) begin // LUA
									rw_en  = 1'b1;
									rw_ind = 1'b1;
									rw_dst = {2'b01, ir[3], ir[2:0]};
								end
								else if (!ir[16] && ir[7:5] == 3'b101) begin // MOVEC reg
									r_src  = ir[15] ? ir[13:8] : ir[5:0];
									r_dst  = ir[15] ? ir[5:0]  : ir[13:8];
									if (!ir[15] && r_src == REG_SSH && r_dst != REG_SP && r_dst != REG_SSH)
										stk_pop = 1'b1;
									rw_en  = !(!ir[15] && r_src == REG_SSH && r_dst == REG_SSH);
									rw_ind = 1'b1;
									rw_dst = r_dst;
								end
								else if (ir[16] && ir[7:5] == 3'b101) begin // MOVEC #xx, D1
									rw_en  = 1'b1;
									rw_ind = 1'b1;
									rw_dst = ir[5:0];
								end
								else if (ir[16] && !ir[7] && ir[5]) begin // MOVEC aa / ea
									if (ir[15]) begin
										rw_en  = 1'b1;
										rw_ind = 1'b1;
										rw_dst = ir[5:0];
									end
									else if (ir[5:0] == REG_SSH) begin
										stk_pop = 1'b1;
									end
								end
							end

							3'b011: begin // DO / REP / MOVEM
								if (!ir[16]) begin
									if (ir[7])
										do_cnt = {4'd0, ir[3:0], ir[15:8]};
									else if (ir[15:14] == 2'b11)
										do_cnt = rp1_out[15:0];
									else
										do_cnt = ir[6] ? y_rd_val[15:0] : x_rd_val[15:0];

									if (!ir[5]) begin // DO
										stk_push  = 1'b1;
										stk_ph    = la;
										stk_pl    = lc;
										stk2_mode <= 2'd1;
										stk2_lf   <= next_sr[SR_LF];
										go_stk2   = 1'b1;
										la        <= ext_word[15:0];
										lc        <= do_cnt;
										sr[SR_LF] <= 1'b1;
									end
									else begin // REP
										lc_save  <= lc;
										lc       <= do_cnt;
										loop_rep <= 1'b1;
									end
								end
								else begin // MOVEM
									if (ir[15]) begin
										rw_en  = 1'b1;
										rw_ind = 1'b1;
										rw_dst = ir[5:0];
									end
									else if (ir[5:0] == REG_SSH) begin
										stk_pop = 1'b1;
									end
								end
							end

							3'b100: begin // MOVEP (ir[14] == 1)
								if (ir[7:6] == 2'b00) begin // MOVEP_0
									if (!ir[15]) begin
										rw_en  = 1'b1;
										rw_ind = 1'b1;
										rw_dst = ir[13:8];
									end
									else if (ir[13:8] == REG_SSH) begin
										stk_pop = 1'b1;
									end
								end
							end

							3'b101: begin // Bxxx / Jxxx / JSxxx / JMP ea / JSR ea / Jcc ea / JScc ea
								if (ir[15:14] != 2'b11) begin
									if (!ir[7]) begin // BCLR / BSET / BCHG / BTST (aa, ea, pp)
										sr[SR_C] <= bop_tested_bit;
									end
									else begin // JCLR / JSET / JSCLR / JSSET (aa, ea, pp)
										b_cond = ir[5] ? bop_tested_bit : ~bop_tested_bit;
										if (b_cond) begin
											pc_jumped   = 1'b1;
											is_call_vec =  ir[16];
											is_jmp_vec  = !ir[16];
										end
									end
								end
								else if (ir[7:6] == 2'b00) begin // JCLR / JSET / JSCLR / JSSET reg
									b_cond = ir[5] ? bop_tested_bit : ~bop_tested_bit;
									if (b_cond) begin
										pc_jumped   = 1'b1;
										is_call_vec =  ir[16];
										is_jmp_vec  = !ir[16];
									end
								end
								else if (ir[7:6] == 2'b01) begin // BCLR / BSET / BCHG / BTST reg
									if (!(ir[16] && ir[5])) begin
										rw_en  = 1'b1;
										rw_ind = 1'b0;
										rw_dst = ir[13:8];
									end
									sr[SR_C] <= bop_tested_bit;
								end
								else if (ir[7:5] == 3'b100) begin // JMP ea / JSR ea
									pc_jumped   = 1'b1;
									is_call_vec =  ir[16];
									is_jmp_vec  = !ir[16];
								end
								else if (ir[7:5] == 3'b101) begin // Jcc ea / JScc ea
									if (cc_hit) begin
										pc_jumped   = 1'b1;
										is_call_vec =  ir[16];
										is_jmp_vec  = !ir[16];
									end
								end
							end

							3'b110: begin // JMP imm12 / JSR imm12
								if (ir[15:14] == 2'b00) begin
									pc_jumped   = 1'b1;
									is_call_vec =  ir[16];
									is_jmp_vec  = !ir[16];
								end
							end

							3'b111: begin // Jcc imm12 / JScc imm12
								if (cc_hit) begin
									pc_jumped   = 1'b1;
									is_call_vec =  ir[16];
									is_jmp_vec  = !ir[16];
								end
							end
						endcase
					end

					if (agu_p_we && agu_p_reg[5:3] == 3'b010) begin
						r_mem_we = 1'b1;
						agu_p_we <= 1'b0;
					end

					if (rw_en) begin
						cpu_write_reg(rw_dst, mv_data, rw_ind);
						if (rw_dst[5:3] == 3'b001) begin
							mv_acc_en = 1'b1;
							mv_acc_b  = rw_dst[0];
							case (rw_dst[2:1])
								2'd0: mv_acc_mode = 3'd2; // A0 / B0
								2'd1: mv_acc_mode = 3'd3; // A2 / B2
								2'd2: mv_acc_mode = 3'd1; // A1 / B1
								2'd3: mv_acc_mode = 3'd0; // A  / B
							endcase
						end
						else if (rw_dst == REG_SP) begin
							stk2_mode <= 2'd2;
							go_stk2   = 1'b1;
						end
						else if (rw_dst == REG_SSH) begin
							stk_h_we  = (sp_inc1[3:0] != 4'd0);
							stk_wa    = sp_inc1[3:0];
							stk_h_wd  = mv_data[15:0];
							stk2_mode <= 2'd3;
							go_stk2   = 1'b1;
						end
						else if (rw_dst == REG_SSL) begin
							stk_wa   = stk_pop ? sp_dec1[3:0] : sp[3:0];
							stk_l_we = (stk_wa != 4'd0);
							stk_l_wd = mv_data[15:0];
							if (stk_pop) ssl <= (stk_wa == 4'd0) ? 16'd0 : mv_data[15:0];
						end
						if (!rw_ind) begin
							if (rw_dst[5:3] == 3'b010)      r_mem_we = 1'b1;
							else if (rw_dst[5:3] == 3'b011) n_mem_we = 1'b1;
							else if (rw_dst[5:3] == 3'b100) m_mem_we = 1'b1;
						end
					end

					// Single shared 56-bit Move-to-Accumulator formatter
					cur_acc = mv_acc_b ? acc_b_in : acc_a_in;
					oth_acc = mv_acc_b ? acc_a_in : acc_b_in;
					case (mv_acc_mode)
						3'd0:    mv_acc56 = {{8{mv_data[23]}}, mv_data, 24'd0};
						3'd1:    mv_acc56 = {cur_acc[55:48], mv_data, cur_acc[23:0]};
						3'd2:    mv_acc56 = {cur_acc[55:48], cur_acc[47:24], mv_data};
						3'd3:    mv_acc56 = {mv_data[7:0], cur_acc[47:0]};
						3'd4:    mv_acc56 = {(ir[19] ? {8{x_rd_val[23]}} : cur_acc[55:48]), x_rd_val, y_rd_val};
						3'd5:    mv_acc56 = {{8{y_rd_val[23]}}, y_rd_val, 24'd0};
						3'd6:    mv_acc56 = oth_acc;
						default: mv_acc56 = {{8{xy_reg_q[23]}}, xy_reg_q, 24'd0};
					endcase

					if (mv_acc_en && !mv_acc_b)          {reg_a2, reg_a1, reg_a0} <= mv_acc56;
					else if (x_acc_en && !x_acc_b)       {reg_a2, reg_a1, reg_a0} <= {{8{x_rd_val[23]}}, x_rd_val, 24'd0};
					else if (alu_acc_en && !alu_out[72]) {reg_a2, reg_a1, reg_a0} <= alu_out[71:16];

					if (mv_acc_en && mv_acc_b)           {reg_b2, reg_b1, reg_b0} <= mv_acc56;
					else if (x_acc_en && x_acc_b)        {reg_b2, reg_b1, reg_b0} <= {{8{x_rd_val[23]}}, x_rd_val, 24'd0};
					else if (alu_acc_en && alu_out[72])  {reg_b2, reg_b1, reg_b0} <= alu_out[71:16];

					//--------------------------------------------------------
					// Post-Execute PC, Subroutine Stack, REP, DO & Interrupts
					//--------------------------------------------------------
					if (is_call_vec) begin
						stk_push = 1'b1;
						stk_pl   = next_sr;
						if (int_in_vec) begin
							// Long interrupt formed by JSR/JScc/JSSET/JSCLR in vector
							stk_ph = int_save_pc;
							sr <= (next_sr & ~16'hAF00) | {6'd0, int_ipl_new, 8'd0};
							int_in_vec  <= 1'b0;
							int_holdoff <= 1'b1;
						end
						else begin
							stk_ph = next_pc;
						end
					end
					else if (is_jmp_vec && int_in_vec) begin
						sr <= (next_sr & ~16'hAF00) | {6'd0, int_ipl_new, 8'd0};
						int_in_vec  <= 1'b0;
						int_holdoff <= 1'b1;
					end

					if (pc_jumped) begin
						next_pc = jmp_tgt;
					end

					// REP loop repeat handling (only on the repeated instruction, not REP itself)
					if (loop_rep) begin
						if ((lc - 16'd1) != 16'd0) begin
							lc      <= lc - 16'd1;
							next_pc = pc;
						end
						else begin
							loop_rep <= 1'b0;
							lc       <= lc_save;
						end
					end

					// Fast interrupt completion or DO hardware loop end check
					if (int_in_vec && !is_call_vec && !is_jmp_vec && (next_pc >= int_vec_end)) begin
						pc          <= int_save_pc;
						int_in_vec  <= 1'b0;
						int_holdoff <= 1'b1;
					end
					else if (!int_in_vec && !loop_rep && sr[SR_LF] &&
					         !(!ir_illegal && ir[23:16] == 8'h06 && !ir[5]) && (ir != 24'h00008C) &&
					         (next_pc == (la + 16'd1))) begin
						if (lc == 16'd1) begin
							sr[SR_LF]  <= ssl[SR_LF];
							stk_pop    = 1'b1;
							stk_pop_do = 1'b1;
							stk2_mode  <= 2'd0;
							go_stk2    = 1'b1;
							pc         <= next_pc;
						end
						else begin
							lc <= lc - 16'd1;
							pc <= ssh;
						end
					end
					else begin
						pc <= next_pc;
					end

					// 2nd store cycle for dual X+Y writes (L: or PM_8 X+Y) / 2nd stack cycle
					if (wr_wb2_en) begin
						wb2_addr  <= wb2_y_addr;
						wb2_data  <= wb2_y_data;
						pend_stk2 <= go_stk2;
						cstate    <= C_WB2;
					end
					else if (go_stk2) begin
						cstate <= C_STK2;
					end
					else begin
						cstate <= C_FETCH;
					end
				end

				C_WB2: begin
					if (pend_stk2) begin
						pend_stk2 <= 1'b0;
						cstate    <= C_STK2;
					end
					else begin
						cstate <= C_FETCH;
					end
				end

				C_STK2: begin
					if (!stk2_rdy && (stk2_mode != 2'd1)) begin
						stk2_rdy <= 1'b1;
					end else begin
						stk2_rdy <= 1'b0;
						case (stk2_mode)
							2'd0: stk_pop = 1'b1;
							2'd1: begin
								stk_push = 1'b1;
								stk_ph   = pc;
								stk_pl   = {stk2_lf, sr[14:0]};
							end
							2'd2: begin
								ssh <= stk_rh;
								ssl <= stk_rl;
							end
							2'd3: begin
								ssl <= stk_rl;
							end
						endcase
						cstate <= C_FETCH;
					end
				end

				default: cstate <= C_FETCH;
			endcase

			// Single shared hardware stack push/pop across C_EXEC and C_STK2
			if (stk_push) begin
				nse_t = sp[4] | sp_inc1[4];
				if (!sp[4] && sp_inc1[4]) pend_stk_err <= 1'b1;
				sp       <= {sp[5], nse_t, sp_inc1[3:0]};
				ssh      <= (sp_inc1[3:0] != 4'd0) ? stk_ph : 16'd0;
				ssl      <= (sp_inc1[3:0] != 4'd0) ? stk_pl : 16'd0;
				stk_h_we = (sp_inc1[3:0] != 4'd0);
				stk_l_we = (sp_inc1[3:0] != 4'd0);
				stk_wa   = sp_inc1[3:0];
				stk_h_wd = stk_ph;
				stk_l_wd = stk_pl;
			end
			else if (stk_pop) begin
				if (!sp[4] && sp_dec1[4]) pend_stk_err <= 1'b1;
				sp  <= {(sp[5] | sp_dec1[4]), (sp[4] | sp_dec1[4]), sp_dec1[3:0]};
				ssh <= stk_rh;
				if (!(rw_en && rw_dst == REG_SSL)) ssl <= stk_rl;
				if (stk_pop_do) begin
					la <= stk_rh;
					lc <= stk_rl;
				end
			end

			ssi_sr        <= v_ssi_sr;
			ssi_wait_tx   <= v_wait_tx;
			ssi_wait_rx   <= v_wait_rx;
			ssi_tx_active <= v_tx_active;
			ssi_roe_seen  <= v_roe_seen;
			ssi_tue_seen  <= v_tue_seen;

			if (soft_rst_periph || !ssi_act || !ssi_crb_sckd) begin
				ssi_int_div  <= ssi_div_top;
				ssi_int_bit  <= ssi_wl_top;
				ssi_int_slot <= 5'd0;
			end
			else if (ssi_sck_tick) begin
				ssi_int_div <= ssi_div_top;
				if (ssi_int_bit == 5'd0) begin
					ssi_int_bit  <= ssi_wl_top;
					ssi_int_slot <= (ssi_int_slot >= ssi_cra_dc) ? 5'd0 : (ssi_int_slot + 5'd1);
				end
				else begin
					ssi_int_bit <= ssi_int_bit - 5'd1;
				end
			end
			else begin
				ssi_int_div <= ssi_int_div - 12'd1;
			end

			// Factored AGU MLAB staging muxes (clean 2:1 / 3:1 D-inputs + CE)
			r_use_dec = (cstate == C_DECODE || cstate == C_AGU2) && dec_ea1_rwr;
			r_use_mv  = (cstate == C_EXEC) && rw_en && !rw_ind && (rw_dst[5:3] == 3'b010);
			r_mem_wa  = r_use_dec ? ((cstate == C_AGU2) ? agu2_mode[2:0] : dec_ea1_mode[2:0]) :
			            r_use_mv  ? rw_dst[2:0] : agu_p_reg[2:0];
			r_mem_wd  = r_use_dec ? dec_ea1_rnew :
			            r_use_mv  ? mv_data[15:0] : agu_p_val;
			n_mem_wa  = (cstate == C_EXEC) ? rw_dst[2:0]   : agu_p_reg[2:0];
			n_mem_wd  = (cstate == C_EXEC) ? mv_data[15:0] : agu_p_val;
			m_mem_wa  = n_mem_wa;
			m_mem_wd  = n_mem_wd;
		end

		//--------------------------------------------------------------------
		// 5. Unified 2-Stage Double-Buffered Host Port Handshake
		//--------------------------------------------------------------------
		if (scr2_dsp_reset_n) begin
			h_tx_word = {next_txh, next_txm, next_txl};

			// Host -> DSP (host_tx -> dsp_hrx)
			if (soft_rst_periph || h_init_tx) begin
				isr_txde <= 1'b1;
				hsr_hrdf <= 1'b0;
			end
			else if (h_tx_commit && d_hrx_pop) begin
				dsp_hrx  <= h_tx_word;
				hsr_hrdf <= 1'b1;
				isr_txde <= 1'b1;
			end
			else if (h_tx_commit) begin
				if (isr_txde && !hsr_hrdf) begin
					dsp_hrx  <= h_tx_word;
					hsr_hrdf <= 1'b1;
					isr_txde <= 1'b1;
				end
				else begin
					host_tx  <= h_tx_word;
					isr_txde <= 1'b0;
				end
			end
			else if (d_hrx_pop) begin
				if (!isr_txde) begin
					dsp_hrx  <= host_tx;
					hsr_hrdf <= 1'b1;
					isr_txde <= 1'b1;
				end
				else begin
					hsr_hrdf <= 1'b0;
				end
			end

			// DSP -> Host (dsp_htx -> host_rx)
			if (soft_rst_periph || h_init_rx) begin
				hsr_htde <= 1'b1;
				isr_rxdf <= 1'b0;
			end
			else if (d_htx_push && h_rx_pop) begin
				host_rx  <= exec_wdata;
				isr_rxdf <= 1'b1;
				hsr_htde <= 1'b1;
			end
			else if (d_htx_push) begin
				if (!isr_rxdf && hsr_htde) begin
					host_rx  <= exec_wdata;
					isr_rxdf <= 1'b1;
					hsr_htde <= 1'b1;
				end
				else begin
					dsp_htx  <= exec_wdata;
					hsr_htde <= 1'b0;
				end
			end
			else if (h_rx_pop) begin
				if (!hsr_htde) begin
					host_rx  <= dsp_htx;
					isr_rxdf <= 1'b1;
					hsr_htde <= 1'b1;
				end
				else begin
					isr_rxdf <= 1'b0;
				end
			end

			if (stk_h_we) stk_h_valid[stk_wa] <= 1'b1;
			if (stk_l_we) stk_l_valid[stk_wa] <= 1'b1;
			stk_ridx_q <= stk_ridx;

			if (r_pwe) begin r_mlab[{1'b0, r_pwa}] <= r_pwd; r_valid[r_pwa] <= 1'b1; end
			r_pwe <= r_mem_we;
			if (r_mem_we) begin r_pwa <= r_mem_wa; r_pwd <= r_mem_wd; end

			if (n_pwe) begin n_mlab[{1'b0, n_pwa}] <= n_pwd; n_valid[n_pwa] <= 1'b1; end
			n_pwe <= n_mem_we;
			if (n_mem_we) begin n_pwa <= n_mem_wa; n_pwd <= n_mem_wd; end

			if (m_pwe) begin m_mlab[{1'b0, m_pwa}] <= m_pwd; m_valid[m_pwa] <= 1'b1; end
			m_pwe <= m_mem_we;
			if (m_mem_we) begin m_pwa <= m_mem_wa; m_pwd <= m_mem_wd; end
		end
	end

	if (!reset && scr2_dsp_reset_n) begin
		if (stk_h_we) stack_ram_h[stk_wa] <= stk_h_wd;
		if (stk_l_we) stack_ram_l[stk_wa] <= stk_l_wd;
	end
	stk_qh <= stack_ram_h[stk_ridx];
	stk_ql <= stack_ram_l[stk_ridx];
end

endmodule
