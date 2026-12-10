{
  pkgs,
  lib,
  config,
  ...
}:

################################################################################
# WAYDROID — Android in an LXC container, with an optional pinned Android TV image
################################################################################
#
# image = "lineage" keeps upstream Waydroid's own flow: run `sudo waydroid init`
# once and it downloads LineageOS from the official OTA channel.
#
# image = "androidtv" pins a WayDroid-ATV build (LineageOS-based Android TV) as
# fixed-output fetches and serves it from /etc/waydroid-extra/images, the path
# Waydroid treats as "pre-installed images". The ft-waydroid-init oneshot then
# runs `waydroid init -f` once, and again only when the pinned image or
# `properties` change. Android user data (~/.local/share/waydroid) survives a
# re-init; the system overlay does not.
#
# The images are pinned by the sha256 the publisher lists as each zip's `id` in
# its OTA index (https://waydroid-atv.github.io/ota/a16-tv/...), the same value
# `waydroid upgrade` verifies downloads against. Bump all three together.
#
# `launcher` (ft-waydroid-app) runs a Waydroid session inside cage, a
# single-window kiosk Wayland compositor, so it works both as a fullscreen
# "game" under Steam Gaming Mode's gamescope and as a window on a desktop.

let
  cfg = config.ft.waydroid;
  waydroid = config.virtualisation.waydroid.package;

  atv = {
    release = "20260403";
    base = "mirror://sourceforge/waydroid-atv/images";
    system =
      if cfg.gapps then
        {
          file = "lineage-23.0-${atv.release}-GAPPS-waydroid_tv_x86_64-system.zip";
          hash = "sha256-3fWZX5EE/nFkrTJt74u+1cv2NAtV2lAS4kC1hVxElTs=";
        }
      else
        {
          file = "lineage-23.0-${atv.release}-VANILLA-waydroid_tv_x86_64-system.zip";
          hash = "sha256-h6ueFV1S5SjuNh62LFOo33M4qXsZUhfRw+f9sizo7C8=";
        };
    vendor = {
      file = "lineage-23.0-${atv.release}-MAINLINE-waydroid_tv_x86_64-vendor.zip";
      hash = "sha256-i4sXbH07NHGYifPIkdhrmK+Nu7L3N6lw6JMC+j0M8Hc=";
    };
  };

  # The publisher asks that the builds not be mirrored; they are fetched from
  # its own SourceForge project on demand, never committed or re-hosted here.
  atvImages =
    pkgs.runCommand "waydroid-androidtv-${atv.release}-images"
      {
        nativeBuildInputs = [ pkgs.unzip ];
        # Not `system`/`vendor`: `system` is a reserved derivation attribute
        # (the build platform), so "$system" would be "x86_64-linux".
        systemZip = pkgs.fetchurl {
          url = "${atv.base}/system/waydroid_tv_x86_64/${atv.system.file}";
          inherit (atv.system) hash;
        };
        vendorZip = pkgs.fetchurl {
          url = "${atv.base}/vendor/waydroid_tv_x86_64/${atv.vendor.file}";
          inherit (atv.vendor) hash;
        };
      }
      ''
        mkdir -p $out
        unzip -j "$systemZip" system.img -d $out
        unzip -j "$vendorZip" vendor.img -d $out
      '';

  useAtv = cfg.image == "androidtv";
  # "<apk> <package name>" per declared APK, the name read at build time so
  # the session can check that an install actually happened.
  apkList = pkgs.runCommand "ft-waydroid-apks" { nativeBuildInputs = [ pkgs.aapt ]; } (
    lib.concatMapStrings (apk: ''
      echo "${apk} $(aapt2 dump packagename ${apk})" >>$out
    '') cfg.apks
    + "touch $out\n"
  );

  propertiesFile = pkgs.writeText "waydroid-properties.json" (builtins.toJSON cfg.properties);
  # Re-run init whenever the image or the declared properties change.
  imageTag = lib.optionalString useAtv "${atvImages}";
  initStamp = builtins.hashString "sha256" "${imageTag}:${propertiesFile}";

  # Replaces waydroid.cfg's [properties] section with the declared set. Waydroid
  # merges that section into waydroid_base.prop on init/upgrade, so values
  # survive re-inits (unlike `waydroid prop set`, which is runtime-only).
  setProperties = pkgs.writers.writePython3 "ft-waydroid-set-properties" { } ''
    import configparser
    import json
    import sys

    path = "/var/lib/waydroid/waydroid.cfg"
    cfg = configparser.ConfigParser()
    cfg.read(path)
    with open(sys.argv[1]) as f:
        cfg["properties"] = json.load(f)
    with open(path, "w") as f:
        cfg.write(f)
  '';

  initScript = pkgs.writeShellScript "ft-waydroid-init" ''
    set -euo pipefail
    stamp=/var/lib/waydroid/.ft-init-stamp
    if [ -f /var/lib/waydroid/waydroid.cfg ] && [ "$(cat "$stamp" 2>/dev/null)" = ${initStamp} ]; then
      exit 0
    fi
    ${
      if useAtv then
        ''
          ${waydroid}/bin/waydroid init -f
        ''
      else
        ''
          if [ ! -f /var/lib/waydroid/waydroid.cfg ]; then
            echo "Waydroid is not initialised yet; run 'sudo waydroid init' once. Skipping properties."
            exit 0
          fi
        ''
    }
    ${setProperties} ${propertiesFile}
    ${waydroid}/bin/waydroid upgrade --offline
    echo ${initStamp} > "$stamp"
  '';

  # Root half of the launcher: `waydroid shell` needs root, the session user
  # starts this via the polkit rule below. Prefers the TV (LEANBACK_LAUNCHER)
  # entry, then the phone one. lxc-attach passes argv through without a
  # shell, and the name is validated besides.
  launchScript = pkgs.writeShellScript "ft-waydroid-launch" ''
    set -eu
    pkg=$1
    case "$pkg" in
      "" | *[!A-Za-z0-9_.]*)
        echo "invalid package name: $pkg" >&2
        exit 2
        ;;
    esac
    for category in LEANBACK_LAUNCHER LAUNCHER; do
      component=$(${waydroid}/bin/waydroid shell -- cmd package resolve-activity --brief \
        -a android.intent.action.MAIN -c "android.intent.category.$category" "$pkg" | tail -n 1)
      case "$component" in
        "$pkg"/*)
          exec ${waydroid}/bin/waydroid shell -- am start -n "$component"
          ;;
      esac
    done
    echo "$pkg has no launchable activity" >&2
    exit 1
  '';

  # Runs inside cage. `waydroid session start` stays in the foreground for the
  # session's lifetime, so it anchors cage: when it ends, cage exits.
  sessionScript = pkgs.writeShellScript "ft-waydroid-session" ''
    set -u
    wd=${waydroid}/bin/waydroid
    pkg=''${1:-}

    "$wd" session start &
    session=$!

    # Wait for Android to finish booting: the package manager is only
    # reliable once sys.boot_completed is set.
    for _ in $(seq 180); do
      if [ "$("$wd" prop get sys.boot_completed 2>/dev/null)" = 1 ]; then break; fi
      kill -0 "$session" 2>/dev/null || exit 1
      sleep 1
    done

    installed() { "$wd" app list 2>/dev/null | grep -qxF "packageName: $1"; }

    # Install each declared APK once. The marker is the APK's store basename,
    # which embeds its hash, so a new version installs again (as an update).
    # `waydroid app install` exits 0 even when the install fails, so success
    # is checked against the package list and the marker only written then;
    # a marker whose package is missing is ignored, so a failed install retries.
    state="''${XDG_STATE_HOME:-$HOME/.local/state}/ft-waydroid"
    mkdir -p "$state/apks"
    while read -r apk name; do
      marker="$state/apks/$(basename "$apk")"
      [ -e "$marker" ] && installed "$name" && continue
      for _ in 1 2 3; do
        "$wd" app install "$apk" >>"$state/install.log" 2>&1
        for _ in $(seq 30); do
          installed "$name" && break 2
          sleep 1
        done
      done
      if installed "$name"; then
        touch "$marker"
      else
        echo "$(date -Is) failed to install $name from $apk" >>"$state/install.log"
      fi
    done <${apkList}

    if [ -n "$pkg" ]; then
      # Not `waydroid app launch`: it only follows the phone LAUNCHER entry,
      # which Android TV apps often lack, and exits 0 when it fails.
      ${config.systemd.package}/bin/systemctl start "ft-waydroid-launch@$pkg.service"
    else
      "$wd" show-full-ui
    fi
    wait "$session"
  '';

  launcher = pkgs.writeShellScriptBin "ft-waydroid-app" ''
    set -u
    wd=${waydroid}/bin/waydroid
    # Start from a clean session so ours is the one anchoring cage, and stop it
    # however we exit (including Steam's "Exit game").
    "$wd" session stop >/dev/null 2>&1 || true
    trap '"$wd" session stop >/dev/null 2>&1 || true' EXIT
    ${lib.getExe pkgs.cage} -- ${sessionScript} "''${1:-}"
  '';
in
{
  options.ft.waydroid = {
    enable = lib.mkEnableOption "Waydroid Android container" // {
      description = "Runs Android apps in a Waydroid LXC container and installs `ft-waydroid-app <android.package>`, which opens a Waydroid session in a fullscreen cage window (usable as a Steam non-Steam shortcut in Gaming Mode) and launches that app. Exempt from booting Android in VM smoke tests (needs binder kernel support and a multi-gigabyte image download); the smoke test covers the host-side service and launcher.";
    };

    image = lib.mkOption {
      type = lib.types.enum [
        "lineage"
        "androidtv"
      ];
      default = "lineage";
      description = "Which Android image to run. `lineage` keeps upstream Waydroid's flow (run `sudo waydroid init` once to download LineageOS). `androidtv` pins a WayDroid-ATV Android TV build (x86_64 only) and initialises Waydroid with it automatically at boot.";
    };

    gapps = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Use the Google Apps build of the Android TV image (Play Store, Google TV components) instead of the vanilla one. Signing in to Google needs a one-time Play Protect certification of the device. Only applies when `image` is `androidtv`.";
    };

    properties = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        "atv.setup.bt_remote_pairing" = "false";
      };
      description = "Android system properties written into waydroid.cfg's `[properties]` section and merged into the container's build properties. Replaces that whole section, so hand-made edits there are overwritten when this set changes.";
    };

    apks = lib.mkOption {
      type = lib.types.listOf lib.types.path;
      default = [ ];
      example = lib.literalExpression ''
        [
          (pkgs.fetchurl {
            url = "https://f-droid.org/repo/com.aurora.store_76.apk";
            hash = "sha256-...";
          })
        ]
      '';
      description = "APK files that `ft-waydroid-app` installs into the user's Android container the first time it starts a session after each one changes. Apps that update themselves (e.g. app stores) are only installed, never downgraded back, on later sessions.";
    };

    launcher = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = launcher;
      defaultText = lib.literalMD "the generated ft-waydroid-app wrapper";
      description = "The `ft-waydroid-app` launcher (also on the system PATH). Run as `ft-waydroid-app <android.package>` to open that app, or with no argument for the full Android UI.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !useAtv || pkgs.stdenv.hostPlatform.isx86_64;
        message = "ft.waydroid.image = \"androidtv\" pins an x86_64 image; this host is ${pkgs.stdenv.hostPlatform.system}.";
      }
    ];

    virtualisation.waydroid.enable = lib.mkDefault true;
    # waydroid-net.sh defaults to legacy iptables, which needs the ip_tables
    # kernel module; recent kernels (e.g. 6.18) no longer ship it, so the
    # container network fails and the session dies on start. The nftables
    # build works on every kernel nixpkgs supports.
    virtualisation.waydroid.package = lib.mkDefault pkgs.waydroid-nftables;

    environment.etc = lib.optionalAttrs useAtv {
      "waydroid-extra/images/system.img".source = "${atvImages}/system.img";
      "waydroid-extra/images/vendor.img".source = "${atvImages}/vendor.img";
    };

    environment.systemPackages = [ launcher ];

    systemd.services.ft-waydroid-init = {
      description = "Initialise Waydroid with the declared image and properties";
      wantedBy = [ "waydroid-container.service" ];
      before = [ "waydroid-container.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = initScript;
      };
    };

    systemd.services."ft-waydroid-launch@" = {
      description = "Launch Android app %i in the Waydroid session";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${launchScript} %i";
      };
    };

    # Let the local, active session user (the one ft-waydroid-app runs as)
    # start only the launch units above, without a password.
    security.polkit.extraConfig = ''
      polkit.addRule(function (action, subject) {
        if (action.id == "org.freedesktop.systemd1.manage-units" &&
            action.lookup("verb") == "start" &&
            action.lookup("unit").indexOf("ft-waydroid-launch@") == 0 &&
            subject.local && subject.active) {
          return polkit.Result.YES;
        }
      });
    '';
  };
}
