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
# default. Self-hosting is a URL change: point managementUrl at your own
# management server, switch, then re-enrol (`netbird down`, then `netbird up`
# with a setup key from the new server). Peers are keyed to the management
# server that enrolled them, so the move is one re-login per machine.
#
# Post-quantum: tunnels between peers derive their WireGuard preshared key from
# a hybrid X25519 + ML-KEM-1024 exchange (client >= 0.85.0), in strict mode
# unless allowClassical is set. Both daemon variables are always set, since they
# override whatever an earlier `netbird up` saved in the profile. NetBird's
# Rosenpass integration is deprecated upstream and deliberately not exposed.

let
  cfg = config.ft.netbird;

  # NetBird stores the management URL in config.json as a Go url.URL struct,
  # not a string, so the URL is split into the fields the daemon reads.
  urlParts = builtins.match "(https?)://([^/]+)(/.*)?" cfg.managementUrl;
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
        self-hosted server, set this to your own, switch, then re-enrol each
        machine: `netbird down`, then `netbird up` with a setup
        key issued by the new server (or update the `netbird/setupkey` sops
        secret when `autoJoin` is on).
      '';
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

    allowClassical = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Lets this machine talk to peers that do not run NetBird's ML-KEM
        post-quantum key exchange. Off, no traffic flows to a peer until the
        post-quantum key is in place, so peers without ML-KEM are unreachable.
        On, ML-KEM is still used with every peer that runs it, but the others
        connect with classical X25519 only, and that traffic can be recorded
        today and decrypted once quantum computers can break X25519.

        When rolling out to an existing network, turn this on everywhere first
        and off again once every peer runs ML-KEM: a machine reachable only
        over NetBird is otherwise cut off from peers that are not upgraded yet.
        Phones enable ML-KEM only through MDM or the NetBird account setting
        (Settings → Clients → Post-Quantum Key Exchange). That account setting
        can also force strict mode on a machine that has this option on.
        ML-KEM support is marked experimental upstream.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.autoJoin || config.ft.sops.enable;
        message = "ft.netbird.autoJoin requires ft.sops.enable = true";
      }
      {
        assertion = urlParts != null;
        message = "ft.netbird.managementUrl must look like https://host[:port][/path], got: ${cfg.managementUrl}";
      }
      {
        # An older client ignores the ML-KEM variables and would silently
        # bring up classical tunnels.
        assertion = lib.versionAtLeast config.services.netbird.package.version "0.85.0";
        message = "ft.netbird needs NetBird 0.85.0 or newer for its ML-KEM post-quantum key exchange, got: ${config.services.netbird.package.version}";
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
        # The daemon dials ManagementURL from config.json on boot (merged in
        # from /etc/netbird/config.d by the upstream preStart, so a changed
        # URL replaces the stored one on the next start); `netbird up` takes
        # it from the NB_MANAGEMENT_URL flag environment.
        config.ManagementURL = lib.optionalAttrs (urlParts != null) {
          Scheme = builtins.elemAt urlParts 0;
          Host = builtins.elemAt urlParts 1;
          Path = if builtins.elemAt urlParts 2 == null then "" else builtins.elemAt urlParts 2;
        };
        environment = {
          NB_MANAGEMENT_URL = cfg.managementUrl;
          NB_ENABLE_PQ_MLKEM = "true";
          NB_PQ_MLKEM_STRICT = lib.boolToString (!cfg.allowClassical);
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
