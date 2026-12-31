// VDAP Windows x64. Keep the V runtime's handle, cleanup and join ABI.
// The child publishes its actual Windows id before the creator returns.
// The debugger intercepts link before the child can execute user code.
typedef __v_thread (*__vdap_create_fn)(__v_thread_start_fn, void*, void (*)(void*));
typedef struct {
    __v_thread_start_fn start;
    void *arg;
    void (*cleanup)(void*);
    HANDLE ready, run;
    DWORD id;
} __vdap_launch;

#ifdef _MSC_VER
#define VDAP_MARK __declspec(noinline)
#else
#define VDAP_MARK V_NOINLINE
#endif
static VDAP_MARK void __vdap_link(DWORD id, void *target) {
    volatile DWORD observed = id;
    (void)observed;
    (void)target;
}
static VDAP_MARK void __vdap_exit(void) {
    volatile int done = 1;
    (void)done;
}
static VDAP_MARK void __vdap_wait(void) {
    volatile int waiting = 1;
    (void)waiting;
}
static void __vdap_cancel(void *p) {
    __vdap_launch *s = (__vdap_launch*)p;
    CloseHandle(s->ready);
    CloseHandle(s->run);
    if (s->cleanup) s->cleanup(s->arg);
    __v_thread_free(p);
}
static void *__vdap_child(void *p) {
    __vdap_launch *s = (__vdap_launch*)p;
    s->id = GetCurrentThreadId();
    if (!SetEvent(s->ready) || WaitForSingleObject(s->run, INFINITE) != WAIT_OBJECT_0) abort();
    __v_thread_start_fn start = s->start;
    void *arg = s->arg;
    CloseHandle(s->run);
    __v_thread_free(s);
    void *result = start(arg);
    __vdap_exit();
    return result;
}
static VDAP_MARK __v_thread __vdap_dispatch(__vdap_create_fn create, void *target,
        __v_thread_start_fn start, void *arg, void (*cleanup)(void*)) {
    if (!IsDebuggerPresent()) return create(start, arg, cleanup);
    __vdap_launch *s = (__vdap_launch*)__v_thread_alloc(sizeof(__vdap_launch));
    s->start = start;
    s->arg = arg;
    s->cleanup = cleanup;
    s->ready = CreateEventA(NULL, FALSE, FALSE, NULL);
    s->run = CreateEventA(NULL, FALSE, FALSE, NULL);
    if (!s->ready || !s->run) abort();
    __v_thread thread = create(__vdap_child, s, __vdap_cancel);
    __vdap_wait();
    if (WaitForSingleObject(s->ready, INFINITE) != WAIT_OBJECT_0) abort();
    CloseHandle(s->ready);
    __vdap_link(s->id, target);
    if (!SetEvent(s->run)) abort();
    return thread;
}
// The Windows channel semaphore takes this path only when it must sleep.
// Let the debugger release the other threads before a blocking call.
#define __vdap_sleep(cv, lock, ms, flags) \
    (__vdap_wait(), SleepConditionVariableSRW(cv, lock, ms, flags))
#define __v_thread_join(thread) (__vdap_wait(), __v_thread_join(thread))
#undef VDAP_MARK
