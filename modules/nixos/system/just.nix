{
  config,
  lib,
  options,
  pkgs,
  ...
}:

let
  cfg = config.ft.cli;
  scriptsDir = ../../../scripts;
  # Where the wrapper finds the consumer repo. Normally the fixed ft.repoPath;
  # with repoFromCwd (machines with no fixed checkout, e.g. the live ISO) it is
  # resolved at run time from the git repo containing the caller's cwd.
  resolveRepo =
    if cfg.repoFromCwd then
      ''
        FT_REPO="$(${pkgs.git}/bin/git rev-parse --show-toplevel 2>/dev/null || pwd)"
        if [ ! -f "$FT_REPO/flake.nix" ]; then
          echo "ft: run ft from inside your consumer repo (no flake.nix found in $FT_REPO)" >&2
          exit 1
        fi
        export FT_REPO
      ''
    else
      ''
        export FT_REPO="${config.ft.repoPath}"
      '';
  ftWrapper = pkgs.writeShellScriptBin "ft" ''
    ${resolveRepo}
    # With no args, just's own `default` recipe would shell out to a bare
    # `just --list`, losing --justfile/--working-directory and searching the
    # caller's cwd instead. Pass --list directly so it never recurses through
    # the recipe.
    if [ "$#" -eq 0 ]; then
      exec ${pkgs.just}/bin/just --shell "${pkgs.bash}/bin/bash" --justfile "${scriptsDir}/ft.just" --working-directory "$FT_REPO" --list
    fi
    exec ${pkgs.just}/bin/just --shell "${pkgs.bash}/bin/bash" --justfile "${scriptsDir}/ft.just" --working-directory "$FT_REPO" "$@"
  '';
in
{
  options.ft.cli = {
    enable = lib.mkEnableOption "Fast Track CLI (ft command)" // {
      default = true;
      description = "Installs `just` along with a small `ft` command that runs the framework's built-in recipes from anywhere on the system. It's on by default since almost every machine wants it. It needs `ft.repoPath` set to your consumer repo's location (or `ft.cli.repoFromCwd`) — turn this off for machines that don't have a real checkout of your repo, like a test-only build.";
    };

    repoFromCwd = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Find the consumer repo from the current directory instead of `ft.repoPath`: `ft` uses the top of the git repo you run it in (or the directory itself outside git) and refuses to run if that has no flake.nix. For machines with no fixed checkout of your repo, such as the live ISO (`ft.liveIso` turns this on).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.repoFromCwd || config.ft.repoPath != options.ft.repoPath.default;
        message = "ft.cli.enable requires ft.repoPath to point at your consumer repo's real path (or ft.cli.repoFromCwd) — it is still the framework default (\"${options.ft.repoPath.default}\"), so the ft wrapper would run recipes against a path that doesn't exist on this machine.";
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
