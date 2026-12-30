#include "cutboard_tinyasr_bridge.h"
#include <dispatch/dispatch.h>
#include <sys/sysctl.h>

uint32_t cutboard_tinyasr_pcore_count(void) {
    uint32_t count = 0;
    size_t len = sizeof(count);
    if (sysctlbyname("hw.perflevel0.physicalcpu", &count, &len, NULL, 0) == 0 && count > 0) {
        return count;
    }
    return 4;
}

static void cutboard_gcd_parallel_for(void *user, size_t n, tinyasr_task task, void *ctx) {
    (void)user;
    dispatch_apply_f(n, DISPATCH_APPLY_AUTO, ctx, task);
}

void cutboard_tinyasr_enable_gcd_asr(tinyasr_models *m) {
    if (m == NULL) {
        return;
    }
    tinyasr_set_parallel_for(m, cutboard_gcd_parallel_for, NULL, cutboard_tinyasr_pcore_count());
}

void cutboard_tinyasr_enable_gcd_lid(TinylidModel *m) {
    if (m == NULL) {
        return;
    }
    tinylid_set_parallel_for(m, cutboard_gcd_parallel_for, NULL, cutboard_tinyasr_pcore_count());
}
