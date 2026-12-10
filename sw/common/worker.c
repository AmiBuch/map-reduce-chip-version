/*
 * worker.c -- the worker loop (SPEC rule R10).
 *
 * 1. Write the identical configuration (all cores do this; the writes are idempotent).
 * 2. Write START.
 * 3. Loop: read TASK. WAIT -> fixed back-off of 64 register-only loop steps (C37),
 *    then read again. END -> return (crt0 then runs ebreak).
 *    Else run the task of the token's phase and index, then write the token to DONE.
 * A VERIFY token runs exactly like a COMMIT token: the mode field is ignored here.
 */
#include "job.h"

int main(void)
{
    for (u32 k = 0; k < MAX_PHASES; k++) {
        R_PH_NTASKS(k)  = JOB.ntasks[k];
        R_PH_OUTBASE(k) = JOB.outbase[k];
        R_PH_SLOTLOG2(k) = JOB.slotlog2[k];
    }
    R_START = 1;

    for (;;) {
        u32 t = R_TASK;
        if (t == TOK_END)
            return 0;
        if (t == TOK_WAIT) {
            wait_backoff();
            continue;
        }
        u32 phase = TOK_PHASE(t);
        if (phase < MAX_PHASES && JOB.ntasks[phase] != 0)
            job_task(phase, TOK_INDEX(t));
        R_DONE = t;
    }
}
