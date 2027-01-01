#ifndef BIFROST_PLUGIN_H
#define BIFROST_PLUGIN_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Plugins run in-process, so a crash takes the proxy down. Callbacks run on several workers at once; never block.
   From your own threads use log, counts, names, player_info, player_account and queued actions. Query network_stats, gameplay and entities on the player's worker.
   Stop your threads before shutdown returns. Anything passed in is only valid until the callback returns.
   The full contract is in docs/plugin-abi.md. */

#define BIFROST_ABI_VERSION 1u
#define BIFROST_API_REVISION 11u
#define BIFROST_NO_BACKEND UINT32_MAX
#define BIFROST_NO_WORKER UINT32_MAX

#if defined(_WIN32)
#define BIFROST_EXPORT __declspec(dllexport)
#else
#define BIFROST_EXPORT __attribute__((visibility("default")))
#endif

/* An exception escaping into Bifrost terminates the proxy instead of unwinding through it */
#if defined(__cplusplus) && __cplusplus >= 201703L
#define BIFROST_NOEXCEPT noexcept
#else
#define BIFROST_NOEXCEPT
#endif

typedef int32_t bifrost_status;
enum {
    BIFROST_STATUS_OK = 0,
    BIFROST_STATUS_FAILED = -1,
    BIFROST_STATUS_INCOMPATIBLE = -2,
    BIFROST_STATUS_STALE_HANDLE = -3,
    BIFROST_STATUS_INVALID_ARGUMENT = -4,
    BIFROST_STATUS_UNSUPPORTED = -5,
    BIFROST_STATUS_TOO_LATE = -6,
    BIFROST_STATUS_BUSY = -7,
    BIFROST_STATUS_WRONG_THREAD = -8,
    BIFROST_STATUS_CANCELED = -9,
    BIFROST_STATUS_NOT_FOUND = -10,
};

/* Only valid until the call returns */
typedef struct bifrost_str {
    const uint8_t *ptr;
    size_t len;
} bifrost_str;

typedef struct bifrost_player {
    uint64_t id;
} bifrost_player;

typedef uint32_t bifrost_connection_state;
enum { BIFROST_CONNECTION_CONNECTED, BIFROST_CONNECTION_CLOSING, BIFROST_CONNECTION_DISCONNECTED };
typedef uint32_t bifrost_authentication_state;
enum { BIFROST_AUTHENTICATION_PENDING, BIFROST_AUTHENTICATION_AUTHENTICATED, BIFROST_AUTHENTICATION_DISABLED, BIFROST_AUTHENTICATION_UNAVAILABLE, BIFROST_AUTHENTICATION_REJECTED };
typedef uint32_t bifrost_session_mode;
enum { BIFROST_MODE_PASSTHROUGH, BIFROST_MODE_MANAGED };
typedef uint32_t bifrost_connection_phase;
enum { BIFROST_CONNECTION_PHASE_UNKNOWN, BIFROST_CONNECTION_PHASE_SETTINGS, BIFROST_CONNECTION_PHASE_LOGIN, BIFROST_CONNECTION_PHASE_HANDSHAKE, BIFROST_CONNECTION_PHASE_RESOURCE_PACKS, BIFROST_CONNECTION_PHASE_JOINING, BIFROST_CONNECTION_PHASE_IN_GAME, BIFROST_CONNECTION_PHASE_CLOSING, BIFROST_CONNECTION_PHASE_DISCONNECTED };
typedef uint32_t bifrost_transfer_state;
enum { BIFROST_TRANSFER_STATE_NONE, BIFROST_TRANSFER_STATE_REQUESTED, BIFROST_TRANSFER_STATE_DIALING, BIFROST_TRANSFER_STATE_LOGGING_IN, BIFROST_TRANSFER_STATE_JOINING, BIFROST_TRANSFER_STATE_PREPARING_CLIENT, BIFROST_TRANSFER_STATE_SYNCING_CLIENT, BIFROST_TRANSFER_STATE_CLOSING_SOURCE };

