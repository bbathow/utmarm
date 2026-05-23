# utmarm — Debian 12 ARM64 coding VM for UTM SE on iPad

A portable Linux dev box that runs in **UTM SE** on iPad Pro (M4), reachable
over SSH from **Terminus** on the same iPad. Pre-loaded with Java 21, Go,
Python, GitHub CLI, sonar-scanner, and the **Claude Code / OpenAI Codex /
GitHub Copilot** CLIs. Code in/out via `git` only — no shared folders.

---

## What you get

| Layer        | Choice                                  | Why |
|--------------|-----------------------------------------|-----|
| Hypervisor   | UTM SE (App Store, TCG-only, no JIT)    | iOS-compatible; no sideload |
| Guest arch   | aarch64 (ARM64)                         | Matches iPad → avoids cross-ISA emulation |
| Guest OS     | Debian 12 ("bookworm") genericcloud     | Tiny, headless, boots in seconds |
| Provisioning | cloud-init NoCloud (`seed.iso`)         | Reproducible; SSH key baked in at build |
| Code in/out  | `git` over the NAT'd outbound network   | Per your "no shared folders" requirement |

---

## Prerequisites (macOS host, one time)

```sh
brew install qemu cdrtools
[[ -f ~/.ssh/id_ed25519.pub ]] || ssh-keygen -t ed25519
```

The pubkey at `~/.ssh/id_ed25519.pub` is baked into `seed.iso`. The matching
**private** key needs to land in Terminus on the iPad (Terminus → Settings →
Keychain → Import).

## Prerequisites (iPad)

- **UTM SE** from the App Store.
- **Terminus** (or Blink, Termius — any SSH client that accepts an Ed25519 key).
- ~5 GB free space for the disk image, plus the runtime overhead.

---

## Build (macOS)

```sh
cd ~/github/bbathow/utmarm
DISK_GB=40 ./build.sh
```

Optional env:

| Var               | Default                    | Notes |
|-------------------|----------------------------|-------|
| `DISK_GB`         | `40`                       | Resized virtual disk size |
| `RAM_MB`          | `4096`                     | Informational only — set in UTM GUI |
| `SSH_PUBKEY_FILE` | `~/.ssh/id_ed25519.pub`    | Public key injected into cloud-init |
| `FORCE_DOWNLOAD`  | `0`                        | `1` to re-fetch the base qcow2 |

Outputs land in `build/`:

```
build/disk-40gb.qcow2     ← the VM disk
build/seed.iso            ← cloud-init NoCloud seed
```

AirDrop both files to the iPad → **Save to Files** → put them somewhere you
can reach from UTM SE's file picker (e.g. *On My iPad / UTM SE / Documents*).

---

## Install in UTM SE (iPad, one-time)

UTM SE's bundle format isn't stable enough to generate from a script, so do
this once in the GUI. Settings to plug in:

