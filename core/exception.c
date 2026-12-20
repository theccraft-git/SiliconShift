#include "exception.h"

#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "machine.h"
#include "dispatch.h"
#include "mmu.h"
#include "gxf.h"

/* Only EL0 and EL1 exist for the guest; HengeVM plays EL2 (PSCI over HVC, as
   QEMU's vmapple machine sets up) and there is no EL3. */

#define PSTATE_EXTRA_MASK ((1ull << 22) | (1ull << 23) | (1ull << 12) | (1ull << 24) | (1ull << 25))

uint64_t hv_pstate_get(HvCpu *cpu) {
    return (cpu->nzcv & 0xf0000000) | (cpu->daif & HV_PSTATE_DAIF) | (cpu->pstate_extra & PSTATE_EXTRA_MASK) |
           (uint64_t)cpu->el << 2 | (cpu->el ? cpu->spsel : 0);
}

void hv_sp_switch(HvCpu *cpu, uint32_t el, uint32_t spsel) {
    if (cpu->el == 0 || cpu->spsel == 0) cpu->sp_el0 = cpu->sp;
    else cpu->sp_el1 = cpu->sp;
    cpu->el = el;
    cpu->spsel = el ? spsel : 0;
    cpu->sp = cpu->spsel ? cpu->sp_el1 : cpu->sp_el0;
}

static void set_extra(HvCpu *cpu, uint64_t extra) {
    /* PAN selects a different TLB table (hv_tlb_table), so nothing to flush. */
    cpu->pstate_extra = extra;
}

void hv_pstate_set(HvCpu *cpu, uint64_t spsr) {
    uint32_t m = spsr & 0x1f;
    uint32_t el = (m >> 2) & 3;
    if ((m & 0x10) || el > 1) el = 1; /* AArch32 and EL2/EL3 do not exist: an illegal return, kept at EL1 */
    cpu->nzcv = spsr & 0xf0000000;
    cpu->daif = spsr & HV_PSTATE_DAIF;
    set_extra(cpu, spsr & PSTATE_EXTRA_MASK);
    hv_sp_switch(cpu, el, m & 1);
}

void hv_take_exception(HvCpu *cpu, int type, uint32_t esr, uint64_t far, int set_far, uint64_t ret) {
    if (type == HV_EXC_SYNC) cpu->m->stats.exceptions++;
    else cpu->m->stats.interrupts++;
    uint64_t spsr = hv_pstate_get(cpu);
    {
        HvStats *st = &cpu->m->stats;
        uint32_t k = st->nelchg++ & 15;
        st->elchg[k].from = ret, st->elchg[k].spsr = spsr, st->elchg[k].kind = (uint32_t)type, st->elchg[k].el = cpu->el;
        st->elchg[k].to = esr;
    }
    if (cpu->m->trace || cpu->m->log >= 2)
        fprintf(stderr, "exception type %d esr %08x far %llx from pc %llx el%u\n", type, esr, (unsigned long long)far,
                (unsigned long long)ret, cpu->el);
    uint64_t offset = cpu->el == 0 ? 0x400 : cpu->spsel ? 0x200 : 0x000;
    int gx = cpu->gxf.kind, guarded = hv_gxf_guarded(cpu);
    cpu->gxf.kind = 0;
    uint64_t base = (cpu->vbar_el1 & ~0x7ffull);
    if (gx || guarded) { /* GXF: into GL1's banked registers (and its own vector, entry or abort handler) */
        base = gx == 1 ? cpu->gxf.enter : gx == 2 ? cpu->gxf.abort : cpu->gxf.vbar_gl;
        cpu->gxf.spsr_gl = spsr;
        cpu->gxf.elr_gl = ret;
        if (type == HV_EXC_SYNC || type == HV_EXC_SERROR) cpu->gxf.esr_gl = esr;
        if (set_far) cpu->gxf.far_gl = far;
    } else {
        cpu->spsr_el1 = spsr;
        cpu->elr_el1 = ret;
        if (type == HV_EXC_SYNC || type == HV_EXC_SERROR) cpu->esr_el1 = esr;
        if (set_far) cpu->far_el1 = far;
    }
    int was0 = cpu->el == 0;
    hv_sp_switch(cpu, 1, 1);
    if (gx) hv_gxf_set_gl1(cpu, 1);
    else if (was0 && cpu->gxf.on && hv_gxf_sprr_on(cpu) && (cpu->gxf.status[0] & 1) != (cpu->gxf.status[1] & 1)) hv_tlb_flush(cpu);
    cpu->daif = HV_PSTATE_DAIF;
    uint64_t extra = cpu->pstate_extra;
    if (!((cpu->sctlr_el1 >> 23) & 1)) extra |= HV_PSTATE_PAN; /* SCTLR_EL1.SPAN == 0 */
    extra &= ~(1ull << 12);
    if ((cpu->sctlr_el1 >> 44) & 1) extra |= 1ull << 12;      /* SSBS from DSSBS */
    set_extra(cpu, extra);
    cpu->excl_addr = ~0ull;
    cpu->pc = base + offset + (uint64_t)type * 0x80;
    cpu->exit_reason = HV_EXIT_EXCEPTION;
}

