/* web_net.h - the socket system calls of the web build (web/web_net.c), called by web_sys.c's rc_syscall.
 * Arguments and results follow the Linux x86-64 syscall contract: pointers are guest addresses, the result is
 * >= 0 or -errno with Linux numbering. Socket fds are WEB_NET_FD_BASE .. WEB_NET_FD_BASE + WEB_NET_MAX - 1. */
#ifndef WEB_NET_H
#define WEB_NET_H
#include <stdint.h>
#define WEB_NET_FD_BASE 1000
#define WEB_NET_MAX 64
int web_net_is_fd(int64_t fd);
int64_t web_net_socket(int64_t domain, int64_t type, int64_t proto);
int64_t web_net_bind(int64_t fd, uint64_t addr, int64_t len);
int64_t web_net_connect(int64_t fd, uint64_t addr, int64_t len);
int64_t web_net_getsockname(int64_t fd, uint64_t addr, uint64_t lenp);
int64_t web_net_setsockopt(int64_t fd, int64_t level, int64_t name, uint64_t val, int64_t len);
int64_t web_net_sendto(int64_t fd, uint64_t buf, int64_t len, int64_t flags, uint64_t addr, int64_t alen);
int64_t web_net_recvfrom(int64_t fd, uint64_t buf, int64_t len, int64_t flags, uint64_t addr, uint64_t alenp);
int64_t web_net_close(int64_t fd);
#endif