1. **`+` → Emulate → Linux → Skip ISO Boot**.
2. **System**
   - Architecture: `ARM64 (aarch64)`
   - System: `QEMU 9.x ARM Virtual Machine (virt)`
   - Memory: `4096` MB (or `2048` if iPadOS is squeezed)
   - CPU Cores: `2` (more doesn't help under TCG)
   - **Force PS/2 controller**: off
3. **Drives**
   - **Add Drive #1** — Interface `VirtIO`, Image type `Disk Image`, **Import** → pick `disk-40gb.qcow2`.
   - **Add Drive #2** — Interface `USB`, Image type `CD/DVD (ISO)`, **Import** → pick `seed.iso`. Mark **read-only**.
4. **Network**
   - Mode: `Shared Network` (this is NAT — user-mode networking under the hood).
   - **Port Forward**: add one rule
     - Protocol `TCP`, Host Address blank, Host Port `2222`, Guest Address blank, Guest Port `22`.
5. **Display** — keep default; you'll mostly use the serial console anyway.
6. **Save**.

> Once it's running cleanly you can right-click → *Edit* → **Remove** the
> `seed.iso` drive. cloud-init has already consumed it; leaving it attached
> is harmless but cosmetic. Don't *delete* the file — keep it for rebuilds.

---

## First boot

1. Tap ▶. Watch the UTM console.
2. First boot runs cloud-init: creates user `dev`, drops your SSH key in, hardens sshd, installs the base packages, prints `utmarm: cloud-init finished` and the SSH hint.
3. Open **Terminus** → New Host → `127.0.0.1`, port `2222`, user `dev`, key `id_ed25519`. Connect.

If SSH refuses, peek at the console:
```
sudo cat /var/log/cloud-init-output.log
```

---

## Heavy provisioning (once, over SSH, inside tmux)

This is the slow pass — JDK 21, Go 1.23, Node LTS, sonar-scanner, three
coding-agent CLIs. Under UTM SE TCG on an M4 Pro this typically takes
**30–60 minutes** of compile/install. Run it under `tmux` so a dropped
SSH session doesn't kill it.

```sh
tmux new -s prov
sudo /usr/local/sbin/provision.sh
# Ctrl-b d to detach;  tmux attach -t prov  to come back.
```

When it finishes, `/var/lib/provisioned` exists with a timestamp.
`exit` and re-SSH so the new `$PATH` (npm globals) takes effect.

---

## Daily use

```sh
# on the iPad:
#   UTM SE → ▶ utmarm
#   Terminus → connect → dev@127.0.0.1:2222

gh auth login                     # once, device-flow works fine
git clone git@github.com:you/x    # or https + gh's stored token
cd x
claude                            # Anthropic API key — set ANTHROPIC_API_KEY or run /login
codex                             # OpenAI Codex CLI
copilot                           # GitHub Copilot CLI
sonar-scanner -Dsonar.host.url=... -Dsonar.login=$SONAR_TOKEN

# clean shutdown before closing UTM SE
sudo poweroff
```

### Where to put API keys

Add to `~/.bashrc` (or use each agent's `login` subcommand if it supports one):
```sh
export ANTHROPIC_API_KEY=...
export OPENAI_API_KEY=...
export SONAR_TOKEN=...
```

### Code only leaves the VM via `git push`

By design. If you need to extract a single file in a pinch:
`gh gist create file.txt` or paste it into a chat with one of the agents — but
the intended path is `git commit && git push`.

---

## Verification checklist

After provisioning, inside the VM:

```sh
java  -version        # openjdk 21
mvn   -v
go    version         # go1.23.x linux/arm64
python3 --version     # 3.11.x
node  -v              # 20.x or 22.x LTS
gh    --version
sonar-scanner -v
claude  --version
codex   --version
copilot --version
ls -l /var/lib/provisioned
```

Cycle the VM once (`sudo poweroff` → restart in UTM SE) to confirm everything
persists in the qcow2 (not just in tmpfs).

---

## Rebuilding / tuning later

- Change disk size: rerun `DISK_GB=80 ./build.sh`, AirDrop the new qcow2, re-import in UTM SE.
- Change RAM: in UTM SE → Edit → System → Memory. No rebuild needed.
- Re-bake SSH key: rerun `SSH_PUBKEY_FILE=~/.ssh/other.pub ./build.sh`, replace `seed.iso` in UTM SE, boot once more (cloud-init only re-runs if you also delete `/var/lib/cloud/` — for a key swap it's easier to just `ssh-copy-id` from a working session).

---

## Troubleshooting

| Symptom                                  | Fix |
|------------------------------------------|-----|
| UTM hangs on the EFI splash              | System → make sure firmware is **UEFI**, not legacy BIOS |
| `ssh dev@127.0.0.1 -p 2222` → refused    | Port forward missing or VM still booting; check `nc -zv 127.0.0.1 2222` |
| cloud-init didn't run                    | `seed.iso` not attached, or volume label isn't `CIDATA`; reattach + reboot |
| `provision.sh` hangs forever on a step   | TCG is slow, not stuck — give it 10 min; if truly stuck, Ctrl-C and rerun (it's idempotent) |
| Out of disk after a few `git clone`s     | Rebuild with larger `DISK_GB`, or `qemu-img resize` on the host and `growpart`+`resize2fs` in the guest |
| Coding agent CLI not found after install | Open a new SSH session — npm globals are on `$PATH` only after `~/.bashrc` re-sources |

---

## Build in CI (GitHub Actions, fully baked)

There's a `.github/workflows/build.yml` that does everything in a
GitHub-hosted ARM runner — including the **30–60 min provisioning step**
— and publishes a fully-baked qcow2 you just download on the iPad. You
import it once in UTM SE and you're ready; no in-VM `provision.sh` run
needed.

### One-time repo setup

```sh
cd ~/github/bbathow/utmarm
git init -b main
git add .
git commit -m "initial utmarm"
gh repo create utmarm --public --source=. --push
```

> Use `--public` if you want **free** ARM runners. Private repos need
> paid ARM runner minutes; if you don't have those, edit
> `.github/workflows/build.yml` and change `runs-on: ubuntu-24.04-arm`
> to `runs-on: ubuntu-24.04`. The bake then runs under TCG and will be
> slow — bump the workflow `timeout-minutes` accordingly.

### Trigger a build

UI: Actions → **build-utmarm** → Run workflow. Inputs:

| Input            | Default                  | Notes |
|------------------|--------------------------|-------|
| `disk_gb`        | `40`                     | Virtual disk size |
| `ssh_pubkey`     | *(blank)*                | If blank, fetched from `https://github.com/<your-handle>.keys` |
| `bake`           | `true`                   | If `true`, cloud-init + `provision.sh` run inside the VM in CI → fully-baked qcow2 |
| `create_release` | `true`                   | Publish a Release with the resulting files |

Or from the CLI: `gh workflow run build-utmarm -f disk_gb=40 -f bake=true`.

Tag pushes (`git tag v0.1.0 && git push --tags`) also trigger a build and always create a release.

### What lands in the release

- `utmarm-40gb.qcow2` — the disk image (already provisioned if `bake=true`)
- `seed.iso` — cloud-init seed with **only your** SSH pubkey (the runner's ephemeral key is removed before this artifact is built)
- `SHA256SUMS`, `manifest.txt`

### Download on the iPad

Open Safari → your repo's Releases page → tap `utmarm-40gb.qcow2` →
**Download** → in the Downloads sheet, tap the file → **Save to Files**
→ pick *On My iPad / UTM SE / Documents*. Then import in UTM SE per the
section above.

If the disk is baked, you can **skip the `seed.iso` drive entirely** —
cloud-init has already run and won't re-run from a fresh seed anyway.

### How the bake works

1. Runner builds `disk.qcow2` + `seed.iso` (`build.sh` with `BAKE_IN_CI=1`).
2. An ephemeral SSH key for the runner is added alongside your key.
3. `ci/run-bake.sh` launches `qemu-system-aarch64` with KVM acceleration, waits for SSH, polls `/var/lib/provisioned` until cloud-init's `runcmd` has fired `provision.sh` and the file exists, runs a smoke test, then `sudo systemctl poweroff`.
4. The seed.iso is rebuilt without the runner's pubkey (artifact hygiene), and the qcow2 is compacted with `qemu-img convert -c`.
5. Upload to release.

The runner's private key never leaves the job; the public key is overwritten in `seed.iso` before publishing. The user-side key in the released `seed.iso` is the one resolved at workflow-dispatch time.

---

## File layout

```
utmarm/
├── build.sh                       ← builder (macOS + Linux)
├── cloud-init/
│   ├── meta-data                  ← NoCloud instance metadata
│   └── user-data.tmpl             ← first-boot config (keys + bake flag injected)
├── ci/
│   └── run-bake.sh                ← boot VM, wait, smoke-test, shut down
├── .github/workflows/build.yml    ← GHA pipeline (ARM runner, KVM bake)
├── README.md                      ← this file
├── .gitignore
└── build/                         ← generated, gitignored
    ├── debian-12-genericcloud-arm64.qcow2
    ├── disk-40gb.qcow2
    ├── utmarm-40gb.qcow2          ← compacted, post-bake (CI only)
    ├── seed-src/{meta-data,user-data}
    └── seed.iso
```
