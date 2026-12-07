# Spark Inference Stack

> **2026-10-22 (later): the box now serves Qwen3.8-Flash-Next via TensorFold on :8888.** See **"Current stack: TensorFold Qwen3.8-Flash-Next FP4 (2026-10-22)"** at the end of this file. The SGLang stack described in the middle of this file is stopped and disabled.
>
> **2026-10-22: the body of this document is historical.** The compose-based `thinker` setup described below is no longer what runs on the box. The live stack is systemd-managed (`qwen38-sglang.service` + `qwen38-keepalive.service`), and was spun down on 2026-10-22 to make room for the TensorFold single-Spark stack. See **"As-built snapshot before spin-down (2026-10-22)"** at the end of this file for the real config and how to bring it back. The GB10 hazards section below is still valid for any GPU container start/stop.

Single SGLang lane on the DGX Spark (GB10, 128 GB unified memory / 121 usable): NVFP4 27B with DFlash2 speculative decoding, served directly on :8000. Serving pi-coding-agent over Tailscale. Reverted to single-lane direct serving 2026-09-02 — the switchable 27B/176B-flash router setup (as-built 2026-09-01) added a switching cost that wasn't worth paying in practice and made it harder to reason about per-request controls like reasoning effort, so it's gone. The router, the 176B flash lane, and all their supporting files are retired; see Rollback below if that setup is ever wanted again.

**2026-09-03 update:** the "8 concurrent requests" in the table below was aspirational until tonight — `max-running-requests 8` was set, but the KV-cache pool was so small at the original `mem-fraction-static 0.50` (277,572 tokens total, barely more than one 262K-token request) that any request with real context monopolized it, and the scheduler silently serialized everyone else (`#running-req` never exceeded 1 in practice). Raised to `mem-fraction-static 0.80` after a freeze at 0.97 required a physical power cycle — see the GB10 hazards section for the full story. Concurrency is now verified for real: 8-way concurrent load test confirmed `#running-req: 8` in the scheduler logs, 47.1s wall-clock for 8× 900-token requests that would've taken ~4-6min serialized. **Important caveat:** the resulting KV-cache pool size (and safety margin) at a given `mem-fraction-static` value has proven inconsistent run-to-run on this hardware — anywhere from ~525K to ~1.4M tokens at the same configured fraction, with matching swings in memory margin (as tight as 1-3GB, once for a sustained 3 minutes). Always watch `free -g` through the *entire* boot on every restart, not just the first one after a config change.

## Model

