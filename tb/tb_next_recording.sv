// Real AP68040 + next_system regression for the captured recording abort.
// Only the ROM program and RAM are test fixtures. No device state is forced.
`timescale 1ns/1ps
module tb_next_recording;
reg clk=0,reset=1;
always #5 clk=~clk;
wire req,we,halted;
wire [3:0] be;
wire [23:0] addr;
wire [31:0] wd,pc;
reg [31:0] rd=0;
reg ack=0;
wire signed [15:0] aud_l, aud_r;
reg signed [15:0] peak_pos = 0, peak_neg = 0;
next_system #(.CLK_HZ(1000000),.CLK_REAL_HZ(1000000),
 .CPU_PACE_NUM(2),.CPU_PACE_DEN(2),.ROM_INIT_EN(0)) dut(
 .clk(clk),.clk_vid(clk),.reset(reset),.ps2_key(11'd0),.ps2_mouse(25'd0),
 .swap_cmd_alt(1'b0),.boot_sel(3'd0),.verbose_boot(1'b0),
 .ts_host(33'd0),.nv_active(1'b0),.nv_addr(5'd0),.nv_wdata(8'd0),.nv_we(1'b0),
 .nv_loaded(1'b0),.enet_connected(1'b0),
 .oimg_mounted(2'd0),.oimg_readonly(1'b0),.oimg_size(64'd0),.osd_ack(1'b0),
 .fimg_mounted(2'd0),.fimg_readonly(1'b0),.fimg_size(64'd0),.fsd_ack(1'b0),
 .fsd_buff_addr(9'd0),.fsd_buff_dout(8'd0),.fsd_buff_wr(1'b0),
 .img_mounted(6'd0),.img_readonly(1'b0),.img_size(64'd0),.sd_ack(1'b0),
 .sd_buff_addr(9'd0),.sd_buff_dout(8'd0),.sd_buff_wr(1'b0),
 .rom_wr(1'b0),.rom_waddr(17'd0),.rom_wdata(8'd0),
 .ram_req(req),.ram_we(we),.ram_be(be),.ram_addr(addr),.ram_din(wd),.ram_dout(rd),.ram_ack(ack),
 .btx_addr(11'd0),.btx_rd(1'b0),.btx_done(1'b0),.brx_start(1'b0),
 .brx_len(11'd0),.brx_valid(1'b0),.brx_data(8'd0),
 .scc_rxd_a(1'b1),.scc_rxd_b(1'b1),
 .audio_in(16'sd0),.audio_l(aud_l),.audio_r(aud_r),.dbg_pc(pc),.dbg_halted(halted));
always @(posedge clk) if (!reset) begin
 if (aud_l > peak_pos) peak_pos <= aud_l;
 if (aud_l < peak_neg) peak_neg <= aud_l;
end
reg [31:0] ram[0:8191];
integer k;
always @(posedge clk) begin
 if(reset || !req)ack<=0;
 else if(!ack) begin
  if(addr>=8192)$fatal(1,"unexpected RAM address %08x",{6'b000001,addr,2'b00});
  rd<=ram[addr];
  if(we)for(k=0;k<4;k=k+1)if(be[k])ram[addr][k*8+:8]<=wd[k*8+:8];
  ack<=1;
 end
end
integer rp;
task word(input [15:0] v);begin dut.rom.mem[rp]=v;rp=rp+1;end endtask
task longword(input [31:0] v);begin word(v[31:16]);word(v[15:0]);end endtask
task store32(input [31:0] a,input [31:0] v);
 begin word(16'h23fc);longword(v);longword(a);end
endtask
task store8(input [31:0] a,input [7:0] v);
 begin word(16'h13fc);word({8'd0,v});longword(a);end
endtask
task codec(input [7:0] cmd);
 begin store8(32'h0200e003,cmd);store32(32'h0200e004,0);end
endtask
task arm(input [31:0] start,input [31:0] limit);
 begin store32(32'h02004280,start);store32(32'h02004084,limit);store32(32'h02000080,32'h00050000);end
endtask
task abort_channel;
 begin
  codec(8'h03);
  word(16'h227c);longword(32'h02000080); // movea.l #CSR,a1
  word(16'h46fc);word(16'h2600);        // move.w #$2600,sr
  word(16'h2011);word(16'h67fc);        // captured move.l (a1),d0 / beq back
  word(16'h22bc);longword(32'h00100000);// move.l #RESET,(a1)
 end
endtask
task dsp_boot_word(input [23:0] w24);
 begin
  // Poll BMAP DSP ISR (0x02108002) bit 1 (TXDE), then write 0x02108004
  word(16'h1039);longword(32'h02108002); // move.b $02108002,d0
  word(16'h0800);word(16'd1);word(16'h67f4); // btst #1,d0 / beq -12
  store32(32'h02108004,{8'h00,w24});
 end
endtask
integer i,n;
bit abort_only, mwf_test, dsp_test;
initial begin
 abort_only=$test$plusargs("abortonly");
 mwf_test=$test$plusargs("mwf");
 dsp_test=$test$plusargs("dsp");
 for(i=0;i<8192;i=i+1)ram[i]=32'h12345678;
 for(i=0;i<65536;i=i+1)dut.rom.mem[i]=16'h4e71;
 rp=0;longword(32'h04007ff0);longword(32'h01000100);
 rp=128;
 if(dsp_test)begin
  // Enable 68040 I+D caches with 0x02..0x03 device/BMAP space cache-inhibited
  // so 0x0400_1800 is cached and CHANNEL_DSP DMA exercises D-cache snooping.
  word(16'h203c);longword(32'h0201c040);word(16'h4e7b);word(16'h0006); // DTT0
  word(16'h203c);longword(32'h80008000);word(16'h4e7b);word(16'h0002); // CACR
  for(i=0;i<8;i=i+1)store32(32'h04001800 + i*4, 32'hdeadbeef);
  word(16'h2039);longword(32'h04001800); // fill D-cache line 0
  word(16'h2039);longword(32'h04001810); // fill D-cache line 1
  // Reset DSP via SCR2, then start DSP in Mode 1 (factory p_rom bootstrap)
  store8(32'h0200d000,8'h00);
  store8(32'h0200d003,8'h00); // enable 96 KB external DSP SRAM
  store8(32'h0200d000,8'h90); // SCR2_DSP_RESET | ~MODA (mode = 1)
  // Bootstrap a 17-word MusicKit Sine-ROM Stereo MAC Synthesizer via BMAP 0x02108000:
  dsp_boot_word(24'h0004FA); // P:$00 ORI #$04, OMR (DE=1 -> Sine Y-ROM)
  dsp_boot_word(24'h60F400); // P:$01 MOVE #$0100, R0 (Y:$0100 Sine base)
  dsp_boot_word(24'h000100); // P:$02
  dsp_boot_word(24'h382000); // P:$03 MOVE #$20, N0 (45 deg step -> 8-pt sine)
  dsp_boot_word(24'h44F400); // P:$04 MOVE #$004000, X0 (0.5 * 2^-8 -> 16-bit HTX[15:0])
  dsp_boot_word(24'h004000); // P:$05
  dsp_boot_word(24'h060880); // P:$06 DO #8, $000F (8 stereo frames = 32 bytes)
  dsp_boot_word(24'h00000F); // P:$07
  dsp_boot_word(24'h4EC800); // P:$08 MOVE Y:(R0)+N0, Y0
  dsp_boot_word(24'h2000D1); // P:$09 MPYR +Y0,X0,A (27x27 hardware DSP MAC + round)
  dsp_boot_word(24'h0AA981); // P:$0A JCLR #1, X:$FFE9, $000A
  dsp_boot_word(24'h00000A); // P:$0B
  dsp_boot_word(24'h08CC2B); // P:$0C MOVEP A1, X:$FFEB (Left 16b)
  dsp_boot_word(24'h0AA981); // P:$0D JCLR #1, X:$FFE9, $000D
  dsp_boot_word(24'h00000D); // P:$0E
  dsp_boot_word(24'h08CC2B); // P:$0F MOVEP A1, X:$FFEB (Right 16b, LA=$000F)
  dsp_boot_word(24'h0C0010); // P:$10 JMP $0010 (idle)
  // Finish bootstrap (HF0=1), arm CHANNEL_DSP DEV2M 32B, and enable HM=10 16b RREQ
  store8(32'h02108000,8'h08);
  store32(32'h020000d0,32'h00380000);
  store32(32'h020042d0,32'h04001800);
  store32(32'h020040d4,32'h04001820);
  store32(32'h020000d0,32'h00050000);
  store8(32'h02108000,8'h41);
  // Poll INT_DSP_DMA (bit 20 of 0x02007000)
  word(16'h2039);longword(32'h02007000);
  word(16'h0800);word(16'd20);word(16'h67f4);
  store32(32'h020000d0,32'h00180000); // RESET | CLRCOMPLETE
  // Copy 8 stereo frames through 68040 D-cache to 0x04001900..191C (verifies snoop!)
  for(i=0;i<8;i=i+1)begin
   word(16'h23f9);longword(32'h04001800 + i*4);longword(32'h04001900 + i*4);
  end
  // Hand synthesized RAM buffer directly to CHANNEL_SOUNDOUT (0x02000040) -> KMS DAC!
  store32(32'h02000040,32'h00380000);
  store32(32'h02004240,32'h04001800);
  store32(32'h02004044,32'h04001820);
  store32(32'h02000040,32'h00010000);
  store8(32'h0200e000,8'h80); // KMS sound out enable (normal 44.1kHz stereo)
  codec(8'h0f);               // KMSCMD_SND_OUT | SIO_ENABLE
  // Poll INT_SND_OUT_DMA (bit 23 of 0x02007000)
  word(16'h2039);longword(32'h02007000);
  word(16'h0800);word(16'd23);word(16'h67f4);
  store32(32'h04000104,32'h600df00d);word(16'h60fe);
 end else if(mwf_test)begin
  // Enable 68040 I+D caches with DTT0/DTT1 marking 0x0C..0x1F cache-inhibited,
  // leaving 0x04..0x07 cacheable so RAM MWF writes exercise D-cache snooping.
  word(16'h203c);longword(32'h0c03c040);word(16'h4e7b);word(16'h0006); // DTT0
  word(16'h203c);longword(32'h100fc040);word(16'h4e7b);word(16'h0007); // DTT1
  word(16'h203c);longword(32'h80008000);word(16'h4e7b);word(16'h0002); // CACR
  // Prime RAM words and load them into the 68040 D-cache before MWF writes
  store32(32'h04001000,32'h1b1b1b1b); // 00_01_10_11 in every byte
  store32(32'h04001004,32'h1b1b1b1b);
  store32(32'h04001008,32'h1b1b1b1b);
  store32(32'h0400100c,32'h1b1b1b1b);
  word(16'h2039);longword(32'h04001000); // move.l $04001000,d0 (fills D-cache line)
  // RAM MWF0 (AB), MWF1 (ceil(A+B)), MWF2 ((1-A)B), MWF3 (A+B-AB)
  store32(32'h10001000,32'h0055aaff); // new={0,1,2,3} across bytes
  store32(32'h14001004,32'h0055aaff);
  store32(32'h18001008,32'h0055aaff);
  store32(32'h1c00100c,32'h0055aaff);
  // Read back through cached 0x04001000..c into 0x04001100..c
  word(16'h23f9);longword(32'h04001000);longword(32'h04001100);
  word(16'h23f9);longword(32'h04001004);longword(32'h04001104);
  word(16'h23f9);longword(32'h04001008);longword(32'h04001108);
  word(16'h23f9);longword(32'h0400100c);longword(32'h0400110c);
  // RAM MWF constant readbacks (MWF0=FFFFFFFF, MWF1..3=0)
  word(16'h23f9);longword(32'h10001000);longword(32'h04001110);
  word(16'h23f9);longword(32'h14001004);longword(32'h04001114);
  word(16'h23f9);longword(32'h18001008);longword(32'h04001118);
  word(16'h23f9);longword(32'h1c00100c);longword(32'h0400111c);
  // VRAM MWF0..3 (0x0C..0x0F -> 0x0B)
  store32(32'h0b000000,32'h1b1b1b1b);
  store32(32'h0b000004,32'h1b1b1b1b);
  store32(32'h0b000008,32'h1b1b1b1b);
  store32(32'h0b00000c,32'h1b1b1b1b);
  store32(32'h0c000000,32'h0055aaff);
  store32(32'h0d000004,32'h0055aaff);
  store32(32'h0e000008,32'h0055aaff);
  store32(32'h0f00000c,32'h0055aaff);
  word(16'h23f9);longword(32'h0b000000);longword(32'h04001120);
  word(16'h23f9);longword(32'h0b000004);longword(32'h04001124);
  word(16'h23f9);longword(32'h0b000008);longword(32'h04001128);
  word(16'h23f9);longword(32'h0b00000c);longword(32'h0400112c);
  // VRAM MWF constant readbacks + sub-word byte MWF1 write
  word(16'h23f9);longword(32'h0c000000);longword(32'h04001130);
  word(16'h23f9);longword(32'h0d000004);longword(32'h04001134);
  store8(32'h0b000011,8'h1b);
  store8(32'h0d000011,8'h55);
  store8(32'h0b000010,8'h1b);
  word(16'h23f9);longword(32'h0b000010);longword(32'h04001138);
  store32(32'h04000104,32'h600df00d);word(16'h60fe);
 end else begin
 store8(32'h0200e002,8'h02);store8(32'h0200e000,8'h08);
 arm(32'h04002000,32'h04002080);
 if(!abort_only)begin
  codec(8'h0b);
  // Poll the real system interrupt status for sound-input DMA, bit 22.
  word(16'h2039);longword(32'h02007000);
  word(16'h0800);word(16'd22);word(16'h67f4);
 end
 abort_channel;
 store32(32'h04000100,32'h600dcafe);
 // A stopped codec must still allow abort of a newly armed channel.
 arm(32'h04002100,32'h04002200);abort_channel;
 word(16'h46fc);word(16'h2000);
 store32(32'h04000104,32'h600df00d);word(16'h60fe);
 end
 repeat(20)@(negedge clk);reset=0;
 n=0;
 while(ram[65]!=32'h600df00d && n<300000)begin @(negedge clk);n=n+1;end
 if(halted || ram[65]!=32'h600df00d)
 $fatal(1,"test did not return: PC=%08x marker=%08x",pc,ram[64]);
 if(dsp_test)begin
  // Wait a few 44.1kHz DAC ticks for KMS audio FIFO to drain to audio_l/audio_r
  repeat(2500)@(negedge clk);
  // Check 8-point Sine wave: frame0=0, frame2=+0x4000 (+16384), frame4=0, frame6=-0x4000 (0xC000)
  if(ram[32'h1900>>2]!=32'h00000000)$fatal(1,"DSP sine[0] got %08x",ram[32'h1900>>2]);
  if(ram[32'h1908>>2]!=32'h40004000)$fatal(1,"DSP sine[2] (+pi/2) got %08x",ram[32'h1908>>2]);
  if(ram[32'h1910>>2]!=32'h00000000)$fatal(1,"DSP sine[4] (pi) got %08x",ram[32'h1910>>2]);
  if(ram[32'h1918>>2]!=32'hc000c000)$fatal(1,"DSP sine[6] (3pi/2) got %08x",ram[32'h1918>>2]);
  if(ram[32'h1904>>2]!=32'h2d412d41)$fatal(1,"DSP sine[1] (+pi/4) got %08x",ram[32'h1904>>2]);
  if(peak_pos < 16'sd10000 || peak_neg > -16'sd10000)
   $fatal(1,"SOUNDOUT DAC did not play DSP sine wave (peaks %0d / %0d)",peak_pos,peak_neg);
  $display("PASS: 68040 -> DSP56001 Sine-ROM MAC -> CHANNEL_DSP DMA -> D-cache snoop -> CHANNEL_SOUNDOUT DAC (peaks +%0d / %0d)",peak_pos,peak_neg);
  $display("ALL PASS");$finish;
 end else if(mwf_test)begin
 // old=00_01_10_11 (0x1B) against new={0x00,0x55,0xAA,0xFF}:
 // MWF0 (AB):      new=0->00, new=1->00_00_01_01=0x05, new=2->00_01_01_10=0x16, new=3->0x1B => 0x0005161B
 // MWF1 (ceil):    new=0->0x1B, new=1->01_10_11_11=0x6F, new=2->10_11_11_11=0xBF, new=3->0xFF => 0x1B6FBFFF
 // MWF2 ((1-A)B):  new=0->0x1B, new=1->00_01_01_10=0x16, new=2->00_00_01_01=0x05, new=3->0x00 => 0x1B160500
 // MWF3 (A+B-AB):  new=0->0x1B, new=1->01_10_10_11=0x6B, new=2->10_10_11_11=0xAF, new=3->0xFF => 0x1B6BAFFF
 if(ram[32'h1100>>2]!=32'h0005161b)$fatal(1,"RAM MWF0 got %08x",ram[32'h1100>>2]);
 if(ram[32'h1104>>2]!=32'h1b6fbfff)$fatal(1,"RAM MWF1 got %08x",ram[32'h1104>>2]);
 if(ram[32'h1108>>2]!=32'h1b160500)$fatal(1,"RAM MWF2 got %08x",ram[32'h1108>>2]);
 if(ram[32'h110c>>2]!=32'h1b6bafff)$fatal(1,"RAM MWF3 got %08x",ram[32'h110c>>2]);
 if(ram[32'h1110>>2]!=32'hffffffff || ram[32'h1114>>2]!=0 || ram[32'h1118>>2]!=0 || ram[32'h111c>>2]!=0)
  $fatal(1,"RAM MWF constant readback mismatch");
 if(ram[32'h1120>>2]!=32'h0005161b)$fatal(1,"VRAM MWF0 got %08x",ram[32'h1120>>2]);
 if(ram[32'h1124>>2]!=32'h1b6fbfff)$fatal(1,"VRAM MWF1 got %08x",ram[32'h1124>>2]);
 if(ram[32'h1128>>2]!=32'h1b160500)$fatal(1,"VRAM MWF2 got %08x",ram[32'h1128>>2]);
 if(ram[32'h112c>>2]!=32'h1b6bafff)$fatal(1,"VRAM MWF3 got %08x",ram[32'h112c>>2]);
 if(ram[32'h1130>>2]!=32'hffffffff || ram[32'h1134>>2]!=0)
  $fatal(1,"VRAM MWF constant readback mismatch");
 if((ram[32'h1138>>2] & 32'hffff0000)!=32'h1b6f0000)
  $fatal(1,"VRAM byte MWF1 lane mask mismatch: %08x",ram[32'h1138>>2]);
 $display("PASS: MWF0-3 Porter-Duff 2-bit raster ops + constant readbacks + D-cache snoop");
 $display("ALL PASS");$finish;
 end else begin
 if(!abort_only)begin
  for(i=2048;i<2080;i=i+1)if(ram[i]!=32'hffffffff)$fatal(1,"bad recorded sample at %0d",i);
  if(dut.intc.stat[22])$fatal(1,"sound-input interrupt not released after RESET");
 end
 $display("PASS: real CPU recording DMA and both abort paths return (abortonly=%0d)",abort_only);
 $display("ALL PASS");$finish;
 end
end
endmodule
