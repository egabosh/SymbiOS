#!/bin/bash
# SymbiOS - OpenWebUI sqlite database maintenance.
#
# All OpenWebUI runtime config lives in webui.db (config table, user and
# api_key tables); rows already stored there take precedence over ENV
# defaults at runtime. This script owns every DB write so the playbook
# services/openwebui.yml stays declarative. Secrets and URLs travel via
# environment (OWUI_*), never as argv. Tasks keep no_log: true.
#
# Subcommands print machine-readable tokens (Ansible changed_when):
#   api-key          ensure admin user + comfyui-automation key, print the key
#   patch-comfyui    negative_prompt None fix inside the container (no output)
#   workflows        ComfyUI workflow/node rows (prints restart|done)
#   sync-openai      base_url/api_key/provider rows (prints changed on drift)
#   sync-speech      STT/TTS backend rows (prints changed on drift)
#   sync-image       SymbiOS image connection + default model (prints changed
#                    on drift)
#   sync-retrieval   Tika/SearXNG rows (prints changed on drift)
#   sync-model-defaults  Merge safe model metadata defaults + empty
#                        reasoning_tags repair (prints changed on drift)
#   sync-global-defaults Instance-wide interface defaults: system prompt from
#                         OWUI_GLOBAL_PROMPT_FILE + terminal file display mode
#   sync-outlet-filter   Outlet filter row that merges adjacent message items
#                        (Qwen special-token tag-split workaround)
#   sync-terminal    Open Terminal machine + default model metadata (OWUI_TERMINAL_KEY_FILE)

function f_usage {
  cat << EOF
Usage: $(basename "$0") <subcommand>

  api-key          Ensure admin user + comfyui-automation API key, print key
  patch-comfyui    Apply negative_prompt None fix in the container
  workflows        Write ComfyUI workflow/node rows (OWUI_AI_SERVER/OWUI_AI_APIKEY)
  sync-openai      Sync openai base_url/api_key rows + connection provider
                   (OWUI_AI_SERVER/OWUI_AI_APIKEY, OWUI_OPENAI_PROVIDER)
  sync-speech      Sync STT/TTS rows (OWUI_STT_URL/KEY/MODEL, OWUI_TTS_URL/KEY/MODEL)
  sync-image       Sync the SymbiOS image connection (OWUI_IMG_URL/MODEL/KEY)
  sync-retrieval   Sync Tika/SearXNG rows (OWUI_TIKA_URL, OWUI_SEARXNG_URL)
  sync-model-defaults  Merge safe model metadata defaults (knowledge builtin
                     off) + repair empty reasoning_tags in default params
  sync-global-defaults Sync instance-wide interface defaults: system prompt
                       from a text file (OWUI_GLOBAL_PROMPT_FILE) and the
                       terminal file display mode (inline, no sidebar tab)
  sync-outlet-filter Sync the outlet filter that merges adjacent message items
                     in the assistant output (per-character tag-split workaround)
  sync-terminal    Sync Open Terminal machine connection and model defaults
                   (OWUI_TERMINAL_KEY_FILE points to a root-readable key file)

Config values travel via OWUI_* environment, never argv. Must run in
/symbios/services/openwebui (docker compose context).

Options:
  -h, --help          Show this help and exit
EOF
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]
then
  f_usage
  exit 0
fi

# Source shared libraries (absolute paths so cron works without profile PATH)
g_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f /etc/bash/gaboshlib.include ]]
then
  . /etc/bash/gaboshlib.include
fi
source "${g_script_dir}/symbios-lib.sh"

g_db="${g_services_root}/openwebui/openwebui-data/webui.db"

function f_owui_api_key {
  local f_user_id f_uuid f_now f_key f_api_key
  # Create initial admin user if none exists
  f_user_id=$(sqlite3 "${g_db}" "SELECT id FROM \"user\" ORDER BY role='admin' DESC LIMIT 1")
  if [[ -z "${f_user_id}" ]]
  then
    f_uuid=$(cat /proc/sys/kernel/random/uuid)
    f_now=$(date +%s%3N)
    sqlite3 "${g_db}" \
      "INSERT INTO \"user\"(id,name,email,role,profile_image_url,created_at,updated_at,last_active_at) \
       VALUES('${f_uuid}','admin','admin@localhost','admin','/user.png',${f_now},${f_now},${f_now})"
    f_user_id=${f_uuid}
  fi

  # Look for an existing key named 'comfyui-automation'
  f_key=$(sqlite3 "${g_db}" \
    "SELECT key FROM api_key WHERE json_extract(data,'\$.name')='comfyui-automation' LIMIT 1")
  if [[ -n "${f_key}" ]]
  then
    echo "${f_key}"
    return 0
  fi

  # Generate a fresh UUID, API key and timestamp
  f_uuid=$(cat /proc/sys/kernel/random/uuid)
  f_api_key="sk-$(openssl rand -base64 48 | tr '+/' '-_' | tr -d '=')"
  f_now=$(date +%s%3N)

  # Insert the key into the database
  sqlite3 "${g_db}" \
    "INSERT INTO api_key(id,user_id,key,data,created_at,updated_at) \
     VALUES('${f_uuid}','${f_user_id}','${f_api_key}','{\"name\":\"comfyui-automation\"}',${f_now},${f_now})"

  echo "${f_api_key}"
}