typedef struct bifrost_player_state {
    uint32_t backend;
    bifrost_connection_state connection;
    bifrost_authentication_state authentication;
    bifrost_session_mode mode;
    bifrost_connection_phase phase;
    bifrost_transfer_state transfer;
} bifrost_player_state;

typedef struct bifrost_player_info {
    uint32_t struct_size;
    uint32_t worker;
    bifrost_player_state state;
    uint64_t connection_duration_ms;
    uint32_t name_len;
    uint32_t xuid_len;
    uint32_t uuid_len;
    uint32_t online;
    uint8_t name[64];
    uint8_t xuid[32];
    uint8_t uuid[36];
} bifrost_player_info;

#define BIFROST_ACCOUNT_PLAYFAB_CREATED (UINT32_C(1) << 0)

/* Revision 9. What the verified login says about the account; a field whose bit in available is clear is unknown, not zero */
typedef struct bifrost_player_account {
    uint32_t struct_size;
    uint32_t available;
    int64_t playfab_created_s;
} bifrost_player_account;

typedef uint32_t bifrost_protection_level;
enum { BIFROST_PROTECTION_NORMAL, BIFROST_PROTECTION_ELEVATED, BIFROST_PROTECTION_SEVERE };
typedef uint32_t bifrost_protection_mode;
enum { BIFROST_PROTECTION_MODE_OFF, BIFROST_PROTECTION_MODE_MONITOR, BIFROST_PROTECTION_MODE_ENFORCE };
typedef uint32_t bifrost_protection_cause;
enum { BIFROST_PROTECTION_CAUSE_NONE, BIFROST_PROTECTION_CAUSE_PENDING, BIFROST_PROTECTION_CAUSE_WORKERS, BIFROST_PROTECTION_CAUSE_QUEUES, BIFROST_PROTECTION_CAUSE_FAILURES, BIFROST_PROTECTION_CAUSE_SIGNALING };

/* Revision 10. Bifrost's admission and attack state; counters run from startup */
typedef struct bifrost_security_stats {
    uint32_t struct_size;
    bifrost_protection_level level;
    bifrost_protection_mode mode;
    bifrost_protection_cause cause;
    uint32_t players, pending_logins, max_pending_logins;
    uint32_t tracked_addresses, blocked_addresses, trusted_addresses;
    uint64_t admitted, refused, refused_blocked, refused_overloaded, refused_pending, would_refuse;
    uint64_t logins_passed, logins_verified, incomplete_logins, failed_logins, blocks, displaced_sessions;
} bifrost_security_stats;

typedef struct bifrost_login_hints {
    uint32_t device_len, client_len, self_len, address_len;
    uint8_t device[200], client[32], self_signed[200], address[48];
} bifrost_login_hints;

#define BIFROST_NETWORK_RTT (UINT64_C(1) << 0)
#define BIFROST_NETWORK_RELIABILITY (UINT64_C(1) << 1)
#define BIFROST_NETWORK_QUEUES (UINT64_C(1) << 2)
#define BIFROST_NETWORK_LOSS_ESTIMATE (UINT64_C(1) << 3)
#define BIFROST_NETWORK_RATES (UINT64_C(1) << 4)
#define BIFROST_NETWORK_JITTER (UINT64_C(1) << 5)
#define BIFROST_NETWORK_DUPLICATES (UINT64_C(1) << 6)
#define BIFROST_NETWORK_OUT_OF_ORDER (UINT64_C(1) << 7)
#define BIFROST_NETWORK_ANOMALIES (UINT64_C(1) << 8)

