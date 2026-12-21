// Native caller control. Read both CPU timestamps inside the C boundary.
#include <gmp.h>
#include <stddef.h>
#include <stdint.h>
#include <time.h>

typedef struct { mpz_ptr out, rem; mpz_srcptr a, b; } Arguments;

// @big_o {"function":"resident_gmp","id":"native","n":"invocations at a fixed width","work":"public GMP calls","model":"O(n)"}
int64_t resident_gmp(const Arguments *args, size_t count, size_t repeats, int multiply) {
    struct timespec start, end;
    if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &start)) return -1;
    for (size_t j = 0; j < repeats; ++j)
        for (size_t i = 0; i < count; ++i) {
            const Arguments *p = args + i;
            if (multiply) mpz_mul(p->out, p->a, p->b);
            else mpz_tdiv_qr(p->out, p->rem, p->a, p->b);
        }
    if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &end)) return -1;
    return (end.tv_sec - start.tv_sec) * INT64_C(1000000000) + end.tv_nsec - start.tv_nsec;
}
