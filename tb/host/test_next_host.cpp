// Native test of the Main_MiSTer support/next code the NeXT core relies on
// (built by tb/run_tests.sh from the synced sources):
//
//   1. the Reed-Solomon codec against the golden vectors of Previous
//      (tb/rs_vectors.hex: per set 1024 data, 1296 encoded, 1296 corrupted,
//      1024 decoded; vector 1 is the boot ROM's ECC system test pattern,
//      36 corrected bytes),
//   2. the MO ECC window round trip (write 3 blocks, read them back),
//   3. the SCSI response windows against the byte tables the FPGA used to
//      build: INQUIRY, READ CAPACITY, MODE SENSE pages 0/1/3/4/3F with the
//      page-4 geometry (cylinders = ceil(blocks / 128), 24-bit) for the
//      sizes tb_next_scsi_geometry.sv used to check in the RTL.

#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <stdlib.h>

#include "hardware.h"
#include "user_io.h"
#include "support/next/next_rs.h"
#include "support/next/next_mo.h"
#include "support/next/next_scsi.h"
#if __has_include("support/next/next_disk.h")
#define HAVE_NEXT_DISK 1
#include "support/next/next_disk.h"
#endif
#include "support/next/next_cdrom.h"

static int errors = 0;
static void check(int cond, const char *what)
{
	printf("%s: %s\n", cond ? "PASS" : "FAIL", what);
	if (!cond) errors++;
}

static int load_vectors(const char *path, uint8_t *vec, int n)
{
	FILE *f = fopen(path, "r");
	if (!f) return 0;
	int i = 0;
	unsigned v;
	while (i < n && fscanf(f, "%x", &v) == 1) vec[i++] = (uint8_t)v;
	fclose(f);
	return i == n;
}

static void rs_set(const uint8_t *vec, int base, int expcnt, const char *label)
{
	uint8_t buf[1296];
	char msg[128];
	memset(buf, 0, sizeof(buf));
	memcpy(buf, vec + base, 1024);
	next_rs_encode(buf);
	snprintf(msg, sizeof(msg), "%s: encode matches the reference", label);
	check(memcmp(buf, vec + base + 1024, 1296) == 0, msg);

	memcpy(buf, vec + base + 2320, 1296);
	int e = next_rs_decode(buf);
	snprintf(msg, sizeof(msg), "%s: decode corrects to the reference data", label);
	check(memcmp(buf, vec + base + 3616, 1024) == 0, msg);
	snprintf(msg, sizeof(msg), "%s: corrected error count %d (expect %d)", label, e, expcnt);
	check(e == expcnt, msg);
}

static void mo_window(const uint8_t *vec)
{
	uint8_t blk[1536], out[1536];
	memset(blk, 0, sizeof(blk));
	memcpy(blk, vec, 1024);
	next_mo_command(NEXT_MO_ECC_BLK | (NEXT_MO_ECC_ENCODE << 8), blk, 1536);
	next_mo_fill(NEXT_MO_ECC_BLK | (NEXT_MO_ECC_ENCODE << 8), out, 1536);
	check(memcmp(out, vec + 1024, 1296) == 0 && out[1296] == 0 && out[1297] == 0,
	      "MO window: encode round trip");
	memcpy(blk, vec + 2320, 1296);
	next_mo_command(NEXT_MO_ECC_BLK | (NEXT_MO_ECC_DECODE << 8), blk, 1536);
	next_mo_fill(NEXT_MO_ECC_BLK | (NEXT_MO_ECC_DECODE << 8), out, 1536);
	check(memcmp(out, vec + 3616, 1024) == 0 && out[1296] == 0 && out[1297] == 36,
	      "MO window: decode round trip, 36 corrected");
}

static int win_len(const uint8_t *b) { return (b[510] << 8) | b[511]; }

static void mount(int unit, uint64_t bytes, int ro)
{
	fileTYPE f = {};
	int writable = !ro;
	f.size = (int64_t)bytes;
	next_mount_hook(unit, "disk", &f, &writable);
}

