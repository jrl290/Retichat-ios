//
//  CRetichatFFI.h
//  Retichat
//
//  C header for the Rust FFI static library (libretichat_ffi.a).
//  Included via the bridging header so Swift can call these functions.
//
//  Three API layers:
//    rns_*      — Universal Reticulum transport client API (from Reticulum-rust/cffi).
//    lxmf_*     — Universal high-level LXMF client API (from LXMF-rust/cffi).
//    retichat_* — App-specific transport utilities (thin wrappers, legacy compat).
//

#ifndef CRetichatFFI_h
#define CRetichatFFI_h

#include <stdint.h>
#include <stdbool.h>

// ===========================================================================
//  Reticulum Transport API — universal, language-bridge-friendly
// ===========================================================================

#pragma mark - RNS Library

char *rns_last_error(void);
void  rns_free_string(char *ptr);
void  rns_free_bytes(uint8_t *ptr, uint32_t len);

#pragma mark - RNS Client Lifecycle

uint64_t rns_client_start(const char *config_dir,
                           const char *identity_path,
                           int32_t create_identity,
                           int32_t log_level);

int32_t rns_client_shutdown(uint64_t client);

#pragma mark - RNS Client Queries

uint64_t rns_client_identity_handle(uint64_t client);
int32_t  rns_client_identity_hash(uint64_t client, uint8_t *out_buf, uint32_t buf_len);
int32_t  rns_client_dest_hash(uint64_t client,
                               const char *app_name,
                               const char *aspects,
                               uint8_t *out_buf, uint32_t buf_len);
void     rns_client_persist(uint64_t client);

#pragma mark - RNS Transport

int32_t rns_transport_has_path(const uint8_t *dest_hash, uint32_t len);
int32_t rns_identity_known(const uint8_t *dest_hash, uint32_t len);
int32_t rns_transport_request_path(const uint8_t *dest_hash, uint32_t len);
int32_t rns_transport_hops_to(const uint8_t *dest_hash, uint32_t len);

/// Query whether a configured interface is currently online.
/// Returns: 1 = online, 0 = offline, -1 = unknown / no such interface.
int32_t rns_interface_online(const char *name);

#pragma mark - RNS Settings

void    rns_set_drop_announces(int32_t enabled);
int32_t rns_set_keepalive_interval(double secs);

#pragma mark - RNS Network Connectivity

/// Signal that network connectivity has been restored.
/// Wakes all TCP client reconnect loops for an immediate retry.
void rns_nudge_reconnect(void);

#pragma mark - RNS Identity (standalone)

uint64_t rns_identity_from_bytes(const uint8_t *bytes, uint32_t len);
int32_t  rns_identity_public_key(uint64_t handle, uint8_t *out_buf, uint32_t buf_len);
int32_t  rns_identity_destroy(uint64_t handle);

#pragma mark - RNS Packet

int32_t rns_packet_send_to_hash(const uint8_t *dest_hash, uint32_t dest_hash_len,
                                 const char *app_name,
                                 const char *aspects,
                                 const uint8_t *payload, uint32_t payload_len);

#pragma mark - RNS Link Request

/// Blocking — call from a background thread.
/// Returns response bytes (free with rns_free_bytes), or NULL.
uint8_t *rns_link_request(const uint8_t *dest_hash, uint32_t dest_hash_len,
                           const char *app_name,
                           const char *aspects,
                           uint64_t identity_handle,
                           const char *path,
                           const uint8_t *payload, uint32_t payload_len,
                           double timeout_secs,
                           uint32_t *out_len);

// ===========================================================================
//  LXMF Client API — universal, high-level, language-bridge-friendly
// ===========================================================================

#pragma mark - LXMF Library

char *lxmf_last_error(void);
void  lxmf_free_string(char *ptr);
void  lxmf_free_bytes(uint8_t *ptr, uint32_t len);

#pragma mark - LXMF Client Lifecycle

/// `display_name` is the initial Message Display Name (DISPLAY_NAMES.md §4.1):
/// sent inside messages (key 0 of the Retichat field 0xD1) by the name-ledger
/// rule, never announced.
/// NULL/"" = none. The Announce Display Name starts empty; set both at runtime
/// with lxmf_client_set_message_display_name / lxmf_client_set_announce_display_name.
uint64_t lxmf_client_start(const char *config_dir,
                            const char *storage_path,
                            const char *identity_path,
                            int32_t create_identity,
                            const char *display_name,
                            int32_t log_level,
                            int32_t stamp_cost);

/// lxmf_client_start with the delivery ratchets' mirror and freeze in place
/// before the ratchets load and before the delivery destination is registered
/// with Transport (which can announce it, and so rotate, from then on).
/// Reticulum-rust PARITY-AUDIT-1.5.2.md A29: a named departure, off by default.
/// `ratchets_mirror_dir`: NULL/"" = none; else an existing directory that
///   receives the identical ratchet file (`<dest hexhash>.ratchets`) after every
///   write of it. The app passes the directory the NSE loads its ratchets from.
/// `ratchets_frozen`: non-zero = read-only ratchets: never rotated, the file
///   never written or created; announces carry the newest ratchet held and
///   decryption reloads the file after a miss. The NSE passes 1.
uint64_t lxmf_client_start_with_ratchets(const char *config_dir,
                                         const char *storage_path,
                                         const char *identity_path,
                                         int32_t create_identity,
                                         const char *display_name,
                                         int32_t log_level,
                                         int32_t stamp_cost,
                                         const char *ratchets_mirror_dir,
                                         int32_t ratchets_frozen);

/// A29 at runtime, on every copy of the delivery destination (router,
/// Transport, client handle). Prefer lxmf_client_start_with_ratchets: set
/// here, a rotation already under way is not covered. NULL/"" stops the
/// mirror; `frozen` 0 unfreezes. Return 0 on success, -1 on error.
int32_t lxmf_client_set_ratchets_mirror_dir(uint64_t client, const char *dir);
int32_t lxmf_client_set_ratchets_frozen(uint64_t client, int32_t frozen);

int32_t lxmf_client_shutdown(uint64_t client);

#pragma mark - LXMF Client Callbacks

/// `signature_valid`: 1 validated, 0 not. `unverified_reason`: 0 validated,
/// 1 source unknown (no key for the source yet), 2 signature invalid.
/// DISPLAY_NAMES.md §5.2 accepts a 0xD1 name differently for 1 and 2, so
/// decide on `unverified_reason`, never on `signature_valid` alone.
typedef void (*lxmf_delivery_callback_t)(
    void *context,
    const uint8_t *hash, uint32_t hash_len,
    const uint8_t *src_hash, uint32_t src_len,
    const uint8_t *dest_hash, uint32_t dest_len,
    const char *title,
    const char *content,
    double timestamp,
    int32_t signature_valid,
    int32_t unverified_reason,
    const uint8_t *fields_raw, uint32_t fields_len
);

/// `display_name` is the announce's name cleaned with the announce rules
/// (DISPLAY_NAMES.md §5.1 announceName; "Anonymous Peer" is none), or NULL.
typedef void (*lxmf_announce_callback_t)(
    void *context,
    const uint8_t *dest_hash, uint32_t dest_len,
    const char *display_name
);

typedef void (*lxmf_sync_complete_callback_t)(
    void *context,
    uint32_t message_count
);

typedef void (*lxmf_message_state_callback_t)(
    void *context,
    const uint8_t *msg_hash, uint32_t hash_len,
    uint8_t state
);

typedef void (*lxmf_app_link_status_callback_t)(
    void *context,
    const uint8_t *dest_hash, uint32_t hash_len,
    uint8_t status
);

typedef void (*lxmf_app_link_packet_callback_t)(
    void *context,
    const uint8_t *bytes, uint32_t bytes_len
);

/// APP_LINK request completion callback (async variant).
///
/// Fires exactly once per `lxmf_app_link_request_async` invocation.
///
/// `status`:
///   0 = success — `bytes`/`bytes_len` describe the response payload.
///       Pointer is only valid for the duration of the callback; copy
///       before returning.
///   1 = timeout
///   2 = failed (peer rejected / link torn down before response)
///   3 = error (link not active, invalid args; check `lxmf_last_error`)
typedef void (*lxmf_app_link_request_callback_t)(
    void *context,
    const uint8_t *bytes, uint32_t bytes_len,
    int32_t status
);

/// APP_LINK plain-DATA send completion callback.
///
/// Fires exactly once per `lxmf_app_link_send_async` invocation.
///
/// `status`:
///   0 = delivered (Reticulum LRPROOF received)
///   1 = failed (tier chain exhausted without delivery proof)
typedef void (*lxmf_app_link_send_callback_t)(
    void *context,
    int32_t status
);

int32_t lxmf_client_set_delivery_callback(uint64_t client,
                                           lxmf_delivery_callback_t callback,
                                           void *context);

int32_t lxmf_client_set_announce_callback(uint64_t client,
                                           lxmf_announce_callback_t callback,
                                           void *context);

int32_t lxmf_client_set_sync_complete_callback(uint64_t client,
                                                lxmf_sync_complete_callback_t callback,
                                                void *context);

int32_t lxmf_client_set_message_state_callback(uint64_t client,
                                                lxmf_message_state_callback_t callback,
                                                void *context);

#pragma mark - RFed's standard, version 3 (RFed-spec-next RFed.md; rust/retichat-ffi/src/rfed.rs)

