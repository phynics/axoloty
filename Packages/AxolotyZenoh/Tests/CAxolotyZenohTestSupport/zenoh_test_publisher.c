// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if defined(AXOLOTY_ENABLE_ZENOH) || !defined(AXOLOTY_ROOT_PACKAGE)
#include "axoloty_zenoh_test_publisher.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <zenoh.h>

struct axoloty_zenoh_test_publisher {
    z_owned_session_t session;
    atomic_size_t observed_length;
    uint8_t observed[64];
};

/// The encoding label a test publisher attaches to a sample. `DEFAULT` sends
/// the Zenoh default label, as a peer that sets no encoding would.
enum axoloty_zenoh_test_publisher_encoding {
    AXOLOTY_ZENOH_TEST_PUBLISHER_ENCODING_CBOR,
    AXOLOTY_ZENOH_TEST_PUBLISHER_ENCODING_JSON,
    AXOLOTY_ZENOH_TEST_PUBLISHER_ENCODING_DEFAULT,
};

static int32_t axoloty_zenoh_test_publisher_put_with_encoding(
    void *handle,
    const uint8_t *key,
    size_t key_length,
    const uint8_t *payload,
    size_t payload_length,
    enum axoloty_zenoh_test_publisher_encoding encoding_kind,
    const uint8_t *attachment,
    size_t attachment_length);

void *axoloty_zenoh_test_publisher_open(void) {
    struct axoloty_zenoh_test_publisher *publisher = calloc(1, sizeof(*publisher));
    if (publisher == NULL) {
        return NULL;
    }

    z_owned_config_t config;
    if (z_config_default(&config) != Z_OK) {
        free(publisher);
        return NULL;
    }
    if (zc_config_insert_json5(z_config_loan_mut(&config), Z_CONFIG_MODE_KEY, "\"peer\"") != Z_OK ||
        zc_config_insert_json5(z_config_loan_mut(&config), Z_CONFIG_MULTICAST_SCOUTING_KEY, "true") != Z_OK) {
        z_config_drop(z_config_move(&config));
        free(publisher);
        return NULL;
    }
    z_open_options_t options;
    z_open_options_default(&options);
    if (z_open(&publisher->session, z_config_move(&config), &options) != Z_OK) {
        z_session_drop(z_session_move(&publisher->session));
        free(publisher);
        return NULL;
    }
    return publisher;
}

int32_t axoloty_zenoh_test_publisher_put(void *handle,
                                         const uint8_t *key,
                                         size_t key_length,
                                         const uint8_t *payload,
                                         size_t payload_length) {
    return axoloty_zenoh_test_publisher_put_with_encoding(
        handle, key, key_length, payload, payload_length,
        AXOLOTY_ZENOH_TEST_PUBLISHER_ENCODING_CBOR, NULL, 0
    );
}

int32_t axoloty_zenoh_test_publisher_put_json(void *handle,
                                              const uint8_t *key,
                                              size_t key_length,
                                              const uint8_t *payload,
                                              size_t payload_length) {
    return axoloty_zenoh_test_publisher_put_with_encoding(
        handle, key, key_length, payload, payload_length,
        AXOLOTY_ZENOH_TEST_PUBLISHER_ENCODING_JSON, NULL, 0
    );
}

int32_t axoloty_zenoh_test_publisher_put_unlabeled(void *handle,
                                                   const uint8_t *key,
                                                   size_t key_length,
                                                   const uint8_t *payload,
                                                   size_t payload_length) {
    // Leaving the default label is what a peer that sets no encoding sends.
    return axoloty_zenoh_test_publisher_put_with_encoding(
        handle, key, key_length, payload, payload_length,
        AXOLOTY_ZENOH_TEST_PUBLISHER_ENCODING_DEFAULT, NULL, 0
    );
}

