#include "LaunchSignal.h"
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <signal.h>
#include <stdatomic.h>
#include <sys/ucontext.h>
#include <unistd.h>

// One pre-opened file per launch. No unwinding, allocation, strings or Swift on the faulting thread.
static _Atomic int marker = -1;
static uintptr_t base, start, end;
static const int signals[] = {SIGABRT, SIGBUS, SIGFPE, SIGILL, SIGSEGV, SIGTRAP};
static const int count = sizeof(signals) / sizeof(signals[0]);

static uint64_t offset(uintptr_t address) {
    return address >= start && address < end ? address - base : 0;
}

static void markCrash(int number, siginfo_t *info, void *context) {
    int fd = atomic_exchange(&marker, -1);
    if (fd >= 0) {
        uint64_t frames[2] = {0};
        ucontext_t *state = context;
#if defined(__arm64__)
        frames[0] = offset(arm_thread_state64_get_pc(state->uc_mcontext->__ss));
        frames[1] = offset(arm_thread_state64_get_lr(state->uc_mcontext->__ss));
#elif defined(__x86_64__)
        frames[0] = offset(state->uc_mcontext->__ss.__rip);
#endif
        write(fd, frames, sizeof(frames));
    }
    // Preserve the system disposition even for signals exempt from SA_RESETHAND.
    signal(number, SIG_DFL);
    raise(number);
}

void LBWatchLaunch(const char *path) {
    const struct mach_header_64 *header = (const void *)_dyld_get_image_header(0);
    unsigned long length = 0;
    base = (uintptr_t)header;
    start = (uintptr_t)getsectiondata(header, "__TEXT", "__text", &length);
    end = start + length;
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return;
    atomic_store(&marker, fd);
    struct sigaction action = {0}, old;
    action.sa_sigaction = markCrash;
    action.sa_flags = SA_SIGINFO | SA_RESETHAND;
    sigemptyset(&action.sa_mask);
    for (int i = 0; i < count; ++i) {
        if (!sigaction(signals[i], NULL, &old) && old.sa_handler == SIG_DFL)
            sigaction(signals[i], &action, NULL);
    }
}

void LBStopWatching(void) {
    int fd = atomic_exchange(&marker, -1);
    if (fd < 0) return;
    for (int i = 0; i < count; ++i) {
        struct sigaction current;
        if (!sigaction(signals[i], NULL, &current) && current.sa_sigaction == markCrash)
            signal(signals[i], SIG_DFL);
    }
    close(fd);
}
