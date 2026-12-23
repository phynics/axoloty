// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// Ubuntu 22.04's glibc predates arc4random_buf. Embedded Swift uses it only
// to seed hash tables in this short-lived deterministic test executable.
void arc4random_buf(void *buffer, size_t count) {
    memset(buffer, 0, count);
}

// Tells the CBOR Core consumer to fail a precondition. The gate runs it once in
// this mode to prove that a trap stops the executable.
int32_t axoloty_host_probe_trap(void) {
    return getenv("AXOLOTY_HOST_PROBE_TRAP") != NULL;
}
