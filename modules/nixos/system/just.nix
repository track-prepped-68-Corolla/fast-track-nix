{
  config,
  lib,
  options,
  pkgs,
  ...
}:

let
  cfg = config.ft.cli;
  flakeDir = config.ft.repoPath;
  scriptsDir = ../../../scripts;
  ftWrapper = pkgs.writeShellScriptBin "ft" ''
    export FT_REPO="${flakeDir}"
    # With no args, just's own `default` recipe would shell out to a bare
    # `just --list`, losing --justfile/--working-directory and searching the
    # caller's cwd instead. Pass --list directly so it never recurses through
    # the recipe.
    if [ "$#" -eq 0 ]; then
      exec ${pkgs.just}/bin/just --shell "${pkgs.bash}/bin/bash" --justfile "${scriptsDir}/ft.just" --working-directory "${flakeDir}" --list
    fi
    exec ${pkgs.just}/bin/just --shell "${pkgs.bash}/bin/bash" --justfile "${scriptsDir}/ft.just" --working-directory "${flakeDir}" "$@"
  '';
in
{
  options.ft.cli = {
    enable = lib.mkEnableOption "Fast Track CLI (ft command)" // {
      default = true;
      description = "Installs `just` along with a small `ft` command that runs the framework's built-in recipes from anywhere on the system. It's on by default since almost every machine wants it. It needs `ft.repoPath` set to your consumer repo's location — turn this off for machines that don't have a real checkout of your repo, like a live ISO or a test-only build.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.ft.repoPath != options.ft.repoPath.default;
        message = "ft.cli.enable requires ft.repoPath to point at your consumer repo's real path — it is still the framework default (\"${options.ft.repoPath.default}\"), so the ft wrapper would run recipes against a path that doesn't exist on this machine.";
      }
    ];

    # The bundled justfiles shell out to these at runtime: age (age-keygen -pq),
    # ssh-to-age and sops for bootstrap secrets-init / capture / tailscale-init /
    # git-init, jq for the
    # bulk-drive (drives.just) recipes, and colmena for the fleet.just recipe.
    # They are not guaranteed on PATH from anywhere else (sops is only pulled in
    # when ft.sops is enabled), so ship them with the CLI itself rather than
    # letting recipes fail mid-run.
    environment.systemPackages = [
      pkgs.just
      pkgs.age
      pkgs.ssh-to-age
      pkgs.sops
      pkgs.jq
      pkgs.colmena
      ftWrapper
    ];
  };
}
