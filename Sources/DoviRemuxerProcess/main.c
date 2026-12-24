#include <stdio.h>
#include <signal.h>
#include <sys/event.h>
#include <sys/wait.h>
#include <unistd.h>

// Sleeps until the tool ends. If the app dies first, nothing else could stop the tool.
static void watch(pid_t app, pid_t tool) {
    struct kevent processes[2], exited;
    int queue = kqueue();
    EV_SET(&processes[0], tool, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    EV_SET(&processes[1], app, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    // A process that is already gone is reported at once, as an error event.
    if (kevent(queue, processes, 2, &exited, 1, NULL) == 1 && exited.ident == (uintptr_t)app) killpg(tool, SIGKILL);
}

// Every tool gets its own process group so stop/timeout also reaches descendants.
int main(int argc, char **argv) {
    if (argc < 2) return 64;
    pid_t app = getppid(), tool = getpid();
    if (getpgrp() != tool && setpgid(0, 0) != 0) { perror("setpgid"); return 71; }
    // Fork twice so the tool does not inherit an unexpected child.
    pid_t child = fork();
    if (child == 0) {
        if (fork() == 0) {
            // Open pipes would keep the app waiting for more output.
            close(0); close(1); close(2);
            watch(app, tool);
        }
        _exit(0);
    }
    if (child > 0) waitpid(child, NULL, 0);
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
