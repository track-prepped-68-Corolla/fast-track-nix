# Komodo on `ft.containers` — Setup Notes

`ft.komodo` (NixOS and Home Manager) deploys the upstream Komodo compose stack
(Core + Periphery + FerretDB/Postgres) with the genuine `docker-compose` binary,
layered on the `ft.containers` runtime substrate. Enable a runtime first, then
Komodo:

```nix
# NixOS — machine config
ft.containers.enable = true;   # docker/podman × rootful/rootless; defaults to rootless podman
ft.komodo.enable = true;       # requires ft.containers with compose.enable (default true)
```

Credentials are split from the non-secret config. The sensitive vars — DB
password, initial admin password, JWT secret, webhook secret — live in a
**credentials env-file**, kept separate from the store-baked `compose.env`:

- **`ft.komodo.sopsEnv.enable = true`** (recommended) sources them from a
  sops-decrypted secret (default key `komodo/env`), so **credentials never touch
  the Nix store**. See *"Storing Komodo credentials in sops"* below.
- **Left off** (default), the `ft.komodo.{dbPassword,adminPassword,jwtSecret,webhookSecret}`
  option defaults are written to the store — fine for a purely local deployment,
  like a compose file you'd commit. Change the admin password after first login.

The separate `[secrets]` tiers (`komodo/core_secrets`, `komodo/periphery_secrets`)
are a **different** feature — they inject `[[KEY]]`-interpolatable values into the
Stacks Komodo *deploys*, not Komodo's own credentials — and are documented later.

## Storing Komodo credentials in sops (`ft.komodo.sopsEnv`)

Enable the sops-backed credentials env-file and populate the `komodo/env` key
(the same sops file the rest of your machine/user uses):

```nix
# NixOS
ft.sops.enable = true;
ft.komodo.sopsEnv.enable = true;   # declares + decrypts the komodo/env key
```

`komodo/env` is a plain env-file (`KEY=VALUE` lines). Only the sensitive vars
need to be present — anything you omit falls back to the store-baked default:

```yaml
komodo:
    env: |
        KOMODO_DATABASE_PASSWORD=<value>
        KOMODO_INIT_ADMIN_PASSWORD=<value>
        KOMODO_JWT_SECRET=<value>
        KOMODO_WEBHOOK_SECRET=<value>
```

`docker-compose` loads this file as its highest-precedence `--env-file`, so the
DB password interpolates into the FerretDB connection URL and the rest reach the
Core container — all at deploy time, never via the store. Override the key name
with `ft.komodo.sopsEnv.secretName` if you prefer a different path.

> **Legacy note:** the pre-compose `ft.komodo` (rootless-Podman `oci-containers`)
> used three separate `komodo/postgres_env`, `komodo/core_env`,
> `komodo/periphery_env` keys instead of the single `komodo/env` above. The
> section immediately below documents those legacy keys and is retained only for
> consumers still carrying the old secrets file.

## Legacy sops env keys (no longer used by `ft.komodo`)

The keys documented in this section — `komodo/postgres_env`, `komodo/core_env`,
`komodo/periphery_env` — belonged to the old rootless-Podman `oci-containers`
module and are **not** read by the compose-based `ft.komodo`. They are retained
here only for consumers still carrying the old secrets file; new deployments can
skip straight to *"Enabling the NixOS module"* below. The optional `[secrets]`
tiers are documented separately under *"Secret format (single TOML blob per
tier)"*.

### `komodo/postgres_env`

Decrypted to `/run/secrets/komodo/postgres_env`. Must be a valid env-file
(one `KEY=VALUE` per line, no shell quoting needed):

```
POSTGRES_USER=komodo
POSTGRES_PASSWORD=<strong-random-password>
POSTGRES_DB=komodo
```

### `komodo/core_env`

Decrypted to `/run/secrets/komodo/core_env`. Set `KOMODO_DATABASE_URL` to match
the credentials above:

```
KOMODO_DATABASE_URL=postgres://komodo:<POSTGRES_PASSWORD>@komodo-postgres:5432/komodo
KOMODO_PASSKEY=<strong-random-passkey>
KOMODO_FIRST_SERVER_ADMIN=admin
KOMODO_FIRST_SERVER_PASSWORD=<initial-admin-password>
```

### `komodo/periphery_env`

