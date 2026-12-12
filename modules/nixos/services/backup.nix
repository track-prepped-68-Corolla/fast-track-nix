{
  lib,
  config,
  ...
}:

################################################################################
# BACKUP — scheduled, encrypted, deduplicated backups with restic
################################################################################
#
# A thin, opinionated layer over nixpkgs' services.restic.backups: one backup
# job ("ft") with a destination, a path list, a schedule and a retention
# policy. restic encrypts client-side with a symmetric key (AES-256), which a
# quantum computer doesn't meaningfully weaken, so it fits the post-quantum
# secrets policy without extra work.
#
# The destination is any restic repository string, so the same module serves
# a second local disk, another machine over SFTP, or an object store:
#   /mnt/backup/restic          local path
#   sftp:user@host:/srv/restic  SSH
#   s3:s3.amazonaws.com/bucket  S3 / B2 / R2 (credentials in environmentFile)
#   rclone:remote:path          anything rclone can reach
#
# The repository is created on first run. nixpkgs also installs a
# `restic-ft` wrapper (root only) that already knows the repository and
# password: `sudo restic-ft snapshots`, `sudo restic-ft restore latest
# --target /tmp/restore --include <path>`.

let
  cfg = config.ft.backup;
in
{
  options.ft.backup = {
    enable = lib.mkEnableOption "scheduled restic backups" // {
      description = "Runs a scheduled restic backup of `paths` to `repository`, encrypted with the password in `passwordFile`, creating the repository on first run and pruning old snapshots after each run according to `prune`.";
    };

    repository = lib.mkOption {
      type = lib.types.str;
      example = "sftp:backup@nas:/srv/restic/myhost";
      description = "Where backups go: any restic repository string — a local path, `sftp:user@host:/path`, `s3:…` (also B2/R2 via their S3 endpoints), or `rclone:remote:path`.";
    };

    passwordFile = lib.mkOption {
      type = lib.types.str;
      example = lib.literalExpression "config.sops.secrets.restic-password.path";
      description = "Path to a file holding the repository's encryption password, normally a sops secret. Losing it makes every backup unreadable, so keep a copy somewhere other than the machine being backed up.";
    };

    environmentFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = lib.literalExpression "config.sops.secrets.restic-env.path";
      description = "Optional systemd environment file for the backup job, for object-store credentials such as `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` or `B2_ACCOUNT_ID` / `B2_ACCOUNT_KEY`. Normally a sops secret.";
    };

    paths = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "/var/lib/microvm/my-vm/share/containers" ];
      description = "Absolute paths to back up.";
    };

    exclude = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "*/media/movies"
        "*/cache"
      ];
      description = "restic `--exclude` patterns for files and directories under `paths` to skip, such as bulk media or caches.";
    };

    schedule = lib.mkOption {
      type = lib.types.str;
      default = "daily";
      example = "*-*-* 03:30:00";
      description = "When to run, as a systemd OnCalendar expression. A run missed while the machine was off happens at the next boot.";
    };

    prune = {
      keepDaily = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 7;
        description = "How many most-recent daily snapshots to keep.";
      };

      keepWeekly = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 4;
        description = "How many most-recent weekly snapshots to keep.";
      };

      keepMonthly = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 6;
        description = "How many most-recent monthly snapshots to keep.";
      };
    };

    prepareCommand = lib.mkOption {
      type = lib.types.lines;
      default = "";
      example = ''
        docker exec romm-db sh -c 'mariadb-dump --all-databases -uroot -p"$MARIADB_ROOT_PASSWORD"' > /srv/dumps/romm.sql
      '';
      description = "Shell commands run as root before each backup, e.g. dumping a live database to a file under `paths` so the snapshot holds a consistent copy. A failing command aborts that run.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.paths != [ ];
        message = "ft.backup.enable requires at least one entry in ft.backup.paths.";
      }
    ];

    services.restic.backups.ft = {
      inherit (cfg)
        repository
        passwordFile
        environmentFile
        paths
        exclude
        ;
      initialize = lib.mkDefault true;
      backupPrepareCommand = lib.mkIf (cfg.prepareCommand != "") cfg.prepareCommand;
      timerConfig = {
        OnCalendar = lib.mkDefault cfg.schedule;
        Persistent = lib.mkDefault true;
        RandomizedDelaySec = lib.mkDefault "15m";
      };
      pruneOpts = [
        "--keep-daily ${toString cfg.prune.keepDaily}"
        "--keep-weekly ${toString cfg.prune.keepWeekly}"
        "--keep-monthly ${toString cfg.prune.keepMonthly}"
      ];
    };
  };
}