static void scsi_windows(void)
{
	uint8_t b[512];
	char msg[128];

	mount(0, 1000ULL * 512, 0);
	next_scsi_window_fill(NEXT_RESP_BLK | (0u << 20) | 0x1200, b, 512);
	static const uint8_t inq0[33] = { 0x00, 0x00, 0x01, 0x01, 0x31, 0, 0, 0x1C,
		'P','r','e','v','i','o','u','s', 'H','D','D',' ',' ',' ',' ',' ',' ',' ',' ',' ',' ',' ',' ',' ', 'B' };
	check(win_len(b) == 54 && memcmp(b, inq0, 33) == 0, "INQUIRY: the disk target's bytes");
	next_scsi_window_fill(NEXT_RESP_BLK | (0u << 20) | (8u << 16) | 0x1200, b, 512);
	check(b[0] == 0x7F, "INQUIRY: LUN != 0 reports no device");
	next_scsi_window_fill(NEXT_RESP_BLK | (3u << 20) | 0x1200, b, 512);
	check(b[0] == 0x05 && b[1] == 0x80 && memcmp(b + 16, "CD-ROM          ", 16) == 0 && b[32] == '1',
	      "INQUIRY: the CD-ROM target's bytes");

	next_scsi_window_fill(NEXT_RESP_BLK | (0u << 20) | 0x2500, b, 512);
	check(win_len(b) == 8 && b[0] == 0 && b[1] == 0 && b[2] == 0x03 && b[3] == 0xE7 && b[6] == 0x02,
	      "READ CAPACITY: last LBA 999, 512-byte blocks");

	next_scsi_window_fill(NEXT_RESP_BLK | (0u << 20) | 0x1A00 | 0x3F, b, 512);
	check(win_len(b) == 64 && b[0] == 63 && b[2] == 0 && b[3] == 8 && b[5] == 0 && b[6] == 0x03 && b[7] == 0xE8 && b[10] == 0x02,
	      "MODE SENSE 3F: header and block descriptor");
	check(b[12] == 0x01 && b[13] == 0x02 && b[15] == 0x1B, "MODE SENSE 3F: page 1");
	check(b[16] == 0x03 && b[17] == 0x16 && b[27] == 32 && b[28] == 0x02 && b[31] == 0x01 && b[36] == 0x80, "MODE SENSE 3F: page 3");
	check(b[40] == 0x04 && b[41] == 0x12 && b[42] == 0 && b[43] == 0 && b[44] == 7 && b[45] == 4, "MODE SENSE 3F: page 4, 7 floor cylinders");
	check(b[61] == 0x02 && b[62] == 0x80, "MODE SENSE 3F: page 0");
	next_scsi_window_fill(NEXT_RESP_BLK | (0u << 20) | (1u << 16) | 0x1A00 | 0x04, b, 512);
	check(win_len(b) == 24 && b[0] == 23 && b[3] == 8 && b[4] == 0x04, "MODE SENSE page 4 with DBD: 4-byte header");
	next_scsi_window_fill(NEXT_RESP_BLK | (0u << 20) | 0x1A00 | 0x05, b, 512);
	check(win_len(b) == 0, "MODE SENSE: unknown page has length 0");
	next_scsi_window_fill(NEXT_RESP_BLK | (0u << 20) | 0x1A00 | 0x02, b, 512);
	check(win_len(b) == 28 && b[12] == 0x02 && b[13] == 0x0E, "MODE SENSE page 2: disconnect/reconnect");
	next_scsi_window_fill(NEXT_RESP_BLK | (0u << 20) | 0x1A00 | 0x08, b, 512);
	check(win_len(b) == 24 && b[12] == 0x08 && b[13] == 0x0A && b[14] == 0x04, "MODE SENSE page 8: disk write cache");
	next_scsi_window_fill(NEXT_RESP_BLK | (3u << 20) | 0x1A00 | 0x08, b, 512);
	check(win_len(b) == 0, "MODE SENSE page 8 on CD-ROM has length 0");
	next_scsi_window_fill(NEXT_RESP_BLK | (0u << 20) | 0x5A00 | 0x3F, b, 512);
	check(win_len(b) == 68 && b[0] == 0 && b[1] == 66 && b[7] == 8 && b[16] == 0x01, "MODE SENSE (10) 3F: 8-byte header + BD + pages");
	next_scsi_window_fill(NEXT_RESP_BLK | (0u << 20) | 0x3700 | 0x05, b, 512);
	check(win_len(b) == 4 && b[1] == 0x05 && b[2] == 0 && b[3] == 0, "READ DEFECT DATA (10): empty defect list");
	mount(1, 1000ULL * 512, 1);
	next_scsi_window_fill(NEXT_RESP_BLK | (1u << 20) | 0x1A00 | 0x00, b, 512);
	check(b[2] == 0x80, "MODE SENSE: read-only image sets WP");

	mount(2, 0, 0);
	next_scsi_window_fill(NEXT_RESP_BLK | (2u << 20) | 0x2500, b, 512);
	check(win_len(b) == 0, "READ CAPACITY on 0-block image has length 0 (no underflow)");

	static const struct { uint64_t bytes; uint32_t cyl; uint8_t heads; uint8_t spt; } geo[] = {
		{ 511,                           0,  4,  32 },
		{ 512,                           1,  4,  32 },
		{ 127ULL * 512,                  1,  4,  32 },
		{ 128ULL * 512,                  1,  4,  32 },
		{ 129ULL * 512 + 511,            1,  4,  32 },
		{ 1000ULL * 1024 * 1024,     16000,  4,  32 },
		{ 2048ULL * 1024 * 1024,      8192,  8,  64 },
		{ 4096ULL * 1024 * 1024,     16384,  8,  64 },
		{ 9000ULL * 1024 * 1024,      9000, 16, 128 },
		{ 0x0000010000000000ULL,   1048576, 16, 128 },
	};
	for (unsigned i = 0; i < sizeof(geo) / sizeof(geo[0]); i++)
	{
		mount(2, geo[i].bytes, 0);
		next_scsi_window_fill(NEXT_RESP_BLK | (2u << 20) | 0x1A00 | 0x04, b, 512);
		uint32_t got_c = ((uint32_t)b[14] << 16) | ((uint32_t)b[15] << 8) | b[16];
		uint8_t  got_h = b[17];
		next_scsi_window_fill(NEXT_RESP_BLK | (2u << 20) | 0x1A00 | 0x03, b, 512);
		uint8_t  got_s = b[23];
		uint64_t blocks = geo[i].bytes >> 9;
		if (blocks > 0xFFFFFFFFULL) blocks = 0xFFFFFFFFULL;
		int bounded = (blocks < 128) ? 1 : ((uint64_t)got_c * got_h * got_s <= blocks);
		snprintf(msg, sizeof(msg), "MODE SENSE geometry: %llu bytes -> %u/%u/%u (expect %u/%u/%u)",
		         (unsigned long long)geo[i].bytes, got_c, got_h, got_s, geo[i].cyl, geo[i].heads, geo[i].spt);
		check(got_c == geo[i].cyl && got_h == geo[i].heads && got_s == geo[i].spt && bounded, msg);
	}

	next_scsi_window_fill(NEXT_RESP_BLK | (0u << 20) | 0x4300, b, 512);
	check(win_len(b) == 0, "READ TOC on a disk unit has length 0");
	next_scsi_window_fill(NEXT_RESP_BLK | (3u << 20) | 0x4300, b, 512);
	check(win_len(b) == 0, "READ TOC with no CD mounted has length 0");
	next_scsi_window_fill(NEXT_RESP_BLK | (3u << 20) | (2u << 16) | 0x4200 | 0x01, b, 512);
	check(win_len(b) == 16 && b[1] == 0x15 && b[4] == 0x01, "READ SUB-CHANNEL: idle, current position");
}