Decrypted to `/run/secrets/komodo/periphery_env`. `PERIPHERY_PASSKEY` must match
`KOMODO_PASSKEY` above:

```
PERIPHERY_PASSKEY=<same-value-as-KOMODO_PASSKEY>
```

## YAML structure in secrets.yaml

sops-nix maps `/`-delimited secret names to nested YAML keys:

```yaml
komodo:
    postgres_env: |
        POSTGRES_USER=komodo
        POSTGRES_PASSWORD=<value>
        POSTGRES_DB=komodo
    core_env: |
        KOMODO_DATABASE_URL=postgres://komodo:<value>@komodo-postgres:5432/komodo
        KOMODO_PASSKEY=<value>
        KOMODO_FIRST_SERVER_ADMIN=admin
        KOMODO_FIRST_SERVER_PASSWORD=<value>
    periphery_env: |
        PERIPHERY_PASSKEY=<value>
```

Encrypt with your machine's post-quantum age recipient (`/var/lib/sops-nix/key.pub` on the host).
Verify your `.sops.yaml` `creation_rules` covers `secrets/secrets.yaml`.

## Enabling the NixOS module

In your machine's NixOS configuration, pick a runtime cell with `ft.containers`
and turn on Komodo:

```nix
ft.containers = {
  enable = true;
  runtime = "podman";   # or "docker"
  rootless = true;      # default with podman; set false for a rootful daemon
};
ft.komodo.enable = true;
```

`ft.containers.uid` defaults to `2000` for the rootless service account — change
it if that UID is taken (the rootless socket path derives from it). `ft.komodo`
reaches whichever runtime `ft.containers` set up via `ft.containers.socket`, so no
Komodo-specific socket wiring is needed.

## Enabling the Home Manager module

In your user profile (`users/<username>/default.nix`), enable the user-level
runtime and Komodo (Home Manager is inherently rootless):

```nix
ft.containers.enable = true;   # user-level docker/podman + real docker-compose
ft.sops.enable = true;
ft.komodo.enable = true;
ft.komodo.sopsEnv.enable = true;   # keep credentials in sops (komodo/env)
```

For a standalone Home Manager deployment store the sops keys — `komodo/env` and,
if used, `komodo/{core,periphery}_secrets` — in
`users/<username>/var/secrets.yaml` (the default `sops.defaultSopsFile` set by
`ft.sops`). The compose project and its data live under
`~/.local/share/komodo` by default; override with:

```nix
ft.komodo.dataDir = "/path/to/custom/dir";
```

After `home-manager switch`, reload the user daemon and start the stack:

```sh
systemctl --user daemon-reload
systemctl --user start komodo
```

The stack is a single `komodo` user service running `docker-compose up`; it
pulls the FerretDB/Postgres, Core, and Periphery containers up in dependency
order via the generated compose file — no per-container units to start.

## Post-deploy checklist

1. Komodo Core UI is available at `http://<host>:9120`.
2. Log in with the `KOMODO_INIT_ADMIN_USERNAME` / `KOMODO_INIT_ADMIN_PASSWORD`
   credentials (from `ft.komodo.adminUsername` / the `komodo/env` sops key).
3. Core and Periphery authenticate over the generated key pair automatically
   (`KOMODO_FIRST_SERVER` points Core at `https://periphery:8120`).
4. On subsequent rebuilds the first-server credentials are ignored; change the
   admin password inside Komodo after first login.

## Container dependency note

Start-up ordering is handled by the generated compose file, not by systemd
units. The `postgres` container has a `pg_isready` health check, and `ferretdb`
waits for it with `depends_on: condition: service_healthy`. `core` then depends
on `ferretdb`, and `periphery` on `core`. The single `komodo` unit only waits for
the container runtime's socket before running `docker-compose up -d`.

---

# Injecting secrets into the Stacks Komodo deploys

Komodo's **own** credentials come from the `komodo/env` sops key
(`ft.komodo.sopsEnv`, described above); the `*_env` keys are legacy-only and no
longer read. To instead feed secrets to the **app Stacks/Deployments Komodo
runs**, use Komodo's `[[KEY]]` interpolation:
a `[secrets]` TOML file is loaded into Core and/or Periphery, and any reference
like `SOME_ENV = [[MY_KEY]]` in a Stack/Deployment environment is substituted at
deploy time. The values are hidden from the Komodo UI and scrubbed from logs.

