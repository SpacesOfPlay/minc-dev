// dns.mc — a DNS stub resolver for A and AAAA records.
//
// net_resolve4 and net_resolve6 use it on Linux, where name lookup is
// otherwise libc's. It reads the sources of glibc's default
// nsswitch.conf line "hosts: files dns": /etc/hosts, then the servers,
// search list and options of /etc/resolv.conf. mDNS, LDAP and NIS host
// lists are libc's; a program that needs them declares getaddrinfo.
//
// The message codec and the text parsers run on every target; the
// lookups run on Linux.
//
// A reply counts when it comes from the server asked (the socket is
// connected), carries the query's random ID and repeats its question.
// Names in the answer section are stepped over and never followed, so a
// compression pointer cannot loop.

const u16 DNS_TYPE_A = 1;
const u16 DNS_TYPE_CNAME = 5;
const u16 DNS_TYPE_AAAA = 28;

// Results of dns_parse_reply and the lookups below zero.
const i32 DNS_BAD = -1;        // not a reply to the query, or malformed
const i32 DNS_NXDOMAIN = -2;   // the name does not exist
const i32 DNS_TRUNCATED = -3;  // the reply did not fit; ask over TCP
const i32 DNS_FAIL = -4;       // the server failed, refused or is unreachable
const i32 DNS_TIMEOUT = -5;

struct DnsServer {
    u8[16] addr;     // IPv4 in the first 4 bytes
    bool v6;
    u16 port;
}

struct DnsConfig {
    DnsServer[3] servers;
    i32 nservers;
    u8[256] search;  // the search domains, each ending in a NUL
    i32 search_len;
    i32 nsearch;
    i32 ndots;
    i32 timeout_ms;  // per server and attempt
    i32 attempts;
}

private bool _dns_space(u8 c) { return c == ' ' || c == '\t' || c == '\r'; }
private u8 _dns_lower(u8 c) { return c >= 'A' && c <= 'Z' ? cast(u8, c + 32) : c; }

private i32 _dns_hex(u8 c) {
    if c >= '0' && c <= '9' { return cast(i32, c) - 48; }
    if c >= 'a' && c <= 'f' { return cast(i32, c) - 87; }
    if c >= 'A' && c <= 'F' { return cast(i32, c) - 55; }
    return -1;
}

private i32 _dns_u16(u8* p, i32 at) { return (cast(i32, p[at]) << 8) | cast(i32, p[at + 1]); }

private bool _dns_word_is(u8* p, i32 len, u8* lit) {
    i32 i = 0;
    while i < len && lit[i] != 0 && p[i] == lit[i] { i++; }
    return i == len && lit[i] == 0;
}

private bool _dns_name_eq(u8* a, i32 alen, u8* b, i32 blen) {
    if alen > 0 && a[alen - 1] == '.' { alen--; }
    if blen > 0 && b[blen - 1] == '.' { blen--; }
    if alen != blen { return false; }
    for i32 i = 0; i < alen; i++ {
        if _dns_lower(a[i]) != _dns_lower(b[i]) { return false; }
    }
    return true;
}

// A non-negative decimal number of at most 6 digits, or -1.
private i32 _dns_num(u8* p, i32 len) {
    if len <= 0 || len > 6 { return -1; }
    i32 v = 0;
    for i32 i = 0; i < len; i++ {
        if p[i] < '0' || p[i] > '9' { return -1; }
        v = v * 10 + cast(i32, p[i]) - 48;
    }
    return v;
}

// The next word of a line from `*pos`: its start, or -1 at the end of
// the line or at a comment.
private i32 _dns_word(u8* p, i32 len, i32* pos, i32* wlen) {
    i32 i = *pos;
    while i < len && _dns_space(p[i]) { i++; }
    if i >= len || p[i] == '#' || p[i] == ';' { *pos = len; return -1; }
    i32 s = i;
    while i < len && !_dns_space(p[i]) { i++; }
    *pos = i;
    *wlen = i - s;
    return s;
}

