/*
 * The load that a server of hw can take: many clients that ask the routes
 * of haskoin-store at once, over HTTP/1.1, to compare haskoin-indexer
 * with haskoin-store under load. It measures the requests a second, the
 * bytes a second and the latency of each request, and checks that the
 * answers keep their size.
 *
 *   store_load run URL FILE [--connections N] [--threads N] [--rate R]
 *       [--duration S] [--warmup S] [--timeout S] [--seed N]
 *       [--encoding gzip|zstd] [--gzip]
 *       [--source ADDRESS] [--once] [--max-queue N] [--samples FILE]
 *       [--histogram FILE] [--seconds FILE]
 *   store_load serve PORT [--threads N] [--size BYTES] [--chunked]
 *
 *   cc -O2 -Wall -Wextra -pthread -o store_load bench/check/store_load.c -lm
 *
 * Why this tool: store_timing.py asks one request at a time, and its
 * --clients asks a fixed list through curl --parallel, which measures
 * curl as much as the server past a few clients. No load generator (wrk,
 * ab, hey, oha) is installed on the machines of the measures, and none of
 * them checks the size of each answer. This one needs only libc: epoll,
 * sockets without blocking, and threads.
 *
 * URL is the server, http://HOST:PORT (no path, no TLS). FILE holds the
 * requests, one a line, in six fields separated by tabs:
 *
 *   CLASS  METHOD  TARGET  EXPECTED  TYPE  BODY
 *
 * CLASS is a word that the summary counts apart, such as "light" and
 * "heavy". METHOD is GET or POST. TARGET is the path and the query.
 * EXPECTED is the size in bytes that the body of the answer must have,
 * or -1 for no check: an answer of status 200 of another size counts as
 * a mismatch, a cheap check that the answers stay right under load.
 * TYPE is "form" (application/x-www-form-urlencoded), "text"
 * (text/plain) or "-" for a request without a body. BODY is the body,
 * which may be empty. A line that starts with # is a comment.
 *
 * The run asks the N requests of the file in passes, each pass in an
 * order of its own, drawn from --seed (1 by default) and the number of
 * the pass, the same for every server: request number j of the run is
 * the (j mod N)-th of the order of pass j / N. One order for every pass
 * would repeat the load every N requests: a stretch of costly requests
 * in it would come back as a burst every N / R seconds in an open loop,
 * a beat of the tail that looks like a fault of the server
 * (docs/design/http.md, "The beat of 10 s was in the load"). The first pass
 * is the one order of the tool before 2026-12-05, so that a run shorter
 * than a pass asks what it asked then. With --once, each request is
 * asked once instead, in the order of the file, and the run ends there:
 * its samples give the size of each answer, for the EXPECTED of a file,
 * and a digest of its body (FNV-1a of 64 bits), which tells two answers of
 * one size apart. A run without --once takes no digest, and its samples say
 * 0: the time of a digest would count in the load of the client.
 *
 * Without --rate the load is a closed loop: each of the --connections
 * (1 by default) sends its next request as soon as its answer is
 * complete; the latency of a request runs from its sending to the end of
 * its answer. With --rate R the load is an open loop: request j starts at
 * j / R seconds, whatever the answers do, on a free connection; one that
 * finds no free connection waits in a queue of its thread, and is counted
 * as queued. Its latency runs from the time it was due, not from its
 * sending, so that a slow server cannot hide its delay by slowing the
 * client (coordinated omission). A request that finds the queue full
 * (--max-queue, 100,000 by default), or that still waits at the end of
 * the run, is dropped and counted as such. Give enough connections for
 * the rate times the latency.
 *
 * A run is a warm-up of --warmup seconds (2 by default), whose requests
 * are not counted, then --duration seconds (10 by default) of
 * measure. The requests per second are the answers that end inside the
 * measure, divided by its length; the latencies are those of the
 * requests that start inside it. A request that started inside it and is
 * still running at its end is waited for, up to --timeout seconds (60 by
 * default) from its sending; a request over that time counts as a
 * time-out, and its connection is closed and opened again.
 *
 * The client runs on --threads threads (8 by default, at most one per
 * connection), each with its own connections and its own epoll. The
 * summary gives the processor time of the client and that of its busiest
 * thread, to show that the client is not the limit; the mode "serve" is a
 * trivial server that answers every request with the same body (--size
 * bytes, 100 by default, in one piece or in chunks of 4 KiB), to measure
 * the most that the client can ask.
 *
 * The answers are read with a Content-Length or in chunks, and the body
 * is not kept: with --encoding CODING, each request says
 * Accept-Encoding: CODING (gzip, as hw does, or zstd), and the size
 * counted is that of the compressed body; --gzip is --encoding gzip.
 *
 * --source gives the IPv4 address of this machine that the connections
 * come from. The indexer compresses no answer for a client on the
 * loopback: a client that connects to 127.0.0.1 from the address of
 * another interface of the machine is, for the server, a client of
 * another machine, while the server still listens on the loopback alone.
 *
 * Output: a JSON object on standard output, with the counts, the
 * latencies (min, mean, percentiles, max), the statuses, the errors, the
 * time-outs, the mismatches, the dropped and queued requests, the same for
 * each CLASS, the requests in all ("in all", the warm-up included), and
 * the processor time of the client. --samples writes a
 * line for each request (CSV), --histogram the counts of latencies in
 * buckets of a twentieth of a decade, --seconds the answers, bytes and
 * latencies of each second of the run.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <math.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/epoll.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define NS 1000000000ull
#define MAX_CLASSES 64
#define READ_BUFFER (256 * 1024)

/* ------------------------------------------------------------------ helpers */

static void die(const char *format, ...)
{
    va_list args;
    va_start(args, format);
    fputs("store_load: ", stderr);
    vfprintf(stderr, format, args);
    fputc('\n', stderr);
    va_end(args);
    exit(2);
}

static void *grow(void *p, size_t size)
{
    p = realloc(p, size);
    if (!p && size)
        die("out of memory");
    return p;
}

static uint64_t monotonic_ns(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * NS + (uint64_t)t.tv_nsec;
}

