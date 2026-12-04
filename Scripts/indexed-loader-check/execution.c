struct sf_x18_abi {
    uint64_t before[27], after[27];
};
extern uint64_t sf_x18_invoke(const void *, uint64_t, struct sf_x18_abi *);
static __thread unsigned fixture_clock_reads;
void guest_clock_read_wait(void) { fixture_clock_reads++; }
uint64_t guest_ticks(void) { return now_ns() * 12 / 625; }
uint64_t svc_dispatch(int num, uint64_t *regs, uint64_t orig) {
    (void)num; (void)regs; (void)orig; abort();
}
void thr_svc_enter(uint64_t *regs, uint64_t orig) { (void)regs; (void)orig; abort(); }
void thr_svc_leave(void) { abort(); }
void dm_spin_wait(uint64_t ret, uint64_t orig) { (void)ret; (void)orig; abort(); }
void dm_thread_returned(void) { abort(); }

static uint64_t invoke_x18(module_t *m, unsigned offset, uint64_t argument) {
    struct sf_x18_abi abi;
    memset(&abi, 0, sizeof abi);
    uint64_t result = sf_x18_invoke(m->base + offset, argument, &abi);
    for (unsigned i = 0; i < 27; i++) {
        if (abi.before[i] != abi.after[i])
            fprintf(stderr, "x18 ABI mismatch entry=%#x field=%u before=%#llx after=%#llx\n",
                    offset, i, (unsigned long long)abi.before[i], (unsigned long long)abi.after[i]);
        assert(abi.before[i] == abi.after[i]);
    }
    assert(abi.before[22] == UINT64_C(0xa0000000));
    assert(abi.before[25] == 0x5a5a && abi.before[26] == 0xa5a5);
    return result;
}

static pthread_mutex_t fixture_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t fixture_cond = PTHREAD_COND_INITIALIZER;
static unsigned fixture_arrivals, fixture_generation;
static void rendezvous(void) {
    assert(!pthread_mutex_lock(&fixture_lock));
    unsigned generation = fixture_generation;
    if (++fixture_arrivals == 2) {
        fixture_arrivals = 0;
        fixture_generation++;
        assert(!pthread_cond_broadcast(&fixture_cond));
    } else while (generation == fixture_generation)
        assert(!pthread_cond_wait(&fixture_cond, &fixture_lock));
    assert(!pthread_mutex_unlock(&fixture_lock));
}

struct sf_x18_thread {
    module_t *module;
    unsigned number;
    uint64_t seed, tls, tlr, gate;
    void *gate_mapping;
};