typedef struct bifrost_network_stats {
    uint32_t struct_size;
    uint32_t mtu;
    uint64_t available;
    uint64_t sampled_at_ms;
    uint64_t rtt_ms;
    uint64_t jitter_ms;
    uint32_t loss_estimate_ppm;
    uint32_t retransmission_timeout_ms;
    uint64_t acknowledged_datagrams;
    uint64_t lost_datagrams;
    uint64_t retransmitted_datagrams;
    uint64_t ack_records_received;
    uint64_t nack_records_received;
    uint64_t ack_records_sent;
    uint64_t nack_records_sent;
    uint64_t queued_packets;
    uint64_t queued_bytes;
    uint64_t queued_packets_high_water;
    uint64_t recovery_packets;
    uint64_t recovery_bytes;
    uint64_t ordered_packets;
    uint64_t ordered_bytes;
    uint64_t in_flight_bytes;
    uint64_t congestion_window_bytes;
    uint64_t incoming_packets_per_second;
    uint64_t outgoing_packets_per_second;
    uint64_t incoming_bytes_per_second;
    uint64_t outgoing_bytes_per_second;
    uint64_t duplicate_packets;
    uint64_t out_of_order_packets;
    uint64_t reliability_anomalies;
    uint64_t rate_interval_ms;
} bifrost_network_stats;

typedef struct bifrost_vec3 {
    float x;
    float y;
    float z;
} bifrost_vec3;

#define BIFROST_GAMEPLAY_POSITION (UINT64_C(1) << 0)
#define BIFROST_GAMEPLAY_VELOCITY (UINT64_C(1) << 1)
#define BIFROST_GAMEPLAY_DIMENSION (UINT64_C(1) << 2)
#define BIFROST_GAMEPLAY_GAME_MODE (UINT64_C(1) << 3)
#define BIFROST_GAMEPLAY_MOVEMENT (UINT64_C(1) << 4)
#define BIFROST_GAMEPLAY_ATTRIBUTES (UINT64_C(1) << 5)
#define BIFROST_GAMEPLAY_EFFECTS (UINT64_C(1) << 6)

typedef uint32_t bifrost_position_source;
enum { BIFROST_POSITION_NONE, BIFROST_POSITION_BACKEND, BIFROST_POSITION_CLIENT };

#define BIFROST_MOVEMENT_SNEAKING (UINT32_C(1) << 0)
#define BIFROST_MOVEMENT_SPRINTING (UINT32_C(1) << 1)
#define BIFROST_MOVEMENT_JUMPING (UINT32_C(1) << 2)
#define BIFROST_MOVEMENT_SWIMMING (UINT32_C(1) << 3)
#define BIFROST_MOVEMENT_GLIDING (UINT32_C(1) << 4)
#define BIFROST_MOVEMENT_CRAWLING (UINT32_C(1) << 5)
#define BIFROST_MOVEMENT_FLYING (UINT32_C(1) << 6)
#define BIFROST_MOVEMENT_IN_VEHICLE (UINT32_C(1) << 7)

typedef uint32_t bifrost_attribute_kind;
enum {
    BIFROST_ATTRIBUTE_HEALTH, BIFROST_ATTRIBUTE_ABSORPTION, BIFROST_ATTRIBUTE_HUNGER, BIFROST_ATTRIBUTE_SATURATION,
    BIFROST_ATTRIBUTE_EXHAUSTION, BIFROST_ATTRIBUTE_MOVEMENT, BIFROST_ATTRIBUTE_LEVEL, BIFROST_ATTRIBUTE_EXPERIENCE,
    BIFROST_ATTRIBUTE_COUNT
};

typedef struct bifrost_attribute {
    float min;
    float max;
    float current;
} bifrost_attribute;

/* What the proxy saw on the wire, never what the backend decided. See docs/plugin-abi.md for sources. */
typedef struct bifrost_gameplay {
    uint32_t struct_size;
    bifrost_position_source position_source;
    uint64_t available;
    uint64_t sampled_at_ms;
    uint64_t position_at_ms;
    uint64_t runtime_id;
    int64_t unique_id;
    bifrost_vec3 position;
    bifrost_vec3 velocity;
    float pitch;
    float yaw;
    float head_yaw;
    int32_t dimension;
    int32_t game_mode;
    uint32_t movement;
    uint32_t teleport_pending;
    uint32_t attributes_available;
    bifrost_attribute attributes[BIFROST_ATTRIBUTE_COUNT];
    uint64_t effects[4];
} bifrost_gameplay;

/* Frozen, since list_entities fills an array of them */
typedef struct bifrost_entity {
    uint64_t runtime_id;
    int64_t unique_id;
    bifrost_vec3 position;
    float pitch;
    float yaw;
    float head_yaw;
    uint32_t identifier_len;
    uint8_t identifier[64];
} bifrost_entity;

