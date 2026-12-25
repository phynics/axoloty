// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#ifndef AXOLOTY_ZENOH_H
#define AXOLOTY_ZENOH_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Result codes returned by every Axoloty Zenoh façade call.
///
/// The values are stable for programmatic handling. No Zenoh-owned
/// (`z_owned_*`) or Zenoh-loaned (`z_loaned_*`) type crosses this header; the
/// façade owns and destroys every Zenoh value internally.
typedef enum {
    /// The call completed successfully.
    AXOLOTY_ZENOH_OK = 0,
    /// A required argument was null, malformed, or out of range.
    AXOLOTY_ZENOH_INVALID_ARGUMENT = 1,
    /// The addressed session is not open.
    AXOLOTY_ZENOH_NOT_OPEN = 2,
    /// The façade's fixed session capacity is exhausted.
    AXOLOTY_ZENOH_CAPACITY_EXCEEDED = 3,
    /// Zenoh rejected the operation or the carrier failed.
    AXOLOTY_ZENOH_TRANSPORT_ERROR = 4,
    /// No complete frame is available to poll.
    AXOLOTY_ZENOH_QUEUE_EMPTY = 5,
    /// A frame could not be admitted because the receive queue is full.
    AXOLOTY_ZENOH_QUEUE_FULL = 6,
    /// An inbound key or payload exceeds its fixed receive bound.
    AXOLOTY_ZENOH_FRAME_TOO_LARGE = 7,
    /// A diagnostic notification that an admitted sample's Zenoh `Encoding`
    /// was not `application/cbor`. The sample is still delivered; admission
    /// never depends on the advisory hint.
    AXOLOTY_ZENOH_UNSUPPORTED_ENCODING = 8,
    /// An inbound sample was dropped because its checksum did not match its key
    /// and payload.
    AXOLOTY_ZENOH_DAMAGED_FRAME = 9,
} axoloty_zenoh_result_t;

/// The lifecycle state of a session handle.
typedef enum {
    /// The handle addresses a closed session.
    AXOLOTY_ZENOH_SESSION_CLOSED = 0,
    /// The session is open.
    AXOLOTY_ZENOH_SESSION_OPEN = 1,
} axoloty_zenoh_session_state_t;

/// The connectivity mode a session opens in.
typedef enum {
    /// Connect to routers only. This is the v1 host profile (AD-7).
    AXOLOTY_ZENOH_MODE_CLIENT = 0,
    /// Connect directly to other hosts.
    AXOLOTY_ZENOH_MODE_PEER = 1,
    /// Forward between the hosts that connect to this one (since 2.5.0).
    ///
    /// Needs a listen endpoint. An implementation that cannot do it returns
    /// ``AXOLOTY_ZENOH_INVALID_ARGUMENT``.
    AXOLOTY_ZENOH_MODE_ROUTER = 2,
} axoloty_zenoh_mode_t;

/// The fixed number of sessions the façade can hold open at once.
///
/// The bound is a compile-time storage capacity, not a scheduling policy.
/// Opening a session while every slot is occupied returns
/// ``AXOLOTY_ZENOH_CAPACITY_EXCEEDED`` without partial mutation.
#define AXOLOTY_ZENOH_MAX_SESSIONS 4

/// The fixed number of independent subscriptions a session can hold.
///
/// Eight is a power of two, so three token bits identify a subscription slot
/// without division. The host needs two profile-interest subscriptions and
/// supports up to six simultaneous exact external routes.
#define AXOLOTY_ZENOH_MAX_SUBSCRIBERS 8

/// The largest endpoint the façade accepts, in bytes.
///
/// Endpoints are configuration, not Coaty routes, so this bound is independent
/// of the wire route bound.
#define AXOLOTY_ZENOH_MAX_ENDPOINT_BYTES 512

/// The most connect endpoints of one session, and the most listen endpoints.
#define AXOLOTY_ZENOH_MAX_ENDPOINTS 4

/// The largest file path in ``axoloty_zenoh_security_t``, in bytes.
#define AXOLOTY_ZENOH_MAX_PATH_BYTES 1024

/// The most names in ``axoloty_zenoh_security_t/allowed_names``.
#define AXOLOTY_ZENOH_MAX_ALLOWED_NAMES 64

/// The largest name in ``axoloty_zenoh_security_t/allowed_names``, in bytes. A
/// certificate cannot have a longer common name.
#define AXOLOTY_ZENOH_MAX_ALLOWED_NAME_BYTES 64

/// The largest key expression the façade accepts, in bytes.
#define AXOLOTY_ZENOH_MAX_KEY_BYTES 256

/// The largest publication payload the façade accepts by default, in bytes.
#define AXOLOTY_ZENOH_MAX_PAYLOAD_BYTES 2048

/// The largest hosted reference payload the C façade accepts, in bytes (64 MiB).
#define AXOLOTY_ZENOH_MAX_HOSTED_PAYLOAD_BYTES 67108864

