{
  lib,
  config,
  inputs,
  pkgs,
  ...
}:

let
  cfg = config.ft.sops;

  # Effective identity file (a consumer may point sops.age.keyFile elsewhere).
  # Its public half sits next to it as <name>.pub, world-readable, so
  # `ft capture` can read the recipient without sudo.
  inherit (config.sops.age) keyFile;
  pubFile = "${lib.removeSuffix ".txt" keyFile}.pub";

  # Ensure keyFile holds a hybrid ML-KEM-768 + X25519 identity, appending one if
  # absent (the file may already hold a TPM/YubiKey plugin identity), then
  # refresh the .pub file from it. Idempotent; never rewrites an existing key.
  # The same logic lives in modules/vm/vm-secrets.nix for microVM guests.
  ensurePQIdentity = ''
    (
      PATH=${
        lib.makeBinPath [
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.age
        ]
      }:$PATH
      key=${lib.escapeShellArg keyFile}
      pub=${lib.escapeShellArg pubFile}
      if ! grep -qs '^AGE-SECRET-KEY-PQ-1' "$key"; then
        echo "generating post-quantum sops age identity in $key..."
        mkdir -p "$(dirname "$key")"
        (umask 077 && age-keygen -pq >> "$key")
      fi
      grep -m1 '^AGE-SECRET-KEY-PQ-1' "$key" | age-keygen -y > "$pub.tmp"
      chmod 0644 "$pub.tmp"
      mv "$pub.tmp" "$pub"
    )
  '';

  # sops-nix installs secrets either from activation scripts or (with
  # systemd-sysusers/userborn) from systemd units; the identity must exist
  # before whichever runs, including the neededForUsers variant.
  regularSecrets = lib.filterAttrs (_: v: !v.neededForUsers) config.sops.secrets;
  secretsForUsers = lib.filterAttrs (_: v: v.neededForUsers) config.sops.secrets;
  usePQActivation = cfg.usePQ && !config.sops.useSystemdActivation;
in
{
  imports = [ inputs.sops-nix.nixosModules.sops ];

  options.ft.sops = {
    enable = lib.mkEnableOption "sops-nix secret management" // {
      description = "Sets up encrypted secrets management, pointing sops-nix at the consumer flake's own copy of `var/secrets/secrets.yaml` (in the Nix store, so each deploy carries the encrypted file that matches it) and decrypting with the machine's post-quantum age identity (`ft.sops.usePQ`, on by default). Hardware-token identities (`ft.sops.useTPM` / `ft.sops.useYubikey`) are classical, so a file encrypted to them is only as strong as that recipient.";
    };
    useTPM = lib.mkEnableOption "TPM2 for decryption via age-plugin-tpm" // {
      description = "Adds `age-plugin-tpm`, turns on the TPM2 subsystem, and points sops at the age identity in `/var/lib/sops-nix/key.txt`, which the TPM plugin fills in.";
    };
    useYubikey = lib.mkEnableOption "Yubikey for decryption via age-plugin-yubikey" // {
      description = "Adds `age-plugin-yubikey`, starts the `pcscd` service for smart-card access, and points sops at the age identity stub in `/var/lib/sops-nix/key.txt`, which the YubiKey plugin fills in.";
    };
    usePQ = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Decrypts with a post-quantum (hybrid ML-KEM-768 + X25519) age identity. On activation, before any secret is decrypted, an identity is generated into `/var/lib/sops-nix/key.txt` if that file doesn't already hold one (it is appended, so a TPM or YubiKey plugin identity in the same file is kept), and its public `age1pq1…` recipient is written to `/var/lib/sops-nix/key.pub`. Put that recipient in `.sops.yaml` instead of the one derived from the SSH host key: an SSH host key can only ever yield a classical X25519 recipient, and encrypted files in a git repo can be copied today and decrypted once X25519 is broken. The SSH host key stays a decryption identity, so files not yet re-keyed keep working. Turning this off also requires `ft.sops.allowClassical`.";
    };
    allowClassical = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Acknowledges running `ft.sops` without a post-quantum identity, and is required to set `ft.sops.usePQ = false`. Without one, the only recipients this machine can have are classical (X25519 from the SSH host key, or P-256 from the TPM/YubiKey plugins), so every secrets file it can decrypt is open to anyone who keeps a copy of it until quantum computers can break those curves.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        # Deliberate friction: dropping the post-quantum identity leaves this
        # machine with classical-only recipients, so it must be acknowledged.
        assertion = cfg.usePQ || cfg.allowClassical;
        message = "ft.sops.usePQ = false leaves this machine with only classical (X25519/P-256) sops recipients, so its secrets can be decrypted by anyone who keeps a copy of the encrypted files once those curves are broken. If that is really intended, also set ft.sops.allowClassical = true.";
      }
    ];

    environment.systemPackages = [
      pkgs.sops
      pkgs.age
    ]
    ++ lib.optional cfg.useTPM pkgs.age-plugin-tpm
    ++ lib.optional cfg.useYubikey pkgs.age-plugin-yubikey;

    services.pcscd.enable = lib.mkIf cfg.useYubikey (lib.mkDefault true);
    security.tpm2.enable = lib.mkIf cfg.useTPM (lib.mkDefault true);

    sops = {
      # The consumer flake's copy (inputs.self is the consumer in the merged
      # input set), not a ft.repoPath runtime path: a deploy from comin or
      # colmena never updates the on-disk checkout, and a stale checkout
      # missing a referenced file makes sops-install-secrets reject every
      # secret. A string, not a path literal, so a repo without the file
      # still evaluates. Still encrypted in the store.
      defaultSopsFile = lib.mkDefault "${inputs.self}/var/secrets/secrets.yaml";
      validateSopsFiles = false;
      age = {
        sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
        keyFile = lib.mkIf (cfg.usePQ || cfg.useTPM || cfg.useYubikey) (
          lib.mkDefault "/var/lib/sops-nix/key.txt"
        );
      };
      gnupg.sshKeyPaths = [ ];
    };

    system.activationScripts = lib.mkIf usePQActivation (
      {
        ft-sops-pq-identity = lib.stringAfter [ "specialfs" ] ensurePQIdentity;
      }
      // lib.optionalAttrs (regularSecrets != { }) {
        setupSecrets.deps = [ "ft-sops-pq-identity" ];
      }
      // lib.optionalAttrs (secretsForUsers != { }) {
        setupSecretsForUsers.deps = [ "ft-sops-pq-identity" ];
      }
    );

    systemd.services.ft-sops-pq-identity = lib.mkIf (cfg.usePQ && config.sops.useSystemdActivation) {
      description = "Ensure the post-quantum sops age identity exists";
      wantedBy = [
        "sops-install-secrets.service"
        "sops-install-secrets-for-users.service"
      ];
      before = [
        "sops-install-secrets.service"
        "sops-install-secrets-for-users.service"
      ];
      unitConfig = {
        DefaultDependencies = "no";
        RequiresMountsFor = [ (dirOf keyFile) ];
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ensurePQIdentity;
    };
  };
}