static void *execute_x18_thread(void *argument) {
    struct sf_x18_thread *test = argument;
    module_t *m = test->module;
    guest_thread_init();
    guest_gate_stack(0);
    test->tls = (uintptr_t)pthread_getspecific(g_keytls);
    test->tlr = (uintptr_t)pthread_getspecific(g_keytlr);
    test->gate = (uintptr_t)pthread_getspecific(g_keygate);
    uintptr_t slot = (uintptr_t)pthread_getspecific(g_keygslot) - 1;
    assert(slot < GATE_SLOTS);
    test->gate_mapping = (void *)(uintptr_t)(dm_gate_top[slot] - GATE_STACK_SIZE - 16384);
    assert(!pthread_getspecific(g_key18));
    for (unsigned i = 0; i < 64; i++) {
        uint64_t seed = test->seed + i;
        assert(invoke_x18(m, 0x120, seed) == seed);
        rendezvous();
        assert(invoke_x18(m, 0x100, 0) == seed);
        assert((uintptr_t)pthread_getspecific(g_key18) == seed);
        assert(invoke_x18(m, 0x140, seed) == seed + 1);
        assert((uintptr_t)pthread_getspecific(g_key18) == seed + 1);
        assert(invoke_x18(m, 0x180, seed) == (uint32_t)seed);
        assert((uintptr_t)pthread_getspecific(g_key18) == (uint32_t)seed);
        uint64_t memory[] = {seed, seed + 7, seed + 11};
        assert(invoke_x18(m, 0x1c0, (uintptr_t)memory) == seed);
        assert((uintptr_t)pthread_getspecific(g_key18) == (uintptr_t)(memory + 1));
        assert(invoke_x18(m, 0x200, (uintptr_t)memory) == seed + 7);
        assert((uintptr_t)pthread_getspecific(g_key18) == (uintptr_t)(memory + 1));
        assert(invoke_x18(m, 0x240, (uintptr_t)memory) == (uintptr_t)(memory + 1));
        assert(memory[0] == seed && memory[1] == 0x5634 && memory[2] == seed + 11);
        assert((uintptr_t)pthread_getspecific(g_key18) == (uintptr_t)(memory + 1));
        assert(invoke_x18(m, 0x280, 0) == 0);
        assert(invoke_x18(m, 0x280, 2) == 0);
        assert(invoke_x18(m, 0x280, 3) == 1);
        uintptr_t target = (uintptr_t)m->base + 0x380;
        assert(invoke_x18(m, 0x300, target) == 0x71);
        assert(invoke_x18(m, 0x340, (uintptr_t)&target) == 0x71);
        assert(invoke_x18(m, 0x3c0, 0) == target);
        assert(invoke_x18(m, 0x400, 0) == (uintptr_t)m->base + 0x8000);
        assert(invoke_x18(m, 0x440, 0) == test->tls);
        assert((uintptr_t)pthread_getspecific(g_key18) == test->tls);
        assert(invoke_x18(m, 0x480, 0) == test->tlr);
        assert((uintptr_t)pthread_getspecific(g_key18) == test->tlr);
        uint64_t changed_tls = test->tls + 32;
        assert(invoke_x18(m, 0x4c0, changed_tls) == changed_tls);
        assert((uintptr_t)pthread_getspecific(g_keytls) == changed_tls);
        assert(invoke_x18(m, 0x440, 0) == changed_tls);
        assert(!pthread_setspecific(g_keytls, (void *)(uintptr_t)test->tls));
        assert(invoke_x18(m, 0x500, 0) == 0x80000);
        assert((uintptr_t)pthread_getspecific(g_key18) == 0x80000);
        unsigned reads = fixture_clock_reads;
        uint64_t before = guest_ticks();
        uint64_t counter = invoke_x18(m, 0x10, 0);
        uint64_t after = guest_ticks();
        assert(counter >= before && counter <= after);
        assert(fixture_clock_reads == reads + 1);
        assert((uintptr_t)pthread_getspecific(g_key18) == counter);
        rendezvous();
    }
    assert((uintptr_t)pthread_getspecific(g_keytlr) == test->tlr);
    assert((uintptr_t)pthread_getspecific(g_keygate) == test->gate);
    fprintf(stderr, "executed x18 native pthread=%u iterations=64 clock_gates=%u ABI=PASS\n",
            test->number, fixture_clock_reads);
    return NULL;
}

static void execute_x18(module_t *module) {
    struct sf_x18_abi negative;
    memset(&negative, 0, sizeof negative);
    assert(sf_x18_invoke(module->base + 0x560, 0x55, &negative) == 0x55);
    for (unsigned i = 0; i < 27; i++) {
        if (i == 0 || i == 11 || i == 22) assert(negative.before[i] != negative.after[i]);
        else assert(negative.before[i] == negative.after[i]);
    }
    assert(negative.after[0] == 0xdead && negative.after[11] == 0x55);
    assert(negative.after[22] == UINT64_C(0x60000000));
    fprintf(stderr, "signed ABI corruption control detected x19/d8/NZCV changes\n");
    pthread_t threads[2];
    struct sf_x18_thread tests[] = {
        {.module = module, .number = 0, .seed = UINT64_C(0x1234567887654321)},
        {.module = module, .number = 1, .seed = UINT64_C(0xfedcba9876543210)}
    };
    for (unsigned i = 0; i < 2; i++) assert(!pthread_create(&threads[i], NULL, execute_x18_thread, &tests[i]));
    for (unsigned i = 0; i < 2; i++) assert(!pthread_join(threads[i], NULL));
    assert(tests[0].tls != tests[1].tls && tests[0].tlr != tests[1].tlr && tests[0].gate != tests[1].gate);
    for (unsigned i = 0; i < 2; i++)
        assert(!munmap(tests[i].gate_mapping, GATE_STACK_SIZE + 16384));
    assert(!pthread_key_delete(g_keyown) && !pthread_key_delete(g_keygslot));
    assert(!pthread_cond_destroy(&fixture_cond) && !pthread_mutex_destroy(&fixture_lock));
}
