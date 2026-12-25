// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if defined(AXOLOTY_ENABLE_ZENOH) || !defined(AXOLOTY_ROOT_PACKAGE)
#include "axoloty_zenoh.h"

#include <assert.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#include <zenoh.h>

// The façade owns a fixed registry of session slots. Slot reservation and
// release use C11 atomics on `g_sessions` (`reserved` claimed before `z_open`,
// `open` cleared before `reserved` after `z_session_drop`), so concurrent opens
// and closes across distinct sessions cannot race while avoiding OS mutexes to
// stay aligned with the lock-free single-owner embedded façade. Each host binding
// serializes the operations of its session, with one exception: it polls and
// counts routers while `axoloty_zenoh_publish` runs. Publishing therefore reads
// only the fields that `open` sets.
struct axoloty_zenoh_receive_frame {
    atomic_uint sequence;
    bool valid;
    uint32_t key_length;
    uint32_t payload_length;
    uint8_t key[AXOLOTY_ZENOH_MAX_KEY_BYTES];
    uint8_t *payload;
};

struct axoloty_zenoh_subscription {
    z_owned_subscriber_t zenoh_subscriber;
    bool active;
    uint32_t max_payload_bytes;
    uint32_t key_length;
    uint8_t key[AXOLOTY_ZENOH_MAX_KEY_BYTES];
    atomic_uint receive_enqueue_position;
    atomic_uint receive_dequeue_position;
    atomic_uint dropped_frames;
    atomic_uint oversized_frames;
    atomic_uint unsupported_encoding_frames;
    /// Frames dropped because the queue was full: how many are not reported yet,
    /// and before which queue position the first of them belongs. See
    /// `axoloty_zenoh_record_gap`.
    atomic_uint_fast64_t pending_gap;
    atomic_uint pending_oversized_results;
    atomic_uint pending_unsupported_results;
    atomic_uint pending_damaged_results;
    atomic_uint active_callbacks;
    atomic_bool callback_enabled;
    atomic_uint generation;
    struct axoloty_zenoh_receive_frame receive_queue[AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY];
};

/// One host that appeared or went away.
struct axoloty_zenoh_liveliness_change {
    atomic_uint sequence;
    bool alive;
    uint32_t key_length;
    uint8_t key[AXOLOTY_ZENOH_MAX_KEY_BYTES];
};

struct axoloty_zenoh_liveliness {
    z_owned_liveliness_token_t token;
    z_owned_subscriber_t subscriber;
    bool has_token;
    bool has_subscriber;
    atomic_uint generation;
    atomic_uint active_callbacks;
    atomic_uint enqueue_position;
    atomic_uint dequeue_position;
    /// A change did not fit, so the waiting ones do not show the current state.
    atomic_bool lost_change;
    struct axoloty_zenoh_liveliness_change queue[AXOLOTY_ZENOH_LIVELINESS_QUEUE_CAPACITY];
};

struct axoloty_zenoh_session {
    z_owned_session_t zenoh_session;
    atomic_bool reserved;
    atomic_bool open;
    uint32_t max_payload_bytes;
    atomic_uint lost_routers;
    /// Connections of any kind that were opened and lost.
    atomic_uint opened_links;
    atomic_uint lost_links;
    // Changes with each open, so a late event of an old session is ignored.
    atomic_uint event_generation;
    atomic_uint ready_sample_count;
    atomic_uint peak_ready_sample_count;
    atomic_uint_fast64_t ready_sample_bytes;
    atomic_uint_fast64_t peak_ready_sample_bytes;
    struct axoloty_zenoh_subscription subscribers[AXOLOTY_ZENOH_MAX_SUBSCRIBERS];
    struct axoloty_zenoh_liveliness liveliness;
};

static struct axoloty_zenoh_session g_sessions[AXOLOTY_ZENOH_MAX_SESSIONS];
static atomic_uint_fast64_t g_active_allocations = 0;
static atomic_uint_fast64_t g_active_allocated_bytes = 0;
static atomic_uint_fast64_t g_total_allocations = 0;
static atomic_uint_fast64_t g_total_releases = 0;

static void axoloty_zenoh_record_peak_u32(atomic_uint *peak, uint32_t candidate) {
    unsigned current = atomic_load_explicit(peak, memory_order_relaxed);
    while (candidate > current) {
        if (atomic_compare_exchange_weak_explicit(peak,
                                                  &current,
                                                  candidate,
                                                  memory_order_acq_rel,
                                                  memory_order_relaxed)) {
            return;
        }
    }
}

static void axoloty_zenoh_record_peak_u64(atomic_uint_fast64_t *peak, uint64_t candidate) {
    uint64_t current = atomic_load_explicit(peak, memory_order_relaxed);
    while (candidate > current) {
        if (atomic_compare_exchange_weak_explicit(peak,
                                                  &current,
                                                  candidate,
                                                  memory_order_acq_rel,
                                                  memory_order_relaxed)) {
            return;
        }
    }
}

static void axoloty_zenoh_release_heap_allocation(uint8_t *payload, uint32_t length) {
    if (payload == NULL) {
        return;
    }
    free(payload);
    atomic_fetch_sub_explicit(&g_active_allocations, 1, memory_order_acq_rel);
    atomic_fetch_sub_explicit(&g_active_allocated_bytes, (uint64_t)length, memory_order_acq_rel);
    atomic_fetch_add_explicit(&g_total_releases, 1, memory_order_relaxed);
}

static void axoloty_zenoh_charge_ready_sample(struct axoloty_zenoh_session *slot, uint32_t payload_length) {
    uint32_t count = (uint32_t)atomic_fetch_add_explicit(&slot->ready_sample_count, 1, memory_order_acq_rel) + 1u;
    axoloty_zenoh_record_peak_u32(&slot->peak_ready_sample_count, count);
    uint64_t bytes = atomic_fetch_add_explicit(&slot->ready_sample_bytes,
                                               (uint64_t)payload_length,
                                               memory_order_acq_rel) + (uint64_t)payload_length;
    axoloty_zenoh_record_peak_u64(&slot->peak_ready_sample_bytes, bytes);
}

static void axoloty_zenoh_uncharge_ready_sample(struct axoloty_zenoh_session *slot, uint32_t payload_length) {
    atomic_fetch_sub_explicit(&slot->ready_sample_count, 1, memory_order_acq_rel);
    atomic_fetch_sub_explicit(&slot->ready_sample_bytes, (uint64_t)payload_length, memory_order_acq_rel);
}

// Zenoh can deliver a sample with damaged content, or on another key, after a
// send had to wait for a long time (#1291). TCP and Zenoh do not notice it. So
// each publication carries a checksum as its attachment. The format is in
// docs/protocol/axoloty-1.md.
#define AXOLOTY_ZENOH_CHECKSUM_BYTES 8
static const uint8_t axoloty_zenoh_checksum_magic[4] = {'A', 'X', 'C', '1'};
static const char axoloty_zenoh_profile_prefix[] = "axoloty/1/";

// CRC-32C with eight tables, which reads eight bytes in one step.
static uint32_t g_crc_tables[8][256];

__attribute__((constructor)) static void axoloty_zenoh_fill_crc_tables(void) {
    for (uint32_t value = 0; value < 256; value++) {
        uint32_t crc = value;
        for (unsigned bit = 0; bit < 8; bit++) {
            crc = (crc >> 1) ^ ((crc & 1u) != 0 ? UINT32_C(0x82F63B78) : 0);
        }
        g_crc_tables[0][value] = crc;
    }
    for (uint32_t value = 0; value < 256; value++) {
        for (unsigned table = 1; table < 8; table++) {
            uint32_t previous = g_crc_tables[table - 1][value];
            g_crc_tables[table][value] = (previous >> 8) ^ g_crc_tables[0][previous & 0xFFu];
        }
    }
}

static uint32_t axoloty_zenoh_crc(uint32_t crc, const uint8_t *bytes, size_t length) {
    for (; length >= 8; bytes += 8, length -= 8) {
        crc ^= (uint32_t)bytes[0] | (uint32_t)bytes[1] << 8 | (uint32_t)bytes[2] << 16 | (uint32_t)bytes[3] << 24;
        crc = g_crc_tables[7][crc & 0xFFu] ^ g_crc_tables[6][(crc >> 8) & 0xFFu] ^
              g_crc_tables[5][(crc >> 16) & 0xFFu] ^ g_crc_tables[4][crc >> 24] ^
              g_crc_tables[3][bytes[4]] ^ g_crc_tables[2][bytes[5]] ^
              g_crc_tables[1][bytes[6]] ^ g_crc_tables[0][bytes[7]];
    }
    for (; length > 0; bytes++, length--) {
        crc = (crc >> 8) ^ g_crc_tables[0][(crc ^ *bytes) & 0xFFu];
    }
    return crc;
}

// The zero byte cannot occur in a key, so it separates the key from the payload.
static uint32_t axoloty_zenoh_crc_of_message(const uint8_t *key,
                                             size_t key_length,
                                             const uint8_t *payload,
                                             size_t payload_length) {
    static const uint8_t separator = 0;
    uint32_t crc = axoloty_zenoh_crc(UINT32_MAX, key, key_length);
    crc = axoloty_zenoh_crc(crc, &separator, 1);
    return axoloty_zenoh_crc(crc, payload, payload_length);
}

