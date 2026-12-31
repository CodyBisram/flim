#ifndef FLIM_MAIN_THREAD_SAMPLE_H
#define FLIM_MAIN_THREAD_SAMPLE_H

#include <mach/mach.h>
#include <stdint.h>

/// Reads where `thread` is: its program counter, then the call sites above it, innermost first.
/// Returns how many addresses were written to `out` (0 when it could not be read, or when called
/// for the calling thread itself).
int flim_sample_thread(thread_t thread, uintptr_t *out, int capacity);

#endif