#define BIFROST_CAPABILITY_EVENTS (UINT64_C(1) << 0)
#define BIFROST_CAPABILITY_COMMANDS (UINT64_C(1) << 1)
#define BIFROST_CAPABILITY_PACKETS (UINT64_C(1) << 2)
#define BIFROST_CAPABILITY_TASKS (UINT64_C(1) << 3)
/* Tracking only runs while a loaded plugin declares it */
#define BIFROST_CAPABILITY_GAMEPLAY (UINT64_C(1) << 4)
#define BIFROST_CAPABILITY_ENTITIES (UINT64_C(1) << 5)
#define BIFROST_CAPABILITY_ADMISSION (UINT64_C(1) << 6)
/* Revision 11: registers a protocol adapter. An older Bifrost refuses a plugin that declares it */
#define BIFROST_CAPABILITY_PROTOCOLS (UINT64_C(1) << 7)

typedef uint32_t bifrost_log_level;
enum {
    BIFROST_LOG_ERR = 0,
    BIFROST_LOG_WARN = 1,
    BIFROST_LOG_INFO = 2,
    BIFROST_LOG_DEBUG = 3,
};

typedef uint32_t bifrost_event_kind;
enum {
    BIFROST_EVENT_PROXY_STARTED = 0,
    BIFROST_EVENT_PROXY_STOPPING = 1,
    BIFROST_EVENT_PLAYER_CONNECTED = 2,
    BIFROST_EVENT_PLAYER_AUTHENTICATED = 3,
    BIFROST_EVENT_PLAYER_DISCONNECTED = 4,
    BIFROST_EVENT_BACKEND_SELECTED = 5,
    BIFROST_EVENT_TRANSFER_REQUESTED = 6,
    BIFROST_EVENT_TRANSFER_FAILED = 7,
    BIFROST_EVENT_TRANSFER_COMPLETED = 8,
    BIFROST_EVENT_CONNECTION_PHASE_CHANGED = 9,
    /* Revision 10, worker 0: the attack protection level changed, see protection and previous_protection */
    BIFROST_EVENT_PROTECTION_CHANGED = 10,
};


typedef uint32_t bifrost_transfer_failure;
enum {
    BIFROST_FAILURE_NONE = 0,
    BIFROST_FAILURE_REJECTED = 1,
    BIFROST_FAILURE_FAILED_BEFORE_COMMIT = 2,
    BIFROST_FAILURE_FAILED_AFTER_COMMIT = 3,
    BIFROST_FAILURE_TIMED_OUT = 4,
    BIFROST_FAILURE_INCOMPATIBLE_CONTENT = 5,
};

typedef struct bifrost_event {
    uint32_t struct_size;
    bifrost_event_kind kind;
    bifrost_player player;
    uint32_t backend;
    uint32_t from_backend;
    bifrost_transfer_failure failure;
    bifrost_str name;
    bifrost_str xuid;
    bifrost_str address;
    uint32_t worker;
    bifrost_connection_phase phase;
    bifrost_connection_phase previous_phase;
    /* Revision 10, read only when struct_size covers them */
    bifrost_protection_level protection;
    bifrost_protection_level previous_protection;
} bifrost_event;

typedef uint32_t bifrost_transfer_action;
enum {
    BIFROST_TRANSFER_PROCEED = 0,
    BIFROST_TRANSFER_CANCEL = 1,
    BIFROST_TRANSFER_REDIRECT = 2,
    BIFROST_TRANSFER_HOLD_LOGIN = 3,
};

typedef struct bifrost_transfer_decision {
    uint32_t struct_size;
    bifrost_transfer_action action;
    uint32_t backend;
} bifrost_transfer_decision;

typedef uint32_t bifrost_direction;
enum {
    BIFROST_DIRECTION_FROM_PLAYER = 0,
    BIFROST_DIRECTION_FROM_BACKEND = 1,
};