/// The fixed number of inbound frames held per subscription.
///
/// All profile traffic of a namespace arrives on two subscriptions, and the
/// host empties them every 10 ms. The queue must therefore hold what all peers
/// send in that time. It uses about 290 KB for each subscription in use, plus
/// the payloads. Must be a power of two, because positions wrap around.
#define AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY 1024

/// Changes of liveliness tokens that can wait for ``axoloty_zenoh_poll_liveliness``.
/// A runtime tracks 256 objects, so it knows at most as many hosts.
#define AXOLOTY_ZENOH_LIVELINESS_QUEUE_CAPACITY 512

/// The largest sum of payload bytes that one session holds in its receive
/// queues (128 MiB). A frame that would exceed it is dropped as if its queue
/// were full.
#define AXOLOTY_ZENOH_MAX_READY_SAMPLE_BYTES 134217728

/// One borrowed endpoint. The rules for ``axoloty_zenoh_config_t/connect_endpoint``
/// apply, and the length must not be zero.
typedef struct axoloty_zenoh_endpoint_t {
    /// Borrowed printable-ASCII endpoint bytes.
    const uint8_t *bytes;
    /// The number of valid bytes at ``bytes``.
    uint32_t length;
} axoloty_zenoh_endpoint_t;

/// One borrowed text without a terminating zero.
typedef struct axoloty_zenoh_text_t {
    /// Borrowed UTF-8 bytes.
    const uint8_t *bytes;
    /// The number of valid bytes at ``bytes``.
    uint32_t length;
} axoloty_zenoh_text_t;

/// The certificates for QUIC links (since 2.7.0).
///
/// Each side of a link must show a certificate. The listening side accepts only those of
/// the private authority. The connecting side checks that the certificate has the name or
/// address of the endpoint, and also accepts public authorities, because Zenoh cannot
/// turn them off yet. ``allowed_names`` with names that no public authority issues
/// refuses these. No check can be turned off.
///
/// Zenoh reads the files again when it connects. A listening session keeps the files
/// that it opened with. A path has at most ``AXOLOTY_ZENOH_MAX_PATH_BYTES`` bytes, and
/// no control character or one of `"`, `\`, `;`, `?` and `#`.
typedef struct axoloty_zenoh_security_t {
    /// Path of the PEM file with the certificate of the private authority.
    axoloty_zenoh_text_t authority_file;
    /// Path of the PEM file with the certificate of this host.
    axoloty_zenoh_text_t certificate_file;
    /// Path of the PEM file with the private key of this host.
    axoloty_zenoh_text_t private_key_file;
    /// The common names of the certificates whose hosts may exchange messages with
    /// this one, or `NULL` for every certificate of the authority. Each has 1 to
    /// ``AXOLOTY_ZENOH_MAX_ALLOWED_NAME_BYTES`` printable ASCII bytes, and no `"`,
    /// `\` or `*`. A host with another name can connect, but no message passes.
    const axoloty_zenoh_text_t *allowed_names;
    /// The number of elements at ``allowed_names``. At most
    /// ``AXOLOTY_ZENOH_MAX_ALLOWED_NAMES``.
    uint32_t allowed_name_count;
} axoloty_zenoh_security_t;

/// Why a host refused a certificate.
typedef enum {
    /// No certificate was refused.
    AXOLOTY_ZENOH_CERTIFICATE_ACCEPTED = 0,
    /// It does not come from the private authority. The other authority can have the
    /// same name.
    AXOLOTY_ZENOH_CERTIFICATE_UNKNOWN_AUTHORITY = 1,
    /// It has expired.
    AXOLOTY_ZENOH_CERTIFICATE_EXPIRED = 2,
    /// It does not have the name or address of the endpoint.
    AXOLOTY_ZENOH_CERTIFICATE_WRONG_NAME = 3,
    /// Its common name is not in ``axoloty_zenoh_security_t/allowed_names``.
    AXOLOTY_ZENOH_CERTIFICATE_NOT_ALLOWED = 4,
    /// Another reason, such as a certificate that is not valid yet.
    AXOLOTY_ZENOH_CERTIFICATE_INVALID = 5,
} axoloty_zenoh_certificate_problem_t;

/// The refused certificates of this process.
typedef struct axoloty_zenoh_certificate_refusals_t {
    /// How many times a certificate was refused. It wraps around.
    uint32_t count;
    /// Why the last one was refused.
    axoloty_zenoh_certificate_problem_t problem;
    /// Whether another host refused the certificate of this one.
    bool is_own_certificate;
} axoloty_zenoh_certificate_refusals_t;

