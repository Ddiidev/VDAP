// VDAP thread hooks. Keep the V runtime's handle, cleanup and join ABI.
// The child publishes its actual OS thread id before the creator returns.
// The debugger intercepts link before the child can execute user code.
typedef __v_thread (*__vdap_create_fn)(__v_thread_start_fn, void*, void (*)(void*));

#ifdef _WIN32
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
#else
#include <sys/syscall.h>
FILE *fopen(const char *, const char *);
char *fgets(char *, int, FILE *);
int fclose(FILE *);
long syscall(long number, ...);
int pthread_mutex_init(void *, void *);
int pthread_mutex_lock(void *);
int pthread_mutex_unlock(void *);
int pthread_mutex_destroy(void *);
int pthread_cond_init(void *, void *);
int pthread_cond_signal(void *);
int pthread_cond_wait(void *, void *);
int pthread_cond_destroy(void *);
typedef struct {
    __v_thread_start_fn start;
    void *arg;
    void (*cleanup)(void*);
    pthread_mutex_t mu;
    pthread_cond_t cv;
    int ready;
    int go;
    unsigned long id;
} __vdap_launch;

#define VDAP_MARK V_NOINLINE
static int __vdap_debugger_present(void) {
    FILE *f = fopen("/proc/self/status", "r");
    if (!f) return 0;
    char line[256];
    int traced = 0;
    const char *key = "TracerPid:";
    while (fgets(line, (int)sizeof(line), f)) {
        int i = 0;
        while (key[i] && line[i] == key[i]) i++;
        if (!key[i]) {
            const char *p = line + i;
            while (*p == ' ' || *p == '\t') p++;
            int pid = 0;
            while (*p >= '0' && *p <= '9') pid = pid * 10 + (*p++ - '0');
            traced = pid != 0;
            break;
        }
    }
    fclose(f);
    return traced;
}
static VDAP_MARK void __vdap_link(unsigned long id, void *target) {
    volatile unsigned long observed = id;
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
    pthread_cond_destroy(&s->cv);
    pthread_mutex_destroy(&s->mu);
    if (s->cleanup) s->cleanup(s->arg);
    __v_thread_free(p);
}
static void *__vdap_child(void *p) {
    __vdap_launch *s = (__vdap_launch*)p;
    pthread_mutex_lock(&s->mu);
    s->id = (unsigned long)syscall(SYS_gettid);
    s->ready = 1;
    pthread_cond_signal(&s->cv);
    while (!s->go) pthread_cond_wait(&s->cv, &s->mu);
    pthread_mutex_unlock(&s->mu);
    __v_thread_start_fn start = s->start;
    void *arg = s->arg;
    pthread_cond_destroy(&s->cv);
    pthread_mutex_destroy(&s->mu);
    __v_thread_free(s);
    void *result = start(arg);
    __vdap_exit();
    return result;
}
static VDAP_MARK __v_thread __vdap_dispatch(__vdap_create_fn create, void *target,
        __v_thread_start_fn start, void *arg, void (*cleanup)(void*)) {
    if (!__vdap_debugger_present()) return create(start, arg, cleanup);
    __vdap_launch *s = (__vdap_launch*)__v_thread_alloc(sizeof(__vdap_launch));
    s->start = start;
    s->arg = arg;
    s->cleanup = cleanup;
    s->ready = 0;
    s->go = 0;
    s->id = 0;
    pthread_mutex_init(&s->mu, NULL);
    pthread_cond_init(&s->cv, NULL);
    __v_thread thread = create(__vdap_child, s, __vdap_cancel);
    __vdap_wait();
    pthread_mutex_lock(&s->mu);
    while (!s->ready) pthread_cond_wait(&s->cv, &s->mu);
    unsigned long id = s->id;
    pthread_mutex_unlock(&s->mu);
    __vdap_link(id, target);
    pthread_mutex_lock(&s->mu);
    s->go = 1;
    pthread_cond_signal(&s->cv);
    pthread_mutex_unlock(&s->mu);
    return thread;
}
#define __vdap_sem_wait(s) (__vdap_wait(), sem_wait(s))
#define __vdap_cond_wait(c, m) (__vdap_wait(), pthread_cond_wait(c, m))
#define __v_thread_join(thread) (__vdap_wait(), __v_thread_join(thread))
#undef VDAP_MARK
#endif
