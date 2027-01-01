# =============================================================================
# Kexec launcher — runs on the OLD system and starts the installer
# =============================================================================
#
# Built by flake-parts/kexec.nix. nixos-images' kexecRun script expects the
# kernel, initrd, kexec and ip next to itself in a writable directory, and
# appends its own state to the initrd, so this lays them out in a work directory
# first. It also appends the payload read by kexec-auto-install.nix.
#
# Usage: ft-kexec <staged-repo-dir> [<NetworkManager-profile>...]
{
  pkgs,
  config,
  name,
}:
let
  # nixos-images xz-compresses the ramdisk, but nearly all of it is a squashfs
  # that is already zstd-compressed: minutes of work that saves next to nothing.
  ramdisk = config.system.build.netbootRamdisk.override {
    compressor = "cat";
    compressorArgs = [ ];
  };
  image = "${ramdisk}/initrd";
  kernel = "${config.system.build.kernel}/${config.system.boot.loader.kernelFile}";
in
pkgs.writeShellApplication {
  name = "ft-kexec";
  runtimeInputs = with pkgs; [
    coreutils
    cpio
    findutils
    gawk
    gnugrep
    gzip
    util-linux
  ];
  text = ''
    repo="''${1:?usage: ft-kexec <staged-repo-dir> [<NetworkManager-profile>...]}"
    shift
    [ "$(id -u)" -eq 0 ] || { echo "ft-kexec: must run as root" >&2; exit 1; }
    [ -f "$repo/flake.nix" ] || { echo "ft-kexec: no flake.nix in $repo" >&2; exit 1; }

    # Payload secrets (Wi-Fi keys) are staged here; keep it private. On disk, not
    # /run: the image shouldn't use up the RAM kexec is about to need.
    umask 077
    work=$(mktemp -d /var/tmp/ft-kexec.XXXXXX)
    trap 'rm -rf "$work"' EXIT

    mkdir -p "$work/payload/ft"
    # -a keeps the modes of the repo, so its users can read it despite the umask.
    cp -a "$repo" "$work/payload/ft/repo"
    if [ "$#" -gt 0 ]; then
      mkdir "$work/payload/ft/system-connections"
      cp -- "$@" "$work/payload/ft/system-connections/"
    fi

    cp --no-preserve=mode ${image} "$work/initrd"
    (cd "$work/payload" && find . | cpio --quiet -o -H newc | gzip -1) >> "$work/initrd"
    rm -rf "$work/payload"

    # The image is held compressed by kexec, unpacked once into the initramfs and
    # copied to the live root, before the installer has any room to work.
    need=$(($(stat -c %s "$work/initrd") * 3 / 1048576 + 1024))
    have=$(awk '/^MemTotal:/ { print int($2 / 1024) }' /proc/meminfo)
    if [ "$have" -lt "$need" ]; then
      echo "ft-kexec: ${name}'s installer needs about ''${need} MB of RAM, this machine has ''${have} MB" >&2
      exit 1
    fi

    cp ${kernel} "$work/bzImage"
    ln -s ${pkgs.kexec-tools}/bin/kexec "$work/kexec"
    ln -s ${pkgs.iproute2}/bin/ip "$work/ip"
    install -m 700 ${config.system.build.kexecRun} "$work/run"

    # On success this returns and the machine kexecs a few seconds later.
    "$work/run"
    trap - EXIT
  '';
}
