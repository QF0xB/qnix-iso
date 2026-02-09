{
  config,
  pkgs,
  lib,
  inputs,
  self,
  ...
}:

{
  # Set default keyboard layout
  console.keyMap = "koy";

  # Set default password "nixos"
  users.users.nixos.initialHashedPassword = lib.mkForce "$y$j9T$f1kW9tKxEOESRGZtp9.g90$lNxmgSECzyIv/FgPAwxTVO7WWrZRQDGk7HFcudlXH17";

  # Enable Nix flakes and nix-command (required for disko)
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  # Enable SSH for remote access during installation
  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "yes";
      PasswordAuthentication = true;
    };
  };

  # Include qsuite-install in the ISO
  environment.systemPackages = with pkgs; [
    git
    disko
    zfs
    cryptsetup
    util-linux
    python3
    iproute2
    (pkgs.writeScriptBin "qsuite-install" ''
      #!${pkgs.python3}/bin/python3
      ${builtins.readFile (self + "/scripts/qsuite-python-install.py")}
    '')
  ];

  # Display IP address after boot and login
  # Create a script that displays IP info
  environment.etc."display-ip.sh" = {
    text = ''
      #!/bin/sh
      echo ""
      echo "═══════════════════════════════════════════════════════════"
      echo "  Network Configuration"
      echo "═══════════════════════════════════════════════════════════"

      # Wait a moment for network interfaces to be fully up
      sleep 1

      # Get all IP addresses
      echo ""
      echo "IP Addresses:"
      ${pkgs.iproute2}/bin/ip -4 addr show 2>/dev/null | ${pkgs.gnugrep}/bin/grep "inet " | ${pkgs.gawk}/bin/awk '{
        # Extract interface name (comes before "inet")
        for(i=1; i<=NF; i++) {
          if($i ~ /^[0-9]+:/) {
            gsub(/:/, "", $i);
            iface = $i;
            break;
          }
        }
        # Extract IP address (second field after "inet")
        ip = $2;
        gsub(/\/.*/, "", ip);
        if(ip && iface) {
          print "  " iface ": " ip;
        }
      }'

      # Also show all IPs in a simple format
      all_ips=$(${pkgs.inetutils}/bin/hostname -I 2>/dev/null || echo "")
      if [ -n "$all_ips" ]; then
        echo ""
        echo "All IPs: $all_ips"
      fi

      echo ""
      echo "SSH Access: ssh nixos@<ip-address> (password: nixos)"
      echo "═══════════════════════════════════════════════════════════"
      echo ""
    '';
    mode = "0755";
  };

  # Run the display script after login for the nixos user
  programs.bash.interactiveShellInit = ''
    # Only show IP info once per session (check if we've already shown it)
    if [ -z "$IP_INFO_SHOWN" ] && [ -f /etc/display-ip.sh ]; then
      export IP_INFO_SHOWN=1
      /etc/display-ip.sh
    fi
  '';

  # Also run it as a systemd service for system-wide display
  systemd.services.display-ip = {
    description = "Display IP address after boot";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      StandardOutput = "journal+console";
      StandardError = "journal+console";
      ExecStart = "/etc/display-ip.sh";
    };
  };

  # isoImage.includeSystemBuildDependencies = true;
}