// Bytes as pointer and length, structure as JSON text. A returned string is
// freed with rns_free_string, returned bytes with rns_free_bytes. NULL or -1:
// an error, which rns_last_error names. Callbacks run on a thread of the
// stack's, never the caller's.

typedef void (*retichat_rfed_json_cb)(void *context, const char *json);
typedef void (*retichat_rfed_flag_cb)(void *context, int32_t value);

/// The node of identity hash `node_identity` (16 bytes) as JSON: link,
/// propagation, heard, name, cost, version, backup, usable, lxmf_asks, lxmf_limit.
char *retichat_rfed_node(const uint8_t *node_identity, uint32_t len);
/// The data of the request a JSON object describes, by its "path".
uint8_t *retichat_rfed_request(const char *object, uint32_t *out_len);
/// The node's answer to the request on `path`, read into JSON ({"ok": ...}).
char *retichat_rfed_read(const char *path, const uint8_t *answer, uint32_t len);
/// A push from the node, read into JSON; "null" when not the standard's form.
char *retichat_rfed_read_push(const char *path, const uint8_t *data, uint32_t len);
/// What to send after a hello, from the device's own registrations and the answer.
char *retichat_rfed_after_hello(const char *own, const char *hello);
/// /hello on each new held link to `node_link`, after identify; ACTIVE only once
/// accepted. `since` below 0: none. Set before the link opens.
int32_t retichat_rfed_set_hello(const uint8_t *node_link, uint32_t len, uint8_t active, int64_t since,
                                retichat_rfed_json_cb callback, void *context);
/// Each node whose lxmf.propagation announce is heard with LXMF's terms: its identity hash (hex) to `callback`. One for the process.
int32_t retichat_rfed_on_propagation_heard(retichat_rfed_json_cb callback, void *context);
/// Each node's rfed.link announce heard, a path response included, to `callback` as JSON
/// {"node","link","name","version","backup","usable","hops"} (hops null: no path held). One for the process.
int32_t retichat_rfed_on_node_heard(retichat_rfed_json_cb callback, void *context);
/// The node at `link` (16 bytes) that home named as the backup, as JSON like the
/// above when its announce is held; else "null", once its path is asked for.
char *retichat_rfed_backup_named(const uint8_t *link, uint32_t len);
/// The hello, then each request of `requests` (a JSON list), in turn on one link
/// to `node_link` identified as `device`. BLOCKS up to `ceiling_secs`. JSON.
char *retichat_rfed_hello_then(const uint8_t *node_link, uint32_t len, uint64_t device,
                               const char *requests, double ceiling_secs);
int32_t retichat_rfed_clear_hello(const uint8_t *node_link, uint32_t len);
/// The hello again on the active held link: 1 when it went, 0 when no link.
int32_t retichat_rfed_hello_again(const uint8_t *node_link, uint32_t len);
/// The router's LXMF propagation on the held link to that node, each upload
/// stamped at `stamp_cost`; no node (NULL, 0) removes it. 1 reaching, 0 not, -1.
int32_t retichat_rfed_set_carrier(uint64_t client, const uint8_t *node_identity, uint32_t len, uint32_t stamp_cost);
/// A post's stamp at `cost` (32 bytes); NULL with out_len 0 when the cost is 0.
uint8_t *retichat_rfed_post_stamp(const uint8_t *channel, const uint8_t *post, uint32_t post_len,
                                  uint32_t cost, uint32_t *out_len);
/// The data of /distro/register for the device's public key, under the Distro of identity handle `distro`.
uint8_t *retichat_rfed_distro_register(uint64_t distro, const uint8_t *device_public_key, uint32_t len,
                                       uint32_t *out_len);
/// The app_data of the Distro's announce: [announce name | nil, nil, [0xD0]].
uint8_t *retichat_rfed_distro_app_data(const uint8_t *announce_name, uint32_t len, uint32_t *out_len);
/// The data of /distro/announce: a new announce of the Distro Address.
uint8_t *retichat_rfed_distro_announce(uint64_t distro, const uint8_t *app_data, uint32_t app_data_len,
                                       const uint8_t *ratchet, uint32_t ratchet_len, uint32_t *out_len);
/// The data of /distro/sync: the LXMF message for the Distro, marked and stamped at `cost`.
uint8_t *retichat_rfed_distro_sync(const uint8_t *message, uint32_t len, uint32_t cost, uint32_t *out_len);
/// A new identity's 64-byte private key into `out_private`, for the alias. 64, or -1.
int32_t retichat_rfed_new_identity(uint8_t *out_private);
/// The wake address of the alias (identity handle) as hex.
char *retichat_rfed_wake_address(uint64_t alias);
/// A wake as a bridge's push carries it (base64 decoded), opened with the alias;
/// `home`: the home and backup nodes' link addresses, 16 bytes each.
char *retichat_rfed_open_wake(uint64_t alias, const uint8_t *encrypted, uint32_t len,
                              const uint8_t *home, uint32_t home_len);
/// Host the alias's wake address, proving every packet that reaches it.
int32_t retichat_rfed_host_wake(uint64_t alias, const uint8_t *home, uint32_t home_len,
                                retichat_rfed_json_cb callback, void *context);
/// Announce the hosted wake address on the named interfaces (a name a line; NULL: all up).
int32_t retichat_rfed_announce_wake(uint64_t alias, const char *interfaces);
/// /register (`token`) or /unregister (`token` NULL) at the bridge's rfed.push, on a link
/// identified with the alias. 0 when it went, -1 when not (its key not known).
int32_t retichat_rfed_bridge_token(const uint8_t *bridge, uint32_t len, uint64_t alias,
                                   const char *token, const char *environment,
                                   retichat_rfed_json_cb callback, void *context);
/// Today's removal of the token filed under `device` (Device Address), one packet to the
/// bridge's old removal address with a proof asked for; `callback` gets 1 when proved.
int32_t retichat_rfed_old_token_removal(const uint8_t *bridge, uint32_t len, uint8_t apple,
                                        const uint8_t *device, uint32_t device_len,
                                        retichat_rfed_flag_cb callback, void *context);

#pragma mark - LXMF Client Queries

uint64_t lxmf_client_identity_handle(uint64_t client);
int32_t lxmf_client_identity_hash(uint64_t client, uint8_t *out_buf, uint32_t buf_len);
int32_t lxmf_client_dest_hash(uint64_t client, uint8_t *out_buf, uint32_t buf_len);

#pragma mark - LXMF Propagation

int32_t lxmf_client_set_propagation_node(uint64_t client, const uint8_t *node_hash, uint32_t node_len);
int32_t lxmf_client_sync(uint64_t client, const uint8_t *node_hash, uint32_t node_len);
int32_t lxmf_client_ingest_propagated(uint64_t client, const uint8_t *lxmf_data, uint32_t lxmf_len);
int32_t lxmf_client_propagation_state(uint64_t client);
float   lxmf_client_propagation_progress(uint64_t client);
int32_t lxmf_client_cancel_propagation(uint64_t client);

#pragma mark - LXMF Peer Link Status

/// Query the current direct-link status for a peer.
/// Returns: 0 = no link / closed, 1 = pending (establishing), 2 = active, -1 on error.
int32_t lxmf_peer_link_status(uint64_t client, const uint8_t *dest_hash, uint32_t dest_len);

#pragma mark - LXMF App Links

/// Open an app link.  Watches dest, requests path, establishes link
/// when path arrives.  Push-driven (no polling).  Link kept alive
/// automatically and exempt from inactivity cleanup.
///
/// `app_name` and `aspects_csv` describe the destination identity that the
/// router must resolve when (re)establishing the link. Examples:
///   app_name="lxmf", aspects_csv="delivery"  — peer chat link.
///   app_name="rfed", aspects_csv="channel"   — rfed channel link.
///   app_name="rfed", aspects_csv="notify"    — rfed notify link.
/// `aspects_csv` is `.`-separated; pass "" if the app has no aspects.
/// Returns 0 on success, -1 on error.
int32_t lxmf_app_link_open(uint64_t client,
                            const uint8_t *dest_hash, uint32_t dest_len,
                            const char *app_name,
                            const char *aspects_csv);

/// Open a persistent app link.
///
/// Same registration semantics as `lxmf_app_link_open`, but once the
/// path-race succeeds AppLinks holds the outbound link open so request-style
/// traffic can reuse it directly.
/// Returns 0 on success, -1 on error.
int32_t lxmf_app_link_open_persistent(uint64_t client,
                                       const uint8_t *dest_hash, uint32_t dest_len,
                                       const char *app_name,
                                       const char *aspects_csv);

/// Close an app link.  Tears down the direct link.
/// Returns 0 on success, -1 on error.
int32_t lxmf_app_link_close(uint64_t client,
                             const uint8_t *dest_hash, uint32_t dest_len);

/// Query app link status.
///   0 = not tracked (NONE)
///   1 = path requested (PATH_REQUESTED)
///   2 = link establishing (ESTABLISHING)
///   3 = link active, ready to send (ACTIVE)
///   4 = disconnected, will reconnect on next announce (DISCONNECTED)
///  -1 = parameter error
int32_t lxmf_app_link_status(uint64_t client,
                              const uint8_t *dest_hash, uint32_t dest_len);

/// Explicit deterministic re-open trigger for an existing app link.
///
/// Invalidates the cached liveness winner for `dest_hash` and runs one fresh
/// AppLinks re-open cycle. Intended for host-driven nudges when the app has a
/// concrete reason to refresh a persistent link now.
/// Returns 0 on success, -1 on error.
int32_t lxmf_app_link_reopen(uint64_t client,
                              const uint8_t *dest_hash, uint32_t dest_len);