void hv_raise_sync(HvCpu *cpu, uint32_t ec, uint32_t iss, uint64_t far, uint64_t pc) {
    int set_far = ec == HV_EC_PC_ALIGN || ec == HV_EC_IABT_LOWER || ec == HV_EC_IABT_SAME ||
                  ec == HV_EC_DABT_LOWER || ec == HV_EC_DABT_SAME;
    hv_take_exception(cpu, HV_EXC_SYNC, ec << 26 | 1u << 25 | (iss & 0x1ffffff), far, set_far, pc);
}

/* Reads `n` bytes at kernel virtual address `va`, one at a time like the
   backtrace above, so a string or an argument may cross a page edge. */
static int hv_read_kva(HvCpu *cpu, uint64_t va, void *dst, unsigned n) {
    uint8_t *out = dst;
    for (unsigned i = 0; i < n; i++) {
        uint64_t pa;
        if (hv_mmu_access(cpu, va + i, HV_ACC_READ, 1, &pa) || hv_phys_read(cpu->m, pa, &out[i], 1)) return -1;
    }
    return 0;
}

/* A C string at `va`, printable bytes only. -1 when not even one byte reads. */
static int hv_read_kstr(HvCpu *cpu, uint64_t va, char *dst, unsigned cap) {
    unsigned n = 0;
    if (!va || cap < 2) return -1;
    while (n + 1 < cap) {
        char c;
        if (hv_read_kva(cpu, va + n, &c, 1) || !c) break;
        dst[n++] = (c == '\n' || c == '\t' || (c >= 32 && c < 127)) ? c : '?';
    }
    dst[n] = 0;
    return n ? 0 : -1;
}

static uint64_t hv_next_arg(HvCpu *cpu, uint64_t *ap) {
    uint64_t v = 0;
    if (hv_read_kva(cpu, *ap, &v, 8)) v = 0;
    *ap += 8; /* variadic arguments are eight-byte stack slots on this ABI */
    return v;
}

/* printf over guest memory: `fmt` is the kernel's panic format, `ap` the
   address of its first variadic argument. Only what a panic format uses. */