// Dotted-quad text, four decimal parts of 0..255, as 4 bytes in
// network order.
bool dns_parse_ipv4(u8* s, i32 len, u8* out) {
    i32 part = 0;
    i32 val = 0;
    i32 digits = 0;
    for i32 i = 0; i <= len; i++ {
        if i == len || s[i] == '.' {
            if digits == 0 || part > 3 { return false; }
            out[part] = cast(u8, val);
            part++;
            val = 0;
            digits = 0;
            continue;
        }
        if s[i] < '0' || s[i] > '9' { return false; }
        val = val * 10 + cast(i32, s[i]) - 48;
        digits++;
        if digits > 3 || val > 255 { return false; }
    }
    return part == 4;
}

// IPv6 text (RFC 4291: up to eight hex groups, one "::", a dotted-quad
// tail) as 16 bytes. A zone ("%eth0") ends the address.
bool dns_parse_ipv6(u8* s, i32 len, u8* out) {
    for i32 k = 0; k < len; k++ {
        if s[k] == '%' { len = k; break; }
    }
    u16[8] g;
    i32 ng = 0;
    i32 gap = -1;
    i32 i = 0;
    if len >= 2 && s[0] == ':' && s[1] == ':' {
        gap = 0;
        i = 2;
    } else if len == 0 || s[0] == ':' {
        return false;
    }
    while i < len {
        i32 j = i;
        while j < len && s[j] != ':' && s[j] != '.' { j++; }
        if j < len && s[j] == '.' {
            u8[4] q;
            if ng > 6 || !dns_parse_ipv4(s + i, len - i, &q[0]) { return false; }
            g[ng] = cast(u16, (cast(u32, q[0]) << 8) | cast(u32, q[1]));
            g[ng + 1] = cast(u16, (cast(u32, q[2]) << 8) | cast(u32, q[3]));
            ng = ng + 2;
            break;
        }
        if j == i || j - i > 4 || ng >= 8 { return false; }
        u32 v = 0;
        for i32 k = i; k < j; k++ {
            i32 d = _dns_hex(s[k]);
            if d < 0 { return false; }
            v = v * 16 + cast(u32, d);
        }
        g[ng] = cast(u16, v);
        ng++;
        i = j;
        if i == len { break; }
        i++;
        if i < len && s[i] == ':' {
            if gap >= 0 { return false; }
            gap = ng;
            i++;
        } else if i == len {
            return false;
        }
    }
    if gap < 0 && ng != 8 { return false; }
    if gap >= 0 && ng > 7 { return false; }
    u16[8] r;
    if gap < 0 {
        for i32 k = 0; k < 8; k++ { r[k] = g[k]; }
    } else {
        i32 fill = 8 - ng;
        for i32 k = 0; k < gap; k++ { r[k] = g[k]; }
        for i32 k = gap; k < gap + fill; k++ { r[k] = 0; }
        for i32 k = gap; k < ng; k++ { r[k + fill] = g[k]; }
    }
    for i32 k = 0; k < 8; k++ {
        out[2 * k] = cast(u8, r[k] >> 8);
        out[2 * k + 1] = cast(u8, r[k] & 0xFF);
    }
    return true;
}

// --- resolv.conf -----------------------------------------------------

// No servers yet; ndots 1, 5 s per try, 2 attempts, as glibc.
void dns_config_default(DnsConfig* c) {
    memset(c, 0, sizeof(DnsConfig));
    c.ndots = 1;
    c.timeout_ms = 5000;
    c.attempts = 2;
}