/// Register an app-link reconnect handler for a non-LXMF destination aspect.
///
/// The built-in announce handler only fires for `lxmf.delivery`; call this for
/// every extra aspect (e.g. "rfed.channel", "rfed.notify") so that when that
/// destination announces the router re-establishes any open app-link to it.
/// Call once per aspect during startup.
/// Returns 0 on success, -1 on error.
int32_t lxmf_app_link_register_reconnect(uint64_t client,
                                          const char *aspect_filter);

/// Register an APP_LINK status callback on the global registry.
///
/// The callback fires whenever an APP_LINK transitions state.  Status byte:
///   0 = NONE, 1 = PATH_REQUESTED, 2 = ESTABLISHING,
///   3 = ACTIVE, 4 = DISCONNECTED, and the event 5 = RECOVERED (a held STALE
///   link heard from its peer again and is ACTIVE once more; never a state,
///   so lxmf_app_link_status never returns it, and a handler that acts on
///   ACTIVE alone ignores it).
///
/// Multiple callbacks may be registered.  The callback runs on the link
/// actor thread and MUST NOT block — copy any data and dispatch off-thread.
/// Returns 0 on success, -1 on error.
int32_t lxmf_app_link_register_status_callback(uint64_t client,
                                                lxmf_app_link_status_callback_t callback,
                                                void *context);

/// Register a packet callback for DATA received on a persistent APP_LINK.
///
/// The callback is attached to the tracked persistent link for `dest_hash`.
/// If the link is already ACTIVE, it is installed immediately; if the link
/// reconnects later, it is reattached on the next ACTIVE transition.
/// Returns 0 on success, -1 on error.
int32_t lxmf_app_link_register_packet_callback(uint64_t client,
                                                const uint8_t *dest_hash,
                                                uint32_t dest_len,
                                                lxmf_app_link_packet_callback_t callback,
                                                void *context);

/// A request the node sends on a held outbound APP_LINK (rfed.link's
/// `/delivery` and `/lxmf/delivery` pushes, RFed-spec Link.md). Return true only
/// when the app now holds the blob: the answer goes back as msgpack bool and is
/// the delivery proof. Runs on a link worker thread, which waits for it.
typedef bool (*lxmf_app_link_inbound_request_callback_t)(
    void *context,
    const char *path,
    const uint8_t *data,
    uint32_t data_len);

/// Set up every held outbound link to `dest_hash` from now on: identify as this
/// client once established (`identify` != 0), and answer the node's requests on
/// each path in `paths_csv` (comma-separated) with `callback`. Call before
/// opening the link; an open link keeps its setup until it re-opens.
/// Returns 0 on success, -1 on error.
int32_t lxmf_app_link_set_outbound_setup(uint64_t client,
                                         const uint8_t *dest_hash,
                                         uint32_t dest_len,
                                         int32_t identify,
                                         const char *paths_csv,
                                         lxmf_app_link_inbound_request_callback_t callback,
                                         void *context);

/// Notify the router that the host's network reachability state has
/// changed (interface up/down, Wi-Fi <-> cellular, VPN flipped, etc.).
///
/// Triggers ONE fresh app-link establishment attempt for every registered
/// app-link that is not currently active or already establishing. The
/// router does not retry on its own — call this from a network-state
/// observer (NWPathMonitor on iOS, ConnectivityManager on Android).
/// Returns 0 on success, -1 on error.
int32_t lxmf_app_link_network_changed(uint64_t client);

/// Send a blocking request on an existing app-link.
///
/// Reuses an existing active app-link handle, typically one established by
/// `lxmf_app_link_open_persistent`, instead of opening a fresh outbound link
/// per request.  The link must already be in the ACTIVE state (call
/// `lxmf_app_link_status` first) — returns NULL with `lxmf_last_error`
/// describing the reason if not.
///
/// Blocking call — invoke from a background thread.
/// Returns response bytes (free with `lxmf_free_bytes`) or NULL on error
/// / timeout / link not active.
uint8_t *lxmf_app_link_request(uint64_t client,
                                const uint8_t *dest_hash, uint32_t dest_len,
                                const char *path,
                                const uint8_t *payload, uint32_t payload_len,
                                double timeout_secs,
                                uint32_t *out_len);

/// Non-blocking variant of `lxmf_app_link_request`.
///
/// Issues a request on the existing app-link to `dest_hash` and fires
/// `callback(context, bytes, bytes_len, status)` exactly once when the
/// response arrives, the request fails, or `timeout_secs` elapses.
/// A `timeout_secs` of 0 or less sets no deadline of the caller's: the
/// request is decided by its own events alone (a slow route's request).
///
/// Returns 0 on success (callback will fire), -1 on immediate error
/// (callback will NOT fire; check `lxmf_last_error`).
///
/// Preferred over the blocking variant when called from cooperative
/// concurrency contexts (Swift async, Kotlin coroutines): avoids parking
/// a high-QoS pool thread on a Default-QoS Rust receive. See
/// DESIGN_PRINCIPLES.md §1.
int32_t lxmf_app_link_request_async(uint64_t client,
                                     const uint8_t *dest_hash, uint32_t dest_len,
                                     const char *path,
                                     const uint8_t *payload, uint32_t payload_len,
                                     double timeout_secs,
                                     lxmf_app_link_request_callback_t callback,
                                     void *context);

/// How fast the route to `dest_hash` is, from the round trip its link
/// measured as it came up: 0 = not measured yet, 1 = fast, 2 = slow (over
/// a second).  Returns -1 on parameter error.
int32_t lxmf_app_link_route_speed(const uint8_t *dest_hash, uint32_t dest_len);

/// Non-blocking plain DATA send via an ephemeral APP_LINK.
///
/// Registers the destination spec for `app_name` / `aspects_csv`, sends one
/// DATA packet, and fires `callback` exactly once on LRPROOF delivery or
/// terminal failure.
/// Returns 0 on success (callback will fire), -1 on immediate error.
int32_t lxmf_app_link_send_async(uint64_t client,
                                  const uint8_t *dest_hash, uint32_t dest_len,
                                  const char *app_name,
                                  const char *aspects_csv,
                                  const uint8_t *payload, uint32_t payload_len,
                                  lxmf_app_link_send_callback_t callback,
                                  void *context);

#pragma mark - LXMF Announce

int32_t lxmf_client_announce(uint64_t client);
int32_t lxmf_client_watch(uint64_t client, const uint8_t *dest_hash, uint32_t dest_len);

/// Opt this client's delivery destination into Transport's auto-announce
/// daemon. Transport will then re-announce automatically:
///   * once on every interface false→true `online` transition, and
///   * every `refresh_secs` seconds (pass 0.0 to disable periodic
///     refresh and only re-announce on interface up-edges).
/// Idempotent: a second call updates the entry. Returns 0 on success.
int32_t lxmf_client_publish(uint64_t client, double refresh_secs);

/// Remove this client's delivery destination from the auto-announce
/// daemon. Returns 0 on success.
int32_t lxmf_client_unpublish(uint64_t client);

/// Buffer size, NUL included, that holds any cleaned display name: 64
/// scalars of up to 4 UTF-8 bytes each, plus the NUL.
#define LXMF_DISPLAY_NAME_BUF_LEN 257

/// Look up the Announce Display Name last heard from a destination hash
/// (DISPLAY_NAMES.md §5.1 announceName: cleaned, "Anonymous Peer" is none).
/// Writes a NUL-terminated UTF-8 string into out_buf.
/// Returns the number of bytes written (including NUL), or 0 if none / buffer too small.
/// Pass a buffer of LXMF_DISPLAY_NAME_BUF_LEN bytes: a smaller one reports
/// the longest names as none.
int32_t lxmf_client_recall_display_name(uint64_t client,
                                         const uint8_t *dest_hash, uint32_t dest_len,
                                         char *out_buf, uint32_t buf_len);

#pragma mark - Display names (DISPLAY_NAMES.md)

/// Set the Message Display Name at runtime (§4.1): the router adds it (key 0
/// of the Retichat field 0xD1) to outbound messages by the name-ledger rule,
/// merged with any app entries in that map. NULL or "" clears it.
/// Cleaned (§3). No restart. Returns 0 on success, -1 on error (e.g. not UTF-8).
int32_t lxmf_client_set_message_display_name(uint64_t client, const char *name);

/// Set the Announce Display Name at runtime (§2.2): the PUBLIC name in this
/// client's lxmf.delivery announce. NULL or "" (the default) announces nil.
/// Cleaned with the announce rules ("Anonymous Peer" is none). The next
/// announce carries it. Returns 0 on success, -1 on error.
int32_t lxmf_client_set_announce_display_name(uint64_t client, const char *name);

/// Clean a display name exactly as the router does (§3), for the settings
/// screens. `announce` non-zero also maps "Anonymous Peer" to none.
/// Returns a NUL-terminated UTF-8 string (free with lxmf_free_string), or
/// NULL when the input cleans to no name. Never fails.
char *lxmf_display_name_clean(const uint8_t *raw, uint32_t raw_len, int32_t announce);

/// Decode the name, key 0 of the Retichat field 0xD1 ({0xD1: {0: name}}; a
/// 0xD1 that is not a map is absent), from the msgpack `fields_raw` a
/// delivery callback hands over. Returns a heap buffer (free with lxmf_free_bytes), at least 3 bytes:
///     [0]     name_state  0 = absent, 1 = clear, 2 = name
///     [1..3]  name_len    u16 BE (0 unless state 2)
///     [3..]   name        cleaned UTF-8
/// Accepting it depends on the message's signature (§5.2).
uint8_t *lxmf_display_name_decode(const uint8_t *fields_raw, uint32_t fields_len,
                                  uint32_t *out_len);

