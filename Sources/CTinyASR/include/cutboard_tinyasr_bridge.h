#ifndef CUTBOARD_TINYASR_BRIDGE_H
#define CUTBOARD_TINYASR_BRIDGE_H

#include <stdint.h>
#include "tinyasr.h"
#include "tinylid.h"

#ifdef __cplusplus
extern "C" {
#endif

uint32_t cutboard_tinyasr_pcore_count(void);
void cutboard_tinyasr_enable_gcd_asr(tinyasr_models *m);
void cutboard_tinyasr_enable_gcd_lid(TinylidModel *m);

#ifdef __cplusplus
}
#endif

#endif