static double cpu_seconds(clockid_t clock)
{
    struct timespec t;
    clock_gettime(clock, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

/* splitmix64: the seeded order of the requests. Each draw adds GAMMA to
 * the state, so the state after n draws is the seed plus n times GAMMA. */
#define GAMMA 0x9e3779b97f4a7c15ull
static uint64_t next_random(uint64_t *state)
{
    uint64_t z = (*state += GAMMA);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ull;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebull;
    return z ^ (z >> 31);
}

static int numeric_option(const char *value, const char *name, double low, double high, double *out)
{
    char *end;
    double v = strtod(value, &end);
    if (end == value || *end || !(v >= low && v <= high))
        die("%s takes a number from %g to %g, not %s", name, low, high, value);
    *out = v;
    return 1;
}

static int non_blocking_socket(void)
{
    return socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
}

/* ------------------------------------------------------------------ requests */

typedef struct {
    char *bytes;      /* the whole request: line, headers and body */
    size_t length;
    int64_t expected; /* the size of the body of the answer, or -1 */
    uint8_t class;
} Request;

static Request *requests;
static size_t request_count;
static char *class_names[MAX_CLASSES];
static int class_count;

static int class_of(const char *name)
{
    for (int i = 0; i < class_count; i++)
        if (!strcmp(class_names[i], name))
            return i;
    if (class_count == MAX_CLASSES)
        die("more than %d classes of requests", MAX_CLASSES);
    class_names[class_count] = strdup(name);
    return class_count++;
}

/* Splits a line into its fields at the tabs, in place; gives their count. */
static int split_tabs(char *line, char **fields, int most)
{
    int n = 0;
    fields[n++] = line;
    for (char *p = line; *p && n < most; p++)
        if (*p == '\t') {
            *p = 0;
            fields[n++] = p + 1;
        }
    return n;
}

static void read_requests(const char *path, const char *host_header, const char *encoding)
{
    FILE *in = fopen(path, "r");
    if (!in)
        die("cannot read %s: %s", path, strerror(errno));
    char *line = NULL;
    size_t room = 0, capacity = 0;
    ssize_t length;
    for (size_t number = 1; (length = getline(&line, &room, in)) >= 0; number++) {
        while (length > 0 && (line[length - 1] == '\n' || line[length - 1] == '\r'))
            line[--length] = 0;
        if (!length || line[0] == '#')
            continue;
        char *f[6];
        int n = split_tabs(line, f, 6);
        if (n < 5)
            die("%s, line %zu: 5 or 6 fields are needed, separated by tabs", path, number);
        const char *body = n == 6 ? f[5] : "";
        const char *type = !strcmp(f[4], "form")   ? "application/x-www-form-urlencoded"
                           : !strcmp(f[4], "text") ? "text/plain"
                           : !strcmp(f[4], "-")    ? NULL
                                                   : (die("%s, line %zu: TYPE is form, text or -", path, number), NULL);
        if (strcmp(f[1], "GET") && strcmp(f[1], "POST"))
            die("%s, line %zu: METHOD is GET or POST", path, number);
        if (f[2][0] != '/')
            die("%s, line %zu: TARGET starts with /", path, number);
        if (request_count == capacity) {
            capacity = capacity ? 2 * capacity : 1024;
            requests = grow(requests, capacity * sizeof *requests);
        }
        Request *r = &requests[request_count++];
        r->class = (uint8_t)class_of(f[0]);
        r->expected = strtoll(f[3], NULL, 10);
        size_t body_length = strlen(body);
        size_t most = strlen(f[1]) + strlen(f[2]) + strlen(host_header) + body_length + 256;
        r->bytes = grow(NULL, most);
        int w = snprintf(r->bytes, most, "%s %s HTTP/1.1\r\nHost: %s\r\nUser-Agent: store_load\r\n", f[1], f[2], host_header);
        if (encoding)
            w += snprintf(r->bytes + w, most - (size_t)w, "Accept-Encoding: %s\r\n", encoding);
        if (type || !strcmp(f[1], "POST"))
            w += snprintf(r->bytes + w, most - (size_t)w, "Content-Type: %s\r\nContent-Length: %zu\r\n",
                          type ? type : "application/octet-stream", body_length);
        w += snprintf(r->bytes + w, most - (size_t)w, "\r\n");
        memcpy(r->bytes + w, body, body_length);
        r->length = (size_t)w + body_length;
    }
    free(line);
    fclose(in);
    if (!request_count)
        die("%s holds no request", path);
}

/* ------------------------------------------------------------------ the run */

enum { ANSWERED, TIMED_OUT, FAILED, DROPPED };
static const char *outcome_names[] = {"answered", "timeout", "error", "dropped"};

/* One request of the run. The times are in nanoseconds from the start of
 * the warm-up; start is the sending (closed loop) or the time due (open
 * loop). */
typedef struct {
    uint64_t start, end, bytes, digest;
    uint32_t request;
    uint16_t status;
    uint8_t outcome, class;
} Sample;

enum { DISCONNECTED, CONNECTING, IDLE, WRITING, READING };
enum { HEAD, LENGTH, CHUNK_SIZE, CHUNK_DATA, CHUNK_END, TRAILER, UNTIL_CLOSE, DONE };

typedef struct Thread Thread;

typedef struct {
    Thread *thread;
    int fd, state;
    uint32_t index, generation; /* the generation tells events of a closed socket */
    uint64_t retry_at;          /* when disconnected: the time to connect again */
    /* the request in flight */
    uint32_t request;
    uint64_t start, deadline;
    size_t written;
    /* its answer */
    int part, status, close_after;
    uint64_t remaining, body, digest;
    char head[16384];
    size_t head_length;
    char line[256];
    size_t line_length;
} Connection;

typedef struct {
    uint64_t due;
    uint32_t request;
} Waiting;

struct Thread {
    int id, epoll;
    Connection *connections;
    int connection_count;
    Sample *samples;
    size_t sample_count, sample_capacity;
    uint64_t next_due; /* open loop: the next request of this thread is number next_due * threads + id */
    uint32_t *order;   /* the order of the requests in the pass of number pass */
    uint64_t pass;
    Waiting *queue;
    size_t queue_head, queue_length, queue_capacity;
    uint64_t queued, connect_errors, idle_closes;
    double cpu;
    char *buffer;
    pthread_t pthread;
};

static struct {
    char host[256], port[16], host_header[300];
    int connections, threads, once;
    double rate, duration, warmup, timeout;
    uint64_t seed;
    size_t max_queue;
    const char *samples, *histogram, *seconds, *source, *encoding;
} options = {.connections = 1, .threads = 8, .duration = 10, .warmup = 2, .timeout = 60, .seed = 1, .max_queue = 100000};

static struct sockaddr_storage server;
static socklen_t server_length;
static struct sockaddr_in source;
static atomic_uint_fast64_t cursor;
static uint64_t origin, measure_start, measure_end, timeout_ns;
static pthread_barrier_t barrier;

static uint64_t since_origin(void)
{
    uint64_t now = monotonic_ns();
    return now > origin ? now - origin : 0;
}

static uint64_t due_time(uint64_t j)
{
    return (uint64_t)((double)j * 1e9 / options.rate);
}

/* The order of pass number pass: a shuffle of the N requests. Its N - 1
 * draws follow those of the pass before in one stream from the seed, so
 * a pass is drawn without the passes before it, and pass 0 is the order
 * that the tool gave every pass before 2026-12-05. */
static void shuffle_pass(uint32_t *order, uint64_t pass)
{
    for (size_t i = 0; i < request_count; i++)
        order[i] = (uint32_t)i;
    uint64_t state = options.seed + pass * (uint64_t)(request_count - 1) * GAMMA;
    for (size_t i = request_count - 1; i > 0; i--) {
        size_t k = (size_t)(next_random(&state) % (i + 1));
        uint32_t swap = order[i];
        order[i] = order[k];
        order[k] = swap;
    }
}

/* The request of number j of the run. Each thread keeps the order of the
 * pass it is in: its numbers only grow (the queue of the open loop keeps
 * the request, not its number), so it draws each pass once. Every thread
 * draws every pass: on 16 threads, at 2.85 million answers a second of
 * the trivial server, the client took 2 % more processor time so. */
static uint32_t request_of(Thread *t, uint64_t j)
{
    if (options.once)
        return (uint32_t)j;
    uint64_t pass = j / request_count;
    if (pass != t->pass) {
        shuffle_pass(t->order, pass);
        t->pass = pass;
    }
    return t->order[j % request_count];
}

static void watch(Connection *c, uint32_t events)
{
    struct epoll_event e = {.events = events, .data.u64 = (uint64_t)c->generation << 32 | c->index};
    if (epoll_ctl(c->thread->epoll, EPOLL_CTL_MOD, c->fd, &e) < 0)
        die("epoll_ctl: %s", strerror(errno));
}

static void open_connection(Connection *c, uint64_t now)
{
    c->generation++;
    c->fd = non_blocking_socket();
    if (c->fd < 0)
        die("socket: %s", strerror(errno));
    int one = 1;
    setsockopt(c->fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    if (options.source && bind(c->fd, (struct sockaddr *)&source, sizeof source) < 0)
        die("cannot bind to %s: %s", options.source, strerror(errno));
    struct epoll_event e = {.events = EPOLLIN | EPOLLOUT, .data.u64 = (uint64_t)c->generation << 32 | c->index};
    if (epoll_ctl(c->thread->epoll, EPOLL_CTL_ADD, c->fd, &e) < 0)
        die("epoll_ctl: %s", strerror(errno));
    c->state = CONNECTING;
    c->deadline = now + timeout_ns;
    if (connect(c->fd, (struct sockaddr *)&server, server_length) < 0 && errno != EINPROGRESS) {
        close(c->fd);
        c->state = DISCONNECTED;
        c->thread->connect_errors++;
        c->retry_at = now + NS / 10;
    }
}

static void close_connection(Connection *c, uint64_t now, uint64_t pause)
{
    close(c->fd);
    c->fd = -1;
    c->state = DISCONNECTED;
    c->retry_at = now + pause;
}

static void record(Thread *t, Sample s)
{
    if (t->sample_count == t->sample_capacity) {
        t->sample_capacity = t->sample_capacity ? 2 * t->sample_capacity : 65536;
        t->samples = grow(t->samples, t->sample_capacity * sizeof *t->samples);
    }
    s.class = requests[s.request].class;
    t->samples[t->sample_count++] = s;
}

/* The end of the request of a connection: answered, timed out or failed.
 * The clock is read here, and not at the start of the batch of events
 * that holds the end of the answer, which would shorten the latency. */
static void record_request(Connection *c, int outcome)
{
    record(c->thread, (Sample){.start = c->start, .end = since_origin(), .bytes = c->body, .digest = c->digest, .request = c->request, .status = (uint16_t)c->status,
                               .outcome = (uint8_t)outcome});
}

static void record_dropped(Thread *t, uint32_t request, uint64_t due, uint64_t now)
{
    record(t, (Sample){.start = due, .end = now, .request = request, .outcome = DROPPED});
}

/* Sends what is left of the request of a connection. */
static void send_rest(Connection *c, uint64_t now)
{
    const Request *r = &requests[c->request];
    while (c->written < r->length) {
        ssize_t n = send(c->fd, r->bytes + c->written, r->length - c->written, MSG_NOSIGNAL);
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (c->state != WRITING) {
                c->state = WRITING;
                watch(c, EPOLLIN | EPOLLOUT);
            }
            return;
        }
        if (n < 0) {
            record_request(c, FAILED);
            close_connection(c, now, NS / 100);
            return;
        }
        c->written += (size_t)n;
    }
    if (c->state == WRITING)
        watch(c, EPOLLIN);
    c->state = READING;
}

/* Sends a request on an idle connection. Its latency counts from the time
 * it was due (open loop), or from now (closed loop: SENDING). */
#define SENDING UINT64_MAX
static void start_request(Connection *c, uint32_t request, uint64_t due)
{
    uint64_t now = since_origin();
    c->request = request;
    c->start = due == SENDING ? now : due;
    c->deadline = now + timeout_ns;
    c->written = 0;
    c->part = HEAD;
    c->status = 0;
    c->close_after = 0;
    c->body = 0;
    c->digest = options.once ? 0xcbf29ce484222325ull : 0;
    c->head_length = 0;
    c->line_length = 0;
    send_rest(c, now);
}

/* Gives an idle connection its next request, if the run has one for it. */
static void next_request(Connection *c, uint64_t now)
{
    Thread *t = c->thread;
    c->state = IDLE;
    if (now >= measure_end)
        return;
    if (options.rate > 0) {
        if (t->queue_length) {
            Waiting w = t->queue[t->queue_head];
            t->queue_head = (t->queue_head + 1) % t->queue_capacity;
            t->queue_length--;
            start_request(c, w.request, w.due);
        }
        return;
    }
    uint64_t j = atomic_fetch_add(&cursor, 1);
    if (options.once && j >= request_count)
        return;
    start_request(c, request_of(t, j), SENDING);
}

/* Reads the head of an answer: its status, and how its body ends. */
static int read_head(Connection *c, size_t length)
{
    c->head[length - 2] = 0;
    int minor;
    if (sscanf(c->head, "HTTP/1.%d %d", &minor, &c->status) != 2 || c->status < 200 || c->status > 599)
        return -1;
    c->close_after = minor == 0;
    int chunked = 0;
    long long content_length = -1;
    for (char *line = strstr(c->head, "\r\n"); line; line = strstr(line, "\r\n")) {
        line += 2;
        char *colon = strchr(line, ':');
        char *end = strstr(line, "\r\n");
        if (!colon || (end && colon > end))
            continue;
        const char *value = colon + 1;
        while (*value == ' ')
            value++;
        size_t name = (size_t)(colon - line);
        if (name == 14 && !strncasecmp(line, "content-length", 14))
            content_length = strtoll(value, NULL, 10);
        else if (name == 17 && !strncasecmp(line, "transfer-encoding", 17))
            chunked = strncasecmp(value, "chunked", 7) == 0;
        else if (name == 10 && !strncasecmp(line, "connection", 10))
            c->close_after = !strncasecmp(value, "close", 5) ? 1 : !strncasecmp(value, "keep-alive", 10) ? 0 : c->close_after;
    }
    if (c->status == 204 || c->status == 304)
        c->part = DONE;
    else if (chunked)
        c->part = CHUNK_SIZE;
    else if (content_length >= 0) {
        c->remaining = (uint64_t)content_length;
        c->part = content_length ? LENGTH : DONE;
    } else
        c->part = UNTIL_CLOSE;
    return 0;
}

/* Counts bytes of a body and, with --once, takes them in its digest. */
static void take_body(Connection *c, const char *p, uint64_t n)
{
    c->body += n;
    if (options.once)
        for (uint64_t i = 0; i < n; i++)
            c->digest = (c->digest ^ (uint8_t)p[i]) * 0x100000001b3ull;
}

/* Reads one line of the chunks; gives 1 when it is whole, 0 when more is
 * needed, -1 when it is too long. */
static int read_line(Connection *c, const char *p, size_t n, size_t *i)
{
    while (*i < n && p[*i] != '\n') {
        if (c->line_length == sizeof c->line - 1)
            return -1;
        c->line[c->line_length++] = p[(*i)++];
    }
    if (*i == n)
        return 0;
    (*i)++;
    if (c->line_length && c->line[c->line_length - 1] == '\r')
        c->line_length--;
    c->line[c->line_length] = 0;
    return 1;
}

/* Feeds bytes of an answer to its reader: 1 when the answer is complete,
 * 0 when more is needed, -1 when it is not HTTP, or bytes follow it. */
static int feed(Connection *c, const char *p, size_t n)
{
    size_t i = 0;
    while (i < n && c->part != DONE) {
        switch (c->part) {
        case HEAD: {
            size_t take = n - i, room = sizeof c->head - 1 - c->head_length;
            if (take > room)
                take = room;
            if (!take)
                return -1;
            size_t from = c->head_length >= 3 ? c->head_length - 3 : 0;
            memcpy(c->head + c->head_length, p + i, take);
            c->head_length += take;
            char *end = memmem(c->head + from, c->head_length - from, "\r\n\r\n", 4);
            if (!end) {
                i += take;
                break;
            }
            size_t length = (size_t)(end + 4 - c->head);
            i += take - (c->head_length - length);
            if (read_head(c, length) < 0)
                return -1;
            break;
        }
        case LENGTH:
        case CHUNK_DATA: {
            uint64_t take = n - i < c->remaining ? n - i : c->remaining;
            take_body(c, p + i, take);
            c->remaining -= take;
            i += take;
            if (!c->remaining) {
                c->part = c->part == LENGTH ? DONE : CHUNK_END;
                c->line_length = 0;
            }
            break;
        }
        case CHUNK_SIZE:
        case CHUNK_END:
        case TRAILER: {
            int whole = read_line(c, p, n, &i);
            if (whole <= 0)
                return whole;
            if (c->part == CHUNK_SIZE) {
                char *end;
                c->remaining = strtoull(c->line, &end, 16);
                if (end == c->line)
                    return -1;
                c->part = c->remaining ? CHUNK_DATA : TRAILER;
            } else if (c->part == CHUNK_END) {
                if (c->line_length)
                    return -1;
                c->part = CHUNK_SIZE;
            } else if (!c->line_length)
                c->part = DONE;
            c->line_length = 0;
            break;
        }
        case UNTIL_CLOSE:
            take_body(c, p + i, n - i);
            i = n;
            break;
        }
    }
    if (c->part != DONE)
        return 0;
    return i == n ? 1 : -1;
}

static void finish(Connection *c, uint64_t now)
{
    record_request(c, ANSWERED);
    if (c->close_after)
        close_connection(c, now, 0);
    else
        next_request(c, now);
}

static void on_readable(Connection *c, uint64_t now)
{
    for (;;) {
        ssize_t n = recv(c->fd, c->thread->buffer, READ_BUFFER, 0);
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
            return;
        if (n <= 0) {
            /* the end of the stream, or an error */
            if (c->state == READING && c->part == UNTIL_CLOSE && n == 0) {
                c->part = DONE;
                c->close_after = 1;
                finish(c, now);
            } else if (c->state == READING || c->state == WRITING) {
                record_request(c, FAILED);
                close_connection(c, now, NS / 100);
            } else {
                c->thread->idle_closes++;
                close_connection(c, now, 0);
            }
            return;
        }
        if (c->state != READING && c->state != WRITING) {
            /* bytes that no request asked for */
            c->thread->idle_closes++;
            close_connection(c, now, 0);
            return;
        }
        int done = feed(c, c->thread->buffer, (size_t)n);
        if (done < 0) {
            record_request(c, FAILED);
            close_connection(c, now, NS / 100);
            return;
        }
        if (done) {
            finish(c, now);
            return;
        }
    }
}

static void on_event(Connection *c, uint32_t events, uint64_t now)
{
    if (c->state == CONNECTING) {
        int error = 0;
        socklen_t length = sizeof error;
        getsockopt(c->fd, SOL_SOCKET, SO_ERROR, &error, &length);
        if (error || (events & (EPOLLERR | EPOLLHUP))) {
            c->thread->connect_errors++;
            close_connection(c, now, NS / 10);
            return;
        }
        if (events & EPOLLOUT) {
            watch(c, EPOLLIN);
            next_request(c, now);
        }
        return;
    }
    if (c->state == WRITING && (events & EPOLLOUT) && !(events & (EPOLLERR | EPOLLHUP)))
        send_rest(c, now);
    if (c->state != DISCONNECTED && (events & (EPOLLIN | EPOLLERR | EPOLLHUP)))
        on_readable(c, now);
}

/* Open loop: the requests of this thread that are due, on a free
 * connection, else in the queue, else dropped. */
static void start_due(Thread *t, uint64_t now)
{
    for (;;) {
        uint64_t j = t->next_due * (uint64_t)options.threads + (uint64_t)t->id;
        uint64_t due = due_time(j);
        if (due > now || due >= measure_end)
            return;
        t->next_due++;
        uint32_t request = request_of(t, j);
        Connection *free_one = NULL;
        for (int i = 0; i < t->connection_count && !free_one; i++)
            if (t->connections[i].state == IDLE)
                free_one = &t->connections[i];
        if (free_one) {
            start_request(free_one, request, due);
            continue;
        }
        t->queued++;
        if (t->queue_length == options.max_queue) {
            record_dropped(t, request, due, now);
            continue;
        }
        if (t->queue_length == t->queue_capacity) {
            size_t capacity = t->queue_capacity ? 2 * t->queue_capacity : 1024;
            Waiting *q = grow(NULL, capacity * sizeof *q);
            for (size_t k = 0; k < t->queue_length; k++)
                q[k] = t->queue[(t->queue_head + k) % t->queue_capacity];
            free(t->queue);
            t->queue = q;
            t->queue_head = 0;
            t->queue_capacity = capacity;
        }
        t->queue[(t->queue_head + t->queue_length++) % t->queue_capacity] = (Waiting){due, request};
    }
}

/* The time until the next thing this thread must do, at most a second. */
static uint64_t next_wake(Thread *t, uint64_t now)
{
    uint64_t wake = now + NS;
    if (options.rate > 0 && now < measure_end) {
        uint64_t due = due_time(t->next_due * (uint64_t)options.threads + (uint64_t)t->id);
        if (due < wake)
            wake = due;
    }
    if (now < measure_end && measure_end < wake)
        wake = measure_end;
    for (int i = 0; i < t->connection_count; i++) {
        Connection *c = &t->connections[i];
        uint64_t at = c->state == DISCONNECTED ? c->retry_at : c->state == IDLE ? UINT64_MAX : c->deadline;
        if (at < wake)
            wake = at;
    }
    return wake > now ? wake - now : 0;
}

static void *run_thread(void *argument)
{
    Thread *t = argument;
    struct epoll_event events[256];
    /* the kernel wakes a thread up to 50 microseconds late by default:
     * that delay would count in every latency of the open loop */
    prctl(PR_SET_TIMERSLACK, 1UL);
    t->buffer = grow(NULL, READ_BUFFER);
    t->epoll = epoll_create1(EPOLL_CLOEXEC);
    /* connect before the run starts */
    pthread_barrier_wait(&barrier);
    uint64_t setup = monotonic_ns();
    for (int i = 0; i < t->connection_count; i++)
        open_connection(&t->connections[i], 0);
    for (;;) {
        int connecting = 0;
        for (int i = 0; i < t->connection_count; i++)
            connecting += t->connections[i].state == CONNECTING;
        if (!connecting || monotonic_ns() - setup > 10 * NS)
            break;
        int n = epoll_wait(t->epoll, events, 256, 100);
        for (int k = 0; k < n; k++) {
            Connection *c = &t->connections[(uint32_t)events[k].data.u64];
            if (c->generation != events[k].data.u64 >> 32 || c->state != CONNECTING)
                continue;
            int error = 0;
            socklen_t length = sizeof error;
            getsockopt(c->fd, SOL_SOCKET, SO_ERROR, &error, &length);
            if (error) {
                t->connect_errors++;
                close_connection(c, 0, 0);
            } else if (events[k].events & EPOLLOUT) {
                watch(c, EPOLLIN);
                c->state = IDLE;
            }
        }
    }
    pthread_barrier_wait(&barrier); /* all connected: the main thread sets origin */
    pthread_barrier_wait(&barrier);
    while (monotonic_ns() < origin)
        ;
    uint64_t now = since_origin();
    if (options.rate <= 0)
        for (int i = 0; i < t->connection_count; i++)
            if (t->connections[i].state == IDLE)
                next_request(&t->connections[i], now);
    for (;;) {
        now = since_origin();
        if (options.rate > 0)
            start_due(t, now);
        int busy = 0;
        for (int i = 0; i < t->connection_count; i++) {
            Connection *c = &t->connections[i];
            if ((c->state == WRITING || c->state == READING) && now >= c->deadline) {
                record_request(c, TIMED_OUT);
                close_connection(c, now, 0);
            } else if (c->state == CONNECTING && now >= c->deadline) {
                t->connect_errors++;
                close_connection(c, now, NS / 10);
            }
            if (c->state == DISCONNECTED && now >= c->retry_at && now < measure_end)
                open_connection(c, now);
            busy += c->state == WRITING || c->state == READING;
        }
        if (now >= measure_end || (options.once && atomic_load(&cursor) >= request_count)) {
            while (t->queue_length) {
                Waiting w = t->queue[t->queue_head];
                t->queue_head = (t->queue_head + 1) % t->queue_capacity;
                t->queue_length--;
                record_dropped(t, w.request, w.due, now);
            }
            if (!busy)
                break;
        }
        uint64_t wait = next_wake(t, now);
        struct timespec timeout = {.tv_sec = (time_t)(wait / NS), .tv_nsec = (long)(wait % NS)};
        int n = epoll_pwait2(t->epoll, events, 256, &timeout, NULL);
        if (n < 0 && errno != EINTR)
            die("epoll_pwait2: %s", strerror(errno));
        now = since_origin();
        for (int k = 0; k < n; k++) {
            Connection *c = &t->connections[(uint32_t)events[k].data.u64];
            if (c->generation == events[k].data.u64 >> 32 && c->state != DISCONNECTED)
                on_event(c, events[k].events, now);
        }
    }
    for (int i = 0; i < t->connection_count; i++)
        if (t->connections[i].state != DISCONNECTED)
            close(t->connections[i].fd);
    t->cpu = cpu_seconds(CLOCK_THREAD_CPUTIME_ID);
    free(t->buffer);
    close(t->epoll);
    return NULL;
}

/* ------------------------------------------------------------------ the summary */

static int compare_u64(const void *a, const void *b)
{
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return x < y ? -1 : x > y;
}

/* The nearest-rank percentile of sorted values. */
static uint64_t percentile(const uint64_t *sorted, size_t n, double p)
{
    size_t rank = (size_t)ceil(p / 100.0 * (double)n);
    return sorted[rank ? rank - 1 : 0];
}

typedef struct {
    uint64_t answered, timeouts, errors, dropped, mismatches, ended_inside, bytes_inside;
    uint64_t statuses[600];
    uint64_t *latencies;
    size_t latency_count;
} Tally;

static void print_latencies(const char *name, uint64_t *l, size_t n)
{
    printf("\"%s\": {", name);
    if (n) {
        qsort(l, n, sizeof *l, compare_u64);
        double sum = 0;
        for (size_t i = 0; i < n; i++)
            sum += (double)l[i];
        printf("\"min\": %.4f, \"mean\": %.4f, \"p50\": %.4f, \"p90\": %.4f, \"p95\": %.4f, \"p99\": %.4f, \"p99.9\": %.4f, \"max\": %.4f", l[0] / 1e6,
               sum / (double)n / 1e6, percentile(l, n, 50) / 1e6, percentile(l, n, 90) / 1e6, percentile(l, n, 95) / 1e6, percentile(l, n, 99) / 1e6,
               percentile(l, n, 99.9) / 1e6, l[n - 1] / 1e6);
    }
    printf("}");
}

static void print_tally(Tally *t, double seconds)
{
    printf("\"requests per second\": %.2f, \"bytes per second\": %.0f, \"answered\": %llu, \"timeouts\": %llu, \"errors\": %llu, "
           "\"dropped\": %llu, \"mismatches\": %llu, \"statuses\": {",
           (double)t->ended_inside / seconds, (double)t->bytes_inside / seconds, (unsigned long long)t->answered, (unsigned long long)t->timeouts,
           (unsigned long long)t->errors, (unsigned long long)t->dropped, (unsigned long long)t->mismatches);
    const char *comma = "";
    for (int s = 0; s < 600; s++)
        if (t->statuses[s]) {
            printf("%s\"%d\": %llu", comma, s, (unsigned long long)t->statuses[s]);
            comma = ", ";
        }
    printf("}, ");
    print_latencies("latency ms", t->latencies, t->latency_count);
}

static void tally(Tally *t, const Sample *s)
{
    if (s->outcome == ANSWERED && s->end >= measure_start && s->end < measure_end) {
        t->ended_inside++;
        t->bytes_inside += s->bytes;
    }
    if (s->start < measure_start || s->start >= measure_end)
        return;
    switch (s->outcome) {
    case ANSWERED: {
        int64_t expected = requests[s->request].expected;
        t->answered++;
        t->statuses[s->status]++;
        t->latencies[t->latency_count++] = s->end - s->start;
        if (s->status == 200 && expected >= 0 && (uint64_t)expected != s->bytes)
            t->mismatches++;
        break;
    }
    case TIMED_OUT:
        t->timeouts++;
        break;
    case FAILED:
        t->errors++;
        break;
    default:
        t->dropped++;
    }
}

static void write_samples(const char *path, Thread *threads)
{
    FILE *out = fopen(path, "w");
    if (!out)
        die("cannot write %s", path);
    fprintf(out, "start ms,latency ms,status,bytes,class,outcome,request,inside,digest\n");
    for (int k = 0; k < options.threads; k++)
        for (size_t i = 0; i < threads[k].sample_count; i++) {
            const Sample *s = &threads[k].samples[i];
            /* the name of a class may hold a comma */
            fprintf(out, "%.4f,%.4f,%u,%llu,\"%s\",%s,%u,%d,%016llx\n", s->start / 1e6, (s->end - s->start) / 1e6, s->status, (unsigned long long)s->bytes,
                    class_names[s->class], outcome_names[s->outcome], s->request, s->start >= measure_start && s->start < measure_end, (unsigned long long)s->digest);
        }
    fclose(out);
}

/* Buckets of a twentieth of a decade, from 1 microsecond. */
static void write_histogram(const char *path, Thread *threads)
{
    enum { BUCKETS = 20 * 9 };
    uint64_t (*counts)[BUCKETS] = calloc((size_t)class_count, sizeof *counts);
    for (int k = 0; k < options.threads; k++)
        for (size_t i = 0; i < threads[k].sample_count; i++) {
            const Sample *s = &threads[k].samples[i];
            if (s->outcome != ANSWERED || s->start < measure_start || s->start >= measure_end)
                continue;
            double us = (double)(s->end - s->start) / 1e3;
            int b = us < 1 ? 0 : (int)floor(log10(us) * 20);
            counts[s->class][b < BUCKETS ? b : BUCKETS - 1]++;
        }
    FILE *out = fopen(path, "w");
    if (!out)
        die("cannot write %s", path);
    fprintf(out, "class,from ms,to ms,count\n");
    for (int c = 0; c < class_count; c++)
        for (int b = 0; b < BUCKETS; b++)
            if (counts[c][b])
                fprintf(out, "\"%s\",%.6g,%.6g,%llu\n", class_names[c], pow(10, b / 20.0) / 1e3, pow(10, (b + 1) / 20.0) / 1e3,
                        (unsigned long long)counts[c][b]);
    fclose(out);
    free(counts);
}

/* For each second of the run, by the end of the requests: the answers,
 * the bytes, the median and the 99th percentile, the time-outs and errors. */
static void write_seconds(const char *path, Thread *threads, uint64_t last)
{
    size_t seconds = (size_t)(last / NS) + 1;
    size_t *counts = calloc(seconds + 1, sizeof *counts);
    uint64_t *bytes = calloc(seconds, sizeof *bytes), *failures = calloc(seconds, sizeof *failures);
    size_t total = 0;
    for (int k = 0; k < options.threads; k++)
        for (size_t i = 0; i < threads[k].sample_count; i++) {
            const Sample *s = &threads[k].samples[i];
            size_t second = (size_t)(s->end / NS);
            if (s->outcome == ANSWERED) {
                counts[second + 1]++;
                bytes[second] += s->bytes;
                total++;
            } else
                failures[second]++;
        }
    for (size_t i = 1; i <= seconds; i++)
        counts[i] += counts[i - 1];
    uint64_t *latencies = grow(NULL, (total ? total : 1) * sizeof *latencies);
    size_t *filled = calloc(seconds, sizeof *filled);
    for (int k = 0; k < options.threads; k++)
        for (size_t i = 0; i < threads[k].sample_count; i++) {
            const Sample *s = &threads[k].samples[i];
            size_t second = (size_t)(s->end / NS);
            if (s->outcome == ANSWERED)
                latencies[counts[second] + filled[second]++] = s->end - s->start;
        }
    FILE *out = fopen(path, "w");
    if (!out)
        die("cannot write %s", path);
    fprintf(out, "second,part,answers,bytes,median ms,p99 ms,timeouts and errors\n");
    for (size_t i = 0; i < seconds; i++) {
        uint64_t *l = latencies + counts[i];
        size_t n = counts[i + 1] - counts[i];
        qsort(l, n, sizeof *l, compare_u64);
        uint64_t at = i * NS;
        fprintf(out, "%zu,%s,%zu,%llu,%.4f,%.4f,%llu\n", i, at < measure_start ? "warm-up" : at < measure_end ? "measure" : "end", n,
                (unsigned long long)bytes[i], n ? percentile(l, n, 50) / 1e6 : 0, n ? percentile(l, n, 99) / 1e6 : 0,
                (unsigned long long)failures[i]);
    }
    fclose(out);
    free(counts);
    free(bytes);
    free(failures);
    free(latencies);
    free(filled);
}

static void parse_url(const char *url)
{
    if (strncmp(url, "http://", 7))
        die("the URL starts with http://, not %s", url);
    const char *host = url + 7, *end = host + strcspn(host, "/");
    const char *colon = memchr(host, ':', (size_t)(end - host));
    size_t host_length = (size_t)((colon ? colon : end) - host);
    if (!host_length || host_length >= sizeof options.host)
        die("no host in %s", url);
    memcpy(options.host, host, host_length);
    snprintf(options.port, sizeof options.port, "%.*s", colon ? (int)(end - colon - 1) : 2, colon ? colon + 1 : "80");
    snprintf(options.host_header, sizeof options.host_header, "%.*s", (int)(end - host), host);
    struct addrinfo hints = {.ai_family = AF_INET, .ai_socktype = SOCK_STREAM}, *found;
    int error = getaddrinfo(options.host, options.port, &hints, &found);
    if (error)
        die("cannot resolve %s: %s", options.host, gai_strerror(error));
    memcpy(&server, found->ai_addr, found->ai_addrlen);
    server_length = found->ai_addrlen;
    freeaddrinfo(found);
}

static int run_main(int argc, char **argv)
{
    if (argc < 2)
        die("usage: store_load run URL FILE [options]: see the head of store_load.c");
    const char *url = argv[0], *file = argv[1];
    double v;
    for (int i = 2; i < argc; i++) {
        const char *o = argv[i], *value = i + 1 < argc ? argv[i + 1] : NULL;
        if (!strcmp(o, "--gzip"))
            options.encoding = "gzip";
        else if (!strcmp(o, "--once"))
            options.once = 1;
        else if (!value)
            die("%s needs a value", o);
        else if (!strcmp(o, "--connections") && numeric_option(value, o, 1, 100000, &v))
            options.connections = (int)v, i++;
        else if (!strcmp(o, "--threads") && numeric_option(value, o, 1, 1024, &v))
            options.threads = (int)v, i++;
        else if (!strcmp(o, "--rate") && numeric_option(value, o, 0, 1e9, &v))
            options.rate = v, i++;
        else if (!strcmp(o, "--duration") && numeric_option(value, o, 0.001, 1e6, &v))
            options.duration = v, i++;
        else if (!strcmp(o, "--warmup") && numeric_option(value, o, 0, 1e6, &v))
            options.warmup = v, i++;
        else if (!strcmp(o, "--timeout") && numeric_option(value, o, 0.001, 1e6, &v))
            options.timeout = v, i++;
        else if (!strcmp(o, "--seed") && numeric_option(value, o, 0, 1e18, &v))
            options.seed = (uint64_t)v, i++;
        else if (!strcmp(o, "--max-queue") && numeric_option(value, o, 0, 1e9, &v))
            options.max_queue = (size_t)v, i++;
        else if (!strcmp(o, "--samples"))
            options.samples = value, i++;
        else if (!strcmp(o, "--histogram"))
            options.histogram = value, i++;
        else if (!strcmp(o, "--seconds"))
            options.seconds = value, i++;
        else if (!strcmp(o, "--source"))
            options.source = value, i++;
        else if (!strcmp(o, "--encoding") && (!strcmp(value, "gzip") || !strcmp(value, "zstd")))
            options.encoding = value, i++;
        else if (!strcmp(o, "--encoding"))
            die("--encoding takes gzip or zstd, not %s", value);
        else
            die("unknown option %s", o);
    }
    if (options.once && options.rate > 0)
        die("--once asks each request once, in a closed loop: no --rate");
    if (options.threads > options.connections)
        options.threads = options.connections;
    parse_url(url);
    source.sin_family = AF_INET;
    if (options.source && inet_pton(AF_INET, options.source, &source.sin_addr) != 1)
        die("--source takes an IPv4 address, not %s", options.source);
    read_requests(file, options.host_header, options.encoding);
    timeout_ns = (uint64_t)(options.timeout * 1e9);
    measure_start = options.once ? 0 : (uint64_t)(options.warmup * 1e9);
    uint64_t planned_end = options.once ? UINT64_MAX : measure_start + (uint64_t)(options.duration * 1e9);

    Thread *threads = calloc((size_t)options.threads, sizeof *threads);
    for (int k = 0; k < options.threads; k++) {
        Thread *t = &threads[k];
        t->id = k;
        t->connections = grow(NULL, (size_t)(options.connections / options.threads + 1) * sizeof *t->connections);
        t->order = grow(NULL, request_count * sizeof *t->order);
        t->pass = UINT64_MAX; /* no pass drawn yet */
    }
    for (int i = 0; i < options.connections; i++) {
        Thread *t = &threads[i % options.threads];
        Connection *c = &t->connections[t->connection_count];
        *c = (Connection){.thread = t, .fd = -1, .index = (uint32_t)t->connection_count};
        t->connection_count++;
    }
    struct rusage before, after;
    pthread_barrier_init(&barrier, NULL, (unsigned)options.threads + 1);
    for (int k = 0; k < options.threads; k++)
        pthread_create(&threads[k].pthread, NULL, run_thread, &threads[k]);
    pthread_barrier_wait(&barrier); /* the threads connect */
    pthread_barrier_wait(&barrier); /* they are connected */
    getrusage(RUSAGE_SELF, &before);
    measure_end = planned_end;
    origin = monotonic_ns() + NS / 50;
    uint64_t started = origin;
    pthread_barrier_wait(&barrier);
    uint64_t last = 0;
    for (int k = 0; k < options.threads; k++)
        pthread_join(threads[k].pthread, NULL);
    double wall = (double)(monotonic_ns() - started) / 1e9;
    getrusage(RUSAGE_SELF, &after);
    double cpu = (double)(after.ru_utime.tv_sec - before.ru_utime.tv_sec + after.ru_stime.tv_sec - before.ru_stime.tv_sec) +
                 (double)(after.ru_utime.tv_usec - before.ru_utime.tv_usec + after.ru_stime.tv_usec - before.ru_stime.tv_usec) / 1e6;

    size_t total = 0;
    uint64_t queued = 0, connect_errors = 0, idle_closes = 0;
    double busiest = 0;
    for (int k = 0; k < options.threads; k++) {
        total += threads[k].sample_count;
        queued += threads[k].queued;
        connect_errors += threads[k].connect_errors;
        idle_closes += threads[k].idle_closes;
        if (threads[k].cpu > busiest)
            busiest = threads[k].cpu;
        for (size_t i = 0; i < threads[k].sample_count; i++)
            if (threads[k].samples[i].end > last)
                last = threads[k].samples[i].end;
    }
    if (options.once)
        measure_end = last + 1;
    double seconds = options.once ? (double)last / 1e9 : options.duration;
    Tally all = {0}, *classes = calloc((size_t)class_count, sizeof *classes);
    all.latencies = grow(NULL, (total ? total : 1) * sizeof(uint64_t));
    for (int c = 0; c < class_count; c++)
        classes[c].latencies = grow(NULL, (total ? total : 1) * sizeof(uint64_t));
    for (int k = 0; k < options.threads; k++)
        for (size_t i = 0; i < threads[k].sample_count; i++) {
            tally(&all, &threads[k].samples[i]);
            tally(&classes[threads[k].samples[i].class], &threads[k].samples[i]);
        }
    cpu_set_t allowed;
    sched_getaffinity(0, sizeof allowed, &allowed);
    printf("{\"url\": \"%s\", \"file\": \"%s\", \"mode\": \"%s\", \"connections\": %d, \"threads\": %d, \"rate\": %.3f, \"warmup s\": %.3f, "
           "\"duration s\": %.3f, \"timeout s\": %.3f, \"seed\": %llu, \"encoding\": %s%s%s, \"requests in file\": %zu, ",
           url, file, options.once ? "once" : options.rate > 0 ? "open" : "closed", options.connections, options.threads, options.rate, options.warmup,
           seconds, options.timeout, (unsigned long long)options.seed, options.encoding ? "\"" : "", options.encoding ? options.encoding : "null", options.encoding ? "\"" : "", request_count);
    print_tally(&all, seconds);
    printf(", \"in all\": %zu, \"queued\": %llu, \"connect errors\": %llu, \"closed while idle\": %llu, \"client cpu s\": %.3f, \"client wall s\": %.3f, "
           "\"busiest thread cpu s\": %.3f, \"client cores\": %d, \"classes\": {",
           total, (unsigned long long)queued, (unsigned long long)connect_errors, (unsigned long long)idle_closes, cpu, wall, busiest, CPU_COUNT(&allowed));
    for (int c = 0; c < class_count; c++) {
        printf("%s\"%s\": {", c ? ", " : "", class_names[c]);
        print_tally(&classes[c], seconds);
        printf("}");
    }
    printf("}}\n");
    if (options.samples)
        write_samples(options.samples, threads);
    if (options.histogram)
        write_histogram(options.histogram, threads);
    if (options.seconds)
        write_seconds(options.seconds, threads, last);
    for (int k = 0; k < options.threads; k++) {
        free(threads[k].samples);
        free(threads[k].queue);
        free(threads[k].connections);
        free(threads[k].order);
    }
    for (int c = 0; c < class_count; c++)
        free(classes[c].latencies);
    free(classes);
    free(all.latencies);
    free(threads);
    for (size_t i = 0; i < request_count; i++)
        free(requests[i].bytes);
    free(requests);
    for (int c = 0; c < class_count; c++)
        free(class_names[c]);
    return 0;
}

/* ------------------------------------------------------------------ the trivial server */

static struct {
    char *answer;
    size_t length;
    int port;
} served;

typedef struct {
    int fd;
    char in[65536];
    size_t in_length, out_written;
    int pending; /* answers still to write */
} Client;

/* Takes the complete requests out of the input of a client: gives their count. */
static int complete_requests(Client *c)
{
    int count = 0;
    for (;;) {
        char *end = memmem(c->in, c->in_length, "\r\n\r\n", 4);
        if (!end)
            return count;
        size_t head = (size_t)(end + 4 - c->in), body = 0;
        for (char *p = c->in; p < end; p++)
            if ((p == c->in || p[-1] == '\n') && !strncasecmp(p, "content-length:", 15))
                body = strtoul(p + 15, NULL, 10);
        if (head + body > c->in_length)
            return count;
        memmove(c->in, c->in + head + body, c->in_length - head - body);
        c->in_length -= head + body;
        count++;
    }
}

static void drop_client(int epoll, Client *c)
{
    epoll_ctl(epoll, EPOLL_CTL_DEL, c->fd, NULL);
    close(c->fd);
    free(c);
}

static void write_answers(int epoll, Client *c)
{
    while (c->pending) {
        ssize_t n = send(c->fd, served.answer + c->out_written, served.length - c->out_written, MSG_NOSIGNAL);
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct epoll_event e = {.events = EPOLLIN | EPOLLOUT, .data.ptr = c};
            epoll_ctl(epoll, EPOLL_CTL_MOD, c->fd, &e);
            return;
        }
        if (n < 0) {
            drop_client(epoll, c);
            return;
        }
        c->out_written += (size_t)n;
        if (c->out_written == served.length) {
            c->out_written = 0;
            c->pending--;
        }
    }
    struct epoll_event e = {.events = EPOLLIN, .data.ptr = c};
    epoll_ctl(epoll, EPOLL_CTL_MOD, c->fd, &e);
}

static void *serve_thread(void *unused)
{
    (void)unused;
    int listener = non_blocking_socket(), one = 1;
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    setsockopt(listener, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons((uint16_t)served.port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    if (bind(listener, (struct sockaddr *)&address, sizeof address) < 0 || listen(listener, 4096) < 0)
        die("cannot listen on port %d: %s", served.port, strerror(errno));
    int epoll = epoll_create1(EPOLL_CLOEXEC);
    struct epoll_event e = {.events = EPOLLIN, .data.ptr = NULL}, events[256];
    epoll_ctl(epoll, EPOLL_CTL_ADD, listener, &e);
    for (;;) {
        int n = epoll_wait(epoll, events, 256, -1);
        for (int k = 0; k < n; k++) {
            Client *c = events[k].data.ptr;
            if (!c) {
                int fd;
                while ((fd = accept4(listener, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC)) >= 0) {
                    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
                    Client *new = calloc(1, sizeof *new);
                    new->fd = fd;
                    struct epoll_event ce = {.events = EPOLLIN, .data.ptr = new};
                    epoll_ctl(epoll, EPOLL_CTL_ADD, fd, &ce);
                }
                continue;
            }
            if (events[k].events & EPOLLOUT) {
                write_answers(epoll, c);
                continue;
            }
            ssize_t got = recv(c->fd, c->in + c->in_length, sizeof c->in - c->in_length, 0);
            if (got <= 0) {
                if (got == 0 || (errno != EAGAIN && errno != EWOULDBLOCK))
                    drop_client(epoll, c);
                continue;
            }
            c->in_length += (size_t)got;
            c->pending += complete_requests(c);
            if (c->in_length == sizeof c->in) {
                drop_client(epoll, c);
                continue;
            }
            write_answers(epoll, c);
        }
    }
    return NULL;
}

static int serve_main(int argc, char **argv)
{
    if (argc < 1)
        die("usage: store_load serve PORT [--threads N] [--size BYTES] [--chunked]");
    double v;
    numeric_option(argv[0], "PORT", 1, 65535, &v);
    served.port = (int)v;
    int threads = 4, chunked = 0;
    size_t size = 100;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--chunked"))
            chunked = 1;
        else if (!strcmp(argv[i], "--threads") && i + 1 < argc && numeric_option(argv[i + 1], "--threads", 1, 1024, &v))
            threads = (int)v, i++;
        else if (!strcmp(argv[i], "--size") && i + 1 < argc && numeric_option(argv[i + 1], "--size", 0, 1e9, &v))
            size = (size_t)v, i++;
        else
            die("unknown option %s", argv[i]);
    }
    size_t room = size + size / 4096 * 16 + 256;
    served.answer = grow(NULL, room);
    int w = snprintf(served.answer, room, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n%s", chunked ? "Transfer-Encoding: chunked\r\n\r\n" : "");
    if (!chunked)
        w += snprintf(served.answer + w, room - (size_t)w, "Content-Length: %zu\r\n\r\n", size);
    for (size_t done = 0; done < size;) {
        size_t piece = chunked && size - done > 4096 ? 4096 : size - done;
        if (chunked)
            w += snprintf(served.answer + w, room - (size_t)w, "%zx\r\n", piece);
        memset(served.answer + w, 'x', piece);
        w += (int)piece;
        if (chunked)
            w += snprintf(served.answer + w, room - (size_t)w, "\r\n");
        done += piece;
    }
    if (chunked)
        w += snprintf(served.answer + w, room - (size_t)w, "0\r\n\r\n");
    served.length = (size_t)w;
    signal(SIGPIPE, SIG_IGN);
    pthread_t thread;
    for (int k = 1; k < threads; k++)
        pthread_create(&thread, NULL, serve_thread, NULL);
    serve_thread(NULL);
    return 0;
}

int main(int argc, char **argv)
{
    if (argc >= 2 && !strcmp(argv[1], "run"))
        return run_main(argc - 2, argv + 2);
    if (argc >= 2 && !strcmp(argv[1], "serve"))
        return serve_main(argc - 2, argv + 2);
    die("usage: store_load run URL FILE [options] | store_load serve PORT [options]: see the head of store_load.c");
}