private void _dns_config_line(DnsConfig* c, u8* p, i32 len) {
    i32 pos = 0;
    i32 wl = 0;
    i32 w = _dns_word(p, len, &pos, &wl);
    if w < 0 { return; }
    if _dns_word_is(p + w, wl, "nameserver") {
        w = _dns_word(p, len, &pos, &wl);
        if w < 0 || c.nservers >= 3 { return; }
        // A parse that fails has written part of the address.
        u8[16] a;
        bool v6 = false;
        if !dns_parse_ipv4(p + w, wl, &a[0]) {
            if !dns_parse_ipv6(p + w, wl, &a[0]) { return; }
            v6 = true;
        }
        DnsServer* s = &c.servers[c.nservers];
        memcpy(&s.addr[0], &a[0], 16);
        s.v6 = v6;
        s.port = 53;
        c.nservers++;
    } else if _dns_word_is(p + w, wl, "search") || _dns_word_is(p + w, wl, "domain") {
        // The last search or domain line counts; domain names one.
        bool one = _dns_word_is(p + w, wl, "domain");
        c.search_len = 0;
        c.nsearch = 0;
        while c.nsearch < 6 {
            w = _dns_word(p, len, &pos, &wl);
            if w < 0 { break; }
            if wl > 0 && p[w + wl - 1] == '.' { wl--; }
            if wl == 0 || c.search_len + wl + 1 > 256 { continue; }
            memcpy(&c.search[c.search_len], p + w, wl);
            c.search[c.search_len + wl] = 0;
            c.search_len = c.search_len + wl + 1;
            c.nsearch++;
            if one { break; }
        }
    } else if _dns_word_is(p + w, wl, "options") {
        while true {
            w = _dns_word(p, len, &pos, &wl);
            if w < 0 { break; }
            u8* o = p + w;
            if wl > 6 && _dns_word_is(o, 6, "ndots:") {
                i32 v = _dns_num(o + 6, wl - 6);
                if v >= 0 { c.ndots = v > 15 ? 15 : v; }
            } else if wl > 8 && _dns_word_is(o, 8, "timeout:") {
                i32 v = _dns_num(o + 8, wl - 8);
                if v >= 0 { c.timeout_ms = (v < 1 ? 1 : (v > 30 ? 30 : v)) * 1000; }
            } else if wl > 9 && _dns_word_is(o, 9, "attempts:") {
                i32 v = _dns_num(o + 9, wl - 9);
                if v >= 0 { c.attempts = v < 1 ? 1 : (v > 5 ? 5 : v); }
            }
        }
    }
}

// The lines of resolv.conf(5) the resolver reads: nameserver (three at
// most), search and domain, and options ndots:, timeout: and attempts:.
// With no nameserver line the server is 127.0.0.1, as glibc's.
void dns_config_parse(DnsConfig* c, u8* text, i32 len) {
    i32 i = 0;
    while i < len {
        i32 e = i;
        while e < len && text[e] != '\n' { e++; }
        _dns_config_line(c, text + i, e - i);
        i = e + 1;
    }
    if c.nservers == 0 {
        DnsServer* s = &c.servers[0];
        s.addr[0] = 127;
        s.addr[3] = 1;
        s.v6 = false;
        s.port = 53;
        c.nservers = 1;
    }
}

// --- hosts -----------------------------------------------------------

// One line of a hosts(5) file: true, with the address in `out`, when its
// address has the family asked and the line lists `name`.
bool dns_hosts_line(u8* p, i32 len, u8* name, i32 nlen, bool v6, u8* out) {
    i32 pos = 0;
    i32 wl = 0;
    i32 w = _dns_word(p, len, &pos, &wl);
    if w < 0 { return false; }
    u8[16] a;
    bool ok = v6 ? dns_parse_ipv6(p + w, wl, &a[0]) : dns_parse_ipv4(p + w, wl, &a[0]);
    if !ok { return false; }
    while true {
        w = _dns_word(p, len, &pos, &wl);
        if w < 0 { return false; }
        if _dns_name_eq(p + w, wl, name, nlen) {
            memcpy(out, &a[0], v6 ? 16 : 4);
            return true;
        }
    }
    return false;
}

// The first line of hosts-file text that gives `name` an address of the
// family asked.
bool dns_hosts_text(u8* text, i32 len, u8* name, i32 nlen, bool v6, u8* out) {
    i32 i = 0;
    while i < len {
        i32 e = i;
        while e < len && text[e] != '\n' { e++; }
        if dns_hosts_line(text + i, e - i, name, nlen, v6, out) { return true; }
        i = e + 1;
    }
    return false;
}

// --- messages --------------------------------------------------------

