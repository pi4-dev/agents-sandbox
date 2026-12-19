#!/bin/bash
# Checks env files for leftover placeholders, values that must match across
# files, and that IP addresses appear only in .env and squid/conf/lan.hosts
# (everything else uses *.as.internal names, Docker network aliases served by as-dns).
#
#   ./check-env.sh             your real files (.env, */*.env); make up runs it (make check)
#   ./check-env.sh --examples  tracked *.example files use only CHANGE_ME_* (CI)
#
# Values are never printed, only file and key names.
set -euo pipefail
cd "$(dirname "$0")"

SERVICE_ENVS=(claude-main/claude claude-bridge/claude-bridge hermes/hermes litellm/litellm litellm/litellm-db open-webui/open-webui zenoh/zenoh claude-qwen/claude-qwen headroom/headroom opencode/opencode codex/codex)

if [ "${1:-}" = --examples ]; then mode=examples sfx=.example; else mode=local sfx=; fi
fail=0
err() { echo "check-env: $*" >&2; fail=1; }

# urlenc <s>: percent-encoding as used for a password inside DATABASE_URL
urlenc() {
  local s=$1 i c out=
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    case $c in [A-Za-z0-9._~-]) out+=$c ;; *) printf -v c '%%%02X' "'$c"; out+=$c ;; esac
  done
  printf '%s' "$out"
}

# get <file> <KEY>: last value of KEY (KEY=value or KEY: value), without quotes and inline comment
get() {
  sed -nE "s/^[[:space:]]*$2[[:space:]]*[=:][[:space:]]*//p" "$1" | tail -n1 |
    sed -E -e 's/[[:space:]]+#.*$//' -e 's/^"(.*)"$/\1/' -e "s/^'(.*)'\$/\1/"
}

envs=(".env$sfx")
for s in "${SERVICE_ENVS[@]}"; do envs+=("$s.env$sfx"); done
present=()
for f in "${envs[@]}"; do
  if [ -f "$f" ]; then present+=("$f")
  elif [ $mode = local ]; then err "missing $f (cp $f.example $f)"
  else err "missing $f"; fi
done

# --- profiles: COMPOSE_PROFILES (shell over .env, as Compose reads it) ---
KNOWN_PROFILES="claude qwen hermes bridge headroom webui opencode codex debug"
profiles=
if [ $mode = local ] && [ -f .env ]; then
  if [ -n "${COMPOSE_PROFILES+set}" ]; then profiles=$COMPOSE_PROFILES; else profiles=$(get .env COMPOSE_PROFILES); fi
fi
# active <profile>: listed in COMPOSE_PROFILES or "*"; in --examples mode every profile
active() {
  [ $mode = examples ] && return 0
  [[ ",${profiles// /}," == *",$1,"* || ",${profiles// /}," == *",*,"* ]]
}
# compose.codex-chatgpt.yaml in COMPOSE_FILE: Codex on the ChatGPT plan, not on LiteLLM
codex_chatgpt=no
if [ $mode = local ]; then
  if [ -n "${COMPOSE_FILE+set}" ]; then cf=$COMPOSE_FILE; elif [ -f .env ]; then cf=$(get .env COMPOSE_FILE); else cf=; fi
  if [[ ":${cf:-}:" == *":compose.codex-chatgpt.yaml:"* ]] && active codex; then codex_chatgpt=yes; fi
fi
# keys whose placeholders do not matter while their profile is off
skip_key() { [[ $1 == CLAUDE_QWEN_* ]] && ! active qwen; }

