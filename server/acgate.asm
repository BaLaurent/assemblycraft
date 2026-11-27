; acgate.asm - AssemblyCraft UDP-over-WebSocket gateway (web build): IPv4, raw syscalls, no libc.
;
; Built by `make gate`:  nasm -f elf64 -g -F dwarf -Isrc/ server/acgate.asm -o build/acgate.o
;                        ld -static -o build/acgate build/acgate.o
;
;   acgate [--listen IP[:PORT]] [--relay IP[:PORT]] [--ports LO-HI]
;                               accept WebSocket connections on IP:PORT (default 127.0.0.1:27601: a reverse proxy
;                               publishes wss://HOST/acgate there). Every connection gets a UDP socket of its own on
;                               0.0.0.0:p, p the next free port of LO-HI after the one handed out last (wrapping: a new
;                               client does not inherit the port, and the in-flight datagrams, of the one before it;
;                               default 27650-27699), so a browser has a
;                               stable public UDP endpoint. --relay is the rendezvous server (default RV_DEFAULT_IP
;                               : RV_PORT) that every browser may always talk to. One log line per event on stdout:
;                                 acgate: listening A, relay R, ports LO-HI
;                                 client N open port P
;                                 client N close REASON
;                                 client N refused: no free port
;                               When stdout is a socket (journald's stream under systemd) a line is sent without waiting
;                               and dropped if the socket has no room: a stalled journald cannot stall the gateway.
;   acgate --selftest           in-process tests with an injected clock and captured output (no sockets); prints
;                               "ok NAME" / "FAIL NAME (check N)" per test and a summary, exits 1 when any failed
;
; A browser cannot send UDP, so the web build of the game (web/web_net.c) sends its datagrams as binary WebSocket
; messages, and this process turns them into datagrams from the client's own UDP port - the endpoint the relay and
; the other peers see - and every datagram that port receives back into a message.
;
; Message, both directions: NADDR (ip 4, port 2, pad 2: network byte order, as in sockaddr_in), then the datagram.
;   browser -> UDP   NADDR = the destination. The datagram goes out only when that is the relay or an endpoint on
;                    the client's allow-list, at most AG_BUDGET bytes per second (a message counts for at least
;                    AG_MIN_COST bytes); else it is dropped.
;   UDP -> browser   NADDR = the source. Every datagram the client's port receives, at most AG_BUDGET bytes per
;                    second (the same minimum cost); a message that does not fit the client's 64 KiB transmit buffer is
;                    dropped.
; Datagrams are at most AG_DGRAM_MAX bytes (a message AG_MSG_MAX): a longer one is a protocol error from the
; browser (close 1009) and is dropped when it comes from the network.
;
; Allow-list: 16 endpoints per client, the least recently used one is replaced. An entry is used by a message sent to it,
; a datagram received from it, and by learning it again (a counter per client orders the uses, finer than a second).
; It learns from the relay only: an RV_PEER datagram that
; arrives from the relay's own endpoint names the other peer's public endpoint (other_pub), and that endpoint is
; added when its IP is public (not 0/8, 10/8, 100.64/10, 127/8, 169.254/16, 172.16/12, 192.168/16, 224/4 and up)
; and its port is not 0. other_lan is never learned: this host runs docker networks inside 172.16/12 and a lan
; address from the network must not become a place a browser can send to.
;
; WebSocket (RFC 6455), one binary message per datagram, no extension, no subprotocol:
;   Handshake  The request head must arrive within AG_HS_TIMEOUT seconds and fit in AG_HTTP_MAX bytes. It has to be
;              "GET /acgate[?query] HTTP/1.1" with "Upgrade: websocket", a 24-character Sec-WebSocket-Key and
;              "Sec-WebSocket-Version: 13" (header names and the Upgrade value in any letter case, each header at
;              most once); anything else is answered "HTTP/1.1 400 Bad Request" and closed. Otherwise the answer is
;              101 with Sec-WebSocket-Accept = base64(sha1(key + GUID)), then the UDP port is bound; when none of
;              LO-HI is free the client gets close status 1013.
;   Address    A client address may hold AG_MAX_PER_ADDR open connections; a request for one more is answered
;              "HTTP/1.1 429 Too Many Requests" and closed ("client N close too many from one address"). The address is
;              the TCP peer's, except behind the reverse proxy (peer 127.0.0.1): there it is the last entry of the
;              X-Forwarded-For header the proxy added - an IPv4 address, or for any other text (IPv6) a hash of it.
;              That header may come once, else the request is a 400; a request without it keeps the peer's address.
;   Frames     Client frames are masked (else close 1002), carry no RSV bit (1002) and are binary and unfragmented
;              (text, continuation and anything not FIN: 1003) or control frames (ping is answered with a pong of
;              the same payload, pong is ignored, close is echoed and ends the connection); a payload over
;              AG_MSG_MAX bytes is close 1009, any other opcode and a control frame over 125 bytes 1002. Server
;              frames are unmasked, FIN set, with the 7-bit, 16-bit or 64-bit length form.
;   Closing    TCP end of file or error, a close frame, AG_IDLE seconds without a client frame, or a handshake that
;              does not complete in AG_HS_TIMEOUT seconds close both of the client's sockets.
;
; Every length that comes from the network is checked against the buffer it is used for before a byte is read or
; copied: the request head and the frames live in the client's 4096 / 8192 byte receive buffer and a frame is only
; looked at once header and payload are in it (a payload over AG_MSG_MAX is refused as soon as its length is known).

%include "common.inc"
default rel

global _start

; ---- limits and wire sizes -------------------------------------------------------------------------------
%define AG_MAX_CLIENTS   64             ; connections; also capped by the number of ports
%define AG_MAX_PER_ADDR  8              ; open connections one client address may hold
%define AG_PROXY_IP      0x0100007F     ; 127.0.0.1 as a sockaddr_in holds it: the reverse proxy, the one peer to believe
%define AG_RX_SIZE       8192           ; per client: what has come in and is not a whole frame yet
%define AG_TX_SIZE       65536          ; per client: what waits to be sent to the browser
%define AG_HTTP_MAX      4096           ; the upgrade request, up to and including the blank line
%define AG_ALLOW_N       16             ; endpoints a client may send to besides the relay
%define AG_DGRAM_MAX     2048           ; largest datagram, either way
%define AG_MSG_MAX       (8 + AG_DGRAM_MAX)     ; largest message: NADDR + datagram
%define AG_BUDGET        262144         ; bytes per client per second, each direction
%define AG_MIN_COST      64             ; what a message counts for at least: empty datagrams are not free
%define AG_IDLE          60             ; seconds without a client frame
%define AG_HS_TIMEOUT    10             ; seconds to deliver the upgrade request
%define AG_KEY_LEN       24             ; Sec-WebSocket-Key: base64 of 16 bytes
%define AG_ACCEPT_LEN    28             ; Sec-WebSocket-Accept: base64 of 20 bytes
%define AG_POLL_MS       1000
%define AG_UDP_BURST     64             ; datagrams taken from one client's UDP socket per round
%define AG_ACCEPT_BURST  16             ; connections accepted per round
%define AG_CAP_SIZE      16384          ; self-test: datagrams that would be sent are kept here
%define AG_LOG_SIZE      16384          ; self-test: log lines are appended here instead of going to stdout
%define AG_DEFAULT_LISTEN_PORT 27601
%define AG_DEFAULT_LO    27650
%define AG_DEFAULT_HI    27699

%define AGS_FREE         0              ; AG_CLIENT.state
%define AGS_HS           1              ; connected, the upgrade request is not through yet
%define AGS_OPEN         2              ; WebSocket established, UDP socket bound

; ---- syscalls and constants beyond common.inc ------------------------------------------------------------
%define AG_SYS_POLL          7
%define AG_SYS_SOCKET        41
%define AG_SYS_SENDTO        44
%define AG_SYS_RECVFROM      45
%define AG_SYS_BIND          49
%define AG_SYS_LISTEN        50
%define AG_SYS_SETSOCKOPT    54
%define AG_SYS_RT_SIGACTION  13
%define AG_SIGPIPE           13
%define AG_SYS_EXIT_GROUP    231
%define AG_SYS_ACCEPT4       288
%define AG_AF_INET           2
%define AG_SOCK_STREAM       1
%define AG_SOCK_DGRAM        2
%define AG_SOCK_NONBLOCK     0x800
%define AG_SOCK_CLOEXEC      0x80000
%define AG_SOL_SOCKET        1
%define AG_SO_REUSEADDR      2
%define AG_IPPROTO_TCP       6
%define AG_TCP_NODELAY       1
%define AG_MSG_DONTWAIT      0x40
%define AG_MSG_NOSIGNAL      0x4000
%define AG_POLLIN            1
%define AG_POLLOUT           4
%define AG_POLLERR           8
%define AG_POLLHUP           0x10
%define AG_POLLNVAL          0x20
%define AG_EAGAIN            11
%define AG_ENOTSOCK          88

; An endpoint is held as a "key": a u64 with the ip in the low dword and the port in bits 32..47, both in network
; byte order, bits 48..63 zero. That is exactly the NADDR of a message and the sockaddr_in port/addr fields, so a
; key is loaded from or stored to a message with one 8-byte move and compared with one cmp.
%define NPORT(p)         ((((p) & 0xFF) << 8) | (((p) >> 8) & 0xFF))
%define AG_KEY(a,b,c,d,p) ((a) | ((b) << 8) | ((c) << 16) | ((d) << 24) | (NPORT(p) << 32))

%define AG_DEFAULT_LISTEN AG_KEY(127, 0, 0, 1, AG_DEFAULT_LISTEN_PORT)
%define AG_DEFAULT_RELAY  (RV_DEFAULT_IP | (NPORT(RV_PORT) << 32))

struc AG_CLIENT
    .state:      resd 1                 ; AGS_FREE / AGS_HS / AGS_OPEN
    .id:         resd 1                 ; serial number of the connection, as in the log
    .tcp:        resd 1                 ; fd of the WebSocket connection
    .udp:        resd 1                 ; fd of the client's UDP socket, -1 until the handshake is through
    .port:       resd 1                 ; its UDP port, host byte order
    .since:      resd 1                 ; second the connection was accepted
    .last:       resd 1                 ; second of the last client frame
    .rx_len:     resd 1                 ; bytes in .rx
    .tx_off:     resd 1                 ; tx[tx_off .. tx_len) waits to be sent
    .tx_len:     resd 1
    .out_sec:    resd 1                 ; budget of the browser -> UDP direction: the second of its window ...
    .out_bytes:  resd 1                 ; ... and the message bytes spent in it
    .in_sec:     resd 1                 ; the same for UDP -> browser
    .in_bytes:   resd 1
    .allow_n:    resd 1                 ; endpoints on the allow-list
    .addr:       resd 1                 ; the client's address as in a sockaddr_in: its TCP peer's (set by accept_loop), or,
                                        ; when that is the reverse proxy 127.0.0.1, the X-Forwarded-For address
    alignb 8
    .allow_tick: resq 1                 ; counts the uses of entries: the clock of the least recently used choice
    .allow:      resq AG_ALLOW_N
    .allow_use:  resq AG_ALLOW_N        ; per entry, the allow_tick of its last use (learning an endpoint is a use)
    .rx:         resb AG_RX_SIZE
    .tx:         resb AG_TX_SIZE
endstruc                                ; everything before .rx is cleared when a slot is taken

; CHK cc, n: test step - carry on when condition cc holds, otherwise the test returns n (its .out unwinds it)
%macro CHK 2
    j%1     %%ok
    mov     eax, %2
    jmp     .out
%%ok:
%endmacro

section .rodata
s_b64:          db "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
s_guid:         db "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"       ; RFC 6455 section 1.3
s_opt_listen:   db "--listen", 0
s_opt_relay:    db "--relay", 0
s_opt_ports:    db "--ports", 0
s_opt_selftest: db "--selftest", 0
s_usage:        db "usage: acgate [--listen IP[:PORT]] [--relay IP[:PORT]] [--ports LO-HI] | --selftest", 10, 0
s_listening:    db "acgate: listening ", 0
s_relay_is:     db ", relay ", 0
s_ports_are:    db ", ports ", 0
s_err_socket:   db "acgate: socket() failed", 10, 0
s_err_opt:      db "acgate: setsockopt() failed", 10, 0
s_err_bind:     db "acgate: bind() failed (address in use, or not permitted?)", 10, 0
s_err_listen:   db "acgate: listen() failed", 10, 0
s_err_poll:     db "acgate: poll() failed", 10, 0
s_client:       db "client ", 0
s_c_open:       db "open port ", 0
s_c_refused:    db "refused: no free port", 0
s_c_eof:        db "close eof", 0
s_c_error:      db "close error", 0
s_c_idle:       db "close idle timeout", 0
s_c_hs_timeout: db "close handshake timeout", 0
s_c_bad_request: db "close bad request", 0
s_c_by_client:  db "close by client", 0
s_c_protocol:   db "close protocol error", 0
s_c_unsupported: db "close unsupported frame", 0
s_c_too_big:    db "close message too big", 0
s_c_too_many:   db "close too many from one address", 0
; the handshake
s_http_get:     db "GET /acgate"
s_http_get_len  equ $ - s_http_get
s_http_ver:     db " HTTP/1.1", 13, 10
s_http_ver_len  equ $ - s_http_ver
s_h_upgrade:    db "upgrade"                                    ; header names and values to compare, lower case
s_h_upgrade_len equ $ - s_h_upgrade
s_h_key:        db "sec-websocket-key"
s_h_key_len     equ $ - s_h_key
s_h_version:    db "sec-websocket-version"
s_h_version_len equ $ - s_h_version
s_h_xff:        db "x-forwarded-for"
s_h_xff_len     equ $ - s_h_xff
s_v_websocket:  db "websocket"
s_v_websocket_len equ $ - s_v_websocket
s_v_13:         db "13"
s_v_13_len      equ $ - s_v_13
s_resp_101:     db "HTTP/1.1 101 Switching Protocols", 13, 10
                db "Upgrade: websocket", 13, 10
                db "Connection: Upgrade", 13, 10
                db "Sec-WebSocket-Accept: "
s_resp_101_len  equ $ - s_resp_101
s_resp_400:     db "HTTP/1.1 400 Bad Request", 13, 10
                db "Connection: close", 13, 10
                db "Content-Length: 0", 13, 10, 13, 10
s_resp_400_len  equ $ - s_resp_400
s_resp_429:     db "HTTP/1.1 429 Too Many Requests", 13, 10
                db "Connection: close", 13, 10
                db "Content-Length: 0", 13, 10, 13, 10
s_resp_429_len  equ $ - s_resp_429

section .bss
alignb 16
clients:        resb AG_CLIENT_size * AG_MAX_CLIENTS
pfds:           resb 8 * (1 + 2 * AG_MAX_CLIENTS)       ; struct pollfd: listener, then tcp and udp per client
dgram:          resb 8 + AG_DGRAM_MAX + 16              ; NADDR in front of the datagram that was just received
txbuf:          resb 512                                ; log and summary lines are built here
rx_sa:          resb 16                                 ; sockaddr_in of the sender of a datagram
rx_salen:       resd 1
listen_fd:      resd 1
max_clients:    resd 1
port_lo:        resd 1
port_hi:        resd 1
now:            resd 1                                  ; seconds, set by get_now once per round
serial:         resd 1                                  ; connections accepted so far
last_port:       resd 1                                 ; the UDP port handed out last (0: none yet)
alignb 8
listen_key:     resq 1
relay_key:      resq 1
clock_val:      resq 1                                  ; self-test clock, seconds
clock_fake:     resb 1                                  ; 1: get_now reads clock_val instead of the system clock
sink_on:        resb 1                                  ; 1: udp_send / log_write / tx_flush capture, no network
alignb 4
cap_len:        resd 1                                  ; captured datagrams: records of dst key u64, len u32, bytes
cap_count:      resd 1                                  ; ... how many of them are in cap_buf
sent_count:     resd 1                                  ; all datagrams that would have been sent
log_len:        resd 1                                  ; captured log text, NUL-terminated
alignb 8
cap_buf:        resb AG_CAP_SIZE
log_buf:        resb AG_LOG_SIZE

section .text

; ---------------------------------------------------------------------------------------------------------
; entry
; ---------------------------------------------------------------------------------------------------------

; _start: argc/argv from the initial stack. --selftest runs the tests; otherwise the options set the listen
; endpoint, the relay and the UDP port range, and the server runs.
_start:
    mov     rbx, [rsp]                  ; argc
    lea     r12, [rsp + 8]              ; argv
    mov     rax, AG_DEFAULT_LISTEN
    mov     [listen_key], rax
    mov     rax, AG_DEFAULT_RELAY
    mov     [relay_key], rax
    mov     dword [port_lo], AG_DEFAULT_LO
    mov     dword [port_hi], AG_DEFAULT_HI
    xor     r14d, r14d                  ; mode: 0 serve, 1 selftest
    mov     ebp, 1                      ; next argv index
.arg:
    cmp     rbp, rbx
    jae     .go
    mov     r13, [r12 + rbp*8]          ; the option
    inc     ebp
    mov     rdi, r13
    lea     rsi, [s_opt_selftest]
    call    str_eq
    test    eax, eax
    jz      .valued
    mov     r14d, 1
    jmp     .arg
.valued:                                ; every other option takes a value
    cmp     rbp, rbx
    jae     usage
    mov     r15, [r12 + rbp*8]
    inc     ebp
    mov     rdi, r13
    lea     rsi, [s_opt_listen]
    call    str_eq
    test    eax, eax
    jz      .not_listen
    mov     rdi, r15
    mov     esi, AG_DEFAULT_LISTEN_PORT
    call    parse_addr
    cmp     rax, -1
    je      usage
    mov     [listen_key], rax
    jmp     .arg
.not_listen:
    mov     rdi, r13
    lea     rsi, [s_opt_relay]
    call    str_eq
    test    eax, eax
    jz      .not_relay
    mov     rdi, r15
    mov     esi, RV_PORT
    call    parse_addr
    cmp     rax, -1
    je      usage
    mov     [relay_key], rax
    jmp     .arg
.not_relay:
    mov     rdi, r13
    lea     rsi, [s_opt_ports]
    call    str_eq
    test    eax, eax
    jz      usage                       ; an option nobody knows
    mov     rdi, r15                    ; LO-HI
    mov     esi, 65535
    call    parse_num
    test    eax, eax
    jle     usage                       ; not a number, too big, or 0
    cmp     byte [rdi], '-'
    jne     usage
    mov     [port_lo], eax
    inc     rdi
    mov     esi, 65535
    call    parse_dec
    test    eax, eax
    jle     usage
    cmp     eax, [port_lo]
    jb      usage                       ; HI below LO
    mov     [port_hi], eax
    jmp     .arg
.go:
    mov     eax, [port_hi]              ; one client per port, at most AG_MAX_CLIENTS
    sub     eax, [port_lo]
    inc     eax
    cmp     eax, AG_MAX_CLIENTS
    jbe     .cap
    mov     eax, AG_MAX_CLIENTS
.cap:
    mov     [max_clients], eax
    cmp     r14d, 1
    je      run_selftest
    jmp     run_server

; usage: the synopsis on stderr, exit 2. Never returns.
usage:
    mov     edi, 2
    lea     rsi, [s_usage]
    call    out_fd
    mov     edi, 2
    jmp     exit

; die(rsi msg zstr): the message on stderr, exit 1. Never returns.
die:
    mov     edi, 2
    call    out_fd
    mov     edi, 1
    jmp     exit

; exit(edi code): exit_group. Never returns.
exit:
    mov     eax, AG_SYS_EXIT_GROUP
    syscall

; out_fd(edi fd, rsi zstr): write(fd, zstr, strlen). A failed write has nowhere to be reported.
out_fd:
    mov     rdx, rsi
.len:
    cmp     byte [rdx], 0
    je      .write
    inc     rdx
    jmp     .len
.write:
    sub     rdx, rsi
    mov     eax, SYS_WRITE
    syscall
    ret

; ---------------------------------------------------------------------------------------------------------
; the server
; ---------------------------------------------------------------------------------------------------------

; run_server: listen on listen_key and serve for ever. One round: poll the listener and every client's sockets for
; up to a second, take what came, then look at the clock (timeouts) and send what is waiting. Never returns.
run_server:
    sub     rsp, 32                     ; SIGPIPE ignored: a log line to a stdout that went away must not kill the
    mov     qword [rsp], 1              ; gateway (every send to a client says MSG_NOSIGNAL by itself)
    mov     qword [rsp + 8], 0
    mov     qword [rsp + 16], 0
    mov     qword [rsp + 24], 0
    mov     edi, AG_SIGPIPE
    mov     rsi, rsp
    xor     edx, edx
    mov     r10d, 8
    mov     eax, AG_SYS_RT_SIGACTION
    syscall
    add     rsp, 32
    mov     eax, AG_SYS_SOCKET
    mov     edi, AG_AF_INET
    mov     esi, AG_SOCK_STREAM | AG_SOCK_NONBLOCK | AG_SOCK_CLOEXEC
    xor     edx, edx
    syscall
    test    eax, eax
    js      .e_socket
    mov     [listen_fd], eax
    sub     rsp, 16
    mov     dword [rsp], 1              ; SO_REUSEADDR: a restart must not wait for old connections
    mov     edi, eax
    mov     esi, AG_SOL_SOCKET
    mov     edx, AG_SO_REUSEADDR
    mov     r10, rsp
    mov     r8d, 4
    mov     eax, AG_SYS_SETSOCKOPT
    syscall
    add     rsp, 16
    test    eax, eax
    js      .e_opt
    sub     rsp, 16                     ; sockaddr_in
    mov     word [rsp], AG_AF_INET
    mov     rax, [listen_key]
    mov     rdx, rax
    shr     rdx, 32
    mov     [rsp + 2], dx
    mov     [rsp + 4], eax
    mov     qword [rsp + 8], 0
    mov     edi, [listen_fd]
    mov     rsi, rsp
    mov     edx, 16
    mov     eax, AG_SYS_BIND
    syscall
    add     rsp, 16
    test    eax, eax
    js      .e_bind
    mov     edi, [listen_fd]
    mov     esi, 64
    mov     eax, AG_SYS_LISTEN
    syscall
    test    eax, eax
    js      .e_listen
    lea     rdi, [txbuf]                ; "acgate: listening A, relay R, ports LO-HI"
    lea     rsi, [s_listening]
    call    copy_z
    mov     rdi, rax
    mov     rsi, [listen_key]
    call    fmt_endpoint
    mov     rdi, rax
    lea     rsi, [s_relay_is]
    call    copy_z
    mov     rdi, rax
    mov     rsi, [relay_key]
    call    fmt_endpoint
    mov     rdi, rax
    lea     rsi, [s_ports_are]
    call    copy_z
    mov     rdi, rax
    mov     esi, [port_lo]
    call    fmt_u32
    mov     byte [rax], '-'
    lea     rdi, [rax + 1]
    mov     esi, [port_hi]
    call    fmt_u32
    mov     byte [rax], 10
    inc     rax
    lea     rdi, [txbuf]
    mov     rsi, rax
    sub     rsi, rdi
    call    log_write
.loop:
    call    fill_pfds
    lea     rdi, [pfds]
    mov     eax, [max_clients]
    lea     esi, [rax*2 + 1]
    mov     edx, AG_POLL_MS
    mov     eax, AG_SYS_POLL
    syscall
    cmp     rax, -EINTR
    je      .loop
    test    rax, rax
    js      .e_poll
    call    get_now
    call    dispatch
    call    sweep
    jmp     .loop
.e_socket:
    lea     rsi, [s_err_socket]
    jmp     die
.e_opt:
    lea     rsi, [s_err_opt]
    jmp     die
.e_bind:
    lea     rsi, [s_err_bind]
    jmp     die
.e_listen:
    lea     rsi, [s_err_listen]
    jmp     die
.e_poll:
    lea     rsi, [s_err_poll]
    jmp     die

; fill_pfds: the pollfd array of one round: [0] the listener, then for each client slot its WebSocket socket
; (always POLLIN, POLLOUT while data waits to go out) and its UDP socket (POLLIN, once the handshake is through).
; A free slot or a socket that does not exist yet has fd -1, which poll skips.
fill_pfds:
    lea     rdi, [pfds]
    mov     eax, [listen_fd]
    mov     [rdi], eax
    mov     dword [rdi + 4], AG_POLLIN  ; events, and revents 0
    add     rdi, 8
    lea     rsi, [clients]
    mov     ecx, [max_clients]
.slot:
    cmp     dword [rsi + AG_CLIENT.state], AGS_FREE
    je      .free
    mov     eax, [rsi + AG_CLIENT.tcp]
    mov     [rdi], eax
    mov     edx, AG_POLLIN
    mov     r8d, [rsi + AG_CLIENT.tx_len]
    cmp     r8d, [rsi + AG_CLIENT.tx_off]
    je      .events
    or      edx, AG_POLLOUT
.events:
    mov     [rdi + 4], edx
    mov     eax, -1
    cmp     dword [rsi + AG_CLIENT.state], AGS_OPEN
    jne     .udp
    mov     eax, [rsi + AG_CLIENT.udp]
.udp:
    mov     [rdi + 8], eax
    mov     dword [rdi + 12], AG_POLLIN
    jmp     .next
.free:
    mov     dword [rdi], -1
    mov     dword [rdi + 4], 0
    mov     dword [rdi + 8], -1
    mov     dword [rdi + 12], 0
.next:
    add     rdi, 16
    add     rsi, AG_CLIENT_size
    dec     ecx
    jnz     .slot
    ret

; dispatch: what poll reported. New connections first, then per client its WebSocket socket (anything but a bare
; POLLOUT: data, end of file and errors are all found out by reading) and its UDP socket. A client that closed in
; between has state AGS_FREE and is skipped; a slot that was taken this round has no events yet.
dispatch:
    push    rbx
    push    r12
    push    r13
    test    word [pfds + 6], AG_POLLIN
    jz      .clients
    call    accept_loop
.clients:
    xor     ebx, ebx
    lea     r12, [clients]
    lea     r13, [pfds + 8]
.slot:
    cmp     ebx, [max_clients]
    jae     .done
    cmp     dword [r12 + AG_CLIENT.state], AGS_FREE
    je      .next
    test    word [r13 + 6], AG_POLLIN | AG_POLLHUP | AG_POLLERR | AG_POLLNVAL
    jz      .udp
    mov     rdi, r12
    call    client_recv
    cmp     dword [r12 + AG_CLIENT.state], AGS_FREE
    je      .next
.udp:
    cmp     dword [r12 + AG_CLIENT.state], AGS_OPEN
    jne     .next
    test    word [r13 + 14], AG_POLLIN
    jz      .next
    mov     rdi, r12
    call    udp_drain
.next:
    add     r12, AG_CLIENT_size
    add     r13, 16
    inc     ebx
    jmp     .slot
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; accept_loop: takes the connections that are waiting (at most AG_ACCEPT_BURST) into free slots, each with the address
; of its peer. With no slot free the connection is closed again at once: "client N refused: no free port".
accept_loop:
    push    rbx
    push    r12
    sub     rsp, 32                     ; [rsp] the peer's sockaddr_in, [rsp + 16] its length
    mov     r12d, AG_ACCEPT_BURST
.next:
    mov     dword [rsp + 16], 16
    mov     edi, [listen_fd]
    mov     rsi, rsp
    lea     rdx, [rsp + 16]
    mov     r10d, AG_SOCK_NONBLOCK | AG_SOCK_CLOEXEC
    mov     eax, AG_SYS_ACCEPT4
    syscall
    test    rax, rax
    js      .done                       ; EAGAIN: nobody waits; anything else: poll tells again
    mov     ebx, eax                    ; the new socket
    inc     dword [serial]
    call    client_alloc
    test    rax, rax
    jz      .refuse
    mov     [rax + AG_CLIENT.tcp], ebx
    mov     ecx, [rsp + 4]              ; the peer's sin_addr
    mov     [rax + AG_CLIENT.addr], ecx
    sub     rsp, 16                     ; TCP_NODELAY: a small message must not wait for the ack of the one before
    mov     dword [rsp], 1
    mov     edi, ebx
    mov     esi, AG_IPPROTO_TCP
    mov     edx, AG_TCP_NODELAY
    mov     r10, rsp
    mov     r8d, 4
    mov     eax, AG_SYS_SETSOCKOPT
    syscall
    add     rsp, 16
    jmp     .more
.refuse:
    mov     edi, [serial]
    lea     rsi, [s_c_refused]
    mov     edx, -1
    call    log_client
    mov     edi, ebx
    mov     eax, SYS_CLOSE
    syscall
.more:
    dec     r12d
    jnz     .next
.done:
    add     rsp, 32
    pop     r12
    pop     rbx
    ret

; sweep: once per round. A client that is too late with its request, or has sent no frame for AG_IDLE seconds, is
; closed; whatever is waiting in a client's transmit buffer is sent (the send of one round is one syscall), and a
; connection that fails doing so is closed.
sweep:
    push    rbx
    push    r12
    xor     ebx, ebx
    lea     r12, [clients]
.slot:
    cmp     ebx, [max_clients]
    jae     .done
    mov     eax, [r12 + AG_CLIENT.state]
    cmp     eax, AGS_FREE
    je      .next
    cmp     eax, AGS_HS
    jne     .open
    mov     eax, [now]
    sub     eax, [r12 + AG_CLIENT.since]
    cmp     eax, AG_HS_TIMEOUT
    jb      .flush
    mov     rdi, r12
    xor     esi, esi
    lea     rdx, [s_c_hs_timeout]
    call    client_close
    jmp     .next
.open:
    mov     eax, [now]
    sub     eax, [r12 + AG_CLIENT.last]
    cmp     eax, AG_IDLE
    jb      .flush
    mov     rdi, r12
    mov     esi, 1001                   ; going away
    lea     rdx, [s_c_idle]
    call    client_close
    jmp     .next
.flush:
    mov     eax, [r12 + AG_CLIENT.tx_len]
    cmp     eax, [r12 + AG_CLIENT.tx_off]
    je      .next
    mov     rdi, r12
    call    tx_flush
    test    eax, eax
    jz      .next
    mov     rdi, r12
    xor     esi, esi
    lea     rdx, [s_c_error]
    call    client_close
.next:
    add     r12, AG_CLIENT_size
    inc     ebx
    jmp     .slot
.done:
    pop     r12
    pop     rbx
    ret

; ---------------------------------------------------------------------------------------------------------
; clients
; ---------------------------------------------------------------------------------------------------------

; client_alloc() -> rax a free slot for the connection just accepted, cleared and in AGS_HS (id = serial, since = now,
; no sockets yet), or 0 when all max_clients slots are in use.
client_alloc:
    lea     rax, [clients]
    mov     ecx, [max_clients]
.l:
    cmp     dword [rax + AG_CLIENT.state], AGS_FREE
    je      .found
    add     rax, AG_CLIENT_size
    dec     ecx
    jnz     .l
    xor     eax, eax
    ret
.found:
    mov     rdx, rax
    mov     rdi, rax
    xor     eax, eax
    mov     ecx, AG_CLIENT.rx / 8
    rep stosq
    mov     dword [rdx + AG_CLIENT.state], AGS_HS
    mov     eax, [serial]
    mov     [rdx + AG_CLIENT.id], eax
    mov     dword [rdx + AG_CLIENT.tcp], -1
    mov     dword [rdx + AG_CLIENT.udp], -1
    mov     eax, [now]
    mov     [rdx + AG_CLIENT.since], eax
    mov     [rdx + AG_CLIENT.last], eax
    mov     rax, rdx
    ret

; addr_count(edi addr, rsi self) -> eax the open clients, other than self, whose address is addr: the connections that
; address holds already. (A client still in its handshake has not named its address yet, and does not count.)
addr_count:
    xor     eax, eax
    lea     rdx, [clients]
    mov     ecx, [max_clients]
.l:
    cmp     rdx, rsi
    je      .next
    cmp     dword [rdx + AG_CLIENT.state], AGS_OPEN
    jne     .next
    cmp     [rdx + AG_CLIENT.addr], edi
    jne     .next
    inc     eax
.next:
    add     rdx, AG_CLIENT_size
    dec     ecx
    jnz     .l
    ret

; client_recv(rdi client): the WebSocket socket is readable, or has failed. One read into the receive buffer (the
; room is what is left of AG_HTTP_MAX while the request is awaited, of AG_RX_SIZE afterwards; client_process keeps
; it above 0), then the protocol runs over what is there. End of file and errors close the client.
client_recv:
    push    rbx
    mov     rbx, rdi
    mov     ecx, AG_RX_SIZE
    cmp     dword [rbx + AG_CLIENT.state], AGS_HS
    jne     .room
    mov     ecx, AG_HTTP_MAX
.room:
    mov     eax, [rbx + AG_CLIENT.rx_len]
    sub     ecx, eax
    jbe     .err                        ; no room (cannot happen): never ask for 0 bytes, which would read as an EOF
    lea     rsi, [rbx + AG_CLIENT.rx]
    add     rsi, rax
    mov     edx, ecx
    mov     edi, [rbx + AG_CLIENT.tcp]
    mov     r10d, AG_MSG_DONTWAIT
    xor     r8d, r8d
    xor     r9d, r9d
    mov     eax, AG_SYS_RECVFROM
    syscall
    cmp     rax, -AG_EAGAIN
    je      .ret
    cmp     rax, -EINTR
    je      .ret
    test    rax, rax
    jz      .eof
    js      .err
    add     [rbx + AG_CLIENT.rx_len], eax
    mov     rdi, rbx
    call    client_process
    jmp     .ret
.eof:
    mov     rdi, rbx
    xor     esi, esi
    lea     rdx, [s_c_eof]
    call    client_close
    jmp     .ret
.err:
    mov     rdi, rbx
    xor     esi, esi
    lea     rdx, [s_c_error]
    call    client_close
.ret:
    pop     rbx
    ret

; client_process(rdi client): runs the receive buffer through the protocol - the upgrade request while the client is
; in AGS_HS (what follows the request in the buffer is the start of the frames), then WebSocket frames. A request from
; an address that holds AG_MAX_PER_ADDR open connections already is answered 429. May close the client; its state
; tells. On return the buffer holds only an unfinished request or frame.
client_process:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 144                    ; the 101 response is built here
    mov     rbx, rdi
.again:
    cmp     dword [rbx + AG_CLIENT.state], AGS_HS
    jne     .frames
    lea     rdi, [rbx + AG_CLIENT.rx]
    mov     esi, [rbx + AG_CLIENT.rx_len]
    call    find_head_end
    test    eax, eax
    jnz     .head
    cmp     dword [rbx + AG_CLIENT.rx_len], AG_HTTP_MAX
    jb      .ret                        ; the rest of the request has not arrived
    jmp     .bad                        ; AG_HTTP_MAX bytes and no end of the head: too big
.head:
    cmp     eax, AG_HTTP_MAX
    ja      .bad                        ; (the receive limit keeps a head inside AG_HTTP_MAX; this holds it to that)
    mov     r12d, eax                   ; length of the head
    lea     rdi, [rbx + AG_CLIENT.rx]
    mov     esi, eax
    lea     rdx, [rsp + 136]            ; http_parse leaves the X-Forwarded-For key here (the 101 answer ends at 129)
    call    http_parse
    test    rax, rax
    jz      .bad
    mov     r13, rax                    ; the Sec-WebSocket-Key, inside the receive buffer
    mov     eax, [rsp + 136]            ; the X-Forwarded-For key, 0 when there was none: a client behind the reverse
    test    eax, eax                    ; proxy is the address the proxy saw, and no other peer gets to name its own
    jz      .counted
    cmp     dword [rbx + AG_CLIENT.addr], AG_PROXY_IP
    jne     .counted
    mov     [rbx + AG_CLIENT.addr], eax
.counted:
    mov     edi, [rbx + AG_CLIENT.addr]
    mov     rsi, rbx
    call    addr_count                  ; the connections that address holds already
    cmp     eax, AG_MAX_PER_ADDR
    jae     .too_many
    mov     rdi, rsp                    ; 101 response: the fixed part, the accept value, the blank line
    lea     rsi, [s_resp_101]
    mov     ecx, s_resp_101_len
    rep movsb
    mov     r14, rdi
    mov     rdi, r13
    mov     rsi, r14
    call    ws_accept
    mov     dword [r14 + AG_ACCEPT_LEN], 0x0A0D0A0D
    lea     rdx, [r14 + AG_ACCEPT_LEN + 4]
    sub     rdx, rsp
    mov     rdi, rbx
    mov     rsi, rsp
    call    tx_append                   ; the transmit buffer is empty: always fits
    mov     eax, [rbx + AG_CLIENT.rx_len]       ; the request is consumed
    sub     eax, r12d
    mov     [rbx + AG_CLIENT.rx_len], eax
    lea     rdi, [rbx + AG_CLIENT.rx]
    lea     rsi, [rdi + r12]
    mov     ecx, eax
    rep movsb
    mov     rdi, rbx
    call    udp_open
    test    eax, eax
    jz      .no_port
    mov     dword [rbx + AG_CLIENT.state], AGS_OPEN
    mov     eax, [now]
    mov     [rbx + AG_CLIENT.last], eax
    mov     edi, [rbx + AG_CLIENT.id]
    lea     rsi, [s_c_open]
    mov     edx, [rbx + AG_CLIENT.port]
    call    log_client
    jmp     .again
.no_port:
    mov     rdi, rbx
    mov     esi, 1013                   ; try again later
    lea     rdx, [s_c_refused]
    call    client_close
    jmp     .ret
.bad:
    mov     rdi, rbx
    lea     rsi, [s_resp_400]
    mov     edx, s_resp_400_len
    call    tx_append
    mov     rdi, rbx
    xor     esi, esi
    lea     rdx, [s_c_bad_request]
    call    client_close
    jmp     .ret
.too_many:                              ; the address holds all the connections it may: 429, closed
    mov     rdi, rbx
    lea     rsi, [s_resp_429]
    mov     edx, s_resp_429_len
    call    tx_append
    mov     rdi, rbx
    xor     esi, esi
    lea     rdx, [s_c_too_many]
    call    client_close
    jmp     .ret
.frames:
    xor     r12d, r12d                  ; offset of the next frame in the buffer
.frame:
    lea     rdi, [rbx + AG_CLIENT.rx]
    add     rdi, r12
    mov     esi, [rbx + AG_CLIENT.rx_len]
    sub     esi, r12d                   ; bytes there
    call    frame_parse
    test    eax, eax
    jz      .partial
    cmp     eax, 1
    ja      .refuse                     ; a close status
    mov     r13d, edx                   ; opcode
    mov     r14d, r9d                   ; payload length
    lea     r15, [rbx + AG_CLIENT.rx]
    lea     r15, [r15 + r12]
    add     r15, r8                     ; payload
    lea     r12, [r12 + r8]             ; next frame: past header and payload
    add     r12, r9
    mov     rdi, r15
    mov     esi, r14d
    mov     edx, ecx
    call    unmask
    mov     eax, [now]
    mov     [rbx + AG_CLIENT.last], eax
    cmp     r13d, 2
    jne     .not_data
    mov     rdi, rbx
    mov     rsi, r15
    mov     edx, r14d
    call    msg_out
    jmp     .frame
.not_data:
    cmp     r13d, 9
    jne     .not_ping
    mov     rdi, rbx                    ; ping: the pong carries the same payload (full buffer: the ping is lost)
    mov     esi, 0x8A
    mov     rdx, r15
    mov     ecx, r14d
    call    tx_frame
    jmp     .frame
.not_ping:
    cmp     r13d, 10
    je      .frame                      ; pong: nothing to do
    mov     esi, 1000                   ; close (frame_parse lets nothing else through): its status is echoed
    test    r14d, r14d
    jz      .by_client
    mov     esi, 1002
    cmp     r14d, 1
    je      .by_client                  ; one byte is not a status
    movzx   esi, word [r15]
    rol     si, 8
.by_client:
    mov     rdi, rbx
    lea     rdx, [s_c_by_client]
    call    client_close
    jmp     .ret
.refuse:
    mov     esi, eax
    lea     rdx, [s_c_protocol]
    cmp     esi, 1002
    je      .close
    lea     rdx, [s_c_unsupported]
    cmp     esi, 1003
    je      .close
    lea     rdx, [s_c_too_big]
.close:
    mov     rdi, rbx
    call    client_close
    jmp     .ret
.partial:
    mov     eax, [rbx + AG_CLIENT.rx_len]
    sub     eax, r12d                   ; bytes of the unfinished frame
    mov     [rbx + AG_CLIENT.rx_len], eax
    test    r12d, r12d
    jz      .ret
    lea     rdi, [rbx + AG_CLIENT.rx]
    lea     rsi, [rdi + r12]
    mov     ecx, eax
    rep movsb
.ret:
    add     rsp, 144
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; client_close(rdi client, esi status, rdx text zstr): ends a client. status != 0: a close frame with that status
; (host byte order) is queued first. Whatever waits in the transmit buffer gets one send attempt (the 400 answer,
; the close frame), then the line "client N TEXT", both sockets are closed and the slot is free. The buffers are not
; cleared: the next client_alloc does that.
client_close:
    push    rbx
    push    r12
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rdx
    test    esi, esi
    jz      .flush
    mov     eax, esi
    rol     ax, 8
    mov     [rsp], ax
    mov     rdi, rbx
    mov     esi, 0x88
    mov     rdx, rsp
    mov     ecx, 2
    call    tx_frame
.flush:
    mov     rdi, rbx
    call    tx_flush
    mov     edi, [rbx + AG_CLIENT.id]
    mov     rsi, r12
    mov     edx, -1
    call    log_client
    mov     edi, [rbx + AG_CLIENT.tcp]
    call    sock_close
    mov     edi, [rbx + AG_CLIENT.udp]
    call    sock_close
    mov     dword [rbx + AG_CLIENT.state], AGS_FREE
    mov     dword [rbx + AG_CLIENT.tcp], -1
    mov     dword [rbx + AG_CLIENT.udp], -1
    add     rsp, 16
    pop     r12
    pop     rbx
    ret

; sock_close(edi fd): close(fd) unless it is -1.
sock_close:
    test    edi, edi
    js      .ret
    mov     eax, SYS_CLOSE
    syscall
.ret:
    ret

; udp_open(rdi client) -> eax 1 when the client has its UDP socket bound (fd and port stored), 0 when none of the
; ports port_lo .. port_hi can be had. The search starts at the port after the one handed out last (last_port) and
; wraps around, so a new client does not get the port of the client before it. While sink_on is set nothing is
; opened and every port is free.
udp_open:
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     rbx, rdi
    mov     r12d, -1
    cmp     byte [sink_on], 0
    jne     .start
    mov     eax, AG_SYS_SOCKET
    mov     edi, AG_AF_INET
    mov     esi, AG_SOCK_DGRAM | AG_SOCK_NONBLOCK | AG_SOCK_CLOEXEC
    xor     edx, edx
    syscall
    test    eax, eax
    js      .none
    mov     r12d, eax                   ; the socket; a failed bind leaves it unbound, so it can try the next port
.start:
    mov     r13d, [port_lo]
    mov     eax, [last_port]
    cmp     eax, r13d
    jb      .count                      ; none handed out yet (or the range changed): from the bottom
    cmp     eax, [port_hi]
    jae     .count                      ; the top one was the last: wrap around
    lea     r13d, [rax + 1]
.count:
    mov     r14d, [port_hi]
    sub     r14d, [port_lo]
    inc     r14d                        ; the ports to try: all of them, once
.try:
    cmp     byte [sink_on], 0
    jne     .bound
    sub     rsp, 16                     ; sockaddr_in { AF_INET, port, INADDR_ANY }
    mov     word [rsp], AG_AF_INET
    mov     eax, r13d
    rol     ax, 8                       ; host to network byte order
    mov     [rsp + 2], ax
    mov     dword [rsp + 4], 0
    mov     qword [rsp + 8], 0
    mov     edi, r12d
    mov     rsi, rsp
    mov     edx, 16
    mov     eax, AG_SYS_BIND
    syscall
    add     rsp, 16
    test    eax, eax
    jz      .bound
    inc     r13d
    cmp     r13d, [port_hi]
    jbe     .next
    mov     r13d, [port_lo]
.next:
    dec     r14d
    jnz     .try
    mov     edi, r12d
    call    sock_close
    jmp     .none
.bound:
    mov     [last_port], r13d
    mov     [rbx + AG_CLIENT.udp], r12d
    mov     [rbx + AG_CLIENT.port], r13d
    mov     eax, 1
    jmp     .out
.none:
    xor     eax, eax
.out:
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; udp_drain(rdi client): the client's UDP socket is readable. Takes up to AG_UDP_BURST datagrams and gives each to
; udp_in with its source. A datagram one byte longer than AG_DGRAM_MAX is the proof that it was longer: udp_in
; drops it.
udp_drain:
    push    rbx
    push    r12
    mov     rbx, rdi
    mov     r12d, AG_UDP_BURST
.next:
    mov     dword [rx_salen], 16
    mov     edi, [rbx + AG_CLIENT.udp]
    lea     rsi, [dgram + 8]
    mov     edx, AG_DGRAM_MAX + 1
    mov     r10d, AG_MSG_DONTWAIT
    lea     r8, [rx_sa]
    lea     r9, [rx_salen]
    mov     eax, AG_SYS_RECVFROM
    syscall
    cmp     rax, -EINTR
    je      .next
    test    rax, rax
    js      .done                       ; EAGAIN: empty
    cmp     word [rx_sa], AG_AF_INET
    jne     .skip
    mov     rdx, rax                    ; length
    mov     esi, [rx_sa + 4]            ; the sender's key: ip | port << 32, both already in network order
    movzx   ecx, word [rx_sa + 2]
    shl     rcx, 32
    or      rsi, rcx
    mov     rdi, rbx
    call    udp_in
.skip:
    dec     r12d
    jnz     .next
.done:
    pop     r12
    pop     rbx
    ret

; udp_in(rdi client, rsi src key, rdx len): the datagram of len bytes at dgram + 8 came to the client's UDP port from
; src. An RV_PEER from the relay teaches the allow-list its other_pub; the datagram, with NADDR(src) in front, is
; queued for the browser when the inbound budget and the transmit buffer allow.
udp_in:
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    cmp     r13, AG_DGRAM_MAX
    ja      .done
    mov     rdi, rbx                    ; a datagram from an endpoint of the allow-list keeps that entry
    mov     rsi, r12
    call    allow_touch
    cmp     r12, [relay_key]
    jne     .frame
    cmp     r13, 36                     ; RV_PEER: header 4, code 6, pad 2, other_pub, other_lan, self_pub
    jb      .frame
    cmp     word [dgram + 8], RV_MAGIC
    jne     .frame
    cmp     byte [dgram + 8 + 2], 1
    jne     .frame
    cmp     byte [dgram + 8 + 3], RV_PEER
    jne     .frame
    movzx   eax, word [dgram + 8 + 16]  ; other_pub port
    test    eax, eax
    jz      .frame
    mov     r14d, [dgram + 8 + 12]      ; other_pub ip
    shl     rax, 32
    or      r14, rax
    mov     edi, r14d
    call    ip_public
    test    eax, eax
    jz      .frame
    mov     rdi, rbx
    mov     rsi, r14
    call    allow_add
.frame:
    mov     [dgram], r12                ; NADDR of the source, pad 0
    lea     rdi, [rbx + AG_CLIENT.in_sec]
    lea     esi, [r13 + 8]
    call    budget_take
    test    eax, eax
    jz      .done
    mov     rdi, rbx
    mov     esi, 0x82
    lea     rdx, [dgram]
    lea     rcx, [r13 + 8]
    call    tx_frame
.done:
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; msg_out(rdi client, rsi payload, rdx len): a binary message from the browser: NADDR, then the datagram. Dropped
; when it is shorter than a NADDR, when the destination is neither the relay nor on the allow-list, or when the
; outbound budget is spent; otherwise sent from the client's UDP socket.
msg_out:
    cmp     rdx, 8
    jb      .ret
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     r14d, [r12]                 ; destination key
    movzx   eax, word [r12 + 4]
    shl     rax, 32
    or      r14, rax
    cmp     r14, [relay_key]
    je      .allowed
    mov     rdi, rbx
    mov     rsi, r14
    call    allow_touch                 ; (an allowed destination is in use)
    test    eax, eax
    jz      .done
.allowed:
    lea     rdi, [rbx + AG_CLIENT.out_sec]
    mov     esi, r13d
    call    budget_take
    test    eax, eax
    jz      .done
    mov     rdi, rbx
    mov     rsi, r14
    lea     rdx, [r12 + 8]
    lea     rcx, [r13 - 8]
    call    udp_send
.done:
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
.ret:
    ret

; udp_send(rdi client, rsi dst key, rdx buf, rcx len): sendto from the client's UDP socket. A failed send is a dropped
; packet, as on any UDP path. While sink_on is set the datagram is counted (sent_count) and kept in cap_buf instead
; (dst key u64, len u32, bytes) as far as it fits.
udp_send:
    cmp     byte [sink_on], 0
    jne     .sink
    sub     rsp, 16                     ; sockaddr_in
    mov     word [rsp], AG_AF_INET
    mov     rax, rsi
    shr     rax, 32
    mov     [rsp + 2], ax
    mov     [rsp + 4], esi
    mov     qword [rsp + 8], 0
    mov     edi, [rdi + AG_CLIENT.udp]
    mov     rsi, rdx
    mov     rdx, rcx
    xor     r10d, r10d
    mov     r8, rsp
    mov     r9d, 16
    mov     eax, AG_SYS_SENDTO
    syscall
    add     rsp, 16
    ret
.sink:
    inc     dword [sent_count]
    mov     eax, [cap_len]
    lea     r8, [rcx + rax + 12]
    cmp     r8, AG_CAP_SIZE
    ja      .full
    mov     [cap_len], r8d
    inc     dword [cap_count]
    lea     r8, [cap_buf]
    add     r8, rax
    mov     [r8], rsi
    mov     [r8 + 8], ecx
    lea     rdi, [r8 + 12]
    mov     rsi, rdx
    rep movsb
.full:
    ret

; budget_take(rdi window, esi bytes) -> eax 1 when bytes more still fit the window's budget this second (and are
; counted), 0 when not; a message counts for at least AG_MIN_COST bytes. A window is two dwords: the second it belongs
; to, and the bytes spent in it.
budget_take:
    cmp     esi, AG_MIN_COST
    jae     .cost
    mov     esi, AG_MIN_COST
