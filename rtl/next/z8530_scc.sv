//============================================================================
// Z8530 SCC (Serial Communications Controller) - Synthesizable Verilog Model
//
// Single-clock + strobe-enabled adaptation for NeXT_MiSTer (derived from
// Apple-Lisa_MiSTer / NeXT-Color_MiSTer z8530_scc.sv):
//   - Dual independent full-duplex channels (A and B)
//   - Asynchronous mode (5/6/7/8 data bits, odd/even/no parity, 1/1.5/2 stop)
//   - Programmable 16-bit BRG per channel with runtime PCLK / RTxC source
//     selection via WR14[1], plus direct RTxC clocking (WR11 clock source 00)
//   - x1, x16, x32, x64 clock modes (WR4[7:6])
//   - Local loopback (WR14[4]), Send Break (WR5[4]), RX Break detect (RR0[7])
//   - 4-byte RX FIFO and 1-byte/4-byte TX buffer (TX_DATASHEET)
//   - Z8530 interrupt pending (RR3), status-modified vector (RR2B), MIE (WR9)
//   - W/REQ DMA request outputs for TX (WR1[7:5]=110) and RX (WR1[7:5]=111)
//============================================================================

module z8530_scc #(
    parameter SOFT_RESET_EN        = 1,
    parameter RR8_CTRL_POP         = 1,
    parameter BRG_SRC_A            = 0,
    parameter BRG_SRC_B            = 1,
    parameter UNIPLUS_BAUD_PATCH_B = 0,
    parameter AUTO_ENABLES_EN      = 1,
    parameter RTXC_XTAL_FULLRATE_A = 1,
    parameter RTXC_XTAL_FULLRATE_B = 1,
    parameter BRG_SRC_RUNTIME      = 1,
    parameter SHARED_WR2_WR9_B     = 1,
    parameter IP_DATASHEET         = 1,
    parameter TX_DATASHEET         = 1,
    parameter SINGLE_CLOCK         = 1,
    parameter SINGLE_PULSE_BUS     = 1
) (
    input  wire        clk,
    input  wire        pclk,
    input  wire        sclk,
    input  wire        pclk_en,
    input  wire        sclk_en,
    input  wire        rtxca_en,
    input  wire        rtxcb_en,
    input  wire        reset_n,
    input  wire        ext_hard_rst,

    // CPU / DMA register interface
    input  wire        cs_n,
    input  wire        rd_n,
    input  wire        wr_n,
    input  wire        a_b,           // 1 = Channel A, 0 = Channel B
    input  wire        d_c,           // 1 = Data, 0 = Control
    input  wire [7:0]  data_in,
    output reg  [7:0]  data_out,
    output wire        data_oe,

    // Interrupt & W/REQ DMA requests
    output wire        int_n,
    input  wire        intack_n,
    output wire        dma_tx_req_a,
    output wire        dma_tx_req_b,
    output wire        dma_rx_req_a,
    output wire        dma_rx_req_b,

    // Channel A Serial Interface
    input  wire        rxca,
    input  wire        txca,
    input  wire        rxda,
    output wire        txda,
    input  wire        ctsa_n,
    input  wire        dcda_n,
    input  wire        synca_n,
    output wire        rtsa_n,
    output wire        dtra_n,

    // Channel B Serial Interface
    input  wire        rxcb,
    input  wire        txcb,
    input  wire        rxdb,
    output wire        txdb,
    input  wire        ctsb_n,
    input  wire        dcdb_n,
    input  wire        syncb_n,
    output wire        rtsb_n,
    output wire        dtrb_n
);

localparam TX_IDLE   = 3'd0;
localparam TX_START  = 3'd1;
localparam TX_DATA   = 3'd2;
localparam TX_PARITY = 3'd3;
localparam TX_STOP1  = 3'd4;
localparam TX_STOP2  = 3'd5;

localparam RX_IDLE   = 3'd0;
localparam RX_START  = 3'd1;
localparam RX_DATA   = 3'd2;
localparam RX_PARITY = 3'd3;
localparam RX_STOP   = 3'd4;

localparam [7:0] BREAK_THRESHOLD = 8'd176;

reg [3:0] reg_ptr_a, reg_ptr_b;
reg       rts_hold_a, rts_hold_b;
reg       rx_rts_throttled_a, rx_rts_throttled_b;

reg [7:0] wr0_a, wr1_a, wr2_a, wr3_a, wr4_a, wr5_a, wr6_a, wr7_a;
reg [7:0] wr9_a, wr10_a, wr11_a, wr12_a, wr13_a, wr14_a, wr15_a;

reg [7:0] wr0_b, wr1_b, wr3_b, wr4_b, wr5_b, wr6_b, wr7_b;
reg [7:0] wr10_b, wr11_b, wr12_b, wr13_b, wr14_b, wr15_b;

wire [7:0] rr0_a, rr0_b;
wire [7:0] rr1_a, rr1_b;
wire [7:0] rr2_a, rr2_b;
wire [7:0] rr3_a;
wire [7:0] rr8_a, rr8_b;
wire [7:0] rr10_a, rr10_b;
wire [7:0] rr12_a, rr12_b;
wire [7:0] rr13_a, rr13_b;
wire [7:0] rr15_a, rr15_b;

reg rx_int_pend_a, rx_int_pend_b;
reg tx_int_pend_a, tx_int_pend_b;
reg ext_int_pend_a, ext_int_pend_b;

reg [16:0] brg_counter_a, brg_counter_b;
reg        brg_out_a, brg_out_b;

reg [2:0]  tx_state_a, tx_state_b;
reg [7:0]  tx_shift_a, tx_shift_b;
reg        tx_par_a, tx_par_b;
reg [3:0]  tx_bit_cnt_a, tx_bit_cnt_b;
reg [5:0]  tx_sample_cnt_a, tx_sample_cnt_b;
reg        tx_out_a, tx_out_b;
reg        tx_active_a, tx_active_b;
reg        tx_byte_grab_a, tx_byte_grab_b;

reg [2:0]  rx_state_a, rx_state_b;
reg [7:0]  rx_shift_a, rx_shift_b;
reg [3:0]  rx_bit_cnt_a, rx_bit_cnt_b;
reg [5:0]  rx_sample_cnt_a, rx_sample_cnt_b;

reg        break_a_s, break_b_s;
reg [7:0]  break_cnt_a, break_cnt_b;

reg        rx_overrun_a, rx_overrun_b;
reg        rx_framing_err_a, rx_framing_err_b;
reg        rx_parity_err_a, rx_parity_err_b;

reg [2:0]  rxca_sync_s, rxcb_sync_s, txca_sync_s, txcb_sync_s;
reg [2:0]  rxda_sync_s, rxdb_sync_s;
reg [2:0]  ctsa_sync, ctsb_sync, dcda_sync, dcdb_sync;
reg [2:0]  synca_sync, syncb_sync;

//----------------------------------------------------------------------------
// Bus control strobes
//----------------------------------------------------------------------------
wire chip_sel = ~cs_n;
wire read_en  = chip_sel & ~rd_n;
reg  read_en_s0;
reg  wr_cmd_s0;
wire wr_cmd_n   = wr_n | cs_n;
wire wr_cmd_n_p = ~(~wr_cmd_n & wr_cmd_s0);

wire write_en  = (SINGLE_PULSE_BUS != 0) ? (chip_sel & ~wr_n) : (chip_sel & ~wr_cmd_n_p);
wire read_done = (SINGLE_PULSE_BUS != 0) ? read_en : (!read_en && read_en_s0);

assign data_oe = read_en;

always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
        read_en_s0 <= 1'b0;
        wr_cmd_s0  <= 1'b1;
    end else begin
        read_en_s0 <= read_en;
        wr_cmd_s0  <= wr_cmd_n;
    end
end

assign rtsa_n = ~((wr5_a[1] | rts_hold_a) & ~rx_rts_throttled_a);
assign dtra_n = ~wr5_a[7];
assign rtsb_n = ~((wr5_b[1] | rts_hold_b) & ~rx_rts_throttled_b);
assign dtrb_n = ~wr5_b[7];

assign txda = wr5_a[4] ? 1'b0 : tx_out_a;
assign txdb = wr5_b[4] ? 1'b0 : tx_out_b;

