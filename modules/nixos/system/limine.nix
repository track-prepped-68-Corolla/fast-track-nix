{ lib, config, ... }:

let
  cfg = config.ft.limine;

  # Color schemes for ft.limine.theme, keyed by the option's value. Every
  # color is RRGGBB except `background`, which is TTRRGGBB (TT = transparency,
  # 00 = opaque). The palettes follow Limine's order: black, red, green, brown,
  # blue, magenta, cyan, gray (bright: dark gray … white).
  themes = {
    # Catppuccin Mocha — https://catppuccin.com/palette
    mocha = {
      backdrop = "1E1E2E"; # base
      brandingColor = "CBA6F7"; # mauve
      helpColor = "A6E3A1"; # green
      helpColorBright = "94E2D5"; # teal
      foreground = "CDD6F4"; # text
      background = "001E1E2E"; # base, opaque
      brightForeground = "CDD6F4"; # text
      brightBackground = "45475A"; # surface1
      palette = "45475A;F38BA8;A6E3A1;F9E2AF;89B4FA;F5C2E7;94E2D5;BAC2DE";
      brightPalette = "585B70;F38BA8;A6E3A1;F9E2AF;89B4FA;F5C2E7;94E2D5;A6ADC8";
    };
  };

  theme = themes.${cfg.theme};
in
{
  options.ft.limine = {
    enable = lib.mkEnableOption "the Limine bootloader" // {
      description = "Switches the boot loader to Limine and turns off systemd-boot, since having both active at once can leave the boot loader state in a confused mess.";
    };

    theme = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum (builtins.attrNames themes));
      default = null;
      example = "mocha";
      description = "Color scheme for the Limine menu: replaces the wallpaper with a solid background and sets the title, help text, and terminal palette colors. `mocha` is Catppuccin Mocha. Null keeps Limine's and NixOS's default look. Any `boot.loader.limine.style.*` value set directly still takes precedence.";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        boot.loader = {
          limine.enable = lib.mkDefault true;
          # Required for modern UEFI hardware like the Strix
          efi.canTouchEfiVariables = lib.mkDefault true;
          # Ensure other bootloaders are disabled to prevent state conflicts
          systemd-boot.enable = lib.mkForce false;
        };
      }

      (lib.mkIf (cfg.theme != null) {
        boot.loader.limine.style = {
          # Deliberately mkDefault on a list: a consumer's own wallpaper should
          # replace the theme's solid background, not be added alongside it
          # (Limine picks a random entry when several are listed).
          wallpapers = lib.mkDefault [ ];
          backdrop = lib.mkDefault theme.backdrop;
          interface = {
            brandingColor = lib.mkDefault theme.brandingColor;
            helpColor = lib.mkDefault theme.helpColor;
            helpColorBright = lib.mkDefault theme.helpColorBright;
          };
          graphicalTerminal = {
            foreground = lib.mkDefault theme.foreground;
            background = lib.mkDefault theme.background;
            brightForeground = lib.mkDefault theme.brightForeground;
            brightBackground = lib.mkDefault theme.brightBackground;
            palette = lib.mkDefault theme.palette;
            brightPalette = lib.mkDefault theme.brightPalette;
          };
        };
      })
    ]
  );
}