// The query for `name` (labels between dots, a final dot optional) and
// `qtype`, recursion desired, in `out`. Returns its length, or -1 for a
// name DNS cannot carry.
i32 dns_build_query(u8* out, i32 cap, u16 id, u8* name, i32 nlen, u16 qtype) {
    if nlen > 0 && name[nlen - 1] == '.' { nlen--; }
    if nlen == 0 || nlen > 253 || cap < 12 + nlen + 2 + 4 { return -1; }
    memset(out, 0, 12);
    out[0] = cast(u8, id >> 8);
    out[1] = cast(u8, id & 0xFF);
    out[2] = 0x01;                 // RD
    out[5] = 1;                    // one question
    i32 o = 12;
    i32 ls = 0;
    for i32 i = 0; i <= nlen; i++ {
        if i < nlen && name[i] != '.' { continue; }
        i32 l = i - ls;
        if l == 0 || l > 63 { return -1; }
        out[o] = cast(u8, l);
        memcpy(out + o + 1, name + ls, l);
        o = o + 1 + l;
        ls = i + 1;
    }
    out[o] = 0;
    out[o + 1] = cast(u8, qtype >> 8);
    out[o + 2] = cast(u8, qtype & 0xFF);
    out[o + 3] = 0;
    out[o + 4] = 1;                // class IN
    return o + 5;
}

// The end of the name at `at`, or -1. A compression pointer ends it.
private i32 _dns_skip_name(u8* p, i32 len, i32 at) {
    while at < len {
        i32 l = cast(i32, p[at]);
        if l == 0 { return at + 1; }
        if (l & 0xC0) == 0xC0 { return at + 2 <= len ? at + 2 : -1; }
        if (l & 0xC0) != 0 { return -1; }
        at = at + 1 + l;
    }
    return -1;
}

// The reply `p` to the query `q`: the addresses of the query's type from
// the answer section in `out` (4 or 16 bytes each, at most `max`) and
// their count, 0 when the name has none, or a DNS_* result. CNAME
// records are stepped over: the server has followed them.
i32 dns_parse_reply(u8* p, i32 len, u8* q, i32 qlen, u8* out, i32 max) {
    if len < 12 || qlen < 17 { return DNS_BAD; }
    if p[0] != q[0] || p[1] != q[1] { return DNS_BAD; }
    i32 flags = _dns_u16(p, 2);
    if (flags & 0x8000) == 0 || (flags & 0x7800) != 0 { return DNS_BAD; }
    if _dns_u16(p, 4) != 1 { return DNS_BAD; }
    i32 qn = qlen - 12;
    if 12 + qn > len { return DNS_BAD; }
    for i32 i = 0; i < qn - 4; i++ {
        if _dns_lower(p[12 + i]) != _dns_lower(q[12 + i]) { return DNS_BAD; }
    }
    for i32 i = qn - 4; i < qn; i++ {
        if p[12 + i] != q[12 + i] { return DNS_BAD; }
    }
    if (flags & 0x0200) != 0 { return DNS_TRUNCATED; }
    i32 rcode = flags & 0xF;
    if rcode == 3 { return DNS_NXDOMAIN; }
    if rcode != 0 { return DNS_FAIL; }
    i32 qtype = _dns_u16(q, qlen - 4);
    i32 sz = qtype == cast(i32, DNS_TYPE_AAAA) ? 16 : 4;
    i32 an = _dns_u16(p, 6);
    i32 at = 12 + qn;
    i32 n = 0;
    for i32 k = 0; k < an; k++ {
        at = _dns_skip_name(p, len, at);
        if at < 0 || at + 10 > len { return DNS_BAD; }
        i32 rtype = _dns_u16(p, at);
        i32 rclass = _dns_u16(p, at + 2);
        i32 rdlen = _dns_u16(p, at + 8);
        at = at + 10;
        if at + rdlen > len { return DNS_BAD; }
        if rtype == qtype && rclass == 1 && rdlen == sz && n < max {
            memcpy(out + n * sz, p + at, sz);
            n++;
        }
        at = at + rdlen;
    }
    return n;
}

// --- lookups (Linux) -------------------------------------------------

