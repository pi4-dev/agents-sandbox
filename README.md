# agents-sandbox

Docker Compose homelab for AI coding agents with a shared LiteLLM API, an HTTPS-inspecting Squid proxy and network namespace firewall sidecars.

> **Status: experimental homelab, not a security boundary.** What the controls do and do not cover: [Security model](#security-model).

## Components

| Component | Profile | Purpose |
| --- | --- | --- |
| `as-claude-main`, `as-claude-net` | `claude` | Claude Code agent and its network-namespace firewall |
| `as-claude-bridge`, `as-claude-bridge-net` | `bridge` | OpenAI-compatible bridge (Claude Agent SDK, subscription login) for LiteLLM's `claude-sub` model, independent of the agent: own image with the code read-only, env, directories and firewall (`:9090` from LiteLLM only) ([details](docs/CLAUDE_BRIDGE.md)) |
| `as-claude-qwen`, `as-claude-qwen-net` | `qwen` | Claude Code on a LiteLLM model (`CLAUDE_QWEN_MODEL`), like Hermes: LiteLLM through `as-llm-gw` with its own key, on the message bus |
| `as-opencode`, `as-opencode-net` | `opencode` | [opencode](https://opencode.ai) (V2) on a LiteLLM model, like Claude on Qwen: LiteLLM through `as-llm-gw` with its own key, its configuration read-only in opencode's managed scope, on the message bus ([details](#opencode-as-opencode)) |
| `as-codex`, `as-codex-net` | `codex` | [Codex CLI](https://github.com/openai/codex) on a LiteLLM model, like opencode: the Responses API through `as-llm-gw` with its own key, no OpenAI login, its provider and limits read-only in `/etc/codex/requirements.toml`, on the message bus; opt-in: your ChatGPT subscription instead ([details](#codex-as-codex)) |
| `as-hermes`, `as-hermes-net` | `hermes` | Hermes Agent and its network-namespace firewall |
| `as-netshoot`, `as-netshoot-net` | `debug` | Network diagnostics: reaches everything in `as-net-blind` on any port and by ping, the sidecar-protected containers included (they admit it with `ALLOW_IN any::netshoot.as.internal`); nothing can connect to it |
| `as-squid` | core | Central HTTPS proxy and TLS inspection; the only way out of `as-net-blind` |
| `as-ingress` | core | Reverse proxy (Caddy) for the GUIs, with a dashboard of links to them (`:80`); the only way into `as-net-blind` |
| `as-dns` | core | Internal DNS (CoreDNS): only `*.as.internal`, no recursion, every query logged |
| `as-litellm` | core | Shared API routing to LLM models |
| `as-litellm-keys` | core | One-shot job: registers the pre-generated client keys in LiteLLM |
| `as-zenoh` | `claude`, `qwen`, `hermes`, `opencode`, `codex` | Message bus of the agents (Zenoh router, `zenoh.as.internal:7447`): a login and an ACL per system, every message logged to `zenoh/logs/` on the host |
| `as-llm-gw` | core | The agents' way to LiteLLM (Caddy, `llm.as.internal:4000`): only the client-key routes, without the response headers that describe the upstream; chat and messages through `as-headroom` |
| `as-headroom` | `headroom` | Context compression ([Headroom](https://github.com/headroomlabs-ai/headroom)) between `as-llm-gw` and LiteLLM: tool outputs, logs, JSON and history shrink before they reach the model; Hugging Face models through its own Squid leg |
| `as-litellm-db` | core | PostgreSQL on a Docker `internal` network |
| `as-open-webui` | `webui` | Web UI for models |

## Repository layout

```text
docker-compose.yaml            Compose topology and network definitions
compose.hermes-privileged.yaml Opt-in full-trust (privileged) mode for Hermes
compose.codex-chatgpt.yaml     Opt-in: Codex on your ChatGPT subscription instead of LiteLLM
.env.example                   All addressing and optional overrides (copy to .env)
proxy.env                      Agent proxy variables (by name)
Makefile                       Shortcuts (`make` lists them): setup, check, up/down, logs, agent sessions, tests
gen-secrets.sh                 Create env files from the examples, fill generated CHANGE_ME_* values
check-env.sh                   Placeholders, values that must match, no IPs outside .env
dns/                           CoreDNS config (Corefile), your additions (local.d/*.conf, git-ignored), image (Dockerfile, run.sh), query log (logs/)
ingress/                       as-ingress config (Caddyfile), its dashboard template, access log (logs/)
claude-main/                   Claude agent image, policy and environment example
claude-qwen/                   Claude Code on a LiteLLM model: environment example, CLAUDE.md (data/: runtime)
opencode/                      opencode: image, managed configuration (opencode.jsonc.example), AGENTS.md, environment example (data/: runtime)
codex/                         Codex: image, requirements (requirements.toml), configuration (config.toml.example), AGENTS.md, environment example (data/: runtime)
claude-bridge/                 Claude bridge: server.mjs, its image and environment example (home/, workspace/: runtime)
hermes/                        Hermes configuration (config.yaml.example), managed settings (managed.env.example), persona (SOUL.md.example), environment example
fw/                            Network namespace firewall rules (fw.sh)
litellm/                       LiteLLM settings (litellm-config.yaml), models (models/*.yaml, all loaded by run.sh), database config, access log config (logging.json) and log (logs/)
headroom/                      as-headroom: token (headroom.env.example), workspace and model cache (data/: runtime)
llm-gw/                        as-llm-gw config (Caddyfile): the agents' routes to LiteLLM; access log (logs/)
zenoh/                         as-zenoh: router config and start script (conf/), logins (zenoh.env.example), message log (logs/)
open-webui/                    Web UI environment example
squid/                         Proxy image, entrypoint, error pages
squid/conf/                    squid.conf, the allow/deny lists and LAN hosts: tracked as *.example, your copies beside them
ssl/                           CA creation script (no CA private key committed)
tests/                         Compose, DNS, Squid ACL, firewall and secret checks
docs/                          Bridge and network (edge router) guides, topology
AGENTS.md                      Contribution and agent-work instructions
```

## Architecture notes

![agents-sandbox topology: as-net-blind behind as-ingress and as-squid, firewall sidecars, LiteLLM's own leg to Squid](docs/topology.svg)

In short:

```text
 LAN ──► as-ingress :80 :8080 :4000 :9119 ───────┐          ┌── as-squid ──► internet (allowlist)
         (VLAN leg, INGRESS_IP)                  │          │   (VLAN leg, PROXY_IP)
                                                 ▼          │
   as-net-blind (internal, no route out):  open-webui  litellm  llm-gw  zenoh  hermes  claude  claude-bridge  netshoot  as-dns
                                                    │       (hermes ──► llm-gw ──► litellm)
                                   as-net-litellm-egress (internal): LiteLLM <-> Squid only
```

- **`as-net-blind` is a Docker `internal` network: nothing on it has a route out.** Agents, LiteLLM, Open WebUI and `as-dns` live there. The way out is Squid, the way in `as-ingress`; both have a second leg on the VLAN (`macvlan`, parent `VLAN_PARENT`) and do not route between their legs (`ip_forward=0`, CI-tested with an agent that sets its own route). Changing an address or a route inside `as-net-blind` leads nowhere, even with `NET_ADMIN` (privileged Hermes).
- Agent processes share the network namespace of their `as-*-net` sidecars. The sidecar applies default-drop IPv4/IPv6 rules (`fw/fw.sh`) between the containers of `as-net-blind`. Only the sidecar has `NET_ADMIN`.
- **Capabilities and limits.** The sidecars keep only `NET_ADMIN` and `NET_RAW` (iptables). The agents (`as-claude-main`, `as-claude-qwen`, `as-opencode`, `as-codex`) have none at all, `no-new-privileges`, a read-only root filesystem (writable: `/workspace`, `/home/node`, `/tmp`), `init` and limits on memory, processes and CPU (`AGENT_MEM_LIMIT`, `AGENT_PIDS_LIMIT`, `AGENT_CPUS` in `.env`; defaults `4g`, `2048`, `2`, per container). So even a process that became root in an agent container cannot open raw sockets next to the sidecar's rules, and a runaway build stops at its own limits.
  Hermes keeps only what s6-overlay needs to drop to `PUID` (`CHOWN`, `DAC_OVERRIDE`, `FOWNER`, `SETUID`, `SETGID`, `KILL`), with `no-new-privileges` and its own limits (`HERMES_MEM_LIMIT`, `HERMES_PIDS_LIMIT`, `HERMES_CPUS`; `6g`, `4096`, `2`); the agent process runs with none effective. `compose.hermes-privileged.yaml` resets all of this.
- The egress for agents is Squid at `proxy.as.internal:3128` (fixed port). Squid bumps all TLS and decides on the decrypted request (host, URL, method). Denied requests get `403 Blocked by agents-sandbox proxy policy`.
- **Hermes reaches LiteLLM only through `as-llm-gw`** (`llm.as.internal:4000`, `llm-gw/Caddyfile`); its firewall drops `litellm.as.internal`.
  - The gateway forwards only the routes of the client keys (the default `LITELLM_CLIENT_ROUTES`; CI keeps both lists equal). Everything else is a 404 that never reaches LiteLLM: `/openapi.json`, `/redoc`, `/health/*`, `/metrics`, `/.well-known/*`, key and admin routes.
  - It drops the response headers that describe the upstream: `llm_provider-*`, under which LiteLLM forwards every header of the provider (no LiteLLM setting turns that off), and `x-litellm-model-*` (`api_base`, the deployment's real model name and id).
  - Error bodies pass unchanged. Admins (`as-ingress :4000`) and Open WebUI use LiteLLM directly.
- **LiteLLM reaches Squid over its own network** (`as-net-litellm-egress`, `llm-proxy.as.internal`). Squid serves the LLM provider APIs (`llm_api_domains.txt`) and LAN hosts (`lan.hosts`) only on that leg, so the identity is network membership, not an address an agent could forge.
- **Dashboard** at `http://<INGRESS_IP>/` (`:80`, only from `INGRESS_DASHBOARD_ALLOW_FROM`): links to every published GUI, with a dot showing whether your browser reaches its port. Caddy builds the list on each request from the `# @dashboard <name> | <description> | <path>` lines in `ingress/Caddyfile`, so a new site with such a line shows up after `docker compose restart as-ingress`. Every path serves the dashboard; the Caddyfile itself is not served.
- **GUIs through `as-ingress`** on `INGRESS_IP`, one port per GUI: Open WebUI `:8080`, LiteLLM `:4000` (API and `/ui`), Hermes dashboard `:9119` (only from `HERMES_DASHBOARD_ALLOW_FROM`). Caddy listens on its VLAN leg only.
- **Names, not addresses.** Every service is reached by a `*.as.internal` name (`proxy`, `litellm`, `llm`, `headroom`, `zenoh`, `claude-bridge`, `hermes`, `open-webui`, `netshoot`, `dns`, `ingress`, `dev-ws01`). They are Docker network aliases in `docker-compose.yaml`, and Docker assigns the addresses (`BLIND_IP_RANGE`). Fixed addresses are only the VLAN legs (`PROXY_IP`, `INGRESS_IP`) and `DNS_IP`, all in `.env`; LAN hosts are in `squid/conf/lan.hosts`. `check-env.sh` rejects literal IPs anywhere else.
- **`as-dns`** (CoreDNS) asks Docker's embedded DNS for `*.as.internal` and keeps one log of every DNS query in `as-net-blind` (`dns/logs/`, also `docker compose logs as-dns`).
  - Any other name gets NXDOMAIN on the spot. Nothing is forwarded out: `as-dns` sits only on the internal network, where Docker forwards no query to an outside resolver (CI-tested), so DNS cannot carry data out (subdomain tunneling).
  - Internet names are resolved by Squid itself, over its VLAN leg (`SQUID_DNS_UPSTREAM`), and only for requests that passed its ACLs.
  - Agents: `fw.sh` writes the sidecar's `/etc/resolv.conf` (`nameserver DNS_IP`, `search as.internal`), which the agent container shares. It allows DNS only to `as-dns` and blocks Docker's embedded DNS (`127.0.0.11`), so every lookup is logged.
  - LiteLLM, Open WebUI, `as-ingress` and `as-llm-gw` (no sidecar) use `dns: DNS_IP`: Docker's embedded DNS answers the aliases of their networks itself and sends the rest to `as-dns`.
  - Firewall rules take names (`ALLOW_OUT=tcp:llm.as.internal:4000`). `fw.sh` re-resolves them every 30 s (`FW_REFRESH`) and rebuilds the rules when a peer starts, stops or comes back on another address; a name that does not resolve gets no rule.
- Restrict the VLAN legs on the edge router/firewall: [docs/NETWORK.md](docs/NETWORK.md) has the flow matrix, anti-spoofing, example configurations and verification steps.
- Hermes runs **without** `privileged`. Full-trust mode is opt-in:
  `docker compose -f docker-compose.yaml -f compose.hermes-privileged.yaml up -d`.
- Env files use `KEY=value` and Compose interpolation (`${BLIND_SUBNET}`). Use them through Docker Compose, not `docker run --env-file`.

## Setup

1. Read the [security model](#security-model) and its known limitations.
2. Create the env files and generate the secrets, then set the few values only you know:
   ```bash
   ./gen-secrets.sh   # copies the examples, fills every generated CHANGE_ME_* (same name = same value)
   ```
   It lists what is left: the provider keys in `litellm/litellm.env`, e.g.
   `OPENROUTER_API_KEY` (without an OpenRouter account, drop `models/openrouter.yaml`
   from `include:` and the key's line). Then run `./check-env.sh`.
   `CLAUDE_OAI_KEY`, the key between LiteLLM and the Claude bridge, is generated into
   `litellm/litellm.env` and `claude-bridge/claude-bridge.env` (the bridge's environment).
   The Hermes dashboard password goes to `hermes/dashboard-password` and only its hash
   into `hermes/hermes.env`; hashing needs `python3` on the host.
   The LiteLLM keys for Hermes and Open WebUI are generated here too, before LiteLLM
   exists; on start the one-shot `as-litellm-keys` registers exactly those values as
   LiteLLM virtual keys, and Hermes and Open WebUI wait for it. So the stack comes up
   in one `docker compose up`, without creating keys in the UI first.

   `check-env.sh` fails on leftover placeholders (any `CHANGE_ME` spelling and
   `<...>`), a key from `.env.example` missing in `.env`, a `DATABASE_URL`
   that does not match `litellm-db.env`, the LiteLLM master key reused as a client
   key, client keys LiteLLM would reject (`sk-` prefix, 16+ characters) or shared between
   clients, and literal IP addresses outside `.env`/`squid/conf/lan.hosts`. `make up`
   runs it (`make check` alone); run it yourself before a plain `docker compose up`.
3. Adapt addressing and the macvlan parent in `.env`; add LAN hosts LiteLLM talks to
   (e.g. a local LLM server) to `squid/conf/lan.hosts` as `<name>.lan.internal`.
4. The Claude containers run as `node` (UID 1000) and must own their directories
   (`claude-main/data/`, `claude-bridge/`), or the Claude login cannot be saved.
   `make setup` creates them; `check-env.sh` warns about a missing directory or a
   file not owned by UID 1000 and prints the `sudo chown -R 1000:1000 …` to run.
   Hermes runs as `PUID`/`PGID` from `hermes/hermes.env` (default 1000) and must own
   `hermes/data` and `hermes/workspace` the same way, or it cannot write `/workspace`;
   `make setup` creates them and `check-env.sh` checks them against `PUID`. It must
   also read `hermes/managed.env`, or Hermes does not start; `check-env.sh` warns.
5. Create the proxy CA: `ssl/init_ca.sh` (needs `sudo` to hand the key to UID 13).
   `check-env.sh` fails without it ([Proxy CA](#proxy-ca)).
6. Validate: `tests/compose/validate.sh`, then `docker compose config -q` with your real files.
7. Choose what runs: `COMPOSE_PROFILES` in `.env` ([Profiles](#profiles); the example runs
   everything but `debug`). With `qwen`, also set `CLAUDE_QWEN_MODEL` and
   `CLAUDE_QWEN_CONTEXT_TOKENS`; with `opencode`, the model in `opencode/opencode.jsonc`
   ([opencode](#opencode-as-opencode)); with `codex`, the model in `codex/config.toml`
   ([Codex](#codex-as-codex)).
8. Start: `make up` (secrets, directories, `check-env.sh`, `docker compose up -d`, Squid
   reload; all state is kept), then the agent sessions: `make claude` (Claude agent),
   `make qwen` (Claude on Qwen), `make opencode`, `make codex`. `ARGS="..."` replaces a session's default
   arguments, e.g. `make claude ARGS=--resume`. Headless:
   `docker compose exec -T as-claude-main sh -c 'cd /workspace/repo-a && claude -p "Review the changes from the last 24h" --output-format json' > review.json`.
   `make` lists every target (`down`, `ps`, `logs S=…`, `restart S=…`, `shell S=…`, `test`).
9. If you use the Claude bridge, set it up in its own directories and give it its own login ([CLAUDE_BRIDGE.md](docs/CLAUDE_BRIDGE.md), "Setting up the bridge").

### Profiles

The core always runs: `as-squid`, `as-dns`, `as-ingress`, `as-litellm` with its database and
keys job, `as-llm-gw`. Everything else belongs to a [Compose profile](https://docs.docker.com/compose/how-tos/profiles/),
chosen by `COMPOSE_PROFILES` in `.env` (comma-separated, `*` = all):

| Profile | Starts | Without it |
| --- | --- | --- |
| `claude` | `as-claude-main` (Claude agent) | |
| `qwen` | `as-claude-qwen` (Claude on Qwen); needs `CLAUDE_QWEN_MODEL`, `CLAUDE_QWEN_CONTEXT_TOKENS` | its LiteLLM key is not registered |
| `opencode` | `as-opencode`; needs the model in `opencode/opencode.jsonc` | its LiteLLM key is not registered |
| `codex` | `as-codex`; needs the model in `codex/config.toml` | its LiteLLM key is not registered |
| `hermes` | `as-hermes` | its LiteLLM key is not registered |
| `bridge` | `as-claude-bridge` | LiteLLM does not offer `claude-sub` (`litellm/models/claude-local.yaml` has `# @profile bridge`) |
| `headroom` | `as-headroom` | `as-llm-gw` sends chat and messages to LiteLLM directly, uncompressed |
| `webui` | `as-open-webui` | its LiteLLM key is not registered; ingress `:8080` answers 502 |
| `debug` | `as-netshoot` (reaches everything in `as-net-blind`) | off in `.env.example`: only on request |

`as-zenoh` runs with `claude`, `qwen`, `hermes`, `opencode` or `codex`; each agent's firewall sidecar has the
agent's profile.

- **Set profiles in `.env`, not with `--profile`.** Compose passes `COMPOSE_PROFILES` to the
  three core containers that adapt to it (`AS_PROFILES`): LiteLLM skips model files of other
  profiles (`# @profile <name>` in the file), `as-litellm-keys` registers only active clients,
  `as-llm-gw` uses Headroom only with its profile. `--profile` starts the services but
  leaves those three as they were. `docker compose up -d as-netshoot` (a service named on
  the command line) works the same way: it starts, nothing else changes.
- **After a change:** `docker compose up -d` starts what was added and recreates those three.
  It does not stop what you dropped: `docker compose stop <service>` (or `docker compose down`
  and up again).
- **`check-env.sh`** fails on an unknown profile name, a missing `COMPOSE_PROFILES` and, with
  `qwen`, empty Qwen settings; it warns when Hermes' model or `CLAUDE_QWEN_MODEL` comes from
  a profile that is off (e.g. `claude-sub` without `bridge`).
- **Upgrading from before profiles:** add `COMPOSE_PROFILES` to `.env`. What ran before:
  `COMPOSE_PROFILES=claude,qwen,hermes,bridge,headroom,webui,debug`. Without it only the core starts.
- The ingress dashboard (`:80`) lists every GUI; one whose profile is off answers 502.

### Changing addressing

Edit `.env` only (`VLAN_*`, `PROXY_IP`, `INGRESS_IP`, `BLIND_*`, `DNS_IP`, `LLM_EGRESS_SUBNET`, `HEADROOM_EGRESS_SUBNET`, `DB_SUBNET`, `SQUID_LOCALNET_EXTRA`), then `docker compose up -d`. Names, Squid's `localnet`, firewall rules and all clients follow, because everything else uses names. Hosts outside the stack live in `squid/conf/lan.hosts` (after an edit: `squid/reload_squid.sh`).

### Models (LiteLLM)

- **One file per API endpoint** in `litellm/models/`. `litellm/run.sh` (the entrypoint
  of `as-litellm`) builds the config at start: `litellm/litellm-config.yaml` (settings only)
  plus an `include:` of every `litellm/models/*.yaml`. An `include:` block left in your
  `litellm-config.yaml` is ignored (`check-env.sh` warns):
  - `claude-local.yaml`: `claude-sub`, the local Claude bridge;
  - `openrouter.yaml`: OpenRouter examples `openrouter-gpt-oss-20b` and `openrouter-nvidia-nemotron-3.5-lightning:free`.
- **Adding an endpoint and its models:**
  1. a new file, then `docker compose restart as-litellm` (no config edit);
  2. its key in `litellm/litellm.env` (placeholder in the example);
  3. for internet APIs, its host in `squid/conf/llm_api_domains.txt`; for a LAN
     server, a `<name>.lan.internal` line in `squid/conf/lan.hosts`.

  Steps and a template: [litellm/models/README.md](litellm/models/README.md).
- **Provider APIs and LAN hosts are reachable through Squid from LiteLLM's network only**
  (`as-net-litellm-egress`). An agent with someone else's API key cannot send data to
  that provider's account.

### Context compression (`as-headroom`)

[Headroom](https://github.com/headroomlabs-ai/headroom) (`HEADROOM_IMAGE`, default
`ghcr.io/headroomlabs-ai/headroom:0.42.0`) sits between `as-llm-gw` and LiteLLM:

```text
Hermes, Claude on Qwen -> as-llm-gw -> as-headroom:8787 -> as-litellm:4000
                                    \-> as-litellm:4000   (count_tokens, models, completions, responses)
```

- **What goes through it:** `/v1/chat/completions`, `/chat/completions` and `/v1/messages`
  (`@compressed` in `llm-gw/Caddyfile`); not the Responses API (`/v1/responses`, Codex),
  which goes to LiteLLM directly. Headroom compresses tool outputs, JSON, logs and
  history and forwards the request with the client's own LiteLLM key, so keys, routes and
  budgets in LiteLLM stay as they are. Clients that use LiteLLM directly (Open WebUI,
  admins) and the Claude agent (`as-claude-main`, its own Anthropic login) are not
  affected.
- **Settings** (`docker-compose.yaml`): mode `cache` (Headroom's default: earlier turns stay
  byte-identical, so the provider's prompt cache keeps working), no CCR (no
  `headroom_retrieve` tool added to the requests; compression is not reversible by the
  model), no rate limit (LiteLLM's keys have their own), no shared response cache.
- **Access:** Headroom listens on `as-net-blind` only with `HEADROOM_PROXY_TOKEN`
  (`headroom/headroom.env`, generated by `gen-secrets.sh`); only `as-llm-gw` has it and adds
  it as `X-Headroom-Proxy-Token`, after dropping every `X-Headroom-*` header of the client
  (`x-headroom-base-url` would choose Headroom's upstream). Responses lose `x-headroom-*`.
- **Egress:** none of its own (beacon, local telemetry, update check and the Anthropic quota
  poller are off). Its models (Kompress, the content router) and the tiktoken vocabulary
  come from `squid/conf/headroom_domains.txt` (`.huggingface.co`, `.hf.co`,
  `openaipublic.blob.core.windows.net`), read-only, through Squid's leg on
  `as-net-headroom-egress` (`hf-proxy.as.internal`, `HEADROOM_EGRESS_SUBNET`). No agent and
  not LiteLLM can use that list, and Headroom cannot use the agents' or LiteLLM's lists
  through that leg. Downloaded once into `headroom/data/hf`. Without them Headroom falls
  back to rule-based compression.
- **State:** `headroom/data` (owner `LOGS_UID`, `make setup` creates it): workspace and
  model cache. The container is read-only, without capabilities, not root.
- **Savings:** `docker compose logs as-headroom | grep PERF` (tokens before/after per request).
  In tests Headroom 0.42.0 compressed a repetitive tool output on the chat path by about
  half and left the same content on the Anthropic path (`/v1/messages`) unchanged.
- **Like LiteLLM, it has no firewall sidecar:** on `as-net-blind` it could reach other
  services and Squid's agent leg (`proxy.as.internal`, the agents' allowlist).
- **Off:** drop `headroom` from `COMPOSE_PROFILES`, then `docker compose up -d` and
  `docker compose stop as-headroom`: `as-llm-gw` then sends these routes to LiteLLM.
- **Rollback:** in `llm-gw/Caddyfile` point `@compressed` at `litellm.as.internal:4000`
  (or delete the `handle @compressed` block), then `docker compose restart as-llm-gw`.
- **Tests:** `tests/headroom/run-headroom-tests.sh` (gateway, Headroom, real LiteLLM),
  `tests/squid/run-acl-tests.sh` (its Squid leg), `tests/compose/run-blind-tests.sh`.

### LiteLLM keys

- Each client has its own virtual key, alias `hermes`, `open-webui`, `claude-qwen`, `opencode` and `codex`. They are
  not restricted to models or budgets.
- **The keys reach the LLM API only.** Their Allowed Routes are chat and text
  completions, the Anthropic messages API (`/v1/messages`, `/v1/messages/count_tokens`,
  for Claude Code), the Responses API's create call (`/v1/responses`, for Codex; not
  `/v1/responses/<id>` and the other stored-response routes) and the model list
  (`/v1/models`); no embeddings, which no model in `litellm/models` serves.
  - `/model/info`, `/model_group/info`, which show the upstream (`api_base`,
    settings), and all key and admin routes are refused (401/403).
  - `as-litellm-keys` sets the routes on new keys and on registered keys that have
    none (full access, e.g. after an edit in the UI) or still have an earlier default
    list (with embeddings, or without the Responses API); a rotated key keeps them. A list you set in the UI stays.
  - Other routes: `LITELLM_CLIENT_ROUTES` (space-separated) in the environment of
    `as-litellm-keys`. Hermes gets only what the `@client_routes` line of
    `llm-gw/Caddyfile` lists; `validate.sh` checks that line against the default list
    in `litellm/litellm-keys.py`, so change both together.
  - The UI may still show the key type "Default". The list under Allowed Routes
    is what applies. LiteLLM's "AI APIs" type would also allow `/model/info`.
- **To restrict a client,** open the LiteLLM UI from the LAN at `http://<INGRESS_IP>:4000/ui`
  and log in with `LITELLM_MASTER_KEY`.
  Under Virtual Keys, edit the key with that alias (Models, budgets, rate limits).
  `as-litellm-keys` never overwrites those settings.
- **Rotating a key:**
  1. Set its line back to the placeholder (e.g. `LITELLM_API_KEY=CHANGE_ME_LITELLM_KEY_HERMES`).
  2. Run `./gen-secrets.sh`, then `docker compose up -d`.

  `as-litellm-keys` creates the new key with the old key's settings, deletes the old
  one and moves the alias. You can also paste your own `sk-…` value (16+ characters)
  instead of the placeholder.

### Claude on Qwen (`as-claude-qwen`)

Claude Code on a model of LiteLLM, the way Hermes reaches its model:

- `ANTHROPIC_BASE_URL=http://llm.as.internal:4000`: LiteLLM's Anthropic API through
  `as-llm-gw`; its sidecar allows only the gateway and the bus (plus Squid, like every agent).
- `ANTHROPIC_AUTH_TOKEN` in `claude-qwen/claude-qwen.env`: its own LiteLLM key (alias
  `claude-qwen`), generated by `gen-secrets.sh`, registered by `as-litellm-keys`. No
  Anthropic login. Restrict the key to the model in the LiteLLM UI ("To restrict a client").
- Profile `qwen` ([Profiles](#profiles)).
- `CLAUDE_QWEN_MODEL` in `.env`: the `model_name` from `litellm/models/*.yaml`
  (e.g. your Qwen3.8-27B-Claude-Code deployment). Claude Code uses it for every slot
  (main, opus, sonnet, haiku, subagents).
- `CLAUDE_QWEN_CONTEXT_TOKENS` in `.env`: the model's context window in tokens (vLLM
  `max_model_len`), passed as `CLAUDE_CODE_MAX_CONTEXT_TOKENS`. Claude Code does not know
  the model and would otherwise assume 200k (`Model "…" isn't recognized`) and compact at
  the wrong point.
- Own workspace and home (`claude-qwen/data/`), the Claude agent's managed settings
  (`claude-main/policy`), its own `claude-qwen/CLAUDE.md`; on the bus as `claude-qwen`.
- Start a session: `make qwen` (`docker compose exec as-claude-qwen claude`).
- **Effort:** `CLAUDE_CODE_EFFORT_LEVEL=medium` in `docker-compose.yaml`, which overrides
  `/effort` and the settings in the session; change it there and recreate the container.
- **Requests:** LiteLLM (`litellm/litellm-config.yaml`) sends `/v1/messages` to `openai/`
  deployments as chat/completions (`use_chat_completions_url_for_anthropic_messages`), not
  through the Responses API, which an upstream rebuilds on its own (vLLM Qwen then failed
  with `System message must be at the beginning.`). Test: `tests/litellm/run-messages-tests.sh`.

### opencode (`as-opencode`)

[opencode](https://opencode.ai) V2 (`@opencode/cli`, `OPENCODE_VERSION` in `.env`, default
`2.3.2`, baked into `agents-sandbox/opencode`), profile `opencode`, set up like Claude on Qwen:

- **Model:** LiteLLM through `as-llm-gw` (`/v1/chat/completions`, through `as-headroom` with
  its profile), its own LiteLLM key (alias `opencode`, `OPENCODE_LITELLM_KEY` in
  `opencode/opencode.env`, generated by `gen-secrets.sh`). Choose the model in your
  `opencode/opencode.jsonc`: `CHANGE_ME_OPENCODE_MODEL` (three places) becomes a `model_name`
  from `litellm/models/*.yaml`, `limit` its real context window and output limit; then
  `docker compose up -d --force-recreate as-opencode`. `check-env.sh` fails on the
  placeholder and warns about a model LiteLLM does not offer.
- **Configuration the agent cannot change:** `opencode/opencode.jsonc` is mounted read-only
  as `/etc/opencode/opencode.jsonc`, opencode's managed scope, which user and project
  configuration cannot override. Its policies allow no provider but `litellm` (opencode's
  own cloud models are refused, `opencode run -m opencode/...` gives "Model unavailable")
  and no web search; permissions allow everything (the container is the boundary); no
  self-update, no session sharing, no LSP or formatter downloads.
  - Not `integration.*` policies: in 2.3.2 a deny on every integration also removes the
    `litellm` provider ("No model is available").
- **Network:** besides LiteLLM and the bus only through Squid. The only host opencode 2.3.2
  contacted on its own in a test (isolated network, a proxy that logged and refused
  everything) was its model catalog, `models.opencode.ai` (`/experimental/v2.0/api.json`,
  retried often). It is on the allowlist read-only, that file only (`path_domains.txt`,
  `allowed_urls.txt`); `opencode.ai` itself (updates, sharing) is not.
  `OPENCODE_DISABLE_FREE_MODELS=1` and `OPENCODE_DISABLE_AUTOUPDATE=1` (both in the env
  file; found in the binary, not in the docs) hide the cloud models and stop the updater.
- **Sessions:** `make opencode` runs `opencode --standalone` (a private server for the
  session instead of a shared background service); `ARGS` replaces that, e.g.
  `make opencode ARGS='run "…"'`. Sessions, database and logs: `opencode/data/home`
  (`~/.local/share/opencode`). Its instructions: `opencode/AGENTS.md`, read-only at
  `~/.config/opencode/AGENTS.md`.
- **Not exposed:** no `opencode serve` or web UI through `as-ingress`; its server
  authentication is not documented.
- **Your copies after a pull:** an `allowed_urls.txt`/`path_domains.txt` from before
  lacks the catalog lines; `check-env.sh` points at the changed `.example` files.

### Codex (`as-codex`)

[Codex CLI](https://github.com/openai/codex) (`@openai/codex`, `CODEX_VERSION` in `.env`,
default `0.177.4`, baked into `agents-sandbox/codex`), profile `codex`, set up like opencode:

- **Model:** LiteLLM through `as-llm-gw`, over the Responses API (`/v1/responses`; Codex
  0.177 no longer speaks chat/completions), straight to LiteLLM, not through `as-headroom`.
  Its own LiteLLM key (alias `codex`, `CODEX_LITELLM_KEY` in `codex/codex.env`, generated by
  `gen-secrets.sh`). No OpenAI or ChatGPT login, no OpenAI key. Choose the model in your
  `codex/config.toml`: `CHANGE_ME_CODEX_MODEL` becomes a `model_name` from
  `litellm/models/*.yaml`, `model_context_window` its real context window; then
  `docker compose up -d --force-recreate as-codex`. `check-env.sh` fails on the placeholder
  and warns about a model LiteLLM does not offer. Codex warns that it has no metadata for
  the model ("Defaulting to fallback metadata"); that is expected for any non-OpenAI model.
  - The model's server must offer the Responses API itself: LiteLLM v1.110.4 passes
    `/v1/responses` to `openai/`, `hosted_vllm/` and `openrouter/` deployments as is, it
    does not turn it into chat/completions (checked against stand-in servers). vLLM and
    OpenRouter offer it; check yours with a short `make codex ARGS='exec "Say hi"'`. Tested
    through LiteLLM v1.110.4 against a stand-in server: a turn with a tool call (Codex's
    `exec_command`) and its result.
- **What the agent cannot change:** `codex/requirements.toml` (tracked, read-only at
  `/etc/codex/requirements.toml`) holds the only allowed provider, `litellm`, with its
  `base_url` and key variable; neither `~/.codex/config.toml`, a project's `.codex/` nor
  `-c` can point it elsewhere or pick another provider (`Model provider 'openai' is not
  permitted by requirements.toml`). It also forces web search off, forbids remote control
  and browser or computer use, and turns plugins and apps off.
  `codex/config.toml` (your copy, read-only at `/etc/codex/config.toml`) holds the
  defaults: the model, no approvals and no Codex sandbox (the container is the boundary;
  its bubblewrap/Landlock sandbox needs what the container does not grant), no update
  check, no analytics, no feedback upload.
- **Network:** besides LiteLLM and the bus only through Squid. In a test (the real image
  under the stack's flags, a proxy that logged and refused everything) Codex 0.177.4 on its
  own contacted only: OpenAI's curated plugin catalog (`github.com/openai/plugins`,
  `api.github.com/repos/openai/plugins`, then `chatgpt.com`), now off (`[features]` in
  `requirements.toml`), and in the terminal UI its announcement tip
  (`raw.githubusercontent.com/openai/codex/main/announcement_tip.toml`), which Squid
  refuses (`raw.githubusercontent.com` is path-restricted); harmless. `api.openai.com` and
  `chatgpt.com` are not on the allowlist.
- **Sessions:** `make codex` runs `codex --no-daemon`: the terminal UI in-process. Without
  it Codex 0.177 starts a background app-server with remote control, which
  `requirements.toml` forbids, so it stops with "remote control is disabled by managed
  requirements". `ARGS` replaces the default, so keep `--no-daemon`:
  `make codex ARGS='--no-daemon resume --last'`; headless:
  `make codex ARGS='exec "…"'`. Sessions, history and logs: `codex/data/home/.codex`
  (`CODEX_HOME`). Its instructions: `codex/AGENTS.md`, read-only at `~/.codex/AGENTS.md`.
- **Rollback:** drop `codex` from `COMPOSE_PROFILES`, then `docker compose up -d` and
  `docker compose stop as-codex as-codex-net`. Its LiteLLM key stays registered but unused
  (delete it in the LiteLLM UI if you want).

#### Codex on a ChatGPT subscription (opt-in)

`compose.codex-chatgpt.yaml` runs Codex on your ChatGPT plan (Plus, Pro, Business, …)
instead of a LiteLLM model. Off by default.

- **Enable:** in `.env`, `COMPOSE_FILE=docker-compose.yaml:compose.codex-chatgpt.yaml`
  (profile `codex` on; with the Hermes override too, list all three files), then `make up`
  and once `make codex-login`: Codex prints a URL and a code, which you open and enter in
  your own browser (device-code login; nothing reaches the container but the token).
  The login stays in `codex/data/home/.codex/auth.json` and Codex refreshes it. Then
  `make codex` as usual; Codex picks the model of your plan (`/model` to change it).
- **What changes:** Squid opens a second port, 3129 (`SQUID_CODEX_CHATGPT=1`), served only
  on its `as-net-blind` leg. Only on that port does it allow the Codex paths:
  `chatgpt.com/backend-api/codex/` and `/backend-api/wham/` (the model and the account
  check) and `auth.openai.com`'s device-code and token endpoints
  (`squid/conf/codex_chatgpt_*.txt`); telemetry (`analytics-events`, `statsig`,
  `ab.chatgpt.com`), the rest of ChatGPT (conversations, files), `api.openai.com` and path
  tricks (dot segments, `%2e`, `%2f`, `%5c`, `\`) are refused. Of the sidecars only
  `as-codex-net` lets 3129 through, and it no longer reaches `as-llm-gw`.
  `codex/requirements.chatgpt.toml` allows only OpenAI's provider with ChatGPT login (an
  API key is refused: *API key login is disabled*), and keeps web search, remote control,
  browser use, plugins and apps off like the LiteLLM mode. Without the override, 3129 is
  closed and `chatgpt.com` is refused on 3128 as before.
- **Your `squid/conf/squid.conf`** needs the new `include /var/lib/squid/codex.conf` and the
  `codex_*` rules (`diff -u squid/conf/squid.conf squid/conf/squid.conf.example`);
  `./gen-secrets.sh` creates the two lists. `check-env.sh` fails in this mode without the
  include, and skips the LiteLLM model checks.
- **Tested:** `tests/squid/run-acl-tests.sh` (every path above, both ways, and 3129 refused
  on LiteLLM's, Headroom's and any other leg); `tests/compose/validate.sh`. Codex 0.177.4 with
  `config.chatgpt.toml` and a stand-in login, through a logging proxy, contacted only
  `chatgpt.com/backend-api/codex/models` and `/backend-api/wham/*`; device-code login starts at
  `auth.openai.com/api/accounts/deviceauth/usercode`. A real login and a turn on a plan were
  not tested here: if Codex needs a path the list refuses, Squid's `access.log` shows the
  403 (`make logs`), and you can add it to `squid/conf/codex_chatgpt_urls.txt`.
- **Trade-offs:**
  - `chatgpt.com` is a channel to your account: what the agent sends there (code, files it
    read) lands in your OpenAI account, under your plan's data settings, outside LiteLLM's
    logs, keys and budgets.
  - The agent can read its own `auth.json` (an OAuth token for your ChatGPT account) and use
    it with another client, through 3129, on the allowed paths.
  - Squid's port 3129 can be reached by containers on `as-net-blind` without a firewall
    sidecar (LiteLLM, Open WebUI, …), as they reach 3128.
  - Use it for yourself on your own plan; don't share the login or expose this agent to others.
- **Rollback:** remove `compose.codex-chatgpt.yaml` from `COMPOSE_FILE`, then `make up`
  (as-squid, as-codex-net and as-codex are recreated). Delete
  `codex/data/home/.codex/auth.json` to drop the login (and sign out of the device in your
  ChatGPT settings).

### Message bus (Zenoh)

`as-zenoh` runs the Zenoh router (`eclipse/zenoh`, `ZENOH_VERSION`, default `1.10.2`) at
`zenoh.as.internal:7447`, on `as-net-blind` only. Hermes, the Claude agent, Claude on
Qwen, opencode and Codex are on it (`ALLOW_OUT` of their sidecars); the Claude bridge is not.

- **Logins and ACL** (`zenoh/conf/zenoh.json5`): every system logs in with its own user
  (`hermes`, `claude`, `claude-qwen`, `opencode`, `codex`; `_` in `ZENOH_PASSWORD_<NAME>` becomes `-`) and password (`ZENOH_PASSWORD_<NAME>` in `zenoh/zenoh.env` and in the
  system's env file, generated by `gen-secrets.sh`; `check-env.sh` compares them). A
  system may publish, answer queries and hold liveliness tokens only under
  `as/<name>/**`, and read all of `as/**`; everything else is denied. A wrong password,
  no login, or a put under another system's prefix gets nowhere, so a key in the log
  names its sender.
- **Message log:** every put and delete on the bus, one JSON line each, in
  `zenoh/logs/messages-<UTC date>.jsonl` on the host:
  `{"received":"<UTC time>","event":"PUT","sample":{"key":"as/hermes/...","value":...,"encoding":...,"timestamp":...}}`.
  A value sent as `text/plain` or `application/json` is logged as such, anything else
  base64-encoded. Files are never deleted; clean up yourself. Queries and replies are not
  logged. The subscriber is the router's REST plugin on `127.0.0.1` inside the container
  (`zenoh/conf/run.sh`); if the stream ends it reconnects; if the router stops, the container exits and restarts.
- **Clients** (Python, the router's version):
  - the Claude agent: `/opt/zenoh/bin/python` (baked into its image);
  - Hermes: `python3 -m venv /opt/data/zenoh && /opt/data/zenoh/bin/pip install "eclipse-zenoh==$ZENOH_VERSION"`,
    from PyPI through Squid (`pypi.org`, `files.pythonhosted.org`, read-only).

  ```python
  import json, os, zenoh
  user = os.environ["ZENOH_USER"]
  conf = zenoh.Config()
  conf.insert_json5("mode", '"client"')
  conf.insert_json5("connect/endpoints", json.dumps([os.environ["ZENOH_CONNECT"]]))
  conf.insert_json5("transport/auth/usrpwd", json.dumps(
      {"user": user, "password": os.environ[f"ZENOH_PASSWORD_{user.upper()}"]}))
  with zenoh.open(conf) as session:
      session.put(f"as/{user}/chat", "hello", encoding=zenoh.Encoding.TEXT_PLAIN)
  ```
- **A new system** (e.g. `bridge`): a subject, an `own-<name>` rule and a policy in
  `zenoh/conf/zenoh.json5`; `ZENOH_PASSWORD_<NAME>` in `zenoh/zenoh.env`, the system's env
  file and the `GEN` list of `gen-secrets.sh`; `ZENOH_CONNECT`/`ZENOH_USER` in its
  `environment`; `tcp:zenoh.as.internal:7447` in `ALLOW_OUT` of its sidecar. Then
  `docker compose up -d --force-recreate as-zenoh <its sidecar> <it>`.
- `as-zenoh` runs as `ZENOH_UID`:`ZENOH_GID` (default 1000, settable in `.env`), which
  must own `zenoh/logs` (`make setup` creates it, `check-env.sh` checks the owner).
- A new client means a new `alias=ENV_VAR` entry in `LITELLM_CLIENT_KEYS` of
  `as-litellm-keys` and its env file in that service's `env_file`.

### Day-to-day

- **Local configuration is yours.** Git tracks only `squid/conf/*.example`, `hermes/config.yaml.example`, `hermes/managed.env.example`, `hermes/SOUL.md.example`, `opencode/opencode.jsonc.example` and `codex/config.toml.example`; `./gen-secrets.sh` creates `squid/conf/squid.conf`, the lists, `lan.hosts`, `hermes/config.yaml`, `hermes/managed.env`, `hermes/SOUL.md`, `opencode/opencode.jsonc` and `codex/config.toml` from them, and `git pull` never touches your copies. as-dns additions go into `dns/local.d/*.conf`, which the tracked `dns/Corefile` imports ([dns/local.d/README.md](dns/local.d/README.md); no `forward` out of `as-net-blind`).
  - Edit your copies, then run `squid/reload_squid.sh` (validates and reloads without restarting the container).
  - When a pull changes an `.example`, `check-env.sh` and `gen-secrets.sh` warn and print the `diff -u` to review. Take over what you want, then `touch` your copy to mark it reviewed.
  - `squid.conf` carries the policy (SSL bump, GitHub and npm write rules): review its changes in particular.
- **Access logs** on the host, one directory per service:

  | Service | File | What | Kept |
  | --- | --- | --- | --- |
  | `as-squid` | `squid/logs/` | every proxied request, full decrypted URLs | rotated daily, 7 files |
  | `as-dns` | `dns/logs/queries-<UTC date>.log` | every DNS query with its source, errors | one file a day, 7 days |
  | `as-ingress` | `ingress/logs/access.log` | every request to the GUIs: client, port, URI, status (JSON; `Authorization` and cookies redacted) | rolled at 10 MiB, rolled files 7 days |
  | `as-llm-gw` | `llm-gw/logs/access.log` | every request of the agents to LiteLLM, the refused (404) ones included (JSON) | rolled at 10 MiB, rolled files 7 days |
  | `as-litellm` | `litellm/logs/access.log` | every request to LiteLLM: client, request line, status (`litellm/logging.json`), except the healthcheck's `/health/liveliness` (`LITELLM_DISABLE_ACCESS_LOG_PATHS`) | rotated at midnight UTC, 7 files |
  | `as-zenoh` | `zenoh/logs/` | every message on the bus ([Message bus](#message-bus-zenoh)) | never deleted |

  - `as-dns`, `as-ingress` and `as-llm-gw` run as `LOGS_UID`:`LOGS_GID` (default 1000, settable in `.env`), which must own their `logs/` (`make setup` creates them, `check-env.sh` checks the owner). They bind `:53` and `:80` through `net.ipv4.ip_unprivileged_port_start` in their own network namespace. LiteLLM writes as root.
  - `docker compose logs` still shows the DNS queries and LiteLLM's requests; the Caddy access logs are in the files only.
  - Healthchecks stay out of the access logs: LiteLLM's is the only one that makes a request there (Squid's runs `squid -k check`, `as-zenoh`'s checks its processes; `as-dns`, `as-ingress` and `as-llm-gw` have none).
  - `as-dns` is built from `dns/` (`dns/Dockerfile`): the CoreDNS binary of `COREDNS_IMAGE` on Alpine, because the official image has no shell and CoreDNS logs to stdout only. `dns/run.sh` copies the stream into the files.
- Bridge logs: `docker compose logs as-claude-bridge`.
- **Hermes model:** change it in `hermes/config.yaml` (`model.default`, a `model_name` from `litellm/models/*.yaml`), then `docker compose up -d --force-recreate as-hermes`.
  - The dashboard cannot save model changes ("Failed to save model assignment"): Compose mounts `config.yaml` as a single read-only file. Hermes saves by writing a temporary file and renaming it over the original, which a single-file mount does not allow even read-write.
  - The read-only mount is deliberate: the agent (YOLO mode) cannot rewrite its own provider settings.
- **Hermes settings the agent cannot change by editing its `.env`:** Hermes loads `/opt/data/.env` (`hermes/data/.env`, writable by the agent) over the container environment, so `hermes/hermes.env` cannot pin a value. Two files win over it:
  - `hermes/config.yaml` (read-only) for what the gateway takes from it, e.g. `security.redact_secrets: true`;
  - `hermes/managed.env`, mounted read-only as Hermes' managed scope (`/etc/hermes/.env`) and loaded last on every reload of its env: `HERMES_WRITE_SAFE_ROOT=/opt/data:/workspace` (`write_file`/`patch` only in the read-write mounts; the image default is `/opt/data` alone), `HERMES_ALLOW_PRIVATE_URLS=false`, `HERMES_ENABLE_PROJECT_PLUGINS=false`, an empty `HERMES_EPHEMERAL_SYSTEM_PROMPT` and `HERMES_PREFILL_MESSAGES_FILE` (no prompt text from `.env`), `HERMES_HOME=/opt/data` (where the read-only `config.yaml` and `SOUL.md` are; Hermes profiles do not work with it) and `HERMES_IGNORE_RULES=false` (`SOUL.md`, memory and skills stay in the prompt). No secrets in it: Hermes, and therefore the agent, reads it.
  - After an edit: `docker compose up -d --force-recreate as-hermes`. `docker exec as-hermes hermes doctor` then reports `Managed scope active: … env key(s) pinned by /etc/hermes`; a line `managed dir set via HERMES_MANAGED_DIR` means the scope was redirected (see [Security model](#security-model)).
- **Hermes dashboard login:** user `HERMES_DASHBOARD_BASIC_AUTH_USERNAME` from `hermes/hermes.env`, password in `hermes/dashboard-password` (host only; no container mounts it). The container gets only the password's scrypt hash and no static session secret, so you log in again after each restart of `as-hermes`.
  - New password: set `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH=CHANGE_ME_HERMES_DASHBOARD_PASSWORD_HASH` in `hermes/hermes.env`, run `./gen-secrets.sh`, then `docker compose up -d --force-recreate as-hermes`.
  - The hash stays in single quotes: Compose expands the `$` in it otherwise. `check-env.sh` checks the quoting and the format.
  - An older `hermes.env` with `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD` and `HERMES_DASHBOARD_BASIC_AUTH_SECRET`: replace both lines with the placeholder line above and run `./gen-secrets.sh`. `check-env.sh` warns until then, and fails while the plaintext password and the hash are both set (the plaintext wins).
- **Hermes trusts the proxy CA.** Squid bumps all TLS, so at every start an s6 hook (`hermes/ca-trust.sh` as `/etc/cont-init.d/00-proxy-ca`, run as root before Hermes) adds `ssl/squid-ca.crt` to the system store: curl, git, OpenSSL and Hermes' own clients (truststore) use it. `SSL_CERT_FILE` and `REQUESTS_CA_BUNDLE` (the system bundle) cover Python libraries with their own bundle (certifi: requests, httpx, pip in a venv), `NODE_EXTRA_CA_CERTS` covers Node; the terminal passes them on.
  - After a new CA: see [Proxy CA](#proxy-ca).
  - Not covered: a Chromium that Hermes installs for its browser tool reads its own certificate database (NSS).
- **Hermes persona:** `hermes/SOUL.md`, mounted read-only at `/opt/data/SOUL.md`, so neither the agent nor the dashboard can rewrite it. Edit it on the host, then `docker compose up -d --force-recreate as-hermes`: an editor that replaces the file leaves the container on the old copy.
  - Keep text of your own in it beyond the image's default persona (the example's "This environment" section). Hermes rewrites an unedited default or an old template in place; on a read-only file that stops it from starting.
  - The persona used before stays in `hermes/data/SOUL.md`, hidden by the mount; `gen-secrets.sh` points at it when it creates `hermes/SOUL.md`.
- DNS queries (agents, LiteLLM, Open WebUI): `dns/logs/` (7 days) or `docker compose logs as-dns` (10 × 10 MB kept). A query for an external name from an agent is worth a look.
- Pin versions with `CLAUDE_CODE_VERSION` and the `*_IMAGE` variables in `.env`.
- **Tools in the Claude agents** go into `claude-main/Dockerfile` (`docker compose up -d` rebuilds): the root filesystem is read-only and root in the container has no capabilities, so `docker compose exec -u root … apt-get install` no longer works. `pip install --user` and `npm` caches land in `/home/node`.
- **Limits hit:** a container at `AGENT_MEM_LIMIT` loses processes to the OOM killer (`docker inspect -f '{{.State.OOMKilled}}' as-claude-main`), one at `AGENT_PIDS_LIMIT` gets `fork: Resource temporarily unavailable`. Raise the value in `.env`, then `docker compose up -d`.

### Proxy CA

Squid bumps all TLS with the CA from `ssl/init_ca.sh`: `ssl/squid-ca.key` (UID 13, mode
400, Squid only) and `ssl/squid-ca.crt` (valid 10 years).

- **Mounted, never created by Docker.** Every mount of the CA has `create_host_path: false`
  (`validate.sh` checks it). Without the files a container does not start, instead of
  Docker creating root-owned directories in their place and the stack coming up with TLS
  broken.
- **`check-env.sh`** (run by `make up`) fails on a missing CA, a directory in its
  place, a certificate that is not PEM or has expired, and a key readable by group or
  others; it warns 30 days before expiry, about a key not owned by UID 13 and a
  certificate that is not world-readable.
- **Rotation:** `ssl/init_ca.sh --force`, then
  `docker compose up -d --build --force-recreate`. Squid, LiteLLM, Headroom, Hermes and
  netshoot mount the CA, the Claude images (agent, Claude on Qwen, bridge) bake it in, so
  all of them need the new one; the command also ends the running agent sessions. Logins
  in the agents' homes stay.
- **A directory left from before** (`ssl/squid-ca.crt/`, owned by root): `sudo rm -r` it,
  then `ssl/init_ca.sh`. The script refuses to run over a directory.

### Firewall drop logs (`FW_LOG`)

The sidecars with `FW_LOG: 1` log dropped packets with the iptables `LOG` target
(prefixes `fw-drop-in:` and `fw-drop-out:`, at most 10 per minute each). The kernel
**ignores `LOG` inside a container's network namespace** unless it is allowed on the host:

```bash
sudo sysctl -w net.netfilter.nf_log_all_netns=1
echo 'net.netfilter.nf_log_all_netns = 1' | sudo tee /etc/sysctl.d/90-agents-sandbox.conf
```

The second line keeps it after a reboot.

**Where to set it:** on the machine whose kernel runs the containers. The setting
exists only in the kernel's initial network namespace, so a container cannot set it.

| Docker runs on | Set it on | Logs appear in |
| --- | --- | --- |
| bare metal | the Docker host | the Docker host: `journalctl -k` / `dmesg` |
| a Proxmox **VM** (KVM) | the Docker host, i.e. inside the VM (it has its own kernel); nothing on Proxmox | the VM |
| a Proxmox **LXC** container | the **Proxmox host** (LXC shares its kernel and is itself a non-initial namespace) | the Proxmox host, not the LXC |

Read them with `journalctl -k | grep fw-drop` (or `dmesg | grep fw-drop`) there.

- **Trade-off:** the setting lets every network namespace on that kernel write
  to the kernel log, including containers that are not part of this stack. A
  container with `NET_ADMIN` (e.g. privileged Hermes) could add its own `LOG`
  rules and flood the log. The sidecars rate-limit their own rules.
- **Without it,** the firewall drops the same packets; only the log lines are missing.

## Security model

Principles:

1. **Container policy is not prompt policy.** Deny rules for agent tools
   (`managed-settings.json`) do not replace Linux filesystem permissions.
2. **Proxy settings are not enforcement.** A process can ignore `HTTP(S)_PROXY`;
   the sidecars and `as-net-blind` block every other way out.
3. **Privilege escalation defeats in-namespace controls.** A privileged agent
   (`compose.hermes-privileged.yaml`) can change the firewall of its namespace;
   it still has no route out of `as-net-blind`.
4. **macvlan exposes services to the physical network.** Only Squid and
   `as-ingress` are on it; restrict them on the router ([NETWORK.md](docs/NETWORK.md)).
5. **Secrets stay outside Git.** No private CA keys, API keys, session files,
   workspaces or local `.env` files.

Known limitations:

- **Agents can read their own secrets.** The deny rules for `.env` and similar are
  Claude Code tool permissions; with `--dangerously-skip-permissions`, `cat` through
  Bash still works. Only separate UIDs or mounts would stop that. The bridge keeps
  `CLAUDE_OAI_KEY` out of its Claude Code process.
- **Allowed hosts are channels.** `api.anthropic.com` and `claude.ai` allow every
  path and method, so a prompt-injected agent with someone else's API key can
  upload data to that account. The GitHub rules restrict URLs and methods but are
  not a complete exfiltration boundary. GET query strings to allowed hosts are a
  smaller channel.
- **Allowed hosts can tell an agent the stack's public IP.** Cloudflare's `/cdn-cgi/`
  on every host behind it (`/cdn-cgi/trace` answers `ip=` with the proxy's address)
  is denied in `squid/conf/denied_urls.txt`, in every spelling Cloudflare decodes
  (`%XX`, `\`, `//`, dot segments; `tests/squid/run-acl-tests.sh`). Squid does not see
  response bodies, so a Cloudflare error page that shows the visitor's IP, or any
  allowed service that echoes it, still can.
- **The logs hold what passed.** Squid logs decrypted URLs; the ingress, gateway and
  LiteLLM access logs hold request URIs with their query strings (not bodies), the DNS
  log every name looked up, the bus log every message. Anyone with access to these
  directories on the host can read them.
- **Agent configuration is not enforcement.** opencode's managed scope and Codex's
  `requirements.toml` are read-only, but they bind only that program: the agent can run
  another client (or `curl`) with its LiteLLM key. What holds is the network: its sidecar
  lets it reach only `as-llm-gw`, the bus and Squid, and its key only the client routes.
- **Codex's ChatGPT mode is a channel to your account** (`compose.codex-chatgpt.yaml`, off by
  default): the agent can read its OAuth token and reach the Codex paths of `chatgpt.com`
  on Squid's port 3129; nothing in the stack logs or limits what goes there but Squid's URL
  log ([details](#codex-on-a-chatgpt-subscription-opt-in)).
- **Image tags and `CLAUDE_CODE_VERSION` float** unless you pin them in `.env`.
- **GUIs are plain HTTP.** `as-ingress` serves them without TLS; the Hermes
  dashboard sends basic auth in the clear, and the first Open WebUI signup becomes
  admin. Keep `HERMES_DASHBOARD_ALLOW_FROM` and the router rules narrow.
- **Hermes can change its own settings.** `/opt/data/.env` overrides the container
  environment, and the agent can write it. `hermes/managed.env` and the read-only
  `config.yaml` pin a few keys, but that is configuration, checked inside the gateway
  process the agent runs in:
  - The gateway's `reload.env` RPC loads `/opt/data/.env` into the running gateway
    without the managed layer, so a value the agent wrote there (e.g. a wider
    `HERMES_WRITE_SAFE_ROOT`) applies at once. The pins return when the gateway
    reloads its env, with the managed layer, for the next turn. Any process with Hermes' UID can call it: the gateway's control
    socket and loopback WebSocket check only the peer UID. The agent has used this.
  - A `HERMES_MANAGED_DIR` line in `/opt/data/.env` points Hermes at a managed
    directory the agent controls.
  - `HERMES_WRITE_SAFE_ROOT` limits the file tools, not the terminal.
  - `HERMES_HOME` and `HERMES_IGNORE_RULES` are pinned, so `/opt/data/.env` cannot
    point Hermes at another home (with its own `SOUL.md` and `config.yaml`) or drop
    `SOUL.md` from the prompt, except through `reload.env` for the rest of a turn.
    Its memory and skills in `hermes/data` stay writable.

  The boundary is Hermes' UID and its mounts. On the host it writes only `hermes/data`
  and `hermes/workspace`; in the container, scratch space such as `/tmp` (the image's
  code is not writable for it). Whatever Hermes must not write belongs to root or is
  mounted `:ro`, never to its UID.
- **The agent can use its own dashboard.** The dashboard runs with Hermes' UID, so the
  agent reads what it holds: its environment (`/proc/PID/environ`) and, where the host's
  `kernel.yama.ptrace_scope` is 0, its memory. Hence the password hash and the per-start
  session key instead of a plaintext password and a fixed secret in `hermes.env`. The
  agent reaches the dashboard on `localhost:9119` anyway and can replace its login with
  a line in `/opt/data/.env`: it is the agent's own control plane, with no more rights
  than the agent.
- **The message bus connects the agents.** Hermes and the Claude agent were isolated
  from each other; through `as-zenoh` a prompt injected into one can reach the other, and
  data can cross. The ACL fixes who may write under which key, and the log keeps every
  message, but nothing filters content. Logins travel in plain TCP inside `as-net-blind`;
  each agent can read its own password. A message sent before the log's subscriber is up
  (the first seconds after `as-zenoh` starts) is not logged.
- **PyPI is allowlisted** (read-only, for the bus client): like npm, any package an agent
  installs runs its code in that agent's container.
- **`as-netshoot` reaches everything** in `as-net-blind`, and the sidecars admit it. It runs
  only with the `debug` profile, which `.env.example` leaves off.
  Whoever can `docker exec` already controls every container; the bridge still
  requires `CLAUDE_OAI_KEY`. Nothing can connect to netshoot.
- **`as-dns` has no healthcheck** (a periodic lookup would fill its query log). It fails
  closed: without it, sidecars do not report ready and names do not resolve.
- **Not covered by CI:** Open WebUI, a Claude Code login, Hermes talking to a model,
  a real VLAN, IPv6 on containers.

## Tests

CI (`.github/workflows/checks.yml`) runs these on every push. To run them locally:

```bash
tests/check-no-secrets.sh          # no env files, keys, runtime state or tokens in Git
./check-env.sh --examples          # examples use only CHANGE_ME_* placeholders
tests/compose/validate.sh          # Compose renders; security invariants hold
sudo tests/compose/run-blind-tests.sh  # as-net-blind on real containers: proxy paths, ingress, no escape (needs docker)
tests/dns/run-dns-tests.sh         # as-dns: aliases, no recursion, no leak, logging (needs docker)
tests/litellm/run-keys-tests.sh    # as-litellm-keys against real LiteLLM + PostgreSQL (needs docker)
sudo tests/squid/run-acl-tests.sh  # permitted/blocked requests through squid/conf/*.example (needs squid-openssl);
                                   # pass squid/conf to test your own copies
sudo tests/fw/run-fw-tests.sh      # permitted/blocked traffic through fw.sh in network namespaces
```

AGENTS.md requires both permitted and blocked cases for every firewall or Squid ACL change. Add them to these scripts.
