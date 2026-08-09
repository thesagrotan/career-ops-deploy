# career-ops deployment wrapper (Coolify · OCI A1.Flex ARM64)

Single-container wrapper that runs **career-ops web** (port `4317`) and
**opencode web** (port `4096`) on one OCI `VM.Standard.A1.Flex` instance via
Coolify. Both services share one persistent workspace, so CVs, pipeline data,
reports and opencode's auth/sessions survive redeploys.

## Deviations from the plan

These are intentional and verified against the code:

1. **Base image is `mcr.microsoft.com/playwright:v1.62.1-jammy`, not `v1.55.0-jammy`.**
   career-ops pins `playwright@1.62.1` and the web app drives Chromium via
   `playwright-core`. The base image must bundle the matching Chromium
   revision (1.62.1 → `chromium-1234`; the 1.55.0 image ships an older
   revision, so the browser-driven apply/scan flows would fail to launch).
   Override with the `PLAYWRIGHT_IMAGE` build arg if you disagree.
2. **The npm `opencode-ai` wrapper installs a binary named `opencode`**, so the
   supervisor runs `opencode serve --port 4096 --hostname 0.0.0.0` (headless —
   it serves the web UI without trying to open a local browser; `NO_OPEN=1` is
   kept as a belt-and-suspenders guard).
3. **opencode's state is redirected into the volume** via `XDG_DATA_HOME`,
   `XDG_CONFIG_HOME`, `XDG_CACHE_HOME`, `XDG_STATE_HOME` (defaulting under
   `/data/career-ops/.xdg`). This persists `auth.json` (your API keys) and
   sessions across redeploys.
4. **`opencode serve` runs with `OPENCODE_TEST_HOME=$(dirname "$WORKSPACE")`**
   (e.g. `/data` for `/data/career-ops`) so opencode web's "Add project"
   folder picker lists the workspace folder instead of starting in the empty
   root user's `/root` home, where name search was scoped and the workspace
   folder could not be selected ("No folders found").
5. **`opencode-ai` is pinned to `1.15.3`.** Versions `1.16.0` through `1.18.15`
   broke the web UI's "Add project" folder picker: its directory search calls
   `/find/file?dirs=true` (dropping `type=directory`), which those servers
   resolve to a file search, so the picker shows files instead of folders and
   the workspace folder can't be selected. `1.15.3` is the last version where
   the picker works. Override with `--build-arg OPENCODE_VERSION` if you need
   newer, but verify the picker still works first.

## Repository layout

| File                | Purpose                                                            |
|---------------------|--------------------------------------------------------------------|
| `Dockerfile`        | Playwright base + tini + `opencode-ai`; entrypoint is `start.sh`   |
| `start.sh`          | Provision workspace → npm install → build web → supervise services |
| `docker-compose.yml`| Local / pre-deploy test harness (same layout as Coolify)           |
| `.env.example`      | Env template for local testing                                     |

## Phase 2 — Coolify resource

1. Create project `career-ops-stack` with a `production` environment.
2. Add an application of type **Public Repository** pointing at this repo.
3. **Storage (critical):** attach a persistent volume mounted at
   `/data/career-ops`. This is where the checkout, `node_modules`, the web
   build, career data and opencode state live. Never let it point at a
   container-temporary path.
   - Watch Coolify's permissions: the container runs as root and writes
     everything under the volume, so root-owned files are expected.
4. Set **Build Pack** to `Dockerfile` (default). It will pull the ARM64 image
   and run the build on the A1 instance.

## Phase 3 — Environment variables

Mandatory:

| Variable | Value | Why |
|----------|-------|-----|
| `OPENCODE_SERVER_PASSWORD` | `<strong password>` | Basic auth for the opencode web UI (username defaults to `opencode`). Without it opencode warns the server is unsecured. |
| `NO_OPEN` | `1` | Prevent any local-browser launch (headless server). |
| `HOST` | `0.0.0.0` | Bind both services on all interfaces for the Coolify proxy. |

At least one AI key (opencode reads them from the environment):

`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`, … (any provider from
models.dev works).

Optional tuning:

| Variable | Default | Notes |
|----------|---------|-------|
| `CAREER_OPS_REPO` | `https://github.com/santifer/career-ops.git` | Public upstream that ships the `web/` folder. Point at a private fork (with a deploy token) if you want personal data cloned in. |
| `CAREER_OPS_BRANCH` | `main` | |
| `AUTO_UPDATE` | `1` | `git pull --ff-only` on every boot. |
| `UI_PORT` / `OPENCODE_PORT` | `4317` / `4096` | |
| `FORCE_NPM_INSTALL` | `0` | Re-run `npm install` on boot. |
| `BUILD_ALWAYS` | `0` | Re-run `next build` on boot. |
| `GIT_NAME` / `GIT_EMAIL` | bot identity | Used for commits opencode creates in the workspace. |

## Phase 4 — Domains

In the application's **Domains** tab, add two domains on the same container:

- `https://career.yourdomain.com` → **Port 4317** (career dashboard)
- `https://opencode.yourdomain.com` → **Port 4096** (opencode web)

Coolify's proxy handles HTTPS/SSL. **Note:** the career dashboard has no
built-in auth — if it's reachable from the internet, add Coolify Basic Auth
for that domain or restrict by IP.

## Phase 5 — Deploy & operate

1. Click **Deploy**. First boot is slow on purpose: it clones the repo into
   the volume, runs `npm install` (native modules compile for the Ampere CPU),
   and runs `next build`. The A1's OCPUs make this fast.
2. Reboots afterwards are quick: installs and builds are skipped while
   up-to-date.
3. Access:
   - Career dashboard at your first subdomain.
   - opencode web at your second subdomain (sign in with
     `OPENCODE_SERVER_PASSWORD`).
   - Coolify **Terminal** for one-off CLI work — cwd is `/data/career-ops`.
     For example: `opencode auth login` to add providers interactively.

## Local testing (macOS/ARM or the A1)

```bash
cp .env.example .env     # set OPENCODE_SERVER_PASSWORD + at least one API key
docker compose up -d --build
open http://localhost:4317
open http://localhost:4096
```

First run clones + installs + builds into the `career-ops-data` volume.