.cost:
    mov     eax, [now]
    cmp     eax, [rdi]
    je      .same
    mov     [rdi], eax                  ; a new second: a new window
    mov     dword [rdi + 4], 0
.same:
    mov     eax, [rdi + 4]
    add     eax, esi
    cmp     eax, AG_BUDGET
    ja      .over
    mov     [rdi + 4], eax
    mov     eax, 1
    ret
.over:
    xor     eax, eax
    ret

; allow_touch(rdi client, rsi key) -> eax 1 when the endpoint is on the client's allow-list, and then it is the most
; recently used entry.
allow_touch:
    mov     ecx, [rdi + AG_CLIENT.allow_n]
    lea     rdx, [rdi + AG_CLIENT.allow]
.l:
    test    ecx, ecx
    jz      .no
    cmp     [rdx], rsi
    je      .yes
    add     rdx, 8
    dec     ecx
    jmp     .l
.yes:
    mov     rax, [rdi + AG_CLIENT.allow_tick]
    inc     rax
    mov     [rdi + AG_CLIENT.allow_tick], rax
    mov     [rdx + AG_CLIENT.allow_use - AG_CLIENT.allow], rax
    mov     eax, 1
    ret
.no:
    xor     eax, eax
    ret

; allow_add(rdi client, rsi key): puts the endpoint on the allow-list as its most recently used entry; one that is
; there already is just used again. A full list gives up its least recently used entry.
allow_add:
    push    rbx
    push    r12
    mov     rbx, rdi
    mov     r12, rsi
    call    allow_touch
    test    eax, eax
    jnz     .out
    mov     eax, [rbx + AG_CLIENT.allow_n]
    cmp     eax, AG_ALLOW_N
    jb      .room                       ; the next free entry is the one at index allow_n
    xor     eax, eax                    ; full: the entry with the smallest use stamp (the first of equals)
    mov     rdx, [rbx + AG_CLIENT.allow_use]
    mov     ecx, 1
