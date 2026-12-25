-- M0 双端共享常量与枚举（零引擎依赖）。
local constants = {
  PROTOCOL_VERSION = 1,
  BUILD_TAG = "m0-0.1.0",
  REMOTE_EVENT_NAME = "se_cannon100_m0_sync",

  SYNC_RETRY_INTERVAL_SECONDS = 1,
  SYNC_MAX_RETRY_COUNT = 10,
  CONTROL_INPUT_TIMEOUT_SECONDS = 0.5,
  CONTROL_INPUT_KEEPALIVE_SECONDS = 0.15,

  SHIP_BASE_SPEED = 10,
  SHIP_COLLISION_RADIUS = 2.5,
  SHIP_MIN_THROTTLE = 0,
  SHIP_MAX_THROTTLE = 1,
  SHIP_DIRECTION_EPSILON = 1e-4,
  SHIP_INPUT_DEADZONE = 0.05,
  SHIP_MAX_STEP_SECONDS = 0.25,
  SHIP_UNIT_NAME_PREFIX = "m0_ship_",

  SIDES = {
    CLIENT = "client",
    SERVER = "server",
  },

  ACTOR_KINDS = {
    PLAYER = "player",
    LOCAL_BOT = "local_bot",
  },

  MESSAGE_TYPES = {
    SYNC_REQUEST = "sync_request",
    SYNC_SNAPSHOT = "sync_snapshot",
    SYNC_REJECTED = "sync_rejected",
    CONTROL_INPUT = "control_input",
  },

  RECOVERY_STATUS = {
    RECOVERING = "recovering",
    READY = "ready",
    FAILED = "failed",
    TIMED_OUT = "timed_out",
  },

  SESSION_STATE = {
    RECOVERING = "recovering",
    ACTIVE = "active",
    DISCONNECTED = "disconnected",
    LEFT = "left",
  },

  REJECT_REASON = {
    PROTOCOL_MISMATCH = "protocol_mismatch",
    INVALID_PAYLOAD = "invalid_payload",
    IDENTITY_MISMATCH = "identity_mismatch",
    STALE_ENTRY = "stale_entry",
    STALE_VOYAGE = "stale_voyage",
    STALE_INPUT_SEQ = "stale_input_seq",
    SHIP_NOT_FOUND = "ship_not_found",
    SESSION_NOT_ACTIVE = "session_not_active",
    SPAWN_CAPACITY_FULL = "spawn_capacity_full",
  },
}

return constants
