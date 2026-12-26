// SPDX-License-Identifier: Apache-2.0
//
// A test tweak for the loader tests. It is built once per name in
// TweakInject/ and tells the test target that its constructor ran.
//
// When BURROW_TEST_TWEAK_TAKES_SIGSEGV names it, its constructor also sets
// a SIGSEGV handler of its own that lets the signal go, as Ultra Keys's
// crash logger did with a Safe Mode button's kill() on iOS 16.3.1.

#include <signal.h>
#include <stdlib.h>
#include <string.h>

extern void burrow_loader_record(const char *name);

static void let_go(int signal_number, siginfo_t *info, void *context) {
    (void)signal_number;
    (void)info;
    (void)context;
}

__attribute__((constructor)) static void record_load(void) {
    burrow_loader_record(BURROW_TWEAK_NAME);
    const char *taker = getenv("BURROW_TEST_TWEAK_TAKES_SIGSEGV");
    if (taker && strcmp(taker, BURROW_TWEAK_NAME) == 0) {
        struct sigaction action;
        memset(&action, 0, sizeof action);
        action.sa_sigaction = let_go;
        action.sa_flags = SA_SIGINFO | SA_ONSTACK;
        sigemptyset(&action.sa_mask);
        sigaction(SIGSEGV, &action, NULL);
    }
}