#pragma mark - LXMF Messages

uint64_t lxmf_message_new(uint64_t client,
                           const uint8_t *dest_hash, uint32_t dest_len,
                           const char *content, const char *title,
                           uint8_t method);

/// Set a top-level LXMF field (e.g. 0xA0-0xA8, the group fields senders use
/// until the switch, DISPLAY_NAMES.md §10). 0xD1, the Retichat field, is
/// refused (-1): set its entries with lxmf_message_set_retichat_*.
int32_t lxmf_message_add_field(uint64_t msg, uint8_t key, const char *value);
int32_t lxmf_message_add_field_bool(uint64_t msg, uint8_t key, int32_t value);
/// Set an entry of the Retichat field 0xD1 (DISPLAY_NAMES.md §10): the fields
/// get {0xD1: {key: value}}, merged with the entries already there (ascending
/// key order). `key` must be 1..127: key 0 is the display name, which only
/// the router writes. Keys 1-9 are the group entries (1 group id, 2 members,
/// 3 name, 4 action, 5 sender, 6 relay seen, 7 relay for, 8 relay done,
/// 9 member keys); all are strings except 8, a bool, and the wrong setter
/// for a defined key is refused. `value` must be non-NULL UTF-8.
/// Returns 0 on success, -1 on error (lxmf_last_error), changing nothing.
int32_t lxmf_message_set_retichat_string(uint64_t msg, int32_t key, const char *value);
/// As lxmf_message_set_retichat_string, for a bool entry; `value` non-zero
/// is true.
int32_t lxmf_message_set_retichat_bool(uint64_t msg, int32_t key, int32_t value);
/// Make a message a reaction (upstream FIELD_REACTION 0x40,
/// REACTIONS-DESIGN.md): the fields get {0x40: {0x00: bin to, 0x01: bin
/// content}}. `to` is `to_len` bytes: the target's 32-byte LXMF hash or, in a
/// Group, its 16-byte post id. `content` is non-NULL UTF-8, at most 64 bytes;
/// "" removes the sender's reaction.
/// Returns 0 on success, -1 on error (lxmf_last_error), changing nothing.
int32_t lxmf_message_set_reaction(uint64_t msg, const uint8_t *to, uint32_t to_len,
                                  const char *content);
int32_t lxmf_message_add_attachment(uint64_t msg, const char *filename,
                                     const uint8_t *data, uint32_t data_len);
/// Set FIELD_IMAGE (0x06) to [image_type, data], how MeshChat and Sideband send
/// a picture and show it inline. One per message. `image_type` is 1 to 16
/// ASCII letters or digits ("jpg", no "image/"); `data` is not empty.
/// Returns 0 on success, -1 on error (lxmf_last_error), changing nothing.
int32_t lxmf_message_set_image(uint64_t msg, const char *image_type,
                               const uint8_t *data, uint32_t data_len);
/// Clone an existing message as a fresh PROPAGATED message, preserving fields
/// and attachments. Returns 0 on error.
uint64_t lxmf_message_clone_propagated(uint64_t msg);
int32_t lxmf_message_send(uint64_t client, uint64_t msg);
/// Send via the top-level AppLinks::send pipeline (iface-race + 2 s
/// liveness cache; no client/router handle required — uses the global
/// router registered by lxmf_router_create).
int32_t lxmf_message_send_via_app_links(uint64_t msg);
/// Forget the cached liveness winner for `dest_hash` so the next
/// lxmf_message_send_via_app_links re-races interfaces. Call on
/// known network-state changes (WiFi→cellular, etc).
int32_t lxmf_app_links_invalidate_liveness(const uint8_t *dest_hash, uint32_t dest_len);
int32_t lxmf_message_state(uint64_t msg);
float   lxmf_message_progress(uint64_t msg);
int32_t lxmf_message_hash(uint64_t msg, uint8_t *out_buf, uint32_t buf_len);
int32_t lxmf_message_destroy(uint64_t msg);

#pragma mark - LXMF Utility

int32_t lxmf_client_process_outbound(uint64_t client);
void    lxmf_client_persist(uint64_t client);

// ===========================================================================
//  Retichat Utilities — transport, identity, packet, settings
// ===========================================================================

#pragma mark - Identity (standalone)

/// Load identity from raw bytes. Returns handle or 0.
uint64_t retichat_identity_from_bytes(const uint8_t *bytes, uint32_t len);

/// Get identity public key. Writes to out_buf (>= 64 bytes). Returns count or -1.
int32_t retichat_identity_public_key(uint64_t handle, uint8_t *out_buf, uint32_t buf_len);

/// Remember a remote destination hash from its public key.
int32_t retichat_identity_remember_destination(const uint8_t *dest_hash, uint32_t dest_hash_len,
                                               const uint8_t *public_key, uint32_t public_key_len);
int32_t retichat_identity_recall_public_key(const uint8_t *dest_hash, uint32_t dest_hash_len,
                                            uint8_t *out_buf, uint32_t buf_len);
int32_t retichat_identity_remember_lxmf_delivery(const uint8_t *dest_hash, uint32_t dest_hash_len,
                                                 const uint8_t *public_key, uint32_t public_key_len);

/// Sign data with the identity's Ed25519 signing key. Writes 64-byte sig to out_sig. Returns 64 or -1.
int32_t retichat_identity_sign(uint64_t handle, const uint8_t *data, uint32_t data_len, uint8_t *out_sig, uint32_t sig_buf_len);

/// Destroy a standalone identity handle. Do NOT call for identities owned by lxmf_client.
int32_t retichat_identity_destroy(uint64_t handle);

#pragma mark - Transport

int32_t retichat_transport_has_path(const uint8_t *dest_hash, uint32_t len);
int32_t retichat_transport_path_verified_this_session(const uint8_t *dest_hash, uint32_t len);
/// Block until the path is verified in this process (not loaded from disk) or
/// budget_secs pass. Returns 1 when verified, 0 otherwise.
int32_t retichat_transport_wait_for_path_verified(const uint8_t *dest_hash, uint32_t len, double budget_secs);
int32_t retichat_identity_known(const uint8_t *dest_hash, uint32_t len);
int32_t retichat_transport_request_path(const uint8_t *dest_hash, uint32_t len);
int32_t retichat_transport_hops_to(const uint8_t *dest_hash, uint32_t len);
int32_t retichat_transport_path_interface_online(const uint8_t *dest_hash, uint32_t len);
int32_t retichat_transport_drop_path(const uint8_t *dest_hash, uint32_t len);
int32_t retichat_transport_clone_path_and_identity(const uint8_t *source_hash, uint32_t source_len,
                                                   const uint8_t *dest_hash, uint32_t dest_len);
/// Write a consistent copy of the known destinations database to `path`
/// (the NSE's storage). Returns 1 on success, 0 on error (rns_last_error).
int32_t retichat_known_destinations_snapshot(const char *path);
int32_t retichat_transport_save_paths(void);

#pragma mark - Settings

void    retichat_set_drop_announces(int32_t enabled);
/// How many devices the AutoInterface has found on the local network (its peers online).
int32_t retichat_auto_interface_peer_count(void);
void    retichat_watch_announce(const uint8_t *dest_hash, uint32_t len);
void    retichat_unwatch_announce(const uint8_t *dest_hash, uint32_t len);
int32_t retichat_set_keepalive_interval(double secs);

#pragma mark - Raw packet send

int32_t retichat_packet_send_to_hash(const uint8_t *dest_hash, uint32_t dest_hash_len,
                                      const char *app_name,
                                      const char *aspects,
                                      const uint8_t *payload, uint32_t payload_len);

#pragma mark - Link request

/// Blocking — call from a background thread.
/// Returns response bytes (free with lxmf_free_bytes), or NULL.
uint8_t *retichat_link_request(const uint8_t *dest_hash, uint32_t dest_hash_len,
                                const char *app_name,
                                const char *aspects,
                                uint64_t identity_handle,
                                const char *path,
                                const uint8_t *payload, uint32_t payload_len,
                                double timeout_secs,
                                uint32_t *out_len);

/// retichat_link_request, ended ceiling_secs after it starts whatever is still
/// arriving: for the Notification Service Extension's time budget.
uint8_t *retichat_link_request_within(const uint8_t *dest_hash, uint32_t dest_hash_len,
                                       const char *app_name,
                                       const char *aspects,
                                       uint64_t identity_handle,
                                       const char *path,
                                       const uint8_t *payload, uint32_t payload_len,
                                       double timeout_secs,
                                       double ceiling_secs,
                                       uint32_t *out_len);

#pragma mark - RFed delivery fallback

/// Callback fired for inbound RFed channel blobs delivered to the local
/// `rfed.delivery` compatibility destination.
///
/// `blob` uses the server wire format: `channel_hash(16) | inner_blob(*)`.
/// The pointer is only valid for the duration of the callback; copy it before
/// returning.
typedef void (*retichat_rfed_blob_callback_t)(
    void *context,
    const uint8_t *blob, uint32_t blob_len
);

/// Start the legacy inbound `rfed.delivery` compatibility destination.
/// Mixed-version/public RFed nodes still use this when live channel streams
/// are unavailable.
int32_t retichat_rfed_delivery_start(uint64_t identity_handle,
                                      retichat_rfed_blob_callback_t callback,
                                      void *context);