/// A bounded session configuration.
///
/// Every field after ``connect_endpoint_length`` is off when it is zero, so a
/// caller can clear the structure and set only what it needs. Every pointer is borrowed for the duration of ``axoloty_zenoh_open`` only.
/// The façade copies what it needs into its own Zenoh configuration before the
/// call returns and never retains a caller pointer.
typedef struct axoloty_zenoh_config_t {
    /// Connectivity mode for the new session.
    axoloty_zenoh_mode_t mode;
    /// Borrowed printable-ASCII connect endpoint bytes, or `NULL` for none.
    ///
    /// A client-mode session without an endpoint relies on Zenoh scouting.
    /// Endpoint bytes are validated before any Zenoh call: at most
    /// ``AXOLOTY_ZENOH_MAX_ENDPOINT_BYTES`` bytes, printable ASCII only, and
    /// neither `"` nor `\`, which the JSON5 configuration value cannot carry
    /// unescaped.
    const uint8_t *connect_endpoint;
    /// The number of valid bytes at ``connect_endpoint``.
    uint32_t connect_endpoint_length;
    /// Whether multicast scouting is enabled for this session.
    bool multicast_scouting_enabled;
    /// Whether peers tell each other about further peers (since 2.5.0).
    ///
    /// Off is the default. With gossip and multicast, peers on one host needed
    /// about 10 seconds until all were linked (#1280).
    bool gossip_scouting_enabled;
    /// Borrowed connect endpoints after ``connect_endpoint``, or `NULL` for none
    /// (since 2.5.0). A client uses one endpoint and moves to another when it
    /// loses that one. An implementation that supports one endpoint only returns
    /// ``AXOLOTY_ZENOH_INVALID_ARGUMENT`` for more.
    const axoloty_zenoh_endpoint_t *further_connect_endpoints;
    /// The number of elements at ``further_connect_endpoints``. At most
    /// ``AXOLOTY_ZENOH_MAX_ENDPOINTS`` minus one.
    uint32_t further_connect_endpoint_count;
    /// Borrowed endpoints that accept connections, or `NULL` for none (since
    /// 2.5.0). A client cannot have any, a router needs at least one, and a peer
    /// without one listens on a port that the system chooses.
    const axoloty_zenoh_endpoint_t *listen_endpoints;
    /// The number of elements at ``listen_endpoints``. At most
    /// ``AXOLOTY_ZENOH_MAX_ENDPOINTS``.
    uint32_t listen_endpoint_count;
    /// Borrowed certificates for QUIC links, or `NULL` for none (since 2.7.0).
    ///
    /// A `quic/` endpoint needs them. With them, every endpoint is `quic/` without
    /// settings after `#`, or `tcp/`. A peer without a listen endpoint then accepts
    /// QUIC links on a port that the system chooses. A peer that
    /// looks for other hosts by multicast or gossip needs allowed names and has no
    /// `tcp/` endpoint. An implementation without
    /// certificates returns ``AXOLOTY_ZENOH_INVALID_ARGUMENT``.
    const axoloty_zenoh_security_t *security;
} axoloty_zenoh_config_t;

/// An open Axoloty Zenoh session.
///
/// The type is opaque. Its representation, and every Zenoh-owned value inside
/// it, are private to the façade implementation.
///
/// The façade owns one fixed session registry per process and carries no
/// locks: session lifecycle calls are serialized by the caller (the host
/// runtime's single owner). The embedded backend has no threading machinery,
/// so thread safety is deliberately not a façade property.
typedef struct axoloty_zenoh_session axoloty_zenoh_session_t;

/// An opaque handle for one independently managed session subscription.
///
/// Handles are generation-guarded and must not be reused after unsubscribe or
/// session close. No Zenoh-owned or Zenoh-loaned type crosses this boundary.
typedef struct axoloty_zenoh_subscription axoloty_zenoh_subscription_t;

/// An owned inbound sample transferred across the C/Swift boundary.
///
/// When ``payload_length`` is nonzero, ``payload`` points to an exact-length
/// heap allocation owned by the caller until released with
/// ``axoloty_zenoh_sample_release``. When ``payload_length`` is zero,
/// ``payload`` is `NULL`.
typedef struct axoloty_zenoh_sample_t {
    /// Number of valid key bytes in ``key``.
    uint32_t key_length;
    /// Number of valid payload bytes at ``payload``.
    uint32_t payload_length;
    /// Copied canonical key-expression bytes.
    uint8_t key[AXOLOTY_ZENOH_MAX_KEY_BYTES];
    /// Owned actual-length payload allocation, or `NULL` when empty or released.
    uint8_t *payload;
} axoloty_zenoh_sample_t;