//----------------------------------------------------------------------------
// Software & clock-select hard reset (WR9[7:6] / clksel[7] falling edge)
//----------------------------------------------------------------------------
wire wr9_write_evt = (SOFT_RESET_EN != 0) && write_en && !d_c &&
                     (( a_b && reg_ptr_a == 4'd9) ||
                      (!a_b && reg_ptr_b == 4'd9 && SHARED_WR2_WR9_B != 0));
wire force_hw_cmd  = ext_hard_rst || (wr9_write_evt && (data_in[7:6] == 2'b11));
wire chreset_a_cmd = force_hw_cmd || (wr9_write_evt && (data_in[7:6] == 2'b10));
wire chreset_b_cmd = force_hw_cmd || (wr9_write_evt && (data_in[7:6] == 2'b01));

wire error_reset_cmd_a = write_en &&  a_b && !d_c && (reg_ptr_a == 4'd0) && (data_in[5:3] == 3'b110);
wire error_reset_cmd_b = write_en && !a_b && !d_c && (reg_ptr_b == 4'd0) && (data_in[5:3] == 3'b110);

//----------------------------------------------------------------------------
// Serial clock strobes & pin synchronizers
//----------------------------------------------------------------------------
wire brg_en_src_a = (BRG_SRC_RUNTIME != 0) ? (wr14_a[1] ? pclk_en : rtxca_en) :
                    (BRG_SRC_A != 0) ? sclk_en : pclk_en;
wire brg_en_src_b = (BRG_SRC_RUNTIME != 0) ? (wr14_b[1] ? pclk_en : rtxcb_en) :
                    (BRG_SRC_B != 0) ? sclk_en : pclk_en;

// Pin sampling strobe runs at the channel's active serial base rate
wire sample_en_a = (RTXC_XTAL_FULLRATE_A != 0 && (wr11_a[6:5] == 2'b00 || wr11_a[4:3] == 2'b00))
                   ? rtxca_en : brg_en_src_a;
wire sample_en_b = (RTXC_XTAL_FULLRATE_B != 0 && (wr11_b[6:5] == 2'b00 || wr11_b[4:3] == 2'b00))
                   ? rtxcb_en : brg_en_src_b;

always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
        rxca_sync_s <= 3'b000;
        txca_sync_s <= 3'b000;
        rxda_sync_s <= 3'b111;
        rxcb_sync_s <= 3'b000;
        txcb_sync_s <= 3'b000;
        rxdb_sync_s <= 3'b111;
        ctsa_sync   <= 3'b111;
        ctsb_sync   <= 3'b111;
        dcda_sync   <= 3'b111;
        dcdb_sync   <= 3'b111;
        synca_sync  <= 3'b111;
        syncb_sync  <= 3'b111;
    end else begin
        if (SINGLE_CLOCK != 0 || pclk_en) begin
            rxca_sync_s <= {rxca_sync_s[1:0], rxca};
            txca_sync_s <= {txca_sync_s[1:0], txca};
            rxcb_sync_s <= {rxcb_sync_s[1:0], rxcb};
            txcb_sync_s <= {txcb_sync_s[1:0], txcb};
        end
        if (sample_en_a) begin
            rxda_sync_s <= {rxda_sync_s[1:0], rxda};
        end
        if (sample_en_b) begin
            rxdb_sync_s <= {rxdb_sync_s[1:0], rxdb};
        end
        ctsa_sync  <= {ctsa_sync[1:0],  wr14_a[4] ? rtsa_n : ctsa_n};
        ctsb_sync  <= {ctsb_sync[1:0],  wr14_b[4] ? rtsb_n : ctsb_n};
        dcda_sync  <= {dcda_sync[1:0],  wr14_a[4] ? dtra_n : dcda_n};
        dcdb_sync  <= {dcdb_sync[1:0],  wr14_b[4] ? dtrb_n : dcdb_n};
        synca_sync <= {synca_sync[1:0], synca_n};
        syncb_sync <= {syncb_sync[1:0], syncb_n};
    end
end

wire trxc_sample_en = (SINGLE_CLOCK != 0) ? 1'b1 : pclk_en;
wire rxca_tick = trxc_sample_en && (rxca_sync_s[2:1] == 2'b01);
wire txca_tick = trxc_sample_en && (txca_sync_s[2:1] == 2'b01);
wire rxcb_tick = trxc_sample_en && (rxcb_sync_s[2:1] == 2'b01);
wire txcb_tick = trxc_sample_en && (txcb_sync_s[2:1] == 2'b01);

//----------------------------------------------------------------------------
// Baud Rate Generators: baud = f_src / (2 * (TC + 2) * ClockMode)
//----------------------------------------------------------------------------
wire        brg_enabled_a = wr14_a[0];
wire [16:0] brg_reload_a  = {1'b0, wr13_a, wr12_a} + 17'd1;

wire        brg_enabled_b     = wr14_b[0];
wire [15:0] brg_divisor_b_raw = {wr13_b, wr12_b};
wire [15:0] brg_divisor_b     = (UNIPLUS_BAUD_PATCH_B != 0 && brg_divisor_b_raw == 16'h000B)
                                ? 16'h000A : brg_divisor_b_raw;
wire [16:0] brg_reload_b      = {1'b0, brg_divisor_b} + 17'd1;

reg brg_tick_a, brg_tick_b;
wire brg_zc_a_pulse = !chreset_a_cmd && brg_en_src_a && brg_enabled_a && (brg_counter_a == 17'd0);
wire brg_zc_b_pulse = !chreset_b_cmd && brg_en_src_b && brg_enabled_b && (brg_counter_b == 17'd0);

always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
        brg_counter_a <= 17'd0;
        brg_out_a     <= 1'b0;
        brg_tick_a    <= 1'b0;
    end else begin
        brg_tick_a <= 1'b0;
        if (chreset_a_cmd) begin
            brg_counter_a <= 17'd0;
            brg_out_a     <= 1'b0;
        end else if (brg_en_src_a && brg_enabled_a) begin
            if (brg_counter_a == 17'd0) begin
                brg_counter_a <= brg_reload_a;
                brg_out_a     <= ~brg_out_a;
                brg_tick_a    <= ~brg_out_a; // 1-clk pulse on 0 -> 1 rising edge
            end else begin
                brg_counter_a <= brg_counter_a - 1'b1;
            end
        end
    end
end

always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
        brg_counter_b <= 17'd0;
        brg_out_b     <= 1'b0;
        brg_tick_b    <= 1'b0;
    end else begin
        brg_tick_b <= 1'b0;
        if (chreset_b_cmd) begin
            brg_counter_b <= 17'd0;
            brg_out_b     <= 1'b0;
        end else if (brg_en_src_b && brg_enabled_b) begin
            if (brg_counter_b == 17'd0) begin
                brg_counter_b <= brg_reload_b;
                brg_out_b     <= ~brg_out_b;
                brg_tick_b    <= ~brg_out_b;
            end else begin
                brg_counter_b <= brg_counter_b - 1'b1;
            end
        end
    end
end

//----------------------------------------------------------------------------
// Per-channel TX/RX 1-cycle bit-sample strobes
//----------------------------------------------------------------------------
wire tx_step_a = (wr11_a[4:3] == 2'b10) ? brg_tick_a :
                 ((RTXC_XTAL_FULLRATE_A != 0) && (wr11_a[4:3] == 2'b00)) ? rtxca_en : txca_tick;
wire rx_step_a = (wr11_a[6:5] == 2'b10) ? brg_tick_a :
                 ((RTXC_XTAL_FULLRATE_A != 0) && (wr11_a[6:5] == 2'b00)) ? rtxca_en : rxca_tick;

wire tx_step_b = (wr11_b[4:3] == 2'b10) ? brg_tick_b :
                 ((RTXC_XTAL_FULLRATE_B != 0) && (wr11_b[4:3] == 2'b00)) ? rtxcb_en : txcb_tick;
wire rx_step_b = (wr11_b[6:5] == 2'b10) ? brg_tick_b :
                 ((RTXC_XTAL_FULLRATE_B != 0) && (wr11_b[6:5] == 2'b00)) ? rtxcb_en : rxcb_tick;

// Auto-Enables (WR3[5])
wire auto_en_a     = (AUTO_ENABLES_EN != 0) && wr3_a[5];
wire auto_en_b     = (AUTO_ENABLES_EN != 0) && wr3_b[5];
wire tx_cts_ok_a   = ~auto_en_a | ~ctsa_sync[2];
wire tx_cts_ok_b   = ~auto_en_b | ~ctsb_sync[2];
wire rx_dcd_ok_a   = ~auto_en_a | ~dcda_sync[2];
wire rx_dcd_ok_b   = ~auto_en_b | ~dcdb_sync[2];

function [3:0] get_char_bits;
    input [1:0] sel_bits;
    begin
        case (sel_bits)
            2'b00: get_char_bits = 4'd5;
            2'b01: get_char_bits = 4'd7;
            2'b10: get_char_bits = 4'd6;
            2'b11: get_char_bits = 4'd8;
        endcase
    end
endfunction

function calc_tx_parity;
    input [7:0] d;
    input [1:0] sel_bits;
    input       even_p;
    reg   [7:0] m;
    begin
        case (sel_bits)
            2'b00: m = {3'b000, d[4:0]};
            2'b01: m = {1'b0,   d[6:0]};
            2'b10: m = {2'b00,  d[5:0]};
            2'b11: m = d;
        endcase
        calc_tx_parity = (^m) ^ (~even_p);
    end
endfunction

function [5:0] get_clk_mult;
    input [1:0] mode;
    begin
        case (mode)
            2'b00: get_clk_mult = 6'd0;
            2'b01: get_clk_mult = 6'd15;
            2'b10: get_clk_mult = 6'd31;
            2'b11: get_clk_mult = 6'd63;
        endcase
    end
endfunction

function [5:0] get_start_sample;
    input [1:0] mode;
    begin
        case (mode)
            2'b00: get_start_sample = 6'd0;
            2'b01: get_start_sample = 6'd7;
            2'b10: get_start_sample = 6'd15;
            2'b11: get_start_sample = 6'd31;
        endcase
    end
endfunction

//----------------------------------------------------------------------------
// TX & RX FIFOs (4-deep, 8-bit)
//----------------------------------------------------------------------------
wire       tx_fifo_wen_a = write_en &&  a_b && (d_c || (reg_ptr_a == 4'd8));
wire       tx_fifo_wen_b = write_en && !a_b && (d_c || (reg_ptr_b == 4'd8));
wire       tx_fifo_wfull_a,  tx_fifo_wfull_b;
wire       tx_fifo_wempty_a, tx_fifo_wempty_b;
wire [7:0] tx_fifo_rdata_a,  tx_fifo_rdata_b;
wire       tx_fifo_rempty_a, tx_fifo_rempty_b;
reg        tx_fifo_ren_a,    tx_fifo_ren_b;

reg  [7:0] rx_fifo_wdata_a, rx_fifo_wdata_b;
reg        rx_fifo_wen_a,   rx_fifo_wen_b;
wire       rx_fifo_wfull_a,  rx_fifo_wfull_b;
wire       rx_fifo_rempty_a, rx_fifo_rempty_b;
wire       rx_fifo_rhigh_a,  rx_fifo_rhigh_b;
wire       rx_fifo_rlow_a,   rx_fifo_rlow_b;
wire [7:0] rx_fifo_rdata_a,  rx_fifo_rdata_b;

wire rx_fifo_ren_a = read_done &&  a_b &&
                     (d_c || (RR8_CTRL_POP != 0 && !d_c && reg_ptr_a == 4'd8)) &&
                     !rx_fifo_rempty_a;
wire rx_fifo_ren_b = read_done && !a_b &&
                     (d_c || (RR8_CTRL_POP != 0 && !d_c && reg_ptr_b == 4'd8)) &&
                     !rx_fifo_rempty_b;

//----------------------------------------------------------------------------
// TX State Machines (Channels A & B)
//----------------------------------------------------------------------------
wire [3:0] tx_char_bits_a = get_char_bits(wr5_a[6:5]);
wire [5:0] clk_mult_a     = get_clk_mult(wr4_a[7:6]);
wire       two_stop_a     = (wr4_a[3:2] == 2'b11);

always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
        tx_state_a      <= TX_IDLE;
        tx_shift_a      <= 8'hFF;
        tx_par_a        <= 1'b0;
        tx_bit_cnt_a    <= 4'd0;
        tx_sample_cnt_a <= 6'd0;
        tx_out_a        <= 1'b1;
        tx_active_a     <= 1'b0;
        tx_byte_grab_a  <= 1'b0;
        tx_fifo_ren_a   <= 1'b0;
    end else begin
        tx_fifo_ren_a  <= 1'b0;
        tx_byte_grab_a <= 1'b0;
        if (chreset_a_cmd) begin
            tx_state_a      <= TX_IDLE;
            tx_shift_a      <= 8'hFF;
            tx_bit_cnt_a    <= 4'd0;
            tx_sample_cnt_a <= 6'd0;
            tx_out_a        <= 1'b1;
            tx_active_a     <= 1'b0;
        end else if (tx_step_a && (wr5_a[3] || (TX_DATASHEET != 0 && tx_state_a != TX_IDLE))) begin
            case (tx_state_a)
                TX_IDLE: begin
                    tx_out_a        <= 1'b1;
                    tx_active_a     <= 1'b0;
                    tx_sample_cnt_a <= 6'd0;
                    if (!tx_fifo_rempty_a && tx_cts_ok_a) begin
                        tx_shift_a     <= tx_fifo_rdata_a;
                        tx_par_a       <= calc_tx_parity(tx_fifo_rdata_a, wr5_a[6:5], wr4_a[1]);
                        tx_fifo_ren_a  <= 1'b1;
                        tx_byte_grab_a <= 1'b1;
                        tx_state_a     <= TX_START;
                        tx_active_a    <= 1'b1;
                    end
                end
                TX_START: begin
                    tx_out_a        <= 1'b0;
                    tx_sample_cnt_a <= tx_sample_cnt_a + 1'b1;
                    if (tx_sample_cnt_a == clk_mult_a) begin
                        tx_bit_cnt_a    <= 4'd0;
                        tx_sample_cnt_a <= 6'd0;
                        tx_state_a      <= TX_DATA;
                    end
                end
                TX_DATA: begin
                    tx_out_a        <= tx_shift_a[0];
                    tx_sample_cnt_a <= tx_sample_cnt_a + 1'b1;
                    if (tx_sample_cnt_a == clk_mult_a) begin
                        tx_shift_a      <= {1'b0, tx_shift_a[7:1]};
                        tx_bit_cnt_a    <= tx_bit_cnt_a + 1'b1;
                        tx_sample_cnt_a <= 6'd0;
                        if (tx_bit_cnt_a == tx_char_bits_a - 1'b1)
                            tx_state_a <= wr4_a[0] ? TX_PARITY : TX_STOP1;
                    end
                end
                TX_PARITY: begin
                    tx_out_a        <= tx_par_a;
                    tx_sample_cnt_a <= tx_sample_cnt_a + 1'b1;
                    if (tx_sample_cnt_a == clk_mult_a) begin
                        tx_sample_cnt_a <= 6'd0;
                        tx_state_a      <= TX_STOP1;
                    end
                end
                TX_STOP1: begin
                    tx_out_a        <= 1'b1;
                    tx_sample_cnt_a <= tx_sample_cnt_a + 1'b1;
                    if (tx_sample_cnt_a == clk_mult_a) begin
                        tx_sample_cnt_a <= 6'd0;
                        tx_state_a      <= two_stop_a ? TX_STOP2 : TX_IDLE;
                        if (!two_stop_a) tx_active_a <= 1'b0;
                    end
                end
                TX_STOP2: begin
                    tx_out_a        <= 1'b1;
                    tx_sample_cnt_a <= tx_sample_cnt_a + 1'b1;
                    if (tx_sample_cnt_a == clk_mult_a) begin
                        tx_sample_cnt_a <= 6'd0;
                        tx_state_a      <= TX_IDLE;
                        tx_active_a     <= 1'b0;
                    end
                end
                default: tx_state_a <= TX_IDLE;
            endcase
        end
    end
end

wire [3:0] tx_char_bits_b = get_char_bits(wr5_b[6:5]);
wire [5:0] clk_mult_b     = get_clk_mult(wr4_b[7:6]);
wire       two_stop_b     = (wr4_b[3:2] == 2'b11);

always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
        tx_state_b      <= TX_IDLE;
        tx_shift_b      <= 8'hFF;
        tx_par_b        <= 1'b0;
        tx_bit_cnt_b    <= 4'd0;
        tx_sample_cnt_b <= 6'd0;
        tx_out_b        <= 1'b1;
        tx_active_b     <= 1'b0;
        tx_byte_grab_b  <= 1'b0;
        tx_fifo_ren_b   <= 1'b0;
    end else begin
        tx_fifo_ren_b  <= 1'b0;
        tx_byte_grab_b <= 1'b0;
        if (chreset_b_cmd) begin
            tx_state_b      <= TX_IDLE;
            tx_shift_b      <= 8'hFF;
            tx_bit_cnt_b    <= 4'd0;
            tx_sample_cnt_b <= 6'd0;
            tx_out_b        <= 1'b1;
            tx_active_b     <= 1'b0;
        end else if (tx_step_b && (wr5_b[3] || (TX_DATASHEET != 0 && tx_state_b != TX_IDLE))) begin
            case (tx_state_b)
                TX_IDLE: begin
                    tx_out_b        <= 1'b1;
                    tx_active_b     <= 1'b0;
                    tx_sample_cnt_b <= 6'd0;
                    if (!tx_fifo_rempty_b && tx_cts_ok_b) begin
                        tx_shift_b     <= tx_fifo_rdata_b;
                        tx_par_b       <= calc_tx_parity(tx_fifo_rdata_b, wr5_b[6:5], wr4_b[1]);
                        tx_fifo_ren_b  <= 1'b1;
                        tx_byte_grab_b <= 1'b1;
                        tx_state_b     <= TX_START;
                        tx_active_b    <= 1'b1;
                    end
                end
                TX_START: begin
                    tx_out_b        <= 1'b0;
                    tx_sample_cnt_b <= tx_sample_cnt_b + 1'b1;
                    if (tx_sample_cnt_b == clk_mult_b) begin
                        tx_bit_cnt_b    <= 4'd0;
                        tx_sample_cnt_b <= 6'd0;
                        tx_state_b      <= TX_DATA;
                    end
                end
                TX_DATA: begin
                    tx_out_b        <= tx_shift_b[0];
                    tx_sample_cnt_b <= tx_sample_cnt_b + 1'b1;
                    if (tx_sample_cnt_b == clk_mult_b) begin
                        tx_shift_b      <= {1'b0, tx_shift_b[7:1]};
                        tx_bit_cnt_b    <= tx_bit_cnt_b + 1'b1;
                        tx_sample_cnt_b <= 6'd0;
                        if (tx_bit_cnt_b == tx_char_bits_b - 1'b1)
                            tx_state_b <= wr4_b[0] ? TX_PARITY : TX_STOP1;
                    end
                end
                TX_PARITY: begin
                    tx_out_b        <= tx_par_b;
                    tx_sample_cnt_b <= tx_sample_cnt_b + 1'b1;
                    if (tx_sample_cnt_b == clk_mult_b) begin
                        tx_sample_cnt_b <= 6'd0;
                        tx_state_b      <= TX_STOP1;
                    end
                end
                TX_STOP1: begin
                    tx_out_b        <= 1'b1;
                    tx_sample_cnt_b <= tx_sample_cnt_b + 1'b1;
                    if (tx_sample_cnt_b == clk_mult_b) begin
                        tx_sample_cnt_b <= 6'd0;
                        tx_state_b      <= two_stop_b ? TX_STOP2 : TX_IDLE;
                        if (!two_stop_b) tx_active_b <= 1'b0;
                    end
                end
                TX_STOP2: begin
                    tx_out_b        <= 1'b1;
                    tx_sample_cnt_b <= tx_sample_cnt_b + 1'b1;
                    if (tx_sample_cnt_b == clk_mult_b) begin
                        tx_sample_cnt_b <= 6'd0;
                        tx_state_b      <= TX_IDLE;
                        tx_active_b     <= 1'b0;
                    end
                end
                default: tx_state_b <= TX_IDLE;
            endcase
        end
    end
end

//----------------------------------------------------------------------------
// RX BREAK detector & RX State Machines (Channels A & B)
//----------------------------------------------------------------------------
wire rx_data_a = wr14_a[4] ? (wr5_a[4] ? 1'b0 : tx_out_a) : rxda_sync_s[2];
wire rx_data_b = wr14_b[4] ? (wr5_b[4] ? 1'b0 : tx_out_b) : rxdb_sync_s[2];

always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
        break_a_s   <= 1'b0;
        break_cnt_a <= 8'd0;
        break_b_s   <= 1'b0;
        break_cnt_b <= 8'd0;
    end else begin
        if (chreset_a_cmd) begin
            break_a_s   <= 1'b0;
            break_cnt_a <= 8'd0;
        end else begin
            if (wr3_a[0]) begin
                if (rx_data_a) begin
                    break_cnt_a <= 8'd0;
                    break_a_s   <= 1'b0;
                end else if (rx_step_a) begin
                    if (break_cnt_a == BREAK_THRESHOLD - 1'b1)
                        break_a_s <= 1'b1;
                    if (break_cnt_a < BREAK_THRESHOLD)
                        break_cnt_a <= break_cnt_a + 1'b1;
                end
            end else begin
                break_cnt_a <= 8'd0;
            end
            if (error_reset_cmd_a) break_a_s <= 1'b0;
        end

        if (chreset_b_cmd) begin
            break_b_s   <= 1'b0;
            break_cnt_b <= 8'd0;
        end else begin
            if (wr3_b[0]) begin
                if (rx_data_b) begin
                    break_cnt_b <= 8'd0;
                    break_b_s   <= 1'b0;
                end else if (rx_step_b) begin
                    if (break_cnt_b == BREAK_THRESHOLD - 1'b1)
                        break_b_s <= 1'b1;
                    if (break_cnt_b < BREAK_THRESHOLD)
                        break_cnt_b <= break_cnt_b + 1'b1;
                end
            end else begin
                break_cnt_b <= 8'd0;
            end
            if (error_reset_cmd_b) break_b_s <= 1'b0;
        end
    end
end

wire [3:0] rx_char_bits_a    = get_char_bits(wr3_a[7:6]);
wire [5:0] rx_start_sample_a = get_start_sample(wr4_a[7:6]);
wire       x1_mode_a         = (wr4_a[7:6] == 2'b00);

always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
        rx_state_a       <= RX_IDLE;
        rx_shift_a       <= 8'd0;
        rx_bit_cnt_a     <= 4'd0;
        rx_sample_cnt_a  <= 6'd0;
        rx_overrun_a     <= 1'b0;
        rx_framing_err_a <= 1'b0;
        rx_parity_err_a  <= 1'b0;
        rx_fifo_wen_a    <= 1'b0;
        rx_fifo_wdata_a  <= 8'h00;
    end else begin
        rx_fifo_wen_a <= 1'b0;
        if (chreset_a_cmd) begin
            rx_state_a       <= RX_IDLE;
            rx_shift_a       <= 8'd0;
            rx_bit_cnt_a     <= 4'd0;
            rx_sample_cnt_a  <= 6'd0;
            rx_overrun_a     <= 1'b0;
            rx_framing_err_a <= 1'b0;
            rx_parity_err_a  <= 1'b0;
        end else begin
            if (error_reset_cmd_a) begin
                rx_overrun_a     <= 1'b0;
                rx_parity_err_a  <= 1'b0;
                rx_framing_err_a <= 1'b0;
            end
            if (rx_step_a && wr3_a[0]) begin
                case (rx_state_a)
                    RX_IDLE: begin
                        rx_sample_cnt_a <= 6'd0;
                        if (!rx_data_a && rx_dcd_ok_a) begin
                            rx_state_a      <= RX_START;
                            rx_sample_cnt_a <= x1_mode_a ? 6'd0 : 6'd1;
                        end
                    end
                    RX_START: begin
                        rx_sample_cnt_a <= rx_sample_cnt_a + 1'b1;
                        if (rx_sample_cnt_a == rx_start_sample_a) begin
                            if (!rx_data_a) begin
                                rx_bit_cnt_a    <= 4'd0;
                                rx_shift_a      <= 8'd0;
                                rx_sample_cnt_a <= 6'd0;
                                rx_state_a      <= RX_DATA;
                            end else begin
                                rx_state_a <= RX_IDLE;
                            end
                        end
                    end
                    RX_DATA: begin
                        rx_sample_cnt_a <= rx_sample_cnt_a + 1'b1;
                        if (rx_sample_cnt_a == clk_mult_a) begin
                            rx_shift_a      <= {rx_data_a, rx_shift_a[7:1]};
                            rx_bit_cnt_a    <= rx_bit_cnt_a + 1'b1;
                            rx_sample_cnt_a <= 6'd0;
                            if (rx_bit_cnt_a == rx_char_bits_a - 1'b1)
                                rx_state_a <= wr4_a[0] ? RX_PARITY : RX_STOP;
                        end
                    end
                    RX_PARITY: begin
                        rx_sample_cnt_a <= rx_sample_cnt_a + 1'b1;
                        if (rx_sample_cnt_a == clk_mult_a) begin
                            if ((^rx_shift_a ^ rx_data_a) == wr4_a[1])
                                rx_parity_err_a <= 1'b1;
                            rx_sample_cnt_a <= 6'd0;
                            rx_state_a      <= RX_STOP;
                        end
                    end
                    RX_STOP: begin
                        rx_sample_cnt_a <= rx_sample_cnt_a + 1'b1;
                        if (rx_sample_cnt_a == clk_mult_a) begin
                            if (!rx_data_a) rx_framing_err_a <= 1'b1;
                            if (!rx_fifo_wfull_a) begin
                                rx_fifo_wdata_a <= rx_shift_a >> (4'd8 - rx_char_bits_a);
                                rx_fifo_wen_a   <= 1'b1;
                            end else begin
                                rx_overrun_a <= 1'b1;
                            end
                            rx_state_a <= RX_IDLE;
                        end
                    end
                    default: rx_state_a <= RX_IDLE;
                endcase
            end
        end
    end
end

wire [3:0] rx_char_bits_b    = get_char_bits(wr3_b[7:6]);
wire [5:0] rx_start_sample_b = get_start_sample(wr4_b[7:6]);
wire       x1_mode_b         = (wr4_b[7:6] == 2'b00);

always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
        rx_state_b       <= RX_IDLE;
        rx_shift_b       <= 8'd0;
        rx_bit_cnt_b     <= 4'd0;
        rx_sample_cnt_b  <= 6'd0;
        rx_overrun_b     <= 1'b0;
        rx_framing_err_b <= 1'b0;
        rx_parity_err_b  <= 1'b0;
        rx_fifo_wen_b    <= 1'b0;
        rx_fifo_wdata_b  <= 8'h00;
    end else begin
        rx_fifo_wen_b <= 1'b0;
        if (chreset_b_cmd) begin
            rx_state_b       <= RX_IDLE;
            rx_shift_b       <= 8'd0;
            rx_bit_cnt_b     <= 4'd0;
            rx_sample_cnt_b  <= 6'd0;
            rx_overrun_b     <= 1'b0;
            rx_framing_err_b <= 1'b0;
            rx_parity_err_b  <= 1'b0;
        end else begin
            if (error_reset_cmd_b) begin
                rx_overrun_b     <= 1'b0;
                rx_parity_err_b  <= 1'b0;
                rx_framing_err_b <= 1'b0;
            end
            if (rx_step_b && wr3_b[0]) begin
                case (rx_state_b)
                    RX_IDLE: begin
                        rx_sample_cnt_b <= 6'd0;
                        if (!rx_data_b && rx_dcd_ok_b) begin
                            rx_state_b      <= RX_START;
                            rx_sample_cnt_b <= x1_mode_b ? 6'd0 : 6'd1;
                        end
                    end
                    RX_START: begin
                        rx_sample_cnt_b <= rx_sample_cnt_b + 1'b1;
                        if (rx_sample_cnt_b == rx_start_sample_b) begin
                            if (!rx_data_b) begin
                                rx_bit_cnt_b    <= 4'd0;
                                rx_shift_b      <= 8'd0;
                                rx_sample_cnt_b <= 6'd0;
                                rx_state_b      <= RX_DATA;
                            end else begin
                                rx_state_b <= RX_IDLE;
                            end
                        end
                    end
                    RX_DATA: begin
                        rx_sample_cnt_b <= rx_sample_cnt_b + 1'b1;
                        if (rx_sample_cnt_b == clk_mult_b) begin
                            rx_shift_b      <= {rx_data_b, rx_shift_b[7:1]};
                            rx_bit_cnt_b    <= rx_bit_cnt_b + 1'b1;
                            rx_sample_cnt_b <= 6'd0;
                            if (rx_bit_cnt_b == rx_char_bits_b - 1'b1)
                                rx_state_b <= wr4_b[0] ? RX_PARITY : RX_STOP;
                        end
                    end
                    RX_PARITY: begin
                        rx_sample_cnt_b <= rx_sample_cnt_b + 1'b1;
                        if (rx_sample_cnt_b == clk_mult_b) begin
                            if ((^rx_shift_b ^ rx_data_b) == wr4_b[1])
                                rx_parity_err_b <= 1'b1;
                            rx_sample_cnt_b <= 6'd0;
                            rx_state_b      <= RX_STOP;
                        end
                    end
                    RX_STOP: begin
                        rx_sample_cnt_b <= rx_sample_cnt_b + 1'b1;
                        if (rx_sample_cnt_b == clk_mult_b) begin
                            if (!rx_data_b) rx_framing_err_b <= 1'b1;
                            if (!rx_fifo_wfull_b) begin
                                rx_fifo_wdata_b <= rx_shift_b >> (4'd8 - rx_char_bits_b);
                                rx_fifo_wen_b   <= 1'b1;
                            end else begin
                                rx_overrun_b <= 1'b1;
                            end
                            rx_state_b <= RX_IDLE;
                        end
                    end
                    default: rx_state_b <= RX_IDLE;
                endcase
            end
        end
    end
end

//----------------------------------------------------------------------------
// TX 1-byte buffers (TX_DATASHEET) & RX 4-byte MLAB FIFOs
//----------------------------------------------------------------------------
generate if (TX_DATASHEET != 0) begin : g_tx_1b
    reg [7:0] tx_buf_a, tx_buf_b;
    reg       tx_full_a, tx_full_b;

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            tx_buf_a  <= 8'd0;
            tx_full_a <= 1'b0;
            tx_buf_b  <= 8'd0;
            tx_full_b <= 1'b0;
        end else begin
            if (chreset_a_cmd) begin
                tx_full_a <= 1'b0;
            end else begin
                if (tx_fifo_wen_a && (!tx_full_a || tx_fifo_ren_a)) begin
                    tx_buf_a  <= data_in;
                    tx_full_a <= 1'b1;
                end else if (tx_fifo_ren_a) begin
                    tx_full_a <= 1'b0;
                end
            end

            if (chreset_b_cmd) begin
                tx_full_b <= 1'b0;
            end else begin
                if (tx_fifo_wen_b && (!tx_full_b || tx_fifo_ren_b)) begin
                    tx_buf_b  <= data_in;
                    tx_full_b <= 1'b1;
                end else if (tx_fifo_ren_b) begin
                    tx_full_b <= 1'b0;
                end
            end
        end
    end

    assign tx_fifo_wfull_a  = tx_full_a;
    assign tx_fifo_wempty_a = ~tx_full_a;
    assign tx_fifo_rempty_a = ~tx_full_a;
    assign tx_fifo_rdata_a  = tx_buf_a;

    assign tx_fifo_wfull_b  = tx_full_b;
    assign tx_fifo_wempty_b = ~tx_full_b;
    assign tx_fifo_rempty_b = ~tx_full_b;
    assign tx_fifo_rdata_b  = tx_buf_b;
end else begin : g_tx_4b
    scc_sync_fifo #(.DW(8), .AW(2)) u_tx_fifo_a (
        .clk(clk), .rst_n(reset_n), .sclr(chreset_a_cmd),
        .wen(tx_fifo_wen_a && !tx_fifo_wfull_a), .wdata(data_in),
        .wfull(tx_fifo_wfull_a), .wempty(tx_fifo_wempty_a),
        .ren(tx_fifo_ren_a), .rdata(tx_fifo_rdata_a), .rempty(tx_fifo_rempty_a),
        .rhigh(), .rlow()
    );

    scc_sync_fifo #(.DW(8), .AW(2)) u_tx_fifo_b (
        .clk(clk), .rst_n(reset_n), .sclr(chreset_b_cmd),
        .wen(tx_fifo_wen_b && !tx_fifo_wfull_b), .wdata(data_in),
        .wfull(tx_fifo_wfull_b), .wempty(tx_fifo_wempty_b),
        .ren(tx_fifo_ren_b), .rdata(tx_fifo_rdata_b), .rempty(tx_fifo_rempty_b),
        .rhigh(), .rlow()
    );
end endgenerate

scc_sync_fifo #(.DW(8), .AW(6)) u_rx_fifo_a (
    .clk(clk), .rst_n(reset_n), .sclr(chreset_a_cmd),
    .wen(rx_fifo_wen_a && !rx_fifo_wfull_a), .wdata(rx_fifo_wdata_a),
    .wfull(rx_fifo_wfull_a), .wempty(),
    .ren(rx_fifo_ren_a), .rdata(rx_fifo_rdata_a), .rempty(rx_fifo_rempty_a),
    .rhigh(rx_fifo_rhigh_a), .rlow(rx_fifo_rlow_a)
);

scc_sync_fifo #(.DW(8), .AW(6)) u_rx_fifo_b (
    .clk(clk), .rst_n(reset_n), .sclr(chreset_b_cmd),
    .wen(rx_fifo_wen_b && !rx_fifo_wfull_b), .wdata(rx_fifo_wdata_b),
    .wfull(rx_fifo_wfull_b), .wempty(),
    .ren(rx_fifo_ren_b), .rdata(rx_fifo_rdata_b), .rempty(rx_fifo_rempty_b),
    .rhigh(rx_fifo_rhigh_b), .rlow(rx_fifo_rlow_b)
);

wire rx_avail_clk_a = ~rx_fifo_rempty_a;
wire rx_avail_clk_b = ~rx_fifo_rempty_b;
wire tx_room_clk_a  = (TX_DATASHEET != 0) ? tx_fifo_wempty_a : ~tx_fifo_wfull_a;
wire tx_room_clk_b  = (TX_DATASHEET != 0) ? tx_fifo_wempty_b : ~tx_fifo_wfull_b;
wire tx_all_sent_a  = tx_fifo_wempty_a & ~tx_active_a;
wire tx_all_sent_b  = tx_fifo_wempty_b & ~tx_active_b;

assign dma_tx_req_a = (wr1_a[7:5] == 3'b110) && tx_room_clk_a;
assign dma_tx_req_b = (wr1_b[7:5] == 3'b110) && tx_room_clk_b;
assign dma_rx_req_a = (wr1_a[7:5] == 3'b111) && rx_avail_clk_a;
assign dma_rx_req_b = (wr1_b[7:5] == 3'b111) && rx_avail_clk_b;

//----------------------------------------------------------------------------
// Auto-Enable deferred /RTS deassert & RX FIFO watermark backpressure
//----------------------------------------------------------------------------
always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
        rts_hold_a         <= 1'b0;
        rts_hold_b         <= 1'b0;
        rx_rts_throttled_a <= 1'b0;
        rx_rts_throttled_b <= 1'b0;
    end else begin
        if (chreset_a_cmd)            rts_hold_a <= 1'b0;
        else if (wr5_a[1])            rts_hold_a <= 1'b1;
        else if (!auto_en_a)          rts_hold_a <= 1'b0;
        else if (tx_all_sent_a)       rts_hold_a <= 1'b0;

        if (chreset_a_cmd || !auto_en_a || wr14_a[4] || rx_fifo_rlow_a)
            rx_rts_throttled_a <= 1'b0;
        else if (rx_fifo_rhigh_a)
            rx_rts_throttled_a <= 1'b1;

        if (chreset_b_cmd)            rts_hold_b <= 1'b0;
        else if (wr5_b[1])            rts_hold_b <= 1'b1;
        else if (!auto_en_b)          rts_hold_b <= 1'b0;
        else if (tx_all_sent_b)       rts_hold_b <= 1'b0;

        if (chreset_b_cmd || !auto_en_b || wr14_b[4] || rx_fifo_rlow_b)
            rx_rts_throttled_b <= 1'b0;
        else if (rx_fifo_rhigh_b)
            rx_rts_throttled_b <= 1'b1;
    end
end

//----------------------------------------------------------------------------
// Read Registers
//----------------------------------------------------------------------------
reg zc_latch_a, zc_latch_b;

assign rr0_a = {
    break_a_s,
    (wr4_a[5:4] != 2'b10), // TX Underrun/EOM (1 in Async/Sync, SDLC-only clear)
    ~ctsa_sync[2],
    ~synca_sync[2],
    ~dcda_sync[2],
    tx_room_clk_a,
    wr15_a[1] ? zc_latch_a : (brg_enabled_a && (brg_counter_a == 17'd0)),
    rx_avail_clk_a
};

assign rr0_b = {
    break_b_s,
    (wr4_b[5:4] != 2'b10),
    ~ctsb_sync[2],
    ~syncb_sync[2],
    ~dcdb_sync[2],
    tx_room_clk_b,
    wr15_b[1] ? zc_latch_b : (brg_enabled_b && (brg_counter_b == 17'd0)),
    rx_avail_clk_b
};

assign rr1_a = {
    1'b0,                  // End of Frame (SDLC)
    rx_framing_err_a,
    rx_overrun_a,
    rx_parity_err_a,
    3'b011,                // 8-bit async residue default (0x06)
    tx_all_sent_a
};

assign rr1_b = {
    1'b0,
    rx_framing_err_b,
    rx_overrun_b,
    rx_parity_err_b,
    3'b011,
    tx_all_sent_b
};

wire status_high      = wr9_a[4];
wire spec_rx_a        = rx_overrun_a | rx_framing_err_a | (wr1_a[2] & rx_parity_err_a);
wire spec_rx_b        = rx_overrun_b | rx_framing_err_b | (wr1_b[2] & rx_parity_err_b);
wire rx_int_enable_a  = (wr1_a[4:3] == 2'b01) || (wr1_a[4:3] == 2'b10);
wire rx_int_enable_b  = (wr1_b[4:3] == 2'b01) || (wr1_b[4:3] == 2'b10);
wire rx_spec_active_a = spec_rx_a && (wr1_a[4:3] != 2'b00);
wire rx_spec_active_b = spec_rx_b && (wr1_b[4:3] != 2'b00);

wire rx_int_active_a  = (rx_int_pend_a  & ~rx_fifo_rempty_a & rx_int_enable_a) | rx_spec_active_a;
wire tx_int_active_a  = tx_int_pend_a  & wr1_a[1];
wire ext_int_active_a = ext_int_pend_a & wr1_a[0];
wire rx_int_active_b  = (rx_int_pend_b  & ~rx_fifo_rempty_b & rx_int_enable_b) | rx_spec_active_b;
wire tx_int_active_b  = tx_int_pend_b  & wr1_b[1];
wire ext_int_active_b = ext_int_pend_b & wr1_b[0];

wire [2:0] int_status = rx_int_active_a  ? (rx_spec_active_a ? 3'b111 : 3'b110) :
                        tx_int_active_a  ? 3'b100 :
                        ext_int_active_a ? 3'b101 :
                        rx_int_active_b  ? (rx_spec_active_b ? 3'b011 : 3'b010) :
                        tx_int_active_b  ? 3'b000 :
                        ext_int_active_b ? 3'b001 : 3'b011;

assign rr2_a = wr2_a;
assign rr2_b = status_high
               ? {wr2_a[7], int_status[0], int_status[1], int_status[2], wr2_a[3:0]}
               : {wr2_a[7:4], int_status, wr2_a[0]};

assign rr3_a = (IP_DATASHEET != 0) ? {
    2'b00,
    rx_int_active_a,  tx_int_active_a,  ext_int_active_a,
    rx_int_active_b,  tx_int_active_b,  ext_int_active_b
} : {
    2'b00,
    rx_int_pend_a,    tx_int_pend_a,    ext_int_pend_a,
    rx_int_pend_b,    tx_int_pend_b,    ext_int_pend_b
};

assign rr8_a  = rx_fifo_rdata_a;
assign rr8_b  = rx_fifo_rdata_b;
assign rr10_a = {3'b0, wr10_a[2] & tx_active_a, 2'b0, wr10_a[2], 1'b0};
assign rr10_b = {3'b0, wr10_b[2] & tx_active_b, 2'b0, wr10_b[2], 1'b0};
assign rr12_a = wr12_a;
assign rr12_b = wr12_b;
assign rr13_a = wr13_a;
assign rr13_b = wr13_b;
assign rr15_a = wr15_a;
assign rr15_b = wr15_b;

//----------------------------------------------------------------------------
// Interrupt Logic
//----------------------------------------------------------------------------
wire master_int_enable   = wr9_a[3];
wire reset_ext_int_cmd_a = write_en &&  a_b && !d_c && (reg_ptr_a == 4'd0) && (data_in[5:3] == 3'b010);
wire reset_ext_int_cmd_b = write_en && !a_b && !d_c && (reg_ptr_b == 4'd0) && (data_in[5:3] == 3'b010);
wire reset_tx_int_cmd_a  = write_en &&  a_b && !d_c && (reg_ptr_a == 4'd0) && (data_in[5:3] == 3'b101);
wire reset_tx_int_cmd_b  = write_en && !a_b && !d_c && (reg_ptr_b == 4'd0) && (data_in[5:3] == 3'b101);

reg cts_a_d, cts_b_d, dcd_a_d, dcd_b_d;
reg break_a_d, break_b_d;
reg rx_fifo_rempty_a_d, rx_fifo_rempty_b_d;

always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
        cts_a_d            <= 1'b1; cts_b_d            <= 1'b1;
        dcd_a_d            <= 1'b1; dcd_b_d            <= 1'b1;
        break_a_d          <= 1'b0; break_b_d          <= 1'b0;
        rx_fifo_rempty_a_d <= 1'b1; rx_fifo_rempty_b_d <= 1'b1;
    end else begin
        cts_a_d            <= ctsa_sync[2];
        cts_b_d            <= ctsb_sync[2];
        dcd_a_d            <= dcda_sync[2];
        dcd_b_d            <= dcdb_sync[2];
        break_a_d          <= break_a_s;
        break_b_d          <= break_b_s;
        rx_fifo_rempty_a_d <= rx_fifo_rempty_a;
        rx_fifo_rempty_b_d <= rx_fifo_rempty_b;
    end
end

wire ext_int_set_a = (wr15_a[5] & (ctsa_sync[2] != cts_a_d)) |
                     (wr15_a[3] & (dcda_sync[2] != dcd_a_d)) |
                     (wr15_a[7] & (break_a_s    != break_a_d)) |
                     (wr15_a[1] & brg_zc_a_pulse);
wire ext_int_set_b = (wr15_b[5] & (ctsb_sync[2] != cts_b_d)) |
                     (wr15_b[3] & (dcdb_sync[2] != dcd_b_d)) |
                     (wr15_b[7] & (break_b_s    != break_b_d)) |
                     (wr15_b[1] & brg_zc_b_pulse);

always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
        zc_latch_a <= 1'b0;
        zc_latch_b <= 1'b0;
    end else begin
        if (chreset_a_cmd || reset_ext_int_cmd_a || !wr15_a[1]) zc_latch_a <= 1'b0;
        else if (brg_zc_a_pulse)                                zc_latch_a <= 1'b1;

        if (chreset_b_cmd || reset_ext_int_cmd_b || !wr15_b[1]) zc_latch_b <= 1'b0;
        else if (brg_zc_b_pulse)                                zc_latch_b <= 1'b1;
    end
end

wire rx_fifo_arrive_a = rx_fifo_rempty_a_d & ~rx_fifo_rempty_a;
wire rx_fifo_arrive_b = rx_fifo_rempty_b_d & ~rx_fifo_rempty_b;

// Note: if the CPU pops the last RX byte on this clock (rx_fifo_ren && only 1 byte),
// rx_fifo_rempty becomes 1 on the next clock, clearing rx_int_pend cleanly.
always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
        rx_int_pend_a  <= 1'b0;
        tx_int_pend_a  <= 1'b0;
        ext_int_pend_a <= 1'b0;
        rx_int_pend_b  <= 1'b0;
        tx_int_pend_b  <= 1'b0;
        ext_int_pend_b <= 1'b0;
    end else begin
        if (rx_fifo_arrive_a || (rx_fifo_wen_a && !rx_fifo_rempty_a && (wr1_a[4:3] == 2'b10)))
            rx_int_pend_a <= 1'b1;
        else if (rx_fifo_rempty_a)
            rx_int_pend_a <= 1'b0;

        if (rx_fifo_arrive_b || (rx_fifo_wen_b && !rx_fifo_rempty_b && (wr1_b[4:3] == 2'b10)))
            rx_int_pend_b <= 1'b1;
        else if (rx_fifo_rempty_b)
            rx_int_pend_b <= 1'b0;

        if (IP_DATASHEET != 0) begin
            if (tx_byte_grab_a)
                tx_int_pend_a <= 1'b1;
            else if (reset_tx_int_cmd_a || tx_fifo_wen_a)
                tx_int_pend_a <= 1'b0;

            if (tx_byte_grab_b)
                tx_int_pend_b <= 1'b1;
            else if (reset_tx_int_cmd_b || tx_fifo_wen_b)
                tx_int_pend_b <= 1'b0;
        end else begin
            if (reset_tx_int_cmd_a)      tx_int_pend_a <= 1'b0;
            else if (tx_byte_grab_a)     tx_int_pend_a <= 1'b1;

            if (reset_tx_int_cmd_b)      tx_int_pend_b <= 1'b0;
            else if (tx_byte_grab_b)     tx_int_pend_b <= 1'b1;
        end

        if (reset_ext_int_cmd_a)         ext_int_pend_a <= 1'b0;
        else if (ext_int_set_a)          ext_int_pend_a <= 1'b1;

        if (reset_ext_int_cmd_b)         ext_int_pend_b <= 1'b0;
        else if (ext_int_set_b)          ext_int_pend_b <= 1'b1;

        if (chreset_a_cmd) begin
            rx_int_pend_a  <= 1'b0;
            tx_int_pend_a  <= 1'b0;
            ext_int_pend_a <= 1'b0;
        end
        if (chreset_b_cmd) begin
            rx_int_pend_b  <= 1'b0;
            tx_int_pend_b  <= 1'b0;
            ext_int_pend_b <= 1'b0;
        end
    end
end

assign int_n = ~(master_int_enable &
                (rx_int_active_a | tx_int_active_a | ext_int_active_a |
                 rx_int_active_b | tx_int_active_b | ext_int_active_b));

//----------------------------------------------------------------------------
// Register Write Logic
//----------------------------------------------------------------------------
always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
        reg_ptr_a <= 4'd0;
        reg_ptr_b <= 4'd0;

        wr0_a <= 8'd0; wr1_a <= 8'd0; wr2_a <= 8'd0; wr3_a <= 8'd0;
        wr4_a <= 8'd0; wr5_a <= 8'd0; wr6_a <= 8'd0; wr7_a <= 8'd0;
        wr9_a <= 8'd0; wr10_a <= 8'd0; wr11_a <= 8'd0;
        wr12_a <= 8'd0; wr13_a <= 8'd0; wr14_a <= 8'd0; wr15_a <= 8'hF8;

        wr0_b <= 8'd0; wr1_b <= 8'd0; wr3_b <= 8'd0;
        wr4_b <= 8'd0; wr5_b <= 8'd0; wr6_b <= 8'd0; wr7_b <= 8'd0;
        wr10_b <= 8'd0; wr11_b <= 8'd0;
        wr12_b <= 8'd0; wr13_b <= 8'd0; wr14_b <= 8'd0; wr15_b <= 8'hF8;
    end else begin
        if (read_done) begin
            if (!d_c) begin
                if (a_b) reg_ptr_a <= 4'd0;
                else     reg_ptr_b <= 4'd0;
            end
        end else if (write_en) begin
            if (a_b) begin
                if (!d_c) begin
                    case (reg_ptr_a)
                        4'd0: begin
                            wr0_a     <= data_in;
                            reg_ptr_a <= {(data_in[5:3] == 3'b001), data_in[2:0]};
                        end
                        4'd1:  begin wr1_a  <= data_in; reg_ptr_a <= 4'd0; end
                        4'd2:  begin wr2_a  <= data_in; reg_ptr_a <= 4'd0; end
                        4'd3:  begin wr3_a  <= data_in; reg_ptr_a <= 4'd0; end
                        4'd4:  begin wr4_a  <= data_in; reg_ptr_a <= 4'd0; end
                        4'd5:  begin wr5_a  <= data_in; reg_ptr_a <= 4'd0; end
                        4'd6:  begin wr6_a  <= data_in; reg_ptr_a <= 4'd0; end
                        4'd7:  begin wr7_a  <= data_in; reg_ptr_a <= 4'd0; end
                        4'd8:  begin                    reg_ptr_a <= 4'd0; end
                        4'd9:  begin wr9_a  <= data_in; reg_ptr_a <= 4'd0; end
                        4'd10: begin wr10_a <= data_in; reg_ptr_a <= 4'd0; end
                        4'd11: begin wr11_a <= data_in; reg_ptr_a <= 4'd0; end
                        4'd12: begin wr12_a <= data_in; reg_ptr_a <= 4'd0; end
                        4'd13: begin wr13_a <= data_in; reg_ptr_a <= 4'd0; end
                        4'd14: begin wr14_a <= data_in; reg_ptr_a <= 4'd0; end
                        4'd15: begin wr15_a <= data_in; reg_ptr_a <= 4'd0; end
                    endcase
                end
            end else begin
                if (!d_c) begin
                    case (reg_ptr_b)
                        4'd0: begin
                            wr0_b     <= data_in;
                            reg_ptr_b <= {(data_in[5:3] == 3'b001), data_in[2:0]};
                        end
                        4'd1:  begin wr1_b  <= data_in; reg_ptr_b <= 4'd0; end
                        4'd2:  begin if (SHARED_WR2_WR9_B != 0) wr2_a <= data_in; reg_ptr_b <= 4'd0; end
                        4'd3:  begin wr3_b  <= data_in; reg_ptr_b <= 4'd0; end
                        4'd4:  begin wr4_b  <= data_in; reg_ptr_b <= 4'd0; end
                        4'd5:  begin wr5_b  <= data_in; reg_ptr_b <= 4'd0; end
                        4'd6:  begin wr6_b  <= data_in; reg_ptr_b <= 4'd0; end
                        4'd7:  begin wr7_b  <= data_in; reg_ptr_b <= 4'd0; end
                        4'd8:  begin                    reg_ptr_b <= 4'd0; end
                        4'd9:  begin if (SHARED_WR2_WR9_B != 0) wr9_a <= data_in; reg_ptr_b <= 4'd0; end
                        4'd10: begin wr10_b <= data_in; reg_ptr_b <= 4'd0; end
                        4'd11: begin wr11_b <= data_in; reg_ptr_b <= 4'd0; end
                        4'd12: begin wr12_b <= data_in; reg_ptr_b <= 4'd0; end
                        4'd13: begin wr13_b <= data_in; reg_ptr_b <= 4'd0; end
                        4'd14: begin wr14_b <= data_in; reg_ptr_b <= 4'd0; end
                        4'd15: begin wr15_b <= data_in; reg_ptr_b <= 4'd0; end
                    endcase
                end
            end
        end

        if (chreset_a_cmd) begin
            wr0_a <= 8'd0; wr1_a <= 8'd0; wr3_a <= 8'd0; wr4_a <= 8'h04;
            wr5_a <= 8'd0; wr6_a <= 8'd0; wr7_a <= 8'd0; wr10_a <= 8'd0;
            wr11_a <= 8'h08; wr14_a <= 8'h20; wr15_a <= 8'hF8;
            reg_ptr_a <= 4'd0;
        end
        if (chreset_b_cmd) begin
            wr0_b <= 8'd0; wr1_b <= 8'd0; wr3_b <= 8'd0; wr4_b <= 8'h04;
            wr5_b <= 8'd0; wr6_b <= 8'd0; wr7_b <= 8'd0; wr10_b <= 8'd0;
            wr11_b <= 8'h08; wr14_b <= 8'h20; wr15_b <= 8'hF8;
            reg_ptr_b <= 4'd0;
        end
        if (force_hw_cmd) begin
            wr9_a <= ext_hard_rst ? 8'd0 : (data_in & 8'h03);
        end
    end
end

//----------------------------------------------------------------------------
// Register Read Mux
//----------------------------------------------------------------------------
always @(*) begin
    data_out = 8'h00;
    if (read_en) begin
        if (a_b) begin
            if (d_c) data_out = rr8_a;
            else begin
                case (reg_ptr_a)
                    4'd0:  data_out = rr0_a;
                    4'd1:  data_out = rr1_a;
                    4'd2:  data_out = rr2_a;
                    4'd3:  data_out = rr3_a;
                    4'd8:  data_out = rr8_a;
                    4'd10: data_out = rr10_a;
                    4'd12: data_out = rr12_a;
                    4'd13: data_out = rr13_a;
                    4'd15: data_out = rr15_a;
                    default: data_out = 8'h00;
                endcase
            end
        end else begin
            if (d_c) data_out = rr8_b;
            else begin
                case (reg_ptr_b)
                    4'd0:  data_out = rr0_b;
                    4'd1:  data_out = rr1_b;
                    4'd2:  data_out = rr2_b;
                    4'd8:  data_out = rr8_b;
                    4'd10: data_out = rr10_b;
                    4'd12: data_out = rr12_b;
                    4'd13: data_out = rr13_b;
                    4'd15: data_out = rr15_b;
                    default: data_out = 8'h00;
                endcase
            end
        end
    end
end

endmodule


module scc_sync_fifo #(
    parameter DW = 8,
    parameter AW = 2
) (
    input  wire          clk,
    input  wire          rst_n,
    input  wire          sclr,
    input  wire          wen,
    input  wire [DW-1:0] wdata,
    output wire          wfull,
    output wire          wempty,
    input  wire          ren,
    output wire [DW-1:0] rdata,
    output wire          rempty,
    output wire          rhigh,
    output wire          rlow
);
    localparam DEPTH = 1 << AW;

    generate if (AW >= 5) begin : g_m10k
        // Zero-bubble FWFT synchronous M10K FIFO (1 M10K block for 64..1024 B).
        localparam [AW-1:0] MAX_RAM  = {AW{1'b1}};
        localparam [AW-1:0] HIGH_RAM = {2'b10, {(AW-2){1'b1}}}; // 47 + head = 48
        localparam [AW-1:0] LOW_RAM  = {2'b00, {(AW-2){1'b1}}}; // 15 + head = 16

        (* ramstyle = "M10K" *) reg [DW-1:0] mem [0:DEPTH-1];
        reg [DW-1:0] mem_q;
        reg [DW-1:0] head_reg, last_wdata;
        reg [AW-1:0] wptr, rptr, ram_cnt;
        reg          head_valid, bypass_q;

        wire          do_write      = !sclr && wen && !wfull;
        wire          do_read       = !sclr && ren && head_valid;
        wire          write_to_head = do_write && (!head_valid || ((ram_cnt == {AW{1'b0}}) && do_read));
        wire          do_write_ram  = do_write && !write_to_head;
        wire          do_read_ram   = do_read && (ram_cnt != {AW{1'b0}});
        wire [AW-1:0] ram_raddr     = sclr ? {AW{1'b0}} :
                                      do_read_ram ? (rptr + {{(AW-1){1'b0}}, 1'b1}) : rptr;
        wire [DW-1:0] ram_head      = bypass_q ? last_wdata : mem_q;

        always @(posedge clk) begin
            if (do_write_ram) mem[wptr] <= wdata;
            mem_q <= mem[ram_raddr];
        end

        always @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                wptr       <= {AW{1'b0}};
                rptr       <= {AW{1'b0}};
                ram_cnt    <= {AW{1'b0}};
                head_valid <= 1'b0;
                head_reg   <= {DW{1'b0}};
                last_wdata <= {DW{1'b0}};
                bypass_q   <= 1'b0;
            end else if (sclr) begin
                wptr       <= {AW{1'b0}};
                rptr       <= {AW{1'b0}};
                ram_cnt    <= {AW{1'b0}};
                head_valid <= 1'b0;
                bypass_q   <= 1'b0;
            end else begin
                bypass_q <= do_write_ram && (wptr == ram_raddr);
                if (do_write_ram) begin
                    last_wdata <= wdata;
                    wptr       <= wptr + {{(AW-1){1'b0}}, 1'b1};
                end
                if (do_read_ram)
                    rptr <= rptr + {{(AW-1){1'b0}}, 1'b1};

                case ({do_write_ram, do_read_ram})
                    2'b10: ram_cnt <= ram_cnt + {{(AW-1){1'b0}}, 1'b1};
                    2'b01: ram_cnt <= ram_cnt - {{(AW-1){1'b0}}, 1'b1};
                    default: ;
                endcase

                if (write_to_head) begin
                    head_reg   <= wdata;
                    head_valid <= 1'b1;
                end else if (do_read_ram) begin
                    head_reg   <= ram_head;
                    head_valid <= 1'b1;
                end else if (do_read) begin
                    head_valid <= 1'b0;
                end
            end
        end

        assign rempty = ~head_valid;
        assign wempty = ~head_valid;
        assign wfull  = head_valid && (ram_cnt == MAX_RAM);
        assign rdata  = head_reg;
        assign rhigh  = head_valid && (ram_cnt >= HIGH_RAM);
        assign rlow   = !head_valid || (ram_cnt <= LOW_RAM);
    end else begin : g_logic
        (* ramstyle = "logic" *) reg [DW-1:0] mem [0:DEPTH-1];
        reg [AW:0]   wbin, rbin;

        wire do_write = wen && !wfull;
        wire do_read  = ren && !rempty;

        always @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                wbin <= {(AW+1){1'b0}};
                rbin <= {(AW+1){1'b0}};
            end else if (sclr) begin
                wbin <= {(AW+1){1'b0}};
                rbin <= {(AW+1){1'b0}};
            end else begin
                if (do_write) begin
                    mem[wbin[AW-1:0]] <= wdata;
                    wbin <= wbin + {{AW{1'b0}}, 1'b1};
                end
                if (do_read)
                    rbin <= rbin + {{AW{1'b0}}, 1'b1};
            end
        end

        assign rempty = (wbin == rbin);
        assign wempty = (wbin == rbin);
        assign wfull  = (wbin[AW-1:0] == rbin[AW-1:0]) && (wbin[AW] != rbin[AW]);
        assign rdata  = mem[rbin[AW-1:0]];
        assign rhigh  = wfull;
        assign rlow   = rempty;
    end endgenerate
endmodule
