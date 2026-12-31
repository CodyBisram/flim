#include "MainThreadSample.h"

// C and not Swift on purpose. While the thread is suspended it may hold any lock in the process,
// malloc's included, so nothing between suspend and resume may allocate, lock, log or call into a
// language runtime. Everything in that stretch is a Mach call or arithmetic on the stack.

#if defined(__arm64__)

/// Return addresses in Apple's own libraries are signed; the signature sits above the 39 bits
/// an address uses. The same mask drops the flag Swift sets on an async frame pointer.
#define FLIM_ADDRESS(x) ((uintptr_t)(x) & 0x0000007FFFFFFFFFULL)

/// Reads one saved (frame pointer, return address) pair. Through the kernel, so a bad pointer is
/// an error code and not a crash.
static int flim_read_frame(uintptr_t at, uintptr_t frame[2]) {
    vm_size_t got = 0;
    kern_return_t result = vm_read_overwrite(mach_task_self(), (vm_address_t)at, 2 * sizeof(uintptr_t),
                                             (vm_address_t)frame, &got);
    return result == KERN_SUCCESS && got == 2 * sizeof(uintptr_t);
}

int flim_sample_thread(thread_t thread, uintptr_t *out, int capacity) {
    if (thread == MACH_PORT_NULL || out == 0 || capacity < 2) return 0;
    thread_t me = mach_thread_self();
    mach_port_deallocate(mach_task_self(), me);
    if (thread == me) return 0;
    if (thread_suspend(thread) != KERN_SUCCESS) return 0;

    int count = 0;
    arm_thread_state64_t state;
    mach_msg_type_number_t size = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, &size) == KERN_SUCCESS) {
        uintptr_t fp = FLIM_ADDRESS(arm_thread_state64_get_fp(state));
        uintptr_t lr = FLIM_ADDRESS(arm_thread_state64_get_lr(state));
        out[count++] = FLIM_ADDRESS(arm_thread_state64_get_pc(state));

        uintptr_t frame[2];
        int first = 1;
        while (count < capacity && fp != 0 && (fp & 0x7) == 0 && flim_read_frame(fp, frame)) {
            uintptr_t back = FLIM_ADDRESS(frame[1]);
            // A function that keeps no frame of its own (every system call stub) is returned from
            // through the link register, and its caller appears nowhere on the stack.
            if (first && lr > 4 && lr != back) out[count++] = lr - 4;
            first = 0;
            if (back <= 4 || count >= capacity) break;
            out[count++] = back - 4;  // the call itself, not the line after it
            uintptr_t up = FLIM_ADDRESS(frame[0]);
            if (up <= fp) break;      // the stack only goes one way
            fp = up;
        }
    }
    thread_resume(thread);
    return count;
}

#else

int flim_sample_thread(thread_t thread, uintptr_t *out, int capacity) {
    (void)thread; (void)out; (void)capacity;
    return 0;
}

#endif
