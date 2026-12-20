{
  lib,
  pkgs,
  config,
  inputs,
  ...
}:

################################################################################
# STEAM CONFIG MODULE (Home Manager) — declarative per-game Steam settings
################################################################################
#
# Home Manager counterpart of the NixOS ft.steamConfig module. Useful on
# standalone Home Manager systems or non-NixOS distros that already ship
# Steam (SteamOS, Bazzite) and just need the per-game config layer.

let
  cfg = config.ft.steamConfig;
in
{
  imports = [ inputs.steam-config-nix.homeModules.default ];

  options.ft.steamConfig = {
    enable = lib.mkEnableOption "declarative Steam per-game config" // {
      description = "Lets you manage Steam's per-game settings declaratively — launch options, compatibility tool overrides, and shortcuts for non-Steam games — instead of clicking through Steam's own settings. Once enabled, configure individual games under `programs.steam.config.apps` and `programs.steam.config.nonSteamApps`. This is the Home Manager counterpart of the NixOS `ft.steamConfig` module, meant for standalone Home Manager systems or non-NixOS distros.";
    };

    isolateNativeShortcuts = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Launch native non-Steam shortcuts (those under `programs.steam.config.nonSteamApps` with no `compatTool`) without Steam's runtime environment: `LD_LIBRARY_PATH` and `LD_PRELOAD` are unset in each shortcut's wrapper, and again immediately before the shortcut's own executable (a compatibility tool such as the Legacy Steam Runtime sits inside Steam's `%command%`, after the wrapper, and sets them back). Steam's default Legacy Steam Runtime puts its own old libraries first on `LD_LIBRARY_PATH`, ahead of a Nix-store program's RUNPATH, so programs linking libcurl, NSS, Qt and the like load the wrong versions and abort. The variables are set with `lib.mkDefault`, so one shortcut can still set its own `env` value. Does not affect shortcuts with a `compatTool`, or one switched to a Steam Linux Runtime container or Proton in Steam's UI.";
    };
  };

  # Extends steam-config-nix's per-app submodule (merged with its own type):
  # native shortcuts drop Steam's runtime LD_LIBRARY_PATH / LD_PRELOAD.
  options.programs.steam.config.nonSteamApps = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submoduleWith {
        modules = [
          (
            { config, ... }:
            {
              config = lib.mkIf (cfg.isolateNativeShortcuts && config.compatTool == null) {
                env = {
                  LD_LIBRARY_PATH = lib.mkDefault null;
                  LD_PRELOAD = lib.mkDefault null;
                };
                # Steam puts the shortcut's compat tool (the Legacy Steam
                # Runtime by default) inside %command%, so it runs after the
                # wrapper's unset and sets LD_LIBRARY_PATH again. Insert an
                # `env -u` right before the target in the command line, so the
                # variables are dropped at the last exec, whatever runs first.
                preHook = ''
                  for i in "''${!game_command[@]}"; do
                    if [ "''${game_command[i]}" = ${lib.escapeShellArg (toString config.target)} ]; then
                      game_command=("''${game_command[@]:0:i}" ${lib.getExe' pkgs.coreutils "env"} -u LD_LIBRARY_PATH -u LD_PRELOAD "''${game_command[@]:i}")
                      break
                    fi
                  done
                '';
              };
            }
          )
        ];
      }
    );
  };

  config = lib.mkIf cfg.enable {
    programs.steam.config = {
      enable = lib.mkDefault true;
      # Writing config files while Steam holds them open risks corruption;
      # close it (without killing any running game) before applying changes.
      onSteamRunning = lib.mkDefault "close";
    };
  };
}