static void axoloty_zenoh_write_checksum(uint8_t output[AXOLOTY_ZENOH_CHECKSUM_BYTES], uint32_t crc) {
    memcpy(output, axoloty_zenoh_checksum_magic, sizeof(axoloty_zenoh_checksum_magic));
    crc = ~crc;
    for (unsigned index = 0; index < 4; index++) {
        output[4 + index] = (uint8_t)(crc >> (24 - 8 * index));
    }
}

// A sample without an attachment comes from a peer that sends no checksum. On a
// key outside the profile, an attachment can also belong to the application.
static bool axoloty_zenoh_is_intact(const struct z_loaned_bytes_t *attachment,
                                    const uint8_t *key,
                                    size_t key_length,
                                    const uint8_t *payload,
                                    size_t payload_length) {
    if (attachment == NULL) {
        return true;
    }
    uint8_t received[AXOLOTY_ZENOH_CHECKSUM_BYTES];
    struct z_bytes_reader_t reader = z_bytes_get_reader(attachment);
    size_t length = z_bytes_reader_read(&reader, received, sizeof(received));
    if (length < sizeof(received) ||
        memcmp(received, axoloty_zenoh_checksum_magic, sizeof(axoloty_zenoh_checksum_magic)) != 0) {
        size_t prefix_length = sizeof(axoloty_zenoh_profile_prefix) - 1;
        return key_length < prefix_length || memcmp(key, axoloty_zenoh_profile_prefix, prefix_length) != 0;
    }
    uint32_t crc = axoloty_zenoh_crc_of_message(key, key_length, payload, payload_length);
    // A later version can add bytes after the checksum. They are covered too.
    uint8_t extension[64];
    while ((length = z_bytes_reader_read(&reader, extension, sizeof(extension))) > 0) {
        crc = axoloty_zenoh_crc(crc, extension, length);
    }
    uint8_t expected[AXOLOTY_ZENOH_CHECKSUM_BYTES];
    axoloty_zenoh_write_checksum(expected, crc);
    return memcmp(received, expected, sizeof(expected)) == 0;
}

// `z_open()` is synchronous and safe to run concurrently across distinct
// `zenoh-c` sessions; each host binding holds only its per-instance lock across
// `z_open()` after atomic slot reservation in `g_sessions`. Keep each unicast
// link open bounded so a stalled endpoint cannot block that binding's own
// lifecycle indefinitely without blocking other bindings in the process.
// Router-link recovery uses the existing session and does not call `z_open()`
// again.
#define AXOLOTY_ZENOH_LINK_OPEN_TIMEOUT_MS "5000"

_Static_assert(AXOLOTY_ZENOH_MAX_SESSIONS == 4,
               "callback slot tokens reserve exactly 2 bits for four session slots");
_Static_assert((AXOLOTY_ZENOH_MAX_SUBSCRIBERS & (AXOLOTY_ZENOH_MAX_SUBSCRIBERS - 1)) == 0,
               "subscriber slot count must be a power of two for token encoding");
_Static_assert(AXOLOTY_ZENOH_MAX_SESSIONS * AXOLOTY_ZENOH_MAX_SUBSCRIBERS <= 32,
               "callback tokens reserve five low bits for session and subscriber slots");
_Static_assert((AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY & (AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY - 1)) == 0,
               "queue positions wrap, so the queue capacity must be a power of two");
_Static_assert((AXOLOTY_ZENOH_LIVELINESS_QUEUE_CAPACITY & (AXOLOTY_ZENOH_LIVELINESS_QUEUE_CAPACITY - 1)) == 0,
               "queue positions wrap, so the queue capacity must be a power of two");

// The number of unreported drops is in the upper half of `pending_gap`, and the
// position of the first one is in the lower half. One atomic holds both, because
// Zenoh calls the callback from several threads.
static void axoloty_zenoh_record_gap(struct axoloty_zenoh_subscription *subscription, unsigned position) {
    uint_fast64_t pending = atomic_load_explicit(&subscription->pending_gap, memory_order_relaxed);
    uint_fast64_t updated;
    do {
        uint32_t count = (uint32_t)(pending >> 32);
        uint32_t first = (uint32_t)pending;
        if (count == 0 || (int32_t)(position - first) < 0) {
            first = position;
        }
        if (count < UINT32_MAX) {
            count++;
        }
        updated = ((uint_fast64_t)count << 32) | first;
    } while (!atomic_compare_exchange_weak_explicit(&subscription->pending_gap, &pending, updated,
                                                    memory_order_release, memory_order_relaxed));
}

/// Takes one report of a dropped frame when all frames from before the gap were polled.
static bool axoloty_zenoh_consume_gap(struct axoloty_zenoh_subscription *subscription, unsigned dequeue_position) {
    uint_fast64_t pending = atomic_load_explicit(&subscription->pending_gap, memory_order_acquire);
    while ((pending >> 32) != 0 && (int32_t)(dequeue_position - (uint32_t)pending) >= 0) {
        if (atomic_compare_exchange_weak_explicit(&subscription->pending_gap, &pending,
                                                  pending - (UINT64_C(1) << 32),
                                                  memory_order_acq_rel, memory_order_acquire)) {
            return true;
        }
    }
    return false;
}

static bool axoloty_zenoh_consume_pending_result(atomic_uint *pending) {
    unsigned count = atomic_load_explicit(pending, memory_order_acquire);
    while (count != 0) {
        if (atomic_compare_exchange_weak_explicit(pending,
                                                  &count,
                                                  count - 1,
                                                  memory_order_acq_rel,
                                                  memory_order_acquire)) {
            return true;
        }
    }
    return false;
}

// Five low token bits encode four session slots and eight subscriber slots.
// The remaining pointer-width bits carry a generation so late callbacks
// cannot write into a reused slot.
static unsigned axoloty_zenoh_advance_subscriber_generation(struct axoloty_zenoh_subscription *subscription) {
    unsigned generation = (atomic_load_explicit(&subscription->generation, memory_order_relaxed) + 1) &
                          UINT32_C(0x07FFFFFF);
    if (generation == 0) {
        generation = 1;
    }
    atomic_store_explicit(&subscription->generation, generation, memory_order_release);
    return generation;
}

static void axoloty_zenoh_reset_receive_queue(struct axoloty_zenoh_session *slot,
                                              struct axoloty_zenoh_subscription *subscription) {
    atomic_store_explicit(&subscription->receive_enqueue_position, 0, memory_order_relaxed);
    atomic_store_explicit(&subscription->receive_dequeue_position, 0, memory_order_relaxed);
    for (unsigned index = 0; index < AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY; index++) {
        struct axoloty_zenoh_receive_frame *frame = &subscription->receive_queue[index];
        if (frame->valid) {
            axoloty_zenoh_uncharge_ready_sample(slot, frame->payload_length);
        }
        axoloty_zenoh_release_heap_allocation(frame->payload, frame->payload_length);
        frame->payload = NULL;
        frame->valid = false;
        frame->key_length = 0;
        frame->payload_length = 0;
        atomic_store_explicit(&frame->sequence, index, memory_order_relaxed);
    }
    atomic_store_explicit(&subscription->pending_gap, 0, memory_order_relaxed);
    atomic_store_explicit(&subscription->pending_oversized_results, 0, memory_order_relaxed);
    atomic_store_explicit(&subscription->pending_unsupported_results, 0, memory_order_relaxed);
    atomic_store_explicit(&subscription->pending_damaged_results, 0, memory_order_relaxed);
}

static void axoloty_zenoh_reset_receive_counters(struct axoloty_zenoh_subscription *subscription) {
    atomic_store_explicit(&subscription->dropped_frames, 0, memory_order_relaxed);
    atomic_store_explicit(&subscription->oversized_frames, 0, memory_order_relaxed);
    atomic_store_explicit(&subscription->unsupported_encoding_frames, 0, memory_order_relaxed);
}

static struct axoloty_zenoh_session *axoloty_zenoh_slot(const axoloty_zenoh_session_t *session);

static uintptr_t axoloty_zenoh_subscription_token(unsigned session_index,
                                                 unsigned subscriber_index,
                                                 unsigned generation) {
    return ((uintptr_t)generation << 5) | ((uintptr_t)subscriber_index << 2) | session_index;
}

static struct axoloty_zenoh_subscription *axoloty_zenoh_subscription_slot(
    const axoloty_zenoh_session_t *session,
    const axoloty_zenoh_subscription_t *handle) {
    struct axoloty_zenoh_session *session_slot = axoloty_zenoh_slot(session);
    uintptr_t token = (uintptr_t)handle;
    if (session_slot == NULL || handle == NULL || token == 0) {
        return NULL;
    }
    unsigned session_index = (unsigned)(token & 0x3u);
    unsigned subscriber_index = (unsigned)((token >> 2) & 0x7u);
    unsigned generation = (unsigned)(token >> 5);
    if (session_index >= AXOLOTY_ZENOH_MAX_SESSIONS ||
        subscriber_index >= AXOLOTY_ZENOH_MAX_SUBSCRIBERS ||
        session_slot != &g_sessions[session_index]) {
        return NULL;
    }
    struct axoloty_zenoh_subscription *subscription = &session_slot->subscribers[subscriber_index];
    if (!subscription->active || generation == 0 ||
        atomic_load_explicit(&subscription->generation, memory_order_acquire) != generation) {
        return NULL;
    }
    return subscription;
}