A `[secrets]` section **can only be supplied via a config file** (`--config-path`)
— it cannot be set through environment variables. All modules below therefore
mount a sops-decrypted TOML into the container and start it with
`<bin> --config-path`. Every toggle is **opt-in / off by default**.

Two tiers:

- **Periphery secrets** — host-local to the server the Periphery runs on; never
  traverse the network. Best default. Key: `komodo/periphery_secrets`.
- **Core secrets** — global, available to every resource Core manages. Use only
  when a secret must reach multiple servers. Key: `komodo/core_secrets`.

## Secret format (single TOML blob per tier)

Each key is a Komodo config file containing a `[secrets]` table:

```toml
[secrets]
CLOUDFLARE_TOKEN = "..."
APP_DB_PASSWORD  = "..."
```

Stored in `secrets.yaml` (or `komodo.yaml` for the microVM, below) under the
usual nested layout:

```yaml
komodo:
    periphery_secrets: |
        [secrets]
        CLOUDFLARE_TOKEN = "..."
        APP_DB_PASSWORD  = "..."
    core_secrets: |
        [secrets]
        SHARED_TOKEN = "..."
```

Then, in a Komodo Stack/Deployment environment:

```env
CF_DNS_API_TOKEN=[[CLOUDFLARE_TOKEN]]
```

## Host-local Komodo (`ft.komodo`, NixOS and Home Manager)

Sops already runs on the same host, so enabling a tier declares the key, mounts
its decrypted path into the container, and adds the `--config-path` command:

```nix
ft.komodo.enable = true;
ft.komodo.secrets.periphery.enable = true;   # komodo/periphery_secrets
ft.komodo.secrets.core.enable = true;        # komodo/core_secrets (optional)
```

Populate the keys in the same sops file the base module uses
(`var/secrets/secrets.yaml` for NixOS; `users/<username>/var/secrets.yaml` for
standalone Home Manager).

## Komodo in a microVM (`vms/<name>` + `ft.vmSecrets`)

Here Periphery runs inside a standalone microVM guest (`vms/<name>/`), so
sops-nix runs **inside the guest** too — decrypting on the guest's own
persistent SSH host key. The setup has two halves:

```nix
# vms/docker-vm/default.nix — the guest
ft.komodo.enable = true;
ft.komodo.secrets.periphery.enable = true;   # komodo/periphery_secrets
ft.komodo.secrets.core.enable = true;        # komodo/core_secrets (optional)
ft.vmSecrets.enable = true;                  # guest-side sops plumbing

# machines/<host>/default.nix — the host
ft.repoPath = "/path/to/your/consumer/repo";
ft.microvms.instances.docker-vm = {
  enable = true;
  vmAddressSuffix = 2;
  hostInterface = "eth0";
  shareSecrets = true;                       # share var/secrets into the guest
};
```

Together these:

- add a small persistent volume for the guest's ed25519 host key (mounted at
  `/var/lib/ssh`, so the NixOS-managed `sshd_config` is not shadowed) and enable
  sshd in the guest so the recipient can be read;
- share `<repo>/var/secrets` **read-only** into the guest at `/var/secrets`
  (host side: `shareSecrets`, which requires `ft.repoPath`);
- decrypt `komodo/{periphery,core}_secrets` from **`var/secrets/komodo.yaml`**
  (`ft.vmSecrets.sopsFile`) to `/run/secrets/...` in the guest and load them
  into Core/Periphery.

`komodo.yaml` is a **separate** sops file, encrypted **only** to the guest
recipient — so the guest key cannot decrypt your host's main `secrets.yaml`, even
though the whole (encrypted) `var/secrets` directory is visible in the guest.

See `ft-testing`'s `vms/docker-vm-secrets` + `machines/dockervm-host-secrets`
for a complete, CI-evaluated pair.

### One-time guest recipient bootstrap

The guest's identity does not exist until the guest first boots, so bring the
feature up in two phases (this mirrors how real machines onboard to sops):

1. Enable `ft.vmSecrets` in the guest and `shareSecrets` on the host (leave the
   `ft.komodo.secrets.*` tiers off for now), then deploy. The guest boots and
   generates its persistent post-quantum age identity (`ft.vmSecrets.usePQ`,
   on by default) and ed25519 host key.