static void hv_format_panic(HvCpu *cpu, const char *fmt, uint64_t ap, char *out, size_t cap) {
    size_t len = 0;
    for (const char *f = fmt; *f && len + 1 < cap; f++) {
        if (*f != '%') { out[len++] = *f; continue; }
        char spec[40];
        int sn = 0;
        spec[sn++] = '%';
        f++;
        while (*f && strchr("-+ #0", *f) && sn < 8) spec[sn++] = *f++;
        if (*f == '*') { sn += snprintf(spec + sn, sizeof spec - (size_t)sn, "%d", (int)hv_next_arg(cpu, &ap)); f++; }
        else while (*f >= '0' && *f <= '9' && sn < 16) spec[sn++] = *f++;
        if (*f == '.') {
            spec[sn++] = *f++;
            if (*f == '*') { sn += snprintf(spec + sn, sizeof spec - (size_t)sn, "%d", (int)hv_next_arg(cpu, &ap)); f++; }
            else while (*f >= '0' && *f <= '9' && sn < 24) spec[sn++] = *f++;
        }
        int wide = 0;
        while (*f && strchr("hlzjtqL", *f)) { if (*f != 'h') wide = 1; f++; }
        char tmp[300];
        int w = 0;
        switch (*f) {
        case 'd': case 'i': {
            uint64_t a = hv_next_arg(cpu, &ap);
            memcpy(spec + sn, "lld", 4);
            w = snprintf(tmp, sizeof tmp, spec, wide ? (long long)a : (long long)(int32_t)a);
            break;
        }
        case 'u': case 'x': case 'X': case 'o': {
            uint64_t a = hv_next_arg(cpu, &ap);
            spec[sn++] = 'l'; spec[sn++] = 'l'; spec[sn++] = *f; spec[sn] = 0;
            w = snprintf(tmp, sizeof tmp, spec, wide ? (unsigned long long)a : (unsigned long long)(uint32_t)a);
            break;
        }
        case 'p': w = snprintf(tmp, sizeof tmp, "0x%llx", (unsigned long long)hv_next_arg(cpu, &ap)); break;
        case 'c': w = snprintf(tmp, sizeof tmp, "%c", (char)hv_next_arg(cpu, &ap)); break;
        case 's': {
            uint64_t a = hv_next_arg(cpu, &ap);
            char str[256];
            if (!a) w = snprintf(tmp, sizeof tmp, "(null)");
            else if (hv_read_kstr(cpu, a, str, sizeof str)) w = snprintf(tmp, sizeof tmp, "<unreadable 0x%llx>", (unsigned long long)a);
            else {
                spec[sn++] = 's'; spec[sn] = 0;
                w = snprintf(tmp, sizeof tmp, spec, str);
            }
            break;
        }
        case '%': w = snprintf(tmp, sizeof tmp, "%%"); break;
        case 0: f--; w = snprintf(tmp, sizeof tmp, "%%"); break;
        default: w = snprintf(tmp, sizeof tmp, "%%?%c(0x%llx)", *f, (unsigned long long)hv_next_arg(cpu, &ap)); break;
        }
        if (w < 0) continue;
        if ((size_t)w >= sizeof tmp) w = (int)sizeof tmp - 1;
        if ((size_t)w > cap - len - 1) w = (int)(cap - len - 1);
        memcpy(out + len, tmp, (size_t)w);
        len += (size_t)w;
    }
    out[len] = 0;
}

/* DebuggerTrapWithState(op, message, panic_str, va_list *panic_args, ...) has
   made the call, so x0..x3 are those four arguments. The format and its
   arguments are read from the guest: the text need not be in RAM in a form
   the scan below can find, and the format alone usually names the failure. */
static void hv_report_panic_arguments(HvCpu *cpu) {
    char msg[256], fmt[2048], text[4096];
    if (!hv_read_kstr(cpu, cpu->x[1], msg, sizeof msg))
        fprintf(stderr, "hengevm: panic message: %s\n", msg);
    if (hv_read_kstr(cpu, cpu->x[2], fmt, sizeof fmt)) {
        fprintf(stderr, "hengevm: panic format at %llx is unreadable\n", (unsigned long long)cpu->x[2]);
        return;
    }
    /* x3 is a va_list *: a pointer to a stack slot that holds the address of
       the next argument. A value near x3 is that slot; anything else is taken
       as the argument area itself. */
    uint64_t ap = cpu->x[3], slot = 0;
    if (!hv_read_kva(cpu, ap, &slot, 8) && !(slot & 7) && slot > ap - 0x4000 && slot < ap + 0x4000) ap = slot;
    hv_format_panic(cpu, fmt, ap, text, sizeof text);
    fprintf(stderr, "hengevm: panic text: %s\n", text);
    fprintf(stderr, "hengevm: panic format: %s\n", fmt);
    fprintf(stderr, "hengevm: panic args at %llx:", (unsigned long long)ap);
    for (int i = 0; i < 48; i++) {
        uint64_t v;
        if (hv_read_kva(cpu, ap + (uint64_t)i * 8, &v, 8)) break;
        fprintf(stderr, " %llx", (unsigned long long)v);
    }
    fprintf(stderr, "\n");
    /* The faulting pc is the second argument ("%s at pc 0x..."). Show the code
       around it: with the registers above, the instruction that faulted gives
       the address it touched. Word 9 is the one at pc. */
    uint64_t pcv = 0;
    if (!hv_read_kva(cpu, ap + 8, &pcv, 8) && (pcv >> 40) == 0xfffffe) {
        fprintf(stderr, "hengevm: code from pc-0x20 (pc %llx):", (unsigned long long)pcv);
        for (int i = -8; i < 8; i++) {
            uint32_t insn;
            uint64_t pa;
            if (hv_mmu_access(cpu, pcv + (uint64_t)(int64_t)i * 4, HV_ACC_EXEC, 1, &pa) || hv_phys_read(cpu->m, pa, &insn, 4)) break;
            fprintf(stderr, " %08x", insn);
        }
        fprintf(stderr, "\n");
    }
}