// The façade never dereferences a caller-supplied handle before proving it
// names a registry slot. A foreign pointer is rejected by identity alone.
static struct axoloty_zenoh_session *axoloty_zenoh_slot(const axoloty_zenoh_session_t *session) {
    if (session == NULL) {
        return NULL;
    }
    for (size_t index = 0; index < AXOLOTY_ZENOH_MAX_SESSIONS; index++) {
        if (session == &g_sessions[index]) {
            return &g_sessions[index];
        }
    }
    return NULL;
}

// Endpoints become JSON5 string values, so only characters that a quoted JSON5
// string can carry without escaping are admissible. The façade refuses to
// escape rather than growing an unbounded serializer.
static bool axoloty_zenoh_endpoint_is_valid(const uint8_t *endpoint, uint32_t length) {
    if (length == 0) {
        return true;
    }
    if (endpoint == NULL || length > (uint32_t)AXOLOTY_ZENOH_MAX_ENDPOINT_BYTES) {
        return false;
    }
    for (uint32_t index = 0; index < length; index++) {
        uint8_t byte = endpoint[index];
        if (byte < 0x21 || byte > 0x7E || byte == '"' || byte == '\\') {
            return false;
        }
    }
    return true;
}

static bool axoloty_zenoh_endpoints_are_valid(const axoloty_zenoh_endpoint_t *endpoints, uint32_t count,
                                              uint32_t maximum) {
    if (count > maximum || (count > 0 && endpoints == NULL)) {
        return false;
    }
    for (uint32_t index = 0; index < count; index++) {
        if (endpoints[index].length == 0 ||
            !axoloty_zenoh_endpoint_is_valid(endpoints[index].bytes, endpoints[index].length)) {
            return false;
        }
    }
    return true;
}

static bool axoloty_zenoh_config_is_valid(const axoloty_zenoh_config_t *config) {
    switch (config->mode) {
    case AXOLOTY_ZENOH_MODE_CLIENT:
        if (config->listen_endpoint_count != 0) {
            return false;
        }
        break;
    case AXOLOTY_ZENOH_MODE_PEER:
        break;
    case AXOLOTY_ZENOH_MODE_ROUTER:
        if (config->listen_endpoint_count == 0) {
            return false;
        }
        break;
    default:
        return false;
    }
    return axoloty_zenoh_endpoint_is_valid(config->connect_endpoint, config->connect_endpoint_length) &&
           axoloty_zenoh_endpoints_are_valid(config->further_connect_endpoints,
                                             config->further_connect_endpoint_count,
                                             AXOLOTY_ZENOH_MAX_ENDPOINTS - 1) &&
           axoloty_zenoh_endpoints_are_valid(config->listen_endpoints, config->listen_endpoint_count,
                                             AXOLOTY_ZENOH_MAX_ENDPOINTS);
}

static const char *axoloty_zenoh_mode_json(axoloty_zenoh_mode_t mode) {
    switch (mode) {
    case AXOLOTY_ZENOH_MODE_PEER:
        return "\"peer\"";
    case AXOLOTY_ZENOH_MODE_ROUTER:
        return "\"router\"";
    default:
        return "\"client\"";
    }
}

/// Sets a list of valid endpoints as `["<endpoint>","<endpoint>"]`. An empty list
/// keeps the default of Zenoh.
static z_result_t axoloty_zenoh_insert_endpoints(z_owned_config_t *zenoh_config, const char *key,
                                                 const axoloty_zenoh_endpoint_t *endpoints, uint32_t count) {
    if (count == 0) {
        return Z_OK;
    }
    // Each endpoint adds two quotes and one comma or bracket. The endpoints
    // contain no quote or backslash, so the array needs no escaping.
    char json[AXOLOTY_ZENOH_MAX_ENDPOINTS * (AXOLOTY_ZENOH_MAX_ENDPOINT_BYTES + 3) + 2];
    size_t length = 0;
    for (uint32_t index = 0; index < count; index++) {
        json[length++] = index == 0 ? '[' : ',';
        json[length++] = '"';
        memcpy(json + length, endpoints[index].bytes, endpoints[index].length);
        length += endpoints[index].length;
        json[length++] = '"';
    }
    json[length++] = ']';
    json[length] = '\0';
    return zc_config_insert_json5(z_config_loan_mut(zenoh_config), key, json);
}

static z_result_t axoloty_zenoh_open_zenoh_session(struct axoloty_zenoh_session *slot,
                                                    const axoloty_zenoh_config_t *config) {
    z_owned_config_t zenoh_config;
    if (z_config_default(&zenoh_config) != Z_OK) {
        return Z_EGENERIC;
    }

    z_result_t result = zc_config_insert_json5(
        z_config_loan_mut(&zenoh_config),
        Z_CONFIG_MODE_KEY,
        axoloty_zenoh_mode_json(config->mode)
    );
    if (result != Z_OK) {
        z_config_drop(z_config_move(&zenoh_config));
        return result;
    }

    result = zc_config_insert_json5(
        z_config_loan_mut(&zenoh_config),
        "transport/unicast/open_timeout",
        AXOLOTY_ZENOH_LINK_OPEN_TIMEOUT_MS
    );
    if (result != Z_OK) {
        z_config_drop(z_config_move(&zenoh_config));
        return result;
    }

    result = zc_config_insert_json5(
        z_config_loan_mut(&zenoh_config),
        Z_CONFIG_MULTICAST_SCOUTING_KEY,
        config->multicast_scouting_enabled ? "true" : "false"
    );
    if (result != Z_OK) {
        z_config_drop(z_config_move(&zenoh_config));
        return result;
    }

    result = zc_config_insert_json5(
        z_config_loan_mut(&zenoh_config),
        "scouting/gossip/enabled",
        config->gossip_scouting_enabled ? "true" : "false"
    );
    if (result != Z_OK) {
        z_config_drop(z_config_move(&zenoh_config));
        return result;
    }

    axoloty_zenoh_endpoint_t connect[AXOLOTY_ZENOH_MAX_ENDPOINTS];
    uint32_t connect_count = 0;
    if (config->connect_endpoint_length > 0) {
        connect[connect_count++] = (axoloty_zenoh_endpoint_t){
            config->connect_endpoint, config->connect_endpoint_length};
    }
    for (uint32_t index = 0; index < config->further_connect_endpoint_count; index++) {
        connect[connect_count++] = config->further_connect_endpoints[index];
    }
    result = axoloty_zenoh_insert_endpoints(&zenoh_config, Z_CONFIG_CONNECT_KEY, connect, connect_count);
    if (result == Z_OK) {
        result = axoloty_zenoh_insert_endpoints(&zenoh_config, Z_CONFIG_LISTEN_KEY,
                                                config->listen_endpoints, config->listen_endpoint_count);
    }
    if (result != Z_OK) {
        z_config_drop(z_config_move(&zenoh_config));
        return result;
    }

    z_open_options_t options;
    z_open_options_default(&options);
    result = z_open(&slot->zenoh_session, z_config_move(&zenoh_config), &options);
    if (result != Z_OK) {
        // z_open consumed the configuration and leaves the session in its
        // gravestone state; dropping the gravestone is a no-op that keeps the
        // slot ready for a later open.
        z_session_drop(z_session_move(&slot->zenoh_session));
        return result;
    }
    return Z_OK;
}

static void axoloty_zenoh_transport_event(z_loaned_transport_event_t *event, void *context) {
    uintptr_t token = (uintptr_t)context;
    struct axoloty_zenoh_session *slot = &g_sessions[token & 0x3u];
    if (atomic_load_explicit(&slot->event_generation, memory_order_acquire) != (unsigned)(token >> 2)) {
        return;
    }
    if (z_transport_event_kind(event) != Z_SAMPLE_KIND_DELETE) {
        atomic_fetch_add_explicit(&slot->opened_links, 1, memory_order_release);
        return;
    }
    atomic_fetch_add_explicit(&slot->lost_links, 1, memory_order_release);
    if (z_transport_whatami(z_transport_event_transport(event)) == Z_WHATAMI_ROUTER) {
        atomic_fetch_add_explicit(&slot->lost_routers, 1, memory_order_release);
    }
}

// The event API of zenoh-c is marked unstable. The pinned release has it.
static z_result_t axoloty_zenoh_count_link_events(struct axoloty_zenoh_session *slot) {
    unsigned generation = (atomic_load_explicit(&slot->event_generation, memory_order_relaxed) + 1) &
                          UINT32_C(0x3FFFFFFF);
    atomic_store_explicit(&slot->lost_routers, 0, memory_order_relaxed);
    atomic_store_explicit(&slot->opened_links, 0, memory_order_relaxed);
    atomic_store_explicit(&slot->lost_links, 0, memory_order_relaxed);
    atomic_store_explicit(&slot->event_generation, generation, memory_order_release);
    uintptr_t token = ((uintptr_t)generation << 2) | (uintptr_t)(slot - g_sessions);
    z_owned_closure_transport_event_t callback;
    z_closure_transport_event(&callback, axoloty_zenoh_transport_event, NULL, (void *)token);
    z_transport_events_listener_options_t options;
    z_transport_events_listener_options_default(&options);
    return z_declare_background_transport_events_listener(
        z_session_loan(&slot->zenoh_session),
        z_closure_transport_event_move(&callback),
        &options
    );
}