2. Read the guest's post-quantum age recipient (it is also printed to the
   guest console, i.e. the host's `journalctl -u microvm@<name>`, when first
   generated):

   ```sh
   ssh <guest> cat /var/lib/ssh/age-pq.pub
   ```

   Don't use `ssh-keyscan <guest-ip> | ssh-to-age`: an SSH host key can only
   yield a classical X25519 recipient.

3. Add that recipient to a `creation_rule` for `komodo.yaml` in
   `var/secrets/.sops.yaml`, then create/encrypt the file:

   ```sh
   sops var/secrets/komodo.yaml   # add the komodo/{periphery,core}_secrets keys
   ```

4. Enable the `ft.komodo.secrets.{periphery,core}` tiers in the guest and
   redeploy. sops-nix decrypts on the persistent host key and Komodo loads the
   `[secrets]` file; `[[KEY]]` references now resolve.

---

# Komodo GitOps — auto-deploy every compose file in `containers/`

The secret injection above handles the values a stack needs; this section is
about getting Komodo to **deploy the stacks themselves** from your consumer
repo's `containers/` directory, GitOps-style, so a `git push` redeploys them.

Komodo deploys sets of resources via a **Resource Sync**: TOML that declares one
git-backed **Stack** per compose file. `ft komodo-sync` generates that TOML for
you from `containers/*.yaml`, so you never hand-write it.

## Generate the sync file

From your consumer repo (anywhere `ft` runs):

```sh
ft komodo-sync                       # server="Local", account=<repo owner>
ft komodo-sync "" my-server my-account  # override the Komodo server / git account
```

This writes `containers/komodo-sync.toml`:

- one `[[stack]]` per top-level `containers/*.yaml` (subdirectories like
  `containers/config/` are ignored), git-backed at your repo + branch, with
  `deploy = true`;
- a self-managing `[[resource_sync]]` pointing back at the file;
- each stack's `environment` populated from a sibling `containers/<name>.env`
  if present (see below);
- any extra `[stack.config]` keys from a sibling `containers/<name>.stack.toml`,
  appended verbatim — e.g. `destroy_before_deploy = true`, which runs
  `compose down` before each deploy. Rootless podman needs that for a stack
  with `network_mode: service:…` or `depends_on` chains: it refuses to remove a
  container that others still depend on, so recreating one fails with "has
  dependent containers which must be removed before it".

`server` must match the Komodo Server resource name Periphery connects as — the
`serverName` option of `ft.komodo` (default `Local`) — set in the guest's
`vms/<name>` when Komodo runs in a microVM.
`account` is the **git account alias configured in Komodo** for private-repo
access (Settings → Git Accounts), not a GitHub username; it defaults to the repo
owner. Pass `account=""` for a public repo.

Re-run `ft komodo-sync` whenever you add or remove a compose file, and commit the
regenerated `containers/komodo-sync.toml`.

### Several Komodo instances from one repo (one folder per host)

Every `komodo-*` recipe takes an optional host first, selecting
`containers/<host>/`. Only a directory's **top-level** compose files are read,
so a host folder is invisible to `containers/`' own sync:

```sh
ft komodo-sync lyra         # -> containers/lyra/komodo-sync.toml
ft komodo-apply lyra        # applies sync "<repo>-lyra-stacks"
ft komodo-deploy lyra       # every stack in containers/lyra/
ft komodo-deploy lyra media # one of them
```

With no host (or `""`), the directory is `FT_KOMODO_DIR`, defaulting to
`containers` — which keeps its historical `<repo>-stacks` sync name; any other
directory's sync is `<repo>-<basename>-stacks`. The auto-apply services take
the directory from `ft.komodo.autoApply.containersDir` (native Komodo) or
`ft.komodoApply.<name>.containersDir` (microVM), e.g. `"containers/lyra"`.

## Supplying compose variables

Compose files interpolate `${VAR}` at deploy time. For each `containers/<name>.yaml`,
add an optional `containers/<name>.env` whose lines become the stack's
`environment`:

```env
PUID=1000
TZ=Europe/London
WIREGUARD_PRIVATE_KEY=[[WIREGUARD_PRIVATE_KEY]]
```

Non-secret defaults sit inline; secret values use Komodo's `[[KEY]]`
interpolation, resolved from the Periphery `[secrets]` wired above (or Komodo
Variables/Secrets). Never commit real secret values here — only `[[KEY]]` refs.