.scan:
    mov     r8, [rbx + AG_CLIENT.allow_use + rcx*8]
    cmp     r8, rdx
    jae     .older
    mov     rdx, r8
    mov     eax, ecx
.older:
    inc     ecx
    cmp     ecx, AG_ALLOW_N
    jb      .scan
    jmp     .store
.room:
    inc     dword [rbx + AG_CLIENT.allow_n]
.store:
    mov     [rbx + AG_CLIENT.allow + rax*8], r12
    mov     rdx, [rbx + AG_CLIENT.allow_tick]
    inc     rdx
    mov     [rbx + AG_CLIENT.allow_tick], rdx
    mov     [rbx + AG_CLIENT.allow_use + rax*8], rdx
.out:
    pop     r12
    pop     rbx
    ret

; ip_public(edi ip) -> eax 1 when the address (first octet in the low byte) is public: not 0/8, 10/8, 100.64/10,
; 127/8, 169.254/16, 172.16/12, 192.168/16, 224/4 and the reserved space above.
ip_public:
    movzx   eax, dil                    ; first octet
    mov     ecx, edi
    shr     ecx, 8
    movzx   ecx, cl                     ; second octet
    test    eax, eax
    jz      .no
    cmp     eax, 10
    je      .no
    cmp     eax, 127
    je      .no
    cmp     eax, 224
    jae     .no
    cmp     eax, 100
    je      .b100
    cmp     eax, 169
    je      .b169
    cmp     eax, 172
    je      .b172
    cmp     eax, 192
    je      .b192
.yes:
    mov     eax, 1
    ret
.b100:
    and     ecx, 0xC0
    cmp     ecx, 64
    jne     .yes                        ; 100.64/10: second octet 64..127
    jmp     .no
.b169:
    cmp     ecx, 254
    jne     .yes
    jmp     .no
.b172:
    and     ecx, 0xF0
    cmp     ecx, 16
    jne     .yes                        ; 172.16/12: second octet 16..31
    jmp     .no
.b192:
    cmp     ecx, 168
    jne     .yes
.no:
    xor     eax, eax
    ret

; ---------------------------------------------------------------------------------------------------------
; the transmit buffer
; ---------------------------------------------------------------------------------------------------------

; tx_reserve(rdi client, esi need) -> rax where `need` bytes can be written at the end of the transmit buffer (the
; caller then adds them to tx_len), or 0 when they do not fit. A buffer that is partly sent is moved to its start first.
tx_reserve:
    mov     eax, [rdi + AG_CLIENT.tx_len]
    lea     edx, [rax + rsi]
    cmp     edx, AG_TX_SIZE
    jbe     .ok
    mov     ecx, [rdi + AG_CLIENT.tx_off]
    test    ecx, ecx
    jz      .none
    sub     eax, ecx                    ; what is still waiting
    lea     edx, [rax + rsi]
    cmp     edx, AG_TX_SIZE
    ja      .none                       ; not even a moved buffer has room
    mov     r8, rdi
    lea     rdi, [r8 + AG_CLIENT.tx]
    lea     rsi, [rdi + rcx]
    mov     ecx, eax
    rep movsb
    mov     rdi, r8
    mov     dword [rdi + AG_CLIENT.tx_off], 0
    mov     [rdi + AG_CLIENT.tx_len], eax
.ok:
    lea     rax, [rdi + rax + AG_CLIENT.tx]
    ret
.none:
    xor     eax, eax
    ret

; tx_append(rdi client, rsi data, rdx len) -> eax 1 queued, 0 no room (nothing queued).
tx_append:
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     esi, edx
    call    tx_reserve
    test    rax, rax
    jz      .out
    mov     rdi, rax
    mov     rsi, r12
    mov     rcx, r13
    rep movsb
    add     [rbx + AG_CLIENT.tx_len], r13d
    mov     eax, 1
.out:
    pop     r13
    pop     r12
    pop     rbx
    ret

; tx_frame(rdi client, esi first byte, rdx payload, rcx len) -> eax 1 queued, 0 no room (nothing queued): a server
; frame (unmasked) with that first byte (0x82 binary, 0x88 close, 0x8A pong), the length in the shortest form, and
; the payload.
tx_frame:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     rbx, rdi
    mov     r12d, esi
    mov     r13, rdx
    mov     r14, rcx
    mov     r15d, 2                     ; header length
    cmp     rcx, 125
    jbe     .size
    mov     r15d, 4
    cmp     rcx, 65535
    jbe     .size
    mov     r15d, 10
.size:
    lea     esi, [r15 + r14]
    mov     rdi, rbx
    call    tx_reserve
    test    rax, rax
    jz      .out
    mov     rdi, rax
    mov     esi, r12d
    mov     rdx, r14
    call    ws_hdr
    mov     rdi, rax
    mov     rsi, r13
    mov     rcx, r14
    rep movsb
    lea     eax, [r15 + r14]
    add     [rbx + AG_CLIENT.tx_len], eax
    mov     eax, 1
.out:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; tx_flush(rdi client) -> eax 0 when all went out or the socket is full for now, -1 when the connection failed. One
; send of everything that waits. While sink_on is set nothing is sent.
tx_flush:
    cmp     byte [sink_on], 0
    jne     .ok
    mov     eax, [rdi + AG_CLIENT.tx_off]
    mov     edx, [rdi + AG_CLIENT.tx_len]
    sub     edx, eax
    jbe     .ok                         ; nothing waits
    push    rbx
    mov     rbx, rdi
    lea     rsi, [rdi + AG_CLIENT.tx]
    add     rsi, rax
    mov     edi, [rbx + AG_CLIENT.tcp]
    mov     r10d, AG_MSG_NOSIGNAL | AG_MSG_DONTWAIT
    xor     r8d, r8d
    xor     r9d, r9d
    mov     eax, AG_SYS_SENDTO
    syscall
    test    rax, rax
    js      .err
    add     [rbx + AG_CLIENT.tx_off], eax
    mov     eax, [rbx + AG_CLIENT.tx_off]
    cmp     eax, [rbx + AG_CLIENT.tx_len]
    jne     .sent
    mov     dword [rbx + AG_CLIENT.tx_off], 0
    mov     dword [rbx + AG_CLIENT.tx_len], 0
.sent:
    pop     rbx
.ok:
    xor     eax, eax
    ret
.err:
    pop     rbx
    cmp     rax, -AG_EAGAIN
    je      .ok
    cmp     rax, -EINTR
    je      .ok
    mov     eax, -1
    ret

; ---------------------------------------------------------------------------------------------------------
; WebSocket frames and the HTTP upgrade
; ---------------------------------------------------------------------------------------------------------

; ws_hdr(rdi dst, esi first byte, rdx len) -> rax end of the header: first byte, then the length of a server frame
; (not masked) in the 7-bit, 16-bit or 64-bit form.
ws_hdr:
    mov     [rdi], sil
    cmp     rdx, 125
    ja      .l16
    mov     [rdi + 1], dl
    lea     rax, [rdi + 2]
    ret
.l16:
    cmp     rdx, 65535
    ja      .l64
    mov     byte [rdi + 1], 126
    mov     eax, edx
    rol     ax, 8
    mov     [rdi + 2], ax
    lea     rax, [rdi + 4]
    ret
.l64:
    mov     byte [rdi + 1], 127
    mov     rax, rdx
    bswap   rax
    mov     [rdi + 2], rax
    lea     rax, [rdi + 10]
    ret

; frame_parse(rdi buf, rsi avail) -> eax: 0 the frame is not all there yet; 1 a whole frame: edx opcode, r8 offset of
; the payload (the header and the mask key come before it), r9 payload length, ecx mask key; 1002, 1003 or 1009 the
; close status the frame earns: 1002 unmasked, RSV bit set, reserved opcode, control frame over 125 bytes; 1003
; text, continuation, a frame without FIN; 1009 payload over AG_MSG_MAX. The verdict comes as soon as the bytes
; that decide it are there, so a frame is refused before its payload arrives. avail may be any size.
frame_parse:
    cmp     rsi, 2
    jb      .more
    movzx   eax, byte [rdi]
    movzx   edx, byte [rdi + 1]
    test    al, 0x70
    jnz     .e1002                      ; RSV bits: no extension was negotiated
    test    dl, 0x80
    jz      .e1002                      ; a client frame is always masked
    and     edx, 0x7F                   ; the length, or 126 / 127: an extended length follows
    mov     r10d, eax                   ; first byte (FIN)
    and     eax, 0x0F                   ; opcode
    cmp     eax, 2
    je      .data
    cmp     eax, 8
    jae     .control
    cmp     eax, 1
    jbe     .e1003                      ; 0 continuation, 1 text
    jmp     .e1002                      ; 3 .. 7 reserved
.control:
    cmp     eax, 10
    ja      .e1002                      ; 11 .. 15 reserved
    test    r10b, 0x80
    jz      .e1003                      ; not FIN: a fragment is data this gateway cannot take, a ping or close too
    cmp     edx, 125
    ja      .e1002                      ; ... and carry at most 125 bytes
    jmp     .len
.data:
    test    r10b, 0x80
    jz      .e1003                      ; a fragmented message
.len:
    mov     r10d, eax                   ; the opcode, from here on
    cmp     edx, 126
    jb      .len7
    je      .len16
    cmp     rsi, 10
    jb      .more
    mov     r9, [rdi + 2]
    bswap   r9
    cmp     r9, AG_MSG_MAX
    ja      .e1009
    mov     r8d, 10
    jmp     .sized
.len16:
    cmp     rsi, 4
    jb      .more
    movzx   r9d, word [rdi + 2]
    rol     r9w, 8
    cmp     r9d, AG_MSG_MAX
    ja      .e1009
    mov     r8d, 4
    jmp     .sized
.len7:
    mov     r9d, edx
    mov     r8d, 2
.sized:
    lea     rdx, [r8 + 4]               ; payload offset: header, then the 4 mask key bytes
    lea     rax, [rdx + r9]             ; whole frame
    cmp     rsi, rax
    jb      .more
    mov     ecx, [rdi + r8]
    mov     r8, rdx
    mov     edx, r10d
    mov     eax, 1
    ret
.more:
    xor     eax, eax
    ret
.e1002:
    mov     eax, 1002
    ret
.e1003:
    mov     eax, 1003
    ret
.e1009:
    mov     eax, 1009
    ret

; unmask(rdi payload, esi len, edx key): XOR the payload with the 4-byte masking key, in place.
unmask:
    mov     ecx, esi
    shr     ecx, 2
    jz      .tail
.dword:
    xor     [rdi], edx
    add     rdi, 4
    dec     ecx
    jnz     .dword
.tail:
    and     esi, 3
    jz      .done
.byte:
    xor     [rdi], dl                   ; the key rotates a byte at a time
    ror     edx, 8
    inc     rdi
    dec     esi
    jnz     .byte
.done:
    ret

; find_head_end(rdi buf, esi len) -> eax length of the HTTP head (up to and including the first CR LF CR LF) in
; the len bytes at buf, or 0 when it is not complete.
find_head_end:
    cmp     esi, 4
    jb      .none
    lea     ecx, [rsi - 3]              ; the head can start its last 4 bytes at 0 .. len - 4
    xor     eax, eax
.l:
    cmp     dword [rdi + rax], 0x0A0D0A0D
    je      .found
    inc     eax
    cmp     eax, ecx
    jb      .l
.none:
    xor     eax, eax
    ret
.found:
    add     eax, 4
    ret

; mem_prefix(rdi p, rsi end, rdx lit, ecx n) -> eax 1 when the n bytes at p, which have to end at or before end,
; are the n bytes at lit.
mem_prefix:
    mov     r8d, ecx
    lea     rax, [rdi + r8]
    cmp     rax, rsi
    ja      .no
.l:
    mov     al, [rdi]
    cmp     al, [rdx]
    jne     .no
    inc     rdi
    inc     rdx
    dec     r8d
    jnz     .l
    mov     eax, 1
    ret
.no:
    xor     eax, eax
    ret

; ci_eq(rdi p, rsi len, rdx lit, ecx n) -> eax 1 when the len bytes at p are the n bytes at lit up to the case of
; ASCII letters (lit is lower case).
ci_eq:
    cmp     rsi, rcx
    jne     .no
    test    ecx, ecx
    jz      .yes
.l:
    movzx   eax, byte [rdi]
    lea     r8d, [rax - 'A']
    cmp     r8d, 'Z' - 'A'
    ja      .cmp
    or      eax, 0x20
.cmp:
    cmp     al, [rdx]
    jne     .no
    inc     rdi
    inc     rdx
    dec     ecx
    jnz     .l
.yes:
    mov     eax, 1
    ret
.no:
    xor     eax, eax
    ret

; http_parse(rdi head, esi len, rdx fwd) -> rax the 24 bytes of the Sec-WebSocket-Key inside head, or 0 when the head is
; not an upgrade to a WebSocket on /acgate. head is the len bytes up to and including the final CR LF CR LF; nothing
; is read outside them. Lines end in CR LF only; a header is "name:" blanks value blanks; the headers that matter
; (Upgrade: websocket, Sec-WebSocket-Version: 13, Sec-WebSocket-Key: 24 characters) must each be there exactly
; once, all the others are skipped, except X-Forwarded-For: at most once, and its last entry (what the reverse proxy
; added) becomes the dword xff_key makes of it, stored at [fwd]; 0 there when the header is not.
http_parse:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 32                     ; [rsp] start of a header value, [rsp + 8] its end, [rsp + 16] fwd
    mov     [rsp + 16], rdx
    mov     dword [rdx], 0              ; no X-Forwarded-For yet
    mov     r12, rdi                    ; cursor
    mov     esi, esi
    lea     r13, [rdi + rsi]            ; end of the head
    xor     ebx, ebx                    ; the key, once seen
    xor     r14d, r14d                  ; headers seen: bit 0 Upgrade, bit 1 Version, bit 2 X-Forwarded-For
    mov     rdi, r12                    ; the request line: GET /acgate [?query] HTTP/1.1
    mov     rsi, r13
    lea     rdx, [s_http_get]
    mov     ecx, s_http_get_len
    call    mem_prefix
    test    eax, eax
    jz      .bad
    add     r12, s_http_get_len
    cmp     r12, r13
    jae     .bad
    cmp     byte [r12], '?'
    jne     .version
.query:                                 ; a query is skipped: visible characters up to the space
    inc     r12
    cmp     r12, r13
    jae     .bad
    movzx   eax, byte [r12]
    cmp     al, ' '
    je      .version
    cmp     al, 0x21
    jb      .bad
    cmp     al, 0x7F
    je      .bad
    jmp     .query
.version:
    mov     rdi, r12
    mov     rsi, r13
    lea     rdx, [s_http_ver]
    mov     ecx, s_http_ver_len
    call    mem_prefix
    test    eax, eax
    jz      .bad
    add     r12, s_http_ver_len
.line:                                  ; a header line, or the blank line that ends the head
    lea     rax, [r12 + 2]
    cmp     rax, r13
    ja      .bad
    cmp     word [r12], 0x0A0D
    jne     .header
    cmp     rax, r13
    jne     .bad                        ; nothing may follow the blank line
    jmp     .check
.header:
    mov     r15, r12                    ; start of the name
.name:
    cmp     r12, r13
    jae     .bad
    movzx   eax, byte [r12]
    cmp     al, ':'
    je      .colon
    cmp     al, 0x21
    jb      .bad                        ; no blank or control character in a name
    cmp     al, 0x7F
    je      .bad
    inc     r12
    jmp     .name
.colon:
    mov     rbp, r12
    sub     rbp, r15                    ; length of the name
    jz      .bad
    inc     r12
.blanks:
    cmp     r12, r13
    jae     .bad
    movzx   eax, byte [r12]
    cmp     al, ' '
    je      .blank
    cmp     al, 9
    jne     .value
.blank:
    inc     r12
    jmp     .blanks
.value:
    mov     [rsp], r12
.vscan:
    cmp     r12, r13
    jae     .bad
    movzx   eax, byte [r12]
    cmp     al, 13
    je      .eol
    cmp     al, 10
    je      .bad                        ; a bare LF
    inc     r12
    jmp     .vscan
.eol:
    lea     rax, [r12 + 2]
    cmp     rax, r13
    ja      .bad
    cmp     byte [r12 + 1], 10
    jne     .bad                        ; a bare CR
    mov     rcx, r12                    ; end of the value without its trailing blanks
.trim:
    cmp     rcx, [rsp]
    jbe     .trimmed
    movzx   eax, byte [rcx - 1]
    cmp     al, ' '
    je      .trim_one
    cmp     al, 9
    jne     .trimmed
.trim_one:
    dec     rcx
    jmp     .trim
.trimmed:
    mov     [rsp + 8], rcx
    add     r12, 2                      ; the next line
    mov     rdi, r15
    mov     rsi, rbp
    lea     rdx, [s_h_upgrade]
    mov     ecx, s_h_upgrade_len
    call    ci_eq
    test    eax, eax
    jnz     .h_upgrade
    mov     rdi, r15
    mov     rsi, rbp
    lea     rdx, [s_h_key]
    mov     ecx, s_h_key_len
    call    ci_eq
    test    eax, eax
    jnz     .h_key
    mov     rdi, r15
    mov     rsi, rbp
    lea     rdx, [s_h_version]
    mov     ecx, s_h_version_len
    call    ci_eq
    test    eax, eax
    jnz     .h_version
    mov     rdi, r15
    mov     rsi, rbp
    lea     rdx, [s_h_xff]
    mov     ecx, s_h_xff_len
    call    ci_eq
    test    eax, eax
    jnz     .h_xff
    jmp     .line                       ; some other header