static void axoloty_zenoh_receive_liveliness(z_loaned_sample_t *sample, void *context) {
    uintptr_t callback_token = (uintptr_t)context;
    struct axoloty_zenoh_liveliness *liveliness = &g_sessions[callback_token & 0x3u].liveliness;
    atomic_fetch_add_explicit(&liveliness->active_callbacks, 1, memory_order_seq_cst);
    if (atomic_load_explicit(&liveliness->generation, memory_order_seq_cst) != (unsigned)(callback_token >> 2)) {
        goto callback_done;
    }
    z_view_string_t key_view;
    z_keyexpr_as_view_string(z_sample_keyexpr(sample), &key_view);
    const struct z_loaned_string_t *key_string = z_view_string_loan(&key_view);
    size_t key_length = z_string_len(key_string);
    // No host of this façade declares such a key.
    if (key_length == 0 || key_length > AXOLOTY_ZENOH_MAX_KEY_BYTES) {
        goto callback_done;
    }
    unsigned position = atomic_load_explicit(&liveliness->enqueue_position, memory_order_relaxed);
    struct axoloty_zenoh_liveliness_change *change;
    for (;;) {
        change = &liveliness->queue[position % AXOLOTY_ZENOH_LIVELINESS_QUEUE_CAPACITY];
        unsigned sequence = atomic_load_explicit(&change->sequence, memory_order_acquire);
        int32_t difference = (int32_t)(sequence - position);
        if (difference == 0) {
            if (atomic_compare_exchange_weak_explicit(&liveliness->enqueue_position, &position, position + 1,
                                                      memory_order_relaxed, memory_order_relaxed)) {
                break;
            }
        } else if (difference < 0) {
            atomic_store_explicit(&liveliness->lost_change, true, memory_order_release);
            goto callback_done;
        } else {
            position = atomic_load_explicit(&liveliness->enqueue_position, memory_order_relaxed);
        }
    }
    memcpy(change->key, z_string_data(key_string), key_length);
    change->key_length = (uint32_t)key_length;
    change->alive = z_sample_kind(sample) != Z_SAMPLE_KIND_DELETE;
    atomic_store_explicit(&change->sequence, position + 1, memory_order_release);
callback_done:
    atomic_fetch_sub_explicit(&liveliness->active_callbacks, 1, memory_order_release);
}

/// Invalidates the callback of the watch, waits for running ones and empties the queue.
static unsigned axoloty_zenoh_reset_liveliness(struct axoloty_zenoh_liveliness *liveliness) {
    unsigned generation = (atomic_load_explicit(&liveliness->generation, memory_order_relaxed) + 1) &
                          UINT32_C(0x3FFFFFFF);
    atomic_store_explicit(&liveliness->generation, generation, memory_order_seq_cst);
    while (atomic_load_explicit(&liveliness->active_callbacks, memory_order_seq_cst) != 0) {
    }
    atomic_store_explicit(&liveliness->enqueue_position, 0, memory_order_relaxed);
    atomic_store_explicit(&liveliness->dequeue_position, 0, memory_order_relaxed);
    atomic_store_explicit(&liveliness->lost_change, false, memory_order_relaxed);
    for (unsigned index = 0; index < AXOLOTY_ZENOH_LIVELINESS_QUEUE_CAPACITY; index++) {
        atomic_store_explicit(&liveliness->queue[index].sequence, index, memory_order_relaxed);
    }
    return generation;
}

/// Withdraws the token and ends the watch.
static void axoloty_zenoh_end_liveliness(struct axoloty_zenoh_liveliness *liveliness) {
    if (liveliness->has_token) {
        z_liveliness_token_drop(z_liveliness_token_move(&liveliness->token));
        liveliness->has_token = false;
    }
    if (liveliness->has_subscriber) {
        z_subscriber_drop(z_subscriber_move(&liveliness->subscriber));
        liveliness->has_subscriber = false;
    }
    (void)axoloty_zenoh_reset_liveliness(liveliness);
}

