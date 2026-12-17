//============================================================================
//  NeXT MegaPixel display, monochrome 2 bit grayscale
//
//  1120 x 832 visible, 2 bits per pixel, 4 pixels per byte, line pitch
//  288 bytes (1120/4 active + 8 pad, see fast_screen.c in Previous:
//  pitch = (1120 + 32) / 4 for non-turbo).  Pixel values: 0 = white,
//  1 = light gray, 2 = dark gray, 3 = black.
//
//  Timing here is 1600 x 912 total at a 100 MHz pixel clock, giving a
//  62.5 kHz line rate and a 68.5 Hz frame rate (the real monitor runs at
//  68.3 Hz).  The frame interrupt (INT_VIDEO through the video DMA
//  channel) fires at the start of vertical blank.
//
//  The scan-out reads the VRAM through a dedicated 16-bit read port
//  (8 pixels per word).  The port has a registered address and a
//  registered output, so the fetch runs 3 cycles ahead of the shift
//  register load.
//============================================================================

module next_video
(
	input         clk,           // 100 MHz, one pixel per clock
	input   [6:0] bright,        // [6]=UNBLANK, [5:0]=6-bit XNOR LFSR code (0x00=min .. 0x10=step 61 max)

	output reg    hsync,
	output reg    vsync,
	output reg    hblank,
	output reg    vblank,
	output  [7:0] gray,          // pixel luminance

	output reg    vbl,           // one-cycle pulse at start of vertical blank

	// VRAM scan port (registered address, registered q, 1 word = 8 pixels)
	output reg [16:0] vram_addr,
	input      [15:0] vram_q
);

localparam H_ACT   = 1120;
localparam H_TOTAL = 1600;
localparam HS_BEG  = 1216;
localparam HS_END  = 1360;

localparam V_ACT   = 832;
localparam V_TOTAL = 912;
localparam VS_BEG  = 869;
localparam VS_END  = 872;

localparam PITCH_W = 144;        // words per line (288 bytes)

reg [10:0] hcnt = 0;
reg  [9:0] vcnt = 0;

// coordinates k cycles ahead, with wrap
function [21:0] ahead;           // {v[9:0], h[11:0]}
	input [10:0] h;
	input  [9:0] v;
	input  [1:0] k;
	reg [11:0] hh;
	reg  [9:0] vv;
	begin
		hh = h + k;
		vv = v;
		if (hh >= H_TOTAL) begin
			hh = hh - H_TOTAL;
			vv = (v == V_TOTAL-1) ? 10'd0 : v + 10'd1;
		end
		ahead = {vv, hh};
	end
endfunction

