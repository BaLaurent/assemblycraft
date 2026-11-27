/* web_net.c - the socket system calls of the web build: the game's UDP sockets carried over one WebSocket each.
 *
 * Each socket gets a WebSocket to the acgate gateway (server/acgate.asm), which owns a real UDP socket on the
 * VPS for it. The WebSocket opens on the socket's first sendto, so a socket that never sends costs none. When the
 * gateway closes it, a later sendto reopens it, at most once per backoff period: 1 s, doubling up to 30 s, back
 * to 1 s once a connection opens. A message on the wire is an NADDR header followed by the datagram:
 *     bytes 0..3 IPv4 address (network order), 4..5 port (network order), 6..7 zero.
 * Browser -> gateway: the NADDR is the destination. Gateway -> browser: the NADDR is the source.
 * The header bytes are the very bytes of sockaddr_in at offsets 4..7 (address) and 2..3 (port).
 *
 * Sockets are always non-blocking. Guest addresses are real wasm addresses (the guest memory is identity mapped),
 * so the JS side reads and writes HEAPU8 at the guest pointers directly. Messages are only received while the
 * browser's event loop runs, which is the case in every frame yield (rc_after_swap / rc_after_poll).
 *
 * Gateway URL: the page's `gate` query parameter, else wss://icesflow.com/acgate. */
#include <emscripten.h>
#include <stdint.h>
#include <string.h>

#include "web_net.h"

/* Linux errno values */
enum {
    NET_EBADF = 9, NET_EAGAIN = 11, NET_EFAULT = 14, NET_EINVAL = 22, NET_EMFILE = 24, NET_EDESTADDRREQ = 89,
    NET_EMSGSIZE = 90, NET_EPROTONOSUPPORT = 93, NET_EAFNOSUPPORT = 97, NET_ENETUNREACH = 101
};

#define AF_INET_LINUX 2
#define SOCK_DGRAM_LINUX 2
#define SOCKADDR_IN_LEN 16
#define EPHEMERAL_PORT_BASE 49152
#define NET_MAX_DATAGRAM 2048   /* the gateway closes the connection on a larger payload */

static struct {
    int used;
    uint16_t port;      /* bound port, host order; 0 = not bound */
} slots[WEB_NET_MAX];

/* Create the JS side once: Module.acNet (one entry per slot) and the helpers that open a slot's WebSocket.
 * acNetOpen(n) returns false when the browser refuses the URL; acNetAttempt(n) also starts the next backoff period. */
EM_JS(void, js_net_setup, (void), {
    if (Module.acNet) return;
    Module.acNet = [];
    Module.acNetOpen = function (n) {
        var url = new URLSearchParams(location.search).get('gate') || 'wss://icesflow.com/acgate';
        var ws;
        try {
            ws = new WebSocket(url);
        } catch (e) {
            console.error('web_net: cannot open WebSocket ' + url + ': ' + e);
            return false;
        }
        ws.binaryType = 'arraybuffer';
        n.ws = ws;
        ws.onopen = function () {
            if (n.ws !== ws) return;
            n.delay = 1000;
            for (var i = 0; i < n.tx.length; i++) ws.send(n.tx[i]);
            n.tx.length = 0;
        };
        ws.onmessage = function (ev) {
            if (n.ws !== ws || !(ev.data instanceof ArrayBuffer)) return;
            if (n.rx.length < 4096) n.rx.push(new Uint8Array(ev.data));
        };
        ws.onerror = function () {
            if (n.ws === ws) console.warn('web_net: WebSocket error on ' + url);
        };
        ws.onclose = function (ev) {
            if (n.ws !== ws) return;
            console.warn('web_net: gateway connection closed (code ' + ev.code + ')');
        };
        return true;
    };
    Module.acNetAttempt = function (n) {
        if (!Module.acNetOpen(n)) return false;
        n.retryAt = performance.now() + n.delay;
        n.delay = Math.min(n.delay * 2, 30000);
        return true;
    };
});

/* Give slot `slot` a fresh state with no WebSocket yet. */
EM_JS(void, js_net_reset, (int slot), {
    Module.acNet[slot] = { ws: null, rx: [], tx: [], retryAt: 0, delay: 1000 };
});