/// Checks the session and the key, and creates the key expression of a liveliness call.
static axoloty_zenoh_result_t axoloty_zenoh_liveliness_key(const axoloty_zenoh_session_t *session,
                                                           const uint8_t *key,
                                                           uint32_t key_length,
                                                           z_owned_keyexpr_t *out_key) {
    struct axoloty_zenoh_session *slot = axoloty_zenoh_slot(session);
    if (slot == NULL || key == NULL || key_length == 0 || key_length > AXOLOTY_ZENOH_MAX_KEY_BYTES ||
        memchr(key, 0, key_length) != NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (!atomic_load_explicit(&slot->open, memory_order_acquire)) {
        return AXOLOTY_ZENOH_NOT_OPEN;
    }
    if (z_keyexpr_is_canon((const char *)key, key_length) != Z_OK ||
        z_keyexpr_from_substr(out_key, (const char *)key, key_length) != Z_OK) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    return AXOLOTY_ZENOH_OK;
}

axoloty_zenoh_result_t axoloty_zenoh_declare_liveliness(axoloty_zenoh_session_t *session,
                                                        const uint8_t *key,
                                                        uint32_t key_length) {
    z_owned_keyexpr_t key_expr;
    axoloty_zenoh_result_t checked = axoloty_zenoh_liveliness_key(session, key, key_length, &key_expr);
    if (checked != AXOLOTY_ZENOH_OK) {
        return checked;
    }
    struct axoloty_zenoh_liveliness *liveliness = &session->liveliness;
    axoloty_zenoh_result_t result = AXOLOTY_ZENOH_CAPACITY_EXCEEDED;
    if (!liveliness->has_token) {
        z_liveliness_token_options_t options;
        z_liveliness_token_options_default(&options);
        liveliness->has_token = z_liveliness_declare_token(z_session_loan(&session->zenoh_session),
                                                           &liveliness->token,
                                                           z_keyexpr_loan(&key_expr),
                                                           &options) == Z_OK;
        result = liveliness->has_token ? AXOLOTY_ZENOH_OK : AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    z_keyexpr_drop(z_keyexpr_move(&key_expr));
    return result;
}

axoloty_zenoh_result_t axoloty_zenoh_watch_liveliness(axoloty_zenoh_session_t *session,
                                                      const uint8_t *key,
                                                      uint32_t key_length) {
    z_owned_keyexpr_t key_expr;
    axoloty_zenoh_result_t checked = axoloty_zenoh_liveliness_key(session, key, key_length, &key_expr);
    if (checked != AXOLOTY_ZENOH_OK) {
        return checked;
    }
    struct axoloty_zenoh_liveliness *liveliness = &session->liveliness;
    axoloty_zenoh_result_t result = AXOLOTY_ZENOH_CAPACITY_EXCEEDED;
    if (!liveliness->has_subscriber) {
        uintptr_t callback_token = ((uintptr_t)axoloty_zenoh_reset_liveliness(liveliness) << 2) |
                                   (uintptr_t)(session - g_sessions);
        z_owned_closure_sample_t callback;
        z_closure_sample(&callback, axoloty_zenoh_receive_liveliness, NULL, (void *)callback_token);
        z_liveliness_subscriber_options_t options;
        z_liveliness_subscriber_options_default(&options);
        options.history = true;
        liveliness->has_subscriber = z_liveliness_declare_subscriber(z_session_loan(&session->zenoh_session),
                                                                     &liveliness->subscriber,
                                                                     z_keyexpr_loan(&key_expr),
                                                                     z_closure_sample_move(&callback),
                                                                     &options) == Z_OK;
        result = liveliness->has_subscriber ? AXOLOTY_ZENOH_OK : AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    z_keyexpr_drop(z_keyexpr_move(&key_expr));
    return result;
}

/// Frees the oldest waiting change for a new one.
static void axoloty_zenoh_release_liveliness_change(struct axoloty_zenoh_liveliness *liveliness, unsigned position) {
    atomic_store_explicit(&liveliness->queue[position % AXOLOTY_ZENOH_LIVELINESS_QUEUE_CAPACITY].sequence,
                          position + AXOLOTY_ZENOH_LIVELINESS_QUEUE_CAPACITY, memory_order_release);
    atomic_store_explicit(&liveliness->dequeue_position, position + 1, memory_order_relaxed);
}

axoloty_zenoh_result_t axoloty_zenoh_poll_liveliness(axoloty_zenoh_session_t *session,
                                                     uint8_t *key,
                                                     uint32_t key_capacity,
                                                     uint32_t *out_key_length,
                                                     bool *out_alive) {
    struct axoloty_zenoh_session *slot = axoloty_zenoh_slot(session);
    if (slot == NULL || key == NULL || out_key_length == NULL || out_alive == NULL ||
        key_capacity < AXOLOTY_ZENOH_MAX_KEY_BYTES) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    *out_key_length = 0;
    *out_alive = false;
    if (!atomic_load_explicit(&slot->open, memory_order_acquire)) {
        return AXOLOTY_ZENOH_NOT_OPEN;
    }
    struct axoloty_zenoh_liveliness *liveliness = &slot->liveliness;
    unsigned position = atomic_load_explicit(&liveliness->dequeue_position, memory_order_relaxed);
    if (atomic_exchange_explicit(&liveliness->lost_change, false, memory_order_acq_rel)) {
        // The lost change can be newer than the waiting ones. Without it they
        // would show a living host as gone, so none of them is reported.
        while (atomic_load_explicit(
                   &liveliness->queue[position % AXOLOTY_ZENOH_LIVELINESS_QUEUE_CAPACITY].sequence,
                   memory_order_acquire) == position + 1) {
            axoloty_zenoh_release_liveliness_change(liveliness, position);
            position++;
        }
        return AXOLOTY_ZENOH_QUEUE_FULL;
    }
    struct axoloty_zenoh_liveliness_change *change =
        &liveliness->queue[position % AXOLOTY_ZENOH_LIVELINESS_QUEUE_CAPACITY];
    if (atomic_load_explicit(&change->sequence, memory_order_acquire) != position + 1) {
        return AXOLOTY_ZENOH_QUEUE_EMPTY;
    }
    memcpy(key, change->key, change->key_length);
    *out_key_length = change->key_length;
    *out_alive = change->alive;
    axoloty_zenoh_release_liveliness_change(liveliness, position);
    return AXOLOTY_ZENOH_OK;
}

axoloty_zenoh_result_t axoloty_zenoh_open(const axoloty_zenoh_config_t *config,
                                          axoloty_zenoh_session_t **out_session) {
    return axoloty_zenoh_open_with_payload_limit(config, AXOLOTY_ZENOH_MAX_PAYLOAD_BYTES, out_session);
}

axoloty_zenoh_result_t axoloty_zenoh_open_with_payload_limit(const axoloty_zenoh_config_t *config,
                                                             uint32_t max_payload_bytes,
                                                             axoloty_zenoh_session_t **out_session) {
    if (out_session == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    *out_session = NULL;
    if (config == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (max_payload_bytes == 0 || max_payload_bytes > AXOLOTY_ZENOH_MAX_HOSTED_PAYLOAD_BYTES) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (!axoloty_zenoh_config_is_valid(config)) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }

    struct axoloty_zenoh_session *slot = NULL;
    for (size_t index = 0; index < AXOLOTY_ZENOH_MAX_SESSIONS; index++) {
        bool expected = false;
        if (atomic_compare_exchange_strong_explicit(&g_sessions[index].reserved,
                                                    &expected,
                                                    true,
                                                    memory_order_acq_rel,
                                                    memory_order_acquire)) {
            slot = &g_sessions[index];
            break;
        }
    }
    if (slot == NULL) {
        return AXOLOTY_ZENOH_CAPACITY_EXCEEDED;
    }

    if (axoloty_zenoh_open_zenoh_session(slot, config) != Z_OK) {
        atomic_store_explicit(&slot->reserved, false, memory_order_release);
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    if (axoloty_zenoh_count_link_events(slot) != Z_OK) {
        z_session_drop(z_session_move(&slot->zenoh_session));
        atomic_store_explicit(&slot->reserved, false, memory_order_release);
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    slot->max_payload_bytes = max_payload_bytes;
    atomic_store_explicit(&slot->ready_sample_count, 0, memory_order_relaxed);
    atomic_store_explicit(&slot->peak_ready_sample_count, 0, memory_order_relaxed);
    atomic_store_explicit(&slot->ready_sample_bytes, 0, memory_order_relaxed);
    atomic_store_explicit(&slot->peak_ready_sample_bytes, 0, memory_order_relaxed);
    for (unsigned index = 0; index < AXOLOTY_ZENOH_MAX_SUBSCRIBERS; index++) {
        struct axoloty_zenoh_subscription *subscription = &slot->subscribers[index];
        subscription->active = false;
        subscription->max_payload_bytes = max_payload_bytes;
        subscription->key_length = 0;
        axoloty_zenoh_reset_receive_queue(slot, subscription);
        axoloty_zenoh_reset_receive_counters(subscription);
    }
    atomic_store_explicit(&slot->open, true, memory_order_release);
    *out_session = slot;
    return AXOLOTY_ZENOH_OK;
}

axoloty_zenoh_result_t axoloty_zenoh_close(axoloty_zenoh_session_t *session) {
    struct axoloty_zenoh_session *slot = axoloty_zenoh_slot(session);
    if (slot == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (!atomic_load_explicit(&slot->open, memory_order_acquire)) {
        return AXOLOTY_ZENOH_NOT_OPEN;
    }

    for (unsigned index = 0; index < AXOLOTY_ZENOH_MAX_SUBSCRIBERS; index++) {
        struct axoloty_zenoh_subscription *subscription = &slot->subscribers[index];
        if (subscription->active) {
            uintptr_t token = 0;
            for (unsigned session_index = 0; session_index < AXOLOTY_ZENOH_MAX_SESSIONS; session_index++) {
                if (slot == &g_sessions[session_index]) {
                    token = axoloty_zenoh_subscription_token(session_index,
                                                             index,
                                                             atomic_load_explicit(&subscription->generation,
                                                                                  memory_order_relaxed));
                    break;
                }
            }
            (void)axoloty_zenoh_unsubscribe(session, (axoloty_zenoh_subscription_t *)token);
        }
    }

    axoloty_zenoh_end_liveliness(&slot->liveliness);

    z_close_options_t options;
    z_close_options_default(&options);
    z_result_t result = z_close(z_session_loan_mut(&slot->zenoh_session), &options);
    z_session_drop(z_session_move(&slot->zenoh_session));
    atomic_store_explicit(&slot->open, false, memory_order_release);
    atomic_store_explicit(&slot->reserved, false, memory_order_release);
    return result == Z_OK ? AXOLOTY_ZENOH_OK : AXOLOTY_ZENOH_TRANSPORT_ERROR;
}

axoloty_zenoh_result_t axoloty_zenoh_state(const axoloty_zenoh_session_t *session,
                                           axoloty_zenoh_session_state_t *out_state) {
    if (out_state == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    *out_state = AXOLOTY_ZENOH_SESSION_CLOSED;
    struct axoloty_zenoh_session *slot = axoloty_zenoh_slot(session);
    if (slot == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    *out_state = atomic_load_explicit(&slot->open, memory_order_acquire)
        ? AXOLOTY_ZENOH_SESSION_OPEN
        : AXOLOTY_ZENOH_SESSION_CLOSED;
    return AXOLOTY_ZENOH_OK;
}

static void axoloty_zenoh_count_router(const z_id_t *router_id, void *context) {
    (void)router_id;
    uint32_t *count = context;
    (*count)++;
}

axoloty_zenoh_result_t axoloty_zenoh_connected_router_count(const axoloty_zenoh_session_t *session,
                                                            uint32_t *out_count) {
    if (out_count == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    *out_count = 0;
    struct axoloty_zenoh_session *slot = axoloty_zenoh_slot(session);
    if (slot == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (!atomic_load_explicit(&slot->open, memory_order_acquire)) {
        return AXOLOTY_ZENOH_NOT_OPEN;
    }

    z_owned_closure_zid_t callback;
    z_closure_zid(&callback, axoloty_zenoh_count_router, NULL, out_count);
    z_result_t result = z_info_routers_zid(
        z_session_loan(&slot->zenoh_session),
        z_closure_zid_move(&callback)
    );
    if (result != Z_OK) {
        *out_count = 0;
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    return AXOLOTY_ZENOH_OK;
}

axoloty_zenoh_result_t axoloty_zenoh_publish(const axoloty_zenoh_session_t *session,
                                             const uint8_t *key,
                                             uint32_t key_length,
                                             const uint8_t *payload,
                                             uint32_t payload_length) {
    struct axoloty_zenoh_session *slot = axoloty_zenoh_slot(session);
    if (slot == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (!atomic_load_explicit(&slot->open, memory_order_acquire)) {
        return AXOLOTY_ZENOH_NOT_OPEN;
    }
    if (key == NULL || key_length == 0 || key_length > AXOLOTY_ZENOH_MAX_KEY_BYTES) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (payload == NULL && payload_length != 0) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (payload_length > slot->max_payload_bytes) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (z_keyexpr_is_canon((const char *)key, key_length) != Z_OK) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    for (uint32_t index = 0; index < key_length; index++) {
        if (key[index] == 0) {
            return AXOLOTY_ZENOH_INVALID_ARGUMENT;
        }
    }

    z_owned_keyexpr_t key_expr;
    if (z_keyexpr_from_substr(&key_expr, (const char *)key, key_length) != Z_OK) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }

    z_owned_bytes_t owned_payload;
    if (z_bytes_copy_from_buf(&owned_payload, payload, payload_length) != Z_OK) {
        z_keyexpr_drop(z_keyexpr_move(&key_expr));
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }

    uint8_t checksum[AXOLOTY_ZENOH_CHECKSUM_BYTES];
    axoloty_zenoh_write_checksum(checksum,
                                 axoloty_zenoh_crc_of_message(key, key_length, payload, payload_length));
    z_owned_bytes_t attachment;
    if (z_bytes_copy_from_buf(&attachment, checksum, sizeof(checksum)) != Z_OK) {
        z_bytes_drop(z_bytes_move(&owned_payload));
        z_keyexpr_drop(z_keyexpr_move(&key_expr));
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }

    // Zenoh carries only the `axoloty/1` CBOR profile, so every publication
    // is labelled `application/cbor` for peers that inspect the hint.
    z_owned_encoding_t encoding;
    z_encoding_clone(&encoding, z_encoding_application_cbor());

    z_put_options_t options;
    z_put_options_default(&options);
    options.encoding = z_encoding_move(&encoding);
    options.attachment = z_bytes_move(&attachment);
    // A full TX queue makes the caller wait. The default drops the publication and reports success.
    options.congestion_control = Z_CONGESTION_CONTROL_BLOCK;
    z_result_t result = z_put(
        z_session_loan(&slot->zenoh_session),
        z_keyexpr_loan(&key_expr),
        z_bytes_move(&owned_payload),
        &options
    );
    z_keyexpr_drop(z_keyexpr_move(&key_expr));
    return result == Z_OK ? AXOLOTY_ZENOH_OK : AXOLOTY_ZENOH_TRANSPORT_ERROR;
}

static void axoloty_zenoh_receive_sample(z_loaned_sample_t *sample, void *context) {
    uintptr_t token = (uintptr_t)context;
    unsigned session_index = (unsigned)(token & 0x3u);
    unsigned subscriber_index = (unsigned)((token >> 2) & 0x7u);
    unsigned generation = (unsigned)(token >> 5);
    // Callback contexts are minted by this façade; keep the bounds explicit
    // before indexing fixed registries, including for a future pico backend.
    assert(session_index < AXOLOTY_ZENOH_MAX_SESSIONS);
    assert(subscriber_index < AXOLOTY_ZENOH_MAX_SUBSCRIBERS);
    struct axoloty_zenoh_session *slot = &g_sessions[session_index];
    struct axoloty_zenoh_subscription *subscription = &slot->subscribers[subscriber_index];
    atomic_fetch_add_explicit(&subscription->active_callbacks, 1, memory_order_seq_cst);
    if (!atomic_load_explicit(&subscription->callback_enabled, memory_order_seq_cst) ||
        atomic_load_explicit(&subscription->generation, memory_order_acquire) != generation) {
        atomic_fetch_sub_explicit(&subscription->active_callbacks, 1, memory_order_release);
        return;
    }
    const struct z_loaned_keyexpr_t *sample_key = z_sample_keyexpr(sample);
    z_view_string_t key_view;
    z_keyexpr_as_view_string(sample_key, &key_view);
    const struct z_loaned_string_t *key_string = z_view_string_loan(&key_view);
    size_t key_length = z_string_len(key_string);
    const struct z_loaned_bytes_t *sample_payload = z_sample_payload(sample);
    size_t payload_length = z_bytes_len(sample_payload);

    if (key_length == 0 || key_length > AXOLOTY_ZENOH_MAX_KEY_BYTES ||
        payload_length > (size_t)UINT32_MAX ||
        payload_length > (size_t)subscription->max_payload_bytes) {
        atomic_fetch_add_explicit(&subscription->pending_oversized_results, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&subscription->oversized_frames, 1, memory_order_release);
        goto callback_done;
    }

    // Zenoh `Encoding` is advisory (ADR 0008, docs/protocol/axoloty-1.md).
    // Admission is decided by the validated route profile downstream, never by
    // the hint, so a sample labelled with any encoding, or with none, is
    // admitted unchanged. A non-CBOR label is counted and reported once as a
    // diagnostic; a payload that is not valid CBOR fails later as a structured
    // rejection.
    const struct z_loaned_encoding_t *sample_encoding = z_sample_encoding(sample);
    if (sample_encoding == NULL ||
        !z_encoding_equals(sample_encoding, z_encoding_application_cbor())) {
        atomic_fetch_add_explicit(&subscription->pending_unsupported_results, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&subscription->unsupported_encoding_frames, 1, memory_order_release);
    }

    // Concurrent callbacks can each pass this check once, so the sum can exceed
    // the limit by one frame for each of Zenoh's receive threads.
    if (atomic_load_explicit(&slot->ready_sample_bytes, memory_order_acquire) + payload_length >
        AXOLOTY_ZENOH_MAX_READY_SAMPLE_BYTES) {
        axoloty_zenoh_record_gap(
            subscription, atomic_load_explicit(&subscription->receive_enqueue_position, memory_order_relaxed));
        atomic_fetch_add_explicit(&subscription->dropped_frames, 1, memory_order_release);
        goto callback_done;
    }

    unsigned position = atomic_load_explicit(&subscription->receive_enqueue_position, memory_order_relaxed);
    struct axoloty_zenoh_receive_frame *frame;
    for (;;) {
        frame = &subscription->receive_queue[position % AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY];
        unsigned sequence = atomic_load_explicit(&frame->sequence, memory_order_acquire);
        int32_t difference = (int32_t)(sequence - position);
        if (difference == 0) {
            if (atomic_compare_exchange_weak_explicit(&subscription->receive_enqueue_position,
                                                      &position,
                                                      position + 1,
                                                      memory_order_relaxed,
                                                      memory_order_relaxed)) {
                break;
            }
        } else if (difference < 0) {
            axoloty_zenoh_record_gap(subscription, position);
            atomic_fetch_add_explicit(&subscription->dropped_frames, 1, memory_order_release);
            goto callback_done;
        } else {
            position = atomic_load_explicit(&subscription->receive_enqueue_position, memory_order_relaxed);
        }
    }
    if (frame->payload != NULL) {
        axoloty_zenoh_release_heap_allocation(frame->payload, frame->payload_length);
        frame->payload = NULL;
    }
    uint8_t *owned_payload = NULL;
    if (payload_length > 0) {
        owned_payload = malloc(payload_length);
        if (owned_payload == NULL) {
            frame->valid = false;
            frame->key_length = 0;
            frame->payload_length = 0;
            axoloty_zenoh_record_gap(subscription, position);
            atomic_fetch_add_explicit(&subscription->dropped_frames, 1, memory_order_release);
            atomic_store_explicit(&frame->sequence, position + 1, memory_order_release);
            goto callback_done;
        }
        atomic_fetch_add_explicit(&g_active_allocations, 1, memory_order_acq_rel);
        atomic_fetch_add_explicit(&g_active_allocated_bytes, (uint64_t)payload_length, memory_order_acq_rel);
        atomic_fetch_add_explicit(&g_total_allocations, 1, memory_order_relaxed);
        struct z_bytes_reader_t reader = z_bytes_get_reader(sample_payload);
        size_t copied = z_bytes_reader_read(&reader, owned_payload, payload_length);
        if (copied != payload_length) {
            axoloty_zenoh_release_heap_allocation(owned_payload, (uint32_t)payload_length);
            frame->valid = false;
            frame->key_length = 0;
            frame->payload_length = 0;
            atomic_fetch_add_explicit(&subscription->pending_oversized_results, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&subscription->oversized_frames, 1, memory_order_release);
            atomic_store_explicit(&frame->sequence, position + 1, memory_order_release);
            goto callback_done;
        }
    }
    memcpy(frame->key, z_string_data(key_string), key_length);
    if (!axoloty_zenoh_is_intact(z_sample_attachment(sample), frame->key, key_length, owned_payload, payload_length)) {
        axoloty_zenoh_release_heap_allocation(owned_payload, (uint32_t)payload_length);
        frame->valid = false;
        frame->key_length = 0;
        frame->payload_length = 0;
        atomic_fetch_add_explicit(&subscription->pending_damaged_results, 1, memory_order_release);
        atomic_store_explicit(&frame->sequence, position + 1, memory_order_release);
        goto callback_done;
    }
    frame->payload = owned_payload;
    frame->valid = true;
    frame->key_length = (uint32_t)key_length;
    frame->payload_length = (uint32_t)payload_length;
    axoloty_zenoh_charge_ready_sample(slot, (uint32_t)payload_length);
    atomic_store_explicit(&frame->sequence, position + 1, memory_order_release);
callback_done:
    atomic_fetch_sub_explicit(&subscription->active_callbacks, 1, memory_order_release);
}

axoloty_zenoh_result_t axoloty_zenoh_subscribe(const axoloty_zenoh_session_t *session,
                                               const uint8_t *key,
                                               uint32_t key_length,
                                               axoloty_zenoh_subscription_t **out_subscription) {
    if (out_subscription == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    *out_subscription = NULL;
    struct axoloty_zenoh_session *slot = axoloty_zenoh_slot(session);
    if (slot == NULL || key == NULL || key_length == 0 || key_length > AXOLOTY_ZENOH_MAX_KEY_BYTES) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (!atomic_load_explicit(&slot->open, memory_order_acquire)) {
        return AXOLOTY_ZENOH_NOT_OPEN;
    }
    struct axoloty_zenoh_subscription *subscription = NULL;
    unsigned subscriber_index = 0;
    for (; subscriber_index < AXOLOTY_ZENOH_MAX_SUBSCRIBERS; subscriber_index++) {
        if (!slot->subscribers[subscriber_index].active) {
            subscription = &slot->subscribers[subscriber_index];
            break;
        }
    }
    if (subscription == NULL) {
        return AXOLOTY_ZENOH_CAPACITY_EXCEEDED;
    }
    for (uint32_t index = 0; index < key_length; index++) {
        if (key[index] == 0) {
            return AXOLOTY_ZENOH_INVALID_ARGUMENT;
        }
    }
    if (z_keyexpr_is_canon((const char *)key, key_length) != Z_OK) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    z_owned_keyexpr_t key_expr;
    if (z_keyexpr_from_substr(&key_expr, (const char *)key, key_length) != Z_OK) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }

    unsigned session_index = 0;
    while (session != &g_sessions[session_index]) {
        session_index++;
    }
    subscription->max_payload_bytes = slot->max_payload_bytes;
    axoloty_zenoh_reset_receive_queue(slot, subscription);
    axoloty_zenoh_reset_receive_counters(subscription);
    unsigned generation = axoloty_zenoh_advance_subscriber_generation(subscription);
    uintptr_t callback_token = axoloty_zenoh_subscription_token(session_index, subscriber_index, generation);
    z_owned_closure_sample_t callback;
    z_closure_sample(&callback, axoloty_zenoh_receive_sample, NULL, (void *)callback_token);
    z_subscriber_options_t options;
    z_subscriber_options_default(&options);
    atomic_store_explicit(&subscription->callback_enabled, true, memory_order_seq_cst);
    z_result_t result = z_declare_subscriber(
        z_session_loan(&slot->zenoh_session),
        &subscription->zenoh_subscriber,
        z_keyexpr_loan(&key_expr),
        z_closure_sample_move(&callback),
        &options
    );
    z_keyexpr_drop(z_keyexpr_move(&key_expr));
    if (result != Z_OK) {
        atomic_store_explicit(&subscription->callback_enabled, false, memory_order_seq_cst);
        (void)axoloty_zenoh_advance_subscriber_generation(subscription);
        while (atomic_load_explicit(&subscription->active_callbacks, memory_order_acquire) != 0) {
        }
        axoloty_zenoh_reset_receive_queue(slot, subscription);
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    memcpy(subscription->key, key, key_length);
    subscription->key_length = key_length;
    subscription->active = true;
    *out_subscription = (axoloty_zenoh_subscription_t *)callback_token;
    return AXOLOTY_ZENOH_OK;
}

static axoloty_zenoh_result_t axoloty_zenoh_remove_subscription(
    struct axoloty_zenoh_session *slot,
    struct axoloty_zenoh_subscription *subscription) {
    atomic_store_explicit(&subscription->callback_enabled, false, memory_order_seq_cst);
    (void)axoloty_zenoh_advance_subscriber_generation(subscription);
    z_subscriber_drop(z_subscriber_move(&subscription->zenoh_subscriber));
    while (atomic_load_explicit(&subscription->active_callbacks, memory_order_acquire) != 0) {
    }
    subscription->active = false;
    subscription->key_length = 0;
    axoloty_zenoh_reset_receive_queue(slot, subscription);
    return AXOLOTY_ZENOH_OK;
}

axoloty_zenoh_result_t axoloty_zenoh_unsubscribe(const axoloty_zenoh_session_t *session,
                                                 axoloty_zenoh_subscription_t *handle) {
    struct axoloty_zenoh_session *slot = axoloty_zenoh_slot(session);
    if (slot == NULL || handle == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (!atomic_load_explicit(&slot->open, memory_order_acquire)) {
        return AXOLOTY_ZENOH_NOT_OPEN;
    }
    struct axoloty_zenoh_subscription *subscription = axoloty_zenoh_subscription_slot(session, handle);
    return subscription == NULL ? AXOLOTY_ZENOH_INVALID_ARGUMENT :
        axoloty_zenoh_remove_subscription(slot, subscription);
}

static axoloty_zenoh_result_t axoloty_zenoh_next_notification_or_empty(
    struct axoloty_zenoh_subscription *subscription) {
    if (axoloty_zenoh_consume_pending_result(&subscription->pending_oversized_results)) {
        return AXOLOTY_ZENOH_FRAME_TOO_LARGE;
    }
    if (axoloty_zenoh_consume_pending_result(&subscription->pending_damaged_results)) {
        return AXOLOTY_ZENOH_DAMAGED_FRAME;
    }
    if (axoloty_zenoh_consume_pending_result(&subscription->pending_unsupported_results)) {
        return AXOLOTY_ZENOH_UNSUPPORTED_ENCODING;
    }
    return AXOLOTY_ZENOH_QUEUE_EMPTY;
}

axoloty_zenoh_result_t axoloty_zenoh_poll(const axoloty_zenoh_session_t *session,
                                          const axoloty_zenoh_subscription_t *handle,
                                          uint8_t *key,
                                          uint32_t key_capacity,
                                          uint32_t *out_key_length,
                                          uint8_t *payload,
                                          uint32_t payload_capacity,
                                          uint32_t *out_payload_length) {
    struct axoloty_zenoh_session *slot = axoloty_zenoh_slot(session);
    if (slot == NULL || out_key_length == NULL || out_payload_length == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    *out_key_length = 0;
    *out_payload_length = 0;
    if (!atomic_load_explicit(&slot->open, memory_order_acquire)) {
        return AXOLOTY_ZENOH_NOT_OPEN;
    }
    struct axoloty_zenoh_subscription *subscription = axoloty_zenoh_subscription_slot(session, handle);
    if (subscription == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    for (;;) {
        unsigned position = atomic_load_explicit(&subscription->receive_dequeue_position, memory_order_relaxed);
        struct axoloty_zenoh_receive_frame *frame =
            &subscription->receive_queue[position % AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY];
        // Read the sequence before the gap. A frame from after a gap then also
        // makes the gap visible, so the frame cannot overtake the report.
        unsigned sequence = atomic_load_explicit(&frame->sequence, memory_order_acquire);
        if (axoloty_zenoh_consume_gap(subscription, position)) {
            return AXOLOTY_ZENOH_QUEUE_FULL;
        }
        if (sequence != position + 1) {
            return axoloty_zenoh_next_notification_or_empty(subscription);
        }
        if (!frame->valid) {
            axoloty_zenoh_release_heap_allocation(frame->payload, frame->payload_length);
            frame->payload = NULL;
            frame->key_length = 0;
            frame->payload_length = 0;
            atomic_store_explicit(&frame->sequence, position + AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY,
                                  memory_order_release);
            atomic_store_explicit(&subscription->receive_dequeue_position, position + 1, memory_order_relaxed);
            continue;
        }
        if ((key == NULL && frame->key_length != 0) || (payload == NULL && frame->payload_length != 0) ||
            key_capacity < frame->key_length || payload_capacity < frame->payload_length) {
            return AXOLOTY_ZENOH_INVALID_ARGUMENT;
        }
        if (frame->key_length > 0) memcpy(key, frame->key, frame->key_length);
        if (frame->payload_length > 0 && frame->payload != NULL) {
            memcpy(payload, frame->payload, frame->payload_length);
        }
        *out_key_length = frame->key_length;
        *out_payload_length = frame->payload_length;
        axoloty_zenoh_uncharge_ready_sample(slot, frame->payload_length);
        axoloty_zenoh_release_heap_allocation(frame->payload, frame->payload_length);
        frame->payload = NULL;
        frame->valid = false;
        frame->key_length = 0;
        frame->payload_length = 0;
        atomic_store_explicit(&frame->sequence, position + AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY,
                              memory_order_release);
        atomic_store_explicit(&subscription->receive_dequeue_position, position + 1, memory_order_relaxed);
        return AXOLOTY_ZENOH_OK;
    }
}

axoloty_zenoh_result_t axoloty_zenoh_poll_sample(const axoloty_zenoh_session_t *session,
                                                 const axoloty_zenoh_subscription_t *handle,
                                                 axoloty_zenoh_sample_t *out_sample) {
    if (out_sample == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    out_sample->key_length = 0;
    out_sample->payload_length = 0;
    out_sample->payload = NULL;
    struct axoloty_zenoh_session *slot = axoloty_zenoh_slot(session);
    if (slot == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (!atomic_load_explicit(&slot->open, memory_order_acquire)) {
        return AXOLOTY_ZENOH_NOT_OPEN;
    }
    struct axoloty_zenoh_subscription *subscription = axoloty_zenoh_subscription_slot(session, handle);
    if (subscription == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    for (;;) {
        unsigned position = atomic_load_explicit(&subscription->receive_dequeue_position, memory_order_relaxed);
        struct axoloty_zenoh_receive_frame *frame =
            &subscription->receive_queue[position % AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY];
        // Read the sequence before the gap. A frame from after a gap then also
        // makes the gap visible, so the frame cannot overtake the report.
        unsigned sequence = atomic_load_explicit(&frame->sequence, memory_order_acquire);
        if (axoloty_zenoh_consume_gap(subscription, position)) {
            return AXOLOTY_ZENOH_QUEUE_FULL;
        }
        if (sequence != position + 1) {
            return axoloty_zenoh_next_notification_or_empty(subscription);
        }
        if (!frame->valid) {
            axoloty_zenoh_release_heap_allocation(frame->payload, frame->payload_length);
            frame->payload = NULL;
            frame->key_length = 0;
            frame->payload_length = 0;
            atomic_store_explicit(&frame->sequence, position + AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY,
                                  memory_order_release);
            atomic_store_explicit(&subscription->receive_dequeue_position, position + 1, memory_order_relaxed);
            continue;
        }
        if (frame->key_length > 0) {
            memcpy(out_sample->key, frame->key, frame->key_length);
        }
        out_sample->key_length = frame->key_length;
        out_sample->payload_length = frame->payload_length;
        out_sample->payload = frame->payload;
        axoloty_zenoh_uncharge_ready_sample(slot, frame->payload_length);
        frame->payload = NULL;
        frame->valid = false;
        frame->key_length = 0;
        frame->payload_length = 0;
        atomic_store_explicit(&frame->sequence, position + AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY,
                              memory_order_release);
        atomic_store_explicit(&subscription->receive_dequeue_position, position + 1, memory_order_relaxed);
        return AXOLOTY_ZENOH_OK;
    }
}

void axoloty_zenoh_sample_release(axoloty_zenoh_sample_t *sample) {
    if (sample == NULL) {
        return;
    }
    axoloty_zenoh_release_heap_allocation(sample->payload, sample->payload_length);
    sample->payload = NULL;
    sample->key_length = 0;
    sample->payload_length = 0;
}

axoloty_zenoh_result_t axoloty_zenoh_lost_router_count(const axoloty_zenoh_session_t *session,
                                                       uint32_t *out_count) {
    if (out_count == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    *out_count = 0;
    struct axoloty_zenoh_session *slot = axoloty_zenoh_slot(session);
    if (slot == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (!atomic_load_explicit(&slot->open, memory_order_acquire)) {
        return AXOLOTY_ZENOH_NOT_OPEN;
    }
    *out_count = (uint32_t)atomic_load_explicit(&slot->lost_routers, memory_order_acquire);
    return AXOLOTY_ZENOH_OK;
}

static void axoloty_zenoh_count_link(z_loaned_transport_t *transport, void *context) {
    (void)transport;
    uint32_t *count = context;
    (*count)++;
}

axoloty_zenoh_result_t axoloty_zenoh_link_status(const axoloty_zenoh_session_t *session,
                                                 axoloty_zenoh_link_status_t *out_status) {
    if (out_status == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    *out_status = (axoloty_zenoh_link_status_t){0};
    struct axoloty_zenoh_session *slot = axoloty_zenoh_slot(session);
    if (slot == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (!atomic_load_explicit(&slot->open, memory_order_acquire)) {
        return AXOLOTY_ZENOH_NOT_OPEN;
    }
    z_owned_closure_transport_t callback;
    z_closure_transport(&callback, axoloty_zenoh_count_link, NULL, &out_status->count);
    if (z_info_transports(z_session_loan(&slot->zenoh_session), z_closure_transport_move(&callback)) != Z_OK) {
        out_status->count = 0;
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    out_status->opened = (uint32_t)atomic_load_explicit(&slot->opened_links, memory_order_acquire);
    out_status->lost = (uint32_t)atomic_load_explicit(&slot->lost_links, memory_order_acquire);
    return AXOLOTY_ZENOH_OK;
}

axoloty_zenoh_result_t axoloty_zenoh_memory_stats(const axoloty_zenoh_session_t *session,
                                                  axoloty_zenoh_memory_stats_t *out_stats) {
    if (out_stats == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    memset(out_stats, 0, sizeof(*out_stats));
    struct axoloty_zenoh_session *slot = axoloty_zenoh_slot(session);
    if (slot == NULL) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (!atomic_load_explicit(&slot->open, memory_order_acquire)) {
        return AXOLOTY_ZENOH_NOT_OPEN;
    }
    out_stats->ready_sample_count =
        (uint32_t)atomic_load_explicit(&slot->ready_sample_count, memory_order_acquire);
    out_stats->peak_ready_sample_count =
        (uint32_t)atomic_load_explicit(&slot->peak_ready_sample_count, memory_order_acquire);
    out_stats->ready_sample_bytes =
        atomic_load_explicit(&slot->ready_sample_bytes, memory_order_acquire);
    out_stats->peak_ready_sample_bytes =
        atomic_load_explicit(&slot->peak_ready_sample_bytes, memory_order_acquire);
    axoloty_zenoh_process_allocation_stats(&out_stats->active_allocations,
                                           &out_stats->active_allocated_bytes,
                                           &out_stats->total_allocations,
                                           &out_stats->total_releases);
    return AXOLOTY_ZENOH_OK;
}

void axoloty_zenoh_process_allocation_stats(uint64_t *out_active_allocations,
                                            uint64_t *out_active_bytes,
                                            uint64_t *out_total_allocations,
                                            uint64_t *out_total_releases) {
    if (out_active_allocations != NULL) {
        *out_active_allocations = atomic_load_explicit(&g_active_allocations, memory_order_acquire);
    }
    if (out_active_bytes != NULL) {
        *out_active_bytes = atomic_load_explicit(&g_active_allocated_bytes, memory_order_acquire);
    }
    if (out_total_allocations != NULL) {
        *out_total_allocations = atomic_load_explicit(&g_total_allocations, memory_order_acquire);
    }
    if (out_total_releases != NULL) {
        *out_total_releases = atomic_load_explicit(&g_total_releases, memory_order_acquire);
    }
}

axoloty_zenoh_result_t axoloty_zenoh_queue_depth(const axoloty_zenoh_session_t *session,
                                                 const axoloty_zenoh_subscription_t *handle,
                                                 uint32_t *out_depth) {
    struct axoloty_zenoh_session *slot = axoloty_zenoh_slot(session);
    if (slot == NULL || out_depth == NULL) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    if (!atomic_load_explicit(&slot->open, memory_order_acquire)) { *out_depth = 0; return AXOLOTY_ZENOH_NOT_OPEN; }
    struct axoloty_zenoh_subscription *subscription = axoloty_zenoh_subscription_slot(session, handle);
    if (subscription == NULL) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    unsigned tail = atomic_load_explicit(&subscription->receive_dequeue_position, memory_order_acquire);
    unsigned head = atomic_load_explicit(&subscription->receive_enqueue_position, memory_order_acquire);
    unsigned reserved = head - tail;
    if (reserved > AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY) reserved = AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY;
    *out_depth = 0;
    for (unsigned offset = 0; offset < reserved; offset++) {
        struct axoloty_zenoh_receive_frame *frame =
            &subscription->receive_queue[(tail + offset) % AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY];
        if (atomic_load_explicit(&frame->sequence, memory_order_acquire) != tail + offset + 1) break;
        if (frame->valid) (*out_depth)++;
    }
    return AXOLOTY_ZENOH_OK;
}

static axoloty_zenoh_result_t axoloty_zenoh_counter(const axoloty_zenoh_session_t *session,
                                                    const axoloty_zenoh_subscription_t *handle,
                                                    uint32_t *out_count,
                                                    int kind) {
    struct axoloty_zenoh_session *slot = axoloty_zenoh_slot(session);
    if (slot == NULL || out_count == NULL) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    if (!atomic_load_explicit(&slot->open, memory_order_acquire)) { *out_count = 0; return AXOLOTY_ZENOH_NOT_OPEN; }
    struct axoloty_zenoh_subscription *subscription = axoloty_zenoh_subscription_slot(session, handle);
    if (subscription == NULL) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    atomic_uint *counter = kind == 0 ? &subscription->dropped_frames
        : (kind == 1 ? &subscription->oversized_frames : &subscription->unsupported_encoding_frames);
    *out_count = atomic_load_explicit(counter, memory_order_acquire);
    return AXOLOTY_ZENOH_OK;
}

axoloty_zenoh_result_t axoloty_zenoh_dropped_frame_count(const axoloty_zenoh_session_t *session,
                                                         const axoloty_zenoh_subscription_t *handle,
                                                         uint32_t *out_count) {
    return axoloty_zenoh_counter(session, handle, out_count, 0);
}

axoloty_zenoh_result_t axoloty_zenoh_oversized_frame_count(const axoloty_zenoh_session_t *session,
                                                            const axoloty_zenoh_subscription_t *handle,
                                                            uint32_t *out_count) {
    return axoloty_zenoh_counter(session, handle, out_count, 1);
}

axoloty_zenoh_result_t axoloty_zenoh_unsupported_encoding_count(const axoloty_zenoh_session_t *session,
                                                                const axoloty_zenoh_subscription_t *handle,
                                                                uint32_t *out_count) {
    return axoloty_zenoh_counter(session, handle, out_count, 2);
}
#endif
