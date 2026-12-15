// Simulation stand-in for Main_MiSTer's user_io.h.
#ifndef USER_IO_H
#define USER_IO_H

#include <stdint.h>
#include "file_io.h"

#define UIO_SECTOR_RD 0x17
#define UIO_SECTOR_WR 0x18
#define UIO_BUFFER_SIZE 16384

typedef int (*sd_service_t)(int disk, fileTYPE *f, int op, uint64_t lba, int sz, int ack);
extern sd_service_t sd_service;
extern void (*core_poll)();

char *user_io_get_core_name(int orig = 0);
char is_next();
int  user_io_get_width();
void user_io_bufferinvalidate(int index);

#endif
