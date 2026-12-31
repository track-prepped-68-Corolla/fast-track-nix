# =============================================================================
# Kexec installer images — flake-parts module
# =============================================================================
#
# For each machine marked with machines/<name>/var/kexec, emits
# packages.<system>.<name>-kexec: a launcher that converts the running Linux box
# into that machine, no USB needed. Three systems are involved:
#
#   installer  nixos-images' kexec installer. Runs from RAM, so it is kept small.
#   core       a minimal bootable NixOS on the machine's real disk layout
#              (modules/installer/kexec-core.nix). Baked into the installer.
#   target     the machine's full configuration. NOT baked in: the core builds
#              it on first boot, from disk, over the network.
#
# The installer formats the disk, installs the core and reboots. The core then
# runs `nixos-rebuild` for the target and reboots into it. Everything after the
# launcher is unattended, because kexec kills whatever started it.
#
# The remote nixos-anywhere `deploy` and live-ISO `deploy-local` paths are
# unaffected; this is purely additive. Driven by `ft bootstrap-kexec`.
# =============================================================================
{ inputs, ... }:
let
  inherit (inputs) nixpkgs nixos-images;
  inherit (nixpkgs) lib;

  machinesLib = import ./lib/machines.nix { inherit inputs; };
  inherit (machinesLib) kexecMachines mkNixosModules;

  mkKexecLauncher =
    machine:
    let
      inherit (machine) name;
      target =
        (lib.nixosSystem {
          specialArgs = { inherit inputs; };
          modules = mkNixosModules machine;
        }).config;

      # Same place `ft deploy` puts the repo. A repoPath outside /src (such as a
      # home directory) can't be created before its owner exists.
      repoPath =
        if lib.hasPrefix "/src/" target.ft.repoPath then
          target.ft.repoPath
        else
          "/src/${baseNameOf target.ft.repoPath}";

      core = lib.nixosSystem {
        modules = [
          (import ../modules/installer/kexec-core.nix { inherit name target repoPath; })
          { nixpkgs.hostPlatform = lib.mkDefault machine.system; }
        ];
      };

      installer = lib.nixosSystem {
        modules = [
          nixos-images.nixosModules.kexec-installer
          (import ../modules/installer/kexec-auto-install.nix {
            inherit name repoPath;
            toplevel = core.config.system.build.toplevel;
            inherit (target.system.build) diskoScript;
          })
          { nixpkgs.hostPlatform = lib.mkDefault machine.system; }
        ];
      };

      launcher = import ../modules/installer/kexec-launcher.nix {
        inherit (installer) pkgs config;
        inherit name;
      };
    in
    # Both need something the unattended install can't provide. Fail the build
    # here, while the old system is still intact.
    lib.throwIf (target.boot.initrd.luks.devices != { })
      "${name}-kexec: the kexec install is unattended and can't ask for a LUKS passphrase. Use `ft deploy` or the live ISO for encrypted machines."
      (
        lib.throwIf (target.ft.diskBtrfs.impermanence.enable or false)
          "${name}-kexec: the core system needs a persistent root to finish the install, so impermanence isn't supported. Use `ft deploy` or the live ISO."
          (launcher // { inherit core installer; })
      );
in
{
  flake.packages = lib.foldr (
    machine: acc:
    lib.recursiveUpdate acc {
      ${machine.system}."${machine.name}-kexec" = mkKexecLauncher machine;
    }
  ) { } kexecMachines;
}