/// Manually announce the local `rfed.delivery` destination.
int32_t retichat_rfed_delivery_announce(void);

/// Stop the legacy inbound `rfed.delivery` compatibility destination.
int32_t retichat_rfed_delivery_stop(void);

#pragma mark - Mesh wake (this device as its own RFed Notify relay)

typedef void (*retichat_notify_wake_callback_t)(
    void *context,
    const uint8_t *payload, uint32_t payload_len
);

/// Host `rfed.notify` under the identity, hand each RFed wake's payload
/// (RFed-spec Notify.md) to `callback` on a background thread, and publish
/// it. Writes the 16-byte relay hash to register with RFed to `out_hash`.
int32_t retichat_notify_relay_start(uint64_t identity_handle,
                                    retichat_notify_wake_callback_t callback,
                                    void *context,
                                    uint8_t *out_hash);

/// Stop hosting `rfed.notify` (a no-op when not started).
int32_t retichat_notify_relay_stop(void);

#pragma mark - Channel Crypto

/// Encrypt `plaintext` for the named channel.
/// Derives the channel keypair deterministically from `name` (e.g. "public.general").
/// Returns heap-allocated ciphertext (free with lxmf_free_bytes), or NULL on error.
uint8_t *retichat_channel_encrypt(const char *name,
                                   const uint8_t *plaintext, uint32_t plaintext_len,
                                   uint32_t *out_len);

/// Decrypt ciphertext for the named channel.
/// Derives the channel keypair deterministically from `name`.
/// Returns heap-allocated plaintext (free with lxmf_free_bytes), or NULL on error.
uint8_t *retichat_channel_decrypt(const char *name,
                                   const uint8_t *ciphertext, uint32_t ciphertext_len,
                                   uint32_t *out_len);

/// Compute a PoW stamp for a channel SEND packet.
/// `payload` = channel_hash(16) | ciphertext (everything before the stamp).
/// `cost` = required leading-zero bits (must match rfed's stamp_cost). Pass 0 for no stamp.
/// Returns heap-allocated 32-byte stamp (free with lxmf_free_bytes), or NULL when cost == 0.
uint8_t *retichat_compute_channel_stamp(const uint8_t *payload, uint32_t payload_len,
                                         uint32_t cost,
                                         uint32_t *out_len);

#pragma mark - Channel LXMF Pack / Unpack
//
// CHANNEL MESSAGES ARE LXMF PACKAGES.  Wire format is identical to what an
// LXMF propagation node stores and delivers:
//     [ channel_hash(16) | EC_encrypted(source_hash || signature || msgpack_payload) ]
//

/// Build an LXMF message addressed to the channel destination and pack it
/// into `lxmf_data` (the bytes RFed routes opaquely).
///
/// `name`                — channel name (e.g. "public.general")
/// `sender_handle`       — local user identity handle
/// `content`             — message body (UTF-8)
/// `title`               — optional title (UTF-8); pass NULL/0 for none
/// `display_name_state`  — Channel Display Name, key 0 of field 0xD1
///                         (DISPLAY_NAMES.md §2.3, §4.2): 0 = none (no 0xD1;
///                         bytes identical to before names existed), 1 = clear
///                         ({0xD1: {0: empty bin}}),
///                         2 = the name in `display_name` (cleaned; a name that
///                         cleans to nothing is an error)
///
/// Returns a heap buffer (free with lxmf_free_bytes), or NULL on error:
///     [0..8]   timestamp_ms_be (u64) — the signed LXMF timestamp, for echo dedup
///     [8..]    lxmf_data: 16-byte channel_hash + EC_encrypted tail (send this)
uint8_t *retichat_channel_lxm_pack(const char *name,
                                    uint64_t sender_handle,
                                    const uint8_t *content, uint32_t content_len,
                                    const uint8_t *title,   uint32_t title_len,
                                    uint8_t display_name_state,
                                    const uint8_t *display_name, uint32_t display_name_len,
                                    uint32_t *out_len);

/// Unpack an LXMF channel message.
/// Input is `lxmf_data` (16-byte channel_hash + EC_encrypted tail).
///
/// A post whose embedded public key does not produce its claimed source hash
/// is rejected (NULL; lxmf_last_error mentions "key binding") and no key is
/// remembered (DISPLAY_NAMES.md §2.3).
///
/// Returns a heap-allocated buffer (free with lxmf_free_bytes) with layout:
///     [0..16]   source_hash
///     [16..24]  timestamp_ms_be (u64)
///     [24]      signature_validated (1=ok, 0=not)
///     [25]      unverified_reason   (0=ok, 1=SOURCE_UNKNOWN, 2=SIGNATURE_INVALID)
///     [26..28]  title_len_be   (u16)
///     [28..32]  content_len_be (u32)
///     [32..32+t]       title bytes
///     [32+t..32+t+c]   content bytes
///     [32+t+c]         name_state (0=absent, 1=clear, 2=name) — the post's
///                      Channel Display Name, reported only when the
///                      signature validated
///     [33+t+c..35+t+c] name_len_be (u16; 0 unless state 2)
///     [35+t+c..]       name bytes (cleaned UTF-8)
uint8_t *retichat_channel_lxm_unpack(const char *name,
                                      const uint8_t *lxmf_data, uint32_t lxmf_data_len,
                                      uint32_t *out_len);

#pragma mark - RNS RNode callback interface (BLE / Serial via native bridge)

/// Radio configuration for an RNode interface.
/// `_set` flags select whether the matching optional value is applied.
typedef struct RnsRNodeRadioConfig {
    uint64_t frequency;
    uint32_t bandwidth;
    uint8_t  txpower;
    uint8_t  sf;
    uint8_t  cr;
    uint8_t  flow_control;       // 0 = off, non-zero = on
    uint8_t  st_alock_set;       // 0 = none, 1 = use st_alock_pct
    float    st_alock_pct;
    uint8_t  lt_alock_set;
    float    lt_alock_pct;
    uint8_t  id_beacon_set;      // 0 = none, 1 = use id_interval_secs + id_callsign
    uint64_t id_interval_secs;
    const uint8_t *id_callsign;  // may be NULL when id_beacon_set == 0
    uint32_t id_callsign_len;
} RnsRNodeRadioConfig;

/// Latest device telemetry snapshot.
typedef struct RnsRNodeStats {
    uint8_t  online;
    uint8_t  detected;
    uint8_t  frequency_set;     uint64_t frequency;
    uint8_t  bandwidth_set;     uint32_t bandwidth;
    uint8_t  txpower_set;       uint8_t  txpower;
    uint8_t  sf_set;            uint8_t  sf;
    uint8_t  cr_set;            uint8_t  cr;
    uint8_t  rssi_set;          int16_t  rssi;
    uint8_t  snr_set;           float    snr;
    uint8_t  q_set;             float    q;
    uint8_t  rx_packets_set;    uint32_t rx_packets;
    uint8_t  tx_packets_set;    uint32_t tx_packets;
    float    airtime_short;
    float    airtime_long;
    float    channel_load_short;
    float    channel_load_long;
    uint8_t  battery_state;
    uint8_t  battery_percent;
    uint8_t  temperature_set;   int8_t   temperature;
    uint8_t  firmware_maj;
    uint8_t  firmware_min;
} RnsRNodeStats;

/// TX callback signature: invoked from Rust when KISS-framed bytes are ready
/// to be written to the radio. The bridge is responsible for any link-MTU
/// chunking (e.g. 20-byte BLE writes). Return non-zero on success.
typedef int32_t (*RnsRNodeSendFn)(void *user_data, const uint8_t *data, uint32_t len);

/// Register an RNode callback interface. Spawns the read loop and runs the
/// DETECT/init handshake (~3s while bytes are fed in).
/// Returns a handle (>0) or 0 on error (check rns_last_error).
uint64_t rns_rnode_iface_register(const char *name,
                                  RnsRNodeSendFn send_fn,
                                  void *user_data,
                                  const RnsRNodeRadioConfig *cfg);

/// Build the RNode interface and spawn its read loop, but do NOT run the
/// DETECT/init handshake. Lets the bridge obtain the handle (and start
/// feeding RX bytes via rns_rnode_iface_feed) BEFORE blocking inside the
/// handshake. Call rns_rnode_iface_configure next.
/// Returns a handle (>0) or 0 on error (check rns_last_error).
uint64_t rns_rnode_iface_create(const char *name,
                                RnsRNodeSendFn send_fn,
                                void *user_data,
                                const RnsRNodeRadioConfig *cfg);

/// Run the DETECT/init handshake on a previously-created RNode handle and
/// wire it into the Transport. Blocks for ~2-4 seconds while DETECT/setup
/// bytes are exchanged with the device. Returns 0 on success, -1 on error.
int32_t  rns_rnode_iface_configure(uint64_t handle);

/// Push RX bytes (received from the radio) into the read loop. Returns 0 on
/// success, -1 on error.
int32_t  rns_rnode_iface_feed(uint64_t handle, const uint8_t *data, uint32_t len);

/// Fetch the latest device telemetry into `out`. Returns 0 on success, -1 on error.
int32_t  rns_rnode_iface_get_stats(uint64_t handle, RnsRNodeStats *out);

/// Send the configured ID-beacon callsign immediately. Returns 0 on success, -1 on error.
int32_t  rns_rnode_iface_id_beacon_now(uint64_t handle);

