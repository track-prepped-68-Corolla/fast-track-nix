{
  config,
  lib,
  pkgs,
  ...
}:

################################################################################
# GUEST-SIDE HOST-SHARED SOPS SECRETS
#
# The guest half of the decoupled secrets flow: wires sops-nix inside a
# standalone microVM guest so it can decrypt secrets from the consumer's sops
# tree, which the host shares in read-only at /var/secrets (see the host half,
# ft.microvms.instances.<name>.shareSecrets). The guest decrypts on its OWN
# identities, kept on a persistent volume so they survive rebuilds and no host
# key material is baked into the image: a post-quantum age identity (usePQ, the
# default) and its ed25519 SSH host key.
#
# The encrypted keys themselves are declared by whatever consumes them (e.g.
# ft.komodo.secrets.{core,periphery}); this module only provides the plumbing:
# the age identity, the sshd that serves its public key for the one-time
# recipient bootstrap, and the mount of the shared secrets.
#
# Guest-only: it sets guest options (microvm.volumes/shares), which don't exist
# on a real host, so it lives in the modules/vm/ subtree and is injected into
# guests by flake-parts/vms.nix — NOT via the modules/nixos hub. Enable it in a
# vms/<name>; inert unless enabled.
################################################################################

let
  cfg = config.ft.vmSecrets;
  # The guest's persistent host key doubles as the sops age identity. It lives on
  # its own volume (below), not /etc/ssh, so it survives guest rebuilds.
  hostKey = "/var/lib/ssh/ssh_host_ed25519_key";
  # Post-quantum (hybrid ML-KEM-768 + X25519) age identity on the same volume,
  # with its world-readable public recipient beside it.
  pqKey = "/var/lib/ssh/age-pq.key";
  pqPub = "/var/lib/ssh/age-pq.pub";
  regularSecrets = lib.filterAttrs (_: v: !v.neededForUsers) config.sops.secrets;
  ensurePQIdentity = ''
    (
      PATH=${
        lib.makeBinPath [
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.age
        ]
      }:$PATH
      if ! grep -qs '^AGE-SECRET-KEY-PQ-1' ${pqKey}; then
        # age-keygen prints "Public key: age1pq1…" to the console — the
        # recipient for .sops.yaml (also in ${pqPub}).
        echo "generating post-quantum sops age identity in ${pqKey}..."
        mkdir -p "$(dirname ${pqKey})"
        (umask 077 && age-keygen -pq >> ${pqKey})
      fi
      grep -m1 '^AGE-SECRET-KEY-PQ-1' ${pqKey} | age-keygen -y > ${pqPub}.tmp
      chmod 0644 ${pqPub}.tmp
      mv ${pqPub}.tmp ${pqPub}
    )
  '';