/* Close slot's WebSocket and forget it. */
EM_JS(void, js_net_close, (int slot), {
    var n = Module.acNet && Module.acNet[slot];
    if (!n) return;
    var ws = n.ws;
    n.ws = null;
    if (ws && ws.readyState < 2) ws.close(1000);
    Module.acNet[slot] = null;
});

/* Send one datagram: NADDR(destination sockaddr_in at `dst`) + `len` bytes at `buf`. The slot's first datagram opens
 * its WebSocket and waits in tx until it is open. Returns len, or -ENETUNREACH when the gateway connection is closed
 * (a new one is started once the backoff period has passed) or the browser refuses the URL. */
EM_JS(int, js_net_send, (int slot, unsigned buf, int len, unsigned dst), {
    var n = Module.acNet[slot];
    var ws = n.ws;
    if (ws && ws.readyState > 1) {
        if (performance.now() >= n.retryAt) {
            n.rx.length = 0;
            n.tx.length = 0;
            Module.acNetAttempt(n);
        }
        return -101;
    }
    var msg = new Uint8Array(8 + len);
    msg.set(HEAPU8.subarray(dst + 4, dst + 8), 0);
    msg.set(HEAPU8.subarray(dst + 2, dst + 4), 4);
    if (len > 0) msg.set(HEAPU8.subarray(buf, buf + len), 8);
    if (!ws) {
        if (!Module.acNetAttempt(n)) return -101;
        n.tx.push(msg);
        return len;
    }
    if (ws.readyState === 0) {
        if (n.tx.length < 64) n.tx.push(msg);
    } else {
        ws.send(msg);
    }
    return len;
});

/* Pop one received message into buf (at most len bytes) and fill the sockaddr_in at `src` and the length word
 * at `srclenp` when src is non-zero. Returns the copied length or -EAGAIN. */
EM_JS(int, js_net_recv, (int slot, unsigned buf, int len, unsigned src, unsigned srclenp), {
    var n = Module.acNet[slot];
    var msg;
    do {
        msg = n.rx.shift();
        if (!msg) return -11;
    } while (msg.length < 8);
    var cnt = Math.min(len, msg.length - 8);
    if (cnt > 0) HEAPU8.set(msg.subarray(8, 8 + cnt), buf);
    if (src) {
        HEAPU8[src] = 2;
        HEAPU8[src + 1] = 0;
        HEAPU8.set(msg.subarray(4, 6), src + 2);
        HEAPU8.set(msg.subarray(0, 4), src + 4);
        HEAPU8.fill(0, src + 8, src + 16);
        if (srclenp) {
            HEAPU8[srclenp] = 16;
            HEAPU8.fill(0, srclenp + 1, srclenp + 4);
        }
    }
    return cnt;
});

static int slot_of(int64_t fd)
{
    if (fd < WEB_NET_FD_BASE || fd >= WEB_NET_FD_BASE + WEB_NET_MAX)
        return -1;
    int s = (int)(fd - WEB_NET_FD_BASE);
    return slots[s].used ? s : -1;
}

/* A guest range [addr, addr + len) as a 32-bit wasm address, or NULL when it cannot be one. */
static unsigned char *guest_ptr(uint64_t addr, uint64_t len)
{
    if (addr == 0 || addr > UINT32_MAX || len > UINT32_MAX - addr)
        return NULL;
    return (unsigned char *)(uintptr_t)addr;
}

int web_net_is_fd(int64_t fd)
{
    return fd >= WEB_NET_FD_BASE && fd < WEB_NET_FD_BASE + WEB_NET_MAX;
}

int64_t web_net_socket(int64_t domain, int64_t type, int64_t proto)
{
    (void)proto;
    if (domain != AF_INET_LINUX)
        return -NET_EAFNOSUPPORT;
    if ((type & 0xf) != SOCK_DGRAM_LINUX)
        return -NET_EPROTONOSUPPORT;
    int s = 0;
    while (s < WEB_NET_MAX && slots[s].used)
        s++;
    if (s == WEB_NET_MAX)
        return -NET_EMFILE;
    js_net_setup();
    js_net_reset(s);
    slots[s].used = 1;
    slots[s].port = 0;
    return WEB_NET_FD_BASE + s;
}