when os(linux) {
    private const i32 _DNS_AF_INET = 2;
    private const i32 _DNS_AF_INET6 = 10;
    private const i32 _DNS_SOCK_STREAM = 1;
    private const i32 _DNS_SOCK_DGRAM = 2;
    private const i32 _DNS_SOCK_NONBLOCK = 0x800;
    private const i32 _DNS_SOCK_CLOEXEC = 0x80000;
    private const i32 _DNS_EINTR = 4;
    private const i32 _DNS_EAGAIN = 11;
    private const i32 _DNS_EINPROGRESS = 115;
    private const i16 _DNS_POLLIN = 0x0001;
    private const i16 _DNS_POLLOUT = 0x0004;

    private struct _DnsPollFd {
        i32 fd;
        i16 events;
        i16 revents;
    }

    // A file read line by line through a 4 KB window. A line longer than
    // the window is skipped.
    private struct _DnsLines {
        i64 fd;
        u8[4096] buf;
        i32 len;
        i32 at;
        bool eof;
        bool skipping;
    }

    private bool _dns_next_line(_DnsLines* r, u8** line, i32* llen) {
        while true {
            i32 nl = -1;
            for i32 i = r.at; i < r.len; i++ {
                if r.buf[i] == '\n' { nl = i; break; }
            }
            if nl >= 0 {
                i32 s = r.at;
                r.at = nl + 1;
                if r.skipping { r.skipping = false; continue; }
                *line = &r.buf[s];
                *llen = nl - s;
                return true;
            }
            if r.eof {
                if r.at >= r.len || r.skipping { return false; }
                *line = &r.buf[r.at];
                *llen = r.len - r.at;
                r.at = r.len;
                return true;
            }
            i32 keep = r.len - r.at;
            for i32 k = 0; k < keep; k++ { r.buf[k] = r.buf[r.at + k]; }
            r.len = keep;
            r.at = 0;
            if r.len == 4096 {
                r.len = 0;
                r.skipping = true;
            }
            i32 n = read(r.fd, &r.buf[r.len], 4096 - r.len);
            if n <= 0 { r.eof = true; } else { r.len = r.len + n; }
        }
        return false;
    }

    // The resolver's settings from a resolv.conf file, or the defaults
    // and 127.0.0.1 when it cannot be read. False when it cannot.
    bool dns_config_load(DnsConfig* c, u8* path) {
        dns_config_default(c);
        _DnsLines* r = new(_DnsLines);
        if r == null { dns_config_parse(c, null, 0); return false; }
        defer free(r);
        r.fd = open(path, 0);
        if r.fd < 0 { dns_config_parse(c, null, 0); return false; }
        u8* line;
        i32 llen = 0;
        while _dns_next_line(r, &line, &llen) { _dns_config_line(c, line, llen); }
        close(r.fd);
        dns_config_parse(c, null, 0);
        return true;
    }

    // The address a hosts(5) file gives `name`, as dns_hosts_text.
    bool dns_hosts_find(u8* path, u8* name, i32 nlen, bool v6, u8* out) {
        _DnsLines* r = new(_DnsLines);
        if r == null { return false; }
        defer free(r);
        r.fd = open(path, 0);
        if r.fd < 0 { return false; }
        u8* line;
        i32 llen = 0;
        bool found = false;
        while !found && _dns_next_line(r, &line, &llen) {
            found = dns_hosts_line(line, llen, name, nlen, v6, out);
        }
        close(r.fd);
        return found;
    }

    private i32 _dns_sockaddr(DnsServer* s, u8* sa) {
        memset(sa, 0, 28);
        sa[2] = cast(u8, s.port >> 8);
        sa[3] = cast(u8, s.port & 0xFF);
        if s.v6 {
            sa[0] = cast(u8, _DNS_AF_INET6);
            memcpy(sa + 8, &s.addr[0], 16);
            return 28;
        }
        sa[0] = cast(u8, _DNS_AF_INET);
        memcpy(sa + 4, &s.addr[0], 4);
        return 16;
    }

    // 1 when `fd` is ready for `events` before `deadline` (a qpc time),
    // 0 when the time runs out, or a negative error.
    private i32 _dns_wait(i32 fd, i16 events, i64 deadline) {
        while true {
            i64 left = (deadline - qpc()) * 1000 / qpf();
            if left <= 0 { return 0; }
            _DnsPollFd pf;
            pf.fd = fd;
            pf.events = events;
            pf.revents = 0;
            i64[2] ts;
            ts[0] = left / 1000;
            ts[1] = (left % 1000) * 1000000;
            i32 r = sys_ppoll(&pf, 1, &ts[0], null);
            if r == -_DNS_EINTR { continue; }
            return r > 0 ? 1 : r;
        }
        return 0;
    }

    private u16 _dns_id() {
        u8[2] b;
        i64 fd = open("/dev/urandom", 0);
        if fd >= 0 {
            i32 n = read(fd, &b[0], 2);
            close(fd);
            if n == 2 { return cast(u16, (cast(u32, b[0]) << 8) | cast(u32, b[1])); }
        }
        return cast(u16, cast(u64, qpc()) & 0xFFFF);
    }

    private i32 _dns_udp(DnsServer* s, u8* q, i32 qlen, u8* out, i32 max, i64 deadline) {
        u8[28] sa;
        i32 salen = _dns_sockaddr(s, &sa[0]);
        i32 fd = sys_socket(s.v6 ? _DNS_AF_INET6 : _DNS_AF_INET, _DNS_SOCK_DGRAM | _DNS_SOCK_CLOEXEC, 0);
        if fd < 0 { return DNS_FAIL; }
        defer close(fd);
        if sys_connect(fd, &sa[0], salen) != 0 { return DNS_FAIL; }
        if sys_sendto(fd, q, qlen, 0, null, 0) != qlen { return DNS_FAIL; }
        noinit u8[4096] buf;
        while true {
            i32 w = _dns_wait(fd, _DNS_POLLIN, deadline);
            if w == 0 { return DNS_TIMEOUT; }
            if w < 0 { return DNS_FAIL; }
            i64 n = sys_recvfrom(fd, &buf[0], 4096, 0, null, null);
            if n == -_DNS_EINTR || n == -_DNS_EAGAIN { continue; }
            if n < 0 { return DNS_FAIL; }
            i32 r = dns_parse_reply(&buf[0], cast(i32, n), q, qlen, out, max);
            if r != DNS_BAD { return r; }
        }
        return DNS_FAIL;
    }

    // Reads exactly `len` bytes from the non-blocking `fd`.
    private bool _dns_read_all(i32 fd, u8* p, i32 len, i64 deadline) {
        i32 got = 0;
        while got < len {
            i64 n = sys_recvfrom(fd, p + got, len - got, 0, null, null);
            if n > 0 { got = got + cast(i32, n); continue; }
            if n == 0 { return false; }
            if n != -_DNS_EAGAIN && n != -_DNS_EINTR { return false; }
            if _dns_wait(fd, _DNS_POLLIN, deadline) != 1 { return false; }
        }
        return true;
    }

    private i32 _dns_tcp(DnsServer* s, u8* q, i32 qlen, u8* out, i32 max, i64 deadline) {
        u8[28] sa;
        i32 salen = _dns_sockaddr(s, &sa[0]);
        i32 fd = sys_socket(s.v6 ? _DNS_AF_INET6 : _DNS_AF_INET,
                            _DNS_SOCK_STREAM | _DNS_SOCK_NONBLOCK | _DNS_SOCK_CLOEXEC, 0);
        if fd < 0 { return DNS_FAIL; }
        defer close(fd);
        i32 c = sys_connect(fd, &sa[0], salen);
        if c != 0 {
            if c != -_DNS_EINPROGRESS { return DNS_FAIL; }
            i32 w = _dns_wait(fd, _DNS_POLLOUT, deadline);
            if w == 0 { return DNS_TIMEOUT; }
            i32 err = 0;
            i32 elen = 4;
            if w < 0 || sys_getsockopt(fd, 1, 4, &err, &elen) != 0 || err != 0 { return DNS_FAIL; }
        }
        noinit u8[514] msg;
        msg[0] = cast(u8, qlen >> 8);
        msg[1] = cast(u8, qlen & 0xFF);
        memcpy(&msg[2], q, qlen);
        i32 sent = 0;
        while sent < qlen + 2 {
            i64 n = sys_sendto(fd, &msg[sent], qlen + 2 - sent, 0x4000, null, 0);   // MSG_NOSIGNAL
            if n > 0 { sent = sent + cast(i32, n); continue; }
            if n != -_DNS_EAGAIN && n != -_DNS_EINTR { return DNS_FAIL; }
            if _dns_wait(fd, _DNS_POLLOUT, deadline) != 1 { return DNS_TIMEOUT; }
        }
        u8[2] lb;
        if !_dns_read_all(fd, &lb[0], 2, deadline) { return DNS_FAIL; }
        i32 rlen = (cast(i32, lb[0]) << 8) | cast(i32, lb[1]);
        u8* rep = alloc<u8>(rlen + 1);
        if rep == null { return DNS_FAIL; }
        defer free(rep);
        if !_dns_read_all(fd, rep, rlen, deadline) { return DNS_FAIL; }
        i32 r = dns_parse_reply(rep, rlen, q, qlen, out, max);
        return r == DNS_TRUNCATED ? DNS_FAIL : r;
    }

    // One query to one server: over UDP, then TCP when the reply did not
    // fit.
    i32 dns_query(DnsServer* s, u8* q, i32 qlen, u8* out, i32 max, i32 timeout_ms) {
        i64 deadline = qpc() + cast(i64, timeout_ms) * qpf() / 1000;
        i32 r = _dns_udp(s, q, qlen, out, max, deadline);
        if r != DNS_TRUNCATED { return r; }
        return _dns_tcp(s, q, qlen, out, max, qpc() + cast(i64, timeout_ms) * qpf() / 1000);
    }

    // One name, as given: each attempt asks the servers in turn until one
    // answers.
    private i32 _dns_lookup_name(DnsConfig* c, u8* name, i32 nlen, u16 qtype, u8* out, i32 max) {
        u8[272] q;
        i32 qlen = dns_build_query(&q[0], 272, _dns_id(), name, nlen, qtype);
        if qlen < 0 { return DNS_BAD; }
        i32 r = DNS_TIMEOUT;
        for i32 a = 0; a < c.attempts; a++ {
            for i32 i = 0; i < c.nservers; i++ {
                r = dns_query(&c.servers[i], &q[0], qlen, out, max, c.timeout_ms);
                if r >= 0 || r == DNS_NXDOMAIN { return r; }
            }
        }
        return r;
    }

    // The addresses of `qtype` for `name` in `out` (4 or 16 bytes each, at
    // most `max`), and their count; 0 when there are none. A name with
    // fewer than ndots dots tries the search domains first, one with
    // ndots or more tries itself first, and one ending in a dot only
    // itself.
    i32 dns_lookup(DnsConfig* c, u8* name, u16 qtype, u8* out, i32 max) {
        i32 nlen = 0;
        while name[nlen] != 0 { nlen++; }
        if nlen == 0 || nlen > 253 || max <= 0 { return 0; }
        if name[nlen - 1] == '.' || c.nsearch == 0 {
            i32 r = _dns_lookup_name(c, name, nlen, qtype, out, max);
            return r > 0 ? r : 0;
        }
        i32 dots = 0;
        for i32 i = 0; i < nlen; i++ {
            if name[i] == '.' { dots++; }
        }
        bool first = dots >= c.ndots;
        if first {
            i32 r = _dns_lookup_name(c, name, nlen, qtype, out, max);
            if r > 0 { return r; }
        }
        u8[256] cand;
        i32 at = 0;
        for i32 k = 0; k < c.nsearch; k++ {
            i32 dl = 0;
            while c.search[at + dl] != 0 { dl++; }
            if nlen + 1 + dl <= 253 {
                memcpy(&cand[0], name, nlen);
                cand[nlen] = '.';
                memcpy(&cand[nlen + 1], &c.search[at], dl);
                i32 r = _dns_lookup_name(c, &cand[0], nlen + 1 + dl, qtype, out, max);
                if r > 0 { return r; }
            }
            at = at + dl + 1;
        }
        if !first {
            i32 r = _dns_lookup_name(c, name, nlen, qtype, out, max);
            if r > 0 { return r; }
        }
        return 0;
    }
}