int32_t axoloty_zenoh_test_publisher_put_with_attachment(void *handle,
                                                         const uint8_t *key,
                                                         size_t key_length,
                                                         const uint8_t *payload,
                                                         size_t payload_length,
                                                         const uint8_t *attachment,
                                                         size_t attachment_length) {
    return axoloty_zenoh_test_publisher_put_with_encoding(
        handle, key, key_length, payload, payload_length,
        AXOLOTY_ZENOH_TEST_PUBLISHER_ENCODING_CBOR, attachment, attachment_length
    );
}

static void axoloty_zenoh_test_publisher_observed(z_loaned_sample_t *sample, void *context) {
    struct axoloty_zenoh_test_publisher *publisher = context;
    const struct z_loaned_bytes_t *attachment = z_sample_attachment(sample);
    if (attachment == NULL || atomic_load_explicit(&publisher->observed_length, memory_order_acquire) != 0) {
        return;
    }
    struct z_bytes_reader_t reader = z_bytes_get_reader(attachment);
    size_t length = z_bytes_reader_read(&reader, publisher->observed, sizeof(publisher->observed));
    atomic_store_explicit(&publisher->observed_length, length, memory_order_release);
}

int32_t axoloty_zenoh_test_publisher_observe(void *handle, const uint8_t *key, size_t key_length) {
    struct axoloty_zenoh_test_publisher *publisher = handle;
    z_owned_keyexpr_t key_expr;
    z_result_t result = z_keyexpr_from_substr(&key_expr, (const char *)key, key_length);
    if (result != Z_OK) {
        return result;
    }
    z_owned_closure_sample_t callback;
    z_closure_sample(&callback, axoloty_zenoh_test_publisher_observed, NULL, publisher);
    result = z_declare_background_subscriber(z_session_loan(&publisher->session),
                                             z_keyexpr_loan(&key_expr),
                                             z_closure_sample_move(&callback),
                                             NULL);
    z_keyexpr_drop(z_keyexpr_move(&key_expr));
    return result;
}

size_t axoloty_zenoh_test_publisher_observed_attachment(void *handle, uint8_t *output, size_t capacity) {
    struct axoloty_zenoh_test_publisher *publisher = handle;
    size_t length = atomic_load_explicit(&publisher->observed_length, memory_order_acquire);
    if (length > capacity) {
        length = capacity;
    }
    memcpy(output, publisher->observed, length);
    return length;
}

static int32_t axoloty_zenoh_test_publisher_put_with_encoding(
    void *handle,
    const uint8_t *key,
    size_t key_length,
    const uint8_t *payload,
    size_t payload_length,
    enum axoloty_zenoh_test_publisher_encoding encoding_kind,
    const uint8_t *attachment,
    size_t attachment_length) {
    struct axoloty_zenoh_test_publisher *publisher = handle;
    if (publisher == NULL || key == NULL || key_length == 0 ||
        (payload == NULL && payload_length != 0)) {
        return Z_EINVAL;
    }
    z_owned_keyexpr_t key_expr;
    z_result_t result = z_keyexpr_from_substr(&key_expr, (const char *)key, key_length);
    if (result != Z_OK) {
        return result;
    }
    z_owned_bytes_t bytes;
    result = z_bytes_copy_from_buf(&bytes, payload, payload_length);
    if (result != Z_OK) {
        z_keyexpr_drop(z_keyexpr_move(&key_expr));
        return result;
    }
    z_put_options_t options;
    z_put_options_default(&options);
    // A burst must reach the receive queue complete, so that only the queue
    // under test can drop samples.
    options.congestion_control = Z_CONGESTION_CONTROL_BLOCK;
    switch (encoding_kind) {
        case AXOLOTY_ZENOH_TEST_PUBLISHER_ENCODING_CBOR: {
            z_owned_encoding_t cbor_encoding;
            z_encoding_clone(&cbor_encoding, z_encoding_application_cbor());
            options.encoding = z_encoding_move(&cbor_encoding);
            break;
        }
        case AXOLOTY_ZENOH_TEST_PUBLISHER_ENCODING_JSON: {
            z_owned_encoding_t json_encoding;
            if (z_encoding_from_str(&json_encoding, "application/json") != Z_OK) {
                z_keyexpr_drop(z_keyexpr_move(&key_expr));
                z_bytes_drop(z_bytes_move(&bytes));
                return Z_EGENERIC;
            }
            options.encoding = z_encoding_move(&json_encoding);
            break;
        }
        case AXOLOTY_ZENOH_TEST_PUBLISHER_ENCODING_DEFAULT:
            break;
    }
    z_owned_bytes_t attachment_bytes;
    if (attachment != NULL && z_bytes_copy_from_buf(&attachment_bytes, attachment, attachment_length) == Z_OK) {
        options.attachment = z_bytes_move(&attachment_bytes);
    }
    result = z_put(z_session_loan(&publisher->session),
                   z_keyexpr_loan(&key_expr),
                   z_bytes_move(&bytes),
                   &options);
    z_keyexpr_drop(z_keyexpr_move(&key_expr));
    return result;
}