/* A real panic ends in DebuggerCall, which executes `.long 0xe7ffdeff`
   (TRAP_DEBUGGER) and then returns into the panic loop. The text has to be
   taken from the guest here, before the machine stops. */
static void hv_report_kernel_panic(HvCpu *cpu) {
    hv_report_panic_arguments(cpu);
    /* The message may spell the panic differently ("panic(cpu N: ...", "panic: ...",
       "Panic(cpu N: ..."), and the reason text follows the spelling, so try the
       spellings and any line long enough to be one. */
    static const char *keys[] = {"panic(cpu ", "panic: ", "panic(", "Panic: "};
    int printed = 0;
    for (int k = 0; !printed && k < (int)(sizeof(keys) / sizeof(keys[0])); k++) {
        size_t klen = strlen(keys[k]);
        for (int i = 0; i < cpu->m->nram && !printed; i++) {
            HvRam *ram = &cpu->m->ram[i];
            if (!ram->host || !ram->size) continue;
            for (uint8_t *p = ram->host, *end = ram->host + ram->size; p < end;) {
                uint8_t *hit = memmem(p, (size_t)(end - p), keys[k], klen);
                if (!hit) break;
                p = hit;
                size_t n = 0;
                while (p + n < end && n < 3000 && p[n] && (p[n] == '\n' || p[n] == '\t' || (p[n] >= 32 && p[n] < 127))) n++;
                /* The kernel image holds the printf formats and other static
                   "panic:" strings. A real panic names the CPU and the caller. */
                if (n > 40 && !memchr(p, '%', n) && (memmem(p, n, "caller ", 7) || memmem(p, n, "map_addr=", 9))) {
                    char out[2401];
                    size_t len = 0;
                    for (size_t j = 0; j < n && len < 2400; j++) {
                        uint8_t c = p[j];
                        if (c == '\n' || c == '\t' || (c >= 32 && c < 127)) out[len++] = (char)c;
                    }
                    out[len] = 0;
                    fprintf(stderr, "hengevm: panic text at PA %llx:\n%s\n",
                            (unsigned long long)(ram->pa + (uint64_t)(p - ram->host)), out);
                    printed = 1;
                    break;
                }
                p += klen;
            }
        }
    }
    if (!printed) fprintf(stderr, "hengevm: kernel hit the debugger trap with no panic text in RAM\n");
}