typedef uint32_t bifrost_packet_phase;
enum {
    BIFROST_PHASE_ANY = 0,
    BIFROST_PHASE_BEFORE_GAME = 1,
    BIFROST_PHASE_IN_GAME = 2,
};

#define BIFROST_PACKET_VALIDATED (UINT32_C(1) << 0)
#define BIFROST_PACKET_FIELDS (UINT32_C(1) << 1)

typedef uint32_t bifrost_packet_action;
enum {
    BIFROST_PACKET_PASS = 0,
    BIFROST_PACKET_CANCEL = 1,
    BIFROST_PACKET_REPLACE = 2,
};

/* Whole packets, header included. Replacements preserve the packet ID and both sub-client indices. */
typedef struct bifrost_packet {
    uint32_t struct_size;
    bifrost_direction direction;
    uint32_t id;
    uint32_t worker;
    bifrost_player player;
    bifrost_str bytes;
    uint8_t *replacement;
    size_t replacement_capacity;
    size_t replacement_len;
} bifrost_packet;

typedef bifrost_packet_action (*bifrost_packet_fn)(void *user, bifrost_packet *packet) BIFROST_NOEXCEPT;

typedef uint32_t bifrost_packet_type;
enum { BIFROST_PACKET_TYPE_TEXT = 1, BIFROST_PACKET_TYPE_CHUNK_RADIUS = 2 };
typedef uint32_t bifrost_text_type;
enum {
    BIFROST_TEXT_RAW = 0, BIFROST_TEXT_CHAT = 1, BIFROST_TEXT_TRANSLATE = 2,
    BIFROST_TEXT_POPUP = 3, BIFROST_TEXT_JUKEBOX_POPUP = 4, BIFROST_TEXT_TIP = 5,
    BIFROST_TEXT_SYSTEM_MESSAGE = 6, BIFROST_TEXT_WHISPER = 7, BIFROST_TEXT_ANNOUNCEMENT = 8,
    BIFROST_TEXT_TEXT_OBJECT_WHISPER = 9, BIFROST_TEXT_TEXT_OBJECT = 10, BIFROST_TEXT_TEXT_OBJECT_ANNOUNCEMENT = 11,
};

/* Strings borrow the current packet until the callback returns. These layouts are frozen. */
typedef struct bifrost_text {
    bifrost_text_type message_type;
    uint32_t localize;
    uint32_t has_filtered_message;
    uint32_t parameter_count;
    bifrost_str source;
    bifrost_str message;
    bifrost_str xuid;
    bifrost_str platform_id;
    bifrost_str filtered_message;
    bifrost_str parameters[4];
} bifrost_text;

typedef struct bifrost_chunk_radius {
    int32_t radius;
    uint32_t max_radius;
} bifrost_chunk_radius;

typedef struct bifrost_command {
    uint32_t struct_size;
    uint32_t worker;
    bifrost_player player;
    bifrost_str name;
    bifrost_str args;
    /* Revision 8: 1 when the player's verified XUID is in [commands] operators */
    uint32_t is_operator;
} bifrost_command;

typedef void (*bifrost_command_fn)(void *user, const bifrost_command *command) BIFROST_NOEXCEPT;

/* Above ANY, only [commands] operators may run it (revision 8); also decides autocomplete. Replaces any backend command with the same name */
typedef uint32_t bifrost_command_permission;
enum {
    BIFROST_PERMISSION_ANY = 0,
    BIFROST_PERMISSION_GAME_DIRECTORS = 1,
    BIFROST_PERMISSION_ADMIN = 2,
    BIFROST_PERMISSION_HOST = 3,
    BIFROST_PERMISSION_OWNER = 4,
};

typedef struct bifrost_command_info {
    uint32_t struct_size;
    bifrost_command_permission permission;
    bifrost_str name;
    bifrost_str description;
    bifrost_command_fn callback;
    void *user;
} bifrost_command_info;

typedef void (*bifrost_task_fn)(void *user) BIFROST_NOEXCEPT;

typedef struct bifrost_task_result {
    uint32_t struct_size;
    bifrost_status status;
    uint32_t worker;
    bifrost_player player;
} bifrost_task_result;

