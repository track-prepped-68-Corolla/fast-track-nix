# =============================================================================
# Kexec unattended auto-install module
# =============================================================================
#
# Added to the kexec INSTALLER system (flake-parts/kexec.nix), NOT to any real
# machine — it lives under modules/installer/ rather than modules/nixos/ so the
# framework module hub never picks it up.
#
# The launcher appends a /ft directory to the initrd holding the consumer repo
# and any NetworkManager profiles. When the image boots, ft-kexec-install:
#   1. checks that the repo arrived, before anything is erased,
#   2. runs the target's disko script (wipe, partition, mount at /mnt),
#   3. installs the baked-in core system, offline,
#   4. copies the repo and network profiles onto the disk, and
#   5. reboots into the core, which builds the real configuration.
{
  name,
  toplevel,
  diskoScript,
  repoPath,
}:
{ lib, pkgs, ... }:
{
  # nixos-images puts the serial console last, which makes it /dev/console and
  # leaves a laptop's screen blank. The last entry wins, so repeat tty0.
  boot.kernelParams = lib.mkAfter [ "console=tty0" ];

  # The initrd is gone after switch-root; keep the payload.
  boot.initrd.systemd.services.ft-kexec-payload = {
    unitConfig = {
      DefaultDependencies = false;
      RequiresMountsFor = "/sysroot";
      ConditionPathExists = "/ft";
    };
    wantedBy = [ "initrd.target" ];
    before = [ "initrd.target" ];
    serviceConfig.Type = "oneshot";
    script = ''
      mkdir -m 700 -p /sysroot/root
      cp -r /ft /sysroot/root/ft
    '';
  };

  systemd.services.ft-kexec-install = {
    description = "Fast Track unattended kexec install (${name})";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      StandardOutput = "journal+console";
      StandardError = "journal+console";
    };
    path = [
      pkgs.nixos-install-tools
      pkgs.nix
      pkgs.util-linux
      pkgs.coreutils
    ];
    script = ''
      set -euo pipefail
      # kmsg reaches every console, whichever one the machine has. <1> (alert)
      # gets it past the default console log level.
      say() { echo "<1>ft-kexec: $*" > /dev/kmsg; }
      trap 'say "install of ${name} FAILED, see: journalctl -u ft-kexec-install"' ERR

      if [ ! -f /root/ft/repo/flake.nix ]; then
        say "no repo in the image, nothing was erased"
        exit 1
      fi

      say "formatting the disk for ${name}"
      ${diskoScript}

      say "installing the core system"
      nixos-install --system ${toplevel} --root /mnt --no-root-passwd --no-channel-copy

      mkdir -p /mnt${dirOf repoPath}
      cp -r /root/ft/repo /mnt${repoPath}
      if [ -d /root/ft/system-connections ]; then
        install -d -m 700 /mnt/etc/NetworkManager/system-connections
        install -m 600 /root/ft/system-connections/* /mnt/etc/NetworkManager/system-connections/
      fi

      say "core system installed, rebooting"
      umount -R /mnt
      systemctl --no-block reboot
    '';
  };
}
