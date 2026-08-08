# Deployment Plan — Career-Ops Stack on Coolify (OCI A1.Flex ARM64)

Takeover doc for the next developer. **Phase 1 is DONE** (this repository is the
deployment wrapper: `Dockerfile`, `start.sh`, `docker-compose.yml`,
`.env.example`). The remaining work is Coolify configuration on the OCI
`VM.Standard.A1.Flex` instance, then verification.

Read `README.md` in this repo first — it documents the wrapper's behavior and
the three intentional deviations from the original plan (base image version,
the `opencode` binary name, XDG state persistence). This file only covers the
steps that have not been executed yet.

---

## Prerequisites / inventory

- [ ] OCI instance `VM.Standard.A1.Flex` (ARM64) is running (>= 4 OCPU, 24 GB RAM).
- [ ] Coolify is installed and reachable on that instance (or the instance is
      registered as a server in an existing Coolify).
- [ ] A DNS domain is pointed at the instance (e.g. `yourdomain.com`) and
      `career.yourdomain.com` / `opencode.yourdomain.com` will resolve to it.
- [ ] This wrapper repo is pushed to GitHub as a **public** repository (Phase 1
      code is committed; see note in Phase 2 if you need it private).
- [ ] The source repo `santifer/career-ops` is public and includes `web/`
      (verified). If instead you want your private fork cloned, you must make
      the repo accessible to the server (deploy token) and set
      `CAREER_OPS_REPO` (Phase 3).

---

## Phase 2 — Coolify Resource Configuration

1. **Project**: In Coolify, create project `career-ops-stack` with a
   `production` environment.

