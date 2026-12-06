{
  config,
  lib,
  ...
}:

################################################################################
# ATUIN MODULE (Home Manager)
# ------------------------------------------------------------------------------
# SQLite-backed, searchable shell history with a fuzzy TUI. Local-only: no
# sync account, no sync daemon. Takes over Ctrl+R and the up-arrow key.
################################################################################

let
  cfg = config.ft.atuin;
in
{
  options.ft.atuin = {
    enable = lib.mkEnableOption "atuin shell history" // {
      description = "Replaces zsh's plain history search with atuin, which stores your shell history in a searchable database and gives you a fuzzy-search popup for it. It works entirely offline, with no sync account or background service. It takes over Ctrl+R and the up-arrow key; if `ft.terminal`'s fzf integration is also on, fzf's own Ctrl+R history binding is turned off for zsh so atuin owns Ctrl+R alone, while fzf's Ctrl+T/Alt+C shortcuts are unaffected.";
    };
  };

  config = lib.mkIf cfg.enable {
    programs.atuin = {
      enable = true;
      enableZshIntegration = lib.mkDefault true;
    };

    # Atuin and fzf both bind Ctrl+R in zsh (HM warns about the conflict). An
    # empty fzf history command is HM's supported way to yield Ctrl+R to a
    # history manager; only while atuin's zsh integration actually binds it.
    programs.fzf.historyWidget.zsh.command = lib.mkIf config.programs.atuin.enableZshIntegration (
      lib.mkDefault ""
    );
  };
}