| Model id (served name) | What it is | Port | Speed (single-stream, sampled) | Boot |
|---|---|---|---|---|
| **`Qwen3.8-27B`** | `RadixArk/Qwen3.8-27B-NVFP4` on SGLang + **DFlash2** block-diffusion speculative decoding (`z-lab/Qwen3.8-27B-DFlash2` drafter). 8 concurrent requests (now genuinely batching — see 2026-09-03 note above). | :8000 | ~22-28 tok/s prose, ~33-47 tok/s code (single-stream; swings with DFlash2's per-request accept rate) | ~2–4 min at `mem-fraction-static 0.50`; ~7-10 min at 0.80+ (torch-compile/CUDA-graph capture takes longer against the bigger KV pool) |

262,144-token native context, FP8/NVFP4 KV, `qwen3_coder` tool-call parser + `qwen3` reasoning parser, and a patched chat template (see below). Prefill runs ~2,800 tok/s; SGLang's radix cache makes repeated prompt prefixes nearly free (measured: 16k-token prompt, 5.8 s cold TTFT → 0.3 s with cached prefix) — keep agent system prompts byte-stable to exploit this.

**Thinking levels**: the `qwen3` reasoning parser + patched chat template expose `reasoning_effort` (`low`/`medium`/`high`, plus Claude Code's `max` remapped to `xhigh`) directly on the OpenAI-compatible endpoint — this is the control that the router/switching setup got in the way of. Talking to :8000 directly means there's no intermediary to worry about; just set `reasoning_effort` (or the client's equivalent) per request.

Recipe provenance: everything is built from the community-validated **`hasso5703/dgx-spark-qwen38`** repo (cloned at `~/inference/dgx-spark-qwen38`), with pinned image digests and model revisions.

## Architecture

```
pi / any OpenAI client
        │  model: "Qwen3.8-27B"
        ▼
:8000  thinker  (SGLang, image qwen38-dflash2:v1.2.2)
```

No router, no docker-socket-driven switching, no second lane. The container binds :8000 directly (moved from its old internal :8010 now that nothing else needs the port).

## Host requirements (unchanged from the vLLM era, all satisfied)

- **Driver 610.43.02** (`nvidia-smi` shows CUDA UMD 13.3). The stock DGX OS 580 driver only supports up to the 25.11 NGC containers.
- **Secure Boot is enabled**: DKMS-built NVIDIA modules are rejected (`Key was rejected by service`). Use the Canonical-signed prebuilt `linux-modules-nvidia-610-open-nvidia-hwe-24.04` and **remove** `nvidia-dkms-610-open` / `nvidia-driver-610-open` / `nvidia-kernel-source-610-open` (their kernel-postinst DKMS hook otherwise breaks every kernel update). The 610 userspace libs are apt-marked manual so autoremove can't take them.
- If GPU containers ever fail with `nvidia-persistenced` socket errors: `sudo systemctl restart nvidia-persistenced`.

## Serving image

Local overlay build on a pinned `lmsysorg/sglang` digest, built by the recipe's checksummed `build-image.sh` script:

- **`qwen38-dflash2:v1.2.2`** = `lmsysorg/sglang@sha256:febfb971…` (= `:qwen38-27b`, 2026-08-15) + 5 verified DFlash2 files. Rebuild: `cd ~/inference/dgx-spark-qwen38/dflash2 && BASE_IMAGE=lmsysorg/sglang@sha256:febfb971c7352570fc445c466ebd6ffc9d896024958e544a60f2137fd85856b1 TAG=qwen38-dflash2:v1.2.2 ./build-image.sh`

**Chat template**: `~/inference/chat-template-sglang.jinja`, generated by the recipe's `patch-template.py`. Two surgical fixes for agentic clients: `reasoning_effort: "max"/"high"` → `xhigh` (Claude Code sends "max"; stock template 500s), and mid-conversation system messages rendered as `<system-reminder>` blocks (stock template 500s on them). Regenerate after a model update: `python3 ~/inference/dgx-spark-qwen38/patch-template.py /home/btrachey/models <out.jinja> <revision> [repo]`.

## Files on the box (`~/inference/`)

| File | Purpose |
|---|---|
| `docker-compose.yml` | The single `thinker` service |
| `chat-template-sglang.jinja` | Patched template |
| `sglang-cache/` | Torch inductor cache (fast re-boots) |
| `docker-compose-router-dflash2-flash-backup-2026-09-02.yml` | **Rollback**: the router + switchable 27B/176B-flash stack (as-built 2026-09-01) |
| `docker-compose-mtp-fp8-backup-2026-08-31.yml` | **Rollback**: the vLLM FP8+MTP two-model stack (predates SGLang) |
| `dgx-spark-qwen38/` | Recipe repo clone (pinned; `git pull` + rebuild occasionally for drafter updates) |

Retired scripts kept on disk (tiny, unused): `model-router.py`, `switch.sh`, `flash-entry.sh`, `chat-template-flashnext.jinja`. The flash image (`qwen38-flash:v1.5.3`, 30 GB) and its `ple-cache/` (48 GB) were deleted 2026-09-02 to reclaim disk — restoring the flash lane from the rollback compose file would need `dgx-spark-qwen38/flash-sglang/build-image.sh` re-run and a fresh ~11 min PLE table rebuild on first boot.

## Compose file

```yaml
services:
  thinker:
    image: qwen38-dflash2:v1.2.2
    restart: unless-stopped
    ipc: host
    network_mode: host
    gpus: all
    shm_size: 16gb
    environment:
      - TORCHINDUCTOR_CACHE_DIR=/cache/inductor
    volumes:
      - /home/btrachey/inference/sglang-cache:/cache
      - /home/btrachey/models:/root/.cache/huggingface
      - /home/btrachey/inference:/out
    command: >
      python3 -m sglang.launch_server
        --trust-remote-code
        --model-path RadixArk/Qwen3.8-27B-NVFP4
        --revision 52d1adc5f38aa5ebf099c29ed7025ba34cfbb854
        --tp-size 1
        --served-model-name Qwen3.8-27B
        --mem-fraction-static 0.80
        --attention-backend flashinfer
        --chunked-prefill-size 8192
        --disable-prefill-cuda-graph
        --cuda-graph-max-bs 8
        --disable-flashinfer-autotune
        --speculative-algorithm DFLASH
        --speculative-draft-model-path z-lab/Qwen3.8-27B-DFlash2
        --speculative-draft-model-revision 50307d4c4cde6860d4eee73e2547cd786fe8e8a4
        --speculative-num-draft-tokens 8
        --speculative-draft-model-quantization unquant
        --mamba-radix-cache-strategy extra_buffer
        --mamba-ssm-dtype bfloat16
        --max-mamba-cache-size 96
        --max-running-requests 8
        --enable-torch-compile
        --torch-compile-max-bs 4
        --num-continuous-decode-steps 2
        --sleep-on-idle
        --reasoning-parser qwen3
        --tool-call-parser qwen3_coder
        --chat-template /out/chat-template-sglang.jinja
        --host 0.0.0.0
        --port 8000
    healthcheck:
      test: ["CMD-SHELL", "curl -sf http://localhost:8000/health"]
      interval: 15s
      timeout: 5s
      retries: 4
      start_period: 30m
```

## GB10 hazards — hard-won 2026-09-01 (two power cycles) and reconfirmed 2026-09-03 (a third)

These were discovered while building the now-retired router/dual-lane setup, but they're properties of the GB10 hardware, not the router — they still apply to any container start/stop on this box.

1. **Starting a new GPU container the instant an old one exits freezes the host.** GPU teardown on unified memory lags the container exit; the new container's load + torch-compile transients collide with it and the kernel wedges (NVIDIA forums confirm: memory over-commit on GB10 hard-faults the OS with zero log lines). Always: confirm old container exited → wait ~45–60 s → check `free -g` shows a comfortable margin → start the new one.
2. **`MemAvailable` lies about GPU allocatability, in both directions.** Driver-held pages from dead GPU processes never return to `MemAvailable` (measured: flat "17 GB available" with nothing running), but they **are** recycled by the next CUDA process. Never gate on large absolute memory thresholds; a ~12 GB floor is enough to catch real CPU-side bootstrap failures. **2026-09-03 addendum:** sometimes the settle wait genuinely isn't enough — one boot got stuck flat at 7GB available for 90+ seconds (below the 12GB floor) with zero movement, because the previous container had died via an OS crash rather than a clean stop and leaked more than the usual amount. No process visibly held the memory (`ps aux --sort=-%mem` topped out at ~95MB RSS; `nvidia-smi`'s process list showed nothing). Starting the new container anyway did reclaim it cleanly that time, matching hazard #3's "recycled by the next CUDA process" behavior — but that is *also* the exact pattern (starting into a thin margin) that hazard #1 warns is dangerous. There's no way to tell in advance which outcome you'll get; treat it as a real judgment call, not a formality.
3. **Stopping a container seconds after it becomes healthy leaks ~85 GB of driver memory** (until the next GPU process reuses it). Prefer stopping lanes that have been up a while; if you must stop one immediately after boot, expect the next boot's `MemAvailable` to read low — that's expected, not a failure.
4. **Never `docker compose up -d` while the old container of that service is still running** — that's stop+instant-start with no settle. Always `docker compose down` (or `docker stop`/`rm`) first, wait, then `docker compose up -d`.
5. **`--mem-fraction-static` ≥ 0.95 hard-reboots GB10 — reconfirmed 2026-09-03, and it is a real, standalone hazard, not an artifact of the old router/switching setup.** (An earlier working theory this same evening concluded the ≥0.95 note must have been conflated with the switching hazard, since the flash lane was long gone. That theory was wrong: pushing to 0.97 froze the host on a **completely fresh boot** — no old container running, no switching involved at all. `free -g` had spiked to ~116GB used/5GB available in the ~20s before SSH went fully unreachable at the TCP level, i.e. the whole host hung, not just the app.) Settled on **0.80** as the working value after the freeze — see the 2026-09-03 note under Model above for how inconsistent the *result* of that value has been run-to-run. The `mem_limit`/`memswap_limit: 100g` docker-compose caps (present through 2026-09-02) were removed 2026-09-03 as part of this same change; no adverse effect observed, but they were never the primary freeze protection — the fraction value is.
6. **Claude has no remote way to trigger a reboot on this box.** `sudo` requires an interactive password; a physical/manual reboot (or setting up a NOPASSWD sudoers entry scoped to `/sbin/reboot`, not yet done) is the only recovery path after a freeze.
7. **`restart: unless-stopped` auto-restarts the container after an OS-crash reboot, even with a dangerous config still in place.** Docker only skips auto-restart for containers that were *manually* stopped before shutdown; one killed by a host freeze is considered "should still be running" and comes back on its own once the Docker daemon starts — potentially before anyone's had a chance to fix the config that caused the freeze. **Always check `docker ps` immediately after any reboot** (planned or crash-recovery) before assuming the box is in a safe, idle state.
8. **`--enable-mixed-chunk` is a dead flag with DFlash2 active.** SGLang silently forces it back to `False` regardless of the flag (log: `Mixed chunked prefill is disabled because of using dflash speculative decoding`) — a hard framework incompatibility, not a config mistake. Don't spend time on this again while DFlash2 speculative decoding is in use.

## Client

`~/.pi/agent/models.json` (on the Mac):

```json
{
  "providers": {
    "Spark": {
      "baseUrl": "http://spark-7787.ts.bwt.sh:8000/v1",
      "api": "openai-completions",
      "apiKey": "none",
      "models": [
        { "id": "Qwen3.8-27B", "name": "Qwen3.8-27B",
          "contextWindow": 262144, "maxTokens": 32768 }
      ]
    }
  }
}
```

The baseUrl didn't need to change — it was already `:8000` when that was the router's port; now it's the model's own port.

## Operations

- **Deploy a config change**: edit `docker-compose.yml`, then `docker compose down` → wait ~60s → `free -g` sanity check → `docker compose up -d` (see hazards above). Never a bare `docker compose up -d` while the old container is still up. **Then keep watching `free -g` through the entire boot, not just before starting** — the 2026-09-03 incident showed a dangerous memory spike can happen mid-boot (during weight load/graph capture), several minutes after the initial pre-start check looked fine.
- **Benchmark**: `~/inference/bench-quick.sh 8000 Qwen3.8-27B`. Further tuning available via the recipe's `bench-matrix.sh` (draft-token sweeps).
- **Reboot survival**: Docker starts on boot, the `thinker` service auto-starts (`restart: unless-stopped`).
- **Model updates**: occasionally `git pull` in `~/inference/dgx-spark-qwen38`, rebuild the overlay image, regenerate the chat template, bump pinned revisions deliberately.
- **Disk** (3.7 TB, ~9% used): HF cache still holds retired models — gpt-oss-120b (122 GB), Qwen3.6-35B-A3B-FP8 (35 GB), Qwen3-Coder-30B (30 GB), Qwen3.8-27B-FP8 (29 GB, rollback), dfischermittwald NVFP4 (24 GB, superseded), plus whatever the 176B flash model and its 51 GB PLE table pulled down. Prune when it matters.

## Frontend: LibreChat (added 2026-09-06)

A chat UI (LibreChat, https://www.librechat.ai) runs alongside the inference stack, in its own docker-compose project — **entirely separate from `~/inference/`, no shared network, no shared files, no GPU device requests.** It talks to `thinker` the same way any OpenAI client does: as a plain HTTP client hitting `:8000`. Bringing this stack up/down does not touch the GPU container and the GB10 freeze hazards above (which are about GPU container start/stop timing) do not apply to it.

**Access:** `http://spark-7787.ts.bwt.sh:3080` (web UI), `:3000` (admin panel).

**Location:** `~/librechat/` (repo clone of `danny-avila/LibreChat`).

### Wiring to the local model

`~/librechat/librechat.yaml` defines a custom OpenAI-compatible endpoint:

```yaml
version: 1.3.15
cache: true
endpoints:
  custom:
    - name: 'Spark-Local'
      apiKey: 'sk-local-not-checked'
      baseURL: 'http://host.docker.internal:8000/v1'
      models:
        default: ['Qwen3.8-27B']
        fetch: false
      titleConvo: true
      titleModel: 'Qwen3.8-27B'
      modelDisplayLabel: 'Qwen3.8-27B (Spark)'
```

`host.docker.internal` resolves to the host thanks to an `extra_hosts: host.docker.internal:host-gateway` entry LibreChat's stock `docker-compose.yml` already sets on the `api` service — no override needed for that part. `docker-compose.override.yml` (separate file, not committed to the LibreChat repo's tracked files) adds the one thing the base compose doesn't do: bind-mount `librechat.yaml` into the container —

```yaml
services:
  api:
    volumes:
      - type: bind
        source: ./librechat.yaml
        target: /app/librechat.yaml
```

### `.env`

Copied from `.env.example` with these fields replaced (all others left at defaults, `PORT=3080`):
- `JWT_SECRET`, `JWT_REFRESH_SECRET`, `CREDS_KEY`, `CREDS_IV`, `MEILI_MASTER_KEY`, `ADMIN_PANEL_SESSION_SECRET` — freshly generated (`openssl rand -hex 32`, or `-hex 16` for `CREDS_IV`), not left as blank/default.
- `UID=1000`, `GID=1000` — appended; the stock compose runs `mongodb`/`meilisearch` as `"${UID}:${GID}"` and these aren't set by default in `.env.example`.
- `SCHEDULES_SINGLE_PROCESS=true` — appended; required for LibreChat's in-app scheduling feature to arm at all. Without it, the server logs `[schedules] scheduler NOT started … nothing here proves this is the only replica` and schedule writes 503 permanently until restart. This is a single-instance deployment, so the assertion is safe.

### Gotchas hit during first deploy

- **Root-owned bind mounts crash-loop the containers.** `docker compose up -d` auto-creates `./data-node`, `./meili_data_v1.35.1`, `./logs`, `./images`, `./uploads` as root before the `"${UID}:${GID}"`-scoped containers can write to them → `mongodb`/`meilisearch`/`api` all crash-loop with `Permission denied (os error 13)` / `EACCES`. This box has **no passwordless sudo**, so `chown` from the host user fails too. Fix used: a throwaway root container, since a container's root maps to host root here —
  ```sh
  docker run --rm -v $(pwd):/librechat alpine chown -R 1000:1000 \
    /librechat/data-node /librechat/images /librechat/logs \
    /librechat/meili_data_v1.35.1 /librechat/uploads
  ```
  Do this **before** the first `docker compose up -d` on any future redeploy/rebuild from scratch to skip the crash-loop entirely.
- **`.env` edits need an explicit container restart.** `.env` is bind-mounted into the `api` container rather than injected via compose's `environment:` block, so `docker compose up -d` sees no config diff after an `.env` edit and won't restart the container on its own. Use `docker compose restart api` explicitly after any `.env` change.
- **Compose service names ≠ container names.** The `api` service has `container_name: LibreChat`; `mongodb` → `chat-mongodb`; `meilisearch` → `chat-meilisearch`. `docker compose stop/restart <name>` needs the *service* name, not the container name shown in `docker ps`.

### Verified (2026-09-06)

- [x] All 6 containers (`api`/`LibreChat`, `mongodb`/`chat-mongodb`, `meilisearch`/`chat-meilisearch`, `vectordb`, `rag_api`, `admin-panel`) up and stable after the ownership fix.
- [x] Web UI responds `200` on `:3080`.
- [x] `librechat.yaml` loaded correctly — confirmed via startup log dump showing the `Spark-Local` custom endpoint config verbatim.
- [x] `thinker` (`:8000`, `inference-thinker-1`) unaffected throughout — stayed `Up 3 days (healthy)` across every LibreChat container start/stop/restart during setup.
- [x] Scheduler engine armed cleanly after `SCHEDULES_SINGLE_PROCESS=true` + `api` restart (log: `[schedules] engine started`, no more 503-refusal error).

## Remote desktop: TigerVNC + XFCE (added 2026-09-14)

A graphical desktop, reachable from macOS Screen Sharing, runs alongside the inference stack — **entirely separate concern, no shared files, no GPU involvement.** Useful for anything that needs a screen (browser-based tools, GUI installers, etc.) without a monitor plugged into the box.

**Access:** `vnc://spark-7787.ts.bwt.sh:5901` (macOS Finder → Go → Connect to Server, or the Screen Sharing app directly). VNC-auth password set via `vncpasswd` / first `vncserver` run.

### Why TigerVNC instead of the built-in GNOME Remote Desktop

`gnome-remote-desktop` is installed and its daemon does support VNC (the `org.gnome.desktop.remote-desktop.vnc` gsettings schema exists), but this box's `grdctl` binary (46.3-0ubuntu1.2) was packaged **without the `vnc` command group** — only `rdp` and `status` exist (confirmed: `grdctl vnc <anything>` always falls through to top-level usage, same as a bogus subcommand). macOS Screen Sharing only speaks VNC, not RDP, so the built-in tool was a dead end without hand-editing dconf under the system daemon's keyfile backend (untried — TigerVNC was simpler and fully independent of GDM). Also relevant: no user was logged into a graphical session at setup time (GDM sat at the login screen, headless) — TigerVNC doesn't need one, since it starts its own virtual X display and launches XFCE directly via `~/.vnc/xstartup`, bypassing any display manager.

### Setup gotchas hit during first deploy

- **`xfce4-goodies` pulls in `lightdm`**, which fought with the already-running `gdm3` for the display-manager slot and failed to configure (`dpkg: dependency problems … light-locker … light-locker-settings`). Fix: `sudo apt remove --purge -y lightdm light-locker light-locker-settings` then `sudo apt --fix-broken install -y` + `sudo dpkg --configure -a`. TigerVNC never needed a display manager at all, so this is a clean removal, not a workaround. Confirmed `/etc/X11/default-display-manager` still points at `/usr/sbin/gdm3` afterward.
- **systemd `PIDFile` mismatch silently times out the service.** The `vncserver@.service` unit used `PIDFile=/home/btrachey/.vnc/%H%i.pid`, but TigerVNC 1.13 names its files `<hostname>:<display>.pid`/`.log` (colon separator — confirmed via the log filename `spark-7787:1.log`). Systemd never found the PID file, waited the default 90s `TimeoutStartSec`, then killed an XFCE session that had actually started and run fine the whole time. Fix: `PIDFile=/home/btrachey/.vnc/%H:%i.pid`.
- **TigerVNC defaults to loopback-only.** Whenever plain `VncAuth` security is used (no TLS/X509 types), TigerVNC's packaged default is `$localhost = "yes"` — it listens on `127.0.0.1`/`::1` only, so the service can be healthy and the port still unreachable from outside. Fix: `~/.vnc/tigervnc.conf` containing `$localhost = "no";` (file must end with `1;`, Perl-sourced config). After the fix, `Xtigervnc` runs with `-localhost=0` and `ss -tlnp` shows `0.0.0.0:5901`/`[::]:5901`.
- Security tradeoff made knowingly: binding to all interfaces means anything on the network can attempt a VNC login (password-protected, but VNC auth is weaker than SSH). Accepted since `ts.bwt.sh` is treated as a private/trusted network here. If that assumption ever changes, revert to `$localhost = "yes"` and connect via an SSH port-forward instead (`ssh -L 5901:localhost:5901 btrachey@spark-7787.ts.bwt.sh`, then `vnc://localhost:5901`).
- This box has **no passwordless sudo** (same as the LibreChat setup above), so every step above that needs `sudo` — including `ufw allow 5901/tcp` if `ufw` is active — has to be run interactively at the terminal; it can't be scripted end-to-end over a plain SSH exec.

### Files

| File | Purpose |
|---|---|
| `/etc/systemd/system/vncserver@.service` | Template unit; `vncserver@1.service` is the enabled instance (display `:1`, port 5901) |
| `~/.vnc/xstartup` | Launches `startxfce4` instead of TigerVNC's bare default |
| `~/.vnc/tigervnc.conf` | Per-user override — `$localhost = "no";` |
| `~/.vnc/passwd` | VNC-auth password file (set via `vncpasswd`/first `vncserver` run) |

### Operations

- **Status / logs**: `systemctl status vncserver@1.service`, `journalctl -u vncserver@1.service`, or the session log at `~/.vnc/spark-7787:1.log`.
- **Restart after any config change** (`xstartup`, `tigervnc.conf`, the unit file): `sudo systemctl daemon-reload` (unit changes only) then `sudo systemctl restart vncserver@1.service`.
- **Disable entirely**: `sudo systemctl disable --now vncserver@1.service`.

### Verified (2026-09-14)

- [x] `vncserver@1.service` active/running, survives `daemon-reload`+`restart` cycles.
- [x] Port 5901 listening on `0.0.0.0`/`[::]` after the `$localhost=no` fix (was `127.0.0.1`/`::1` before).
- [x] Connected successfully from macOS Screen Sharing to `vnc://spark-7787.ts.bwt.sh:5901`.

## Rollback

**To the router + 27B/176B-flash switching setup (2026-09-01):**

```sh
cd ~/inference
docker compose down
cp docker-compose-router-dflash2-flash-backup-2026-09-02.yml docker-compose.yml
sleep 60   # settle, per GB10 hazard #1
docker compose up -d
```

Restore the `Qwen3.8-Flash-Next-176B` entry to `~/.pi/agent/models.json` too. Note this brings back `model-router.py`, `switch.sh`, and `flash-entry.sh`, which are still on disk untouched — but the `qwen38-flash:v1.5.3` image and `ple-cache/` were deleted 2026-09-02 to reclaim ~78 GB, so the flash lane needs a fresh `build-image.sh` run and will pay the ~11 min PLE-table rebuild on its first boot.

**To the pre-SGLang vLLM stack** (vLLM 26.07, Qwen3.8-27B-FP8 + MTP on :8000 and Qwen3.6-35B-A3B coder on :8001) is fully preserved:

```sh
cd ~/inference
docker compose down
cp docker-compose-mtp-fp8-backup-2026-08-31.yml docker-compose.yml
sleep 60
docker compose up -d --remove-orphans
```

Its image `spark-vllm:26.07-xgfix` (NGC vLLM + xgrammar fix — stock 26.07 xgrammar lacks `normalize_tool_choice` and 500s tool requests; the fix must be `pip install -U --no-deps xgrammar`, plain `-U` bricks vLLM via a transformers downgrade) and all its weights remain on disk. Note: that stack serves ids `thinker`/`coder` on ports 8000/8001, so pi's config would need to be reverted too.

## Verified (2026-09-02)

- [x] `thinker` boots directly on :8000, no router in front.
- [x] `/v1/models` and `/v1/chat/completions` answer end-to-end from the Mac over Tailscale.
- [x] `reasoning_effort` control confirmed working against the direct endpoint.

## Verified (2026-09-03)

- [x] Root-caused the "fits and starts" concurrency complaint: KV-cache pool (277,572 tokens at `mem-fraction-static 0.50`) was too small to hold more than one real-context request, so `#running-req` never exceeded 1 despite `max-running-requests 8` — requests were silently serializing, not batching.
- [x] Raised `mem-fraction-static` to 0.80 (after a confirmed hard freeze at 0.97 requiring a physical power cycle — see hazard #5 above) and removed the `mem_limit`/`memswap_limit` docker caps.
- [x] 8-way real concurrent batching confirmed live: scheduler logs show `#running-req: 8`; 8× 900-token concurrent requests completed in 47.1s wall-clock vs. an estimated 4-6min serialized.
- [x] Sustained-load thermal/power check: 96% GPU utilization held for the full load, temp 48→61°C, power 44-46W — no throttling, plenty of headroom on this hardware.
- [x] Single-stream throughput unaffected by the memory-fraction change (still ~22-28 tok/s prose / ~33-47 tok/s code, same DFlash2 accept-rate variance as always).
- [x] `--torch-compile-max-bs` raising (4→8) tested and reverted — cost ~37% of the KV-cache pool for no measurable throughput benefit above DFlash2's natural run-to-run noise.
- [x] `--enable-mixed-chunk` tested and confirmed non-functional with DFlash2 active (see hazard #8).

---

*Reverted 2026-09-02 to single-lane direct SGLang serving of Qwen3.8-27B + DFlash2 on :8000, driver 610.43.02, over Tailscale. Supersedes the 2026-09-01 router/dual-lane as-built (preserved above as a rollback), which itself superseded the 2026-08-22 vLLM two-model as-built. Concurrency fix (mem-fraction-static 0.50→0.80, docker mem caps removed) applied 2026-09-03 after diagnosing and fixing the KV-cache capacity bug described above; survived a freeze-and-recover at an intermediate 0.97 value along the way. LibreChat frontend added 2026-09-06 in its own docker-compose project at `~/librechat/`, wired to `thinker` via a custom OpenAI-compatible endpoint — a separate concern from the inference stack above, unaffected by and not affecting the GB10 GPU hazards. TigerVNC + XFCE remote desktop added 2026-09-14 (`vncserver@1.service`, port 5901) after `grdctl`'s built-in GNOME Remote Desktop turned out to be packaged without VNC support on this box — also a separate concern, no GPU involvement.*

---

## As-built snapshot before spin-down (2026-10-22)

Captured read-only from the live box immediately before the engine was stopped. Project source of truth on the box is `~/dgx-spark-qwen38-new` (git repo with `install.sh`/`run.sh`/`uninstall.sh`, `ARCHITECTURE.md`, `CHANGELOG.md`, bench scripts, dashboard). Deployed copies live in `~/.config/qwen38/`. The old `~/inference/docker-compose.yml` is stale and was not what was running.

### Why it was stopped

To free the GB10 for the TensorFold single-Spark stack (`MiaAI-Lab/Qwen3.8-Flash-Next-Single-DGX-Spark-TensorFold`). Its stated needs: about 108 GiB `MemAvailable` at launch for the default FP4 checkpoint (about 93 GiB for the INT4-AutoRound one), at least 10 GiB free at all times, and about 160 GB of disk. Before the spin-down the box showed about 37 GiB available with this engine holding about 82 GiB (72.7 GiB GPU plus about 9.7 GB process RAM). Expected after: about 119 GiB available.

### Runtime state at snapshot time

- Engine, keepalive proxy and dashboard all up about 3 weeks. Host uptime 22 days, load 0.7, GPU idle (0%, 39 C, 9 W).
- Engine GPU memory 72,694 MiB (`sglang::scheduler`). Container `--memory 100g` cap showed about 8 GiB in `docker stats` because most of the allocation is GPU/unified memory the cgroup does not count.
- Host RAM: 121.7 GiB total, about 84.8 GiB used, about 36.9 GiB available, swap 176 MiB of 16 GiB.

### Services (all `enabled`)

| Unit | What | Port |
|---|---|---|
| `qwen38-sglang.service` | The engine: `docker run lmsysorg/sglang` (see below) | :8000, all interfaces |
| `qwen38-keepalive.service` | `~/.config/qwen38/keepalive-proxy.py 8001`, the endpoint real clients use (LibreChat, opencode, agents). Env: `UPSTREAM=http://127.0.0.1:8000`, `KEEPALIVE_S=10`, `MAX_SILENCE_S=3600`, `PROMPT_CEILING_TOKENS=0`, `FLASH_PROMPT_CEILING_TOKENS=250000`, `PROXY_BIND=0.0.0.0` | :8001, all interfaces |
| `qwen38-dashboard.service` | Spark Cockpit (`dashboard/cockpit.py`) | 100.64.0.1:30090 (tailnet only) |

The engine unit declares `Conflicts=` with `qwen38-flash`, `qwen38-image` and `qwen38-llamacpp` (one engine at a time). The dashboard is a viewer plus a narrow `sudo -n` action surface, and was left running.

### Engine launch (from `qwen38-sglang.service`)

- **Image:** `lmsysorg/sglang@sha256:d6e7288627be8b02be88e4bba38e73f6d50e2826869f753c13a4c4385ab3eda9` (SGLang v0.5.19 build, CUDA 13.0.3, FlashInfer 0.6.18). Not the old `qwen38-dflash2:v1.2.2` overlay.
- **docker flags:** `--rm --gpus all --memory 100g --memory-swap 100g --shm-size 16g --network host --ipc=host`.
- **Env:** `TORCHINDUCTOR_CACHE_DIR=/cache/inductor`, `SGLANG_ENABLE_REQUEST_HEADER_OVERRIDES=1`, `HF_HUB_OFFLINE=1`.
- **Mounts:** `~/.config/qwen38/sglang-cache:/cache`, `~/models:/root/.cache/huggingface`, `~/.config/qwen38:/out`.
- **Model:** `RadixArk/Qwen3.8-27B-NVFP4` at revision `52d1adc5f38aa5ebf099c29ed7025ba34cfbb854`, served as `qwen3.8-27b`.
- **Draft model (DFlash2):** `maurienne-ai/Qwen3.8-27B-DFlash2-NVFP4-RTNcal` at revision `bd7a934213c47a9e7ef69eef36bb3325f47fd1f1`, `--speculative-draft-model-quantization modelopt_fp4`, `--speculative-num-draft-tokens 16`. This differs from the 2026-09 notes, which used `z-lab/Qwen3.8-27B-DFlash2` with 8 draft tokens.
- **Key SGLang args:** `--tp-size 1 --mem-fraction-static 0.50 --attention-backend flashinfer --chunked-prefill-size 8192 --disable-prefill-cuda-graph --cuda-graph-max-bs 8 --disable-flashinfer-autotune --speculative-algorithm DFLASH --mamba-radix-cache-strategy extra_buffer --mamba-ssm-dtype bfloat16 --max-mamba-cache-size 96 --max-running-requests 8 --enable-torch-compile --torch-compile-max-bs 4 --num-continuous-decode-steps 2 --sleep-on-idle --enable-metrics --reasoning-parser qwen3 --tool-call-parser qwen3_coder --host 0.0.0.0 --port 8000`.
- **Chat template:** `/out/chat-template-sglang.jinja`, which is `~/.config/qwen38/chat-template-sglang.jinja`.
- **Auth:** `--config /out/engine-secrets.yaml`. `engine-secrets.sh` regenerates this file from `~/.config/qwen38/api-key` before every start (an `ExecStartPre`), so the raw key is never on a command line or visible in `/proc` (fix for the 2026-09-24 finding). The key itself is not recorded here.
- **Restart policy:** unit has `Restart=always`, `RestartSec=15`, `ExecStop=docker stop -t 20`, and `SuccessExitStatus=137 143`.

Note `--mem-fraction-static 0.50` here, versus the 0.80 the 2026-09-03 notes settled on. 0.97 hard-froze the host (see hazard #5).

### Proxy behaviour worth remembering (`keepalive-proxy.py`, about 3,100 lines)

SSE keepalive-ping injection so long tool-call generations survive client stall detectors, request abort on client disconnect, a tool-schema sanitizer that drops `pattern` values Python's `re` cannot compile (these otherwise 400 a whole SGLang session), and image-token-cost-aware oversize guards. The per-client identity wall (`QWEN38_CLIENT_KEYS_FILE`) is off. Since 2026-10-06 the proxy stamps the engine's own key onto every relayed request, so tailnet clients send no password. The change was uncommitted in the repo working tree as of 2026-10-06, so check `git status` in `~/dgx-spark-qwen38-new` before relying on the deployed copy matching git.

### Spin-down procedure used

1. `sudo systemctl stop qwen38-keepalive.service`, then `sudo systemctl stop qwen38-sglang.service` (both are in the NOPASSWD allowlist).
2. Confirm the container is gone (`docker ps`) and `nvidia-smi` shows no compute apps.
3. Wait 45-60 s, then check `free -g` before starting anything on the GPU (hazard #1: GPU teardown on unified memory lags container exit). The engine had been up 3 weeks, so hazard #3 (leak after stopping right after boot) does not apply.

**Result (2026-10-22):** both units stopped cleanly, the container exited, and `nvidia-smi` listed no compute apps. After a 50 s settle, `free` still showed **78 GiB used and only about 46 GiB `MemAvailable`** (13 GiB free, 34 GiB buff/cache), not the roughly 119 GiB expected. This is hazard #2: the dead engine's driver-held pages are not returned to `MemAvailable` until the next CUDA process reuses them. Do not read the 46 GiB as the real ceiling, and do not gate the new stack's 108 GiB `MemAvailable` check on it without allowing for this. A reboot or the new stack's first CUDA process is what actually reclaims it. If the new stack's launcher refuses to start on its `MemAvailable` precheck, that is why.

**Update, same day:** `qwen38-sglang.service` was then **disabled** (`systemctl disable`), so it will not start on reboot. `qwen38-keepalive.service` is still `enabled`: `disable` for it is not in the NOPASSWD allowlist, so it needs `sudo systemctl disable qwen38-keepalive.service` run interactively. It is harmless without the engine (it only returns upstream errors on :8001). The box was then to be rebooted to reclaim the driver-held GPU pages.

**Final state (2026-10-22, after reboot):** the box was rebooted and `MemAvailable` came back at about 120.5 GiB (about 118.8 GiB free, 4.1 GiB used), so the driver-held pages were reclaimed. All three units (`qwen38-sglang`, `qwen38-keepalive`, `qwen38-dashboard`) are now **inactive and disabled**, with nothing listening on :8000, :8001 or :30090. Only LibreChat's seven containers remain. To bring the old stack back, `enable` the three units again and follow "Restoring this stack" below (`systemctl enable --now` for each; start the engine first, then the proxy).

Original state before that update: units were **stopped, not disabled**. They are still `enabled`, so a reboot would start `qwen38-sglang` again alongside whatever replaces it. That is a real collision on 121 GiB (hazard #7 applies equally). Run `sudo systemctl disable qwen38-sglang.service` if the new stack is meant to own the GPU permanently. It is in the NOPASSWD list.

### Restoring this stack

```sh
# confirm nothing else holds the GPU and memory has settled
docker ps; nvidia-smi --query-compute-apps=pid,name,used_memory --format=csv; free -g
sudo systemctl start qwen38-sglang.service     # boot is several minutes (torch-compile and CUDA-graph capture); watch free -g the whole way
sudo systemctl start qwen38-keepalive.service  # once :8000 /health answers
# if it was disabled: sudo systemctl enable qwen38-sglang.service
```

Everything needed (image digest, model revisions, cache, chat template, `~/.config/qwen38/`, and the `~/dgx-spark-qwen38-new` repo) was left on disk untouched. The spin-down removed no images, weights or config. LibreChat (`:3080`) keeps running independently, but it will error on chats until an OpenAI-compatible endpoint is back on the port it is configured for (:8001 via the proxy, or :8000 directly, depending on its `librechat.yaml`).

### Other things seen on the box that day (for context)

Headscale runs on this same box (tailnet address 100.64.0.1, so this machine is the tailnet control server). Ports listening on all interfaces included 22, 3000, 3080, 5901 (VNC), 8000 and 8001. The firewall was not checked. Unidentified localhost listeners: 9090 and 11000.

---

## Current stack: TensorFold Qwen3.8-Flash-Next FP4 (2026-10-22)

Replaced the SGLang stack above on the same day (after the reboot that reclaimed the GPU memory). Source: `MiaAI-Lab/Qwen3.8-Flash-Next-Single-DGX-Spark-TensorFold`, commit `656879f` (2026-10-18), cloned at `~/Qwen3.8-Flash-Next-Single-DGX-Spark-TensorFold`. It runs TensorFold's Zig engine (`tensorfold-native`) in one container; there is no proxy or systemd unit in front of it.

### What runs

| Item | Value |
|---|---|
| Container | `qwen38-flash-next-tf` (plain `docker run -d`, **no restart policy**) |
| Endpoint | `http://<spark>:8888/v1`, OpenAI-compatible; also `/v1/completions`, `/v1/models`, `/tokenize`, `/detokenize`, `/health`, `/stats`, `/metrics` |
| Served model id | `Qwen3.8-Flash-Next` |
| Checkpoint | `nvidia/Qwen3.8-Flash-Next-FP4-Local` at revision `b9ce18a6887e18c089fdea8509a33e63429a3300` (NVIDIA FP4 QAD: NVFP4 experts, MXFP8), about 96 GiB in `~/.cache/huggingface` |
| Image | `tensorfold-qwen38:zig-db28187` (24.7 GB), built locally from TensorFold `db281878ddb8…` plus the repo's 15 patches, Zig 0.17.0 (sha256-checked), on `nvcr.io/nvidia/pytorch:26.07-py3` |
| Defaults used | context 262,144, `--parallel 5`, fp8 KV, vision on, MTP drafts on (depth 6), thinking on, max tokens 32,768, temp 1.0 / top-p 0.95 / top-k 20 |
| Auth | **none** (`TENSORFOLD_API_KEY` is supported but unset); bound to `0.0.0.0:8888`, so reachable on the tailnet and the LAN address |

Not supported by the engine: `response_format` structured outputs, `logprobs`/`top_logprobs`, and `n` other than 1. A request whose prompt plus `max_tokens` would not fit the KV pool is refused, not queued. Image and video prompts are not prefix-cached.

### How it was brought up

1. Reviewed `start.sh`, `stop.sh`, `scripts/prepare.sh` and `scripts/config.sh` before running anything (builds from a pinned commit, sha256-checks Zig, pins the model revision, and runs one container with `--gpus all --ipc=host --network host`).
2. `DRY_RUN=1 ./start.sh` showed 117 GiB `MemAvailable` against the roughly 108 GiB the script requires, and port 8888 free.
3. `./start.sh` (run detached with `nohup`, log at `~/.local/state/qwen38-flash-next-tf/first-start.log`). The prebuilt image `ghcr.io/miaai-lab/...:zig-db28187-c0a2df4c680d` could not be pulled, so `prepare.sh` built it locally (base image pull, Zig build, about 96 GB checkpoint download). The first run took roughly 50 minutes in total.
4. Weights loaded in 58 s. Verified: `/health` is `ok`, `/v1/models` lists `Qwen3.8-Flash-Next`, and a real completion returned the right answer (17x23 = 391).

A mid-install scare: the download looked hung because the local ssh session had stalled and, separately, the **Mac's disk filled up**, which made every local Bash call fail with `ENOSPC` (the tool writes its output under `/private/tmp/claude-504/...`). The Spark-side install was running under `nohup` the whole time and was unaffected. A quiet log during the NVIDIA base-image pull (layer extraction) is not proof of a stall.

### Memory (after load, FP4, vision on, 5 streams)

84 GiB used, about 36 GiB `MemAvailable`, 19 GiB free. The engine holds about 76 GiB of GPU memory plus about 1.3 GiB for the vision helper. The repo's floor is 10 GiB `MemAvailable` at all times: exhausting unified memory freezes the host, same family of problem as GB10 hazard #5. If you raise `PARALLEL`, `CONTEXT` or switch to `KV_DTYPE=bf16`, re-check this number first.

### Operations

All from `~/Qwen3.8-Flash-Next-Single-DGX-Spark-TensorFold`:

```sh
./start.sh                     # start (no-op if already running)
./start.sh restart             # stop, then start; new args are validated before stopping
./stop.sh                      # stop and remove the container (cuts off in-flight requests)
docker logs -f qwen38-flash-next-tf
DRY_RUN=1 ./start.sh           # print the docker command, change nothing
CHECKPOINT=int4 ./start.sh restart   # optional INT4-AutoRound checkpoint (about 122 GiB download, about 93 GiB MemAvailable needed)
./start.sh restart --parallel 2 --context 131072   # extra args win over defaults
```

Settings come from the environment or `./.env` (see `scripts/config.sh`). The GB10 hazards above still apply to stopping and starting this container: confirm it exited, wait 45-60 s, and check `free -g` before starting a different GPU container. Do not reuse the earlier idea that `MemAvailable` right after a stop is trustworthy (hazard #2).

### Not done / open items

- **No restart policy.** After a reboot the container will not come back on its own. `docker update --restart unless-stopped qwen38-flash-next-tf` would change that, with the hazard #7 caveat (it would also restart after a crash-reboot).
- **No authentication on :8888.** Set `TENSORFOLD_API_KEY` if the LAN exposure matters. The firewall has not been checked.
- **Client configs on the Mac** were updated the same day, see "pi and omp clients" below.

### LibreChat repoint (2026-10-22)

`~/librechat/librechat.yaml` now uses the endpoint `Spark-Local` with `baseURL: http://host.docker.internal:8888/v1`, model `Qwen3.8-Flash-Next` (also used for chat titles), label "Qwen3.8-Flash-Next (Spark)", and a placeholder `apiKey: sk-local-not-checked` (the new server does not check keys, and LibreChat needs a non-empty value). The old SGLang version, which used :8001 and model `qwen3.8-27b`, is saved as `librechat.yaml.bak-2026-10-22-sglang`. Only the `api` service was restarted (`docker compose restart api`, as `.env`/yaml edits need an explicit restart). Verified: startup log shows the new endpoint loaded, and a completion sent from inside the LibreChat container to `host.docker.internal:8888` returned a normal reply. Old conversations that used `qwen3.8-27b` may need their model switched. The `jest is not defined` errors in the LibreChat startup log come from it loading its own `.spec.js` files as tools and are not related.

### pi and omp clients (2026-10-22)

Both Mac clients were repointed from the SGLang stack to the TensorFold endpoint. Each edited file has a backup beside it named `<file>.bak-2026-10-22`. Old chat history (`sessions/` folders, omp `.db` files) was left alone.

| File | Change |
|---|---|
| `~/.pi/agent/models.json` | `baseUrl` `http://spark-7787.ts.bwt.sh:8000/v1` -> `:8888/v1`; model `id` and `name` `Qwen3.8-27B` -> `Qwen3.8-Flash-Next` (provider key still `Spark`) |
| `~/.pi/agent/settings.json` | `defaultModel` `Qwen3.8-27B` -> `Qwen3.8-Flash-Next` |
| `~/.omp/agent/models.yml` | `baseUrl` `:8001/v1` (old keepalive proxy) -> `:8888/v1`; model `id` `qwen3.8-27b` -> `Qwen3.8-Flash-Next`, `name` -> `Qwen 3.8 Flash Next` (provider key still `spark`) |
| `~/.omp/agent/config.yml` | `modelRoles.advisor` `spark/qwen3.8-27b` -> `spark/Qwen3.8-Flash-Next` |

Model ids are case-sensitive and must match `/v1/models` exactly (`Qwen3.8-Flash-Next`); the old lowercase `qwen3.8-27b` no longer exists. All four files were validated as JSON/YAML, and the endpoint answered from the Mac over the tailnet. Neither tool was run end to end against the new server.

### Thinking behaviour (tested live 2026-10-22)

Thinking is on by default (`THINKING=1`); the reasoning comes back in a separate `reasoning_content` field and the answer in `content`. Tested with a one-line arithmetic question:

| Request | Reasoning tokens |
|---|---|
| default (no flags) | 67 |
| `chat_template_kwargs: {"enable_thinking": false}` | 0 |
| `reasoning_effort: "none"` | 0 |
| `reasoning_effort: "low"` / `"minimal"` | 56 |
| `reasoning_effort: "high"` | 67 (same as default) |

- **Off is reliable** via either `enable_thinking: false` or `reasoning_effort: "none"`. That means pi's existing `thinkingLevelMap` entry (`"off": "none"`) works as intended.
- **Intermediate levels are unproven.** `low`/`minimal` shortened the reasoning slightly and `high` matched the default, but this was one trivial prompt, so it does not show that harder prompts get proportionally more thinking. Treat on/off as dependable and the middle levels as unverified.
- omp's `thinkingFormat: qwen-chat-template` path was not tested, and neither was whether LibreChat renders `reasoning_content` as a thinking block.
- A server-wide default of off would be `THINKING=0` in the repo's `.env` followed by `./start.sh restart`; not done.
