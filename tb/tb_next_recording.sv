// Real AP68040 + next_system regression for the captured recording abort.
// Only the ROM program and RAM are test fixtures. No device state is forced.
`timescale 1ns/1ps
module tb_next_recording;
reg clk_cpu=0,clk=0,reset=1;
always #2.5 clk_cpu=~clk_cpu;
always @(posedge clk_cpu) clk<=~clk;
wire req,ram_rom,we,halted;
wire [3:0] be;
wire [23:0] addr;
wire [31:0] wd,pc;
reg [31:0] rd=0;
reg ack=0;
wire signed [15:0] aud_l, aud_r;
reg signed [15:0] peak_pos = 0, peak_neg = 0;
`ifdef NEXT_TB_CLK_HZ
localparam TB_CLK_HZ = `NEXT_TB_CLK_HZ;
`else
localparam TB_CLK_HZ = 1000000;
`endif
next_system #(.CLK_HZ(TB_CLK_HZ),.CLK_REAL_HZ(TB_CLK_HZ),
 .CPU_PACE_NUM(1),.CPU_PACE_DEN(1),.ROM_INIT_EN(0),.CPU2X(1)) dut(
 .clk(clk),.clk_cpu(clk_cpu),.clk_vid(clk),.reset(reset),.ps2_key(11'd0),.ps2_mouse(25'd0),
 .swap_cmd_alt(1'b0),.osd_power(1'b0),.osd_nmi(1'b0),
 .boot_sel(3'd0),.verbose_boot(1'b0),.pot_on(1'b1),.ram_cfg(2'd0),.rom_mac(48'd0),.dsp_ram96(1'b1),
 .printer_en(1'b1),.paper_a4(1'b0),
 .ts_host(33'd0),.nv_present(1'b0),.nv_active(1'b0),.nv_addr(5'd0),.nv_wdata(8'd0),.nv_we(1'b0),
 .nv_loaded(1'b0),.nv_owned(),.enet_connected(1'b0),
 .oimg_mounted(2'd0),.oimg_readonly(1'b0),.oimg_size(64'd0),.osd_ack(1'b0),
 .fimg_mounted(2'd0),.fimg_readonly(1'b0),.fimg_size(64'd0),.fsd_ack(1'b0),
 .fsd_buff_addr(9'd0),.fsd_buff_dout(8'd0),.fsd_buff_wr(1'b0),
 .img_mounted(6'd0),.img_readonly(1'b0),.img_size(64'd0),.sd_ack(1'b0),
 .sd_buff_addr(13'd0),.sd_buff_dout(8'd0),.sd_buff_wr(1'b0),
 .rom_wr(1'b0),.rom_waddr(17'd0),.rom_wdata(8'd0),
 .ram_req(req),.ram_rom(ram_rom),.ram_we(we),.ram_be(be),.ram_addr(addr),.ram_din(wd),.ram_dout(rd),.ram_ack(ack),
 .ram_line_valid(1'b0),.ram_line_rom(1'b0),.ram_line_tag(22'd0),.ram_line_data(128'd0),
 .ram_line_pending(1'b0),.ram_line_pending_rom(1'b0),.ram_line_pending_tag(22'd0),
 .btx_addr(11'd0),.btx_rd(1'b0),.btx_done(1'b0),.brx_start(1'b0),
 .brx_len(11'd0),.brx_valid(1'b0),.brx_data(8'd0),
 .scc_rxd_a(1'b1),.scc_cts_a_n(1'b0),.scc_dcd_a_n(1'b0),
 .scc_rxd_b(1'b1),.scc_cts_b_n(1'b0),.scc_dcd_b_n(1'b0),
 .audio_in(16'sd0),.audio_in_wb(16'sd0),.audio_l(aud_l),.audio_r(aud_r),.dbg_pc(pc),.dbg_halted(halted));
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
task probe_rd32(input [31:0] a, input [31:0] dst);
 begin
  word(16'h2c4f); // movea.l sp,a6
  word(16'h4bfa);word(16'h0010); // lea +16(pc),a5 -> resume
  word(16'h70ff); // moveq #-1,d0
  word(16'h2039);longword(a); // move.l a,d0 (6B)
  word(16'h23c0);longword(dst); // move.l d0,dst (6B)
 end
endtask
task probe_wr32(input [31:0] a, input [31:0] v);
 begin
  word(16'h2c4f); // movea.l sp,a6
  word(16'h4bfa);word(16'h000c); // lea +12(pc),a5 -> resume
  store32(a, v); // move.l #v,a (10B)
 end
endtask
task probe_wr8(input [31:0] a, input [7:0] v);
 begin
  word(16'h2c4f); // movea.l sp,a6
  word(16'h4bfa);word(16'h000a); // lea +10(pc),a5 -> resume
  store8(a, v); // move.b #v,a (8B)
 end
endtask
integer i,n;
bit abort_only, mwf_test, dsp_test, dbcc28_test, nbic_test;
initial begin
 abort_only=$test$plusargs("abortonly");
 mwf_test=$test$plusargs("mwf");
 dsp_test=$test$plusargs("dsp");
 dbcc28_test=$test$plusargs("dbcc28");
 nbic_test=$test$plusargs("nbic_berr");
 for(i=0;i<8192;i=i+1)ram[i]=32'h12345678;
 for(i=0;i<49152;i=i+1)dut.rom.mem[i]=16'h4e71;
 rp=0;longword(32'h04007ff0);longword(32'h01000100);
 rp=128;
 if(dbcc28_test)begin
  // Enable I-cache, reset 0x0201A000 Event Counter, run 6250 dbf iterations
  // (expect exact 1000 us at CLK_HZ=28 MHz with 12/25 4/5-clk DBCC)
  word(16'h203c);longword(32'h00008000);word(16'h4e7b);word(16'h0002); // CACR=IE
  store32(32'h0201a000,32'd0);
  word(16'h303c);word(16'd6249); // move.w #6249,d0 (6250 iterations)
  word(16'h51c8);word(16'hfffe); // dbf d0,*-2
  word(16'h23f9);longword(32'h0201a000);longword(32'h04000100); // move.l evt,ram[64]
  store32(32'h04000104,32'h600df00d);word(16'h60fe);
 end else if(dsp_test)begin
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
  store8(32'h0200e002,8'h02); // KMS_ENABLE = 1
  store8(32'h0200e000,8'h80); // KMS sound out enable (normal 44.1kHz stereo)
  codec(8'h0f);               // KMSCMD_SND_OUT | SIO_ENABLE
  // Poll INT_SND_OUT_DMA (bit 23 of 0x02007000)
  word(16'h2039);longword(32'h02007000);
  word(16'h0800);word(16'd23);word(16'h67f4);
  store32(32'h04000104,32'h600df00d);word(16'h60fe);
 end else if(mwf_test)begin
  // Enable 68040 I+D caches with DTT0 marking 0x04..0x07 COPY-BACK (cm=2'b01)
  // while ap68040_dmu NEXT_MWF forces 0x0C..0x1F cache-inhibited + flushes dirty hits!
  word(16'h203c);longword(32'h0403c020);word(16'h4e7b);word(16'h0006); // DTT0: 0x04..0x07 copy-back
  word(16'h203c);longword(32'h80008000);word(16'h4e7b);word(16'h0002); // CACR: IE | DE
  // Prime RAM words, fill line into copy-back D-cache, then dirty ONLY in D-cache!
  store32(32'h04001000,32'h11111111);
  store32(32'h04001004,32'h11111111);
  store32(32'h04001008,32'h11111111);
  store32(32'h0400100c,32'h11111111);
  word(16'h2039);longword(32'h04001000); // move.l $04001000,d0 (fills D-cache line)
  store32(32'h04001000,32'h1b1b1b1b); // 00_01_10_11 dirty in copy-back D-cache!
  store32(32'h04001004,32'h1b1b1b1b);
  store32(32'h04001008,32'h1b1b1b1b);
  store32(32'h0400100c,32'h1b1b1b1b);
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
  word(16'hf478); // cpusha dc: flush all result lines (sets 0x10..0x13) first
  store32(32'h04000104,32'h600df00d);
  word(16'hf478); // cpusha dc: flush completion marker after result lines
  word(16'h2039);longword(32'h0200c000); // uncached SCR1 read fence drains store buffer
  word(16'h60fe);
 end else if(nbic_test)begin
  // Vector 2 handler at ROM 0x01000080 (rp=64): addq.l #1,$04001200; movea.l a6,sp; jmp (a5)
  rp=64;
  word(16'h52b9);longword(32'h04001200);
  word(16'h2e4e);word(16'h4ed5);
  // Main program at 0x01000100 (rp=128): if warm-reboot cookie 0x04001260 == 0x52454254,
  // verify NBIC reset back to 0x00000000 after BMAP warm reset and finish!
  rp=128;
  word(16'h0cb9);longword(32'h52454254);longword(32'h04001260); // cmpi.l #'REBT',$04001260
  word(16'h6616); // bne.s +22 (skip warm-reboot completion path on cold boot)
  word(16'h23f9);longword(32'h02020000);longword(32'h04001264); // read post-warm-reset NBIC ctrl
  store32(32'h04000104,32'h600df00d);word(16'h60fe);
  // Cold boot path: install VBR = 0x04000400, vector 2 = 0x01000080
  word(16'h46fc);word(16'h2700);
  store32(32'h04000408,32'h01000080);
  store32(32'h04001200,32'd0);
  word(16'h203c);longword(32'h04000400);word(16'h4e7b);word(16'h0801); // movec d0,vbr
  // 1. NBIC reset defaults & R/W behavior
  probe_rd32(32'h02020000, 32'h04001204); // reset ctrl = 0x00000000 (0 faults)
  probe_rd32(32'hF0FFFFF0, 32'h04001208); // reset slot 0 ID0 = 0x80000000 (0 faults)
  probe_wr32(32'h02020000, 32'h18000000);
  probe_rd32(32'h02020000, 32'h0400120c); // read back 0x18000000 (0 faults)
  probe_wr32(32'h02020004, 32'hC0123456); // write NBIC ID (0 faults)
  probe_rd32(32'h02020004, 32'h04001210); // W-only: MUST Bus-Error (fault #1)
  probe_rd32(32'h02020008, 32'h04001214); // > +7: MUST Bus-Error (fault #2)
  probe_rd32(32'hF0FFFFE8, 32'h04001218); // intstatus = 0 (still 2 faults)
  probe_wr8 (32'hF0FFFFE8, 8'h80);        // R-only: MUST Bus-Error (fault #3)
  probe_wr8 (32'hF0FFFFEC, 8'h80);        // intmask write OK (still 3 faults)
  probe_rd32(32'hF0FFFFEC, 32'h0400121c); // intmask read = 0x80000000
  probe_rd32(32'hF0FFFFF0, 32'h04001220); // ID byte 0 = 0xC0000000
  probe_rd32(32'hF0FFFFF4, 32'h04001224); // ID byte 1 = 0x12000000
  probe_rd32(32'hF0FFFFF8, 32'h04001228); // ID byte 2 = 0x34000000
  probe_rd32(32'hF0FFFFFC, 32'h0400122c); // ID byte 3 = 0x56000000
  probe_wr32(32'hF0FFFFF0, 32'hDEADBEEF); // R-only: MUST Bus-Error (fault #4)
  probe_rd32(32'hF0FFFFE4, 32'h04001230); // < 0xE8: MUST Bus-Error (fault #5)
  probe_rd32(32'hF2FFFFF0, 32'h04001234); // empty Slot 2: MUST Bus-Error (fault #6)
  // 2. Strict Bus-Error map: ROM write, BMAP >= +0x40, Memory Timing, I/O holes & color probe
  probe_wr32(32'h01000200, 32'h11223344); // ROM write: MUST Bus-Error (fault #7)
  probe_wr32(32'h020C0038, 32'hA5000000); // valid BMAP +0x38 (still 7 faults)
  probe_rd32(32'h020C0040, 32'h04001238); // BMAP +0x40: MUST Bus-Error (fault #8)
  probe_wr32(32'h02106010, 32'h11223344); // Memory Timing +0..+3 OK
  probe_wr8 (32'h02106014, 8'h55);        // Memory Timing +4 OK
  probe_rd32(32'h02006010, 32'h0400123c); // read back 0x11223344
  probe_wr8 (32'h02106015, 8'h66);        // Memory Timing +5: MUST Bus-Error (fault #9)
  probe_rd32(32'h02000000, 32'h04001240); // unmapped DMA CSR +0: MUST Bus-Error (fault #10)
  probe_rd32(32'h02002000, 32'h04001244); // unmapped 0x2000 gap: MUST Bus-Error (fault #11)
  probe_rd32(32'h02004020, 32'h04001248); // unmapped DMA ptr +0x4020: MUST Bus-Error (fault #12)
  probe_rd32(32'h0200A000, 32'h0400124c); // unmapped 0xA000 gap: MUST Bus-Error (fault #13)
  probe_wr8 (32'h02018180, 8'h00);        // monochrome color-video probe: MUST Bus-Error (fault #14)
  probe_rd32(32'h0201C000, 32'h04001250); // unmapped 0x1C000 gap: MUST Bus-Error (fault #15)
  // 3. Trigger BMAP warm reboot (0x020C0030 = 0x40000000): must reset 68040 + devices to ROM reset vector!
  store32(32'h04001260,32'h52454254);
  store32(32'h020C0030,32'h40000000);
  word(16'h60fe); // spin until warm_rst_cnt resets CPU to 0x01000100!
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
 if(dbcc28_test)begin
  if(ram[64] < 32'd999 || ram[64] > 32'd1003)
   $fatal(1,"28 MHz 6250-iter dbf measured %0d us (expected ~1000 us)",ram[64]);
  $display("PASS: 28 MHz 1:1 us_tick + 12/25 fractional DBCC measured 6250 dbf = %0d us (target 1000 us)",ram[64]);
  $display("ALL PASS");$finish;
 end else if(dsp_test)begin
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
 end else if(nbic_test)begin
 if(ram[32'h1200>>2]!=32'd15)$fatal(1,"expected 15 bus errors, got %0d",ram[32'h1200>>2]);
 if(ram[32'h1204>>2]!=32'h00000000)$fatal(1,"NBIC reset ctrl got %08x",ram[32'h1204>>2]);
 if(ram[32'h1208>>2]!=32'h80000000)$fatal(1,"NBIC reset slot0 ID got %08x",ram[32'h1208>>2]);
 if(ram[32'h120c>>2]!=32'h18000000)$fatal(1,"NBIC ctrl R/W got %08x",ram[32'h120c>>2]);
 if(ram[32'h1218>>2]!=32'h00000000)$fatal(1,"NBIC intstatus got %08x",ram[32'h1218>>2]);
 if(ram[32'h121c>>2]!=32'h80000000)$fatal(1,"NBIC intmask got %08x",ram[32'h121c>>2]);
 if(ram[32'h1220>>2]!=32'hC0000000 || ram[32'h1224>>2]!=32'h12000000 ||
    ram[32'h1228>>2]!=32'h34000000 || ram[32'h122c>>2]!=32'h56000000)
  $fatal(1,"NBIC slot 0 ID bytes mismatch: %08x %08x %08x %08x",
   ram[32'h1220>>2],ram[32'h1224>>2],ram[32'h1228>>2],ram[32'h122c>>2]);
 if(ram[32'h123c>>2]!=32'h11223344)$fatal(1,"Memory Timing R/W got %08x",ram[32'h123c>>2]);
 if(ram[32'h1264>>2]!=32'h00000000)$fatal(1,"BMAP warm reset did not reset NBIC ctrl: %08x",ram[32'h1264>>2]);
 $display("PASS: NBIC (0x02020000 + Slot 0 0xF0FFFFE8..FF), strict Bus-Error map (15/15 faults), and BMAP warm CPU+device reboot");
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