wire [21:0] a1 = ahead(hcnt, vcnt, 2'd1);
wire [21:0] a3 = ahead(hcnt, vcnt, 2'd3);
wire [11:0] h1 = a1[11:0];
wire  [9:0] v1 = a1[21:12];
wire [11:0] h3 = a3[11:0];
wire  [9:0] v3 = a3[21:12];

// load the shifter when the NEXT cycle starts an active 8-pixel group;
// present the address for it 2 cycles before that
wire load_now  = (v1 < V_ACT) && (h1 < H_ACT) && (h1[2:0] == 3'd0);
wire addr_now  = (v3 < V_ACT) && (h3 < H_ACT) && (h3[2:0] == 3'd0);

reg [15:0] sr;
wire active = (vcnt < V_ACT) && (hcnt < H_ACT);

// 0 = white .. 3 = black, scaled by Brightness register (0x02010000).
// Real MegaPixel display hardware compares against a 62-state 6-bit XNOR LFSR
// (x' = {x[4:0], ~(x[5]^x[4])}, 0x00..0x10 for steps 0..61), so both Boot ROM
// and NeXTSTEP translate logical brightness 0..0x3D through that LFSR table.
function automatic [5:0] bright_lfsr_lvl;
	input [5:0] code;
	begin
		case (code)
			6'h00: bright_lfsr_lvl = 6'd 0; 6'h01: bright_lfsr_lvl = 6'd 1; 6'h02: bright_lfsr_lvl = 6'd26; 6'h03: bright_lfsr_lvl = 6'd 2;
			6'h04: bright_lfsr_lvl = 6'd48; 6'h05: bright_lfsr_lvl = 6'd27; 6'h06: bright_lfsr_lvl = 6'd35; 6'h07: bright_lfsr_lvl = 6'd 3;
			6'h08: bright_lfsr_lvl = 6'd45; 6'h09: bright_lfsr_lvl = 6'd49; 6'h0a: bright_lfsr_lvl = 6'd56; 6'h0b: bright_lfsr_lvl = 6'd28;
			6'h0c: bright_lfsr_lvl = 6'd52; 6'h0d: bright_lfsr_lvl = 6'd36; 6'h0e: bright_lfsr_lvl = 6'd16; 6'h0f: bright_lfsr_lvl = 6'd 4;
			6'h10: bright_lfsr_lvl = 6'd61; 6'h11: bright_lfsr_lvl = 6'd46; 6'h12: bright_lfsr_lvl = 6'd43; 6'h13: bright_lfsr_lvl = 6'd50;
			6'h14: bright_lfsr_lvl = 6'd59; 6'h15: bright_lfsr_lvl = 6'd57; 6'h16: bright_lfsr_lvl = 6'd21; 6'h17: bright_lfsr_lvl = 6'd29;
			6'h18: bright_lfsr_lvl = 6'd23; 6'h19: bright_lfsr_lvl = 6'd53; 6'h1a: bright_lfsr_lvl = 6'd40; 6'h1b: bright_lfsr_lvl = 6'd37;
			6'h1c: bright_lfsr_lvl = 6'd31; 6'h1d: bright_lfsr_lvl = 6'd17; 6'h1e: bright_lfsr_lvl = 6'd11; 6'h1f: bright_lfsr_lvl = 6'd 5;
			6'h20: bright_lfsr_lvl = 6'd61; 6'h21: bright_lfsr_lvl = 6'd25; 6'h22: bright_lfsr_lvl = 6'd47; 6'h23: bright_lfsr_lvl = 6'd34;
			6'h24: bright_lfsr_lvl = 6'd44; 6'h25: bright_lfsr_lvl = 6'd55; 6'h26: bright_lfsr_lvl = 6'd51; 6'h27: bright_lfsr_lvl = 6'd15;
			6'h28: bright_lfsr_lvl = 6'd60; 6'h29: bright_lfsr_lvl = 6'd42; 6'h2a: bright_lfsr_lvl = 6'd58; 6'h2b: bright_lfsr_lvl = 6'd20;
			6'h2c: bright_lfsr_lvl = 6'd22; 6'h2d: bright_lfsr_lvl = 6'd39; 6'h2e: bright_lfsr_lvl = 6'd30; 6'h2f: bright_lfsr_lvl = 6'd10;
			6'h30: bright_lfsr_lvl = 6'd24; 6'h31: bright_lfsr_lvl = 6'd33; 6'h32: bright_lfsr_lvl = 6'd54; 6'h33: bright_lfsr_lvl = 6'd14;
			6'h34: bright_lfsr_lvl = 6'd41; 6'h35: bright_lfsr_lvl = 6'd19; 6'h36: bright_lfsr_lvl = 6'd38; 6'h37: bright_lfsr_lvl = 6'd 9;
			6'h38: bright_lfsr_lvl = 6'd32; 6'h39: bright_lfsr_lvl = 6'd13; 6'h3a: bright_lfsr_lvl = 6'd18; 6'h3b: bright_lfsr_lvl = 6'd 8;
			6'h3c: bright_lfsr_lvl = 6'd12; 6'h3d: bright_lfsr_lvl = 6'd 7; 6'h3e: bright_lfsr_lvl = 6'd 6; 6'h3f: bright_lfsr_lvl = 6'd61;
		endcase
	end
endfunction

reg [6:0] bright_s1 = 7'h50, bright_s2 = 7'h50, bright_s3 = 7'h50, bright_lat = 7'h50;
(* romstyle = "M10K" *) reg [5:0] bright_lvl = 6'd61;
always @(posedge clk) begin
	bright_s1  <= bright;
	bright_s2  <= bright_s1;
	bright_s3  <= bright_s2;
	if (bright_s3 == bright_s2) bright_lat <= bright_s2;
	bright_lvl <= bright_lfsr_lvl(bright_lat[5:0]);
end
wire [6:0] b_scale = (bright_lvl >= 6'h3D) ? 7'd64 : ({1'b0, bright_lvl} + 7'd3);
wire [1:0] px = sr[15:14];
wire [14:0] gray_prod = ({8'd0, b_scale} * {7'd0, {4{~px}}});
assign gray = bright_lat[6] ? gray_prod[13:6] : 8'h00;

(* multstyle = "dsp" *) wire [17:0] v3_row = v3 * PITCH_W;

always @(posedge clk) begin
	if (hcnt == H_TOTAL-1) begin
		hcnt <= 0;
		vcnt <= (vcnt == V_TOTAL-1) ? 10'd0 : vcnt + 10'd1;
	end
	else hcnt <= hcnt + 11'd1;

	if (addr_now) vram_addr <= v3_row + {6'd0, h3[10:3]};

	if (load_now)     sr <= vram_q;
	else if (active)  sr <= {sr[13:0], 2'b00};

	hsync  <= (h1 >= HS_BEG) && (h1 < HS_END);
	hblank <= (h1 >= H_ACT);
	vsync  <= (v1 >= VS_BEG) && (v1 < VS_END);
	vblank <= (v1 >= V_ACT);

	vbl <= (vcnt == V_ACT-1) && (hcnt == H_TOTAL-1);
end

endmodule