void hv_raise_undef(HvCpu *cpu, uint64_t pc) {
    static int reported;
    if (cpu->el == 0 && ((pc >> 55) & 1) && reported++ < 3) hv_debug_el0_in_kernel(cpu, "undef");
    uint32_t insn = 0;
    uint64_t pa = 0;
    int have = !hv_mmu_access(cpu, pc, HV_ACC_EXEC, cpu->el, &pa) && !hv_phys_read(cpu->m, pa, &insn, 4);
    if (cpu->m->log) {
        fprintf(stderr, "undefined: pc %llx insn %08x el%u\n", (unsigned long long)pc, insn, cpu->el);
        if (cpu->el == 1) { /* a kernel assert: its backtrace, from the frame pointers (lr first) */
            /* Printed raw. Forcing 0xffffff80 rewrites this kernel's 0xfffffe00 pointers. */
            fprintf(stderr, "  backtrace: lr %llx", (unsigned long long)cpu->x[30]);
            uint64_t fp = cpu->x[29];
            for (int i = 0; i < 24 && fp; i++) {
                uint64_t fr[2], fpa;
                if (hv_mmu_access(cpu, fp, HV_ACC_READ, 1, &fpa) || hv_phys_read(cpu->m, fpa, fr, 16)) break;
                fprintf(stderr, " %llx", (unsigned long long)fr[1]);
                if (fr[0] <= fp) break;
                fp = fr[0];
            }
            fprintf(stderr, "\n  vbar %llx\n", (unsigned long long)cpu->vbar_el1);
        }
    }
    if (cpu->el == 1 && have && insn == 0xe7ffdeff) {
        /* DebuggerCall is also how a stackshot enters the debugger. Reason 1
           is that call: the trap is meant to return, and with no debugger
           attached the kernel carries on. Reason 3 is panic, which loops, so
           that trap still stops the machine. */
        if ((cpu->x[0] & 0xffffffffu) == 1) {
            if (cpu->m->log)
                fprintf(stderr, "hengevm: stackshot debugger trap, continuing\n");
            cpu->pc = pc + 4;
            cpu->exit_reason = HV_EXIT_BRANCH;
            return;
        }
        hv_report_kernel_panic(cpu);
        if (cpu->m->log) {
            fprintf(stderr, "hengevm: panic registers x0 %llx x1 %llx x2 %llx x3 %llx lr %llx sp %llx\n",
                    (unsigned long long)cpu->x[0], (unsigned long long)cpu->x[1],
                    (unsigned long long)cpu->x[2], (unsigned long long)cpu->x[3],
                    (unsigned long long)cpu->x[30], (unsigned long long)cpu->sp);
        }
        hv_machine_halt(cpu->m, HV_HALT_PANIC);
    }
    hv_raise_sync(cpu, HV_EC_UNKNOWN, 0, 0, pc);
}

void hv_raise_abort(HvCpu *cpu, int insn, uint64_t va, uint32_t fsc, int wnr, int s1ptw, uint64_t pc) {
    uint32_t ec = insn ? (cpu->el ? HV_EC_IABT_SAME : HV_EC_IABT_LOWER)
                       : (cpu->el ? HV_EC_DABT_SAME : HV_EC_DABT_LOWER);
    uint32_t iss = fsc | (uint32_t)(wnr && !insn) << 6 | (uint32_t)s1ptw << 7;
    hv_raise_sync(cpu, ec, iss, va, pc);
}

void hv_eret(HvCpu *cpu) {
    if (cpu->m) {
        HvStats *st = &cpu->m->stats;
        uint32_t k = st->nelchg++ & 15;
        st->elchg[k].from = cpu->pc, st->elchg[k].to = cpu->elr_el1, st->elchg[k].spsr = cpu->spsr_el1;
        st->elchg[k].kind = 9, st->elchg[k].el = cpu->el;
    }
    int from_guarded = hv_gxf_guarded(cpu);
    if (from_guarded) {
        cpu->pc = cpu->gxf.elr_gl;
        hv_pstate_set(cpu, cpu->gxf.spsr_gl);
    } else {
        cpu->pc = cpu->elr_el1;
        hv_pstate_set(cpu, cpu->spsr_el1);
    }
    if (cpu->gxf.on) hv_gxf_after_eret(cpu, from_guarded);
    cpu->excl_addr = ~0ull;
}

static HvCpu *cpu_by_mpidr(HvMachine *m, uint64_t mpidr) {
    for (int i = 0; i < m->ncpus; i++)
        if (m->cpus[i] && (m->cpus[i]->mpidr & 0xff00ffffffull) == (mpidr & 0xff00ffffffull)) return m->cpus[i];
    return NULL;
}