.h_upgrade:
    test    r14d, 1
    jnz     .bad                        ; twice
    or      r14d, 1
    mov     rdi, [rsp]
    mov     rsi, [rsp + 8]
    sub     rsi, rdi
    lea     rdx, [s_v_websocket]
    mov     ecx, s_v_websocket_len
    call    ci_eq
    test    eax, eax
    jz      .bad
    jmp     .line
.h_version:
    test    r14d, 2
    jnz     .bad
    or      r14d, 2
    mov     rdi, [rsp]
    mov     rsi, [rsp + 8]
    sub     rsi, rdi
    lea     rdx, [s_v_13]
    mov     ecx, s_v_13_len
    call    ci_eq
    test    eax, eax
    jz      .bad
    jmp     .line
.h_key:
    test    rbx, rbx
    jnz     .bad
    mov     rbx, [rsp]
    mov     rax, [rsp + 8]
    sub     rax, rbx
    cmp     rax, AG_KEY_LEN
    jne     .bad
    jmp     .line
.h_xff:
    test    r14d, 4
    jnz     .bad                        ; twice
    or      r14d, 4
    mov     rdx, [rsp]                  ; the value is [rdx, rcx): its last entry starts after its last comma
    mov     rcx, [rsp + 8]
    mov     rax, rcx
.last_comma:
    cmp     rax, rdx
    jbe     .entry                      ; no comma: the whole value is the entry
    cmp     byte [rax - 1], ','
    je      .entry
    dec     rax
    jmp     .last_comma
.entry:                                 ; blanks in front of the entry are no part of it (those behind it are cut off)
    cmp     rax, rcx
    jae     .keyed
    movzx   edx, byte [rax]
    cmp     dl, ' '
    je      .lead
    cmp     dl, 9
    jne     .keyed
.lead:
    inc     rax
    jmp     .entry
.keyed:
    mov     rdi, rax
    mov     rsi, rcx
    sub     rsi, rax                    ; the entry's length
    call    xff_key
    mov     rdx, [rsp + 16]
    mov     [rdx], eax
    jmp     .line
.check:
    mov     eax, r14d
    and     eax, 3                      ; Upgrade and Version, both; X-Forwarded-For is optional
    cmp     eax, 3
    jne     .bad
    test    rbx, rbx
    jz      .bad
    mov     rax, rbx
    jmp     .out
.bad:
    xor     eax, eax
.out:
    add     rsp, 32
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; xff_key(rdi entry, esi len) -> eax the key of one X-Forwarded-For entry: 0 for an empty one; the IPv4 address ("a.b.c.d",
; an ":port" behind it is ignored) as a sockaddr_in holds it (the first octet in the lowest byte) when the entry is
; one; else the FNV-1a hash of its bytes with bit 0 set, so any other text (an IPv6 address, a name) is an address of
; its own and the key is never 0.
xff_key:
    test    esi, esi
    jz      .none
    push    rbx
    push    r12
    sub     rsp, 24                     ; the entry as a zero-terminated string for parse_addr
    mov     rbx, rdi
    mov     r12d, esi
    cmp     esi, 21                     ; "255.255.255.255:65535": nothing longer is an IPv4 address
    ja      .hash
    mov     ecx, esi
    mov     rsi, rdi
    mov     rdi, rsp
    rep movsb
    mov     byte [rdi], 0
    mov     rdi, rsp
    mov     esi, 1                      ; (the port is not looked at: any default will do)
    call    parse_addr
    cmp     rax, -1
    je      .hash
    test    eax, eax
    jnz     .out                        ; the address (0.0.0.0 is no client: it is hashed like any other odd text)
.hash:
    mov     eax, 0x811C9DC5             ; FNV-1a 32: the offset basis, then per byte an xor and a multiplication
    mov     rdx, rbx
    mov     ecx, r12d
.fnv:
    xor     al, [rdx]
    imul    eax, eax, 0x01000193
    inc     rdx
    dec     ecx
    jnz     .fnv
    or      eax, 1
.out:
    add     rsp, 24
    pop     r12
    pop     rbx
    ret
.none:
    xor     eax, eax
    ret

; ws_accept(rdi key, rsi out): the 28-character Sec-WebSocket-Accept for the 24-character key: base64(sha1(key +
; GUID)), written at out (no NUL).
ws_accept:
    push    r12
    sub     rsp, 96                     ; [rsp] key + GUID (60 bytes), [rsp + 64] the digest
    mov     r12, rsi
    mov     rsi, rdi
    mov     rdi, rsp
    mov     ecx, AG_KEY_LEN
    rep movsb
    lea     rsi, [s_guid]
    mov     ecx, 36
    rep movsb
    mov     rdi, rsp
    mov     esi, AG_KEY_LEN + 36
    lea     rdx, [rsp + 64]
    call    sha1
    lea     rdi, [rsp + 64]
    mov     esi, 20
    mov     rdx, r12
    call    b64
    add     rsp, 96
    pop     r12
    ret

; sha1(rdi msg, rsi len, rdx out): the SHA-1 digest (20 bytes) of the len bytes at msg, stored at out.
sha1:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    sub     rsp, 160                    ; [rsp] h0 .. h4, [rsp + 32] the last one or two blocks
    mov     rbx, rdi
    mov     rbp, rsi
    mov     r12, rdx
    mov     dword [rsp], 0x67452301
    mov     dword [rsp + 4], 0xEFCDAB89
    mov     dword [rsp + 8], 0x98BADCFE
    mov     dword [rsp + 12], 0x10325476
    mov     dword [rsp + 16], 0xC3D2E1F0
    mov     r13, rbp
    shr     r13, 6                      ; whole blocks
.blocks:
    test    r13, r13
    jz      .tail
    mov     rdi, rsp
    mov     rsi, rbx
    call    sha1_block
    add     rbx, 64
    dec     r13
    jmp     .blocks
.tail:                                  ; what is left, 0x80, zeros, the length in bits (big-endian u64)
    lea     rdi, [rsp + 32]
    xor     eax, eax
    mov     ecx, 16
    rep stosq
    mov     ecx, ebp
    and     ecx, 63
    mov     r14d, ecx                   ; bytes left
    lea     rdi, [rsp + 32]
    mov     rsi, rbx
    rep movsb
    mov     byte [rsp + r14 + 32], 0x80
    mov     r13d, 1                     ; blocks in the tail: 2 when the length no longer fits behind the 0x80
    cmp     r14d, 56
    jb      .one
    mov     r13d, 2
.one:
    mov     rax, rbp
    shl     rax, 3
    bswap   rax
    mov     ecx, r13d
    shl     ecx, 6
    mov     [rsp + rcx + 24], rax       ; the last 8 bytes of the last block
    lea     rbx, [rsp + 32]
.last:
    mov     rdi, rsp
    mov     rsi, rbx
    call    sha1_block
    add     rbx, 64
    dec     r13d
    jnz     .last
    xor     ecx, ecx
.digest:
    mov     eax, [rsp + rcx*4]
    bswap   eax
    mov     [r12 + rcx*4], eax
    inc     ecx
    cmp     ecx, 5
    jb      .digest
    add     rsp, 160
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; sha1_block(rdi h, rsi block): one 64-byte block into the five state words at h.
sha1_block:
    push    rbx
    push    r12
    sub     rsp, 320                    ; the 80 words of the message schedule
    xor     ecx, ecx
.load:
    mov     eax, [rsi + rcx*4]
    bswap   eax
    mov     [rsp + rcx*4], eax
    inc     ecx
    cmp     ecx, 16
    jb      .load
.expand:
    mov     eax, [rsp + rcx*4 - 12]
    xor     eax, [rsp + rcx*4 - 32]
    xor     eax, [rsp + rcx*4 - 56]
    xor     eax, [rsp + rcx*4 - 64]
    rol     eax, 1
    mov     [rsp + rcx*4], eax
    inc     ecx
    cmp     ecx, 80
    jb      .expand
    mov     r8d, [rdi]                  ; a b c d e
    mov     r9d, [rdi + 4]
    mov     r10d, [rdi + 8]
    mov     r11d, [rdi + 12]
    mov     r12d, [rdi + 16]
    xor     ecx, ecx
.round:
    cmp     ecx, 20
    jae     .r20
    mov     edx, r9d                    ; (b & c) | (~b & d)
    and     edx, r10d
    mov     esi, r9d
    not     esi
    and     esi, r11d
    or      edx, esi
    mov     ebx, 0x5A827999
    jmp     .step
.r20:
    cmp     ecx, 40
    jae     .r40
    mov     edx, r9d                    ; b ^ c ^ d
    xor     edx, r10d
    xor     edx, r11d
    mov     ebx, 0x6ED9EBA1
    jmp     .step
.r40:
    cmp     ecx, 60
    jae     .r60
    mov     edx, r9d                    ; (b & c) | (b & d) | (c & d)
    and     edx, r10d
    mov     esi, r9d
    and     esi, r11d
    or      edx, esi
    mov     esi, r10d
    and     esi, r11d
    or      edx, esi
    mov     ebx, 0x8F1BBCDC
    jmp     .step
.r60:
    mov     edx, r9d
    xor     edx, r10d
    xor     edx, r11d
    mov     ebx, 0xCA62C1D6
.step:
    mov     eax, r8d
    rol     eax, 5
    add     eax, edx
    add     eax, r12d
    add     eax, ebx
    add     eax, [rsp + rcx*4]
    mov     r12d, r11d
    mov     r11d, r10d
    mov     r10d, r9d
    rol     r10d, 30
    mov     r9d, r8d
    mov     r8d, eax
    inc     ecx
    cmp     ecx, 80
    jb      .round
    add     [rdi], r8d
    add     [rdi + 4], r9d
    add     [rdi + 8], r10d
    add     [rdi + 12], r11d
    add     [rdi + 16], r12d
    add     rsp, 320
    pop     r12
    pop     rbx
    ret

; b64(rdi src, rsi len, rdx dst) -> rax end of the output: standard base64 with '=' padding, no NUL.
b64:
    lea     r8, [s_b64]
.group:
    cmp     rsi, 3
    jb      .tail
    movzx   eax, byte [rdi]
    shl     eax, 16
    movzx   ecx, byte [rdi + 1]
    shl     ecx, 8
    or      eax, ecx
    movzx   ecx, byte [rdi + 2]
    or      eax, ecx
    add     rdi, 3
    sub     rsi, 3
    mov     ecx, eax
    shr     ecx, 18
    mov     cl, [r8 + rcx]
    mov     [rdx], cl
    mov     ecx, eax
    shr     ecx, 12
    and     ecx, 63
    mov     cl, [r8 + rcx]
    mov     [rdx + 1], cl
    mov     ecx, eax
    shr     ecx, 6
    and     ecx, 63
    mov     cl, [r8 + rcx]
    mov     [rdx + 2], cl
    and     eax, 63
    mov     al, [r8 + rax]
    mov     [rdx + 3], al
    add     rdx, 4
    jmp     .group
.tail:                                  ; 0, 1 or 2 bytes left
    test    rsi, rsi
    jz      .done
    movzx   eax, byte [rdi]
    shl     eax, 16
    cmp     rsi, 2
    jb      .chars
    movzx   ecx, byte [rdi + 1]
    shl     ecx, 8
    or      eax, ecx
.chars:
    mov     ecx, eax
    shr     ecx, 18
    mov     cl, [r8 + rcx]
    mov     [rdx], cl
    mov     ecx, eax
    shr     ecx, 12
    and     ecx, 63
    mov     cl, [r8 + rcx]
    mov     [rdx + 1], cl
    cmp     rsi, 2
    jb      .pad2
    mov     ecx, eax
    shr     ecx, 6
    and     ecx, 63
    mov     cl, [r8 + rcx]
    mov     [rdx + 2], cl
    mov     byte [rdx + 3], '='
    jmp     .padded
.pad2:
    mov     word [rdx + 2], '=='
.padded:
    add     rdx, 4
.done:
    mov     rax, rdx
    ret

; ---------------------------------------------------------------------------------------------------------
; small helpers
; ---------------------------------------------------------------------------------------------------------

; get_now() -> eax seconds on CLOCK_MONOTONIC (the self-test clock while clock_fake is set); also kept in now.
get_now:
    cmp     byte [clock_fake], 0
    jne     .fake
    sub     rsp, 24
    mov     eax, SYS_CLOCK_GETTIME
    mov     edi, CLOCK_MONOTONIC
    mov     rsi, rsp
    syscall
    mov     rax, [rsp]
    add     rsp, 24
    jmp     .store
.fake:
    mov     rax, [clock_val]
.store:
    mov     [now], eax
    ret

