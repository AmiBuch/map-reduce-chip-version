/*
 * job.h -- interface between the common worker loop and one job.
 *
 * A job gives a constant configuration table and one task function.
 * The worker loop (worker.c) writes the table to the scheduler, writes START,
 * then runs tasks until END.
 */
#ifndef JOB_H
#define JOB_H
#include "mmio.h"

#define MAX_PHASES 4

struct job_config {
    u32 ntasks[MAX_PHASES];   /* PH_NTASKS[k]; 0 = no phase */
    u32 outbase[MAX_PHASES];  /* PH_OUTBASE[k]; RAM byte address of slot 0, bit 31 clear */
    u32 slotlog2[MAX_PHASES]; /* PH_SLOTLOG2[k] */
};

/* Defined by the job. Lives in .rodata. */
extern const struct job_config JOB;

/* Defined by the job. Runs task `index` of phase `phase`.
 * It must write every checked word of its slot (R5) and must not read its slot (R4). */
void job_task(u32 phase, u32 index);

/* RAM byte address (bit 31 clear) of the slot of task `index` in phase `phase`. */
static inline u32 slot_addr(u32 phase, u32 index)
{
    return JOB.outbase[phase] + (index << JOB.slotlog2[phase]);
}

#endif