function f_owui_patch_comfyui {
  local f_cid
  set -e
  # The compose stack now owns more than one container; select OpenWebUI by
  # service name instead of relying on ps output order.
  f_cid=$(docker compose ps -q openwebui 2>/dev/null | head -1)
  [[ -z "${f_cid}" ]] && return 0
  if docker exec "${f_cid}" grep -q "payload.negative_prompt is not None" \
    /app/backend/open_webui/utils/images/comfyui.py 2>/dev/null
  then
    return 0
  fi
  docker exec "${f_cid}" sed -i \
    's|\(workflow\[node_id\]\[.inputs.\]\[node.key if node.key else .text.\]\s*=\s*\)payload\.negative_prompt$|\1payload.negative_prompt if payload.negative_prompt is not None else ""|' \
    /app/backend/open_webui/utils/images/comfyui.py
}

function f_owui_workflows {
  OWUI_DB="${g_db}" python3 <<'PYEOF'
import json, os, sqlite3, time

DB = os.environ["OWUI_DB"]

WF = {
    "3": {"class_type": "KSampler", "inputs": {
        "cfg": 8, "denoise": 1, "latent_image": ["5", 0], "model": ["4", 0],
        "negative": ["6", 0], "positive": ["7", 0], "sampler_name": "euler",
        "scheduler": "normal", "seed": 42, "steps": 20}},
    "4": {"class_type": "CheckpointLoaderSimple", "inputs": {"ckpt_name": "sd15.safetensors"}},
    "5": {"class_type": "EmptyLatentImage", "inputs": {"batch_size": 1, "height": 512, "width": 512}},
    "6": {"class_type": "CLIPTextEncode", "inputs": {"clip": ["4", 1], "text": "NEGATIVE_PROMPT"}},
    "7": {"class_type": "CLIPTextEncode", "inputs": {"clip": ["4", 1], "text": "PROMPT"}},
    "8": {"class_type": "VAEDecode", "inputs": {"samples": ["3", 0], "vae": ["4", 2]}},
    "9": {"class_type": "SaveImage", "inputs": {"filename_prefix": "ComfyUI", "images": ["8", 0]}},
}
EDIT_WF = {
    "3": {"class_type": "KSampler", "inputs": {
        "cfg": 8, "denoise": 0.7, "latent_image": ["10", 0], "model": ["4", 0],
        "negative": ["6", 0], "positive": ["7", 0], "sampler_name": "euler",
        "scheduler": "normal", "seed": 42, "steps": 20}},
    "4": {"class_type": "CheckpointLoaderSimple", "inputs": {"ckpt_name": "sd15.safetensors"}},
    "5": {"class_type": "VAEDecode", "inputs": {"samples": ["3", 0], "vae": ["4", 2]}},
    "6": {"class_type": "CLIPTextEncode", "inputs": {"clip": ["4", 1], "text": "NEGATIVE_PROMPT"}},
    "7": {"class_type": "CLIPTextEncode", "inputs": {"clip": ["4", 1], "text": "PROMPT"}},
    "8": {"class_type": "SaveImage", "inputs": {"filename_prefix": "ComfyUI", "images": ["5", 0]}},
    "10": {"class_type": "VAEEncode", "inputs": {"samples": ["11", 0], "vae": ["4", 2]}},
    "11": {"class_type": "LoadImage", "inputs": {"image": ""}},
}
gen_nodes = [
    {"type": "model",           "node_ids": ["4"], "key": "ckpt_name"},
    {"type": "prompt",          "node_ids": ["7"], "key": "text"},
    {"type": "negative_prompt", "node_ids": ["6"], "key": "text"},
    {"type": "width",           "node_ids": ["5"], "key": "width"},
    {"type": "height",          "node_ids": ["5"], "key": "height"},
    {"type": "n",               "node_ids": ["5"], "key": "batch_size"},
    {"type": "steps",           "node_ids": ["3"], "key": "steps"},
    {"type": "seed",            "node_ids": ["3"], "key": "seed"},
]
edit_nodes = [
    {"type": "model",           "node_ids": ["4"], "key": "ckpt_name"},
    {"type": "prompt",          "node_ids": ["7"], "key": "text"},
    {"type": "negative_prompt", "node_ids": ["6"], "key": "text"},
    {"type": "image",           "node_ids": ["11"], "key": "image"},
]

db = sqlite3.connect(DB)
c = db.cursor()
now = int(time.time())

c.execute("SELECT key FROM config")
existing = {row[0] for row in c.fetchall()}

def upsert(key, value):
    c.execute(
        "INSERT INTO config (key, value, updated_at) VALUES (?, ?, ?) "
        "ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=excluded.updated_at",
        (key, json.dumps(value) if not isinstance(value, str) else value, now),
    )

upsert("COMFYUI_WORKFLOW_NODES", gen_nodes)
upsert("image_generation.comfyui.workflow", json.dumps(WF))
upsert("image_generation.comfyui.nodes", gen_nodes)

upsert("IMAGES_EDIT_COMFYUI_WORKFLOW_NODES", edit_nodes)
upsert("IMAGES_EDIT_COMFYUI_WORKFLOW", json.dumps(EDIT_WF))
upsert("images.edit.comfyui.workflow", json.dumps(EDIT_WF))
upsert("images.edit.comfyui.nodes", edit_nodes)

upsert("ui.prompt_suggestions", [])

needs_restart = False
ai_server = os.environ.get("OWUI_AI_SERVER", "")
ai_apikey = os.environ.get("OWUI_AI_APIKEY", "")
if ai_server and "openai.enable" not in existing:
    upsert("openai.enable", True)
    upsert("openai.api_base_urls", [ai_server])
    upsert("openai.api_keys", [ai_apikey])
    upsert("openai.api_configs", {})
    needs_restart = True

db.commit()
db.close()
print("restart" if needs_restart else "done")
PYEOF
}

