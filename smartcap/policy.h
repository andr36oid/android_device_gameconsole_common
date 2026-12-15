/*
 * andr36oid-smartcap policy: the decision logic as a pure function.
 *
 * No I/O here. The daemon fills an sc_input each tick, keeps one sc_state for its
 * whole life, and calls sc_decide(). The output says which max_freq each device
 * should have and why. All frequencies are in Hz, the CPU ones in kHz (as sysfs
 * gives them), temperatures in millidegrees C.
 */
#ifndef SMARTCAP_POLICY_H
#define SMARTCAP_POLICY_H

#define SC_MAX_FREQS 24
#define SC_MAX_THERMAL 8

/* Tunables from DESIGN.md "Policy". */
#define SC_COOL_MARGIN_MC 3000 /* cool = below trip 0 minus 3 C */
#define SC_GPU_BOUND_PCT 90    /* raise the GPU at this load at its cap */
#define SC_DMC_BOUND_PCT 75    /* raise the memory clock at this load at its cap */
#define SC_GAME_BUSY_PCT 80    /* the game's busiest thread counts as busy from here */
#define SC_GPU_PROJ_PCT 80     /* GPU step down only if the projected load stays at or under this */
#define SC_DMC_PROJ_PCT 55     /* same for the memory clock */
#define SC_HOLD_TICKS 4        /* after a step down, the next one comes 4 ticks (2 s) later */

/* Class floors (the lowest cap we set), see sc_floor_for(). */
#define SC_GPU_FLOOR_CPU_HEAVY 400000000UL
#define SC_GPU_FLOOR_BALANCED 480000000UL
#define SC_GPU_FLOOR_GPU_HEAVY 520000000UL
#define SC_DMC_FLOOR 666000000UL

typedef enum {
    SC_CLASS_NONE = 0, /* no game in front: give everything back */
    SC_CLASS_CPU_HEAVY,
    SC_CLASS_BALANCED,
    SC_CLASS_GPU_HEAVY,
} sc_class;

typedef enum { SC_GPU = 0, SC_DMC = 1, SC_NDEV = 2 } sc_dev_id;

typedef struct {
    unsigned long freqs[SC_MAX_FREQS]; /* available_frequencies, ascending */
    int nfreqs;                        /* 0 = device missing, it is left alone */
    unsigned long file_max;            /* what max_freq reads now */
    unsigned long min_freq;            /* what min_freq reads now, 0 if unknown */
    /* Frequencies a thermal devfreq cooling device bound to a zone is holding a device
       of this size at right now. A lower max_freq read equal to one of them is the
       kernel, not someone's new ceiling. */
    unsigned long thermal[SC_MAX_THERMAL];
    int nthermal;
    unsigned long cur;                 /* frequency the load was measured at */
    int load;                          /* busy % at cur, -1 if unknown */
} sc_dev_input;

typedef struct {
    int enabled;              /* 0 = switched off: give caps back at once */
    sc_class cls;             /* class of the game in front, NONE if no game */
    int temp_valid;
    int temp_mc;              /* soc-thermal temperature */
    int trip0_mc;             /* soc-thermal trip 0, where slowing starts */
    unsigned long cpu_max_khz;    /* policy0 scaling_max_freq */
    unsigned long cpu_hw_max_khz; /* policy0 cpuinfo_max_freq */
    unsigned long cpu_user_max_khz; /* a CPU limit the user set on purpose, 0 if unknown */
    int game_busy;            /* busiest game thread, % of one core, -1 if unknown */
    sc_dev_input dev[SC_NDEV];
} sc_input;

typedef struct {
    unsigned long ceiling; /* highest cap we may set (the max_freq someone else chose) */
    unsigned long cap;     /* the cap we want now */
    unsigned long written; /* what the file should hold from our side */
} sc_dev_state;

typedef struct {
    int init;
    int hold;                /* ticks left before the next step down */
    unsigned long cpu_ref_khz; /* CPU max seen when last cool; below it = held by heat */
    int cpu_ref_learned;       /* 0 until a cool tick: cpuinfo_max_freq is the reference */
    sc_dev_state dev[SC_NDEV];
} sc_state;

typedef struct {
    unsigned long cap[SC_NDEV]; /* max_freq each device should have, 0 = leave alone */
    int changed;                /* a cap differs from the last tick */
    const char *why;            /* short reason, no spaces */
} sc_output;

/* Start from what the files hold now: that is the ceiling. */
void sc_state_init(sc_state *st, const sc_input *in);

/* One tick. Updates st and fills out. */
void sc_decide(sc_state *st, const sc_input *in, sc_output *out);

/* The daemon tells the policy what it wrote (or, on a failed write, what the file still holds). */
void sc_wrote(sc_state *st, sc_dev_id d, unsigned long value);

/* The floor for a device in a class, already fitted to the device's frequency list. */
unsigned long sc_floor_for(const sc_dev_input *di, sc_dev_id d, sc_class cls);

const char *sc_class_name(sc_class cls);

#endif
