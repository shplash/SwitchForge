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
    uint64_t *spin_frame;
    volatile uint32_t *spin_poll;
    unsigned spin_enters, spin_waits, spin_leaves, spin_count, spin_stage;
};

static pthread_key_t fixture_spin_key;
static uint64_t fixture_spin_return;

void thr_svc_enter(uint64_t *regs, uint64_t orig) {
    struct sf_x18_thread *test = pthread_getspecific(fixture_spin_key);
    assert(test && orig == 0x580 && !test->spin_stage && regs);
    uintptr_t slot = (uintptr_t)pthread_getspecific(g_keygslot) - 1;
    assert(slot < GATE_SLOTS);
    assert((uintptr_t)regs == dm_gate_top[slot] - 800);
    uintptr_t low = (uintptr_t)test->gate_mapping + 16384;
    uintptr_t high = low + GATE_STACK_SIZE;
    assert((uintptr_t)regs >= low && (uintptr_t)regs + 800 <= high);
    test->spin_frame = regs;
    test->spin_enters++;
    test->spin_stage = 1;
}

void dm_spin_wait(uint64_t ret, uint64_t orig) {
    struct sf_x18_thread *test = pthread_getspecific(fixture_spin_key);
    assert(test && test->spin_stage == 1 && test->spin_frame);
    assert(ret == fixture_spin_return && orig == 0x580);
    assert(test->spin_poll && *test->spin_poll == 0);
    test->spin_waits++;
    test->spin_count++;
    test->spin_stage = 2;
    *test->spin_poll = 1;
}

void thr_svc_leave(void) {
    struct sf_x18_thread *test = pthread_getspecific(fixture_spin_key);
    assert(test && test->spin_stage == 2 && test->spin_frame);
    test->spin_leaves++;
    test->spin_stage = 0;
    test->spin_frame = NULL;
}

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
    assert(!pthread_setspecific(fixture_spin_key, test));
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
        assert(invoke_x18(m, 0x500, 0) == UINT64_C(0x40000));
        assert((uintptr_t)pthread_getspecific(g_key18) == UINT64_C(0x40000));
        unsigned reads = fixture_clock_reads;
        uint64_t before = guest_ticks();
        uint64_t counter = invoke_x18(m, 0x10, 0);
        uint64_t after = guest_ticks();
        assert(counter >= before && counter <= after);
        assert(fixture_clock_reads == reads + 1);
        assert((uintptr_t)pthread_getspecific(g_key18) == counter);
        volatile uint32_t spin_ready = 0;
        test->spin_poll = &spin_ready;
        assert(invoke_x18(m, 0x580, (uintptr_t)&spin_ready) == 1);
        assert(spin_ready == 1 && test->spin_count == i + 1);
        assert(test->spin_enters == i + 1 && test->spin_waits == i + 1 &&
               test->spin_leaves == i + 1 && !test->spin_stage && !test->spin_frame);
        test->spin_poll = NULL;
        rendezvous();
    }
    assert((uintptr_t)pthread_getspecific(g_keytlr) == test->tlr);
    assert((uintptr_t)pthread_getspecific(g_keygate) == test->gate);
    assert(test->spin_count == 64 && test->spin_enters == 64 &&
           test->spin_waits == 64 && test->spin_leaves == 64 && !test->spin_stage);
    fprintf(stderr, "executed x18 native pthread=%u iterations=64 spin_gates=%u real_gate_frame=PASS callback_order=PASS clock_gates=%u ABI=PASS\n",
            test->number, test->spin_waits, fixture_clock_reads);
    return NULL;
}

static void execute_x18(module_t *module) {
    unsigned spin_descriptors = 0;
    for (unsigned i = 0; i < (1u << GATE_BITS); i++) {
        if (g_gate[i].ret && g_gate[i].kind == G_SPIN && g_gate[i].orig == 0x580) {
            fixture_spin_return = g_gate[i].ret;
            spin_descriptors++;
        }
    }
    assert(spin_descriptors == 1 && fixture_spin_return);
    assert(!pthread_key_create(&fixture_spin_key, NULL));
    struct sf_x18_abi negative;
    memset(&negative, 0, sizeof negative);
    assert(sf_x18_invoke(module->base + 0x560, 0x55, &negative) == 0x55);
    for (unsigned i = 0; i < 27; i++) {
        if (i == 0 || i == 11 || i == 22) assert(negative.before[i] != negative.after[i]);
        else assert(negative.before[i] == negative.after[i]);
    }
    assert(negative.after[0] == 0xdead && negative.after[11] == 0x55);
    assert(negative.after[22] == UINT64_C(0x60000000));
    fprintf(stderr, "signed ABI negative control executed deliberate x19=0xdead, d8=0x55, NZCV=0x60000000 corruption; detector=PASS\n");
    pthread_t threads[2];
    struct sf_x18_thread tests[] = {
        {.module = module, .number = 0, .seed = UINT64_C(0x1234567887654321)},
        {.module = module, .number = 1, .seed = UINT64_C(0xfedcba9876543210)}
    };
    alarm(60);
    for (unsigned i = 0; i < 2; i++) assert(!pthread_create(&threads[i], NULL, execute_x18_thread, &tests[i]));
    for (unsigned i = 0; i < 2; i++) assert(!pthread_join(threads[i], NULL));
    alarm(0);
    assert(tests[0].tls != tests[1].tls && tests[0].tlr != tests[1].tlr && tests[0].gate != tests[1].gate);
    assert(tests[0].spin_count == 64 && tests[1].spin_count == 64);
    assert(!pthread_key_delete(fixture_spin_key));
    for (unsigned i = 0; i < 2; i++)
        assert(!munmap(tests[i].gate_mapping, GATE_STACK_SIZE + 16384));
    assert(!pthread_key_delete(g_keyown) && !pthread_key_delete(g_keygslot));
    assert(!pthread_cond_destroy(&fixture_cond) && !pthread_mutex_destroy(&fixture_lock));
}
