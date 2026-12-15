/*
 * andr36oid-smartcap policy. Pure logic, no I/O: see policy.h and DESIGN.md "Policy".
 *
 * Rules, in the order they are checked each tick:
 *  5. A max_freq we did not write (and a kernel thermal limit does not explain)
 *     is someone else's choice: it becomes the new ceiling.
 *  1. Switched off: caps back at once. No game, unknown or cool temperature:
 *     caps back one step a tick.
 *  4. The class floor (fitted to the frequency list, raised to min_freq, never above
 *     the ceiling) lifts a cap that sits under it at once.
 *  2. GPU busy >= 90 % at its cap, or memory >= 75 % at its cap: that cap goes up a
 *     step at once. No step down in the same tick.
 *  3. CPU held down by heat and the game's busiest thread >= 80 %: GPU one step down
 *     if its projected load stays <= 80 % and the step is not under its floor,
 *     otherwise the memory clock with <= 55 %. Then 4 ticks before the next step down.
 */
#include "policy.h"

#include <stddef.h>

const char *sc_class_name(sc_class cls)
{
    switch (cls) {
    case SC_CLASS_CPU_HEAVY: return "cpu-heavy";
    case SC_CLASS_BALANCED: return "balanced";
    case SC_CLASS_GPU_HEAVY: return "gpu-heavy";
    default: return "none";
    }
}

/* Lowest listed frequency at or above f; the top of the list if none is. */
static unsigned long fit_up(const sc_dev_input *di, unsigned long f)
{
    for (int i = 0; i < di->nfreqs; i++)
        if (di->freqs[i] >= f) return di->freqs[i];
    return di->nfreqs ? di->freqs[di->nfreqs - 1] : 0;
}

/* Next step above cap, never above the ceiling (which may not be in the list). */
static unsigned long step_up(const sc_dev_input *di, unsigned long cap, unsigned long ceiling)
{
    if (cap >= ceiling) return ceiling;
    for (int i = 0; i < di->nfreqs; i++)
        if (di->freqs[i] > cap) return di->freqs[i] < ceiling ? di->freqs[i] : ceiling;
    return ceiling;
}

/* Next step below cap, 0 if there is none. */
static unsigned long step_down(const sc_dev_input *di, unsigned long cap)
{
    for (int i = di->nfreqs - 1; i >= 0; i--)
        if (di->freqs[i] < cap) return di->freqs[i];
    return 0;
}

unsigned long sc_floor_for(const sc_dev_input *di, sc_dev_id d, sc_class cls)
{
    unsigned long base;
    if (d == SC_DMC)
        base = SC_DMC_FLOOR;
    else if (cls == SC_CLASS_CPU_HEAVY)
        base = SC_GPU_FLOOR_CPU_HEAVY;
    else if (cls == SC_CLASS_GPU_HEAVY)
        base = SC_GPU_FLOOR_GPU_HEAVY;
    else
        base = SC_GPU_FLOOR_BALANCED;
    unsigned long floor = fit_up(di, base);
    /* the kernel refuses a max_freq under min_freq, so never aim below it */
    if (di->min_freq) {
        unsigned long mf = fit_up(di, di->min_freq);
        if (mf > floor) floor = mf;
    }
    return floor;
}

static int usable(const sc_state *st, const sc_input *in, int d)
{
    return in->dev[d].nfreqs > 0 && st->dev[d].ceiling > 0;
}

void sc_state_init(sc_state *st, const sc_input *in)
{
    st->init = 1;
    st->hold = 0;
    st->cpu_ref_khz = 0;
    st->cpu_ref_learned = 0;
    for (int d = 0; d < SC_NDEV; d++) {
        unsigned long f = in->dev[d].nfreqs ? in->dev[d].file_max : 0;
        st->dev[d].ceiling = st->dev[d].cap = st->dev[d].written = f;
    }
}

void sc_wrote(sc_state *st, sc_dev_id d, unsigned long value)
{
    st->dev[d].written = value;
    st->dev[d].cap = value;
}

/*
 * The kernel reports max_freq as the lower of the user value and its own limits
 * (4.19: devfreq policy; 5.10: PM QoS, which includes the thermal devfreq cooling).
 * A read under what we wrote that equals a frequency some bound cooling device holds
 * a device of this size at is the kernel, not a person.
 */
static int thermal_explains(const sc_dev_input *di, unsigned long written)
{
    if (di->file_max >= written) return 0;
    for (int i = 0; i < di->nthermal && i < SC_MAX_THERMAL; i++)
        if (di->thermal[i] == di->file_max) return 1;
    return 0;
}

static void give_back(sc_state *st, const sc_input *in)
{
    for (int d = 0; d < SC_NDEV; d++)
        if (usable(st, in, d))
            st->dev[d].cap = step_up(&in->dev[d], st->dev[d].cap, st->dev[d].ceiling);
}

/* Running at its cap (1 % slack for clocks that read a little under the OPP). */
static int at_cap(const sc_dev_input *di, unsigned long cap)
{
    return di->cur && di->cur + di->cur / 100 >= cap;
}

/* Load at the lower step, from the load at the clock it was measured at. */
static int projected_ok(const sc_dev_input *di, unsigned long cap, unsigned long lower, int pct)
{
    if (di->load < 0 || !lower) return 0;
    unsigned long long cur = di->cur ? di->cur : cap;
    return (unsigned long long)di->load * cur <= (unsigned long long)pct * lower;
}

