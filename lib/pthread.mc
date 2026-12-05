// pthread.mc — POSIX-pthread wrapper for libraries that talk to
// pthread-aware C code (libpulse, OpenAL, libuv, libcurl, GL
// drivers, anything that uses pthread mutexes / condvars / TLS
// internally).
//
// Minc's default thread_create uses raw clone(2): no libc TCB
// allocated, no entry in glibc's internal pthread list, no
// %fs / tpidr_el0 setup. That's fine for any thread that only
// touches minc-managed state — it's smaller and faster. But it
// deadlocks the first time a C library reads its own pthread TCB
// at a fixed offset from %fs, because that offset holds garbage
// (or the main thread's TCB) instead of the worker's.
//
// For threads that call into such libraries, use this module's
// pthread_thread_create / pthread_thread_join. The thread is then
// a full libc-registered pthread and behaves correctly inside
// pthread_mutex_lock, pthread_cond_wait, errno reads, __thread
// variables, and so on.
// The compiler refuses a thread_create entry whose direct calls reach
// a library function.
//
// Coexistence in a single process: minc thread_create threads and
// pthread threads share VM, fds, and signal mask state at the
// kernel level. The userspace registries are independent — glibc
// only tracks its own threads, minc only tracks its own. The
// constraint is one-directional: whichever thread calls into a
// pthread-aware library must itself be a pthread. Raw threads can
// safely spawn other raw threads (just clone again); they can
// not safely spawn pthreads, because pthread_create itself touches
// glibc state.

when os(linux) {

extern "libc.so.6" {
    i32 pthread_create(i64* thread, void* attr, void* start_routine, void* arg);
    i32 pthread_join(i64 thread, void** retval);
}

struct PThread {
    i64 handle;
}

// Spawn entry(arg) on a libc-managed pthread. Returns true on
// success; on failure, *t is left untouched.
bool pthread_thread_create(PThread* t, fn(void*): void entry, void* arg) {
    return pthread_create(&t.handle, null, cast(void*, entry), arg) == 0;
}

void pthread_thread_join(PThread* t) {
    pthread_join(t.handle, null);
}

}  // when os(linux)