function f_owui_sync_kv {
  local f_key="${1}" f_want="${2}" f_now
  local f_cur
  f_now=$(date +%s%3N)
  f_cur=$(sqlite3 "${g_db}" "SELECT value FROM config WHERE key='${f_key}'")
  if [[ "${f_cur}" != "${f_want}" ]]
  then
    sqlite3 "${g_db}" "INSERT INTO config (key, value, updated_at) VALUES ('${f_key}', '${f_want}', ${f_now})
      ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=excluded.updated_at;"
    echo changed
  fi
}

# Sync the OpenAI connection rows with the inventory. The provider for
# connection index 0 is pinned via OWUI_OPENAI_PROVIDER (default llama.cpp):
# get_reasoning_format() then returns 'reasoning_content' and Continue turns
# use continue_final_message / add_generation_prompt=false, instead of
# OpenWebUI re-rendering the chat template and scraping reasoning tags out of
# the text. Merged into the existing per-index config, so additional
# connections an admin added survive.
function f_owui_sync_openai {
  local f_provider="${OWUI_OPENAI_PROVIDER:-llama.cpp}"
  local f_base="[\"${OWUI_AI_SERVER:-}\"]" f_key="[\"${OWUI_AI_APIKEY:-}\"]"
  local f_cur_base f_cur_key f_cur_configs f_want_configs f_now f_changed=""
  f_now=$(date +%s%3N)
  f_cur_base=$(sqlite3 "${g_db}" "SELECT value FROM config WHERE key='openai.api_base_urls'")
  f_cur_key=$(sqlite3 "${g_db}" "SELECT value FROM config WHERE key='openai.api_keys'")
  if [[ "${f_cur_base}" != "${f_base}" || "${f_cur_key}" != "${f_key}" ]]
  then
    sqlite3 "${g_db}" \
      "INSERT INTO config (key, value, updated_at) VALUES
         ('openai.enable', 'true', ${f_now}),
         ('openai.api_base_urls', '${f_base}', ${f_now}),
         ('openai.api_keys', '${f_key}', ${f_now})
       ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=excluded.updated_at;"
    f_changed="changed"
  fi

  f_cur_configs=$(sqlite3 "${g_db}" "SELECT value FROM config WHERE key='openai.api_configs'")
  [[ -z "${f_cur_configs}" ]] && f_cur_configs='{}'
  f_want_configs=$(printf '%s' "${f_cur_configs}" | jq -c --arg p "${f_provider}" \
    '.["0"] = ((.["0"] // {}) + {provider: $p})')
  if [[ "${f_want_configs}" != "${f_cur_configs}" ]]
  then
    sqlite3 "${g_db}" \
      "INSERT INTO config (key, value, updated_at) VALUES ('openai.api_configs', '${f_want_configs}', ${f_now})
       ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=excluded.updated_at;"
    f_changed="changed"
  fi

  echo "${f_changed}"
}