/// Bounded façade memory and allocation accounting for one session.
typedef struct axoloty_zenoh_memory_stats_t {
    /// Frames currently queued in the session's receive rings.
    uint32_t ready_sample_count;
    /// Peak frames simultaneously queued in the session's receive rings.
    uint32_t peak_ready_sample_count;
    /// Payload bytes currently queued in the session's receive rings.
    uint64_t ready_sample_bytes;
    /// Peak payload bytes simultaneously queued in the session's receive rings.
    uint64_t peak_ready_sample_bytes;
    /// Live C façade payload allocations across the process (queued + polled).
    uint64_t active_allocations;
    /// Live C façade payload bytes across the process (queued + polled).
    uint64_t active_allocated_bytes;
    /// Cumulative C façade payload allocations performed across the process.
    uint64_t total_allocations;
    /// Cumulative C façade payload releases performed across the process.
    uint64_t total_releases;
} axoloty_zenoh_memory_stats_t;

/// Opens a session from a bounded configuration using the 2,048-byte common payload limit.
///
/// The configuration and its endpoint bytes are borrowed only for this call.
/// On success ``out_session`` receives a handle that must be released with
/// ``axoloty_zenoh_close``. On every failure ``out_session`` is set to `NULL`
/// and all partially created state has already been released.
/// Unicast link opens use a fixed five-second timeout. This bounds an
/// individual synchronous link attempt while a host binding holds its
/// per-instance session lock. An unavailable client endpoint still fails fast.
///
/// - Parameters:
///   - config: Borrowed configuration. Must not be `NULL`.
///   - out_session: Receives the open session handle. Must not be `NULL`.
/// - Returns: ``AXOLOTY_ZENOH_OK``; ``AXOLOTY_ZENOH_INVALID_ARGUMENT`` when an
///   argument is null or the configuration is malformed;
///   ``AXOLOTY_ZENOH_CAPACITY_EXCEEDED`` when every session slot is occupied;
///   or ``AXOLOTY_ZENOH_TRANSPORT_ERROR`` when Zenoh cannot open the session.
axoloty_zenoh_result_t axoloty_zenoh_open(const axoloty_zenoh_config_t *config,
                                          axoloty_zenoh_session_t **out_session);

/// Opens a session with an explicit per-frame payload ceiling.
///
/// Calling ``axoloty_zenoh_open`` is equivalent to passing
/// ``AXOLOTY_ZENOH_MAX_PAYLOAD_BYTES``. Values from `1` through
/// ``AXOLOTY_ZENOH_MAX_HOSTED_PAYLOAD_BYTES`` are accepted.
///
/// - Parameters:
///   - config: Borrowed configuration. Must not be `NULL`.
///   - max_payload_bytes: Maximum accepted payload length in both directions.
///   - out_session: Receives the open session handle. Must not be `NULL`.
/// - Returns: ``AXOLOTY_ZENOH_OK`` or the structured façade error.
axoloty_zenoh_result_t axoloty_zenoh_open_with_payload_limit(const axoloty_zenoh_config_t *config,
                                                             uint32_t max_payload_bytes,
                                                             axoloty_zenoh_session_t **out_session);

/// Closes a session and releases its Zenoh state.
///
/// A handle addresses an open session until the first successful close. A
/// repeated close of a handle whose slot is not open returns
/// ``AXOLOTY_ZENOH_NOT_OPEN`` and changes nothing. A reported close failure
/// still releases all façade state, so the handle is closed either way.
/// An active subscriber is disabled, undeclared, and drained before the
/// session is closed, using the same callback synchronization as
/// ``axoloty_zenoh_unsubscribe``.
///
/// Handles must not be retained or reused after close. Session slots are
/// reused by later opens, so a stale handle copied elsewhere is not
/// distinguishable from a current one; the Swift wrapper clears its handle on
/// close.
///
/// - Parameter session: A handle returned by ``axoloty_zenoh_open``. Must not
///   be `NULL`.
/// - Returns: ``AXOLOTY_ZENOH_OK`` when the session was open and is now
///   closed; ``AXOLOTY_ZENOH_INVALID_ARGUMENT`` for a null or foreign handle;
///   ``AXOLOTY_ZENOH_NOT_OPEN`` for a handle that is already closed; or
///   ``AXOLOTY_ZENOH_TRANSPORT_ERROR`` when Zenoh reports a close failure.
axoloty_zenoh_result_t axoloty_zenoh_close(axoloty_zenoh_session_t *session);

/// Reads the lifecycle state of a session handle.
///
/// A handle whose slot has been closed still answers ``AXOLOTY_ZENOH_OK``
/// with ``AXOLOTY_ZENOH_SESSION_CLOSED``; only a null or foreign handle is
/// rejected.
///
/// - Parameters:
///   - session: A handle returned by ``axoloty_zenoh_open``. Must not be
///     `NULL`.
///   - out_state: Receives the state. Must not be `NULL`.
/// - Returns: ``AXOLOTY_ZENOH_OK`` when the state was read, or
///   ``AXOLOTY_ZENOH_INVALID_ARGUMENT`` for a null or foreign handle or a null
///   output pointer.
axoloty_zenoh_result_t axoloty_zenoh_state(const axoloty_zenoh_session_t *session,
                                           axoloty_zenoh_session_state_t *out_state);