/// Deregister and tear down the Transport binding. The bridge must stop
/// calling rns_rnode_iface_feed before invoking this. Returns 0 on success, -1 on error.
int32_t  rns_rnode_iface_deregister(uint64_t handle);

#pragma mark - RTNode over Bluetooth (Prns native protocol, central only)
//
// Reticulum-rust interfaces/prns_ble (cffi.rs). The app is the radio: it
// scans when asked, reports each advertisement of the Prns service, connects
// when handed a link, discovers the service and subscribes to both
// characteristics, performs the writes it is asked for, and reports every
// event. Rust decides what to dial and does the protocol. Every function
// returns 0 on success or -1 with the reason in rns_last_error(), except
// rns_prns_ble_sighted.

/// Start (on != 0) or stop scanning for the Prns service.
typedef void (*RnsPrnsBleScanFn)(void *user_data, int32_t on);
/// Write len bytes to characteristic 0 (control) or 1 (data), with response,
/// then report the result with rns_prns_ble_link_write_done.
typedef void (*RnsPrnsBleWriteFn)(void *user_data, uint64_t link, uint8_t characteristic,
                                  const uint8_t *data, uint32_t len);
/// Cancel the connection or connection attempt. No link_closed needed after.
typedef void (*RnsPrnsBleDisconnectFn)(void *user_data, uint64_t link);
/// Link state: 0 handshaking, 1 settled, 2 closed, 3 dialling. peer_identity
/// (16 bytes) and interface_name may be NULL; valid only during the call.
typedef void (*RnsPrnsBleStateFn)(void *user_data, uint64_t link, int32_t state,
                                  const uint8_t *peer_identity, const char *interface_name);

/// Start once the stack runs and the delivery destination is published; then
/// start scanning. endpoint: stack 1 (CoreBluetooth), host 1 iOS / 2 iPadOS /
/// 0 macOS. storage_dir keeps the Bluetooth identity; identity_out gets it
/// (16 bytes, or NULL). user_data must stay valid until rns_prns_ble_stop returns.
int32_t  rns_prns_ble_start(const char *storage_dir, uint8_t endpoint_stack, uint8_t endpoint_host,
                            RnsPrnsBleScanFn scan_fn, RnsPrnsBleWriteFn write_fn,
                            RnsPrnsBleDisconnectFn disconnect_fn, RnsPrnsBleStateFn state_fn,
                            void *user_data, uint8_t *identity_out);
/// Close every link and remove the RTNodes' interfaces. Blocks briefly: call
/// off the main thread, before the stack shuts down, never from a callback.
int32_t  rns_prns_ble_stop(void);
/// An advertisement of the Prns service. address: the peripheral identifier's
/// UUID string; manufacturer_data: kCBAdvDataManufacturerData whole. Returns
/// the link to dial it on, or 0 (not an RTNode, linked, busy, or paused).
uint64_t rns_prns_ble_sighted(const char *address, const uint8_t *manufacturer_data, uint32_t len);
/// Connected, service discovered, both characteristics subscribed.
/// max_write_len: maximumWriteValueLength(for: .withoutResponse).
int32_t  rns_prns_ble_link_ready(uint64_t link, uint32_t max_write_len);
/// A notification from characteristic 0 (control) or 1 (data).
int32_t  rns_prns_ble_link_received(uint64_t link, uint8_t characteristic,
                                    const uint8_t *data, uint32_t len);
/// The write asked for completed (ok != 0) or failed.
int32_t  rns_prns_ble_link_write_done(uint64_t link, int32_t ok);
/// The connection or attempt is gone (disconnect, connect failure, or a
/// failure setting the link up).
int32_t  rns_prns_ble_link_closed(uint64_t link);

#pragma mark - Distro
//
// RFed's distro feature: one LXMF address shared by all of a person's devices.
// Messages sent to it are fanned out by RFed to every registered device.
//
// The payload construction and blob unwrapping live in lxmf_rust::distro,
// shared with the Android bridge — these are wire formats, and a second copy
// per platform is how two implementations quietly stop talking to each other.
//
// All buffer-returning functions here allocate; free with rns_free_bytes.

/// msgpack payload for /rfed/distro/register and /rfed/distro/unregister:
///   [ bin(64) device_pubkey, bin(64) distro_pubkey, bin(64) sig(device_pubkey) ]
/// The signature is made with the DISTRO key: it is what proves the caller may
/// enrol a device under this distro.
/// Returns heap bytes (free with rns_free_bytes), or NULL on error.
uint8_t *retichat_distro_register_payload(uint64_t device_handle,
                                          uint64_t distro_handle,
                                          uint32_t *out_len);

/// Seal a packed message for the distro sync proof (RFed SPEC §17.13), once,
/// when the outbox owes it: encrypt it to the distro (distro_handle must hold
/// D's private key) and sign the sealed bytes with D's key. `packed` is what
/// retichat_message_pack returned, from D to D. Returns heap bytes
/// sig(64) | sealed, where sealed = D_hash | D.encrypt(packed[16..]) and sig is
/// D's Ed25519 over "rfed.distro.sync" | 0x01 | D_hash | SHA-256(sealed); the
/// outbox stores both with the entry. NULL (rns_last_error) when D has no
/// private key, packed is not addressed to D, or the encryption or signature
/// fails: the entry is then owed without them and built the legacy way.
uint8_t *retichat_distro_seal(uint64_t distro_handle,
                              const uint8_t *packed, uint32_t packed_len,
                              uint32_t *out_len);

/// msgpack payload for /rfed/distro/list:
///   [ bin(16) distro_identity_hash, bin(64) distro_pubkey, bin(64) sig(hash) ]
uint8_t *retichat_distro_list_payload(uint64_t distro_handle, uint32_t *out_len);

/// msgpack payload for /rfed/distro/announce:
///   [ bin value, bin(64) distro_pubkey, bin(64) sig(value) ]
/// where value = flags(1) || announce_data, bit 0 signalling a ratchet.
///
/// RFed only ever learns the distro PUBLIC key, so it cannot sign an announce
/// for the distro address itself. Without this the address resolves nowhere and
/// senders cannot reach it.
///
/// `announce_name` is the raw UTF-8 Announce Display Name (DISPLAY_NAMES.md
/// §2.2), NULL/0 for none: the announce app_data is [name | nil, nil, [0xD0]],
/// the name cleaned with the announce rules. (This argument used to be caller
/// app_data; NULL/0 still means "no name".)
uint8_t *retichat_distro_announce_payload(uint64_t distro_handle,
                                          const uint8_t *announce_name,
                                          uint32_t announce_name_len,
                                          uint32_t *out_len);

/// The distro's lxmf.delivery hash — the address senders actually use.
/// NOT the identity hash, which is a different value and routes nowhere.
/// Writes 16 bytes; returns 16 on success, -1 on error.
int32_t retichat_distro_delivery_hash(uint64_t distro_handle,
                                      uint8_t *out_buf,
                                      uint32_t buf_len);

/// Decrypt a distro blob (from rfed.delivery or /rfed/pull) and return the
/// message as JSON for JSONDecoder:
///   { source_hash, timestamp, title, content,
///     is_delivery_notification, ticket, distro_transfer_key, sent_to, sent_by,
///     display_name_state, display_name, signature_validated, unverified_reason }
/// display_name_state: 0 absent, 1 clear, 2 name (display_name null unless 2).
/// signature_validated + unverified_reason (0 ok, 1 source unknown, 2 invalid)
/// decide whether to accept the name (DISPLAY_NAMES.md §5.2).
///
/// Also (RFed SPEC §17.14, GROUPS-DISTRO-DESIGN.md §7): fields (base64 or null),
/// hash (64 hex, the LXMF message hash), has_group_id (bool), group_id,
/// group_action, group_name (string or null), group_sync (null, or
///   { by, problem, op, group_id, at_ms, name, members, keys, creator, text, left }),
/// sender_key (128 hex or null) and packed (base64 or null). The bridge's group
/// receipt runs on the rebuilt message, so signature_validated/unverified_reason
/// are its verdict: an accept or leave from a source whose key is not held is
/// decided under the key it carries.
/// hash is LXMF.py's: full_hash(dest | src | payload) over the payload bytes as
/// received (packed again only to drop a stamp). For a payload not in rmpv's form
/// (the web's G writes at_ms as int 64, 0xd3) it differs from what unpacking the
/// packed bytes again (retichat_group_unpack_packed, the router) computes, so key a
/// group message, a G and an owed entry by this hash or the packer's, never by
/// unpacking stored packed bytes again.
///
/// A ZERO-LENGTH result is not an error: it means the blob is addressed to a
/// different distro, which a node may legitimately hand over.
///
/// Deduplicate on (source_hash, timestamp). The same message arrives more than
/// once — live fan-out, deferred PULL, and a re-fan whenever a node re-ingests
/// it — and the framings differ, so the raw bytes are not a usable key.
uint8_t *retichat_distro_unwrap(uint64_t distro_handle,
                                const uint8_t *blob,
                                uint32_t blob_len,
                                uint32_t *out_len);

/// Generate a fresh distro private key (64 bytes: X25519_priv || Ed25519_priv).
/// Use this rather than 64 random bytes of your own: the halves are not
/// interchangeable and a subtly wrong key fails later, at decrypt time.
/// Returns heap bytes (free with rns_free_bytes), or NULL on error.
uint8_t *retichat_distro_generate(uint32_t *out_len);

#pragma mark - Distro: sending identity and flags