function f_owui_sync_speech {
  local f_changed=""
  [[ -n "${OWUI_STT_URL:-}" ]] && f_changed="${f_changed}$(f_owui_sync_kv audio.stt.openai.api_base_url "\"${OWUI_STT_URL}\"")"
  [[ -n "${OWUI_STT_KEY:-}" ]] && f_changed="${f_changed}$(f_owui_sync_kv audio.stt.openai.api_key "\"${OWUI_STT_KEY}\"")"
  [[ -n "${OWUI_STT_MODEL:-}" ]] && f_changed="${f_changed}$(f_owui_sync_kv audio.stt.model "\"${OWUI_STT_MODEL}\"")"
  # OpenWebUI falls back to local Whisper when audio.stt.engine is empty.
  # Point it at the configured OpenAI-compatible STT endpoint instead.
  if [[ -n "${OWUI_STT_URL:-}" ]]
  then
    f_changed="${f_changed}$(f_owui_sync_kv audio.stt.engine '"openai"')"
  else
    f_changed="${f_changed}$(f_owui_sync_kv audio.stt.engine '""')"
  fi
  [[ -n "${OWUI_TTS_URL:-}" ]] && f_changed="${f_changed}$(f_owui_sync_kv audio.tts.openai.api_base_url "\"${OWUI_TTS_URL}\"")"
  [[ -n "${OWUI_TTS_KEY:-}" ]] && f_changed="${f_changed}$(f_owui_sync_kv audio.tts.openai.api_key "\"${OWUI_TTS_KEY}\"")"
  [[ -n "${OWUI_TTS_MODEL:-}" ]] && f_changed="${f_changed}$(f_owui_sync_kv audio.tts.model "\"${OWUI_TTS_MODEL}\"")"
  echo "${f_changed}"
}

# Sync the SymbiOS-managed image generation connection with the inventory.
# The connection system (images.connections) is the source of truth for the
# image dispatch; the legacy image_generation.* keys only feed the one-time
# migration. SymbiOS owns exactly one connection (id symbios-image, type
# openai, Bearer auth) pointing at the Strata /v1 endpoint. The model name
# is a label - Strata ignores the request's model field - defaulting to the
# engine's built-in name. Admin-owned fields (size, steps, params,
# access_grants, ...) on the existing row survive the sync; everything else
# (name, url, key, model_ids, capabilities, auth_type) is pinned. Foreign
# connections are not touched (the old ComfyUI row is removed once by hand).
# image_generation.default_model points at the connection; the two enable
# flags gate the middleware/tools image features (Strata has no edit
# endpoint, so edit stays off).
function f_owui_sync_image {
  OWUI_DB="${g_db}" OWUI_IMG_URL="${OWUI_IMG_URL:-}" \
  OWUI_IMG_MODEL="${OWUI_IMG_MODEL:-}" OWUI_IMG_KEY="${OWUI_IMG_KEY:-}" \
  python3 <<'PYEOF'
import json
import os
import sqlite3
import time

DB = os.environ["OWUI_DB"]
URL = os.environ.get("OWUI_IMG_URL", "").strip()
MODEL = os.environ.get("OWUI_IMG_MODEL", "").strip() or "qwen-image-2.1-turbo"
KEY = os.environ.get("OWUI_IMG_KEY", "").strip()
CONN_ID = "symbios-image"

if not URL:
    raise SystemExit("OWUI_IMG_URL is empty - nothing to sync")


def load_json(db, key, default):
    row = db.execute("SELECT value FROM config WHERE key = ?", (key,)).fetchone()
    if not row or row[0] is None:
        return default
    value = row[0]
    if not isinstance(value, str):
        return value
    try:
        return json.loads(value)
    except (TypeError, ValueError):
        return default


def encode(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=True)


db = sqlite3.connect(DB)
connections = load_json(db, "images.connections", [])
if not isinstance(connections, list):
    connections = []

# Fields SymbiOS pins; everything else on the row (size, steps, params,
# access_grants, ...) belongs to the admin and survives the sync.
managed = {
    "id": CONN_ID,
    "name": "Strata",
    "type": "openai",
    "url": URL,
    "key": KEY,
    "config": {
        "enable": True,
        "capabilities": {"image_generation": True, "image_edit": False},
        "model_ids": [MODEL],
        "auth_type": "bearer",
    },
}

changed = False
index = next(
    (i for i, c in enumerate(connections)
     if isinstance(c, dict) and c.get("id") == CONN_ID),
    None,
)
if index is None:
    connection = json.loads(json.dumps(managed))
    connection["config"]["access_grants"] = [
        {"principal_type": "user", "principal_id": "*", "permission": "read"}
    ]
    connections.append(connection)
    changed = True
else:
    connection = dict(connections[index])
    config = dict(connection.get("config") or {})
    for key, value in managed.items():
        if key != "config":
            connection[key] = value
    for key, value in managed["config"].items():
        config[key] = value
    connection["config"] = config
    if connection != connections[index]:
        connections[index] = connection
        changed = True

# The default model reference and the two enable flags the middleware and
# the tools gate read (edit stays off: the engine has no edit endpoint).
# The config table is a SQLAlchemy JSON column, so every value is stored
# JSON-encoded (the default model reference needs its quotes).
default_model = f"{CONN_ID}:{MODEL}"
flags = {
    "image_generation.enable": True,
    "images.edit.enable": False,
}

with db:
    if changed:
        db.execute(
            "INSERT INTO config (key, value, updated_at) VALUES (?, ?, ?) "
            "ON CONFLICT(key) DO UPDATE SET value = excluded.value, "
            "updated_at = excluded.updated_at",
            ("images.connections", encode(connections), int(time.time() * 1000)),
        )
    row = db.execute(
        "SELECT value FROM config WHERE key = ?", ("image_generation.default_model",)
    ).fetchone()
    if not row or row[0] != json.dumps(default_model):
        db.execute(
            "INSERT INTO config (key, value, updated_at) VALUES (?, ?, ?) "
            "ON CONFLICT(key) DO UPDATE SET value = excluded.value, "
            "updated_at = excluded.updated_at",
            ("image_generation.default_model", json.dumps(default_model),
             int(time.time() * 1000)),
        )
        changed = True
    for key, want in flags.items():
        row = db.execute("SELECT value FROM config WHERE key = ?", (key,)).fetchone()
        current = None
        if row and row[0] is not None:
            try:
                current = json.loads(row[0])
            except (TypeError, ValueError):
                current = row[0]
        if current != want:
            db.execute(
                "INSERT INTO config (key, value, updated_at) VALUES (?, ?, ?) "
                "ON CONFLICT(key) DO UPDATE SET value = excluded.value, "
                "updated_at = excluded.updated_at",
                (key, json.dumps(want), int(time.time() * 1000)),
            )
            changed = True

db.close()

if changed:
    print("changed")
PYEOF
}