/// Reads the number of routers currently connected to a session.
///
/// The count is collected synchronously. Zenoh invokes the count-only callback
/// once per connected router and drops it before this function returns.
///
/// - Parameters:
///   - session: A handle returned by ``axoloty_zenoh_open``. Must not be
///     `NULL` or foreign.
///   - out_count: Receives the connected-router count. Set to zero when the
///     session is closed or Zenoh reports a failure. Must not be `NULL`.
/// - Returns: ``AXOLOTY_ZENOH_OK`` when the count was read;
///   ``AXOLOTY_ZENOH_NOT_OPEN`` for a closed session;
///   ``AXOLOTY_ZENOH_INVALID_ARGUMENT`` for a null or foreign handle or a null
///   output pointer; or ``AXOLOTY_ZENOH_TRANSPORT_ERROR`` when Zenoh rejects
///   the query.
axoloty_zenoh_result_t axoloty_zenoh_connected_router_count(const axoloty_zenoh_session_t *session,
                                                            uint32_t *out_count);

/// Publishes one borrowed key and payload synchronously.
///
/// The key and payload are borrowed for this call only. The façade copies the
/// key into a Zenoh-owned key expression and copies the payload into a
/// Zenoh-owned byte value before calling Zenoh. Zenoh consumes that owned
/// payload before this function returns, so neither caller pointer is retained.
/// A zero-length payload is valid and may use a `NULL` payload pointer.
/// The publication carries a checksum of its key and payload as its Zenoh
/// attachment, as described in `docs/protocol/axoloty-1.md`.
///
/// - Parameters:
///   - session: An open session returned by ``axoloty_zenoh_open``.
///   - key: Borrowed key-expression bytes. Must be non-null and non-empty.
///   - key_length: Number of valid key bytes, at most
///     ``AXOLOTY_ZENOH_MAX_KEY_BYTES``.
///   - payload: Borrowed payload bytes. May be `NULL` only when
///     `payload_length` is zero.
///   - payload_length: Number of valid payload bytes, at most the session's
///     configured payload limit (see
///     ``axoloty_zenoh_open_with_payload_limit``).
/// - Returns: ``AXOLOTY_ZENOH_OK`` when Zenoh accepts the publication;
///   ``AXOLOTY_ZENOH_INVALID_ARGUMENT`` for a null, malformed, or oversized
///   argument; ``AXOLOTY_ZENOH_NOT_OPEN`` for a closed session; or
///   ``AXOLOTY_ZENOH_TRANSPORT_ERROR`` when Zenoh rejects the publication or
///   cannot allocate its owned values.
axoloty_zenoh_result_t axoloty_zenoh_publish(const axoloty_zenoh_session_t *session,
                                             const uint8_t *key,
                                             uint32_t key_length,
                                             const uint8_t *payload,
                                             uint32_t payload_length);

/// Declares one subscriber with its own bounded queue.
///
/// Zenoh callback invocations are producers; ``axoloty_zenoh_poll`` is the
/// sole consumer. The queue uses atomic per-slot publication and position
/// claims, so concurrent callback invocations do not share write slots. It has
/// no locks. The caller must serialize subscribe, unsubscribe, poll, and
/// close; Zenoh may invoke callbacks on its own threads. Removing a subscriber
/// undeclares it before its queue state is reset. A callback only copies into
/// façade-owned queue storage and never calls Swift or retains borrowed Zenoh
/// memory. A full queue drops the newest frame and increments the dropped
/// counter. Oversized frames include empty inbound keys and keys/payloads above
/// the stated limits; they are dropped, not truncated. A generation token
/// rejects callbacks that arrive after removal or slot reuse. Removing the
/// subscriber waits for callbacks already copying a frame before resetting the
/// queue.
///
/// - Parameters:
///   - session: An open session.
///   - key: Borrowed canonical key expression bytes.
///   - key_length: Number of valid key bytes, from 1 through
///     ``AXOLOTY_ZENOH_MAX_KEY_BYTES``.
///   - out_subscription: Receives the opaque handle; set to `NULL` on failure.
/// - Returns: ``AXOLOTY_ZENOH_OK`` when declared;
///   ``AXOLOTY_ZENOH_CAPACITY_EXCEEDED`` when all subscriber slots are occupied
///   without changing an existing slot; invalid argument,
///   ``AXOLOTY_ZENOH_NOT_OPEN``, or transport error otherwise.
axoloty_zenoh_result_t axoloty_zenoh_subscribe(const axoloty_zenoh_session_t *session,
                                               const uint8_t *key,
                                               uint32_t key_length,
                                               axoloty_zenoh_subscription_t **out_subscription);