int32_t axoloty_zenoh_test_publisher_toggle_liveliness(void *handle,
                                                       const uint8_t *key,
                                                       size_t key_length,
                                                       size_t count) {
    struct axoloty_zenoh_test_publisher *publisher = handle;
    z_owned_keyexpr_t key_expr;
    z_result_t result = z_keyexpr_from_substr(&key_expr, (const char *)key, key_length);
    if (result != Z_OK) {
        return result;
    }
    for (size_t index = 0; index < count && result == Z_OK; index++) {
        z_liveliness_token_options_t options;
        z_liveliness_token_options_default(&options);
        z_owned_liveliness_token_t token;
        result = z_liveliness_declare_token(z_session_loan(&publisher->session), &token,
                                            z_keyexpr_loan(&key_expr), &options);
        if (result == Z_OK) {
            z_liveliness_token_drop(z_liveliness_token_move(&token));
        }
    }
    z_keyexpr_drop(z_keyexpr_move(&key_expr));
    return result;
}

void axoloty_zenoh_test_publisher_close(void *handle) {
    struct axoloty_zenoh_test_publisher *publisher = handle;
    if (publisher == NULL) {
        return;
    }
    z_close_options_t options;
    z_close_options_default(&options);
    (void)z_close(z_session_loan_mut(&publisher->session), &options);
    z_session_drop(z_session_move(&publisher->session));
    free(publisher);
}

struct ownership_probe_state {
    int32_t retain_handle;
    size_t capacity;
    size_t ready_length;
    atomic_int ready;
    atomic_size_t received;
    uint64_t callback_ns;
    z_owned_sample_t *samples;
    uint8_t **copies;
    size_t *lengths;
};

static uint64_t probe_monotonic_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * UINT64_C(1000000000) + (uint64_t)ts.tv_nsec;
}

static uint64_t probe_read_vm_rss_kib(void) {
#if defined(__linux__)
    FILE *file = fopen("/proc/self/status", "r");
    if (file == NULL) return 0;
    char line[256];
    uint64_t rss = 0;
    while (fgets(line, sizeof(line), file) != NULL) {
        if (strncmp(line, "VmRSS:", 6) == 0) {
            unsigned long long value = 0;
            if (sscanf(line + 6, "%llu", &value) == 1) {
                rss = (uint64_t)value;
            }
            break;
        }
    }
    fclose(file);
    return rss;
#else
    return 0;
#endif
}

static void ownership_probe_callback(z_loaned_sample_t *sample, void *context) {
    struct ownership_probe_state *state = context;
    const struct z_loaned_bytes_t *payload = z_sample_payload(sample);
    size_t length = z_bytes_len(payload);
    if (length == state->ready_length) {
        atomic_store_explicit(&state->ready, 1, memory_order_release);
        return;
    }
    size_t index = atomic_load_explicit(&state->received, memory_order_relaxed);
    if (index >= state->capacity) {
        return;
    }
    uint64_t start_ns = probe_monotonic_ns();
    state->lengths[index] = length;
    if (state->retain_handle) {
        z_sample_take_from_loaned(&state->samples[index], sample);
    } else if (length > 0) {
        uint8_t *copy = malloc(length);
        if (copy != NULL) {
            struct z_bytes_reader_t reader = z_bytes_get_reader(payload);
            (void)z_bytes_reader_read(&reader, copy, length);
        }
        state->copies[index] = copy;
    }
    state->callback_ns += probe_monotonic_ns() - start_ns;
    atomic_store_explicit(&state->received, index + 1, memory_order_release);
}