void sc_decide(sc_state *st, const sc_input *in, sc_output *out)
{
    const char *why = NULL;
    unsigned long before[SC_NDEV];

    if (!st->init) sc_state_init(st, in);
    for (int d = 0; d < SC_NDEV; d++) before[d] = st->dev[d].cap;
    if (st->hold > 0) st->hold--;

    /* Rule 5: an outside change of max_freq is the new ceiling. */
    for (int d = 0; d < SC_NDEV; d++) {
        const sc_dev_input *di = &in->dev[d];
        sc_dev_state *ds = &st->dev[d];
        if (!di->nfreqs || !di->file_max || di->file_max == ds->written) continue;
        if (ds->written && thermal_explains(di, ds->written)) continue;
        ds->ceiling = ds->cap = ds->written = di->file_max;
        st->hold = SC_HOLD_TICKS;
        why = "external";
    }

    /* Rule 1. */
    if (!in->enabled) {
        for (int d = 0; d < SC_NDEV; d++) st->dev[d].cap = st->dev[d].ceiling;
        st->hold = 0;
        if (!why) why = "off";
        goto done;
    }
    int cool_temp = in->temp_valid && in->temp_mc < in->trip0_mc - SC_COOL_MARGIN_MC;
    /* "Held" means under what the CPU was allowed when last cool, so a CPU limit the
       user set on purpose does not count as heat. */
    if (cool_temp && in->cpu_max_khz) {
        st->cpu_ref_khz = in->cpu_max_khz;
        st->cpu_ref_learned = 1;
    }
    unsigned long ref = st->cpu_ref_khz;
    if (!st->cpu_ref_learned) { /* no cool tick yet: the hardware top, or the user's limit */
        ref = in->cpu_hw_max_khz;
        if (in->cpu_user_max_khz && in->cpu_user_max_khz < ref) ref = in->cpu_user_max_khz;
    }
    int held = in->cpu_max_khz && ref && in->cpu_max_khz < ref;
    /* At or over trip 0 the kernel is slowing things down: under cpuinfo_max_freq is heat,
       unless a CPU limit the user set explains it. This also covers a reference learned
       while the kernel still held the CPU, and a start on an already hot console. */
    if (in->temp_valid && in->temp_mc >= in->trip0_mc && in->cpu_max_khz &&
        in->cpu_max_khz < in->cpu_hw_max_khz &&
        !(in->cpu_user_max_khz && in->cpu_max_khz >= in->cpu_user_max_khz))
        held = 1;
    if (in->cls == SC_CLASS_NONE || !in->temp_valid || (cool_temp && !held)) {
        give_back(st, in);
        if (!why) why = in->cls == SC_CLASS_NONE ? "no-game" : !in->temp_valid ? "no-temp" : "cool";
        goto done;
    }

    /* Rule 4: floors. */
    unsigned long floor[SC_NDEV] = {0, 0};
    for (int d = 0; d < SC_NDEV; d++) {
        if (!usable(st, in, d)) continue;
        floor[d] = sc_floor_for(&in->dev[d], (sc_dev_id)d, in->cls);
        if (floor[d] > st->dev[d].ceiling) floor[d] = st->dev[d].ceiling;
        if (st->dev[d].cap < floor[d]) {
            st->dev[d].cap = floor[d];
            if (!why) why = "floor";
        }
    }

    /* Rule 2: bound at the cap, raise at once. */
    static const int bound_pct[SC_NDEV] = {SC_GPU_BOUND_PCT, SC_DMC_BOUND_PCT};
    static const char *const bound_why[SC_NDEV] = {"gpu-bound", "dmc-bound"};
    int raised = 0;
    for (int d = 0; d < SC_NDEV; d++) {
        const sc_dev_input *di = &in->dev[d];
        sc_dev_state *ds = &st->dev[d];
        if (!usable(st, in, d) || di->load < bound_pct[d] || ds->cap >= ds->ceiling) continue;
        if (!at_cap(di, ds->cap)) continue; /* held under our cap by the kernel: raising won't help */
        ds->cap = step_up(di, ds->cap, ds->ceiling);
        raised = 1;
        if (!why) why = bound_why[d];
    }
    if (raised) goto done;

    /* Rule 3: CPU held by heat and the game is CPU-bound: free heat budget. */
    if (!held || in->game_busy < SC_GAME_BUSY_PCT) {
        if (!why) why = held ? "light" : "steady"; /* light: held, but the game thread is not busy */
        goto done;
    }
    if (st->hold > 0) {
        if (!why) why = "hold";
        goto done;
    }
    static const int proj_pct[SC_NDEV] = {SC_GPU_PROJ_PCT, SC_DMC_PROJ_PCT};
    for (int d = 0; d < SC_NDEV; d++) { /* GPU first, then memory */
        const sc_dev_input *di = &in->dev[d];
        sc_dev_state *ds = &st->dev[d];
        if (!usable(st, in, d)) continue;
        unsigned long lower = step_down(di, ds->cap);
        if (!lower || lower < floor[d]) continue;
        if (!projected_ok(di, ds->cap, lower, proj_pct[d])) continue;
        ds->cap = lower;
        st->hold = SC_HOLD_TICKS;
        if (!why) why = "cpu-held";
        goto done;
    }
    if (!why) why = "no-room";

done:
    out->changed = 0;
    for (int d = 0; d < SC_NDEV; d++) {
        out->cap[d] = usable(st, in, d) ? st->dev[d].cap : 0;
        if (st->dev[d].cap != before[d]) out->changed = 1;
    }
    out->why = why ? why : "steady";
}
