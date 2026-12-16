// Simulation stand-in for Main_MiSTer's hardware.h.
#ifndef HARDWARE_H
#define HARDWARE_H

void diskled_on();
unsigned long GetTimer(unsigned long offset);

extern unsigned long shim_timer_ms;
extern uint8_t       shim_spi_buf[16384];
extern int           shim_write_calls;

#endif