# --- placeholders (comments are ignored) ---
scan() { # scan <file> <allow CHANGE_ME_*: yes|no>
  local file=$1 allow=$2 n line tok key where
  while IFS=: read -r n line; do
    line=${line%%[[:space:]]#*}   # inline comment
    key=${line%%[=:]*}
    key=${key%"${key##*[![:space:]]}"}   # trailing blanks (TOML: key = value)
    if [[ $file == .env* ]] && skip_key "${key##*[[:space:]]}"; then continue; fi
    where="in ${key##*[[:space:]]}"
    if [[ $file == *.txt || $file == *.txt.example ]]; then where="in an active rule"; fi
    while read -r tok; do
      [ -n "$tok" ] || continue
      if [ "$allow" = yes ] && [[ $tok =~ ^CHANGE_ME_[A-Z0-9_]+$ ]]; then continue; fi
      if [ "$allow" = yes ]; then err "$file:$n: placeholder '$tok' does not follow CHANGE_ME_<NAME>"
      else err "$file:$n: placeholder left $where (./gen-secrets.sh fills the generated ones)"; fi
    done < <(grep -oiE '[a-z0-9_]*change[_ -]?me[a-z0-9_]*' <<<"$line" || true)
    if grep -qE '<[A-Za-z0-9_-]+>' <<<"$line"; then
      err "$file:$n: angle-bracket placeholder $where (use CHANGE_ME_<NAME>)"
    fi
  done < <(grep -nvE '^[[:space:]]*(#|//|$)' "$file" || true)
}
allow=no
[ $mode = examples ] && allow=yes
for f in "${present[@]}"; do scan "$f" $allow; done
# config files are not placeholders: an active CHANGE_ME line there would be live config
for f in proxy.env hermes/config.yaml"$sfx" hermes/managed.env"$sfx" litellm/litellm-config.yaml litellm/models/*.yaml squid/conf/*.txt"$sfx"; do
  [ -f "$f" ] && scan "$f" no
done
# opencode.jsonc: the model is yours to set (CHANGE_ME_OPENCODE_MODEL), needed with its profile
if [ $mode = examples ]; then scan opencode/opencode.jsonc.example yes
elif [ -f opencode/opencode.jsonc ] && active opencode; then scan opencode/opencode.jsonc no; fi
# codex/config.toml: the same for Codex (CHANGE_ME_CODEX_MODEL), needed with its profile
if [ $mode = examples ]; then scan codex/config.toml.example yes
elif [ -f codex/config.toml ] && active codex && [ $codex_chatgpt = no ]; then scan codex/config.toml no; fi
if [ $codex_chatgpt = yes ] && [ -f squid/conf/squid.conf ] && ! grep -qE '^[[:space:]]*include[[:space:]]+/var/lib/squid/codex\.conf' squid/conf/squid.conf; then
  err "squid/conf/squid.conf: no 'include /var/lib/squid/codex.conf' (compose.codex-chatgpt.yaml needs it; diff -u squid/conf/squid.conf squid/conf/squid.conf.example)"
fi

# --- local configuration: your copies of the config *.example files ---
if [ $mode = local ]; then
  for ex in squid/conf/*.example hermes/config.yaml.example hermes/managed.env.example hermes/SOUL.md.example opencode/opencode.jsonc.example codex/config.toml.example; do
    f=${ex%.example}
    if [ ! -f "$f" ]; then err "missing $f (./gen-secrets.sh creates it from $ex)"
    elif [ "$ex" -nt "$f" ] && ! cmp -s "$ex" "$f"; then
      echo "check-env: warning: $ex changed after your $f (git pull?); review: diff -u $f $ex" >&2
    fi
  done
  # Hermes' firewall lets it reach LiteLLM only through as-llm-gw
  if [ -f hermes/config.yaml ] && grep -vE '^[[:space:]]*#' hermes/config.yaml | grep -q 'litellm\.as\.internal'; then
    err "hermes/config.yaml: litellm.as.internal is dropped by Hermes' firewall; use the gateway: api: \"http://llm.as.internal:4000/v1\""
  fi
fi

# --- proxy CA (ssl/init_ca.sh): Squid bumps all TLS with it, every client trusts it ---
if [ $mode = local ]; then
  for f in ssl/squid-ca.crt ssl/squid-ca.key; do
    if [ -d "$f" ]; then
      err "$f is a directory (Docker created it for a missing file); remove it (sudo rm -r $f), then run ssl/init_ca.sh"
    elif [ ! -f "$f" ]; then
      err "missing $f; create the proxy CA: ssl/init_ca.sh"
    fi
  done
  if [ -f ssl/squid-ca.crt ]; then
    if ! openssl x509 -in ssl/squid-ca.crt -noout 2>/dev/null; then
      err "ssl/squid-ca.crt is not a PEM certificate; create the CA again: ssl/init_ca.sh --force"
    elif ! openssl x509 -in ssl/squid-ca.crt -noout -checkend 0 >/dev/null; then
      err "ssl/squid-ca.crt has expired; rotate it: ssl/init_ca.sh --force (README, \"Proxy CA\")"
    elif ! openssl x509 -in ssl/squid-ca.crt -noout -checkend $((30 * 86400)) >/dev/null; then
      echo "check-env: warning: ssl/squid-ca.crt expires within 30 days ($(openssl x509 -in ssl/squid-ca.crt -noout -enddate | cut -d= -f2)); rotate it: ssl/init_ca.sh --force" >&2
    fi
    # the containers read it as non-root users (Hermes, the agents, LiteLLM's image user)
    [ -n "$(find ssl/squid-ca.crt -perm -o=r)" ] ||
      echo "check-env: warning: ssl/squid-ca.crt is not world-readable; clients in the containers cannot load it. Fix: chmod 644 ssl/squid-ca.crt" >&2
  fi
  # the key: Squid (proxy, UID 13) only; init_ca.sh sets 13:13 and 400
  if [ -f ssl/squid-ca.key ]; then
    if [ "$(stat -c %u ssl/squid-ca.key)" != 13 ]; then
      echo "check-env: warning: ssl/squid-ca.key is not owned by UID 13 (proxy in as-squid), which cannot read it. Fix: sudo chown 13:13 ssl/squid-ca.key" >&2
    fi
    if [ -n "$(find ssl/squid-ca.key -perm /077)" ]; then
      err "ssl/squid-ca.key is readable or writable by group or others; whoever reads it can sign certificates every container trusts. Fix: sudo chmod 400 ssl/squid-ca.key"
    fi
  fi
fi

# --- values that must match ---
db=litellm/litellm-db.env$sfx ll=litellm/litellm.env$sfx
if [ -f "$db" ] && [ -f "$ll" ]; then
  url=$(get "$ll" DATABASE_URL)
  user=$(get "$db" POSTGRES_USER) pass=$(get "$db" POSTGRES_PASSWORD)
  if [[ $url != "postgresql://$user:$pass@"* && $url != "postgresql://$(urlenc "$user"):$(urlenc "$pass")@"* ]]; then
    err "DATABASE_URL in $ll does not use POSTGRES_USER/POSTGRES_PASSWORD from $db"
  fi
  if ! [[ $url =~ /$(get "$db" POSTGRES_DB)(\?|$) ]]; then
    err "DATABASE_URL in $ll does not name POSTGRES_DB from $db"
  fi
  br=claude-bridge/claude-bridge.env$sfx
  if [ -f "$br" ] && [ "$(get "$ll" CLAUDE_OAI_KEY)" != "$(get "$br" CLAUDE_OAI_KEY)" ]; then
    err "CLAUDE_OAI_KEY differs between $ll and $br (LiteLLM and the bridge need the same key)"
  fi
  master=$(get "$ll" LITELLM_MASTER_KEY)
  # client keys: registered by as-litellm-keys, so they must be valid LiteLLM virtual keys
  seen_all=" "
  for pair in "hermes/hermes.env$sfx LITELLM_API_KEY" "open-webui/open-webui.env$sfx OPENAI_API_KEY" \
              "claude-qwen/claude-qwen.env$sfx ANTHROPIC_AUTH_TOKEN" "opencode/opencode.env$sfx OPENCODE_LITELLM_KEY" \
              "codex/codex.env$sfx CODEX_LITELLM_KEY"; do
    read -r f k <<<"$pair"
    [ -f "$f" ] || continue
    v=$(get "$f" "$k")
    if [ -n "$master" ] && [ "$v" = "$master" ]; then
      err "$k in $f is LITELLM_MASTER_KEY; give each client its own LiteLLM virtual key"
    fi
    if [ $mode = local ] && [[ $v != CHANGE_ME* ]] && ! [[ $v =~ ^sk-.{13,}$ ]]; then
      err "$k in $f must start with sk- and have at least 16 characters (LiteLLM rule)"
    fi
    if [ -n "$v" ] && [[ $v != CHANGE_ME* ]] && [[ $seen_all == *" $v "* ]]; then
      err "$k in $f is the same key as another client; each client needs its own"
    fi
    seen_all+="$v "
  done
  if [ $mode = local ] && [ -n "$master" ] && [[ $master != sk-* ]]; then
    echo "check-env: warning: LITELLM_MASTER_KEY should start with sk- (LiteLLM convention)" >&2
  fi
fi

# --- Hermes dashboard login: every process with Hermes' UID, the agent included, reads the
#     container env, so hermes.env holds a password hash and no session secret ---
he=hermes/hermes.env$sfx
if [ -f "$he" ]; then
  has() { grep -qE "^[[:space:]]*$1[[:space:]]*=" "$he"; }
  if has HERMES_DASHBOARD_BASIC_AUTH_PASSWORD && has HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH; then
    err "$he: HERMES_DASHBOARD_BASIC_AUTH_PASSWORD wins over HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH; delete it"
  elif has HERMES_DASHBOARD_BASIC_AUTH_PASSWORD; then
    echo "check-env: warning: $he: plaintext HERMES_DASHBOARD_BASIC_AUTH_PASSWORD, readable by the agent in the container env. Replace the line with HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH=CHANGE_ME_HERMES_DASHBOARD_PASSWORD_HASH and run ./gen-secrets.sh" >&2
  fi
  if has HERMES_DASHBOARD_BASIC_AUTH_SECRET; then
    echo "check-env: warning: $he: HERMES_DASHBOARD_BASIC_AUTH_SECRET is readable by the agent in the container env and signs dashboard sessions; delete the line (you log in again after each restart)" >&2
  fi
  raw=$(sed -nE 's/^[[:space:]]*HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH[[:space:]]*=[[:space:]]*//p' "$he" | tail -n1 |
        sed -E 's/[[:space:]]+#.*$//; s/[[:space:]]+$//')
  if [ -n "$raw" ] && [[ $raw != *CHANGE_ME* ]]; then
    h=
    if [[ $raw == \'*\' ]]; then h=${raw:1:${#raw}-2}
    elif [[ $raw == *'$$'* ]]; then h=${raw//\$\$/\$}
    else err "$he: put HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH in single quotes; Compose expands the \$ in it otherwise"
    fi
    re='^scrypt\$[0-9]+\$[0-9]+\$[0-9]+\$[A-Za-z0-9+/]+=*\$[A-Za-z0-9+/]+=*$'
    if [ -n "$h" ] && ! [[ $h =~ $re ]]; then
      err "$he: HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH is not a scrypt\$N\$r\$p\$salt\$hash value (./gen-secrets.sh makes one)"
    fi
  fi
fi

# --- LiteLLM model sets: every litellm/models/*.yaml (litellm/run.sh includes them all) ---
cfg=litellm/litellm-config.yaml
names=() vars=()
for f in litellm/models/*.yaml; do
  [ -f "$f" ] || continue
  # --examples checks the repo (CI): a local, untracked model set is checked against
  # litellm/litellm.env by a plain ./check-env.sh, not against the example
  if [ $mode = examples ] && git rev-parse --is-inside-work-tree >/dev/null 2>&1 &&
    ! git ls-files --error-unmatch -- "$f" >/dev/null 2>&1; then
    continue
  fi
  while read -r n; do names+=("$n"); done < <(sed -nE 's/^[[:space:]]*-[[:space:]]*model_name:[[:space:]]*"?([^"#[:space:]]+)"?.*/\1/p' "$f")
  while read -r v; do vars+=("$v|$f"); done < <(grep -vE '^[[:space:]]*#' "$f" | grep -oE 'os\.environ/[A-Za-z0-9_]+' | sed 's#os.environ/##' | sort -u)
done
dups=$(printf '%s\n' "${names[@]}" | sort | uniq -d)
[ -z "$dups" ] || err "model_name used in more than one place in litellm/models: $(echo "$dups" | tr '\n' ' ')"
grep -qE '^include:' "$cfg" &&
  echo "check-env: warning: $cfg has an include: block; it is ignored (litellm/run.sh includes every litellm/models/*.yaml), remove it" >&2
if [ -f "$ll" ]; then
  for pair in "${vars[@]}"; do
    v=${pair%%|*} f=${pair#*|}
    grep -qE "^[[:space:]]*${v}[[:space:]]*[=:]" "$ll" || err "$f uses os.environ/$v, which is missing in $ll"
  done
fi

# --- .env has every key of .env.example ---
if [ $mode = local ] && [ -f .env ]; then
  while read -r k; do
    grep -qE "^[[:space:]]*${k}[[:space:]]*[=:]" .env && continue
    if [ "$k" = COMPOSE_PROFILES ]; then
      err "missing COMPOSE_PROFILES in .env: without it only the core starts (no agents). What ran before: COMPOSE_PROFILES=claude,qwen,hermes,bridge,headroom,webui,debug (README, \"Profiles\")"
    else
      err "missing $k in .env (see .env.example)"
    fi
  done < <(sed -nE 's/^([A-Z0-9_]+)[[:space:]]*[=:].*/\1/p' .env.example)
fi

# --- profiles: known names, what an active profile needs ---
if [ $mode = local ] && [ -f .env ]; then
  IFS=', ' read -r -a plist <<<"$profiles"
  for p in "${plist[@]}"; do
    [ -n "$p" ] || continue   # Compose ignores empty entries and spaces too
    [[ " $KNOWN_PROFILES * " == *" $p "* ]] || err "COMPOSE_PROFILES: unknown profile '$p' (known: ${KNOWN_PROFILES// /, }, or *)"
  done
  if active qwen; then
    [ -n "$(get .env CLAUDE_QWEN_MODEL)" ] ||
      err "CLAUDE_QWEN_MODEL is empty in .env; the qwen profile needs it (a model_name from litellm/models), or drop qwen from COMPOSE_PROFILES"
    [[ $(get .env CLAUDE_QWEN_CONTEXT_TOKENS) =~ ^[0-9]+$ ]] ||
      err "CLAUDE_QWEN_CONTEXT_TOKENS in .env must be the model's context window in tokens (e.g. 131072) for the qwen profile"
  fi
  # models of a file whose profile is off (litellm/run.sh skips it), used by an active agent
  off_models=()
  for f in litellm/models/*.yaml; do
    p=$(sed -nE 's/^#[[:space:]]*@profile[[:space:]]+([A-Za-z0-9_-]+).*/\1/p' "$f" | head -n1)
    if [ -n "$p" ] && ! active "$p"; then
      while read -r n; do off_models+=("$n:$p"); done < <(sed -nE 's/^[[:space:]]*-[[:space:]]*model_name:[[:space:]]*"?([^"#[:space:]]+)"?.*/\1/p' "$f")
    fi
  done
  hermes_model=$(sed -nE '/^model:/,/^[^[:space:]#]/s/^[[:space:]]+default:[[:space:]]*"?([^"#[:space:]]+)"?.*/\1/p' hermes/config.yaml 2>/dev/null | head -n1 || true)
  # opencode: its model (opencode/opencode.jsonc) must be one LiteLLM offers
  oc_model=$(sed -nE 's#^[[:space:]]*"model":[[:space:]]*"litellm/([^"]+)".*#\1#p' opencode/opencode.jsonc 2>/dev/null | head -n1 || true)
  if active opencode && [ -f opencode/opencode.jsonc ]; then
    if [ -z "$oc_model" ]; then
      err "opencode/opencode.jsonc: no \"model\": \"litellm/<model_name>\" (the opencode profile needs it)"
    elif [[ $oc_model != CHANGE_ME* ]] && ! printf '%s\n' "${names[@]}" | grep -qxF -- "$oc_model"; then
      echo "check-env: warning: opencode's model $oc_model (opencode/opencode.jsonc) is not a model_name in litellm/models/*.yaml" >&2
    fi
  fi
  # Codex: its model (codex/config.toml) likewise
  cx_model=$(sed -nE 's#^[[:space:]]*model[[:space:]]*=[[:space:]]*"([^"]+)".*#\1#p' codex/config.toml 2>/dev/null | head -n1 || true)
  if [ $codex_chatgpt = yes ]; then cx_model=; fi   # Codex picks the model of your plan
  if active codex && [ $codex_chatgpt = no ] && [ -f codex/config.toml ]; then
    if [ -z "$cx_model" ]; then
      err "codex/config.toml: no model = \"<model_name>\" (the codex profile needs it)"
    elif [[ $cx_model != CHANGE_ME* ]] && ! printf '%s\n' "${names[@]}" | grep -qxF -- "$cx_model"; then
      echo "check-env: warning: Codex's model $cx_model (codex/config.toml) is not a model_name in litellm/models/*.yaml" >&2
    fi
  fi
  for m in "${off_models[@]}"; do
    if active codex && [ -n "$cx_model" ] && [ "${m%%:*}" = "$cx_model" ]; then
      echo "check-env: warning: Codex's model ${m%%:*} comes from profile ${m#*:}, which is off; LiteLLM does not offer it" >&2
    fi
    if active opencode && [ "${m%%:*}" = "$oc_model" ]; then
      echo "check-env: warning: opencode's model ${m%%:*} comes from profile ${m#*:}, which is off; LiteLLM does not offer it" >&2
    fi
    if active hermes && [ "${m%%:*}" = "$hermes_model" ]; then
      echo "check-env: warning: Hermes' model ${m%%:*} (hermes/config.yaml) comes from profile ${m#*:}, which is off; LiteLLM does not offer it. Add ${m#*:} to COMPOSE_PROFILES or pick another model" >&2
    fi
    if active qwen && [ "${m%%:*}" = "$(get .env CLAUDE_QWEN_MODEL)" ]; then
      echo "check-env: warning: CLAUDE_QWEN_MODEL ${m%%:*} comes from profile ${m#*:}, which is off; LiteLLM does not offer it" >&2
    fi
  done
fi

# --- .env: the VLAN in private space, the proxy closed to LANs unless asked for ---
if [ $mode = local ] && [ -f .env ]; then
  vlan=$(get .env VLAN_SUBNET)
  if [ -n "$vlan" ] && ! [[ $vlan =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.) ]]; then
    echo "check-env: warning: VLAN_SUBNET in .env ($vlan) is not RFC1918 space: it belongs to someone else on the internet, whose hosts become unreachable, and a NAT or routing mistake leaks traffic there. Move it, e.g. to 10.19.255.0/24 (README, \"Changing addressing\"; docs/NETWORK.md)" >&2
  fi
  # the value .env.example carried until it became empty
  if [ "$(get .env SQUID_LOCALNET_EXTRA)" = 192.168.100.0/24 ]; then
    echo "check-env: warning: SQUID_LOCALNET_EXTRA=192.168.100.0/24 in .env is the old example value: that network may use the proxy. Leave it empty unless it really does (docs/NETWORK.md, flow matrix)" >&2
  fi
fi

# --- LiteLLM image: litellm/run.sh needs the layout up to v1.110.x (root, docker/prod_entrypoint.sh);
#     v1.111.0 runs as UID 65532 with another entrypoint and does not start here ---
if [ $mode = local ] && [ -f .env ]; then
  if [ -n "${LITELLM_IMAGE+set}" ]; then limg=$LITELLM_IMAGE; else limg=$(get .env LITELLM_IMAGE); fi
  if [ -n "$limg" ] && [[ $limg != *@sha256:* ]]; then
    ltag=${limg##*/}; ltag=${ltag#*:}; [ "$ltag" = "${limg##*/}" ] && ltag=latest
    if [[ $ltag =~ ^(main-)?v?([0-9]+)\.([0-9]+)\. ]]; then
      if [ "${BASH_REMATCH[2]}" -gt 1 ] || [ "${BASH_REMATCH[3]}" -ge 111 ]; then
        err "LITELLM_IMAGE=$limg: LiteLLM v1.111+ runs as UID 65532 with a new entrypoint, which litellm/run.sh does not support; use v1.110.x or remove LITELLM_IMAGE from .env (the default is pinned)"
      fi
    else
      echo "check-env: warning: LITELLM_IMAGE=$limg is a floating tag (now LiteLLM v1.111+, which does not start here); pin a v1.110.x version or remove it from .env" >&2
    fi
  fi
fi

# --- service env files: keys new in the examples (a warning; some may be left out on purpose) ---
if [ $mode = local ]; then
  for svc in "${SERVICE_ENVS[@]}"; do
    [ -f "$svc.env" ] || continue
    while read -r k; do
      grep -qE "^[[:space:]]*${k}[[:space:]]*[=:]" "$svc.env" ||
        echo "check-env: warning: $k from $svc.env.example is not in $svc.env" >&2
    done < <(sed -nE 's/^([A-Za-z0-9_]+)[[:space:]]*[=:].*/\1/p' "$svc.env.example")
  done
fi

# --- Claude directories: the containers run as node (UID 1000) and must write their home ---
# (Claude Code stores the login in ~/.claude/.credentials.json and ~/.claude.json)
if [ $mode = local ]; then
  bridge_ws=$(get .env CLAUDE_BRIDGE_WORKSPACE) bridge_home=$(get .env CLAUDE_BRIDGE_HOME)
  for d in claude-main/data/workspace claude-main/data/claude-home claude-qwen/data/workspace claude-qwen/data/claude-home \
           opencode/data/workspace opencode/data/home codex/data/workspace codex/data/home \
           "${bridge_ws:-./claude-bridge/workspace}" \
           "${bridge_home:-./claude-bridge/home}"; do
    d=${d#./}
    if [ ! -d "$d" ]; then
      echo "check-env: warning: $d is missing; Docker would create it as root and the container could not write it (make setup creates it)" >&2
    elif bad=$(find "$d" ! -uid 1000 -print -quit 2>/dev/null) && [ -n "$bad" ]; then
      echo "check-env: warning: $bad is not owned by UID 1000 (node in the container), which cannot write it; in a home the Claude login is not saved. Fix: sudo chown -R 1000:1000 $d" >&2
    fi
  done
fi

# --- Hermes directories: the upstream entrypoint drops to PUID/PGID from hermes.env ---
if [ $mode = local ]; then
  puid=1000 pgid=1000
  if [ -f hermes/hermes.env ]; then
    v=$(get hermes/hermes.env PUID); puid=${v:-1000}
    v=$(get hermes/hermes.env PGID); pgid=${v:-1000}
  fi
  # the workspace is checked to the bottom; in data only the directory itself and its
  # first level, because Hermes' own init may leave root-owned files deeper down
  for d in hermes/workspace hermes/data; do
    depth=(); [ "$d" = hermes/data ] && depth=(-maxdepth 1)
    if [ ! -d "$d" ]; then
      echo "check-env: warning: $d is missing; Docker would create it as root and Hermes (PUID $puid) could not write it (make setup creates it)" >&2
    elif bad=$(find "$d" "${depth[@]}" ! -uid "$puid" -print -quit 2>/dev/null) && [ -n "$bad" ]; then
      echo "check-env: warning: $bad is not owned by UID $puid (PUID in hermes/hermes.env), so Hermes cannot write it. Fix: sudo chown -R $puid:$pgid $d" >&2
    fi
  done
  # single-file mounts Hermes reads as PUID inside the container; unreadable, it does not
  # start (managed.env) or runs without its persona (SOUL.md)
  for f in hermes/managed.env hermes/SOUL.md; do
    if [ -f "$f" ] && [ -z "$(find "$f" \( -uid "$puid" -perm -u=r \) -o \( -gid "$pgid" -perm -g=r \) -o -perm -o=r 2>/dev/null)" ]; then
      echo "check-env: warning: $f is not readable by UID $puid (PUID in hermes/hermes.env), so Hermes cannot load it. Fix: chmod 644 $f" >&2
    fi
  done
fi

# --- message bus: each system's password equals its login in zenoh.env, every login has an ACL ---
ze=zenoh/zenoh.env$sfx
if [ -f "$ze" ]; then
  for pair in "hermes/hermes.env$sfx ZENOH_PASSWORD_HERMES" "claude-main/claude.env$sfx ZENOH_PASSWORD_CLAUDE" \
              "claude-qwen/claude-qwen.env$sfx ZENOH_PASSWORD_CLAUDE_QWEN" "opencode/opencode.env$sfx ZENOH_PASSWORD_OPENCODE" \
              "codex/codex.env$sfx ZENOH_PASSWORD_CODEX"; do
    read -r f k <<<"$pair"
    if [ -f "$f" ] && [ "$(get "$f" "$k")" != "$(get "$ze" "$k")" ]; then
      err "$k differs between $f and $ze (the system logs in to as-zenoh with it)"
    fi
  done
  logins=$(sed -nE 's/^[[:space:]]*ZENOH_PASSWORD_([A-Z0-9_]+)[[:space:]]*=.*/\1/p' "$ze" | tr '[:upper:]_' '[:lower:]-' | sort -u)
  acl=$(grep -vE '^[[:space:]]*//' zenoh/conf/zenoh.json5 | grep -oE 'usernames:[[:space:]]*\[[^]]*\]' |
        grep -oE '"[^"]+"' | tr -d '"' | sort -u)
  if [ "$logins" != "$acl" ]; then
    msg="logins in $ze ($(tr '\n' ' ' <<<"$logins")) and ACL subjects in zenoh/conf/zenoh.json5 ($(tr '\n' ' ' <<<"$acl")) differ"
    if [ $mode = examples ]; then err "$msg"; else echo "check-env: warning: $msg" >&2; fi
  fi
fi
if [ $mode = local ]; then
  zuid=$(get .env ZENOH_UID 2>/dev/null || true); zuid=${zuid:-1000}
  if [ ! -d zenoh/logs ]; then
    echo "check-env: warning: zenoh/logs is missing; Docker would create it as root and as-zenoh (UID $zuid) could not log (make setup creates it)" >&2
  elif [ "$(stat -c %u zenoh/logs)" != "$zuid" ]; then
    echo "check-env: warning: zenoh/logs is not owned by UID $zuid (ZENOH_UID), so as-zenoh cannot write the message log. Fix: sudo chown $zuid zenoh/logs" >&2
  fi
fi

# --- access logs (and headroom/data): as-dns, as-ingress, as-llm-gw and as-headroom run as LOGS_UID ---
if [ $mode = local ]; then
  luid=$(get .env LOGS_UID 2>/dev/null || true); luid=${luid:-1000}
  for d in dns/logs ingress/logs llm-gw/logs litellm/logs headroom/data; do
    if [ ! -d "$d" ]; then
      echo "check-env: warning: $d is missing; Docker would create it as root (make setup creates it)" >&2
    elif [ "$d" != litellm/logs ] && [ "$(stat -c %u "$d")" != "$luid" ]; then
      echo "check-env: warning: $d is not owned by UID $luid (LOGS_UID), so its container cannot write the access log. Fix: sudo chown $luid $d" >&2
    fi
  done
fi

# --- squid/conf/squid.conf is your copy: the Headroom rules arrived later in the example ---
if [ $mode = local ] && [ -f squid/conf/squid.conf ] && ! grep -qE '^[[:space:]]*http_access allow headroom_leg headroom_src' squid/conf/squid.conf; then
  echo "check-env: warning: squid/conf/squid.conf has no headroom_leg rules, so as-headroom cannot download its models; take them over: diff -u squid/conf/squid.conf squid/conf/squid.conf.example" >&2
fi

# --- dns/local.d: a forward to anything but Docker's DNS reopens DNS as a way out ---
for f in dns/local.d/*.conf; do
  [ -f "$f" ] || continue
  if grep -vE '^[[:space:]]*#' "$f" | grep -E '(^|[[:space:]])forward[[:space:]]' | grep -vqE 'forward[[:space:]]+[^[:space:]]+[[:space:]]+127\.0\.0\.11[[:space:]]*$'; then
    echo "check-env: warning: $f forwards queries out of as-net-blind (agents can tunnel data through DNS)" >&2
  fi
done

# --- addresses live only in .env and squid/conf/lan.hosts; everything else uses names ---
ipv4='([0-9]{1,3}\.){3}[0-9]{1,3}'
for f in "${present[@]}" proxy.env docker-compose.yaml compose.hermes-privileged.yaml compose.codex-chatgpt.yaml hermes/config.yaml* hermes/managed.env* opencode/opencode.jsonc* codex/config.toml* codex/config.chatgpt.toml codex/requirements*.toml zenoh/conf/* \
         litellm/litellm-config.yaml litellm/models/*.yaml dns/Corefile ingress/Caddyfile ingress/dashboard.html squid/conf/* \
         claude-main/policy/*; do
  [ -f "$f" ] || continue
  case $f in .env|.env.example|squid/conf/lan.hosts|squid/conf/lan.hosts.example) continue ;; esac
  while IFS=: read -r n line; do
    line=${line%%[[:space:]]#*}
    if grep -oE "$ipv4" <<<"$line" | grep -vqE '^(127\.|0\.0\.0\.0$)'; then
      err "$f:$n: literal IP address; use a *.as.internal name (LAN hosts: squid/conf/lan.hosts)"
    fi
  done < <(grep -nvE '^[[:space:]]*(#|//|$)' "$f" || true)
done

[ "$fail" = 0 ] && echo "check-env: $mode files OK"
exit "$fail"