## Applying the sync — no UI (`ft komodo-apply`)

Komodo Core is API-first (the UI is just a client), so the ResourceSync can be
created and executed over the API — nothing needs clicking. `ft komodo-apply`
does exactly that: it derives the repo/branch from `git remote`, **creates the
git-backed ResourceSync if it does not exist** (idempotent), then executes it so
Komodo pulls `containers/komodo-sync.toml` and applies the diff.

```sh
export KOMODO_URL=http://localhost:9120
export KOMODO_API_KEY=$(cat /run/secrets/komodo/api_key)
export KOMODO_API_SECRET=$(cat /run/secrets/komodo/api_secret)

ft komodo-sync            # regenerate the TOML, then commit + push it
ft komodo-apply           # create/update the sync + execute it
```

The only genuine one-time step is creating an **API key** in Komodo (Settings →
API Keys) and storing the key/secret in sops (e.g. `komodo/api_key`,
`komodo/api_secret`) — a normal credential, not a per-deploy click. Run
`ft komodo-apply` from your workstation, from CI on push, or from a deploy hook.

### Forcing deploys (`ft komodo-deploy`)

`deploy = true` on a synced Stack does not always redeploy a changed stack
(Komodo [#1120](https://github.com/moghtech/komodo/issues/1120)). When a push
updated a compose file but the container did not restart, force it over the API:

```sh
ft komodo-deploy "" media # one stack (in containers/)
ft komodo-deploy          # every containers/*.yaml stack
```

## Alternative: auto-deploy on push via webhook

Instead of (or alongside) `ft komodo-apply`, enable the sync's **git webhook**
(copy the webhook URL from the ResourceSync into the repo's GitHub webhooks) so
pushes re-execute it automatically. Pair it with a batch-deploy **Procedure** on
the same webhook to work around #1120.

## Fully hands-off on deploy (`ft.komodo.autoApply` / `ft.komodoApply.<name>`)

An opt-in systemd oneshot runs `ft komodo-apply` automatically after each
rebuild, so every `ft switch` reconciles Komodo with `containers/` — zero
commands. Two entry points depending on where Komodo runs:

**Host-local Komodo (`ft.komodo`):**

```nix
ft.containers.enable = true;
ft.komodo.enable = true;
ft.cli.enable = true;                          # provides the `ft` runner
ft.sops.enable = true;                          # decrypts the API key
ft.repoPath = "/path/to/your/consumer/repo";
ft.komodo.autoApply.enable = true;
```

The oneshot runs after `komodo.service`, waits for Core to answer at
`ft.komodo.host`, then drives `komodo-apply` over the API. Override the sops key
name with `ft.komodo.autoApply.apiEnvSecret` (default `komodo/api_env`). The same
options work in a Home Manager profile — there it's a `systemd --user` oneshot
reading a user `komodo/api_env` sops key.

**microVM Komodo (`vms/<name>`):**

```nix
# on the host
ft.cli.enable = true;
ft.sops.enable = true;
ft.repoPath = "/path/to/your/consumer/repo";
ft.microvms.instances.docker-vm.enable = true;
ft.komodoApply.docker-vm.enable = true;      # name must match the instance
```

This one runs on the **host** (which has the repo checkout, sops, and network
access to the *guest's* Core) as `komodo-apply-<name>.service`, after
`microvm@<name>.service`. It waits for Core at the instance's address (port
`ft.komodoApply.<name>.port`, default `9120`), then drives the same recipe. The
guest runs Komodo headlessly with no repo, which is why this half lives on the
host.

In both cases credentials come from a `komodo/api_env` sops secret in your
`secrets.yaml`:

```yaml
komodo:
    api_env: |
        KOMODO_API_KEY=K-xxxxxxxx
        KOMODO_API_SECRET=S-xxxxxxxx
```

Create the API key once in Komodo → Settings → API Keys. On the very first deploy
(before the key exists) the service just logs a failure and the next `ft switch`
picks it up — nothing blocks. The service is a `RemainAfterExit` oneshot, so it
re-runs on each rebuild; the sync itself is idempotent.

## Managed mode

The generated sync sets `managed = false`, so it never deletes resources it does
not define. Once you are confident the generated file is the single source of
truth for these stacks, flip it to `true` so removing a compose file also removes
its Stack from Komodo.