function f_owui_sync_retrieval {
  local f_changed=""
  [[ -n "${OWUI_TIKA_URL:-}" ]] && f_changed="${f_changed}$(f_owui_sync_kv rag.tika_server_url "\"${OWUI_TIKA_URL}\"")"
  [[ -n "${OWUI_SEARXNG_URL:-}" ]] && f_changed="${f_changed}$(f_owui_sync_kv web.search.searxng_query_url "\"${OWUI_SEARXNG_URL}\"")"
  echo "${f_changed}"
}

# Ensure default model metadata disables knowledge builtin tools when RAG/embedding
# is not configured. Merge only missing keys so explicit admin choices persist.
function f_owui_sync_model_defaults {
  OWUI_DB="${g_db}" python3 <<'PYEOF'
import json
import os
import sqlite3
import time

DB = os.environ["OWUI_DB"]

changed = False
con = sqlite3.connect(DB)
cur = con.cursor()
cur.execute("SELECT value FROM config WHERE key='models.default_metadata'")
row = cur.fetchone()

metadata = {}
if row and row[0]:
    try:
        metadata = json.loads(row[0]) if isinstance(row[0], str) else row[0]
    except Exception:
        metadata = {}

builtin_tools = metadata.get("builtinTools")
if not isinstance(builtin_tools, dict):
    builtin_tools = {}
    metadata["builtinTools"] = builtin_tools
    changed = True

# Knowledge search needs an embedding backend; default to off when unset.
if "knowledge" not in builtin_tools:
    builtin_tools["knowledge"] = False
    changed = True

if changed:
    now = int(time.time() * 1000)
    cur.execute(
        "INSERT INTO config (key, value, updated_at) VALUES (?, ?, ?) "
        "ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at",
        ("models.default_metadata", json.dumps(metadata, ensure_ascii=False), now),
    )
    con.commit()

# An empty reasoning tag pair (["", ""]) in models.default_params makes the
# streaming tag handler match at every position: the empty start tag matches
# everywhere, so every delta pops/rewrites the message item and the .strip()/
# .lstrip() at each tag boundary eats the spaces between deltas. Drop the key
# so the upstream DEFAULT_REASONING_TAGS apply instead.
cur.execute("SELECT value FROM config WHERE key='models.default_params'")
row = cur.fetchone()
params = {}
if row and row[0]:
    try:
        params = json.loads(row[0]) if isinstance(row[0], str) else row[0]
    except Exception:
        params = {}

tags = params.get("reasoning_tags")
if isinstance(tags, list) and len(tags) == 2 and (not tags[0] or not tags[1]):
    del params["reasoning_tags"]
    now = int(time.time() * 1000)
    cur.execute(
        "INSERT INTO config (key, value, updated_at) VALUES (?, ?, ?) "
        "ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at",
        ("models.default_params", json.dumps(params, ensure_ascii=False), now),
    )
    con.commit()
    changed = True

if changed:
    print("changed")

con.close()
PYEOF
}