typedef void (*bifrost_task_done_fn)(void *user, const bifrost_task_result *result) BIFROST_NOEXCEPT;

typedef uint32_t bifrost_packet_target;
#define BIFROST_PACKET_TO_PLAYER ((bifrost_packet_target)0)
#define BIFROST_PACKET_TO_BACKEND ((bifrost_packet_target)1)

/* How a protocol's session differs from the native one before any packet can be translated */
/* The client opens with Login and implicit raw DEFLATE, without RequestNetworkSettings */
#define BIFROST_PROTOCOL_LOGIN_FIRST (UINT32_C(1) << 0)
/* Login carries a bare certificate chain in place of a Microsoft token */
#define BIFROST_PROTOCOL_LEGACY_CHAIN (UINT32_C(1) << 1)
/* AES-256-CFB8 in place of CTR */
#define BIFROST_PROTOCOL_CFB8 (UINT32_C(1) << 2)
/* ResourcePackClientResponse has a one byte status and a 16-bit pack count */
#define BIFROST_PROTOCOL_FIXED_PACK_RESPONSE (UINT32_C(1) << 3)

typedef struct bifrost_protocol_session {
    uint32_t struct_size;
    uint32_t protocol;
    uint32_t worker;
} bifrost_protocol_session;

typedef uint32_t bifrost_translate_result;
#define BIFROST_TRANSLATE_PASS ((bifrost_translate_result)0)
#define BIFROST_TRANSLATE_HANDLED ((bifrost_translate_result)1)
#define BIFROST_TRANSLATE_FAIL ((bifrost_translate_result)2)

/* Where a translation puts its packets. Only valid during the translate call that received it */
typedef struct bifrost_packet_sink {
    void *context;
    /* Room for one whole packet, header included, until commit or the next reserve.
       Returns NULL if the packet exceeds the budget shared by all callbacks and both targets in this batch. */
    uint8_t *(*reserve)(void *context, size_t capacity) BIFROST_NOEXCEPT;
    /* Queues the first len reserved bytes: for the player in the adapter's protocol, for the backend in the native one */
    bifrost_status (*commit)(void *context, bifrost_packet_target target, size_t len) BIFROST_NOEXCEPT;
} bifrost_packet_sink;

typedef struct bifrost_translation {
    uint32_t struct_size;
    bifrost_direction direction;
    uint32_t worker;
    uint32_t id;
    bifrost_player player;
    void *state;
    bifrost_str bytes;
    const bifrost_packet_sink *sink;
} bifrost_translation;

/* Callbacks run on the session's worker and never overlap for one session */
typedef struct bifrost_protocol_adapter {
    uint32_t struct_size;
    uint32_t protocol;
    uint32_t flags;
    /* A RakNet version the listener should accept besides its own, or 0 */
    uint32_t raknet_version;
    void *user;
    /* state comes back in every translation and in close, which runs once for every successful open */
    bifrost_status (*open)(void *user, const bifrost_protocol_session *session, void **state) BIFROST_NOEXCEPT;
    void (*close)(void *user, void *state) BIFROST_NOEXCEPT;
    /* FROM_PLAYER packets arrive in the adapter's protocol and FROM_BACKEND ones in the native protocol.
       PASS forwards the packet as it is, HANDLED forwards only what was committed, FAIL ends the session */
    bifrost_translate_result (*translate)(void *user, const bifrost_translation *call) BIFROST_NOEXCEPT;
} bifrost_protocol_adapter;

typedef void (*bifrost_event_fn)(void *user, const bifrost_event *event, bifrost_transfer_decision *decision) BIFROST_NOEXCEPT;

typedef uint32_t bifrost_backend_health;
enum {
    BIFROST_BACKEND_UNKNOWN = 0,
    BIFROST_BACKEND_HEALTHY = 1,
    BIFROST_BACKEND_UNHEALTHY = 2,
};