int64_t web_net_bind(int64_t fd, uint64_t addr, int64_t len)
{
    int s = slot_of(fd);
    if (s < 0)
        return -NET_EBADF;
    if (len < SOCKADDR_IN_LEN)
        return -NET_EINVAL;
    unsigned char *sa = guest_ptr(addr, SOCKADDR_IN_LEN);
    if (!sa)
        return -NET_EFAULT;
    uint16_t family;
    memcpy(&family, sa, 2);
    if (family != AF_INET_LINUX)
        return -NET_EAFNOSUPPORT;
    uint16_t port = (uint16_t)((sa[2] << 8) | sa[3]);
    /* Port 0 asks for an ephemeral port: the game reads the result back through getsockname. */
    slots[s].port = port ? port : (uint16_t)(EPHEMERAL_PORT_BASE + s);
    return 0;
}

int64_t web_net_connect(int64_t fd, uint64_t addr, int64_t len)
{
    (void)addr;
    (void)len;
    return slot_of(fd) < 0 ? -NET_EBADF : 0;
}

int64_t web_net_getsockname(int64_t fd, uint64_t addr, uint64_t lenp)
{
    int s = slot_of(fd);
    if (s < 0)
        return -NET_EBADF;
    unsigned char *sa = guest_ptr(addr, SOCKADDR_IN_LEN);
    unsigned char *lp = guest_ptr(lenp, 4);
    if (!sa || !lp)
        return -NET_EFAULT;
    memset(sa, 0, SOCKADDR_IN_LEN);
    sa[0] = AF_INET_LINUX;
    sa[2] = (unsigned char)(slots[s].port >> 8);
    sa[3] = (unsigned char)slots[s].port;
    uint32_t outlen = SOCKADDR_IN_LEN;
    memcpy(lp, &outlen, 4);
    return 0;
}

int64_t web_net_setsockopt(int64_t fd, int64_t level, int64_t name, uint64_t val, int64_t len)
{
    (void)level;
    (void)name;
    (void)val;
    (void)len;
    return slot_of(fd) < 0 ? -NET_EBADF : 0;
}

int64_t web_net_sendto(int64_t fd, uint64_t buf, int64_t len, int64_t flags, uint64_t addr, int64_t alen)
{
    (void)flags;
    int s = slot_of(fd);
    if (s < 0)
        return -NET_EBADF;
    if (len < 0)
        return -NET_EINVAL;
    if (addr == 0)
        return -NET_EDESTADDRREQ;
    if (alen < SOCKADDR_IN_LEN)
        return -NET_EINVAL;
    unsigned char *sa = guest_ptr(addr, SOCKADDR_IN_LEN);
    if (!sa || (len > 0 && !guest_ptr(buf, (uint64_t)len)))
        return -NET_EFAULT;
    uint16_t family;
    memcpy(&family, sa, 2);
    if (family != AF_INET_LINUX)
        return -NET_EAFNOSUPPORT;
    if (len > NET_MAX_DATAGRAM)
        return -NET_EMSGSIZE;
    return js_net_send(s, (unsigned)buf, (int)len, (unsigned)addr);
}

int64_t web_net_recvfrom(int64_t fd, uint64_t buf, int64_t len, int64_t flags, uint64_t addr, uint64_t alenp)
{
    (void)flags;
    int s = slot_of(fd);
    if (s < 0)
        return -NET_EBADF;
    if (len < 0)
        return -NET_EINVAL;
    if (len > 0 && !guest_ptr(buf, (uint64_t)len))
        return -NET_EFAULT;
    if (addr && !guest_ptr(addr, SOCKADDR_IN_LEN))
        return -NET_EFAULT;
    if (addr && alenp && !guest_ptr(alenp, 4))
        return -NET_EFAULT;
    if (len > NET_MAX_DATAGRAM)
        len = NET_MAX_DATAGRAM;   /* no message carries more */
    return js_net_recv(s, (unsigned)buf, (int)len, (unsigned)addr, addr ? (unsigned)alenp : 0u);
}

int64_t web_net_close(int64_t fd)
{
    int s = slot_of(fd);
    if (s < 0)
        return -NET_EBADF;
    js_net_close(s);
    slots[s].used = 0;
    slots[s].port = 0;
    return 0;
}