# Open WebUI has no AGENTS.md-style watched file. Keep the instance-wide system
# prompt in a root-readable text file and copy it into the persistent DB config.
# The file can contain secrets, so it never travels via argv or the Git repo.
# This subcommand also pins the global terminal file display mode (inline): the
# DB row ui.default_interface_settings wins over the DEFAULT_INTERFACE_SETTINGS
# env at runtime, so writing it here is what makes the global default effective
# on an existing install (per-user overrides still win).
function f_owui_sync_global_defaults {
  local f_prompt_file="${OWUI_GLOBAL_PROMPT_FILE:-}"
  if [[ -z "${f_prompt_file}" || ! -s "${f_prompt_file}" ]]
  then
    g_echo_warn "OWUI_GLOBAL_PROMPT_FILE is missing or empty; syncing terminal file display default only"
  fi

  OWUI_DB="${g_db}" OWUI_GLOBAL_PROMPT_FILE="${f_prompt_file}" python3 <<'PYEOF'
import json
import os
import sqlite3
import time

DB = os.environ["OWUI_DB"]
PROMPT_FILE = os.environ.get("OWUI_GLOBAL_PROMPT_FILE", "")

system_prompt = ""
if PROMPT_FILE and os.path.isfile(PROMPT_FILE):
    with open(PROMPT_FILE, encoding="utf-8") as source:
        system_prompt = source.read().strip()

db = sqlite3.connect(DB)
row = db.execute(
    "SELECT value FROM config WHERE key = ?", ("ui.default_interface_settings",)
).fetchone()
defaults = {}
if row and row[0]:
    try:
        parsed = json.loads(row[0]) if isinstance(row[0], str) else row[0]
        if isinstance(parsed, dict):
            defaults = parsed
    except (TypeError, ValueError):
        defaults = {}

changed = False
if system_prompt and defaults.get("system") != system_prompt:
    defaults["system"] = system_prompt
    changed = True
# Global default: Open Terminal display_file results stay inline in the chat
# instead of opening a sidebar tab, for every user without per-user setup.
if defaults.get("machineFileDisplay") != "inline":
    defaults["machineFileDisplay"] = "inline"
    changed = True

if changed:
    with db:
        db.execute(
            "INSERT INTO config (key, value, updated_at) VALUES (?, ?, ?) "
            "ON CONFLICT(key) DO UPDATE SET value = excluded.value, "
            "updated_at = excluded.updated_at",
            (
                "ui.default_interface_settings",
                json.dumps(defaults, ensure_ascii=False, separators=(",", ":")),
                int(time.time() * 1000),
            ),
        )
    print("changed")

db.close()
PYEOF
}

