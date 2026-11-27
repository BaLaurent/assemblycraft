/* web_threads.c - pthread_* and usleep for the web build, which has no threads.
 *
 * The only thread the game starts is stream.asm's generator worker. pthread_create failing with EAGAIN makes
 * stream_thread_start fall back to generating chunks inline, so the mutex and condition variable calls are never
 * contended: they are no-ops, and a wait (which would block forever on one thread) is a fatal error. */
#include <stdint.h>

#include "rc.h"

#define L_EAGAIN 11     /* Linux errno numbering, like every result the guest sees */
#define L_ESRCH 3

int web_pthread_create(void *thread, void *attr, uint64_t start, void *arg)
{
    (void)thread; (void)attr; (void)start; (void)arg;
    return L_EAGAIN;
}

int web_pthread_join(uint64_t thread, void *retval)
{
    (void)thread; (void)retval;
    return L_ESRCH;
}

int web_pthread_mutex_lock(void *mutex) { (void)mutex; return 0; }
int web_pthread_mutex_unlock(void *mutex) { (void)mutex; return 0; }
int web_pthread_cond_signal(void *cond) { (void)cond; return 0; }
int web_pthread_cond_broadcast(void *cond) { (void)cond; return 0; }

int web_pthread_cond_wait(void *cond, void *mutex)
{
    (void)cond; (void)mutex;
    rc_fatal("web: pthread_cond_wait without threads");
}

/* Every loop that sleeps with usleep also swaps buffers or polls events, and both yield a frame to the browser. */
int web_usleep(unsigned usec)
{
    (void)usec;
    return 0;
}