/// RFed SPEC §17.10.
/// Returns 1 if dest_hash's last lxmf.delivery announce carried SF_RFED_DISTRO (0xD0).
/// Returns 0 otherwise, including when the destination is unknown or dest_len != 16.
uint8_t  retichat_peer_is_distro(const uint8_t *dest_hash, uint32_t dest_len);

/// Like lxmf_message_new, but the caller chooses the source address and the signing identity.
/// method takes the raw LXMF value: 0x01 opportunistic, 0x02 direct, 0x03 propagated.
/// Returns a handle that every lxmf_message_* function accepts (add_field, send_via_app_links,
/// hash, clone_propagated, destroy), or 0 on error. On error, read rns_last_error.
uint64_t retichat_message_create(const uint8_t *dest_hash, uint32_t dest_len,
                                 const uint8_t *src_hash,  uint32_t src_len,
                                 const char *content, const char *title,
                                 uint8_t method, uint64_t source_identity_handle);

#pragma mark - What a device owes its distro (RFed SPEC §17.12, §17.11)
//
// The Swift outbox (Retichat/Services/DistroOutbox.swift) keeps what is owed
// and decides when to upload. These are what it cannot make itself. Nothing
// here sends on a timer or sends again; the same functions, one for one, as
// Retichat-android's JNI crate (rust/retichat-jni/src/distro_outbox.rs).
// All buffer-returning functions here allocate; free with rns_free_bytes.

/// Write the membership message C's fields on an outbound message made by
/// retichat_message_create: 0x0C an empty bin, 0xFB "rfed.distro.channel",
/// 0xFC the native array [op, name, at_ms], 0xFD the sending device's own
/// address. Returns 0, or -1 (rns_last_error) with the message unchanged when
/// op is not "join" or "leave", name is empty, at_ms is not 0..2^53-1 or
/// device_hex is not 32 hex characters.
int32_t retichat_message_set_distro_channel_sync(uint64_t msg,
                                                 const char *op,
                                                 const char *name,
                                                 int64_t at_ms,
                                                 const char *device_hex);

/// Write the group sync G's fields on an outbound message from D to D made by
/// retichat_message_create (RFed SPEC §17.14): 0x0C an empty bin, 0xFB
/// "rfed.distro.group", 0xFC the native array of the op, 0xFD the sending
/// device's own address. sync_json is the unwrap's group_sync object without
/// by and problem: {"op", "group_id", "at_ms", "name", "members", "keys",
/// "creator", "text", "left"}, absent or null where the op has none. d_hex is
/// D's lxmf.delivery address (32 hex). Returns 0, or -1 (rns_last_error) with
/// the message unchanged when the JSON does not parse, what it describes would
/// fail a receiver's form check (members must name D, creator be listed and not
/// D, at_ms 0..2^53-1, left at most 32 ids of 32 hex), d_hex or device_hex is
/// not 32 hex characters, or the message is not from D to D, has a title or
/// content, a group field (0xD1, 0xA0-0xA8) or an attachment.
int32_t retichat_message_set_distro_group_sync(uint64_t msg,
                                               const char *sync_json,
                                               const char *d_hex,
                                               const char *device_hex);

/// Pack and sign an outbound message once and return its LXMF bytes
/// (dest | src | signature | payload); lxmf_message_hash is then its hash. A
/// message already packed returns the bytes it was packed to: nothing is ever
/// packed again, so every upload of it is one message. Heap bytes (free with
/// rns_free_bytes), or NULL (rns_last_error).
uint8_t *retichat_message_pack(uint64_t msg, uint32_t *out_len);

/// The propagation upload of a packed message for the node `node` (16 bytes):
/// encrypted to distro_public_key (64 bytes) and to no other key, stamped for
/// the node's cost (read from its announce; unknown is an error, and the node's
/// path is requested). BLOCKS while the stamp is mined: never on the main
/// thread. Heap bytes, or NULL (rns_last_error) with nothing sent.
uint8_t *retichat_propagation_build_upload(const uint8_t *distro_public_key, uint32_t key_len,
                                           const uint8_t *packed, uint32_t packed_len,
                                           const uint8_t *node, uint32_t node_len,
                                           uint32_t *out_len);

/// The propagation upload of an entry sealed when it was owed
/// (retichat_distro_seal) for the node `node` (16 bytes): `sealed` exactly as
/// stored, never encrypted again, stamped anew for the node's cost (read from
/// its announce; unknown is an error, and the node's path is requested), the
/// timebase now. With with_claim non-zero it carries the distro sync proof
/// [id, distro_public_key, sig], so RFed delivers it without waking the
/// distro's devices: set it only when the node is the configured RFed's own
/// lxmf.propagation (any other node gets LXMF's two-element upload). A stored
/// proof that does not hold is not sent (the upload goes without it, logged as
/// an error). BLOCKS while the stamp is mined: never on the main thread. Heap
/// bytes, or NULL (rns_last_error) with nothing sent.
uint8_t *retichat_propagation_build_sealed_upload(const uint8_t *distro_public_key, uint32_t key_len,
                                                  const uint8_t *sealed, uint32_t sealed_len,
                                                  const uint8_t *sig, uint32_t sig_len,
                                                  int32_t with_claim,
                                                  const uint8_t *node, uint32_t node_len,
                                                  uint32_t *out_len);

/// The outbound link AppLinks holds for the propagation node, as it is now:
/// [state u8 | link id], state being the link's own (0 pending, 1 handshake,
/// 2 ACTIVE, 3 STALE, 4 closed). Heap bytes, or NULL when none is held. A read
/// of the registry, never a wait.
uint8_t *retichat_propagation_link(const uint8_t *node, uint32_t node_len, uint32_t *out_len);

/// Told about an upload on the held propagation link: 1 the node proved it (or
/// the Resource completed), 2 it was lost (the packet receipt timed out, or the
/// Resource failed), 3 it never left the device (a Resource whose first
/// advertisement no interface could carry: cancelled, the link kept, no
/// teardown; told instead of 1 or 2). Each at most once, from a stack thread;
/// never blocks. A proof can follow a loss.
typedef void (*retichat_upload_event_t)(void *context, int32_t event);

/// Called exactly once when the library is done with an upload's context.
typedef void (*retichat_upload_release_t)(void *context);

/// Hand an upload (retichat_propagation_build_upload or
/// retichat_propagation_build_sealed_upload) to the ACTIVE link held for the
/// propagation node: one packet, or a Resource over the link MDU. Returns heap
/// bytes [how u8 | link id] (how 1 a packet, 2 a Resource; the link id the
/// upload went on), or NULL (rns_last_error) when it did not leave (no active
/// link, or no interface could carry the packet): then event is never called.
/// On a loss the link the upload went on is torn down before event(context, 2).
/// A Resource that never left is event(context, 3), with no teardown. Take
/// retichat_interface_up_mark() just before this call and, once an upload that
/// never left is recorded as owed, ask retichat_interface_came_up_since(mark).
/// A Resource's progress feeds the §1 silence watch, which only logs. Nothing
/// here times or resends anything: the stack's own receipt timeout is the
/// clock. `context` is the library's from this call on, whether or not the
/// upload leaves; release(context) is called once when the library is done
/// with it.
uint8_t *retichat_propagation_upload(const uint8_t *node, uint32_t node_len,
                                     const uint8_t *upload, uint32_t upload_len,
                                     retichat_upload_event_t event,
                                     retichat_upload_release_t release,
                                     void *context,
                                     uint32_t *out_len);

/// One app-link status change with the link it is about. status: 0 none, 1 path
/// requested, 2 establishing, 3 ACTIVE, 4 disconnected, 5 recovered (an event,
/// never a state: a STALE link heard from its peer again and is ACTIVE once
/// more, told once per recovery and only for the link AppLinks still holds).
/// link_id is the link's id for establishing, ACTIVE (a new link's establishment
/// is its ACTIVE) and recovered, and NULL, 0 otherwise. The pointers are valid
/// only during the call. Runs on a stack thread; never blocks.
typedef void (*retichat_link_event_t)(void *context,
                                      const uint8_t *dest, uint32_t dest_len,
                                      uint8_t status,
                                      const uint8_t *link_id, uint32_t link_id_len);

/// Register a second app-link status callback that also says which link an
/// event is about. lxmf_app_link_register_status_callback is left as it is. The
/// stack's shutdown drops every callback: register again after each start.
/// Returns 0, or -1 (rns_last_error).
int32_t retichat_propagation_link_events_register(retichat_link_event_t callback, void *context);

/// One Reticulum interface came online: the stack's own up-edge
/// (Transport::set_interface_online), not the system's "the network is
/// available". `name` is the interface's name; valid only during the call. Runs
/// on a thread of its own; never blocks.
typedef void (*retichat_interface_up_t)(void *context, const uint8_t *name, uint32_t name_len);

/// Tell the host each time an interface comes online (James, 2026-10-06: an owed
/// distro upload that never left the device goes then). One host callback at a
/// time: a second register replaces the first. The stack's listener is added
/// once for the process and survives a restart of the stack, so call
/// retichat_interface_up_clear when the stack stops. Returns 0, or -1
/// (rns_last_error) when callback is NULL.
int32_t retichat_interface_up_register(retichat_interface_up_t callback, void *context);

/// Stop telling the host (the stack is stopping).
void retichat_interface_up_clear(void);

/// AppLinks' UpEdgeMark::now(): the number of Reticulum interface up-edges so
/// far. Taken just before each retichat_propagation_upload.
uint64_t retichat_interface_up_mark(void);