/* PSCI 1.0. */
static uint64_t psci(HvCpu *cpu, uint64_t fn) {
    static int log = -1;
    if (log < 0) log = getenv("HV_PSCI_LOG") != NULL;
    if (log && ((uint32_t)fn >> 24 == 0x84 || (uint32_t)fn >> 24 == 0xc4))
        fprintf(stderr, "psci %#llx x1 %#llx x2 %#llx x3 %#llx pc %llx\n", (unsigned long long)fn, (unsigned long long)cpu->x[1],
                (unsigned long long)cpu->x[2], (unsigned long long)cpu->x[3], (unsigned long long)cpu->pc);
    switch ((uint32_t)fn) {
    case 0x84000000: return 0x10000;                         /* PSCI_VERSION: 1.0 */
    case 0x84000006: return 2;                               /* MIGRATE_INFO_TYPE: no trusted OS */
    case 0x84000008:                                         /* SYSTEM_OFF */
    case 0x84000009:                                         /* SYSTEM_RESET */
        if (cpu->m->log)
            fprintf(stderr, "hengevm: guest requested %s on cpu %u\n",
                    (uint32_t)fn == 0x84000008 ? "shutdown" : "restart", cpu->index);
        hv_machine_halt(cpu->m, (uint32_t)fn == 0x84000008 ? HV_HALT_SHUTDOWN : HV_HALT_RESET);
        return 0;
    case 0x8400000a: {                                       /* PSCI_FEATURES */
        uint32_t q = (uint32_t)cpu->x[1];
        if (q == 0x84000000 || q == 0x84000002 || q == 0x84000006 || q == 0x84000008 || q == 0x84000009 ||
            q == 0x8400000a || q == 0xc4000003 || q == 0x84000003 || q == 0xc4000004 || q == 0x84000004)
            return 0;
        return (uint64_t)-1;
    }
    case 0x84000002:                                         /* CPU_OFF: until another CPU_ON */
        cpu->off = 1;
        return 0;
    case 0x84000003: case 0xc4000003: {                      /* CPU_ON: target, entry point, context id */
        HvCpu *t = cpu_by_mpidr(cpu->m, cpu->x[1]);
        if (!t) return (uint64_t)-2;                         /* INVALID_PARAMETERS */
        if (!t->off) return (uint64_t)-4;                    /* ALREADY_ON */
        while (!__atomic_load_n(&t->parked_off, __ATOMIC_SEQ_CST)) {
            if (cpu->halted || t->halted) return (uint64_t)-3; /* DENIED: machine is stopping */
            sched_yield(); /* still on its way out of CPU_OFF */
        }
        uint64_t mpidr = t->mpidr, entry = cpu->x[2], context = cpu->x[3];
        if ((uint32_t)fn == 0x84000003) entry = (uint32_t)entry, context = (uint32_t)context;
        /* As at reset: EL1h, MMU and caches off, everything masked. Its thread
           waits on wake_mu, so it cannot see the CPU half reset. */
        pthread_mutex_lock(&t->pc_state->wake_mu);
        HvPerCpu *pcs = t->pc_state;
        if (cpu->halted || t->halted) {
            pthread_mutex_unlock(&pcs->wake_mu);
            return (uint64_t)-3;
        }
        hv_cpu_reset_index(t, cpu->m, t->index);
        t->mpidr = mpidr;
        t->pc = entry;
        t->x[0] = context;
        /* A GXF guest's secondary starts in SPTM, which uses SIMD before it sets CPACR_EL1: start it with FP/SIMD on. */
        if (t->gxf.on) t->cpacr_el1 |= 3ull << 20;
        t->parked_off = 1;
        __atomic_store_n(&t->off, 0, __ATOMIC_RELEASE);
        pcs->wake_pending = 1;
        pthread_cond_signal(&pcs->wake_cv);
        pthread_mutex_unlock(&pcs->wake_mu);
        return 0;
    }
    case 0x84000004: case 0xc4000004: {                      /* AFFINITY_INFO: 0 on, 1 off */
        HvCpu *t = cpu_by_mpidr(cpu->m, cpu->x[1]);
        if (!t) return (uint64_t)-2;
        return t->off ? 1 : 0;
    }
    /* vmapple's paravirtualized PAC (XNU osfmk/arm64/hv_hvc.h): the guest
       cannot program PAC keys itself, so the hypervisor does. HengeVM never
       signs pointers, so there is nothing to program; each call only has to
       succeed (XNU spins on a nonzero x0). */
    case 0xc1000000: /* VMAPPLE_PAC_SET_INITIAL_STATE */
    case 0xc1000002: /* VMAPPLE_PAC_SET_A_KEYS */
    case 0xc1000003: /* VMAPPLE_PAC_SET_B_KEYS */
    case 0xc1000004: /* VMAPPLE_PAC_SET_EL0_DIVERSIFIER */
    case 0xc1000005: /* VMAPPLE_PAC_SET_EL0_DIVERSIFIER_AT_EL1 */
    case 0xc1000006: /* VMAPPLE_PAC_SET_G_KEY */
    case 0xc10000f0: /* VMAPPLE_PAC_NOP */
        return 0;
    case 0xc1000001: /* VMAPPLE_PAC_GET_DEFAULT_KEYS: x2 = default ROP id, x3 = default JOP id */
        cpu->x[2] = 0x524f50; /* the values only name keys, and no key is ever used */
        cpu->x[3] = 0x4a4f50;
        return 0;
    /* Apple security HVC the restore OS makes through the secure monitor (the
       ignition / expert family the kernel's security code routes through): the
       hypervisor holds the security state the guest's checks run against, so the
       call is served here instead of being left to the guest to fail on. */
    case 0x8300ff01:
        return 0;
    default:
        if (cpu->m->log) fprintf(stderr, "hengevm: unknown hypervisor call %#llx (x1 %#llx) at el%u\n",
                                 (unsigned long long)fn, (unsigned long long)cpu->x[1], cpu->el);
        return (uint64_t)-1;                                 /* NOT_SUPPORTED */
    }
}