/// Removes exactly the addressed subscription. Closing a session removes all
/// its subscriptions.
/// The operation disables and undeclares the callback, waits for callbacks
/// already running, then discards queued frames and pending poll notifications.
/// A stale, foreign, or already removed subscription handle is rejected with
/// ``AXOLOTY_ZENOH_INVALID_ARGUMENT`` and no mutation.
///
/// - Parameters:
///   - session: An open session.
///   - subscription: A live handle returned by ``axoloty_zenoh_subscribe``.
/// - Returns: ``AXOLOTY_ZENOH_OK`` when removed,
///   ``AXOLOTY_ZENOH_NOT_OPEN`` when the session is closed, or
///   ``AXOLOTY_ZENOH_INVALID_ARGUMENT`` for a null, stale, or foreign handle.
axoloty_zenoh_result_t axoloty_zenoh_unsubscribe(const axoloty_zenoh_session_t *session,
                                                 axoloty_zenoh_subscription_t *subscription);

/// Polls the oldest frame from one subscription into caller-owned buffers.
///
/// Both output buffers must hold the published key/payload lengths; set the
/// lengths output pointers to valid storage. Empty payloads are valid. A too-
/// small output buffer leaves the queued frame untouched and returns invalid
/// argument. A successful poll releases one queue slot, including after drops.
/// A frame dropped by a full queue is reported once as
/// ``AXOLOTY_ZENOH_QUEUE_FULL``, at the place of the gap: after the frames that
/// were queued before the first drop, and before any frame that was queued later
/// (since 2.5.0). The other notifications come when no frame is queued. An
/// oversized frame is reported once as ``AXOLOTY_ZENOH_FRAME_TOO_LARGE``. A sample whose advisory Zenoh `Encoding`
/// was not `application/cbor` is still delivered and is separately reported
/// once as ``AXOLOTY_ZENOH_UNSUPPORTED_ENCODING``. A sample whose checksum does
/// not match is dropped and reported once as ``AXOLOTY_ZENOH_DAMAGED_FRAME``. All
/// counters remain cumulative for the lifetime of the subscription.
///
/// - Parameters:
///   - session: An open session.
///   - subscription: A live handle returned by ``axoloty_zenoh_subscribe``.
///   - key: Caller-owned key output buffer.
///   - key_capacity: Available key buffer bytes.
///   - out_key_length: Receives the copied key length.
///   - payload: Caller-owned payload output buffer.
///   - payload_capacity: Available payload buffer bytes.
///   - out_payload_length: Receives the copied payload length.
/// - Returns: ``AXOLOTY_ZENOH_OK`` with one frame,
///   ``AXOLOTY_ZENOH_QUEUE_EMPTY`` when no frame or drop notification is
///   pending, ``AXOLOTY_ZENOH_QUEUE_FULL``,
///   ``AXOLOTY_ZENOH_FRAME_TOO_LARGE`` or ``AXOLOTY_ZENOH_DAMAGED_FRAME`` for a reported dropped frame,
///   ``AXOLOTY_ZENOH_UNSUPPORTED_ENCODING`` for a reported advisory encoding
///   divergence, or an argument or closed-session error.
axoloty_zenoh_result_t axoloty_zenoh_poll(const axoloty_zenoh_session_t *session,
                                          const axoloty_zenoh_subscription_t *subscription,
                                          uint8_t *key,
                                          uint32_t key_capacity,
                                          uint32_t *out_key_length,
                                          uint8_t *payload,
                                          uint32_t payload_capacity,
                                          uint32_t *out_payload_length);

/// Polls the oldest frame from one subscription, transferring ownership of its
/// actual-length payload allocation to ``out_sample``.
///
/// On ``AXOLOTY_ZENOH_OK``, the caller owns ``out_sample->payload`` and must
/// release it with ``axoloty_zenoh_sample_release`` even if the session is
/// later closed. On any non-OK result, ``out_sample`` is zeroed with a `NULL`
/// payload pointer. Notification ordering matches ``axoloty_zenoh_poll``.
///
/// - Parameters:
///   - session: An open session.
///   - subscription: A live handle returned by ``axoloty_zenoh_subscribe``.
///   - out_sample: Receives the owned sample metadata and payload pointer.
/// - Returns: ``AXOLOTY_ZENOH_OK`` with one owned sample, or the polling
///   notification/error result.
axoloty_zenoh_result_t axoloty_zenoh_poll_sample(const axoloty_zenoh_session_t *session,
                                                 const axoloty_zenoh_subscription_t *subscription,
                                                 axoloty_zenoh_sample_t *out_sample);

/// Releases the heap payload owned by ``sample`` and resets it to empty.
///
/// Safe to call on a zero-length sample, an already-released sample, or `NULL`.
/// Does not require the originating session to remain open.
///
/// - Parameter sample: Sample previously populated by ``axoloty_zenoh_poll_sample``.
void axoloty_zenoh_sample_release(axoloty_zenoh_sample_t *sample);