# Outlet filter that merges adjacent message items in the assistant output.
# Workaround for the per-character item split: the streaming tag handler can
# rewrite a message item on every delta (Qwen <|begin_of_thought|> /
# <|begin_of_solution|> tokens are in DEFAULT_REASONING_TAGS/SOLUTION_TAGS),
# producing hundreds of single-character message items (upstream #28058).
# The filter folds adjacent message items back into one item (keeping the
# first item's id) and recomputes the content field with get_output_text
# semantics, so the persisted diff and the chat:outlet event stay consistent.
# Clean outputs pass through unchanged (only ADJACENT message items merge).
#
# 0.14.x loads functions via load_function_module_by_id(), which requires a
# Filter/Pipe/Action/Event CLASS in the module - a bare module-level
# `async def outlet()` fails with "No Function class found in the module".
# The source is therefore self-checked (AST + behavior) before it reaches the
# DB. No container restart needed: the outlet path reloads the filter from the
# DB per request (content comparison).
function f_owui_sync_outlet_filter {
  OWUI_DB="${g_db}" python3 <<'PYEOF'
import ast
import asyncio
import json
import os
import sqlite3
import time

DB = os.environ["OWUI_DB"]
FILTER_ID = "symbios-outlet-merge"

FILTER_CONTENT = '''"""Merge adjacent message items in the assistant output.

Workaround for the per-character item split: the streaming tag handler can
rewrite a message item on every delta (Qwen <|begin_of_thought|> /
<|begin_of_solution|> tokens), producing hundreds of single-character
message items. This outlet filter merges adjacent message items back into
one item (keeping the first item's id) and recomputes the content field
with get_output_text semantics, so the persisted diff and the chat:outlet
event stay consistent.
"""


class Filter:
    async def outlet(self, body):
        for message in body.get('messages', []):
            output = message.get('output')
            if not isinstance(output, list):
                continue

            merged = []
            for item in output:
                prev = merged[-1] if merged else None
                if (
                    item.get('type') == 'message'
                    and prev is not None
                    and prev.get('type') == 'message'
                    and item.get('role', 'assistant') == prev.get('role', 'assistant')
                ):
                    # fold this item's parts into the previous message item
                    prev_parts = prev.setdefault('content', [])
                    for part in item.get('content', []):
                        if (
                            isinstance(part, dict)
                            and part.get('type') == 'output_text'
                            and prev_parts
                            and isinstance(prev_parts[-1], dict)
                            and prev_parts[-1].get('type') == 'output_text'
                        ):
                            prev_parts[-1]['text'] = str(prev_parts[-1].get('text') or '') + str(
                                part.get('text') or ''
                            )
                        else:
                            prev_parts.append(part)
                else:
                    merged.append(item)

            if len(merged) != len(output):
                message['output'] = merged
                # get_output_text semantics: join item texts with a newline, skip blank items
                texts = []
                for item in merged:
                    if item.get('type') != 'message':
                        continue
                    text = ''.join(
                        str(part.get('text'))
                        for part in (item.get('content') or [])
                        if isinstance(part, dict) and part.get('text') is not None
                    )
                    if text and not text.isspace():
                        texts.append(text)
                message['content'] = '\\n'.join(texts)

        return body
'''

META = json.dumps(
    {
        "description": "Merge adjacent message items in the assistant output "
        "(workaround for the per-character item split with Qwen special tokens)."
    }
)


# Self-check: the source must be valid Python exposing a Filter class with an
# async outlet() (0.14.x loader requirement), and it must merge glitch-shaped
# output (function_call + function_call_output + four single-char messages)
# into fc + fco + one message item with the first id kept.
tree = ast.parse(FILTER_CONTENT)
filter_cls = next(
    (n for n in ast.walk(tree) if isinstance(n, ast.ClassDef) and n.name == "Filter"), None
)
if filter_cls is None:
    raise SystemExit("filter source has no Filter class")
if not any(
    isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef)) and n.name == "outlet"
    for n in filter_cls.body
):
    raise SystemExit("Filter class has no outlet() method")

glitch_out = [
    {"type": "function_call", "id": "fc_1", "call_id": "fc_1",
     "name": "run_command", "status": "completed"},
    {"type": "function_call_output", "id": "fco_1", "call_id": "fc_1",
     "output": [{"type": "input_text", "text": "ok"}], "status": "completed"},
    {"type": "message", "id": "msg_a", "status": "completed", "role": "assistant",
     "content": [{"type": "output_text", "text": "M"}]},
    {"type": "message", "id": "msg_b", "status": "completed", "role": "assistant",
     "content": [{"type": "output_text", "text": "o"}]},
    {"type": "message", "id": "msg_c", "status": "completed", "role": "assistant",
     "content": [{"type": "output_text", "text": "in"}]},
    {"type": "message", "id": "msg_d", "status": "completed", "role": "assistant",
     "content": [{"type": "output_text", "text": " Olli!"}]},
]
body = {"messages": [{"id": "m1", "role": "assistant", "content": "", "output": glitch_out}]}
ns = {}
exec(compile(FILTER_CONTENT, "<filter>", "exec"), ns)
result = asyncio.run(ns["Filter"]().outlet(body))
out = result["messages"][0]["output"]
if len(out) != 3 or out[2]["id"] != "msg_a" or result["messages"][0]["content"] != "Moin Olli!":
    raise SystemExit("filter behavior check failed")


db = sqlite3.connect(DB)
admin = db.execute("SELECT id FROM \"user\" ORDER BY role='admin' DESC LIMIT 1").fetchone()
if admin is None:
    raise SystemExit("no admin user found - run the api-key subcommand first")

row = db.execute(
    "SELECT content, meta, is_active, is_global, user_id FROM function WHERE id=?",
    (FILTER_ID,),
).fetchone()

changed = False
if row is None:
    now = int(time.time())
    db.execute(
        "INSERT INTO function "
        "(id, version_id, user_id, name, type, content, meta, valves, "
        " is_active, is_global, updated_at, created_at) "
        "VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
        (FILTER_ID, None, admin[0], "SymbiOS Outlet Merge", "filter",
         FILTER_CONTENT, META, None, 1, 1, now, now),
    )
    changed = True