static void disk_vhd_and_wbuf(void)
{
	const char *vhd_path = "build/host/test_fixed.vhd";
	FILE *fp = fopen(vhd_path, "wb");
	check(fp != NULL, "VHD test: create temporary file");
	if (!fp) return;
	uint8_t zero[512] = {};
	for (int i = 0; i < 128; i++) fwrite(zero, 1, 512, fp);
	uint8_t footer[512] = {};
	memcpy(footer, "conectix", 8);
	footer[63] = 2;
	fwrite(footer, 1, 512, fp);
	fclose(fp);

	fileTYPE f = {};
	int writable = 1;
	check(FileOpen(&f, vhd_path, 1) && f.size == 129 * 512, "VHD test: raw file has 129 sectors");
	next_mount_hook(0, vhd_path, &f, &writable);
	check(f.size == 128 * 512, "VHD test: fixed VHD 512B footer stripped on mount");
	uint8_t cap[512];
	next_scsi_window_fill(NEXT_RESP_BLK | (0u << 20) | 0x2500, cap, 512);
	check(win_len(cap) == 8 && cap[3] == 127, "VHD test: READ CAPACITY stops before VHD footer (last LBA 127)");

#ifdef HAVE_NEXT_DISK
	check(next_unit_bytes(0) == 128 * 512, "VHD test: next_unit_bytes excludes VHD footer");
	shim_write_calls = 0;
	shim_timer_ms = 2000;
	for (int s = 0; s < 8; s++)
	{
		memset(shim_spi_buf, 0x30 + s, 512);
		int r = next_sd_service(0, &f, 2, (uint64_t)(10 + s), 512, 0);
		check(r == 1, s == 0 ? "write buffer: stages sector write" : "write buffer: coalesces contiguous sector");
	}
	check(shim_write_calls == 0, "write buffer: 8 contiguous sectors held in RAM before flush");
	next_scsi_window_cmd(0x7D000000u | (0u << 20) | 0x3500u, zero, 512);
	check(shim_write_calls == 1, "write buffer: SYNCHRONIZE CACHE (0x35) flushes 8 sectors in 1 write");

	uint8_t rd[512];
	int ok = 1;
	for (int s = 0; s < 8; s++)
	{
		FileSeek(&f, (10 + s) * 512, SEEK_SET);
		FileReadAdv(&f, rd, 512);
		for (int j = 0; j < 512; j++) if (rd[j] != (uint8_t)(0x30 + s)) ok = 0;
	}
	FileSeek(&f, 128 * 512, SEEK_SET);
	FileReadAdv(&f, rd, 512);
	check(ok && memcmp(rd, "conectix", 8) == 0, "write buffer: flushed data exact and VHD footer intact");

	shim_write_calls = 0;
	memset(shim_spi_buf, 0xA5, 512);
	next_sd_service(0, &f, 2, 40, 512, 0);
	check(shim_write_calls == 0, "write buffer: dirty sector staged at LBA 40");
	int r_rd = next_sd_service(0, &f, 1, 40, 512, 0);
	check(r_rd == 0 && shim_write_calls == 1, "write buffer: overlapping read flushes dirty run before generic read");
#endif

	FileClose(&f);
	next_unmount(0);
}