/* Bring-up aid: x0-x3, and any string they point to (read with the current EL's mapping). */
void hv_debug_args(HvCpu *cpu) {
    for (int i = 0; i < 4; i++) fprintf(stderr, " x%d=%llx", i, (unsigned long long)cpu->x[i]);
    fprintf(stderr, "\n");
    for (int i = 0; i < 4; i++) {
        char str[161];
        int n = 0;
        for (; n < 160; n++) {
            uint64_t pa;
            if (hv_mmu_access(cpu, cpu->x[i] + n, HV_ACC_READ, cpu->el, &pa) || hv_phys_read(cpu->m, pa, &str[n], 1) ||
                str[n] < 9 || (unsigned char)str[n] > 126)
                break;
        }
        str[n] = 0;
        if (n >= 4) fprintf(stderr, "    x%d -> \"%s\"\n", i, str);
    }
}

int hv_exception_insn(HvCpu *cpu, uint32_t insn, uint64_t pc) {
    uint32_t imm16 = (insn >> 5) & 0xffff;
    uint32_t opc = (insn >> 21) & 7, ll = insn & 3;
    if (opc == 0 && ll == 1 && cpu->m->log >= 3) {
        fprintf(stderr, "svc #%x at %llx el%u:", imm16, (unsigned long long)pc, cpu->el);
        hv_debug_args(cpu);
    }
    if (opc == 0 && ll == 1) { /* SVC: ELR is the next instruction */
        hv_take_exception(cpu, HV_EXC_SYNC, HV_EC_SVC64 << 26 | 1u << 25 | imm16, 0, 0, pc + 4);
        return 1;
    }
    if (opc == 0 && ll == 2 && cpu->el == 1) { /* HVC: the hypervisor's PSCI and vmapple's PAC calls */
        cpu->x[0] = psci(cpu, cpu->x[0]);
        if (!cpu->halted && !cpu->off) return 0; /* like a call: the block carries on (xnu makes one per context switch) */
        cpu->pc = pc + 4;
        cpu->exit_reason = cpu->halted ? HV_EXIT_HALT : HV_EXIT_BRANCH; /* CPU_OFF: the dispatcher parks it */
        return 1;
    }
    if (opc == 1 && ll == 0) { /* BRK */
        hv_take_exception(cpu, HV_EXC_SYNC, HV_EC_BRK << 26 | 1u << 25 | imm16, 0, 0, pc);
        return 1;
    }
    /* SMC with no EL3, HVC from EL0, HLT without halting debug, DCPS: undefined. */
    hv_raise_undef(cpu, pc);
    return 1;
}

int hv_check_interrupts(HvCpu *cpu) {
    HvMachine *m = cpu->m;
    HvPerCpu *p = cpu->pc_state;
    (void)m;
    if (p->fiq_line && !(cpu->daif & HV_PSTATE_F)) {
        hv_take_exception(cpu, HV_EXC_FIQ, 0, 0, 0, cpu->pc);
        return 1;
    }
    if (p->irq_line && !(cpu->daif & HV_PSTATE_I)) {
        hv_take_exception(cpu, HV_EXC_IRQ, 0, 0, 0, cpu->pc);
        return 1;
    }
    return 0;
}