elif (
    row[0] != FILTER_CONTENT
    or row[1] != META
    or not row[2]
    or not row[3]
    or row[4] != admin[0]
):
    # Declarative desired state: keep the filter active and global; created_at
    # survives an update.
    db.execute(
        "UPDATE function SET user_id=?, name=?, type=?, content=?, meta=?, "
        "is_active=1, is_global=1, updated_at=? WHERE id=?",
        (admin[0], "SymbiOS Outlet Merge", "filter", FILTER_CONTENT, META,
         int(time.time()), FILTER_ID),
    )
    changed = True

db.commit()
db.close()

if changed:
    print("changed")
PYEOF
}

# Register the internal Open Terminal machine and give every model a default
# machine. The API key is read from a transient host file, never from argv.
function f_owui_sync_terminal {
  local f_key_file="${OWUI_TERMINAL_KEY_FILE:-}"
  if [[ -z "${f_key_file}" || ! -s "${f_key_file}" ]]
  then
    g_echo_error "OWUI_TERMINAL_KEY_FILE must point to a non-empty key file"
    return 1
  fi

  OWUI_DB="${g_db}" OWUI_TERMINAL_KEY_FILE="${f_key_file}" python3 <<'PYEOF'
import json
import os
import sqlite3
import time

DB = os.environ["OWUI_DB"]
KEY_FILE = os.environ["OWUI_TERMINAL_KEY_FILE"]
MACHINE_ID = "open-terminal"

with open(KEY_FILE, encoding="ascii") as source:
    api_key = source.read().strip()
if not api_key:
    raise SystemExit("Open Terminal API key file is empty")

desired_connection = {
    "id": MACHINE_ID,
    "name": "Open Terminal",
    "enabled": True,
    "url": "http://open-terminal:8000",
    "path": "/openapi.json",
    "key": api_key,
    "auth_type": "bearer",
    "forward_cookies": False,
    "service": "open_terminal",
    "config": {
        "access_grants": [
            {"principal_type": "user", "principal_id": "*", "permission": "read"}
        ],
        "chat_uploads": "filesystem",
        "working_directory_context": True,
        "user_shell_tools": "auto",
    },
}


def load_json(db, key, default):
    row = db.execute("SELECT value FROM config WHERE key = ?", (key,)).fetchone()
    if not row or row[0] is None:
        return default
    value = row[0]
    if not isinstance(value, str):
        return value
    try:
        return json.loads(value)
    except (TypeError, ValueError):
        return default


db = sqlite3.connect(DB)
connections = load_json(db, "machines.connections", [])
if not isinstance(connections, list):
    connections = []

metadata = load_json(db, "models.default_metadata", {})
if not isinstance(metadata, dict):
    metadata = {}
capabilities = dict(metadata.get("capabilities") or {})
capabilities["terminal"] = True
metadata["capabilities"] = capabilities
metadata["machineId"] = MACHINE_ID
# Conduit still reads terminalId, and both clients start chats from defaultFeatureIds.
metadata["terminalId"] = MACHINE_ID
metadata["defaultFeatureIds"] = ["web_search"]

changed = False
for index, connection in enumerate(connections):
    if isinstance(connection, dict) and connection.get("id") == MACHINE_ID:
        if connection != desired_connection:
            connections[index] = desired_connection
            changed = True
        break
else:
    connections.append(desired_connection)
    changed = True

# Keep the stored metadata compact like the other OpenWebUI defaults.
def encode(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=True)

stored_metadata = load_json(db, "models.default_metadata", None)
if stored_metadata != metadata:
    changed = True

with db:
    if changed:
        now = int(time.time() * 1000)
        for key, value in (
            ("machines.connections", connections),
            ("models.default_metadata", metadata),
        ):
            db.execute(
                "INSERT INTO config (key, value, updated_at) VALUES (?, ?, ?) "
                "ON CONFLICT(key) DO UPDATE SET value = excluded.value, "
                "updated_at = excluded.updated_at",
                (key, encode(value), now),
            )
db.close()

if changed:
    print("changed")
PYEOF
}

# Main: dispatch subcommand (DB path fixed, values via OWUI_* environment)
f_cmd="${1:-}"
case "${f_cmd}" in
  api-key)
    f_owui_api_key
    ;;
  patch-comfyui)
    f_owui_patch_comfyui
    ;;
  workflows)
    f_owui_workflows
    ;;
  sync-openai)
    f_owui_sync_openai
    ;;
  sync-speech)
    f_owui_sync_speech
    ;;
  sync-image)
    f_owui_sync_image
    ;;
  sync-retrieval)
    f_owui_sync_retrieval
    ;;
  sync-model-defaults)
    f_owui_sync_model_defaults
    ;;
  sync-global-defaults)
    f_owui_sync_global_defaults
    ;;
  sync-outlet-filter)
    f_owui_sync_outlet_filter
    ;;
  sync-terminal)
    f_owui_sync_terminal
    ;;
  *)
    f_usage >&2
    exit 1
    ;;
esac