in
{
  options.ft.vmSecrets = {
    enable = lib.mkEnableOption "host-shared sops secrets for a microVM guest" // {
      description = "Wires sops-nix inside a microVM guest so it can decrypt secrets from the consumer's sops tree, which the host shares in read-only at /var/secrets. The guest keeps its decryption identities on their own persistent volume (a post-quantum age identity, see `usePQ`, and an ed25519 SSH host key), sshd is enabled so the recipient can be fetched for the one-time .sops.yaml bootstrap, and the shared secrets are mounted. Pair with ft.microvms.instances.<name>.shareSecrets on the host and a consumer of the keys such as ft.komodo.secrets.*. Enable it in a vms/<name>.";
    };

    sopsFile = lib.mkOption {
      type = lib.types.str;
      default = "komodo.yaml";
      description = "Filename inside the shared /var/secrets directory holding this guest's sops-encrypted secrets (encrypted to the guest's age recipient). Becomes the guest's sops defaultSopsFile.";
    };

    refreshInterval = lib.mkOption {
      type = lib.types.str;
      default = "1min";
      description = "How often the guest checks the shared sops file for changes. A secret-only edit on the host doesn't change the guest's build, so the guest is neither rebuilt nor restarted by a host switch; when the file's hash changes, the guest re-runs activation, which re-decrypts its secrets and restarts any units that list them in restartUnits. A systemd OnUnitActiveSec time span.";
    };

    usePQ = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Decrypts with a post-quantum (hybrid ML-KEM-768 + X25519) age identity. On activation, before any secret is decrypted, the guest generates one at `/var/lib/ssh/age-pq.key` on its persistent key volume if it isn't there yet, and writes its public `age1pq1…` recipient to `/var/lib/ssh/age-pq.pub` (and to the console when first generated, so it shows in the host's `journalctl -u microvm@<name>`). Fetch it with `ssh <guest> cat /var/lib/ssh/age-pq.pub` and put it in `.sops.yaml` instead of the recipient derived from the SSH host key via ssh-keyscan, which can only ever be classical X25519. The SSH host key stays a decryption identity, so files not yet re-keyed keep working. Turning this off also requires `ft.vmSecrets.allowClassical`.";
    };

    allowClassical = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Acknowledges running `ft.vmSecrets` without a post-quantum identity, and is required to set `ft.vmSecrets.usePQ = false`. The guest's only recipient is then the classical X25519 one derived from its SSH host key, so its secrets file is open to anyone who keeps a copy of it until quantum computers can break X25519.";
    };

    sshKeyVolumeSize = lib.mkOption {
      type = lib.types.int;
      default = 16;
      description = "Size, in MiB, of the persistent volume that stores the guest's sops decryption identities (the post-quantum age identity and the ed25519 SSH host key). Both are tiny, so the default is ample.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        # Deliberate friction, mirroring ft.sops.allowClassical.
        assertion = cfg.usePQ || cfg.allowClassical;
        message = "ft.vmSecrets.usePQ = false leaves this guest with only a classical X25519 sops recipient, so its secrets can be decrypted by anyone who keeps a copy of the encrypted file once X25519 is broken. If that is really intended, also set ft.vmSecrets.allowClassical = true.";
      }
    ];

    # Persistent volume for the guest's ed25519 host key. Left unwrapped so it
    # merges (concatenates) with the guest's own microvm.volumes.
    microvm.volumes = [
      {
        image = "/var/lib/microvm/${config.networking.hostName}/sshkeys.img";
        mountPoint = "/var/lib/ssh";
        size = cfg.sshKeyVolumeSize;
      }
    ];

    # Read-only share of the host's sops tree (host path provisioned by
    # ft.microvms.instances.<name>.shareSecrets). mkDefault so it CONCATENATES
    # with the guest baseline's mkDefault auto host-share (equal priority = both
    # kept) rather than replacing it — a secrets VM still keeps /srv/host-share.
    # A vms/<name> that sets microvm.shares at normal priority overrides both.
    microvm.shares = lib.mkDefault [
      {
        source = "/var/lib/microvm/${config.networking.hostName}/secrets";
        mountPoint = "/var/secrets";
        tag = "vm-secrets";
        proto = "virtiofs";
      }
    ];

    # sops-nix decrypts during activation, which current NixOS runs in the
    # initrd (initrd-nixos-activation) — before ordinary filesystems are up.
    # Without neededForBoot, the secrets share and the host-key volume are not
    # mounted yet, sops-install-secrets fails on a missing sopsFile, and no
    # secret exists until activation is re-run by hand. Mount both in the
    # initrd instead.
    fileSystems = {
      "/var/secrets".neededForBoot = true;
      "/var/lib/ssh".neededForBoot = true;
    };
    boot.initrd.availableKernelModules = [ "virtiofs" ];

    # Persist the guest's ed25519 host key so it stays a stable decryption
    # identity (and, with usePQ off, the age recipient ssh-keyscan reads for the
    # one-time .sops.yaml bootstrap). sshd also serves the PQ recipient fetch.
    services.openssh = {
      enable = lib.mkDefault true;
      # Unwrapped so a vms/<name> can add its own host keys and have them merge.
      hostKeys = [
        {
          path = hostKey;
          type = "ed25519";
        }
      ];
      settings = {
        PasswordAuthentication = lib.mkDefault false;
        KbdInteractiveAuthentication = lib.mkDefault false;
      };
    };

    # Guest sops-nix: decrypt <sopsFile> from the shared /var/secrets on the
    # guest's own host key. The keys are declared by their consumer (e.g.
    # ft.komodo.secrets.*), so none are listed here. sops-nix itself is already
    # imported by the framework's ft.sops module (hub-level, unconditional), so
    # the `sops` option exists here without an explicit import.
    # Pick up secret-only changes. The share is live, but sops only decrypts at
    # activation, and a host switch neither rebuilds nor restarts the guest
    # when only a secret changed. Poll the file's hash (inotify doesn't see
    # host-side writes through virtiofs) and re-run activation when it changes;
    # sops-nix then restarts whatever lists the changed secret in restartUnits.
    systemd.services.vm-secrets-refresh = {
      description = "Re-decrypt host-shared sops secrets when ${cfg.sopsFile} changes";
      serviceConfig.Type = "oneshot";
      path = [ pkgs.coreutils ];
      script = ''
        f=/var/secrets/${cfg.sopsFile}
        state=/run/vm-secrets-refresh.sha256
        [ -r "$f" ] || exit 0
        new=$(sha256sum "$f" | cut -d" " -f1)
        old=$(cat "$state" 2>/dev/null || true)
        echo "$new" > "$state"
        # First run after boot: boot activation already decrypted this file.
        [ -n "$old" ] || exit 0
        if [ "$new" != "$old" ]; then
          echo "${cfg.sopsFile} changed — re-running activation to re-decrypt secrets"
          /run/current-system/activate
        fi
      '';
    };
    systemd.timers.vm-secrets-refresh = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = cfg.refreshInterval;
      };
    };

    # Post-quantum identity: generated before sops decrypts (same logic as
    # ft.sops.usePQ in modules/nixos/system/sops.nix), from an activation script
    # or a systemd unit depending on how sops-nix installs secrets.
    system.activationScripts = lib.mkIf (cfg.usePQ && !config.sops.useSystemdActivation) (
      {
        ft-vm-secrets-pq-identity = lib.stringAfter [ "specialfs" ] ensurePQIdentity;
      }
      // lib.optionalAttrs (regularSecrets != { }) {
        setupSecrets.deps = [ "ft-vm-secrets-pq-identity" ];
      }
    );

    systemd.services.ft-vm-secrets-pq-identity =
      lib.mkIf (cfg.usePQ && config.sops.useSystemdActivation)
        {
          description = "Ensure the guest's post-quantum sops age identity exists";
          wantedBy = [ "sops-install-secrets.service" ];
          before = [ "sops-install-secrets.service" ];
          unitConfig = {
            DefaultDependencies = "no";
            RequiresMountsFor = [ "/var/lib/ssh" ];
          };
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ensurePQIdentity;
        };

    sops = {
      defaultSopsFile = lib.mkDefault "/var/secrets/${cfg.sopsFile}";
      validateSopsFiles = lib.mkDefault false;
      age.sshKeyPaths = [ hostKey ];
      age.keyFile = lib.mkIf cfg.usePQ (lib.mkDefault pqKey);
      gnupg.sshKeyPaths = [ ];
    };
  };
}
