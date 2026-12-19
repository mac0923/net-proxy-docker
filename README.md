# mihomo + MetaCubeXD Docker

Run `mihomo` and `MetaCubeXD` with Docker Compose to provide a local-only (`127.0.0.1`), rule-based proxy for apps on this machine without enabling the OS system proxy. Includes hourly subscription refresh and automatic daily rule-set updates.

## Quick Start

```bash
cp .env.example .env
cp mihomo/config.example.yaml mihomo/config.yaml
```

Edit `.env` with your subscription URLs, and update `mihomo/config.yaml` with a strong API `secret` and your provider names, then run:

```bash
./proxy.sh refresh
./proxy.sh refresh-rules
./proxy.sh up
```

Open the dashboard and select an outbound node in the `PROXY` group:

```text
http://127.0.0.1:28080
```

## Commands

```bash
./proxy.sh up           # start services
./proxy.sh stop         # stop services
./proxy.sh down         # remove containers
./proxy.sh refresh        # refresh providers and reload mihomo
./proxy.sh refresh-rules  # pre-download or refresh .mrs rule-sets and reload mihomo
./proxy.sh add-sub <name> <url>  # add a subscription provider and reload mihomo
./proxy.sh remove-sub <name>     # remove a subscription provider and reload mihomo
./proxy.sh list-subs             # list configured subscription providers
./proxy.sh reload       # reload mihomo
./proxy.sh logs         # show compose logs
./proxy.sh ps           # show status
./proxy.sh upgrade      # pull images and recreate services
./proxy.sh clean        # remove stopped project containers and dangling images
./proxy.sh reset-cache  # reset mihomo cache.db
```

## Configuration

`.env` example:

```bash
PROVIDER_LIST="provider1"
PROVIDER1_SUB_URL="..."
SUB_UA="ClashforWindows/0.20.39"
```

Optional local fallback config:

```bash
cp scripts/provider-refresh.conf.example scripts/provider-refresh.conf
```

Config priority: runtime environment variables > `.env` > `scripts/provider-refresh.conf`.

Local runtime files (`.env`, `scripts/provider-refresh.conf`, `mihomo/config.yaml`, `mihomo/providers/*.yaml`, `mihomo/ruleset/*.mrs`) are ignored by Git so secrets and subscriptions are never tracked.

Add or remove a subscription provider:

```bash
./proxy.sh add-sub <name> <url>   # add provider, download it, and reload mihomo
./proxy.sh remove-sub <name>      # remove provider config, settings, and cached file
./proxy.sh list-subs              # list providers with URL/file status
```

`add-sub` updates `mihomo/config.yaml` (`proxy-providers`, a selectable group, and the `PROXY` group list), writes `<NAME>_SUB_URL` and `PROVIDER_LIST` to the active settings file (`scripts/provider-refresh.conf`, or `.env` when it is non-empty), then downloads the provider and reloads mihomo. Rules are global, so all routing rules apply to the new provider automatically. `remove-sub` reverses these changes and rolls back if the reload fails.

## Ports & Security

All host ports are bound to `127.0.0.1` for local apps only:

- MetaCubeXD: `http://127.0.0.1:28080`
- mihomo API: `http://127.0.0.1:9090`
- mixed proxy (HTTP + SOCKS5): `127.0.0.1:7990`
- HTTP proxy: `127.0.0.1:7991`
- SOCKS5 proxy: `127.0.0.1:7992`

Security defaults:

- Mihomo API CORS (`external-controller-cors`) only allows `http://localhost:28080` and `http://127.0.0.1:28080`.
- `provider-refresh-cron` mounts the repository read-only (`:ro`) and only has write access to `mihomo/providers/` (`:rw`).

## Routing Rules & DNS

`mihomo` runs in `rule` mode (whitelist strategy) using official `MetaCubeX/meta-rules-dat` `.mrs` binary rule-sets, cached in `mihomo/ruleset/` and auto-updated every 24 hours (`interval: 86400`) via `PROXY`:

1. **Private / LAN** (`private-domain`, `private-ip`) → `DIRECT`
2. **AI, Code Agents & Google** → `PROXY` (evaluated before CN rules):
   - Explicit domains for **Claude / Anthropic**, **GPT / OpenAI / Codex**, **Gemini / Antigravity / Google**, **Grok / Grok Build (xAI + Cursor)**, and **Muse (Meta AI)**
   - Official `category-ai-!cn` and `google` `.mrs` rule-sets
3. **China Mainland** (`cn-domain`, `cn-ip`) → `DIRECT`
4. **Fallback (`MATCH`)** → `PROXY`

DNS behavior:

- Proxy node hostnames and direct (`private-domain`, `cn-domain`) lookups use local Docker/host DNS (`127.0.0.11`).
- Non-CN lookups use encrypted DoH (`1.1.1.1`, `8.8.8.8`) over `PROXY`.

You can inspect or manually refresh rule-sets in MetaCubeXD under **Rules → Rule Providers**. Reload after editing `mihomo/config.yaml`:

```bash
./proxy.sh reload
```

## Scheduled Refresh & Versions

All containers use the `America/New_York` timezone, including daylight saving
time, and English environment settings (`LANG`/`LC_ALL=en_US.UTF-8`,
`LANGUAGE=en_US:en`). Scheduled refresh runs according to New York time.
The dashboard is built from the latest upstream image with `tzdata` added.
Its display language is a separate browser preference in the language menu;
select English there when using a new browser or dashboard URL.

The pinned Mihomo version is `v1.19.34`; the refresh container uses Alpine
`3.24.4`. Update pinned versions in Compose/the Dockerfile for future releases,
then run `./proxy.sh upgrade`. This also refreshes the dashboard's latest image.

`./proxy.sh up` starts `provider-refresh-cron`, which automatically refreshes all configured subscription providers on container startup and then every hour:

- Attempts a fast direct download first, then automatically falls back to `http://mihomo:7990`.
- Validates that the downloaded file is non-empty, non-HTML, and contains a valid `proxies:` section before overwriting the existing provider file.
- Hot-reloads `mihomo` via its controller API.

```bash
docker logs -f provider-refresh-cron
```

## OrbStack

If Reality nodes fail in containers but work on the host client, check the OrbStack network proxy:

```bash
orbctl config set network_proxy none
orbctl stop
orbctl start
```

## Files

- `docker-compose.yml`: service orchestration
- `proxy.sh`: command entrypoint
- `mihomo/config.example.yaml`: mihomo config template (copy to `mihomo/config.yaml`)
- `scripts/provider-refresh.sh`: provider refresh script with proxy fallback and content validation
- `scripts/provider-manage.sh`: add / remove / list subscription providers
- `scripts/ruleset-refresh.sh`: rule-set pre-download / manual refresh script
- `scripts/provider-refresh.cron`: hourly scheduled refresh
- `docker/provider-refresh-cron/Dockerfile`: cron container image
- `docker/metacubexd/Dockerfile`: dashboard image with timezone data

## Note

Follow local laws and service terms.
