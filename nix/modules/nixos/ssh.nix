{ ... }:
{
  # Disable both password mechanisms: keyboard-interactive can otherwise still use PAM.
  services.openssh = {
    enable = true;
    openFirewall = false;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PrintLastLog = false;
    };
  };
}
