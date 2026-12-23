// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#include <zenoh.h>

#include <stdint.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

struct received_state {
    atomic_bool received;
};

static void on_sample(z_loaned_sample_t *sample, void *context) {
    struct received_state *state = context;
    const struct z_loaned_bytes_t *payload = z_sample_payload(sample);
    char bytes[2049];
    size_t length = z_bytes_len(payload);
    if (length >= sizeof(bytes)) return;
    struct z_bytes_reader_t reader = z_bytes_get_reader(payload);
    if (z_bytes_reader_read(&reader, (uint8_t *)bytes, length) != length) return;
    bytes[length] = '\0';
    printf("RECEIVED %s\n", bytes);
    fflush(stdout);
    atomic_store_explicit(&state->received, true, memory_order_release);
}

static int open_client(z_owned_session_t *session, const char *endpoint) {
    z_owned_config_t config;
    if (z_config_default(&config) != Z_OK) return 1;
    char endpoints[256];
    if (snprintf(endpoints, sizeof(endpoints), "[\"%s\"]", endpoint) >= (int)sizeof(endpoints)) return 1;
    if (zc_config_insert_json5(z_config_loan_mut(&config), Z_CONFIG_MODE_KEY, "\"client\"") != Z_OK ||
        zc_config_insert_json5(z_config_loan_mut(&config), Z_CONFIG_CONNECT_KEY, endpoints) != Z_OK) {
        z_config_drop(z_config_move(&config));
        return 1;
    }
    z_open_options_t options;
    z_open_options_default(&options);
    return z_open(session, z_config_move(&config), &options) == Z_OK ? 0 : 1;
}

int main(int argc, char **argv) {
    if ((argc != 4 && argc != 5) ||
        (strcmp(argv[1], "publish") != 0 &&
         strcmp(argv[1], "subscribe") != 0 &&
         strcmp(argv[1], "flood") != 0 &&
         strcmp(argv[1], "oversized") != 0)) {
        fprintf(stderr, "usage: zenoh-live-peer publish|subscribe|flood|oversized ENDPOINT KEY [BYTES|COUNT]\n");
        return 64;
    }
    z_owned_session_t session;
    if (open_client(&session, argv[2]) != 0) return 2;
    z_owned_keyexpr_t key;
    if (z_keyexpr_from_str(&key, argv[3]) != Z_OK) return 2;

    int status = 0;
    if (strcmp(argv[1], "publish") == 0) {
        static const char message[] = "independent-c-peer";
        z_owned_bytes_t payload;
        if (z_bytes_copy_from_buf(&payload, message, sizeof(message) - 1) != Z_OK) {
            status = 3;
        } else {
            z_put_options_t options;
            z_put_options_default(&options);
            status = z_put(z_session_loan(&session), z_keyexpr_loan(&key), z_bytes_move(&payload), &options) == Z_OK ? 0 : 3;
            if (status == 0) puts("PUBLISHED");
        }
    } else if (strcmp(argv[1], "flood") == 0) {
        unsigned long message_count = 200;
        if (argc == 5) {
            char *end = NULL;
            message_count = strtoul(argv[4], &end, 10);
            if (end == argv[4] || *end != '\0' || message_count == 0 || message_count > UINT16_MAX - 256) return 64;
        }
        for (unsigned long index = 0; index < message_count; index++) {
            // CBOR for {"privateData":{"seq":256 + index}}, a valid Channel
            // event. axoloty/1 refuses two bytes for a number below 256.
            unsigned long sequence = 256 + index;
            uint8_t message[] = {
                0xA1, 0x6B, 'p', 'r', 'i', 'v', 'a', 't', 'e', 'D', 'a', 't', 'a',
                0xA1, 0x63, 's', 'e', 'q', 0x19, (uint8_t)(sequence >> 8), (uint8_t)sequence,
            };
            z_owned_bytes_t payload;
            if (z_bytes_copy_from_buf(&payload, message, sizeof(message)) != Z_OK) {
                status = 3;
                break;
            }
            z_put_options_t options;
            z_put_options_default(&options);
            // Zenoh must not drop samples on the way: these tests examine
            // what the receiver loses.
            options.congestion_control = Z_CONGESTION_CONTROL_BLOCK;
            if (z_put(z_session_loan(&session), z_keyexpr_loan(&key), z_bytes_move(&payload), &options) != Z_OK) {
                status = 3;
                break;
            }
        }
        if (status == 0) printf("PUBLISHED_COUNT %lu\n", message_count);
    } else if (strcmp(argv[1], "oversized") == 0) {
        size_t length = 2049;
        if (argc == 5) {
            char *end = NULL;
            unsigned long long parsed = strtoull(argv[4], &end, 10);
            if (end == argv[4] || *end != '\0' || parsed == 0 || parsed > 134217728ULL) {
                return 64;
            }
            length = (size_t)parsed;
        }
        uint8_t *payload_bytes = malloc(length);
        if (payload_bytes == NULL) {
            status = 3;
        } else {
            memset(payload_bytes, 0xA5, length);
            z_owned_bytes_t payload;
            if (z_bytes_copy_from_buf(&payload, payload_bytes, length) != Z_OK) {
                status = 3;
            } else {
                z_put_options_t options;
                z_put_options_default(&options);
                if (length > 2048) {
                    options.congestion_control = Z_CONGESTION_CONTROL_BLOCK;
                }
                status = z_put(z_session_loan(&session), z_keyexpr_loan(&key), z_bytes_move(&payload), &options) == Z_OK ? 0 : 3;
                if (status == 0) puts("PUBLISHED_OVERSIZED");
            }
            free(payload_bytes);
        }
    } else {
        struct received_state state = {0};
        atomic_init(&state.received, false);
        z_owned_closure_sample_t callback;
        z_closure_sample(&callback, on_sample, NULL, &state);
        z_subscriber_options_t options;
        z_subscriber_options_default(&options);
        z_owned_subscriber_t subscriber;
        if (z_declare_subscriber(z_session_loan(&session), &subscriber, z_keyexpr_loan(&key),
                                 z_closure_sample_move(&callback), &options) != Z_OK) {
            status = 4;
        } else {
            puts("READY");
            fflush(stdout);
            const struct timespec pause = {.tv_sec = 0, .tv_nsec = 10000000};
            for (unsigned tick = 0; tick < 1500 && !atomic_load_explicit(&state.received, memory_order_acquire); tick++) {
                nanosleep(&pause, NULL);
            }
            status = atomic_load_explicit(&state.received, memory_order_acquire) ? 0 : 5;
            z_subscriber_drop(z_subscriber_move(&subscriber));
        }
    }
    z_keyexpr_drop(z_keyexpr_move(&key));
    z_close_options_t close_options;
    z_close_options_default(&close_options);
    (void)z_close(z_session_loan_mut(&session), &close_options);
    z_session_drop(z_session_move(&session));
    return status;
}
