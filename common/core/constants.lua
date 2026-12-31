-- M0 双端共享常量与枚举（零引擎依赖）。
local ROOM_CAPACITY = 100

local constants = {
  PROTOCOL_VERSION = 7,
  BUILD_TAG = "m1-c3-r2",
  REMOTE_EVENT_NAME = "se_cannon100_m0_sync",

  SYNC_RETRY_INTERVAL_SECONDS = 1,
  SYNC_MAX_RETRY_COUNT = 10,
  AREA_VIEW_DISTANCE = 100,
  CONTROL_INPUT_TIMEOUT_SECONDS = 0.5,
  CONTROL_INPUT_KEEPALIVE_SECONDS = 0.15,
  ROOM_CAPACITY = ROOM_CAPACITY,
  AI_POPULATION = {
    DEFAULT_TARGET = 80,
    ACCOUNT_PREFIX = "production_ai_",
    MAX = ROOM_CAPACITY,
    MAX_BOTS = ROOM_CAPACITY - 1,
  },

  SHIP_BASE_SPEED = 10,
  SHIP_COLLISION_RADIUS = 2.5,
  SHIP_HULL_SIZE = { x = 3.2, y = 1.4, z = 5.6 },
  SHIP_MIN_THROTTLE = 0,
  SHIP_MAX_THROTTLE = 1,
  SHIP_DIRECTION_EPSILON = 1e-4,
  SHIP_INPUT_DEADZONE = 0.05,
  SHIP_MAX_STEP_SECONDS = 0.25,
  SHIP_UNIT_NAME_PREFIX = "m0_ship_",
  SHOP_DEFAULT_PANEL_SHOW_TIME_SECONDS = 0,

  SIDES = {
    CLIENT = "client",
    SERVER = "server",
  },

  ACTOR_KINDS = {
    PLAYER = "player",
    LOCAL_BOT = "local_bot",
    PRODUCTION_AI = "production_ai",
  },

  MESSAGE_TYPES = {
    SYNC_REQUEST = "sync_request",
    SYNC_SNAPSHOT = "sync_snapshot",
    SYNC_REJECTED = "sync_rejected",
    CONTROL_INPUT = "control_input",
    WEAPON_INTENT = "weapon_intent",
    WEAPON_RECEIPT = "weapon_receipt",
    SHIP_ACTION = "ship_action",
    SHIP_ACTION_RECEIPT = "ship_action_receipt",
    AREA_REQUEST = "area_request",
    AREA_SNAPSHOT = "area_snapshot",
    AREA_DELTA = "area_delta",
    SYNC_VERSIONS = "sync_versions",
    STATS_REQUEST = "stats_request",
    STATS_SYNC = "stats_sync",
    ACTIVITY_REQUEST = "activity_request",
    ACTIVITY_SYNC = "activity_sync",
    KILL_BROADCAST = "kill_broadcast",
    SHOP_ACTION_REQUEST = "shop_action_request",
    SHOP_STATE_SYNC = "shop_state_sync",
    SHOP_OPEN_PANEL_REQUEST = "shop_open_panel_request",
    SHOP_OPEN_PANEL_RESULT = "shop_open_panel_result",
    SHOP_RECONCILE_REQUEST = "shop_reconcile_request",
    AUTO_AIM_TOGGLE_REQUEST = "auto_aim_toggle_request",
  },

  SHOP_ITEM_STATUS = {
    RECOVERING = "recovering",
    VERIFYING = "verifying",
    AVAILABLE = "available",
    OWNED = "owned",
    DELIVERED = "delivered",
    PENDING_VERIFICATION = "pending_verification",
    LIMIT_REACHED = "limit_reached",
    UNAVAILABLE = "unavailable",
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
    STALE_CONNECTION = "stale_connection",
    STALE_INPUT_SEQ = "stale_input_seq",
    SHIP_NOT_FOUND = "ship_not_found",
    SESSION_NOT_ACTIVE = "session_not_active",
    SPAWN_CAPACITY_FULL = "spawn_capacity_full",
    CATALOG_INVALID = "catalog_invalid",
    PURCHASE_LIMIT_REACHED = "purchase_limit_reached",
    SHOP_VERIFYING = "shop_verifying",
    ENTITLEMENT_NOT_OWNED = "entitlement_not_owned",
  },
}

return constants
