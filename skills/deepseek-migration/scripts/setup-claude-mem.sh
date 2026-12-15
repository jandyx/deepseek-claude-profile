#!/bin/bash
# Point claude-mem at an isolated data dir and the DeepSeek provider for dsd.
#
# claude-mem runs its own memory-capture worker, separate from Claude Code, and
# its LLM provider is a global setting per data dir. Sharing ccd's ~/.claude-mem
# would keep billing the Claude subscription (and fail when that login expires).
# This script creates ~/.claude-mem-dsd with the openai-compatible DeepSeek
# settings and exports CLAUDE_MEM_DATA_DIR / CLAUDE_MEM_WORKER_PORT for dsd.
#
# Idempotent. Leaves ccd's ~/.claude-mem untouched. Skips when claude-mem is not
# enabled in the profile. History is not copied; see README for a one-time snapshot.
#
# Environment overrides:
#   DSD_PROFILE_DIR           default ~/.config/deepseek-claude
#   CCD_CONFIG_DIR            default ~/.claude
#   CCD_CLAUDE_MEM_DATA_DIR   default ~/.claude-mem
#   DSD_CLAUDE_MEM_DATA_DIR   default ~/.claude-mem-dsd
#   DSD_CLAUDE_MEM_MODEL      default from profile.env DSD_SMALL_MODEL
set -euo pipefail
umask 077

PROFILE_DIR="${DSD_PROFILE_DIR:-$HOME/.config/deepseek-claude}"
CCD_DIR="${CCD_CONFIG_DIR:-$HOME/.claude}"
CLAUDE_DIR="$PROFILE_DIR/claude"
ENV_FILE="$PROFILE_DIR/profile.env"
KEY_FILE="$PROFILE_DIR/api-key"
SRC_DATA="${CCD_CLAUDE_MEM_DATA_DIR:-$HOME/.claude-mem}"

say() { printf '  %s\n' "$*"; }

# Skip unless the plugin is enabled in the mirrored profile settings.
if ! python3 - "$CLAUDE_DIR/settings.json" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
enabled = d.get("enabledPlugins") or {}
sys.exit(0 if any(k.startswith("claude-mem@") and v for k, v in enabled.items()) else 1)
PY
then
  say "claude-mem not enabled in profile, skipped"
  exit 0
fi

existing_data=""
existing_port=""
if [[ -f "$ENV_FILE" ]]; then
  existing_data="$( set +u; . "$ENV_FILE" 2>/dev/null || true; printf '%s' "${CLAUDE_MEM_DATA_DIR:-}" )"
  existing_port="$( set +u; . "$ENV_FILE" 2>/dev/null || true; printf '%s' "${CLAUDE_MEM_WORKER_PORT:-}" )"
fi

DATA_DIR="${DSD_CLAUDE_MEM_DATA_DIR:-${existing_data:-$HOME/.claude-mem-dsd}}"
KEY_PORT="$(python3 - "$SRC_DATA/settings.json" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    d = {}
print(str(d.get("CLAUDE_MEM_WORKER_PORT") or "37777"))
PY
)"

PORT="$existing_port"
if [[ -z "$PORT" && -f "$DATA_DIR/settings.json" ]]; then
  PORT="$(python3 - "$DATA_DIR/settings.json" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    d = {}
print(str(d.get("CLAUDE_MEM_WORKER_PORT") or ""))
PY
)"
fi
[[ -n "$PORT" ]] || PORT=$((KEY_PORT + 1))

mkdir -p "$DATA_DIR"
chmod 700 "$DATA_DIR"

if [[ ! -f "$DATA_DIR/settings.json" ]]; then
  python3 - "$SRC_DATA/settings.json" "$DATA_DIR/settings.json" "$DATA_DIR" "$PORT" "$ENV_FILE" "${DSD_CLAUDE_MEM_MODEL:-}" <<'PY'
import json, os, re, sys
src, dst, data_dir, port, env_file, model_override = sys.argv[1:7]
s = {}
if os.path.exists(src):
    try:
        s = json.load(open(src))
    except Exception:
        s = {}

