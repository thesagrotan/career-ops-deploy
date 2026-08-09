# career-ops + opencode single-container deployment wrapper.
# Target: OCI VM.Standard.A1.Flex (ARM64, Ampere). Base image is multi-arch.
#
# DEVIATION FROM THE PLAN: the plan specified v1.55.0-jammy, but career-ops
# pins playwright 1.62.1 and the bundled Chromium revision must match it
# (1.62.1 bundles chromium-1234; a 1.55.0 image bundles an older revision and
# the web app's browser-driven apply/scan flows would fail). Override with
# PLAYWRIGHT_IMAGE if you deliberately want a different base.

ARG PLAYWRIGHT_IMAGE=mcr.microsoft.com/playwright:v1.62.1-jammy
FROM ${PLAYWRIGHT_IMAGE}

# Version of the opencode-ai npm wrapper (downloads the linux-arm64 binary).
# PINNED to 1.15.3: 1.16.0+ broke the web UI's "Add project" folder picker
# (its directory search returns files, so the workspace folder can't be
# selected). Override with --build-arg OPENCODE_VERSION if you need a newer
# one; verify the picker still works before shipping.
ARG OPENCODE_VERSION=1.15.3

ENV DEBIAN_FRONTEND=noninteractive \
    NODE_ENV=production \
    PLAYWRIGHT_BROWSERS_PATH=/ms-playwright \
    PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 \
    NO_OPEN=1 \
    HOST=0.0.0.0 \
    OPENCODE_DISABLE_AUTOUPDATE=1

# node, npm, git and curl already ship in the Playwright image. Add tini as a
# proper init (zombie reaping + signal forwarding to the supervisor) and the
# opencode CLI. The npm wrapper resolves the platform binary for linux-arm64.
RUN apt-get update \
 && apt-get install -y --no-install-recommends tini \
 && apt-get clean \
 && rm -rf /var/lib/apt/lists/* \
 && npm install -g --no-audit --no-fund "opencode-ai@${OPENCODE_VERSION}"

COPY start.sh /usr/local/bin/start.sh
RUN chmod +x /usr/local/bin/start.sh

# The career-ops checkout lives in a Coolify persistent volume mounted here.
# start.sh clones/updates it on boot, runs npm install (ARM native compile),
# builds the web UI once, then supervises both services.
WORKDIR /data/career-ops

EXPOSE 4096 4317

ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["/usr/local/bin/start.sh"]