int32_t axoloty_zenoh_test_compare_sample_ownership(size_t payload_length,
                                                    size_t count,
                                                    int32_t retain_handle,
                                                    uint64_t *out_callback_ns,
                                                    uint64_t *out_release_ns,
                                                    uint64_t *out_peak_rss_kib) {
    if (count == 0 || out_callback_ns == NULL || out_release_ns == NULL || out_peak_rss_kib == NULL) {
        return -1;
    }
    *out_callback_ns = 0;
    *out_release_ns = 0;
    *out_peak_rss_kib = 0;

    z_owned_config_t sub_cfg;
    z_owned_config_t pub_cfg;
    if (z_config_default(&sub_cfg) != Z_OK || z_config_default(&pub_cfg) != Z_OK) {
        return -2;
    }
    if (zc_config_insert_json5(z_config_loan_mut(&sub_cfg), Z_CONFIG_MODE_KEY, "\"peer\"") != Z_OK ||
        zc_config_insert_json5(z_config_loan_mut(&sub_cfg), Z_CONFIG_MULTICAST_SCOUTING_KEY, "true") != Z_OK ||
        zc_config_insert_json5(z_config_loan_mut(&pub_cfg), Z_CONFIG_MODE_KEY, "\"peer\"") != Z_OK ||
        zc_config_insert_json5(z_config_loan_mut(&pub_cfg), Z_CONFIG_MULTICAST_SCOUTING_KEY, "true") != Z_OK) {
        z_config_drop(z_config_move(&sub_cfg));
        z_config_drop(z_config_move(&pub_cfg));
        return -3;
    }
    z_open_options_t open_opts;
    z_open_options_default(&open_opts);
    z_owned_session_t sub_session;
    z_owned_session_t pub_session;
    if (z_open(&sub_session, z_config_move(&sub_cfg), &open_opts) != Z_OK) {
        z_config_drop(z_config_move(&pub_cfg));
        return -4;
    }
    if (z_open(&pub_session, z_config_move(&pub_cfg), &open_opts) != Z_OK) {
        z_session_drop(z_session_move(&sub_session));
        return -5;
    }

    size_t ready_length = (payload_length == 1) ? 2 : 1;
    struct ownership_probe_state state = {
        .retain_handle = retain_handle,
        .capacity = count,
        .ready_length = ready_length,
        .callback_ns = 0,
        .samples = calloc(count, sizeof(z_owned_sample_t)),
        .copies = calloc(count, sizeof(uint8_t *)),
        .lengths = calloc(count, sizeof(size_t)),
    };
    atomic_init(&state.ready, 0);
    atomic_init(&state.received, 0);

    z_owned_keyexpr_t key_expr;
    if (z_keyexpr_from_str(&key_expr, "axoloty/probe/ownership") != Z_OK) {
        free(state.samples);
        free(state.copies);
        free(state.lengths);
        z_session_drop(z_session_move(&pub_session));
        z_session_drop(z_session_move(&sub_session));
        return -6;
    }
    z_subscriber_options_t sub_opts;
    z_subscriber_options_default(&sub_opts);
    z_owned_closure_sample_t callback;
    z_closure_sample(&callback, ownership_probe_callback, NULL, &state);
    z_owned_subscriber_t subscriber;
    if (z_declare_subscriber(z_session_loan(&sub_session), &subscriber, z_keyexpr_loan(&key_expr),
                             z_closure_sample_move(&callback), &sub_opts) != Z_OK) {
        z_keyexpr_drop(z_keyexpr_move(&key_expr));
        free(state.samples);
        free(state.copies);
        free(state.lengths);
        z_session_drop(z_session_move(&pub_session));
        z_session_drop(z_session_move(&sub_session));
        return -7;
    }

    const uint8_t ready_bytes_buf[2] = {0x01, 0x02};
    const struct timespec ready_pause = {.tv_sec = 0, .tv_nsec = 50000000};
    for (unsigned tick = 0; tick < 200 && atomic_load_explicit(&state.ready, memory_order_acquire) == 0; tick++) {
        z_owned_bytes_t ready_bytes;
        if (z_bytes_copy_from_buf(&ready_bytes, ready_bytes_buf, ready_length) == Z_OK) {
            z_put_options_t put_opts;
            z_put_options_default(&put_opts);
            (void)z_put(z_session_loan(&pub_session), z_keyexpr_loan(&key_expr), z_bytes_move(&ready_bytes), &put_opts);
        }
        nanosleep(&ready_pause, NULL);
    }
    const struct timespec settle = {.tv_sec = 0, .tv_nsec = 50000000};
    nanosleep(&settle, NULL);

    uint8_t *payload_buf = payload_length > 0 ? malloc(payload_length) : NULL;
    if (payload_buf != NULL) {
        memset(payload_buf, 0x5A, payload_length);
    }
    for (size_t index = 0; index < count; index++) {
        z_owned_bytes_t bytes;
        if (z_bytes_copy_from_buf(&bytes, payload_buf, payload_length) == Z_OK) {
            z_put_options_t put_opts;
            z_put_options_default(&put_opts);
            put_opts.congestion_control = Z_CONGESTION_CONTROL_BLOCK;
            (void)z_put(z_session_loan(&pub_session), z_keyexpr_loan(&key_expr), z_bytes_move(&bytes), &put_opts);
        }
    }
    free(payload_buf);

    const struct timespec poll_pause = {.tv_sec = 0, .tv_nsec = 10000000};
    for (unsigned tick = 0; tick < 2000 && atomic_load_explicit(&state.received, memory_order_acquire) < count; tick++) {
        nanosleep(&poll_pause, NULL);
    }

    uint64_t peak_rss = probe_read_vm_rss_kib();
    uint64_t release_start = probe_monotonic_ns();
    size_t received = atomic_load_explicit(&state.received, memory_order_acquire);
    for (size_t index = 0; index < received; index++) {
        if (retain_handle) {
            uint8_t *temp = state.lengths[index] > 0 ? malloc(state.lengths[index]) : NULL;
            if (temp != NULL) {
                const struct z_loaned_bytes_t *bytes = z_sample_payload(z_sample_loan(&state.samples[index]));
                struct z_bytes_reader_t reader = z_bytes_get_reader(bytes);
                (void)z_bytes_reader_read(&reader, temp, state.lengths[index]);
                free(temp);
            }
            z_sample_drop(z_sample_move(&state.samples[index]));
        } else {
            free(state.copies[index]);
            state.copies[index] = NULL;
        }
    }
    uint64_t release_ns = probe_monotonic_ns() - release_start;

    z_subscriber_drop(z_subscriber_move(&subscriber));
    z_keyexpr_drop(z_keyexpr_move(&key_expr));
    z_close_options_t close_opts;
    z_close_options_default(&close_opts);
    (void)z_close(z_session_loan_mut(&pub_session), &close_opts);
    (void)z_close(z_session_loan_mut(&sub_session), &close_opts);
    z_session_drop(z_session_move(&pub_session));
    z_session_drop(z_session_move(&sub_session));
    free(state.samples);
    free(state.copies);
    free(state.lengths);

    *out_callback_ns = state.callback_ns;
    *out_release_ns = release_ns;
    *out_peak_rss_kib = peak_rss;
    return received == count ? 0 : -8;
}
#endif