/// Reads how many router connections a client session has lost since it opened.
///
/// Zenoh keeps a connection in ``axoloty_zenoh_connected_router_count`` while it
/// closes it, and can connect again at once. This number also shows a loss that
/// the router count does not show. Host only.
///
/// - Parameters:
///   - session: An open session.
///   - out_count: Receives the number. Must not be `NULL`.
/// - Returns: ``AXOLOTY_ZENOH_OK``, ``AXOLOTY_ZENOH_NOT_OPEN``, or
///   ``AXOLOTY_ZENOH_INVALID_ARGUMENT``.
axoloty_zenoh_result_t axoloty_zenoh_lost_router_count(const axoloty_zenoh_session_t *session,
                                                       uint32_t *out_count);

/// The connections of a session to other hosts.
typedef struct axoloty_zenoh_link_status_t {
    /// Connections that are open now.
    uint32_t count;
    /// Connections opened since the session opened. A connection that already
    /// existed when ``axoloty_zenoh_open`` returned can be missing here.
    uint32_t opened;
    /// Connections lost since the session opened.
    uint32_t lost;
} axoloty_zenoh_link_status_t;

/// Reads the connections of a session to other hosts, in every mode (since
/// 2.5.0). Host only.
///
/// The counters also show a connection that was lost and replaced between two
/// calls.
///
/// - Parameters:
///   - session: An open session.
///   - out_status: Receives the numbers. Must not be `NULL`.
/// - Returns: ``AXOLOTY_ZENOH_OK``, ``AXOLOTY_ZENOH_NOT_OPEN``,
///   ``AXOLOTY_ZENOH_TRANSPORT_ERROR``, or ``AXOLOTY_ZENOH_INVALID_ARGUMENT``.
axoloty_zenoh_result_t axoloty_zenoh_link_status(const axoloty_zenoh_session_t *session,
                                                 axoloty_zenoh_link_status_t *out_status);

/// Reads the refused certificates of this process (since 2.7.0). Host only.
///
/// Zenoh does not say to which session a refusal belongs. It reports refusals only
/// in its log, so the first session with certificates takes over that log. If the
/// application set up the log before, only refusals of names that are not allowed
/// are counted.
///
/// - Parameters:
///   - out_refusals: Receives all refusals. Must not be `NULL`.
///   - out_connecting: Receives only the refusals on links that this process tried to
///     open, or `NULL`.
/// - Returns: ``AXOLOTY_ZENOH_OK``, or ``AXOLOTY_ZENOH_INVALID_ARGUMENT``.
axoloty_zenoh_result_t axoloty_zenoh_certificate_refusals(axoloty_zenoh_certificate_refusals_t *out_refusals,
                                                          axoloty_zenoh_certificate_refusals_t *out_connecting);

/// Declares that this host is alive (since 2.6.0). Host only.
///
/// Other hosts that watch a matching key learn that it exists. They learn that it
/// is gone when this session closes, when the process ends, or when no connection
/// to it is left. A connection that is replaced can also look like this for a
/// short time. A session has one token, until it closes.
///
/// - Parameters:
///   - session: An open session.
///   - key: The key of the token, without wildcards.
///   - key_length: The number of bytes in ``key``.
/// - Returns: ``AXOLOTY_ZENOH_OK``, ``AXOLOTY_ZENOH_NOT_OPEN``,
///   ``AXOLOTY_ZENOH_CAPACITY_EXCEEDED`` if the session has a token,
///   ``AXOLOTY_ZENOH_TRANSPORT_ERROR``, or ``AXOLOTY_ZENOH_INVALID_ARGUMENT``.
axoloty_zenoh_result_t axoloty_zenoh_declare_liveliness(axoloty_zenoh_session_t *session,
                                                        const uint8_t *key,
                                                        uint32_t key_length);

/// Starts to watch which hosts are alive (since 2.6.0). Host only.
///
/// ``axoloty_zenoh_poll_liveliness`` first returns the tokens that exist, and
/// then each change. A session has one watch, until it closes. It does not use a
/// subscriber slot.
///
/// - Parameters:
///   - session: An open session.
///   - key: The key expression of the tokens.
///   - key_length: The number of bytes in ``key``.
/// - Returns: The same results as ``axoloty_zenoh_declare_liveliness``.
axoloty_zenoh_result_t axoloty_zenoh_watch_liveliness(axoloty_zenoh_session_t *session,
                                                      const uint8_t *key,
                                                      uint32_t key_length);

