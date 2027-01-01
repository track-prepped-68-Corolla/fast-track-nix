# =============================================================================
# Kexec core system — the small NixOS that finishes the install
# =============================================================================
#
# Built by flake-parts/kexec.nix, NOT part of any real machine — it lives under
# modules/installer/ rather than modules/nixos/ so the framework module hub never
# picks it up.
#
# Its closure has to fit in RAM inside the kexec image, so it holds only what is
# needed to boot the target's disk layout, get online and run nixos-rebuild. On
# first boot ft-finish-install builds the machine's real configuration from the
# repo on disk and reboots into it.
#
# It uses `nixos-rebuild boot` plus a reboot, not `switch`: a live switch would
# stop ft-finish-install itself (the target doesn't have it) halfway through.
{
  name,
  target,
  repoPath,
}:
{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}:
let
  # Only the mounts this system needs. The target may also mount data disks or
  # network shares that would only delay or break the boot here.
  neededMounts = [
    "/"
    "/nix"
    "/nix/store"
    "/boot"
    "/boot/efi"
    "/efi"
    "/etc"
    "/usr"
    "/var"
    "/var/lib"
    "/var/log"
    "/src"
  ];

  # Wi-Fi blobs only: all of linux-firmware is several hundred MB.
  wifiFirmware = pkgs.runCommand "wifi-firmware" { } ''
    src=${pkgs.linux-firmware}/lib/firmware
    dst=$out/lib/firmware
    mkdir -p "$dst"
    cd "$src"
    for path in iwlwifi-* intel/iwlwifi ath9k_htc ath10k ath11k ath12k \
      rtlwifi rtw88 rtw89 mediatek/mt7* mt76* brcm cypress; do
      [ -e "$path" ] || continue
      cp -r --no-dereference --parents --no-preserve=mode "$path" "$dst"
    done
    # Links to blobs that weren't copied.
    find "$dst" -xtype l -delete
  '';
in
{
  imports = [ "${modulesPath}/profiles/minimal.nix" ];

  # --- Same machine identity and boot chain as the target ---
  networking.hostName = target.networking.hostName;
  system.stateVersion = target.system.stateVersion;

  fileSystems = lib.mapAttrs (_: fs: {
    inherit (fs)
      device
      fsType
      options
      neededForBoot
      ;
  }) (lib.filterAttrs (mount: _: lib.elem mount neededMounts) target.fileSystems);

  boot = {
    # The target's kernel, so its initrd module list applies and the target
    # build doesn't have to fetch a second kernel.
    inherit (target.boot) kernelPackages;
    # Plus virtual disks, which a facter report from real hardware doesn't list:
    # a core that can't find its disk is stuck, with the old system already gone.
    initrd.availableKernelModules = target.boot.initrd.availableKernelModules ++ [
      "virtio_pci"
      "virtio_blk"
      "virtio_scsi"
    ];
    # Kernel messages (and so ft-kexec's progress) on both serial and screen; the
    # last one, the screen, also gets the build output.
    kernelParams = lib.optional pkgs.stdenv.hostPlatform.isx86_64 "console=ttyS0,115200" ++ [
      "console=tty0"
    ];
    loader = {
      efi = {
        inherit (target.boot.loader.efi) canTouchEfiVariables efiSysMountPoint;
      };
      limine.enable = target.boot.loader.limine.enable;
      systemd-boot.enable = target.boot.loader.systemd-boot.enable;
      grub = {
        inherit (target.boot.loader.grub)
          enable
          devices
          efiSupport
          efiInstallAsRemovable
          ;
      };
    };
  };

  # --- Network: wired DHCP, or the Wi-Fi profiles carried over by the launcher ---
  networking.networkmanager.enable = true;
  networking.modemmanager.enable = false;
  hardware.firmware = lib.optional target.hardware.enableRedistributableFirmware wifiFirmware;
  hardware.wirelessRegulatoryDatabase = true;

  # --- Nix: the target's caches, so its closure is downloaded, not compiled ---
  nix = {
    inherit (target.nix) package;
    settings = {
      inherit (target.nix.settings) substituters trusted-public-keys;
      experimental-features = [
        "nix-command"
        "flakes"
      ];
      fallback = true;
    };
  };
  # Everything comes from the repo's own lock file; don't ship a nixpkgs copy.
  nixpkgs.flake = {
    setNixPath = false;
    setFlakeRegistry = false;
  };
  environment.systemPackages = [ pkgs.gitMinimal ];

  # Temporary, console-only access for when the build fails (bad config, no
  # network). There are no accounts yet: creating them here would stop the
  # target's initialPassword from being applied.
  services.getty.autologinUser = "root";
  users.allowNoPasswordLogin = true;
  users.motd = ''

    This is the temporary core system for "${name}". It is building the real
    configuration and will reboot by itself when that is done.

      progress:   journalctl -fu ft-finish-install
      Wi-Fi:      nmtui
      repo:       ${repoPath}
      retry now:  systemctl restart ft-finish-install
  '';

  systemd.services.ft-finish-install = {
    description = "Build ${name}'s real configuration and reboot into it";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    path = [
      config.nix.package
      config.system.build.nixos-rebuild
      config.systemd.package
      pkgs.gitMinimal
    ];
    environment.HOME = "/root";
    # Keep retrying: the usual failure is a network that isn't up yet.
    unitConfig.StartLimitIntervalSec = 0;
    serviceConfig = {
      Type = "oneshot";
      Restart = "on-failure";
      RestartSec = "60s";
      TimeoutStartSec = "infinity";
      StandardOutput = "journal+console";
      StandardError = "journal+console";
    };
    script = ''
      # kmsg reaches every console, whichever one the machine has. <1> (alert)
      # gets it past the default console log level.
      echo "<1>ft-kexec: core system is up, building ${name}" > /dev/kmsg
      nixos-rebuild boot --flake ${lib.escapeShellArg "${repoPath}#${name}"}
      echo "<1>ft-kexec: ${name} is built, rebooting into it" > /dev/kmsg
      systemctl --no-block reboot
    '';
  };
}