#ifdef NEXT_MO_RAW_SUPPORT
static void mo_raw_od(const uint8_t *vec)
{
	const char *od_path = "build/host/test_raw.od";
	FILE *fp = fopen(od_path, "wb");
	check(fp != NULL, "raw MO: create 4-sector (4096B) raw .od image");
	if (!fp) return;
	uint8_t sec0[1024], z[1024] = {};
	memcpy(sec0, vec, 1024);
	fwrite(sec0, 1, 1024, fp);
	for (int i = 1; i < 4; i++) fwrite(z, 1, 1024, fp);
	fclose(fp);

	fileTYPE f = {};
	int writable = 1;
	FileOpen(&f, od_path, 1);
	next_mount_hook(NEXT_MO_SLOT, od_path, &f, &writable);
	check(next_mo_raw_active() && f.size == 4 * 1296, "raw MO: 4096B .od detected as raw 1024B/sector and scaled to 4*1296B");

	uint8_t enc_stream[3 * 512];
	next_mo_read(0, enc_stream, sizeof(enc_stream));
	check(memcmp(enc_stream, vec + 1024, 1296) == 0, "raw MO: reading LBA 0..2 synthesizes exact 1296B RS-encoded sector 0");

	uint8_t new_sec[1296];
	memset(new_sec, 0, sizeof(new_sec));
	for (int i = 0; i < 1024; i++) new_sec[i] = (uint8_t)(i ^ 0x5C);
	next_rs_encode(new_sec);

	uint8_t blk2[512], blk3[512], blk4[512];
	next_mo_read(2, blk2, 512);
	next_mo_read(3, blk3, 512);
	next_mo_read(4, blk4, 512);
	memcpy(blk2 + 272, new_sec, 240);
	memcpy(blk3, new_sec + 240, 512);
	memcpy(blk4, new_sec + 752, 512);
	uint8_t blk5[512];
	next_mo_read(5, blk5, 512);
	memcpy(blk5, new_sec + 1264, 32);

	next_mo_write(2, blk2, 512);
	next_mo_write(3, blk3, 512);
	next_mo_write(4, blk4, 512);
	next_mo_write(5, blk5, 512);
	next_unmount(NEXT_MO_SLOT);

	uint8_t disk_sec1[1024];
	FileSeek(&f, 1024, SEEK_SET);
	FileReadAdv(&f, disk_sec1, 1024);
	FileClose(&f);
	int ok = 1;
	for (int i = 0; i < 1024; i++) if (disk_sec1[i] != (uint8_t)(i ^ 0x5C)) ok = 0;
	check(ok, "raw MO: writing 1296B encoded sector 1 across 512B LBAs decodes to exact 1024B raw data");
}
#endif

int main(int argc, char **argv)
{
	const char *vpath = (argc > 1) ? argv[1] : "rs_vectors.hex";
	static uint8_t vec[9280];
	if (!load_vectors(vpath, vec, 9280))
	{
		printf("FAIL: cannot load %s\n", vpath);
		return 1;
	}
	rs_set(vec, 0, 36, "vector1 (POST pattern)");
	rs_set(vec, 4640, 18, "vector2 (random)");
	mo_window(vec);
	scsi_windows();
	disk_vhd_and_wbuf();
#ifdef NEXT_MO_RAW_SUPPORT
	mo_raw_od(vec);
#endif
	if (errors == 0) printf("ALL PASS\n");
	else printf("%d FAILURES\n", errors);
	return errors ? 1 : 0;
}