def env_val(name, default=""):
    try:
        for line in open(env_file):
            m = re.match(r"^\s*" + re.escape(name) + r"=(.*)$", line.strip())
            if m:
                return m.group(1).strip().strip('"').strip("'")
    except Exception:
        pass
    return default

base = env_val("DSD_BASE_URL", "https://api.deepseek.com/anthropic").rstrip("/")
openai_base = base[:-len("/anthropic")] + "/v1" if base.endswith("/anthropic") else base
model = model_override or env_val("DSD_SMALL_MODEL", "deepseek-flash")
model = re.sub(r"\[\d+[a-zA-Z]\]$", "", model).strip() or "deepseek-flash"

s.update({
    "CLAUDE_MEM_PROVIDER": "openai-compatible",
    "CLAUDE_MEM_OPENAI_COMPAT_PRESET": "deepseek",
    "CLAUDE_MEM_OPENAI_COMPAT_BASE_URL": openai_base,
    "CLAUDE_MEM_OPENAI_COMPAT_MODEL": model,
    "CLAUDE_MEM_OPENAI_COMPAT_DEFAULT_MODEL": model,
    "CLAUDE_MEM_WORKER_PORT": str(port),
    "CLAUDE_MEM_DATA_DIR": data_dir,
    "CLAUDE_MEM_WORK_VIEW_AGENT": "api",
    "CLAUDE_MEM_QUOTA_FALLBACK_PROVIDER": "off",
})
json.dump(s, open(dst, "w"), indent=2)
open(dst, "a").write("\n")
os.chmod(dst, 0o600)
PY
  say "wrote $DATA_DIR/settings.json"
else
  say "exists, left alone: $DATA_DIR/settings.json"
fi

# Keep the DeepSeek key in sync with api-key without printing it.
if [[ -r "$KEY_FILE" ]]; then
  python3 - "$DATA_DIR/.env" "$KEY_FILE" <<'PY'
import os, re, sys
env_path, key_path = sys.argv[1], sys.argv[2]
key = open(key_path).read().strip()
if not key:
    sys.exit(0)
if os.path.exists(env_path):
    lines = open(env_path).read().splitlines()
else:
    lines = ["# claude-mem credentials (dsd profile: DeepSeek provider)"]
found = False
out = []
for line in lines:
    if re.match(r"^\s*OPENAI_COMPAT_API_KEY\s*=", line):
        out.append(f"OPENAI_COMPAT_API_KEY={key}")
        found = True
    else:
        out.append(line)
if not found:
    out.append(f"OPENAI_COMPAT_API_KEY={key}")
with open(env_path, "w") as f:
    f.write("\n".join(out) + "\n")
os.chmod(env_path, 0o600)
PY
  say "synced DeepSeek key into $DATA_DIR/.env"
fi

# Export the isolated store to the launcher/hooks in profile.env.
[[ -f "$ENV_FILE" ]] || { printf '' > "$ENV_FILE"; chmod 600 "$ENV_FILE"; }
if ! grep -qE '^export CLAUDE_MEM_DATA_DIR=' "$ENV_FILE"; then
  printf '\n# claude-mem: dsd uses an isolated store/worker on the DeepSeek provider.\nexport CLAUDE_MEM_DATA_DIR="%s"\n' "$DATA_DIR" >> "$ENV_FILE"
  say "added CLAUDE_MEM_DATA_DIR to profile.env"
fi
if ! grep -qE '^export CLAUDE_MEM_WORKER_PORT=' "$ENV_FILE"; then
  printf 'export CLAUDE_MEM_WORKER_PORT=%s\n' "$PORT" >> "$ENV_FILE"
  say "added CLAUDE_MEM_WORKER_PORT to profile.env"
fi

say "claude-mem: $DATA_DIR (port $PORT, provider openai-compatible/DeepSeek)"
say "history is isolated from $SRC_DATA; see README for a one-time snapshot"