2. **Application**: Add a resource of type **Public Repository**:
   - Repository: the wrapper repo you pushed in Phase 1.
   - Branch: `main`.
   - Build Pack: `Dockerfile` (Coolify's default). It will build the multi-arch
     image on the A1 host; the build will pull `mcr.microsoft.com/playwright:
     v1.62.1-jammy` (linux/arm64) and install `opencode-ai`.

3. **Storage (CRITICAL)**: create a **persistent volume** and mount it at
   **`/data/career-ops`** (container path). This is the single source of truth
   for everything: the checkout, `node_modules`, the web build, career data
   (`cv.md`, `data/`, `reports/`, `output/`), and opencode's state
   (`~/.xdg/...`).
   - Use a disk-backed volume (Coolify volume or a host directory on the A1's
     boot volume). Do **not** use the container's temporary filesystem.
   - The container runs as root and writes everything under the volume, so
     root-owned files are expected — do not `chown` them away.

4. **Resource settings to check**:
   - Set resource (CPU/RAM) limits consistent with the A1 shape.
   - Ensure `restart_policy` is `always`/`unless-stopped` so the supervisor
     restart loop works.
   - Prefer a name like `career-ops-stack` for the resource so Coolify's
     internal project naming stays clean.

---

## Phase 3 — Environment Variables

Set these in the application's **Environment Variables** tab. Every variable is
read by `start.sh` (see its header block for the full list with defaults).

### Mandatory

| Variable | Value | Why |
|----------|-------|-----|
| `OPENCODE_SERVER_PASSWORD` | `<strong random password>` | Basic auth for the opencode web UI (username defaults to `opencode`). Without it opencode warns the server is unsecured. |
| `NO_OPEN` | `1` | Prevents any local-browser launch inside the headless server. |
| `HOST` | `0.0.0.0` | Bind both services on all interfaces so the Coolify proxy can reach them. |

### AI providers — set at least one

`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`, … (opencode supports
every provider on models.dev; it reads the keys from the environment).

> `start.sh` redirects opencode state into the volume via `XDG_DATA_HOME` etc.,
> so `auth.json` and sessions persist across redeploys. You can also run
> `opencode auth login` interactively in the Coolify Terminal — those creds
> land in the volume too.

### Optional tuning

| Variable | Default | Notes |
|----------|---------|-------|
| `CAREER_OPS_REPO` | `https://github.com/santifer/career-ops.git` | Public upstream that ships `web/`. Point at a private fork (with a deploy token) to clone personal data in. |
| `CAREER_OPS_BRANCH` | `main` | |
| `AUTO_UPDATE` | `1` | `git pull --ff-only` on every container boot. |
| `UI_PORT` | `4317` | Career dashboard port. |
| `OPENCODE_PORT` | `4096` | opencode port. |
| `FORCE_NPM_INSTALL` | `0` | Force `npm install` on boot (after a bad `git pull`, etc.). |
| `BUILD_ALWAYS` | `0` | Force `next build` on boot. |
| `GIT_NAME` / `GIT_EMAIL` | bot identity | Commits opencode creates in the workspace. |

---

## Phase 4 — Networking & Domains

In the application's **Domains** tab, add **two** domains pointing at the
**same** container/ports. Coolify's proxy (Traefik) will request and manage
Let's Encrypt certificates automatically.

- `https://career.yourdomain.com` → **Port 4317** → the CRM / job-pipeline dashboard
- `https://opencode.yourdomain.com` → **Port 4096** → the AI agent (opencode) web UI

**Security note:** the career dashboard has **no built-in auth**. If
`career.yourdomain.com` is reachable from the internet, either:
- enable **Coolify Basic Auth** for that domain, and/or
- restrict it by IP/allow-list.
The opencode domain is protected by `OPENCODE_SERVER_PASSWORD`.

---

## Phase 5 — Deployment & Operation

1. **Deploy**: click **Deploy** in Coolify. The A1 instance pulls the ARM64
   image and starts the build.
2. **First boot (slow, expected)**: `start.sh` clones `santifer/career-ops`
   into the volume, runs `npm install` in the core and in `web/` (native
   modules compile for the Ampere CPU), aligns `playwright-core` to `1.62.1`,
   and runs `next build`. Expect several minutes. Reboots afterwards skip these
   steps and start in seconds.
3. **Verify**:
   - `https://career.yourdomain.com` renders the dashboard and shows your
     pipeline (empty on a fresh checkout).
   - `https://opencode.yourdomain.com` asks for the basic-auth password, then
     loads the opencode web UI.
   - In **Coolify → Terminal**, confirm both processes:
     `ps aux | grep -E "opencode serve|next start"`.
4. **Operate**:
   - Use the career dashboard for the job pipeline (data written into the
     volume).
   - Use opencode web to edit the CV, generate reports, etc. directly in the
     workspace.
   - Use the Coolify **Terminal** for one-off CLI work — cwd is
     `/data/career-ops` (e.g. `opencode auth login`, `npm run scan`).
   - Upgrades: push a new commit to the wrapper repo and redeploy, or let the
     per-boot `git pull` update the career-ops checkout. If deps changed,
     redeploy with `FORCE_NPM_INSTALL=1` once.

---

## Verification checklist (before declaring done)

- [ ] ARM64 image builds on the A1 (no amd64-only assumptions).
- [ ] Persistent volume mounted at `/data/career-ops`; checkout + data live there.
- [ ] Both services bind `0.0.0.0` and respond on 4317 / 4096.
- [ ] Both domains serve over HTTPS with valid certs.
- [ ] opencode requires the password; `OPENCODE_SERVER_PASSWORD` not exposed in logs.
- [ ] Restart/reboot (Coolify redeploy) preserves `data/`, `reports/`, and opencode auth.
- [ ] Browser-driven features (apply/scan) work — proves the Chromium revision matches.

## Known risks / troubleshooting

- **First build OOM**: if the A1 has few OCPUs, `next build` may need a swap
  file or `NODE_OPTIONS=--max-old-space-size=2048`. Add the latter via env if
  the build crashes.
- **`git pull` warns "local changes"**: expected when the web alignment step or
  opencode modified files; set `AUTO_UPDATE=0` for a fully pinned checkout.
- **Volume permission errors**: container is root; if a Coolify volume option
  remaps UIDs, keep UID 0 for the container.
- **LaTeX-based PDF (`generate-latex.mjs`)**: the wrapper image does not ship
  LaTeX (out of scope per plan). The default playwright-based PDF path works.
  Add `texlive-*` packages to the Dockerfile if LaTeX generation is required.
