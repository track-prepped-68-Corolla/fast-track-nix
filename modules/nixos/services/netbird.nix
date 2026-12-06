{
  config,
  lib,
  ...
}:

################################################################################
# NETBIRD MESH VPN CLIENT MODULE
################################################################################
#
# Runs the upstream NetBird client (services.netbird, the `default` client:
# `netbird` CLI, netbird.service, wt0 interface) against NetBird Cloud by
# default. Self-hosting is a URL change: point managementUrl/adminUrl at your
# own management server, switch, then re-enrol (`netbird down`, then
# `netbird up` with a setup key from the new server). Peers are keyed to the
# management server that enrolled them, so the move is one re-login per machine.
#
# Post-quantum: no option here yet. NetBird's Rosenpass integration is
# deprecated upstream (v0.84.0) and its ML-KEM replacement is unreleased
# (netbirdio/netbird#7098). A `pq` option lands when ML-KEM ships in a stable
# release that nixpkgs carries.

let
  cfg = config.ft.netbird;
in
{
  options.ft.netbird = {
    enable = lib.mkEnableOption "NetBird mesh VPN client" // {
      description = "Joins the machine to a NetBird mesh network (NetBird Cloud by default, or a self-hosted management server via `ft.netbird.managementUrl`), trusts the wt0 interface in the firewall, and installs the NetBird tray app.";
    };

    enableTrayApp = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Installs the NetBird graphical tray application (`netbird-ui`) and its desktop entry.";
    };

    managementUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://api.netbird.io:443";
      example = "https://netbird.example.com:443";
      description = ''
        URL of the NetBird management server the client enrols with and takes
        its network map from. The default is NetBird Cloud. To move to a
        self-hosted server, set this (and `adminUrl`) to your own, switch, then
        re-enrol each machine: `netbird down`, then `netbird up` with a setup
        key issued by the new server (or update the `netbird/setupkey` sops
        secret when `autoJoin` is on).
      '';
    };

    adminUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://app.netbird.io:443";
      example = "https://netbird.example.com:443";
      description = "URL of the NetBird dashboard the client links to for interactive (SSO) login. Change it together with `managementUrl` when self-hosting.";
    };

    autoJoin = lib.mkOption {
      type = lib.types.bool;
      default = config.ft.sops.enable;
      description = ''
        Declares the `netbird/setupkey` sops secret and logs the client in
        with it automatically on first boot instead of needing an interactive
        `netbird up`. Defaults to whatever `ft.sops.enable` is set to, so any
        machine that already has sops enabled joins automatically. Requires a
        `netbird/setupkey` value in the encrypted secrets file: a reusable
        setup key from the NetBird dashboard (Setup Keys). If that key expires
        or is revoked, rotate it and re-encrypt the secrets file, or newly
        built machines will not join.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.autoJoin || config.ft.sops.enable;
        message = "ft.netbird.autoJoin requires ft.sops.enable = true";
      }
    ];

    services.netbird = {
      # The upstream `default` client: `netbird` CLI, netbird.service, wt0.
      enable = true;
      ui.enable = cfg.enableTrayApp;
      # Loose reverse-path filtering, needed to use routes / exit nodes that
      # other peers advertise (matches ft.tailscale's client default).
      useRoutingFeatures = lib.mkDefault "client";

      clients.default = {
        # NetBird keeps these in config.json as URL structs, so they are passed
        # as the CLI/daemon environment (NB_<FLAG>) that `netbird up` reads.
        environment = {
          NB_MANAGEMENT_URL = cfg.managementUrl;
          NB_ADMIN_URL = cfg.adminUrl;
        };

        login = lib.mkIf cfg.autoJoin {
          enable = true;
          setupKeyFile = config.sops.secrets."netbird/setupkey".path;
          systemdDependencies = lib.optional config.sops.useSystemdActivation "sops-install-secrets.service";
        };
      };
    };

    sops.secrets."netbird/setupkey" = lib.mkIf cfg.autoJoin { };

    # Same trust model as ft.tailscale: reachability between peers is governed
    # by the NetBird access-control policies, not the host firewall.
    networking.firewall.trustedInterfaces = [ config.services.netbird.clients.default.interface ];
  };
}
