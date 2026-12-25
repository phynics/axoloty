// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#ifndef AXOLOTY_ZENOH_TEST_PUBLISHER_H
#define AXOLOTY_ZENOH_TEST_PUBLISHER_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opens a local Zenoh peer used only to publish receive-test samples.
void *axoloty_zenoh_test_publisher_open(void);

/// Publishes caller bytes labelled `application/cbor`.
///
/// Zenoh carries only `axoloty/1` CBOR, so the receive-side façade admits
/// this sample on any route. The bytes are not decoded here.
int32_t axoloty_zenoh_test_publisher_put(void *publisher,
                                         const uint8_t *key,
                                         size_t key_length,
                                         const uint8_t *payload,
                                         size_t payload_length);

/// Publishes caller bytes labelled `application/json`.
///
/// A receiver admits this sample on any route, because the Zenoh `Encoding`
/// hint is advisory and admission follows the validated route. The non-CBOR
/// label is counted as a diagnostic; the bytes are never decoded here.
int32_t axoloty_zenoh_test_publisher_put_json(void *publisher,
                                              const uint8_t *key,
                                              size_t key_length,
                                              const uint8_t *payload,
                                              size_t payload_length);

/// Publishes caller bytes with no explicit Zenoh `Encoding`.
///
/// The peer uses the Zenoh default (`zenoh/bytes`), which is what a publisher
/// that sets no label sends. A receiver still admits the sample and decodes it
/// by route; the bytes are never decoded here.
int32_t axoloty_zenoh_test_publisher_put_unlabeled(void *publisher,
                                                   const uint8_t *key,
                                                   size_t key_length,
                                                   const uint8_t *payload,
                                                   size_t payload_length);

/// Publishes caller bytes labelled `application/cbor` with an attachment.
int32_t axoloty_zenoh_test_publisher_put_with_attachment(void *publisher,
                                                         const uint8_t *key,
                                                         size_t key_length,
                                                         const uint8_t *payload,
                                                         size_t payload_length,
                                                         const uint8_t *attachment,
                                                         size_t attachment_length);

/// Subscribes to ``key`` until the publisher closes. It keeps the attachment of
/// the first sample that has one. Call it once for each publisher.
int32_t axoloty_zenoh_test_publisher_observe(void *publisher, const uint8_t *key, size_t key_length);

/// Copies the attachment that ``axoloty_zenoh_test_publisher_observe`` kept.
/// Returns its length, or 0 when none has arrived.
size_t axoloty_zenoh_test_publisher_observed_attachment(void *publisher, uint8_t *output, size_t capacity);

/// Declares a liveliness token and withdraws it, ``count`` times.
int32_t axoloty_zenoh_test_publisher_toggle_liveliness(void *publisher,
                                                       const uint8_t *key,
                                                       size_t key_length,
                                                       size_t count);

/// Closes and releases a test publisher returned by open.
void axoloty_zenoh_test_publisher_close(void *publisher);

/// Measures RSS and latency for receiving ``count`` peer samples of
/// ``payload_length`` bytes using either retained ``z_owned_sample_t`` handles
/// (`retain_handle == 1`) or immediate actual-length ``malloc`` copies
/// (`retain_handle == 0`), holding ``count`` samples before releasing them.
/// Returns 0 on success, nonzero on failure.
int32_t axoloty_zenoh_test_compare_sample_ownership(size_t payload_length,
                                                    size_t count,
                                                    int32_t retain_handle,
                                                    uint64_t *out_callback_ns,
                                                    uint64_t *out_release_ns,
                                                    uint64_t *out_peak_rss_kib);

#ifdef __cplusplus
}
#endif

#endif