typedef struct bifrost_host {
    uint32_t struct_size;
    uint32_t abi_version;
    void *context;
    void (*log)(void *context, bifrost_log_level level, bifrost_str message) BIFROST_NOEXCEPT;
    bifrost_status (*subscribe)(void *context, bifrost_event_kind kind, bifrost_event_fn callback, void *user) BIFROST_NOEXCEPT;
    uint32_t (*backend_count)(void *context) BIFROST_NOEXCEPT;
    bifrost_status (*backend_name)(void *context, uint32_t backend, bifrost_str *name) BIFROST_NOEXCEPT;
    bifrost_status (*player_name)(void *context, bifrost_player player, uint8_t *out, size_t capacity, size_t *len) BIFROST_NOEXCEPT;
    bifrost_status (*transfer)(void *context, bifrost_player player, uint32_t backend) BIFROST_NOEXCEPT;
    uint32_t (*worker_count)(void *context) BIFROST_NOEXCEPT;
    bifrost_status (*subscribe_packet)(void *context, bifrost_direction direction, uint32_t id, bifrost_packet_phase phase, uint32_t flags, bifrost_packet_fn callback, void *user) BIFROST_NOEXCEPT;
    bifrost_status (*register_command)(void *context, bifrost_str name, bifrost_command_fn callback, void *user) BIFROST_NOEXCEPT;
    /* run shares a few threads with every plugin. done runs once: on the player's worker, or off any
       worker with STALE_HANDLE if they left, or CANCELED if run never started */
    bifrost_status (*spawn_task)(void *context, bifrost_player player, bifrost_task_fn run, bifrost_task_done_fn done, void *user) BIFROST_NOEXCEPT;
    bifrost_status (*send_message)(void *context, bifrost_player player, bifrost_str text) BIFROST_NOEXCEPT;
    /* Runs done once, same rules as spawn_task */
    bifrost_status (*post)(void *context, bifrost_player player, bifrost_task_done_fn done, void *user) BIFROST_NOEXCEPT;
    bifrost_status (*register_command_info)(void *context, const bifrost_command_info *info) BIFROST_NOEXCEPT;
    /* Check BIFROST_HOST_HAS(host, set_description) first */
    bifrost_status (*set_description)(void *context, bifrost_str description) BIFROST_NOEXCEPT;
    /* Check BIFROST_HOST_HAS and subscribe with BIFROST_PACKET_FIELDS. Use the callback's packet pointer. */
    bifrost_status (*decode_packet)(void *context, const bifrost_packet *packet, bifrost_packet_type type, void *out, size_t capacity) BIFROST_NOEXCEPT;
    /* Writes replacement and replacement_len; return BIFROST_PACKET_REPLACE to apply it. */
    bifrost_status (*encode_packet)(void *context, bifrost_packet *packet, bifrost_packet_type type, const void *data, size_t size) BIFROST_NOEXCEPT;
    /* Check BIFROST_HOST_HAS before queuing a copy from any thread, with optional delivery through done and no listener calls.
       Supports Text and PlayerSkin to either target, ToastRequest, NetworkStackLatency, ModalFormRequest, UpdateBlock,
       SetActorData, InventorySlot and CorrectPlayerMovePrediction to players, and ScriptMessage or RequestChunkRadius to backends, in game on main sub-clients up to 131072 bytes. */
    bifrost_status (*send_packet)(void *context, bifrost_player player, bifrost_packet_target target, bifrost_str bytes, bifrost_task_done_fn done, void *user) BIFROST_NOEXCEPT;
    bifrost_status (*player_info)(void *context, bifrost_player player, bifrost_player_info *out, size_t capacity) BIFROST_NOEXCEPT;
    bifrost_status (*network_stats)(void *context, bifrost_player player, bifrost_packet_target target, bifrost_network_stats *out, size_t capacity) BIFROST_NOEXCEPT;
    bifrost_status (*disconnect)(void *context, bifrost_player player, bifrost_str reason, bifrost_task_done_fn done, void *user) BIFROST_NOEXCEPT;
    bifrost_status (*request_transfer)(void *context, bifrost_player player, uint32_t backend, bifrost_task_done_fn done, void *user) BIFROST_NOEXCEPT;
    /* These three need the matching capability and run on the player's worker. Managed players only. */
    bifrost_status (*player_gameplay)(void *context, bifrost_player player, bifrost_gameplay *out, size_t capacity) BIFROST_NOEXCEPT;
    bifrost_status (*find_entity)(void *context, bifrost_player player, uint64_t runtime_id, bifrost_entity *out, size_t capacity) BIFROST_NOEXCEPT;
    /* Copies up to count, sets total to how many are tracked and complete to 0 if some spawns did not fit */
    bifrost_status (*list_entities)(void *context, bifrost_player player, bifrost_entity *out, size_t count, size_t *total, uint32_t *complete) BIFROST_NOEXCEPT;
    bifrost_status (*resume_login)(void *context, bifrost_player player, bifrost_task_done_fn done, void *user) BIFROST_NOEXCEPT;
    bifrost_status (*login_hints)(void *context, bifrost_player player, bifrost_login_hints *out, size_t capacity) BIFROST_NOEXCEPT;
    bifrost_status (*backend_health)(void *context, bifrost_player player, uint32_t backend, bifrost_backend_health *out) BIFROST_NOEXCEPT;
    /* Owning worker only. Borrowed until this callback ends or set_client_data succeeds. */
    bifrost_status (*client_data)(void *context, bifrost_player player, bifrost_str *out) BIFROST_NOEXCEPT;
    bifrost_status (*set_client_data)(void *context, bifrost_player player, bifrost_str json) BIFROST_NOEXCEPT;
    uint32_t revision;
    /* Revision 8, any thread: a connected player by XUID, else by display name ignoring ASCII case (the newest on a tie). NOT_FOUND when nobody matches */
    bifrost_status (*find_player)(void *context, bifrost_str name_or_xuid, bifrost_player *out) BIFROST_NOEXCEPT;
    /* Revision 8, any thread: copies up to capacity player handles, closing and unverified ones too, and sets total to how many there are */
    bifrost_status (*list_players)(void *context, bifrost_player *out, size_t capacity, size_t *total) BIFROST_NOEXCEPT;
    /* Revision 9, any thread: copies what fits in capacity (at least 8 bytes) and sets out->struct_size to what it wrote. Only a Microsoft-verified login fills it */
    bifrost_status (*player_account)(void *context, bifrost_player player, bifrost_player_account *out, size_t capacity) BIFROST_NOEXCEPT;
    /* Revision 10, any thread from PROXY_STARTED on: copies what fits in capacity (at least 16 bytes) and sets
       out->struct_size to what it wrote */
    bifrost_status (*security_stats)(void *context, bifrost_security_stats *out, size_t capacity) BIFROST_NOEXCEPT;
    /* Revision 11, inside init: clients of adapter->protocol may join, and their packets go through the adapter */
    bifrost_status (*register_protocol)(void *context, const bifrost_protocol_adapter *adapter) BIFROST_NOEXCEPT;
    /* Revision 11, any thread: the protocol the player's client speaks, the native one until its login is read */
    bifrost_status (*player_protocol)(void *context, bifrost_player player, uint32_t *out) BIFROST_NOEXCEPT;
} bifrost_host;

/* Older hosts have a shorter table, so use this instead of sizeof */
#define BIFROST_HOST_HAS(host, fn) ((host)->struct_size >= offsetof(bifrost_host, fn) + sizeof((host)->fn))

typedef struct bifrost_plugin {
    uint32_t struct_size;
    uint32_t abi_version;
    bifrost_str name;
    bifrost_str plugin_version;
    uint64_t capabilities;
    void *state;
    void (*shutdown)(void *state) BIFROST_NOEXCEPT;
} bifrost_plugin;

BIFROST_EXPORT bifrost_status bifrost_plugin_init(const bifrost_host *host, bifrost_plugin *plugin) BIFROST_NOEXCEPT;

/* Returns static UTF-8 TOML bytes valid until the library is unloaded */
BIFROST_EXPORT bifrost_status bifrost_plugin_get_manifest(bifrost_str *out) BIFROST_NOEXCEPT;

#ifdef __cplusplus
}
#endif

#endif
