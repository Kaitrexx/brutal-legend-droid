#define _GNU_SOURCE
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/personality.h>
#include <unistd.h>

#ifndef ADDR_LIMIT_32BIT
#define ADDR_LIMIT_32BIT 0x0800000
#endif

int main(int argc, char** argv) {
    if (argc < 2) {
        fprintf(stderr, "[b32wrap] Usage: %s <exec> [args...]\n", argv[0]);
        return 127;
    }
    unsigned long cur = personality(0xffffffff);
    if (cur == (unsigned long)-1) {
        fprintf(stderr, "[b32wrap] personality(query) failed: %s\n", strerror(errno));
    } else {
        if (personality(cur | ADDR_LIMIT_32BIT) == -1) {
            fprintf(stderr, "[b32wrap] personality(ADDR_LIMIT_32BIT) failed: %s\n", strerror(errno));
        } else {
            fprintf(stderr, "[b32wrap] ADDR_LIMIT_32BIT aktiv edildi (0x%lx)\n", cur | ADDR_LIMIT_32BIT);
        }
    }
    fflush(stderr);
    execv(argv[1], &argv[1]);
    fprintf(stderr, "[b32wrap] execv(%s) failed: %s\n", argv[1], strerror(errno));
    return 126;
}