/// AppLinks' UpEdgeMark::came_up_since(): 1 when an interface has come up since
/// `mark`, else 0. Asked only once an upload that never left is recorded as
/// owed; 1 means the up-edge it waits for came meanwhile, and it goes at once.
int32_t retichat_interface_came_up_since(uint64_t mark);

#pragma mark - Offline use of a distro address (RFed SPEC §17.15, 2026-11-17)

/// A copy that came to this device's offline address of the distro `distro`
/// (its lxmf.delivery), its stamp already checked against the RFed node's
/// cost: open it, keep it, and return the answer's bits (1 the device holds the
/// message afterwards, newly or already; 2 the device is back). The packet's
/// proof, or the request's answer, waits for it. Pointers valid only during
/// the call; runs on a stack thread.
typedef int32_t (*retichat_direct_take_t)(void *context,
                                          const uint8_t *distro, uint32_t distro_len,
                                          const uint8_t *sealed, uint32_t sealed_len,
                                          const uint8_t *stamp, uint32_t stamp_len);

/// An offline address of `distro` announced or answered for: its random part
/// (NUL-terminated) and whether it says the device is back. Must not block.
typedef void (*retichat_direct_offline_t)(void *context,
                                          const uint8_t *distro, uint32_t distro_len,
                                          const char *random, int32_t back);

/// `distro`'s lookup address answered for: the random parts it names,
/// newline-separated (empty once that device is back). Must not block.
typedef void (*retichat_direct_lookup_t)(void *context,
                                         const uint8_t *distro, uint32_t distro_len,
                                         const char *randoms);

/// Tell the host what comes to the offline address and every offline address
/// and lookup answer heard. One registration at a time. 0, or -1 (rns_last_error).
int32_t retichat_distro_direct_register(retichat_direct_take_t take,
                                        retichat_direct_offline_t offline,
                                        retichat_direct_lookup_t lookup,
                                        void *context);

/// Tell no one (the stack is stopping): a copy that comes meanwhile is refused.
void retichat_distro_direct_unregister(void);

/// Hold the distro's offline address rfed.distro.direct.<random> (ratchets at
/// ratchets_path) and its lookup address until the app restarts; a copy's
/// stamp is checked against `node`'s cost (the RFed node's own
/// lxmf.propagation, 16 bytes). Their app_data is [random, back] and `lookup`
/// (newline-separated random parts). Held already: node and app_data set
/// again. The offline address's hash (heap bytes), or NULL (rns_last_error).
uint8_t *retichat_distro_direct_hold(uint64_t distro_handle, const char *random, const char *ratchets_path,
                                     const uint8_t *node, uint32_t node_len,
                                     int32_t back, const char *lookup, uint32_t *out_len);

/// The held offline address's app_data becomes [random, back] and its lookup's
/// `lookup` (newline-separated). 0, or -1 (rns_last_error).
int32_t retichat_distro_direct_set_app_data(const uint8_t *offline, uint32_t offline_len,
                                            int32_t back, const char *lookup);

/// Announce the held offline address on each interface in `interfaces`
/// (newline-separated) that is up. How many went, or -1 (rns_last_error).
int32_t retichat_distro_direct_announce(const uint8_t *offline, uint32_t offline_len, const char *interfaces);

/// The §17.13 Distro Sync proof of `sealed`, a message to the distro received
/// direct: D's 64-byte signature. Heap bytes, or NULL (rns_last_error).
uint8_t *retichat_distro_direct_sign(uint64_t distro_handle, const uint8_t *sealed, uint32_t sealed_len,
                                     uint32_t *out_len);

/// One upload of a message received direct for the node `node`: `sealed` and
/// the sender's `stamp` unchanged while it meets the node's cost, a new stamp
/// when the cost has risen above it, the claim only when with_claim is
/// non-zero. BLOCKS while a stamp is mined. Heap bytes, or NULL (rns_last_error).
uint8_t *retichat_propagation_build_direct_upload(const uint8_t *distro_public_key, uint32_t key_len,
                                                  const uint8_t *sealed, uint32_t sealed_len,
                                                  const uint8_t *stamp, uint32_t stamp_len,
                                                  const uint8_t *sig, uint32_t sig_len,
                                                  int32_t with_claim,
                                                  const uint8_t *node, uint32_t node_len,
                                                  uint32_t *out_len);

/// A sender's copy of the outbound message `handle` (a message to a distro the
/// router has taken through propagation): msgpack [bin sealed, bin stamp], the
/// sealed message and stamp RFed gets; the stamp is made at `node`'s cost when
/// the router has not made it yet. BLOCKS while a stamp is mined. Heap bytes,
/// or NULL (rns_last_error).
uint8_t *retichat_distro_direct_copy(uint64_t handle, const uint8_t *node, uint32_t node_len, uint32_t *out_len);

/// How one send to an offline address ended, told once on a stack thread: 1
/// held, 2 back, 0 failed.
typedef void (*retichat_direct_outcome_t)(void *context, int32_t bits);

/// Send `copy` to the offline address `random` of `distro` (16 bytes): one
/// packet when it fits, otherwise one /distro/direct request. `context` is owned
/// by the library from this call on: release(context) is called exactly once,
/// after the outcome or at once when nothing went. 1 it went, 0 no path is
/// known (nothing went), -1 (rns_last_error).
int32_t retichat_distro_direct_send(const uint8_t *distro, uint32_t distro_len, const char *random,
                                    const uint8_t *copy, uint32_t copy_len,
                                    retichat_direct_outcome_t outcome, retichat_upload_release_t release,
                                    void *context);

/// Path requests over each interface in `interfaces` (newline-separated) for
/// each offline address of `distro` named in `randoms` (newline-separated) and,
/// with with_lookup non-zero, its lookup address. How many went, or -1.
int32_t retichat_distro_direct_ask(const uint8_t *distro, uint32_t distro_len, const char *randoms,
                                   int32_t with_lookup, const char *interfaces);

/// Watch for the announces of `distro`'s lookup address and of each of its
/// offline addresses named in `randoms` (newline-separated): they pass the
/// app's drop of announces. How many addresses are watched, or -1 (the
/// distro's identity is not known yet).
int32_t retichat_distro_direct_watch(const uint8_t *distro, uint32_t distro_len, const char *randoms);

/// The names of the Reticulum interfaces online now, newline-separated UTF-8
/// (heap bytes; empty for none).
uint8_t *retichat_online_interfaces(uint32_t *out_len);

/// A Reticulum interface came up or went down (Transport's own edge). Runs on
/// a thread of its own; must not block.
typedef void (*retichat_interface_edge_t)(void *context);

/// Tell the host at every interface up- and down-edge. One host callback at a
/// time. 0, or -1 (rns_last_error) when callback is NULL.
int32_t retichat_interface_edges_register(retichat_interface_edge_t callback, void *context);

/// Stop telling the host (the stack is stopping).
void retichat_interface_edges_clear(void);

#pragma mark - Member statuses and keys (RFed-spec Group.md, 2026-10-06)

/// The delivery callback with what the group follow-up needs of an accept or a
/// leave (lxmf_delivery_callback_t's arguments, and two more). An accept or leave
/// carries its sender's own key: `sender_key` is that key (64 bytes) when it binds
/// to the message's source, and a source the router held no key for is checked
/// under it, so `unverified_reason` is 0 or 2 for it, never 1 for want of a key.
/// `packed` is the whole message as received (destination | source | signature |
/// payload) for an accept or leave of at most 2144 bytes. Both are NULL, 0 for every
/// other message. `transient_id` is a propagated message's transient id (32 bytes),
/// which an RFed wake names the message by (RFed-spec Notify.md); NULL, 0 for a
/// message that came directly. Nothing is remembered by the library. Pointers are
/// valid only during the call; it runs on a background thread.
typedef void (*retichat_group_delivery_callback_t)(void *context,
    const uint8_t *hash, uint32_t hash_len,
    const uint8_t *src_hash, uint32_t src_len,
    const uint8_t *dest_hash, uint32_t dest_len,
    const char *title,
    const char *content,
    double timestamp,
    int32_t signature_valid,
    int32_t unverified_reason,
    const uint8_t *fields_raw, uint32_t fields_len,
    const uint8_t *sender_key, uint32_t sender_key_len,
    const uint8_t *packed, uint32_t packed_len,
    const uint8_t *transient_id, uint32_t transient_id_len);

/// Register the client's delivery callback with the group receipt; it replaces
/// lxmf_client_set_delivery_callback's. Returns 0, or -1 (rns_last_error).
int32_t retichat_client_set_delivery_callback_receipt(uint64_t client,
                                                      retichat_group_delivery_callback_t callback,
                                                      void *context);

/// An element of a `status`, or an entry held for its sender's key (a member's own
/// packed accept or leave, 97..=2144 bytes), unpacked and checked as if it had
/// arrived directly. Returns heap bytes (free with rns_free_bytes), laid out as
/// Swift's UnpackedGroupMessage.parse reads them, or NULL (rns_last_error).
uint8_t *retichat_group_unpack_packed(const uint8_t *packed, uint32_t packed_len, uint32_t *out_len);

/// Write key 10 (GROUP_STATUSES) on an outbound message: a native array of bin in
/// the Retichat field, in both forms. `elements` is `count u32 | (length u32 |
/// bytes) * count`, big endian; an empty list is a valid answer. Returns 0, or -1
/// (rns_last_error) with the message unchanged.
int32_t retichat_message_set_retichat_statuses(uint64_t msg, const uint8_t *elements, uint32_t elements_len);

#endif /* CRetichatFFI_h */
