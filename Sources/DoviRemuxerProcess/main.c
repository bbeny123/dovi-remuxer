#include <stdio.h>
#include <signal.h>
#include <unistd.h>

// Every tool gets its own process group so stop/timeout also reaches descendants.
int main(int argc, char **argv) {
    if (argc < 2) return 64;
    if (getpgrp() != getpid() && setpgid(0, 0) != 0) { perror("setpgid"); return 71; }
    sigset_t mask;
    sigemptyset(&mask);
    if (sigprocmask(SIG_SETMASK, &mask, NULL) != 0) { perror("sigprocmask"); return 71; }
    signal(SIGINT, SIG_DFL);
    signal(SIGTERM, SIG_DFL);
    signal(SIGPIPE, SIG_DFL);
    execv(argv[1], argv + 1);
    perror("execv");
    return 71;
}