; log_write(rdi buf, rsi len): the line to stdout, or appended to log_buf (NUL-terminated) while sink_on is set. Under
; systemd stdout is a socket (journald's stream), and a journald that stalls must not stall the gateway: the line is
; sent with MSG_DONTWAIT, and dropped when the socket has no room for it (or on any other error). Only a stdout that is
; no socket at all (a terminal, a file, a pipe: ENOTSOCK) gets a plain write.
log_write:
    cmp     byte [sink_on], 0
    jne     .sink
    mov     rdx, rsi
    mov     rsi, rdi
    mov     edi, 1
    mov     r10d, AG_MSG_DONTWAIT | AG_MSG_NOSIGNAL
    xor     r8d, r8d
    xor     r9d, r9d
    mov     eax, AG_SYS_SENDTO
    syscall
    cmp     rax, -AG_ENOTSOCK
    jne     .ret
    mov     eax, SYS_WRITE              ; (rdi, rsi and rdx are what the syscall left them)
    syscall
.ret:
    ret
.sink:
    mov     eax, [log_len]
    lea     rdx, [rax + rsi]
    cmp     rdx, AG_LOG_SIZE - 1
    ja      .full
    mov     [log_len], edx
    lea     rdx, [log_buf]
    add     rdx, rax
    mov     rcx, rsi
    mov     rsi, rdi
    mov     rdi, rdx
    rep movsb
    mov     byte [rdi], 0
.full:
    ret

; log_client(edi id, rsi text zstr, edx n): the line "client ID TEXT[N]"; n = -1: no number.
log_client:
    push    rbx
    push    r12
    push    r13
    sub     rsp, 128
    mov     ebx, edi
    mov     r12, rsi
    mov     r13d, edx
    mov     rdi, rsp
    lea     rsi, [s_client]
    call    copy_z
    mov     rdi, rax
    mov     esi, ebx
    call    fmt_u32
    mov     byte [rax], ' '
    lea     rdi, [rax + 1]
    mov     rsi, r12
    call    copy_z
    cmp     r13d, -1
    je      .nl
    mov     rdi, rax
    mov     esi, r13d
    call    fmt_u32
.nl:
    mov     byte [rax], 10
    inc     rax
    mov     rdi, rsp
    mov     rsi, rax
    sub     rsi, rdi
    call    log_write
    add     rsp, 128
    pop     r13
    pop     r12
    pop     rbx
    ret

; copy_z(rdi dst, rsi zstr) -> rax end of the copy (the NUL is not written).
copy_z:
.l:
    mov     al, [rsi]
    test    al, al
    jz      .done
    mov     [rdi], al
    inc     rdi
    inc     rsi
    jmp     .l
.done:
    mov     rax, rdi
    ret

; fmt_u32(rdi buf, esi value) -> rax end (decimal, no NUL). Clobbers rcx, rdx, rsi, r8.
fmt_u32:
    sub     rsp, 16
    mov     eax, esi
    mov     ecx, 10
    lea     r8, [rsp + 16]
.digit:
    xor     edx, edx
    div     ecx
    add     dl, '0'
    dec     r8
    mov     [r8], dl
    test    eax, eax
    jnz     .digit
    lea     rsi, [rsp + 16]
.copy:
    mov     dl, [r8]
    mov     [rdi], dl
    inc     rdi
    inc     r8
    cmp     r8, rsi
    jb      .copy
    mov     rax, rdi
    add     rsp, 16
    ret

; fmt_endpoint(rdi buf, rsi key) -> rax end (no NUL): "a.b.c.d:port", the port in host byte order.
fmt_endpoint:
    push    rbx
    push    r12
    mov     rbx, rdi
    mov     r12, rsi
%assign SHIFT 0
%rep 4
    mov     rdi, rbx
    mov     rsi, r12
    shr     rsi, SHIFT
    movzx   esi, sil
    call    fmt_u32
    mov     rbx, rax
%if SHIFT < 24
    mov     byte [rbx], '.'
    inc     rbx
%endif
%assign SHIFT SHIFT + 8
%endrep
    mov     byte [rbx], ':'
    inc     rbx
    mov     rsi, r12
    shr     rsi, 32
    movzx   esi, si
    rol     si, 8
    mov     rdi, rbx
    call    fmt_u32
    pop     r12
    pop     rbx
    ret

; str_eq(rdi a, rsi b) -> eax 1 when the strings are equal.
str_eq:
.l:
    mov     al, [rdi]
    cmp     al, [rsi]
    jne     .ne
    test    al, al
    jz      .eq
    inc     rdi
    inc     rsi
    jmp     .l
.eq:
    mov     eax, 1
    ret
.ne:
    xor     eax, eax
    ret

; parse_num(rdi zstr, esi max) -> eax the number at the start of the string, or -1 when it has no digit or exceeds
; max. Leaves rdi at the first character that is not a digit.
parse_num:
    xor     eax, eax
    xor     ecx, ecx
.d:
    movzx   edx, byte [rdi]
    sub     edx, '0'
    cmp     edx, 9
    ja      .end
    imul    eax, eax, 10
    add     eax, edx
    cmp     eax, esi
    ja      .bad
    inc     ecx
    inc     rdi
    jmp     .d
.end:
    test    ecx, ecx
    jz      .bad
    ret
.bad:
    mov     eax, -1
    ret

; parse_dec(rdi zstr, esi max) -> eax value, or -1 when the string is empty, has a non-digit, or exceeds max.
parse_dec:
    call    parse_num
    cmp     eax, -1
    je      .ret
    cmp     byte [rdi], 0
    je      .ret
    mov     eax, -1
.ret:
    ret

; parse_addr(rdi zstr "a.b.c.d[:port]", esi default_port) -> rax key, or -1 when it is not one.
parse_addr:
    push    rbx
    push    r12
    mov     r12d, esi
    xor     ebx, ebx                    ; ip, the first octet in the lowest byte
    xor     r8d, r8d                    ; octets read
.octet:
    xor     eax, eax
    xor     ecx, ecx
.digit:
    movzx   edx, byte [rdi]
    sub     edx, '0'
    cmp     edx, 9
    ja      .digits_end
    imul    eax, eax, 10
    add     eax, edx
    cmp     eax, 255
    ja      .bad
    inc     ecx
    inc     rdi
    jmp     .digit
.digits_end:
    test    ecx, ecx
    jz      .bad
    lea     ecx, [r8*8]
    shl     eax, cl
    or      ebx, eax
    inc     r8d
    cmp     r8d, 4
    je      .port
    cmp     byte [rdi], '.'
    jne     .bad
    inc     rdi
    jmp     .octet
.port:
    mov     eax, r12d
    cmp     byte [rdi], 0
    je      .have_port
    cmp     byte [rdi], ':'
    jne     .bad
    inc     rdi
    mov     esi, 65535
    call    parse_dec
    test    eax, eax
    jle     .bad                        ; -1, or port 0
.have_port:
    rol     ax, 8                       ; network byte order
    movzx   eax, ax
    shl     rax, 32
    or      rax, rbx
    jmp     .out
.bad:
    mov     rax, -1
.out:
    pop     r12
    pop     rbx
    ret

; ---------------------------------------------------------------------------------------------------------
; --selftest: the server core driven in-process. The clock is clock_val, the datagrams that would be sent and the
; log lines are captured (sink_on), and no socket is opened: a client of the tests has no fds, and what it would
; have sent to its browser stays in its transmit buffer. Each test returns eax 0 = pass, else the number of the
; first failed check.
; ---------------------------------------------------------------------------------------------------------

%define T_CRLF       13, 10
%define T_MASK_DWORD 0x37FA213D         ; the masking key of every frame the tests send, in memory order 3D 21 FA 37
%define T_PUB1       AG_KEY(203, 0, 113, 9, 27615)
%define T_PUB2       AG_KEY(198, 51, 100, 7, 27615)
%define T_PUB3       AG_KEY(192, 0, 2, 44, 40000)
%define T_PUB4       AG_KEY(203, 0, 113, 77, 27615)
%define T_PRIV1      AG_KEY(192, 168, 0, 5, 27615)
%define T_IP(a,b,c,d) ((a) | ((b) << 8) | ((c) << 16) | ((d) << 24))    ; an IPv4 address as a sockaddr_in holds it
%define T_FNV_V6A    0x3AEFC9C7         ; the key of "2001:db8::1": its FNV-1a 32 hash, 0x3AEFC9C7, with bit 0 set
%define T_FNV_V6B    0x3BEFCB5B         ; the key of "2001:db8::2": the hash 0x3BEFCB5A is even, bit 0 is set

section .rodata
s_ok:           db "ok ", 0
s_fail:         db "FAIL ", 0
s_check:        db " (check ", 0
s_summary:      db "acgate selftest: ", 0
s_passed:       db " passed, ", 0
s_failed:       db " failed", 10, 0
s_t_sha1:       db "sha1_abc", 0
s_t_accept:     db "ws_accept_rfc6455", 0
s_t_dec_masked: db "frame_decode_masked", 0
s_t_dec_126:    db "frame_decode_len126", 0
s_t_rej_unmasked: db "frame_reject_unmasked", 0
s_t_rej_oversize: db "frame_reject_oversize", 0
s_t_enc_len:    db "frame_encode_lengths", 0
s_t_http_ok:    db "http_upgrade_ok", 0
s_t_http_400:   db "http_missing_key_400", 0
s_t_allow_relay: db "allow_relay_only", 0
s_t_allow_pub:  db "allow_learns_public_peer", 0
s_t_allow_priv: db "allow_ignores_private_peer", 0
s_t_rate:       db "rate_cap_drops_excess", 0
s_t_idle:       db "idle_timeout_closes", 0
s_t_lru:        db "allow_lru_keeps_active", 0
s_t_mincost:    db "rate_min_cost_small_msgs", 0
s_t_portrr:     db "port_round_robin", 0
s_t_addr_limit: db "addr_limit_per_forwarded", 0
s_t_addr_xff:   db "addr_xff_trusted_from_loopback", 0
s_t_addr_dup:   db "addr_duplicate_xff_400", 0
align 8
st_table:       dq s_t_sha1, st_sha1_abc
                dq s_t_accept, st_ws_accept
                dq s_t_dec_masked, st_frame_decode_masked
                dq s_t_dec_126, st_frame_decode_len126
                dq s_t_rej_unmasked, st_frame_reject_unmasked
                dq s_t_rej_oversize, st_frame_reject_oversize
                dq s_t_enc_len, st_frame_encode_lengths
                dq s_t_http_ok, st_http_upgrade_ok
                dq s_t_http_400, st_http_missing_key_400
                dq s_t_allow_relay, st_allow_relay_only
                dq s_t_allow_pub, st_allow_learns_public_peer
                dq s_t_allow_priv, st_allow_ignores_private_peer
                dq s_t_rate, st_rate_cap_drops_excess
                dq s_t_idle, st_idle_timeout_closes
                dq s_t_lru, st_allow_lru_keeps_active
                dq s_t_mincost, st_rate_min_cost_small_msgs
                dq s_t_portrr, st_port_round_robin
                dq s_t_addr_limit, st_addr_limit_per_forwarded
                dq s_t_addr_xff, st_addr_xff_trusted_from_loopback
                dq s_t_addr_dup, st_addr_duplicate_xff_400
                dq 0, 0
; the masking key as bytes; the SHA-1 vectors (FIPS 180 and the lengths around the padding edges); RFC 6455 keys
t_mask:         db 0x3D, 0x21, 0xFA, 0x37
t_abc:          db "abc"
t_nist_msg:     db "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"      ; 56 bytes
t_sha_abc:      db 0xa9,0x99,0x3e,0x36,0x47,0x06,0x81,0x6a,0xba,0x3e,0x25,0x71,0x78,0x50,0xc2,0x6c,0x9c,0xd0,0xd8,0x9d
t_sha_empty:    db 0xda,0x39,0xa3,0xee,0x5e,0x6b,0x4b,0x0d,0x32,0x55,0xbf,0xef,0x95,0x60,0x18,0x90,0xaf,0xd8,0x07,0x09
t_sha_nist:     db 0x84,0x98,0x3e,0x44,0x1c,0x3b,0xd2,0x6e,0xba,0xae,0x4a,0xa1,0xf9,0x51,0x29,0xe5,0xe5,0x46,0x70,0xf1
; rows: length of a message of 'a's, its digest
t_sha_rows:
    dd 55
    db 0xc1,0xc8,0xbb,0xdc,0x22,0x79,0x6e,0x28,0xc0,0xe1,0x51,0x63,0xd2,0x08,0x99,0xb6,0x56,0x21,0xd6,0x5a
    dd 56
    db 0xc2,0xdb,0x33,0x0f,0x60,0x83,0x85,0x4c,0x99,0xd4,0xb5,0xbf,0xb6,0xe8,0xf2,0x9f,0x20,0x1b,0xe6,0x99
    dd 63
    db 0x03,0xf0,0x9f,0x5b,0x15,0x8a,0x7a,0x8c,0xda,0xd9,0x20,0xbd,0xdc,0x29,0xb8,0x1c,0x18,0xa5,0x51,0xf5
    dd 64
    db 0x00,0x98,0xba,0x82,0x4b,0x5c,0x16,0x42,0x7b,0xd7,0xa1,0x12,0x2a,0x5a,0x44,0x2a,0x25,0xec,0x64,0x4d
    dd 65
    db 0x11,0x65,0x53,0x26,0xc7,0x08,0xd7,0x03,0x19,0xbe,0x26,0x10,0xe8,0xa5,0x7d,0x9a,0x5b,0x95,0x9d,0x3b
    dd 119
    db 0xee,0x97,0x10,0x65,0xaa,0xa0,0x17,0xe0,0x63,0x2a,0x8c,0xa6,0xc7,0x7b,0xb3,0xbf,0x8b,0x1d,0xfc,0x56
    dd 120
    db 0xf3,0x4c,0x14,0x88,0x38,0x53,0x46,0xa5,0x57,0x09,0xba,0x05,0x6d,0xdd,0x08,0x28,0x0d,0xd4,0xc6,0xd6
    dd 200
    db 0xe6,0x1c,0xff,0xfe,0x0d,0x91,0x95,0xa5,0x25,0xfc,0x6c,0xf0,0x6c,0xa2,0xd7,0x71,0x19,0xc2,0x4a,0x40
t_key_rfc:      db "dGhlIHNhbXBsZSBub25jZQ=="                   ; RFC 6455 section 1.3
t_acc_rfc:      db "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
t_key_2:        db "x3JJHMbDL1EzLkh9GBhXDw=="
t_acc_2:        db "HSmrc0sMlYUkAGmm5OPpG2HaGWk="
t_key_3:        db "AQIDBAUGBwgJCgsMDQ4PEA=="                   ; its digest ends in '=' padding of a different length
t_acc_3:        db "C/0nmHhBztSRGR1CwL6Tf4ZjwpY="
align 8
t_acc_tab:      dq t_key_rfc, t_acc_rfc
                dq t_key_2, t_acc_2
                dq t_key_3, t_acc_3
; upgrade requests. A browser behind the reverse proxy sends something like t_req_ok.
t_req_ok:
    db "GET /acgate HTTP/1.1", T_CRLF
    db "Host: icesflow.com", T_CRLF
    db "Upgrade: websocket", T_CRLF
    db "Connection: Upgrade", T_CRLF
    db "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", T_CRLF
    db "Sec-WebSocket-Version: 13", T_CRLF
    db "Origin: https://baazcool.fr", T_CRLF
    db T_CRLF
t_req_ok_len    equ $ - t_req_ok
t_req_mixed:                            ; letter case, blanks and tabs, a query: all fine
    db "GET /acgate?x=1&y=2 HTTP/1.1", T_CRLF
    db "hOsT:   icesflow.com  ", T_CRLF
    db "UPGRADE:", 9, "WebSocket", T_CRLF
    db "sec-websocket-version:13", T_CRLF
    db "SEC-WEBSOCKET-KEY: dGhlIHNhbXBsZSBub25jZQ==   ", T_CRLF
    db T_CRLF
t_req_mixed_len equ $ - t_req_mixed
t_xpad:         db "X-Pad: "
t_xff:          db "X-Forwarded-For: "
t_xff_len       equ $ - t_xff
t_xff_7:        db "203.0.113.7", 0                             ; values of that header, after t_xff
t_xff_8:        db "203.0.113.8", 0
t_xff_9:        db "203.0.113.9", 0
t_xff_list:     db "1.2.3.4, 203.0.113.9", 0
t_xff_blanks:   db " 1.2.3.4 ,", 9, "  203.0.113.9 ", 9, 0
t_xff_port:     db "1.2.3.4, 203.0.113.9:4000", 0
t_xff_v6:       db "2001:db8::1", 0
t_xff_v6b:      db "2001:db8::2", 0
t_req_xff2:                             ; X-Forwarded-For twice, in two letter cases
    db "GET /acgate HTTP/1.1", T_CRLF, "Upgrade: websocket", T_CRLF, "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", T_CRLF
    db "Sec-WebSocket-Version: 13", T_CRLF, "X-Forwarded-For: 203.0.113.9", T_CRLF
    db "x-FORWARDED-for: 203.0.113.10", T_CRLF, T_CRLF
t_req_xff2_len  equ $ - t_req_xff2
t_log_many:     db "client 9 close too many from one address", 10, 0
; requests that have to be answered 400: each is one wrong thing
t_bad1:                                 ; no Sec-WebSocket-Key
    db "GET /acgate HTTP/1.1", T_CRLF, "Upgrade: websocket", T_CRLF, "Sec-WebSocket-Version: 13", T_CRLF, T_CRLF
t_bad1_len      equ $ - t_bad1
t_bad2:                                 ; no Upgrade
    db "GET /acgate HTTP/1.1", T_CRLF, "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", T_CRLF
    db "Sec-WebSocket-Version: 13", T_CRLF, T_CRLF
t_bad2_len      equ $ - t_bad2
t_bad3:                                 ; version 12
    db "GET /acgate HTTP/1.1", T_CRLF, "Upgrade: websocket", T_CRLF, "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", T_CRLF
    db "Sec-WebSocket-Version: 12", T_CRLF, T_CRLF
t_bad3_len      equ $ - t_bad3
t_bad4:                                 ; another path
    db "GET /other HTTP/1.1", T_CRLF, "Upgrade: websocket", T_CRLF, "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", T_CRLF
    db "Sec-WebSocket-Version: 13", T_CRLF, T_CRLF
t_bad4_len      equ $ - t_bad4
t_bad5:                                 ; another method
    db "POST /acgate HTTP/1.1", T_CRLF, "Upgrade: websocket", T_CRLF, "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", T_CRLF
    db "Sec-WebSocket-Version: 13", T_CRLF, T_CRLF
t_bad5_len      equ $ - t_bad5
t_bad6:                                 ; a key of 22 characters
    db "GET /acgate HTTP/1.1", T_CRLF, "Upgrade: websocket", T_CRLF, "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25j", T_CRLF
    db "Sec-WebSocket-Version: 13", T_CRLF, T_CRLF
t_bad6_len      equ $ - t_bad6
t_bad7:                                 ; a key of 26 characters
    db "GET /acgate HTTP/1.1", T_CRLF, "Upgrade: websocket", T_CRLF, "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==AA", T_CRLF
    db "Sec-WebSocket-Version: 13", T_CRLF, T_CRLF
t_bad7_len      equ $ - t_bad7
t_bad8:                                 ; the key twice
    db "GET /acgate HTTP/1.1", T_CRLF, "Upgrade: websocket", T_CRLF, "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", T_CRLF
    db "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", T_CRLF, "Sec-WebSocket-Version: 13", T_CRLF, T_CRLF
t_bad8_len      equ $ - t_bad8
t_bad9:                                 ; HTTP/1.0
    db "GET /acgate HTTP/1.0", T_CRLF, "Upgrade: websocket", T_CRLF, "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", T_CRLF
    db "Sec-WebSocket-Version: 13", T_CRLF, T_CRLF
t_bad9_len      equ $ - t_bad9
t_bad10:                                ; an upgrade to something else
    db "GET /acgate HTTP/1.1", T_CRLF, "Upgrade: h2c", T_CRLF, "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", T_CRLF
    db "Sec-WebSocket-Version: 13", T_CRLF, T_CRLF
t_bad10_len     equ $ - t_bad10
t_bad11:                                ; a header line without a colon
    db "GET /acgate HTTP/1.1", T_CRLF, "Host icesflow.com", T_CRLF, "Upgrade: websocket", T_CRLF
    db "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", T_CRLF, "Sec-WebSocket-Version: 13", T_CRLF, T_CRLF
t_bad11_len     equ $ - t_bad11
t_bad12:                                ; a longer path
    db "GET /acgateX HTTP/1.1", T_CRLF, "Upgrade: websocket", T_CRLF, "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", T_CRLF
    db "Sec-WebSocket-Version: 13", T_CRLF, T_CRLF
t_bad12_len     equ $ - t_bad12
t_bad13:                                ; no headers at all
    db "GET /acgate HTTP/1.1", T_CRLF, T_CRLF
t_bad13_len     equ $ - t_bad13
t_bad14:                                ; a bare LF inside a header line
    db "GET /acgate HTTP/1.1", T_CRLF, "Upgrade: websocket", 10, "X: y", T_CRLF
    db "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", T_CRLF, "Sec-WebSocket-Version: 13", T_CRLF, T_CRLF
t_bad14_len     equ $ - t_bad14
t_bad15:                                ; Upgrade twice
    db "GET /acgate HTTP/1.1", T_CRLF, "Upgrade: websocket", T_CRLF, "Upgrade: websocket", T_CRLF
    db "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", T_CRLF, "Sec-WebSocket-Version: 13", T_CRLF, T_CRLF
t_bad15_len     equ $ - t_bad15
t_bad16:                                ; a header without a name
    db "GET /acgate HTTP/1.1", T_CRLF, ": value", T_CRLF, "Upgrade: websocket", T_CRLF
    db "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", T_CRLF, "Sec-WebSocket-Version: 13", T_CRLF, T_CRLF
t_bad16_len     equ $ - t_bad16
t_bad17:                                ; a path of the right length
    db "GET /acgatX HTTP/1.1", T_CRLF, "Upgrade: websocket", T_CRLF, "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", T_CRLF
    db "Sec-WebSocket-Version: 13", T_CRLF, T_CRLF
t_bad17_len     equ $ - t_bad17
t_bad18:                                ; a method in lower case
    db "get /acgate HTTP/1.1", T_CRLF, "Upgrade: websocket", T_CRLF, "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", T_CRLF
    db "Sec-WebSocket-Version: 13", T_CRLF, T_CRLF
t_bad18_len     equ $ - t_bad18
align 8
t_bad_tab:      dq t_bad1, t_bad1_len, t_bad2, t_bad2_len, t_bad3, t_bad3_len, t_bad4, t_bad4_len
                dq t_bad5, t_bad5_len, t_bad6, t_bad6_len, t_bad7, t_bad7_len, t_bad8, t_bad8_len
                dq t_bad9, t_bad9_len, t_bad10, t_bad10_len, t_bad11, t_bad11_len, t_bad12, t_bad12_len
                dq t_bad13, t_bad13_len, t_bad14, t_bad14_len, t_bad15, t_bad15_len, t_bad16, t_bad16_len
                dq t_bad17, t_bad17_len, t_bad18, t_bad18_len
                dq 0, 0
t_n_bad         equ 18
; ip_public rows: the ip (first octet first), then 1 = public, 0 = not; the row with 0xFF ends the table
t_ip_rows:
    db 0, 0, 0, 0,          0
    db 0, 255, 255, 255,    0
    db 1, 0, 0, 0,          1
    db 9, 255, 255, 255,    1
    db 10, 0, 0, 0,         0
    db 10, 255, 255, 255,   0
    db 11, 0, 0, 0,         1
    db 100, 63, 255, 255,   1
    db 100, 64, 0, 0,       0               ; 100.64/10: carrier-grade NAT
    db 100, 127, 255, 255,  0
    db 100, 128, 0, 0,      1
    db 126, 255, 255, 255,  1
    db 127, 0, 0, 1,        0
    db 127, 255, 255, 255,  0
    db 128, 0, 0, 0,        1
    db 169, 253, 255, 255,  1
    db 169, 254, 0, 0,      0
    db 169, 254, 255, 255,  0
    db 169, 255, 0, 0,      1
    db 172, 15, 255, 255,   1
    db 172, 16, 0, 0,       0               ; 172.16/12: docker networks live here
    db 172, 31, 255, 255,   0
    db 172, 32, 0, 0,       1
    db 192, 167, 255, 255,  1
    db 192, 168, 0, 0,      0
    db 192, 168, 255, 255,  0
    db 192, 169, 0, 0,      1
    db 203, 0, 113, 9,      1
    db 223, 255, 255, 255,  1
    db 224, 0, 0, 0,        0               ; multicast and everything above
    db 224, 0, 0, 251,      0
    db 240, 0, 0, 1,        0
    db 255, 255, 255, 255,  0
    db 0, 0, 0, 0,          0xFF
t_log_open1:    db "client 1 open port 27650", 10, 0
t_log_bad:      db " close bad request", 10, 0
t_log_proto1:   db "client 1 close protocol error", 10, 0
t_log_big1:     db "client 1 close message too big", 10, 0
t_log_idle1:    db "client 1 close idle timeout", 10, 0
t_log_by_client: db " close by client", 10, 0
t_log_idle2:    db "client 2 close idle timeout", 10, 0
t_log_hs3:      db "client 3 close handshake timeout", 10, 0

section .bss
alignb 8
t_prefix:       resq 1                                  ; st_build: the first 8 payload bytes of a frame
t_fp_op:        resd 1                                  ; st_fp: what frame_parse returned besides eax
t_fp_off:       resd 1
t_fp_len:       resd 1
t_fp_key:       resd 1
t_dig:          resb 32
t_acc_out:      resb 32
alignb 8
tpkt:           resb 4608                               ; the frame or request under construction
tpkt2:          resb 4608

section .text

; run_selftest: runs st_table, one "ok NAME" / "FAIL NAME (check N)" line per test and a summary; exit 0 / 1.
run_selftest:
    xor     ebx, ebx                    ; failed
    xor     r14d, r14d                  ; run
    lea     r12, [st_table]
.next:
    cmp     qword [r12], 0
    je      .done
    call    st_reset
    call    qword [r12 + 8]
    mov     r13d, eax
    mov     byte [sink_on], 0
    inc     r14d
    lea     rdi, [txbuf]
    test    r13d, r13d
    jnz     .fail
    lea     rsi, [s_ok]
    call    copy_z
    mov     rdi, rax
    mov     rsi, [r12]
    call    copy_z
    jmp     .line
.fail:
    inc     ebx
    lea     rsi, [s_fail]
    call    copy_z
    mov     rdi, rax
    mov     rsi, [r12]
    call    copy_z
    mov     rdi, rax
    lea     rsi, [s_check]
    call    copy_z
    mov     rdi, rax
    mov     esi, r13d
    call    fmt_u32
    mov     byte [rax], ')'
    inc     rax
.line:
    mov     byte [rax], 10
    mov     byte [rax + 1], 0
    mov     edi, 1
    lea     rsi, [txbuf]
    call    out_fd
    add     r12, 16
    jmp     .next
.done:
    lea     rdi, [txbuf]
    lea     rsi, [s_summary]
    call    copy_z
    mov     rdi, rax
    mov     esi, r14d
    sub     esi, ebx
    call    fmt_u32
    mov     rdi, rax
    lea     rsi, [s_passed]
    call    copy_z
    mov     rdi, rax
    mov     esi, ebx
    call    fmt_u32
    mov     rdi, rax
    lea     rsi, [s_failed]
    call    copy_z
    mov     byte [rax], 0
    mov     edi, 1
    lea     rsi, [txbuf]
    call    out_fd
    xor     edi, edi
    test    ebx, ebx
    setnz   dil
    jmp     exit

; st_reset: no clients, the defaults of the command line, second 1000, capturing.
st_reset:
    lea     rax, [clients]
    mov     ecx, AG_MAX_CLIENTS
.slot:
    mov     dword [rax + AG_CLIENT.state], AGS_FREE
    mov     dword [rax + AG_CLIENT.tcp], -1
    mov     dword [rax + AG_CLIENT.udp], -1
    add     rax, AG_CLIENT_size
    dec     ecx
    jnz     .slot
    mov     dword [port_lo], AG_DEFAULT_LO
    mov     dword [port_hi], AG_DEFAULT_HI
    mov     dword [max_clients], AG_DEFAULT_HI - AG_DEFAULT_LO + 1
    mov     dword [serial], 0
    mov     dword [last_port], 0
    mov     rax, AG_DEFAULT_RELAY
    mov     [relay_key], rax
    mov     byte [clock_fake], 1
    mov     qword [clock_val], 1000
    mov     byte [sink_on], 1
    mov     dword [cap_len], 0
    mov     dword [cap_count], 0
    mov     dword [sent_count], 0
    mov     dword [log_len], 0
    mov     byte [log_buf], 0
    jmp     get_now                     ; now = 1000

; st_tick(edi t): the clock moves to second t and the server takes the timeouts of a round (no events).
st_tick:
    mov     [clock_val], rdi
    call    get_now
    jmp     sweep

; st_sent_reset: forget the datagrams captured so far.
st_sent_reset:
    mov     dword [cap_len], 0
    mov     dword [cap_count], 0
    mov     dword [sent_count], 0
    ret

; st_tx_clear(rdi client): nothing waits for the browser any more.
st_tx_clear:
    mov     dword [rdi + AG_CLIENT.tx_off], 0
    mov     dword [rdi + AG_CLIENT.tx_len], 0
    ret

; st_same(rdi a, rsi b, ecx n) -> eax 1 when the n bytes at a and b are equal.
st_same:
    test    ecx, ecx
    jz      .yes
    repe cmpsb
    jne     .no
.yes:
    mov     eax, 1
    ret
.no:
    xor     eax, eax
    ret

; st_pattern_ok(rdi ptr, esi start, edx count) -> eax 1 when byte i of the count bytes at ptr is the pattern byte
; 7 * (start + i) + 3 (what st_build puts in a payload).
st_pattern_ok:
    xor     ecx, ecx
.l:
    cmp     ecx, edx
    jae     .yes
    lea     eax, [rsi + rcx]
    lea     r8d, [rax*8]
    sub     r8d, eax
    add     r8d, 3
    cmp     [rdi + rcx], r8b
    jne     .no
    inc     ecx
    jmp     .l
.yes:
    mov     eax, 1
    ret
.no:
    xor     eax, eax
    ret

; st_build(rdi dst, esi first byte, edx len, ecx flags, r8 prefix) -> eax length of the client frame built at dst: its
; payload is the pattern (byte i = 7 * i + 3), masked with t_mask. flags: bit 0 not masked, bit 1 the 16-bit length
; form, bit 2 the 64-bit form (else the shortest), bit 3 header only (the length is declared, no payload follows),
; bit 4 the first 8 payload bytes are the qword prefix.
st_build:
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    mov     r12d, edx
    mov     r13d, ecx
    mov     [t_prefix], r8
    mov     [rdi], sil
    mov     eax, 0x80                   ; the mask bit of the second byte
    test    r13b, 1
    jz      .form
    xor     eax, eax
.form:
    inc     rdi
    test    r13b, 4
    jnz     .l64
    test    r13b, 2
    jnz     .l16
    cmp     r12d, 125
    ja      .l16
    or      eax, r12d
    mov     [rdi], al
    inc     rdi
    jmp     .key
.l16:
    or      eax, 126
    mov     [rdi], al
    mov     edx, r12d
    rol     dx, 8
    mov     [rdi + 1], dx
    add     rdi, 3
    jmp     .key
.l64:
    or      eax, 127
    mov     [rdi], al
    mov     edx, r12d
    bswap   rdx
    mov     [rdi + 1], rdx
    add     rdi, 9
.key:
    test    r13b, 1
    jnz     .payload
    mov     dword [rdi], T_MASK_DWORD
    add     rdi, 4
.payload:
    test    r13b, 8
    jnz     .done
    xor     ecx, ecx
.byte:
    cmp     ecx, r12d
    jae     .done
    lea     eax, [rcx*8]
    sub     eax, ecx
    add     eax, 3
    test    r13b, 16
    jz      .masking
    cmp     ecx, 8
    jae     .masking
    lea     rdx, [t_prefix]
    movzx   eax, byte [rdx + rcx]
.masking:
    test    r13b, 1
    jnz     .store
    mov     edx, ecx
    and     edx, 3
    lea     r8, [t_mask]
    xor     al, [r8 + rdx]
.store:
    mov     [rdi + rcx], al
    inc     ecx
    jmp     .byte
.done:
    mov     rax, rdi
    sub     rax, rbx
    test    r13b, 8
    jnz     .ret
    add     eax, r12d
.ret:
    pop     r13
    pop     r12
    pop     rbx
    ret

; st_fp(rdi buf, esi avail) -> eax: frame_parse, with edx, r8, r9 and ecx of a whole frame kept in t_fp_*.
st_fp:
    call    frame_parse
    mov     [t_fp_op], edx
    mov     [t_fp_off], r8d
    mov     [t_fp_len], r9d
    mov     [t_fp_key], ecx
    ret

; st_try(esi first byte, edx len, ecx flags, r8 prefix) -> eax: builds a frame in tpkt (st_build) and parses it with
; all of it there.
st_try:
    lea     rdi, [tpkt]
    call    st_build
    lea     rdi, [tpkt]
    mov     esi, eax
    jmp     st_fp

; TRY first byte, len, flags: st_try without a prefix
%macro TRY 3
    mov     esi, %1
    mov     edx, %2
    mov     ecx, %3
    xor     r8d, r8d
    call    st_try
%endmacro

; st_feed(rdi client, rsi data, edx len): the bytes arrive at the client, as if one read had returned them, and the
; protocol runs over its receive buffer.
st_feed:
    push    rbx
    mov     rbx, rdi
    mov     eax, [rbx + AG_CLIENT.rx_len]
    lea     ecx, [rax + rdx]
    cmp     ecx, AG_RX_SIZE
    ja      .ret                        ; (the tests stay inside)
    mov     [rbx + AG_CLIENT.rx_len], ecx
    lea     rdi, [rbx + AG_CLIENT.rx]
    add     rdi, rax
    mov     ecx, edx
    rep movsb
    mov     rdi, rbx
    call    client_process
.ret:
    pop     rbx
    ret

; st_accept() -> rax a new client in AGS_HS, as accept_loop makes one. Its address is that of its peer, the reverse proxy
; on 127.0.0.1; a test that wants another peer stores it in AG_CLIENT.addr before the request comes.
st_accept:
    inc     dword [serial]
    call    client_alloc
    test    rax, rax
    jz      .ret
    mov     dword [rax + AG_CLIENT.addr], AG_PROXY_IP
.ret:
    ret

; st_connect() -> rax a client that went through a good upgrade (AGS_OPEN, its 101 answer dropped from the transmit
; buffer), or 0.
st_connect:
    push    rbx
    call    st_accept
    test    rax, rax
    jz      .ret
    mov     rbx, rax
    mov     rdi, rbx
    lea     rsi, [t_req_ok]
    mov     edx, t_req_ok_len
    call    st_feed
    xor     eax, eax
    cmp     dword [rbx + AG_CLIENT.state], AGS_OPEN
    jne     .ret
    mov     rdi, rbx
    call    st_tx_clear
    mov     rax, rbx
.ret:
    pop     rbx
    ret

; st_msg(rdi client, rsi dst key, edx dlen): the browser sends a binary message to dst with a datagram of dlen pattern
; bytes (datagram byte j = 7 * (j + 8) + 3, being the payload's byte j + 8).
st_msg:
    push    rbx
    mov     rbx, rdi
    lea     rdi, [tpkt]
    lea     edx, [rdx + 8]
    mov     r8, rsi
    mov     esi, 0x82
    mov     ecx, 16
    call    st_build
    mov     rdi, rbx
    lea     rsi, [tpkt]
    mov     edx, eax
    call    st_feed
    pop     rbx
    ret

; st_probe(rdi client, rsi dst key) -> eax 1 when a message from the client to dst is sent on as a datagram, 0 when it
; is dropped. Empties the capture first.
st_probe:
    push    rbx
    mov     rbx, rdi
    call    st_sent_reset
    mov     rdi, rbx
    mov     edx, 20
    call    st_msg
    mov     eax, [sent_count]
    pop     rbx
    ret

; st_ping(rdi client): the browser sends a masked ping with 2 payload bytes.
st_ping:
    push    rbx
    mov     rbx, rdi
    lea     rdi, [tpkt]
    mov     esi, 0x89
    mov     edx, 2
    xor     ecx, ecx
    xor     r8d, r8d
    call    st_build
    mov     rdi, rbx
    lea     rsi, [tpkt]
    mov     edx, eax
    call    st_feed
    pop     rbx
    ret

; st_peer_build(rdx other_pub, rcx other_lan): an RV_PEER datagram at dgram + 8: code ABCDEF, the two endpoints,
; self_pub 0.
st_peer_build:
    lea     rax, [dgram + 8]
    mov     word [rax], RV_MAGIC
    mov     byte [rax + 2], 1
    mov     byte [rax + 3], RV_PEER
    mov     dword [rax + 4], 'ABCD'
    mov     dword [rax + 8], 'EF'
    mov     [rax + 12], rdx
    mov     [rax + 20], rcx
    mov     qword [rax + 28], 0
    ret

; st_peer(rdi client, rsi src key, rdx other_pub, rcx other_lan): the client's UDP port receives an RV_PEER from src.
st_peer:
    push    rbx
    push    r12
    mov     rbx, rdi
    mov     r12, rsi
    call    st_peer_build
    mov     rdi, rbx
    mov     rsi, r12
    mov     edx, 36
    call    udp_in
    pop     r12
    pop     rbx
    ret

; st_peer_v(rdi client, rsi src key, rdx other_pub, ecx variant): such an RV_PEER from src, but broken in one way:
; 0 the kind of an RV_ROOM, 1 another magic, 2 another version, 3 one byte short.
st_peer_v:
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13d, ecx
    xor     ecx, ecx
    call    st_peer_build
    mov     edx, 36
    cmp     r13d, 0
    jne     .v1
    mov     byte [dgram + 8 + 3], RV_ROOM
.v1:
    cmp     r13d, 1
    jne     .v2
    mov     word [dgram + 8], RV_MAGIC ^ 1
.v2:
    cmp     r13d, 2
    jne     .v3
    mov     byte [dgram + 8 + 2], 2
.v3:
    cmp     r13d, 3
    jne     .send
    mov     edx, 35
.send:
    mov     rdi, rbx
    mov     rsi, r12
    call    udp_in
    pop     r13
    pop     r12
    pop     rbx
    ret

; st_udp_in(rdi client, rsi src key, edx len): the client's UDP port receives a datagram of len bytes from src.
st_udp_in:
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13d, edx
    lea     rdi, [dgram + 8]
    mov     al, 'q'
    mov     ecx, edx
    rep stosb
    mov     rdi, rbx
    mov     rsi, r12
    mov     edx, r13d
    call    udp_in
    pop     r13
    pop     r12
    pop     rbx
    ret

; st_pubkey(edi i) -> rax the key of public endpoint 203.0.113.i:27615.
st_pubkey:
    mov     eax, edi
    shl     eax, 24
    or      eax, 203 | (113 << 16)
    mov     rdx, NPORT(27615) << 32
    or      rax, rdx
    ret

; cap_rec(edi i) -> rax the i-th captured datagram: [rax] dst key, [rax + 8] length, [rax + 12] bytes.
cap_rec:
    lea     rax, [cap_buf]
    test    edi, edi
    jz      .ret
.walk:
    mov     ecx, [rax + 8]
    lea     rax, [rax + rcx + 12]
    dec     edi
    jnz     .walk
.ret:
    ret

; st_cap_ok(edi i, rsi dst key, edx dlen) -> eax 1 when the i-th captured datagram went to dst, is dlen bytes long and
; carries the bytes st_msg gave it.
st_cap_ok:
    call    cap_rec
    cmp     [rax], rsi
    jne     .bad
    cmp     [rax + 8], edx
    jne     .bad
    xor     ecx, ecx
.b:
    cmp     ecx, edx
    jae     .ok
    lea     r8d, [rcx + 8]
    lea     r9d, [r8*8]
    sub     r9d, r8d
    add     r9d, 3
    cmp     [rax + 12 + rcx], r9b
    jne     .bad
    inc     ecx
    jmp     .b
.ok:
    mov     eax, 1
    ret
.bad:
    xor     eax, eax
    ret

; log_has(rdi zstr) -> eax how many times the text occurs in the captured log.
log_has:
    push    rbx
    xor     eax, eax
    lea     rsi, [log_buf]
    mov     r8d, [log_len]
    lea     r9, [rsi + r8]
.pos:
    cmp     rsi, r9
    jae     .done
    mov     rcx, rdi
    mov     rdx, rsi
.cmp:
    mov     bl, [rcx]
    test    bl, bl
    jz      .match
    cmp     rdx, r9
    jae     .skip
    cmp     bl, [rdx]
    jne     .skip
    inc     rcx
    inc     rdx
    jmp     .cmp
.match:
    inc     eax
.skip:
    inc     rsi
    jmp     .pos
.done:
    pop     rbx
    ret

; st_fdec(rdi frame) -> rax payload length, rdx payload, ecx length of the whole frame: a server frame in the
; transmit buffer, any of the three length forms.
st_fdec:
    movzx   eax, byte [rdi + 1]
    cmp     eax, 126
    jb      .l7
    je      .l16
    mov     rax, [rdi + 2]
    bswap   rax
    lea     rdx, [rdi + 10]
    lea     ecx, [rax + 10]
    ret
.l16:
    movzx   eax, word [rdi + 2]
    rol     ax, 8
    lea     rdx, [rdi + 4]
    lea     ecx, [rax + 4]
    ret
.l7:
    lea     rdx, [rdi + 2]
    lea     ecx, [rax + 2]
    ret

; st_frame_at(rdi client, esi k) -> rax the k-th frame waiting in the client's transmit buffer (0 = the first).
st_frame_at:
    mov     eax, [rdi + AG_CLIENT.tx_off]
    lea     rdi, [rdi + AG_CLIENT.tx]
    add     rdi, rax
.l:
    test    esi, esi
    jz      .ret
    call    st_fdec
    add     rdi, rcx
    dec     esi
    jmp     .l
.ret:
    mov     rax, rdi
    ret

; --- SHA-1: FIPS 180 vectors and the lengths around the padding edges (55, 56: the length no longer fits; 63..65: a
; whole block; 119, 120: two) ---
st_sha1_abc:
    push    rbx
    push    r12
    lea     rdi, [t_abc]
    mov     esi, 3
    lea     rdx, [t_dig]
    call    sha1
    lea     rdi, [t_dig]
    lea     rsi, [t_sha_abc]
    mov     ecx, 20
    call    st_same
    test    eax, eax
    CHK     nz, 1
    lea     rdi, [t_abc]
    xor     esi, esi
    lea     rdx, [t_dig]
    call    sha1
    lea     rdi, [t_dig]
    lea     rsi, [t_sha_empty]
    mov     ecx, 20
    call    st_same
    test    eax, eax
    CHK     nz, 2
    lea     rdi, [t_nist_msg]
    mov     esi, 56
    lea     rdx, [t_dig]
    call    sha1
    lea     rdi, [t_dig]
    lea     rsi, [t_sha_nist]
    mov     ecx, 20
    call    st_same
    test    eax, eax
    CHK     nz, 3
    lea     rbx, [t_sha_rows]
    mov     r12d, 8
.row:
    lea     rdi, [tpkt]
    mov     al, 'a'
    mov     ecx, [rbx]
    rep stosb
    lea     rdi, [tpkt]
    mov     esi, [rbx]
    lea     rdx, [t_dig]
    call    sha1
    lea     rdi, [t_dig]
    lea     rsi, [rbx + 4]
    mov     ecx, 20
    call    st_same
    test    eax, eax
    jnz     .row_ok
    lea     eax, [r12 + 100]            ; 100 + the rows still to do
    jmp     .out
.row_ok:
    add     rbx, 24
    dec     r12d
    jnz     .row
    xor     eax, eax
.out:
    pop     r12
    pop     rbx
    ret

; --- Sec-WebSocket-Accept: the RFC 6455 example, and two more keys; exactly 28 characters are written ---
st_ws_accept:
    push    rbx
    push    r12
    lea     rbx, [t_acc_tab]
    xor     r12d, r12d
.row:
    lea     rdi, [t_acc_out]
    mov     al, 0x55
    mov     ecx, 32
    rep stosb
    mov     rdi, [rbx]
    lea     rsi, [t_acc_out]
    call    ws_accept
    lea     rdi, [t_acc_out]
    mov     rsi, [rbx + 8]
    mov     ecx, AG_ACCEPT_LEN
    call    st_same
    test    eax, eax
    jnz     .same
    lea     eax, [r12*2 + 1]
    jmp     .out
.same:
    cmp     byte [t_acc_out + AG_ACCEPT_LEN], 0x55
    je      .edge
    lea     eax, [r12*2 + 2]
    jmp     .out
.edge:
    add     rbx, 16
    inc     r12d
    cmp     r12d, 3
    jb      .row
    xor     eax, eax
.out:
    pop     r12
    pop     rbx
    ret

; st_close_probe(edx len) -> eax the first dword of the transmit buffer of a client that sent a close frame of len
; payload bytes (pattern bytes): 88 02 and the status that is echoed. 0 when the client is not closed by it or the
; answer is not 4 bytes.
st_close_probe:
    push    rbx
    push    r12
    mov     r12d, edx
    call    st_connect
    test    rax, rax
    jz      .none
    mov     rbx, rax
    lea     rdi, [tpkt]
    mov     esi, 0x88
    mov     edx, r12d
    xor     ecx, ecx
    xor     r8d, r8d
    call    st_build
    mov     rdi, rbx
    lea     rsi, [tpkt]
    mov     edx, eax
    call    st_feed
    xor     eax, eax
    cmp     dword [rbx + AG_CLIENT.state], AGS_FREE
    jne     .out
    cmp     dword [rbx + AG_CLIENT.tx_len], 4
    jne     .out
    mov     eax, [rbx + AG_CLIENT.tx]
    jmp     .out
.none:
    xor     eax, eax
.out:
    pop     r12
    pop     rbx
    ret

; --- frame_parse: a masked frame in the 7-bit form, what is not a whole frame yet, control frames ---
st_frame_decode_masked:
    TRY     0x82, 5, 0                  ; binary, FIN, 5 bytes: header 2, mask key 4, payload at 6
    cmp     eax, 1
    CHK     e, 1
    cmp     dword [t_fp_op], 2
    CHK     e, 2
    cmp     dword [t_fp_off], 6
    CHK     e, 3
    cmp     dword [t_fp_len], 5
    CHK     e, 4
    cmp     dword [t_fp_key], T_MASK_DWORD
    CHK     e, 5
    lea     rdi, [tpkt + 6]             ; unmasked with that key the payload is the pattern again
    mov     esi, 5
    mov     edx, [t_fp_key]
    call    unmask
    lea     rdi, [tpkt + 6]
    xor     esi, esi
    mov     edx, 5
    call    st_pattern_ok
    test    eax, eax
    CHK     nz, 6
    lea     rdi, [tpkt]                 ; a byte short, header and key only, one byte, none: not a frame yet
    mov     esi, 10
    call    st_fp
    test    eax, eax
    CHK     z, 7
    lea     rdi, [tpkt]
    mov     esi, 6
    call    st_fp
    test    eax, eax
    CHK     z, 8
    lea     rdi, [tpkt]
    mov     esi, 1
    call    st_fp
    test    eax, eax
    CHK     z, 9
    lea     rdi, [tpkt]
    xor     esi, esi
    call    st_fp
    test    eax, eax
    CHK     z, 10
    lea     rdi, [tpkt]                 ; bytes of the next frame behind it are not part of this one
    mov     esi, 14
    call    st_fp
    cmp     eax, 1
    CHK     e, 11
    cmp     dword [t_fp_len], 5
    CHK     e, 12
    TRY     0x89, 3, 0                  ; ping
    cmp     eax, 1
    CHK     e, 13
    cmp     dword [t_fp_op], 9
    CHK     e, 14
    cmp     dword [t_fp_len], 3
    CHK     e, 15
    TRY     0x8A, 0, 0                  ; empty pong
    cmp     eax, 1
    CHK     e, 16
    cmp     dword [t_fp_op], 10
    CHK     e, 17
    cmp     dword [t_fp_len], 0
    CHK     e, 18
    cmp     dword [t_fp_off], 6
    CHK     e, 19
    TRY     0x88, 2, 0                  ; close with a status
    cmp     eax, 1
    CHK     e, 20
    cmp     dword [t_fp_op], 8
    CHK     e, 21
    TRY     0x82, 0, 0                  ; an empty binary message
    cmp     eax, 1
    CHK     e, 22
    cmp     dword [t_fp_len], 0
    CHK     e, 23
    mov     edx, 2                      ; through the protocol: a close frame is echoed with its status, and ends the client
    call    st_close_probe
    cmp     eax, 0x0A030288             ; 88 02, then the status the browser sent: 03 0A
    CHK     e, 24
    xor     edx, edx                    ; without a status: normal closure, 1000
    call    st_close_probe
    cmp     eax, 0xE8030288
    CHK     e, 25
    mov     edx, 1                      ; one byte is no status: 1002
    call    st_close_probe
    cmp     eax, 0xEA030288
    CHK     e, 26
    lea     rdi, [t_log_by_client]
    call    log_has
    cmp     eax, 3
    CHK     e, 27
    xor     eax, eax
.out:
    ret

; --- frame_parse: the 16-bit length form, the largest message, the 64-bit form ---
st_frame_decode_len126:
    TRY     0x82, 125, 0                ; the last length of the 7-bit form
    cmp     eax, 1
    CHK     e, 1
    cmp     dword [t_fp_off], 6
    CHK     e, 2
    cmp     dword [t_fp_len], 125
    CHK     e, 3
    TRY     0x82, 126, 0                ; the first of the 16-bit form: header 4, key 4
    cmp     eax, 1
    CHK     e, 4
    cmp     dword [t_fp_off], 8
    CHK     e, 5
    cmp     dword [t_fp_len], 126
    CHK     e, 6
    TRY     0x82, 300, 0
    cmp     eax, 1
    CHK     e, 7
    cmp     dword [t_fp_off], 8
    CHK     e, 8
    cmp     dword [t_fp_len], 300
    CHK     e, 9
    lea     rdi, [tpkt + 8]
    mov     esi, 300
    mov     edx, [t_fp_key]
    call    unmask                      ; a length that is not a multiple of 4
    lea     rdi, [tpkt + 8]
    xor     esi, esi
    mov     edx, 300
    call    st_pattern_ok
    test    eax, eax
    CHK     nz, 10
    TRY     0x82, AG_MSG_MAX, 0         ; the largest message: 8 + 2048
    cmp     eax, 1
    CHK     e, 11
    cmp     dword [t_fp_len], AG_MSG_MAX
    CHK     e, 12
    lea     rdi, [tpkt]                 ; one byte short of it
    mov     esi, 0x82
    mov     edx, AG_MSG_MAX
    xor     ecx, ecx
    xor     r8d, r8d
    call    st_build
    lea     rdi, [tpkt]
    lea     esi, [rax - 1]
    call    st_fp
    test    eax, eax
    CHK     z, 13
    TRY     0x82, 200, 4                ; a small length in the 64-bit form: header 10, key 4
    cmp     eax, 1
    CHK     e, 14
    cmp     dword [t_fp_off], 14
    CHK     e, 15
    cmp     dword [t_fp_len], 200
    CHK     e, 16
    TRY     0x82, 5, 2                  ; ... and in the 16-bit form
    cmp     eax, 1
    CHK     e, 17
    cmp     dword [t_fp_off], 8
    CHK     e, 18
    cmp     dword [t_fp_len], 5
    CHK     e, 19
    lea     rdi, [tpkt]                 ; the extended length itself may be cut: 3 of 4 bytes, 9 of 10
    mov     esi, 0x82
    mov     edx, 300
    xor     ecx, ecx
    xor     r8d, r8d
    call    st_build
    lea     rdi, [tpkt]
    mov     esi, 3
    call    st_fp
    test    eax, eax
    CHK     z, 20
    lea     rdi, [tpkt]
    mov     esi, 0x82
    mov     edx, 300
    mov     ecx, 4
    xor     r8d, r8d
    call    st_build
    lea     rdi, [tpkt]
    mov     esi, 9
    call    st_fp
    test    eax, eax
    CHK     z, 21
    xor     eax, eax
.out:
    ret

; --- frame_parse refuses what a server must not take, at the first byte that shows it ---
st_frame_reject_unmasked:
    push    rbx
    TRY     0x82, 5, 1                  ; not masked
    cmp     eax, 1002
    CHK     e, 1
    lea     rdi, [tpkt]                 ; the verdict does not wait for the rest of the frame: 2 bytes are enough
    mov     esi, 0x82
    mov     edx, 5
    mov     ecx, 1
    xor     r8d, r8d
    call    st_build
    lea     rdi, [tpkt]
    mov     esi, 2
    call    st_fp
    cmp     eax, 1002
    CHK     e, 2
    TRY     0x82, 300, 1                ; not masked, 16-bit length
    cmp     eax, 1002
    CHK     e, 3
    TRY     0xC2, 5, 0                  ; RSV1, RSV2, RSV3: no extension was negotiated
    cmp     eax, 1002
    CHK     e, 4
    TRY     0xA2, 5, 0
    cmp     eax, 1002
    CHK     e, 5
    TRY     0x92, 5, 0
    cmp     eax, 1002
    CHK     e, 6
    TRY     0x83, 5, 0                  ; reserved opcodes
    cmp     eax, 1002
    CHK     e, 7
    TRY     0x87, 5, 0
    cmp     eax, 1002
    CHK     e, 8
    TRY     0x8B, 5, 0
    cmp     eax, 1002
    CHK     e, 9
    TRY     0x8F, 5, 0
    cmp     eax, 1002
    CHK     e, 10
    TRY     0x09, 5, 0                  ; a ping, a close without FIN: 1003
    cmp     eax, 1003
    CHK     e, 11
    TRY     0x08, 5, 0
    cmp     eax, 1003
    CHK     e, 12
    TRY     0x89, 5, 2                  ; a ping that says it is longer than 125 bytes
    cmp     eax, 1002
    CHK     e, 13
    TRY     0x81, 5, 0                  ; text, continuation, a fragment of a binary message: 1003
    cmp     eax, 1003
    CHK     e, 14
    TRY     0x80, 5, 0
    cmp     eax, 1003
    CHK     e, 15
    TRY     0x00, 5, 0
    cmp     eax, 1003
    CHK     e, 16
    TRY     0x02, 5, 0
    cmp     eax, 1003
    CHK     e, 17
    call    st_connect                  ; through the protocol: the client gets close status 1002 and is gone
    test    rax, rax
    CHK     nz, 18
    mov     rbx, rax
    lea     rdi, [tpkt]
    mov     esi, 0x82
    mov     edx, 8
    mov     ecx, 1
    xor     r8d, r8d
    call    st_build
    mov     rdi, rbx
    lea     rsi, [tpkt]
    mov     edx, eax
    call    st_feed
    cmp     dword [rbx + AG_CLIENT.state], AGS_FREE
    CHK     e, 19
    cmp     dword [rbx + AG_CLIENT.tx_len], 4
    CHK     e, 20
    cmp     dword [rbx + AG_CLIENT.tx], 0xEA030288      ; 88 02 03 EA: close, 1002
    CHK     e, 21
    lea     rdi, [t_log_proto1]
    call    log_has
    cmp     eax, 1
    CHK     e, 22
    xor     eax, eax
.out:
    pop     rbx
    ret

; --- a payload over AG_MSG_MAX is refused as soon as its length is known, whatever the length form ---
st_frame_reject_oversize:
    push    rbx
    TRY     0x82, AG_MSG_MAX + 1, 8     ; 2057, header only: nothing of the payload is there
    cmp     eax, 1009
    CHK     e, 1
    TRY     0x82, 65535, 8
    cmp     eax, 1009
    CHK     e, 2
    lea     rdi, [tpkt]                 ; the 64-bit form with 2^32, with the top bit set, with 2057, with 2056
    mov     esi, 0x82
    xor     edx, edx
    mov     ecx, 12
    xor     r8d, r8d
    call    st_build
    cmp     eax, 14
    CHK     e, 3
    mov     rax, 0x0000000100000000
    bswap   rax
    mov     [tpkt + 2], rax
    lea     rdi, [tpkt]
    mov     esi, 14
    call    st_fp
    cmp     eax, 1009
    CHK     e, 4
    mov     rax, 0x8000000000000005
    bswap   rax
    mov     [tpkt + 2], rax
    lea     rdi, [tpkt]
    mov     esi, 14
    call    st_fp
    cmp     eax, 1009
    CHK     e, 5
    mov     rax, AG_MSG_MAX + 1
    bswap   rax
    mov     [tpkt + 2], rax
    lea     rdi, [tpkt]
    mov     esi, 14
    call    st_fp
    cmp     eax, 1009
    CHK     e, 6
    mov     rax, AG_MSG_MAX             ; the largest message is fine: the payload is just not there yet
    bswap   rax
    mov     [tpkt + 2], rax
    lea     rdi, [tpkt]
    mov     esi, 14
    call    st_fp
    test    eax, eax
    CHK     z, 7
    call    st_connect                  ; through the protocol: close status 1009, the client is gone
    test    rax, rax
    CHK     nz, 8
    mov     rbx, rax
    lea     rdi, [tpkt]
    mov     esi, 0x82
    mov     edx, AG_MSG_MAX + 1
    mov     ecx, 8
    xor     r8d, r8d
    call    st_build
    mov     rdi, rbx
    lea     rsi, [tpkt]
    mov     edx, eax
    call    st_feed
    cmp     dword [rbx + AG_CLIENT.state], AGS_FREE
    CHK     e, 9
    cmp     dword [rbx + AG_CLIENT.tx_len], 4
    CHK     e, 10
    cmp     dword [rbx + AG_CLIENT.tx], 0xF1030288      ; 88 02 03 F1: close, 1009
    CHK     e, 11
    lea     rdi, [t_log_big1]
    call    log_has
    cmp     eax, 1
    CHK     e, 12
    xor     eax, eax
.out:
    pop     rbx
    ret

; --- server frames: ws_hdr in the three length forms, and tx_frame / tx_reserve on a transmit buffer ---
st_frame_encode_lengths:
    push    rbx
    lea     rdi, [tpkt]                 ; 0 and 125: the 7-bit form
    mov     esi, 0x82
    xor     edx, edx
    call    ws_hdr
    lea     rcx, [tpkt]
    sub     rax, rcx
    cmp     rax, 2
    CHK     e, 1
    cmp     word [tpkt], 0x0082
    CHK     e, 2
    lea     rdi, [tpkt]
    mov     esi, 0x82
    mov     edx, 125
    call    ws_hdr
    lea     rcx, [tpkt]
    sub     rax, rcx
    cmp     rax, 2
    CHK     e, 3
    cmp     word [tpkt], 0x7D82
    CHK     e, 4
    lea     rdi, [tpkt]                 ; 126 and 65535: the 16-bit form
    mov     esi, 0x82
    mov     edx, 126
    call    ws_hdr
    lea     rcx, [tpkt]
    sub     rax, rcx
    cmp     rax, 4
    CHK     e, 5
    cmp     dword [tpkt], 0x7E007E82
    CHK     e, 6
    lea     rdi, [tpkt]
    mov     esi, 0x82
    mov     edx, 65535
    call    ws_hdr
    lea     rcx, [tpkt]
    sub     rax, rcx
    cmp     rax, 4
    CHK     e, 7
    cmp     dword [tpkt], 0xFFFF7E82
    CHK     e, 8
    lea     rdi, [tpkt]                 ; 65536: the 64-bit form
    mov     esi, 0x82
    mov     edx, 65536
    call    ws_hdr
    lea     rcx, [tpkt]
    sub     rax, rcx
    cmp     rax, 10
    CHK     e, 9
    cmp     word [tpkt], 0x7F82
    CHK     e, 10
    mov     rax, 0x0000010000000000     ; 00 00 00 00 00 01 00 00, read little-endian
    cmp     [tpkt + 2], rax
    CHK     e, 11
    call    st_connect                  ; frames queued for the browser
    test    rax, rax
    CHK     nz, 12
    mov     rbx, rax
    mov     rdi, rbx
    mov     esi, 0x82
    lea     rdx, [tpkt2]
    mov     ecx, 125
    call    tx_frame
    cmp     eax, 1
    CHK     e, 13
    mov     rdi, rbx
    mov     esi, 0x82
    lea     rdx, [tpkt2]
    mov     ecx, 126
    call    tx_frame
    cmp     eax, 1
    CHK     e, 14
    cmp     dword [rbx + AG_CLIENT.tx_len], 127 + 130
    CHK     e, 15
    mov     rdi, rbx                    ; the second frame starts behind the first, its header in the 16-bit form
    mov     esi, 1
    call    st_frame_at
    lea     rcx, [rbx + AG_CLIENT.tx + 127]
    cmp     rax, rcx
    CHK     e, 16
    cmp     dword [rax], 0x7E007E82
    CHK     e, 17
    mov     rdi, rbx                    ; a buffer without room takes nothing
    call    st_tx_clear
    mov     dword [rbx + AG_CLIENT.tx_len], AG_TX_SIZE - 10
    mov     rdi, rbx
    mov     esi, 0x82
    lea     rdx, [tpkt2]
    mov     ecx, 100
    call    tx_frame
    test    eax, eax
    CHK     z, 18
    cmp     dword [rbx + AG_CLIENT.tx_len], AG_TX_SIZE - 10
    CHK     e, 19
    mov     rax, 0x1122334455667788     ; ... unless a part of it was sent: the rest moves to the start
    mov     [rbx + AG_CLIENT.tx + 1000], rax
    mov     dword [rbx + AG_CLIENT.tx_off], 1000
    mov     dword [rbx + AG_CLIENT.tx_len], AG_TX_SIZE - 20
    mov     rdi, rbx
    mov     esi, 0x82
    lea     rdx, [tpkt2]
    mov     ecx, 100
    call    tx_frame
    cmp     eax, 1
    CHK     e, 20
    cmp     dword [rbx + AG_CLIENT.tx_off], 0
    CHK     e, 21
    cmp     dword [rbx + AG_CLIENT.tx_len], AG_TX_SIZE - 20 - 1000 + 102
    CHK     e, 22
    mov     rax, 0x1122334455667788
    cmp     [rbx + AG_CLIENT.tx], rax
    CHK     e, 23
    mov     rdi, rbx                    ; a frame that fills the buffer exactly fits, one byte more does not
    call    st_tx_clear
    mov     dword [rbx + AG_CLIENT.tx_len], AG_TX_SIZE - 102
    mov     rdi, rbx
    mov     esi, 0x82
    lea     rdx, [tpkt2]
    mov     ecx, 100
    call    tx_frame
    cmp     eax, 1
    CHK     e, 24
    cmp     dword [rbx + AG_CLIENT.tx_len], AG_TX_SIZE
    CHK     e, 25
    mov     rdi, rbx
    call    st_tx_clear
    mov     dword [rbx + AG_CLIENT.tx_len], AG_TX_SIZE - 101
    mov     rdi, rbx
    mov     esi, 0x82
    lea     rdx, [tpkt2]
    mov     ecx, 100
    call    tx_frame
    test    eax, eax
    CHK     z, 26
    mov     rdi, rbx                    ; a datagram of 2048 bytes from the network is framed in the 16-bit form,
    call    st_tx_clear                 ; one of 2049 bytes is dropped
    mov     rdi, rbx
    mov     rsi, T_PUB1
    mov     edx, AG_DGRAM_MAX
    call    st_udp_in
    cmp     dword [rbx + AG_CLIENT.tx_len], 4 + AG_MSG_MAX
    CHK     e, 27
    cmp     word [rbx + AG_CLIENT.tx], 0x7E82
    CHK     e, 28
    mov     rdi, rbx
    call    st_tx_clear
    mov     rdi, rbx
    mov     rsi, T_PUB1
    mov     edx, AG_DGRAM_MAX + 1
    call    st_udp_in
    cmp     dword [rbx + AG_CLIENT.tx_len], 0
    CHK     e, 29
    xor     eax, eax
.out:
    pop     rbx
    ret

; --- a good upgrade: in pieces, with a ping right behind it, in another letter case ---
st_http_upgrade_ok:
    push    rbx
    push    r12
    call    st_accept
    test    rax, rax
    CHK     nz, 1
    mov     rbx, rax
    mov     rdi, rbx                    ; the request in two pieces: nothing happens before the end of the head
    lea     rsi, [t_req_ok]
    mov     edx, 40
    call    st_feed
    cmp     dword [rbx + AG_CLIENT.state], AGS_HS
    CHK     e, 2
    cmp     dword [rbx + AG_CLIENT.tx_len], 0
    CHK     e, 3
    mov     rdi, rbx
    lea     rsi, [t_req_ok + 40]
    mov     edx, t_req_ok_len - 40
    call    st_feed
    cmp     dword [rbx + AG_CLIENT.state], AGS_OPEN
    CHK     e, 4
    cmp     dword [rbx + AG_CLIENT.port], AG_DEFAULT_LO
    CHK     e, 5
    cmp     dword [rbx + AG_CLIENT.rx_len], 0
    CHK     e, 6
    mov     eax, [now]
    cmp     [rbx + AG_CLIENT.last], eax
    CHK     e, 7
    cmp     dword [rbx + AG_CLIENT.tx_len], s_resp_101_len + AG_ACCEPT_LEN + 4
    CHK     e, 8
    lea     rdi, [rbx + AG_CLIENT.tx]   ; status line and headers, the accept value, the blank line
    lea     rsi, [s_resp_101]
    mov     ecx, s_resp_101_len
    call    st_same
    test    eax, eax
    CHK     nz, 9
    lea     rdi, [rbx + AG_CLIENT.tx + s_resp_101_len]
    lea     rsi, [t_acc_rfc]
    mov     ecx, AG_ACCEPT_LEN
    call    st_same
    test    eax, eax
    CHK     nz, 10
    cmp     dword [rbx + AG_CLIENT.tx + s_resp_101_len + AG_ACCEPT_LEN], 0x0A0D0A0D
    CHK     e, 11
    lea     rdi, [t_log_open1]
    call    log_has
    cmp     eax, 1
    CHK     e, 12
    call    st_accept                   ; a request with a ping right behind it in the same read
    test    rax, rax
    CHK     nz, 13
    mov     r12, rax
    lea     rdi, [tpkt2]
    lea     rsi, [t_req_ok]
    mov     ecx, t_req_ok_len
    rep movsb
    mov     esi, 0x89
    mov     edx, 5
    xor     ecx, ecx
    xor     r8d, r8d
    call    st_build                    ; rdi is behind the request
    lea     edx, [rax + t_req_ok_len]
    mov     rdi, r12
    lea     rsi, [tpkt2]
    call    st_feed
    cmp     dword [r12 + AG_CLIENT.state], AGS_OPEN
    CHK     e, 14
    cmp     dword [r12 + AG_CLIENT.rx_len], 0
    CHK     e, 15
    cmp     dword [r12 + AG_CLIENT.tx_len], s_resp_101_len + AG_ACCEPT_LEN + 4 + 2 + 5
    CHK     e, 16
    cmp     byte [r12 + AG_CLIENT.tx + s_resp_101_len + AG_ACCEPT_LEN + 4], 0x8A    ; the pong: 8A 05, the payload
    CHK     e, 17
    cmp     byte [r12 + AG_CLIENT.tx + s_resp_101_len + AG_ACCEPT_LEN + 5], 5
    CHK     e, 18
    lea     rdi, [r12 + AG_CLIENT.tx + s_resp_101_len + AG_ACCEPT_LEN + 6]
    xor     esi, esi
    mov     edx, 5
    call    st_pattern_ok
    test    eax, eax
    CHK     nz, 19
    call    st_accept                   ; letter case, blanks, a tab and a query
    test    rax, rax
    CHK     nz, 20
    mov     r12, rax
    mov     rdi, r12
    lea     rsi, [t_req_mixed]
    mov     edx, t_req_mixed_len
    call    st_feed
    cmp     dword [r12 + AG_CLIENT.state], AGS_OPEN
    CHK     e, 21
    lea     rdi, [r12 + AG_CLIENT.tx + s_resp_101_len]
    lea     rsi, [t_acc_rfc]
    mov     ecx, AG_ACCEPT_LEN
    call    st_same
    test    eax, eax
    CHK     nz, 22
    mov     rdi, r12                    ; a head of exactly AG_HTTP_MAX bytes is taken
    call    st_tx_clear
    call    st_accept
    test    rax, rax
    CHK     nz, 23
    mov     r12, rax
    mov     esi, AG_HTTP_MAX
    call    st_head
    mov     rdi, r12
    lea     rsi, [tpkt2]
    mov     edx, AG_HTTP_MAX
    call    st_feed
    cmp     dword [r12 + AG_CLIENT.state], AGS_OPEN
    CHK     e, 24
    xor     eax, eax
.out:
    pop     r12
    pop     rbx
    ret

; st_head(esi total): a good upgrade request of `total` bytes at tpkt2, padded with one X-Pad header.
st_head:
    push    rbx
    mov     ebx, esi
    lea     rdi, [tpkt2]
    lea     rsi, [t_req_ok]
    mov     ecx, t_req_ok_len - 2       ; without the blank line
    rep movsb
    lea     rsi, [t_xpad]
    mov     ecx, 7
    rep movsb
    mov     ecx, ebx
    sub     ecx, t_req_ok_len - 2 + 7 + 4
    mov     al, 'a'
    rep stosb
    mov     dword [rdi], 0x0A0D0A0D     ; the end of the header line, the blank line
    pop     rbx
    ret

; --- every one of the wrong requests is answered 400 and closed; a head that is too big is one of them ---
st_http_missing_key_400:
    push    rbx
    push    r12
    push    r13
    lea     r12, [t_bad_tab]
    xor     ebx, ebx                    ; requests so far
.next:
    cmp     qword [r12], 0
    je      .done
    call    st_accept
    test    rax, rax
    jnz     .got
    lea     eax, [rbx + 100]
    jmp     .out
.got:
    mov     r13, rax
    mov     rdi, rax
    mov     rsi, [r12]
    mov     rdx, [r12 + 8]
    call    st_feed
    cmp     dword [r13 + AG_CLIENT.state], AGS_FREE
    je      .closed
    lea     eax, [rbx + 100]            ; 100 + the request that was not refused
    jmp     .out
.closed:
    cmp     dword [r13 + AG_CLIENT.tx_len], s_resp_400_len
    je      .answer
    lea     eax, [rbx + 200]
    jmp     .out
.answer:
    lea     rdi, [r13 + AG_CLIENT.tx]
    lea     rsi, [s_resp_400]
    mov     ecx, s_resp_400_len
    call    st_same
    test    eax, eax
    jnz     .same
    lea     eax, [rbx + 300]
    jmp     .out
.same:
    add     r12, 16
    inc     ebx
    jmp     .next
.done:
    cmp     ebx, t_n_bad
    CHK     e, 1
    lea     rdi, [t_log_bad]            ; every one of them logged
    call    log_has
    cmp     eax, t_n_bad
    CHK     e, 2
    call    st_accept                   ; AG_HTTP_MAX bytes without the end of a head: too big. One byte less: wait.
    test    rax, rax
    CHK     nz, 3
    mov     r13, rax
    lea     rdi, [tpkt2]
    mov     al, 'A'
    mov     ecx, AG_HTTP_MAX
    rep stosb
    mov     rdi, r13
    lea     rsi, [tpkt2]
    mov     edx, AG_HTTP_MAX - 1
    call    st_feed
    cmp     dword [r13 + AG_CLIENT.state], AGS_HS
    CHK     e, 4
    mov     rdi, r13
    lea     rsi, [tpkt2]
    mov     edx, 1
    call    st_feed
    cmp     dword [r13 + AG_CLIENT.state], AGS_FREE
    CHK     e, 5
    cmp     dword [r13 + AG_CLIENT.tx_len], s_resp_400_len
    CHK     e, 6
    call    st_accept                   ; a good head one byte longer than that is too big as well
    test    rax, rax
    CHK     nz, 7
    mov     r13, rax
    mov     esi, AG_HTTP_MAX + 1
    call    st_head
    mov     rdi, r13
    lea     rsi, [tpkt2]
    mov     edx, AG_HTTP_MAX + 1
    call    st_feed
    cmp     dword [r13 + AG_CLIENT.state], AGS_FREE
    CHK     e, 8
    xor     eax, eax
.out:
    pop     r13
    pop     r12
    pop     rbx
    ret

; --- a new client may send to the relay, and to nothing else; messages are checked before they are used ---
st_allow_relay_only:
    push    rbx
    call    st_connect
    test    rax, rax
    CHK     nz, 1
    mov     rbx, rax
    call    st_sent_reset
    mov     rdi, rbx                    ; to the relay: sent on, the datagram intact
    mov     rsi, [relay_key]
    mov     edx, 40
    call    st_msg
    cmp     dword [sent_count], 1
    CHK     e, 2
    xor     edi, edi
    mov     rsi, [relay_key]
    mov     edx, 40
    call    st_cap_ok
    test    eax, eax
    CHK     nz, 3
    mov     rdi, rbx                    ; to a public endpoint nobody told the client about, to the relay's IP on
    mov     rsi, T_PUB1                 ; another port, to another IP on the relay's port, to a private address
    call    st_probe
    test    eax, eax
    CHK     z, 4
    mov     rdi, rbx
    mov     rsi, [relay_key]
    mov     rax, 1 << 32
    xor     rsi, rax
    call    st_probe
    test    eax, eax
    CHK     z, 5
    mov     rdi, rbx
    mov     rsi, [relay_key]
    xor     rsi, 1
    call    st_probe
    test    eax, eax
    CHK     z, 6
    mov     rdi, rbx
    mov     rsi, T_PRIV1
    call    st_probe
    test    eax, eax
    CHK     z, 7
    mov     rdi, rbx
    mov     rsi, [relay_key]
    call    st_probe                    ; (the relay again: the drops above did not close or break anything)
    test    eax, eax
    CHK     nz, 8
    lea     rdi, [tpkt]                 ; a message one byte too short for a NADDR, though what there is says "the
    mov     esi, 0x82                   ; relay": dropped
    mov     edx, 7
    mov     ecx, 16
    mov     r8, [relay_key]
    call    st_build
    call    st_sent_reset
    mov     rdi, rbx
    lea     rsi, [tpkt]
    mov     edx, eax
    call    st_feed
    cmp     dword [sent_count], 0
    CHK     e, 9
    mov     rdi, rbx                    ; exactly a NADDR: an empty datagram, sent
    mov     rsi, [relay_key]
    xor     edx, edx
    call    st_msg
    cmp     dword [sent_count], 1
    CHK     e, 10
    cmp     dword [cap_buf + 8], 0
    CHK     e, 11
    call    st_sent_reset
    mov     rdi, rbx                    ; the pad bytes of the NADDR do not matter
    mov     rsi, [relay_key]
    mov     rax, 0xBEEF
    shl     rax, 48
    or      rsi, rax
    mov     edx, 10
    call    st_msg
    cmp     dword [sent_count], 1
    CHK     e, 12
    xor     edi, edi
    mov     rsi, [relay_key]
    mov     edx, 10
    call    st_cap_ok
    test    eax, eax
    CHK     nz, 13
    cmp     dword [rbx + AG_CLIENT.state], AGS_OPEN
    CHK     e, 14
    mov     rdi, rbx                    ; a ping is answered with a pong that has its payload
    call    st_tx_clear
    mov     rdi, rbx
    call    st_ping
    cmp     dword [rbx + AG_CLIENT.tx_len], 4
    CHK     e, 15
    cmp     dword [rbx + AG_CLIENT.tx], 0x0A03028A     ; 8A 02, then the payload bytes 03 0A
    CHK     e, 16
    lea     rdi, [tpkt]                 ; a pong needs no answer and does not close
    mov     esi, 0x8A
    mov     edx, 3
    xor     ecx, ecx
    xor     r8d, r8d
    call    st_build
    mov     rdi, rbx
    lea     rsi, [tpkt]
    mov     edx, eax
    call    st_feed
    cmp     dword [rbx + AG_CLIENT.state], AGS_OPEN
    CHK     e, 17
    cmp     dword [rbx + AG_CLIENT.tx_len], 4
    CHK     e, 18
    xor     eax, eax
.out:
    pop     rbx
    ret

; --- the relay's RV_PEER teaches the client other_pub, when that is public, and nothing else ---
st_allow_learns_public_peer:
    push    rbx
    push    r12
    call    st_connect
    test    rax, rax
    CHK     nz, 1
    mov     rbx, rax
    mov     rdi, rbx                    ; nobody is known yet
    mov     rsi, T_PUB1
    call    st_probe
    test    eax, eax
    CHK     z, 2
    mov     rdi, rbx                    ; RV_PEER from the relay: other_pub public, other_lan private
    mov     rsi, [relay_key]
    mov     rdx, T_PUB1
    mov     rcx, T_PRIV1
    call    st_peer
    cmp     dword [rbx + AG_CLIENT.tx_len], 2 + 8 + 36  ; the browser gets the RV_PEER too: NADDR(relay) + datagram
    CHK     e, 3
    cmp     word [rbx + AG_CLIENT.tx], 0x2C82           ; 82, 44 bytes
    CHK     e, 4
    mov     rax, [relay_key]
    cmp     [rbx + AG_CLIENT.tx + 2], rax
    CHK     e, 5
    cmp     word [rbx + AG_CLIENT.tx + 2 + 8], RV_MAGIC
    CHK     e, 6
    mov     rdi, rbx
    mov     rsi, T_PUB1
    call    st_probe
    test    eax, eax
    CHK     nz, 7
    xor     edi, edi
    mov     rsi, T_PUB1
    mov     edx, 20
    call    st_cap_ok
    test    eax, eax
    CHK     nz, 8
    mov     rdi, rbx                    ; others stay closed: another public one, the private other_lan
    mov     rsi, T_PUB2
    call    st_probe
    test    eax, eax
    CHK     z, 9
    mov     rdi, rbx
    mov     rsi, T_PRIV1
    call    st_probe
    test    eax, eax
    CHK     z, 10
    mov     rdi, rbx                    ; the same RV_PEER again does not take another entry
    mov     rsi, [relay_key]
    mov     rdx, T_PUB1
    xor     ecx, ecx
    call    st_peer
    mov     rdi, rbx
    mov     rsi, [relay_key]
    mov     rdx, T_PUB1
    xor     ecx, ecx
    call    st_peer
    cmp     dword [rbx + AG_CLIENT.allow_n], 1
    CHK     e, 11
    mov     rdi, rbx                    ; an RV_PEER from anybody but the relay is not believed: another source IP,
    mov     rsi, T_PUB3                 ; and the relay's IP with another port
    mov     rdx, T_PUB2
    xor     ecx, ecx
    call    st_peer
    mov     rdi, rbx
    mov     rsi, [relay_key]
    mov     rax, 1 << 32
    xor     rsi, rax
    mov     rdx, T_PUB2
    xor     ecx, ecx
    call    st_peer
    mov     rdi, rbx
    mov     rsi, T_PUB2
    call    st_probe
    test    eax, eax
    CHK     z, 12
    xor     r12d, r12d                  ; a broken RV_PEER from the relay: RV_ROOM, another magic, another version,
.broken:                                ; one byte short
    mov     rdi, rbx
    mov     rsi, [relay_key]
    mov     rdx, T_PUB2
    mov     ecx, r12d
    call    st_peer_v
    mov     rdi, rbx
    mov     rsi, T_PUB2
    call    st_probe
    test    eax, eax
    jz      .broken_ok
    lea     eax, [r12 + 13]
    jmp     .out
.broken_ok:
    inc     r12d
    cmp     r12d, 4
    jb      .broken
    mov     rdi, rbx                    ; other_pub with port 0; other_lan public, other_pub private
    mov     rsi, [relay_key]
    mov     rdx, T_PUB2
    mov     edx, edx                    ; the key without its port: the ip alone
    xor     ecx, ecx
    call    st_peer
    mov     rdi, rbx
    mov     rsi, T_PUB2
    mov     esi, esi
    call    st_probe
    test    eax, eax
    CHK     z, 17
    mov     rdi, rbx
    mov     rsi, [relay_key]
    mov     rdx, T_PRIV1
    mov     rcx, T_PUB4
    call    st_peer
    mov     rdi, rbx
    mov     rsi, T_PUB4
    call    st_probe
    test    eax, eax
    CHK     z, 18
    mov     r12d, 10                    ; sixteen more fill the list and push out its least recently used entry (T_PUB1)
.fifo:
    mov     edi, r12d
    call    st_pubkey
    mov     rdx, rax
    mov     rdi, rbx
    mov     rsi, [relay_key]
    xor     ecx, ecx
    call    st_peer
    inc     r12d
    cmp     r12d, 26
    jb      .fifo
    cmp     dword [rbx + AG_CLIENT.allow_n], 16
    CHK     e, 19
    mov     rdi, rbx
    mov     rsi, T_PUB1
    call    st_probe
    test    eax, eax
    CHK     z, 20
    mov     edi, 10
    call    st_pubkey
    mov     rsi, rax
    mov     rdi, rbx
    call    st_probe
    test    eax, eax
    CHK     nz, 21
    mov     edi, 25
    call    st_pubkey
    mov     rsi, rax
    mov     rdi, rbx
    call    st_probe
    test    eax, eax
    CHK     nz, 22
    xor     eax, eax
.out:
    pop     r12
    pop     rbx
    ret

; --- ip_public on both sides of every boundary, then each of those endpoints as other_pub of an RV_PEER ---
st_allow_ignores_private_peer:
    push    rbx
    push    r12
    push    r13
    push    r14
    call    st_connect
    test    rax, rax
    CHK     nz, 1
    mov     rbx, rax
    lea     r12, [t_ip_rows]
    xor     r13d, r13d                  ; the row
.row:
    cmp     byte [r12 + 4], 0xFF
    je      .rows_done
    mov     edi, [r12]
    call    ip_public
    cmp     al, [r12 + 4]
    je      .classified
    lea     eax, [r13 + 100]            ; ip_public says otherwise about this row
    jmp     .out
.classified:
    mov     eax, [r12]                  ; the endpoint ip:27615 as other_pub
    mov     r14, NPORT(27615) << 32
    or      r14, rax
    mov     rdi, rbx
    mov     rsi, [relay_key]
    mov     rdx, r14
    xor     ecx, ecx
    call    st_peer
    mov     rdi, rbx
    mov     rsi, r14
    call    st_probe                    ; learned exactly when it is public
    cmp     al, [r12 + 4]
    je      .row_ok
    lea     eax, [r13 + 200]
    jmp     .out
.row_ok:
    add     r12, 5
    inc     r13d
    jmp     .row
.rows_done:
    xor     eax, eax
.out:
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; --- 262144 message bytes per second and direction, counted per client, a new second a new window ---
st_rate_cap_drops_excess:
    push    rbx
    push    r12
    push    r13
    call    st_connect
    test    rax, rax
    CHK     nz, 1
    mov     rbx, rax
    call    st_sent_reset
    xor     r12d, r12d                  ; 300 messages of 1008 bytes to the relay in the second 1000: 260 fit
.out_loop:
    mov     rdi, rbx
    mov     rsi, [relay_key]
    mov     edx, 1000
    call    st_msg
    inc     r12d
    cmp     r12d, 300
    jb      .out_loop
    cmp     dword [sent_count], 260
    CHK     e, 2
    mov     rdi, rbx                    ; the other direction has a budget of its own
    call    st_tx_clear
    mov     rdi, rbx
    mov     rsi, [relay_key]
    mov     edx, 100
    call    st_udp_in
    cmp     dword [rbx + AG_CLIENT.tx_len], 0
    CHK     ne, 3
    mov     edi, 1001                   ; a new second: a new window
    call    st_tick
    mov     rdi, rbx
    mov     rsi, [relay_key]
    mov     edx, 1000
    call    st_msg
    cmp     dword [sent_count], 261
    CHK     e, 4
    xor     r12d, r12d                  ; 300 datagrams of 1000 bytes from the network: 260 queued for the browser
    xor     r13d, r13d
.in_loop:
    mov     rdi, rbx
    call    st_tx_clear
    mov     rdi, rbx
    mov     rsi, T_PUB1
    mov     edx, 1000
    call    st_udp_in
    cmp     dword [rbx + AG_CLIENT.tx_len], 0
    je      .in_next
    inc     r13d
.in_next:
    inc     r12d
    cmp     r12d, 300
    jb      .in_loop
    cmp     r13d, 260
    CHK     e, 5
    mov     edi, 1002                   ; the window of the new second starts empty: 256 messages of 1024 bytes
    call    st_tick                     ; are exactly the budget, the next one (8 bytes) is not
    xor     r12d, r12d
    call    st_sent_reset
.exact:
    mov     rdi, rbx
    mov     rsi, [relay_key]
    mov     edx, 1016
    call    st_msg
    inc     r12d
    cmp     r12d, 256
    jb      .exact
    cmp     dword [sent_count], 256
    CHK     e, 6
    mov     rdi, rbx
    mov     rsi, [relay_key]
    xor     edx, edx
    call    st_msg
    cmp     dword [sent_count], 256
    CHK     e, 7
    xor     eax, eax
.out:
    pop     r13
    pop     r12
    pop     rbx
    ret

; --- 60 s without a frame close an open client (status 1001), a frame starts the 60 s again; a request that is not
; through in 10 s closes a connection ---
st_idle_timeout_closes:
    push    rbx
    call    st_connect                  ; client 1, open at second 1000
    test    rax, rax
    CHK     nz, 1
    mov     rbx, rax
    mov     edi, 1059                   ; 59 s: still there
    call    st_tick
    cmp     dword [rbx + AG_CLIENT.state], AGS_OPEN
    CHK     e, 2
    mov     edi, 1060                   ; 60 s: gone, told 1001 (going away)
    call    st_tick
    cmp     dword [rbx + AG_CLIENT.state], AGS_FREE
    CHK     e, 3
    cmp     dword [rbx + AG_CLIENT.tx_len], 4
    CHK     e, 4
    cmp     dword [rbx + AG_CLIENT.tx], 0xE9030288      ; 88 02 03 E9
    CHK     e, 5
    lea     rdi, [t_log_idle1]
    call    log_has
    cmp     eax, 1
    CHK     e, 6
    call    st_connect                  ; client 2, open at 1060
    test    rax, rax
    CHK     nz, 7
    mov     rbx, rax
    mov     edi, 1100                   ; a ping at 1100 starts the 60 s again
    call    st_tick
    mov     rdi, rbx
    call    st_ping
    mov     edi, 1159
    call    st_tick
    cmp     dword [rbx + AG_CLIENT.state], AGS_OPEN
    CHK     e, 8
    mov     edi, 1160
    call    st_tick
    cmp     dword [rbx + AG_CLIENT.state], AGS_FREE
    CHK     e, 9
    lea     rdi, [t_log_idle2]
    call    log_has
    cmp     eax, 1
    CHK     e, 10
    call    st_accept                   ; client 3: 10 s to deliver the request
    test    rax, rax
    CHK     nz, 11
    mov     rbx, rax
    mov     rdi, rbx
    lea     rsi, [t_req_ok]
    mov     edx, 8
    call    st_feed
    mov     edi, 1169
    call    st_tick
    cmp     dword [rbx + AG_CLIENT.state], AGS_HS
    CHK     e, 12
    mov     edi, 1170
    call    st_tick
    cmp     dword [rbx + AG_CLIENT.state], AGS_FREE
    CHK     e, 13
    cmp     dword [rbx + AG_CLIENT.tx_len], 0
    CHK     e, 14
    lea     rdi, [t_log_hs3]
    call    log_has
    cmp     eax, 1
    CHK     e, 15
    call    st_accept                   ; client 4: its request is 8 s late, the 60 s count from when it is through
    test    rax, rax
    CHK     nz, 16
    mov     rbx, rax
    mov     rdi, rbx
    lea     rsi, [t_req_ok]
    mov     edx, 8
    call    st_feed
    mov     edi, 1178
    call    st_tick
    mov     rdi, rbx
    lea     rsi, [t_req_ok + 8]
    mov     edx, t_req_ok_len - 8
    call    st_feed
    cmp     dword [rbx + AG_CLIENT.state], AGS_OPEN
    CHK     e, 17
    mov     edi, 1237
    call    st_tick
    cmp     dword [rbx + AG_CLIENT.state], AGS_OPEN
    CHK     e, 18
    mov     edi, 1238
    call    st_tick
    cmp     dword [rbx + AG_CLIENT.state], AGS_FREE
    CHK     e, 19
    xor     eax, eax
.out:
    pop     rbx
    ret

; --- the allow-list gives up its least recently used entry: use (a send to it, a datagram from it) and learning it
; again keep an entry, so sixteen new endpoints cannot push out the guest that is talking ---
st_allow_lru_keeps_active:
    push    rbx
    push    r12
    call    st_connect
    test    rax, rax
    CHK     nz, 1
    mov     rbx, rax
    mov     edi, 1                      ; the guest: 203.0.113.1
    call    st_pubkey
    mov     rdi, rbx
    mov     rsi, [relay_key]
    mov     rdx, rax
    xor     ecx, ecx
    call    st_peer
    xor     r12d, r12d
.join:                                  ; sixteen joiners (203.0.113.100 ...) and, in between, the guest talks: it sends
    lea     edi, [r12 + 100]            ; on the even turns and gets a datagram on the odd ones
    call    st_pubkey
    mov     rdi, rbx
    mov     rsi, [relay_key]
    mov     rdx, rax
    xor     ecx, ecx
    call    st_peer
    mov     edi, 1
    call    st_pubkey
    mov     rsi, rax
    mov     rdi, rbx
    test    r12d, 1
    jnz     .recv
    call    st_probe
    test    eax, eax
    jnz     .used
    mov     eax, 2                      ; the guest was cut off
    jmp     .out
.recv:
    mov     edx, 20
    call    st_udp_in
.used:
    inc     r12d
    cmp     r12d, 16
    jb      .join
    cmp     dword [rbx + AG_CLIENT.allow_n], 16
    CHK     e, 3
    mov     edi, 1                      ; the guest is still there, the oldest joiner went, the newest is in
    call    st_pubkey
    mov     rsi, rax
    mov     rdi, rbx
    call    st_probe
    test    eax, eax
    CHK     nz, 4
    mov     edi, 100
    call    st_pubkey
    mov     rsi, rax
    mov     rdi, rbx
    call    st_probe
    test    eax, eax
    CHK     z, 5
    mov     edi, 115
    call    st_pubkey
    mov     rsi, rax
    mov     rdi, rbx
    call    st_probe
    test    eax, eax
    CHK     nz, 6
    mov     edi, 101                    ; learning 101 again makes it the newest: the next endpoint takes 102's place
    call    st_pubkey
    mov     rdi, rbx
    mov     rsi, [relay_key]
    mov     rdx, rax
    xor     ecx, ecx
    call    st_peer
    mov     edi, 200
    call    st_pubkey
    mov     rdi, rbx
    mov     rsi, [relay_key]
    mov     rdx, rax
    xor     ecx, ecx
    call    st_peer
    mov     edi, 102
    call    st_pubkey
    mov     rsi, rax
    mov     rdi, rbx
    call    st_probe
    test    eax, eax
    CHK     z, 7
    mov     edi, 101
    call    st_pubkey
    mov     rsi, rax
    mov     rdi, rbx
    call    st_probe
    test    eax, eax
    CHK     nz, 8
    mov     edi, 200
    call    st_pubkey
    mov     rsi, rax
    mov     rdi, rbx
    call    st_probe
    test    eax, eax
    CHK     nz, 9
    cmp     dword [rbx + AG_CLIENT.allow_n], 16
    CHK     e, 10
    xor     eax, eax
.out:
    pop     r12
    pop     rbx
    ret

; --- a message counts for at least AG_MIN_COST bytes, in both directions: empty datagrams are not free ---
st_rate_min_cost_small_msgs:
    push    rbx
    push    r12
    call    st_connect
    test    rax, rax
    CHK     nz, 1
    mov     rbx, rax
    call    st_sent_reset
    xor     r12d, r12d                  ; 5000 empty datagrams (8 byte messages) to the relay: 262144 / 64 fit
.out_loop:
    mov     rdi, rbx
    mov     rsi, [relay_key]
    xor     edx, edx
    call    st_msg
    inc     r12d
    cmp     r12d, 5000
    jb      .out_loop
    cmp     dword [sent_count], AG_BUDGET / AG_MIN_COST
    CHK     e, 2
    mov     edi, 1001                   ; a new second: a new window
    call    st_tick
    mov     rdi, rbx
    mov     rsi, [relay_key]
    xor     edx, edx
    call    st_msg
    cmp     dword [sent_count], AG_BUDGET / AG_MIN_COST + 1
    CHK     e, 3
    mov     rdi, rbx
    call    st_tx_clear
    xor     r12d, r12d                  ; 5000 empty datagrams from the network: 262144 / 64 queued, 10 bytes each
.in_loop:
    mov     rdi, rbx
    mov     rsi, T_PUB1
    xor     edx, edx
    call    st_udp_in
    inc     r12d
    cmp     r12d, 5000
    jb      .in_loop
    cmp     dword [rbx + AG_CLIENT.tx_len], AG_BUDGET / AG_MIN_COST * 10
    CHK     e, 4
    xor     eax, eax
.out:
    pop     r12
    pop     rbx
    ret

; --- a new client gets the port after the last one handed out, wrapping at the top, not the lowest free one ---
st_port_round_robin:
    push    rbx
    call    st_connect
    test    rax, rax
    CHK     nz, 1
    mov     rbx, rax
    cmp     dword [rbx + AG_CLIENT.port], AG_DEFAULT_LO
    CHK     e, 2
    mov     rdi, rbx                    ; it goes away: its port is free again, and the next client still does not
    xor     esi, esi                    ; get it
    lea     rdx, [s_c_eof]
    call    client_close
    call    st_connect
    test    rax, rax
    CHK     nz, 3
    mov     rbx, rax
    cmp     dword [rbx + AG_CLIENT.port], AG_DEFAULT_LO + 1
    CHK     e, 4
    mov     dword [last_port], AG_DEFAULT_HI - 1
    call    st_connect
    test    rax, rax
    CHK     nz, 5
    cmp     dword [rax + AG_CLIENT.port], AG_DEFAULT_HI
    CHK     e, 6
    call    st_connect                  ; past the top: the bottom again
    test    rax, rax
    CHK     nz, 7
    cmp     dword [rax + AG_CLIENT.port], AG_DEFAULT_LO
    CHK     e, 8
    call    st_connect
    test    rax, rax
    CHK     nz, 9
    cmp     dword [rax + AG_CLIENT.port], AG_DEFAULT_LO + 1
    CHK     e, 10
    xor     eax, eax
.out:
    pop     rbx
    ret

; --- client addresses: AG_MAX_PER_ADDR open connections each, counted by the X-Forwarded-For address of the reverse
; proxy's clients, not by the proxy's own ---

; st_req_xff(rdi value zstr) -> eax length: a good upgrade request at tpkt2 with one more header, "X-Forwarded-For: value".
st_req_xff:
    push    rbx
    mov     rbx, rdi
    lea     rdi, [tpkt2]
    lea     rsi, [t_req_ok]
    mov     ecx, t_req_ok_len - 2       ; without the blank line
    rep movsb
    lea     rsi, [t_xff]
    mov     ecx, t_xff_len
    rep movsb
    mov     rsi, rbx
    call    copy_z
    mov     dword [rax], 0x0A0D0A0D     ; the end of the header line, the blank line
    add     rax, 4
    lea     rdx, [tpkt2]
    sub     rax, rdx
    pop     rbx
    ret

; st_open_xff(rdi value zstr, esi peer) -> rax the client that was accepted from peer (an address as AG_CLIENT.addr holds
; it) and sent a good upgrade request, in one read, with the header "X-Forwarded-For: value"; 0 when no slot was free.
st_open_xff:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    mov     r13d, esi
    call    st_accept
    test    rax, rax
    jz      .out
    mov     rbx, rax
    mov     [rbx + AG_CLIENT.addr], r13d
    mov     rdi, r12
    call    st_req_xff
    mov     rdi, rbx
    lea     rsi, [tpkt2]
    mov     edx, eax
    call    st_feed
    mov     rax, rbx
.out:
    pop     r13
    pop     r12
    pop     rbx
    ret

; st_xff_addr(rdi value zstr, esi peer) -> eax the address (AG_CLIENT.addr) of the client st_open_xff makes, 0 when it did
; not get in (no slot, answered 400 or 429).
st_xff_addr:
    call    st_open_xff
    test    rax, rax
    jz      .none
    cmp     dword [rax + AG_CLIENT.state], AGS_OPEN
    jne     .none
    mov     eax, [rax + AG_CLIENT.addr]
    ret
.none:
    xor     eax, eax
    ret

; --- AG_MAX_PER_ADDR clients from one X-Forwarded-For address get in; the next is answered 429 and closed, and another
; address, or the same one after a client left, is let in again ---
st_addr_limit_per_forwarded:
    push    rbx
    push    r12
    push    r13
    xor     r12d, r12d                  ; clients from 203.0.113.7 so far
    xor     r13d, r13d                  ; the first of them
.fill:
    lea     rdi, [t_xff_7]
    mov     esi, AG_PROXY_IP
    call    st_open_xff
    test    rax, rax
    jnz     .got
    lea     eax, [r12 + 100]            ; 100 + the client that found no slot
    jmp     .out
.got:
    cmp     dword [rax + AG_CLIENT.state], AGS_OPEN
    je      .open
    lea     eax, [r12 + 200]            ; 200 + the client that was not let in
    jmp     .out
.open:
    test    r12d, r12d
    jnz     .more
    mov     r13, rax
.more:
    inc     r12d
    cmp     r12d, AG_MAX_PER_ADDR
    jb      .fill
    lea     rdi, [t_xff_7]              ; one more from that address: 429, closed, logged
    mov     esi, AG_PROXY_IP
    call    st_open_xff
    test    rax, rax
    CHK     nz, 1
    mov     rbx, rax
    cmp     dword [rbx + AG_CLIENT.state], AGS_FREE
    CHK     e, 2
    cmp     dword [rbx + AG_CLIENT.tx_len], s_resp_429_len
    CHK     e, 3
    lea     rdi, [rbx + AG_CLIENT.tx]
    lea     rsi, [s_resp_429]
    mov     ecx, s_resp_429_len
    call    st_same
    test    eax, eax
    CHK     nz, 4
    lea     rdi, [t_log_many]
    call    log_has
    cmp     eax, 1
    CHK     e, 5
    lea     rdi, [t_xff_8]              ; another address has a count of its own
    mov     esi, AG_PROXY_IP
    call    st_open_xff
    test    rax, rax
    CHK     nz, 6
    cmp     dword [rax + AG_CLIENT.state], AGS_OPEN
    CHK     e, 7
    mov     rdi, r13                    ; one of the first eight goes away: its address has room for one more
    xor     esi, esi
    lea     rdx, [s_c_eof]
    call    client_close
    lea     rdi, [t_xff_7]
    mov     esi, AG_PROXY_IP
    call    st_open_xff
    test    rax, rax
    CHK     nz, 8
    cmp     dword [rax + AG_CLIENT.state], AGS_OPEN
    CHK     e, 9
    mov     rbx, rax                    ; that one goes away as well: seven are open, and one more has not finished its
    mov     rdi, rbx                    ; request (its address is theirs): it is no connection yet, so it does not count
    xor     esi, esi
    lea     rdx, [s_c_eof]
    call    client_close
    call    st_accept
    test    rax, rax
    CHK     nz, 10
    mov     dword [rax + AG_CLIENT.addr], T_IP(203, 0, 113, 7)
    mov     rdi, rax
    lea     rsi, [t_req_ok]
    mov     edx, 8
    call    st_feed                     ; (not the whole request: the client stays in its handshake)
    lea     rdi, [t_xff_7]
    mov     esi, AG_PROXY_IP
    call    st_open_xff
    test    rax, rax
    CHK     nz, 11
    cmp     dword [rax + AG_CLIENT.state], AGS_OPEN
    CHK     e, 12
    xor     eax, eax
.out:
    pop     r13
    pop     r12
    pop     rbx
    ret

; --- the X-Forwarded-For address is taken from the reverse proxy (peer 127.0.0.1) and from nobody else; of its list it
; is the last entry, the one the proxy added; an IPv6 address is a key of its own ---
st_addr_xff_trusted_from_loopback:
    push    rbx
    lea     rdi, [t_xff_list]           ; "1.2.3.4, 203.0.113.9"
    mov     esi, AG_PROXY_IP
    call    st_xff_addr
    cmp     eax, T_IP(203, 0, 113, 9)
    CHK     e, 1
    lea     rdi, [t_xff_9]              ; any other peer does not get to name its address: it keeps its own
    mov     esi, T_IP(198, 51, 100, 5)
    call    st_xff_addr
    cmp     eax, T_IP(198, 51, 100, 5)
    CHK     e, 2
    call    st_connect                  ; no header: the proxy's address
    test    rax, rax
    CHK     nz, 3
    cmp     dword [rax + AG_CLIENT.addr], AG_PROXY_IP
    CHK     e, 4
    lea     rdi, [t_xff_v6]             ; an IPv6 address is no IPv4 one: the hash of its text, the same on every client
    mov     esi, AG_PROXY_IP
    call    st_xff_addr
    mov     ebx, eax
    test    ebx, ebx
    CHK     nz, 5
    lea     rdi, [t_xff_v6]
    mov     esi, AG_PROXY_IP
    call    st_xff_addr
    cmp     eax, ebx
    CHK     e, 6
    cmp     eax, T_FNV_V6A
    CHK     e, 7
    lea     rdi, [t_xff_v6b]
    mov     esi, AG_PROXY_IP
    call    st_xff_addr
    cmp     eax, T_FNV_V6B
    CHK     e, 8
    lea     rdi, [t_xff_blanks]         ; blanks and a tab around the comma and the entries are no part of the address
    mov     esi, AG_PROXY_IP
    call    st_xff_addr
    cmp     eax, T_IP(203, 0, 113, 9)
    CHK     e, 9
    lea     rdi, [t_xff_port]           ; nor is a port
    mov     esi, AG_PROXY_IP
    call    st_xff_addr
    cmp     eax, T_IP(203, 0, 113, 9)
    CHK     e, 10
    xor     eax, eax
.out:
    pop     rbx
    ret

; --- two X-Forwarded-For headers are a bad request, like any other header that may come once ---
st_addr_duplicate_xff_400:
    push    rbx
    call    st_accept
    test    rax, rax
    CHK     nz, 1
    mov     rbx, rax
    mov     rdi, rbx
    lea     rsi, [t_req_xff2]
    mov     edx, t_req_xff2_len
    call    st_feed
    cmp     dword [rbx + AG_CLIENT.state], AGS_FREE
    CHK     e, 2
    cmp     dword [rbx + AG_CLIENT.tx_len], s_resp_400_len
    CHK     e, 3
    lea     rdi, [rbx + AG_CLIENT.tx]
    lea     rsi, [s_resp_400]
    mov     ecx, s_resp_400_len
    call    st_same
    test    eax, eax
    CHK     nz, 4
    lea     rdi, [t_log_bad]
    call    log_has
    cmp     eax, 1
    CHK     e, 5
    xor     eax, eax
.out:
    pop     rbx
    ret