/// Takes the next change of a token (since 2.6.0). Host only.
///
/// If more than ``AXOLOTY_ZENOH_LIVELINESS_QUEUE_CAPACITY`` changes wait, some
/// are lost. The call then discards the waiting ones and returns
/// ``AXOLOTY_ZENOH_QUEUE_FULL``. The caller must forget which tokens it saw going
/// away, because they can exist again.
///
/// - Parameters:
///   - session: An open session.
///   - key: Receives the key of the token.
///   - key_capacity: At least ``AXOLOTY_ZENOH_MAX_KEY_BYTES``.
///   - out_key_length: Receives the number of bytes in ``key``.
///   - out_alive: Receives whether the token exists now.
/// - Returns: ``AXOLOTY_ZENOH_OK``, ``AXOLOTY_ZENOH_QUEUE_EMPTY``,
///   ``AXOLOTY_ZENOH_QUEUE_FULL``, ``AXOLOTY_ZENOH_NOT_OPEN``, or
///   ``AXOLOTY_ZENOH_INVALID_ARGUMENT``.
axoloty_zenoh_result_t axoloty_zenoh_poll_liveliness(axoloty_zenoh_session_t *session,
                                                     uint8_t *key,
                                                     uint32_t key_capacity,
                                                     uint32_t *out_key_length,
                                                     bool *out_alive);

/// Reads ready-sample queue accounting for ``session`` and process-wide
/// allocation totals.
///
/// - Parameters:
///   - session: An open session.
///   - out_stats: Receives the snapshot. Must not be `NULL`.
/// - Returns: ``AXOLOTY_ZENOH_OK``, ``AXOLOTY_ZENOH_NOT_OPEN``, or
///   ``AXOLOTY_ZENOH_INVALID_ARGUMENT``.
axoloty_zenoh_result_t axoloty_zenoh_memory_stats(const axoloty_zenoh_session_t *session,
                                                  axoloty_zenoh_memory_stats_t *out_stats);

/// Reads process-wide live and cumulative C façade payload allocations.
///
/// Any output pointer may be `NULL` if that counter is not needed.
void axoloty_zenoh_process_allocation_stats(uint64_t *out_active_allocations,
                                            uint64_t *out_active_bytes,
                                            uint64_t *out_total_allocations,
                                            uint64_t *out_total_releases);

/// Reads the number of currently queued frames (0 through queue capacity).
///
/// - Parameters:
///   - session: An open session.
///   - out_depth: Receives the current bounded queue depth.
/// - Returns: ``AXOLOTY_ZENOH_OK``, ``AXOLOTY_ZENOH_NOT_OPEN``, or
///   ``AXOLOTY_ZENOH_INVALID_ARGUMENT``.
axoloty_zenoh_result_t axoloty_zenoh_queue_depth(const axoloty_zenoh_session_t *session,
                                                 const axoloty_zenoh_subscription_t *subscription,
                                                 uint32_t *out_depth);

/// Reads the total number of newest frames dropped because the queue was full.
///
/// - Parameters:
///   - session: An open session.
///   - out_count: Receives the atomic dropped-frame count.
/// - Returns: ``AXOLOTY_ZENOH_OK``, ``AXOLOTY_ZENOH_NOT_OPEN``, or
///   ``AXOLOTY_ZENOH_INVALID_ARGUMENT``.
axoloty_zenoh_result_t axoloty_zenoh_dropped_frame_count(const axoloty_zenoh_session_t *session,
                                                         const axoloty_zenoh_subscription_t *subscription,
                                                         uint32_t *out_count);

/// Reads the total number of frames dropped because the key was empty or longer
/// than ``AXOLOTY_ZENOH_MAX_KEY_BYTES``, or the payload exceeded the session's
/// configured payload limit (see
/// ``axoloty_zenoh_open_with_payload_limit``).
///
/// - Parameters:
///   - session: An open session.
///   - out_count: Receives the atomic oversized-frame count.
/// - Returns: ``AXOLOTY_ZENOH_OK``, ``AXOLOTY_ZENOH_NOT_OPEN``, or
///   ``AXOLOTY_ZENOH_INVALID_ARGUMENT``.
axoloty_zenoh_result_t axoloty_zenoh_oversized_frame_count(const axoloty_zenoh_session_t *session,
                                                            const axoloty_zenoh_subscription_t *subscription,
                                                            uint32_t *out_count);

/// Reads the total number of inbound samples whose advisory Zenoh `Encoding`
/// was not `application/cbor`.
///
/// The route prefix is the authoritative decode signal, so the value is a
/// diagnostic only: it never gates admission, and a counted sample is still
/// delivered. A receiver decodes by route, and a payload that is not valid
/// CBOR fails later as a structured rejection.
///
/// - Parameters:
///   - session: An open session.
///   - out_count: Receives the atomic unsupported-encoding count.
/// - Returns: ``AXOLOTY_ZENOH_OK``, ``AXOLOTY_ZENOH_NOT_OPEN``, or
///   ``AXOLOTY_ZENOH_INVALID_ARGUMENT``.
axoloty_zenoh_result_t axoloty_zenoh_unsupported_encoding_count(
    const axoloty_zenoh_session_t *session,
    const axoloty_zenoh_subscription_t *subscription,
    uint32_t *out_count);

#ifdef __cplusplus
}
#endif

#endif /* AXOLOTY_ZENOH_H */
