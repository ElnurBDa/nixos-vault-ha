{ config, lib, pkgs, ... }:

{
  imports = [
    ./hardware-configuration.nix
    ./vault-ha.nix
  ];

  ##### Allow HashiCorp BSL-licensed Vault ###################################
  nixpkgs.config.allowUnfreePredicate = pkg:
    builtins.elem (lib.getName pkg) [ "vault-bin" ];

  ##### Bootloader (BIOS / MBR) ##############################################
  boot.loader.grub.enable = true;
  boot.loader.grub.device = "/dev/sda";

  ##### VMware guest integration #############################################
  virtualisation.vmware.guest.enable = true;

  ##### Networking — static IP for cluster member ############################
  networking.hostName = "vault-1";

  networking.networkmanager.enable = false;
  networking.useDHCP = false;

  networking.interfaces.ens33.ipv4.addresses = [{
    address      = "192.168.110.11";
    prefixLength = 24;
  }];
  networking.defaultGateway = "192.168.110.2";
  networking.nameservers    = [ "192.168.110.2" "1.1.1.1" "9.9.9.9" ];

  # All three cluster members resolvable even if DNS is down.
  networking.hosts = {
    "192.168.110.11" = [ "vault-1" "vault-1.elnurbda.com" ];
    "192.168.110.12" = [ "vault-2" "vault-2.elnurbda.com" ];
    "192.168.110.13" = [ "vault-3" "vault-3.elnurbda.com" ];
  };

  time.timeZone = "Asia/Baku";

  ##### SSH (key-only) #######################################################
  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin        = "no";
      PasswordAuthentication = false;
    };
  };

  ##### Admin user ###########################################################
  users.users.admin = {
    isNormalUser = true;
    extraGroups  = [ "wheel" ];

    # Console-login fallback so you are NEVER locked out (SSH stays key-only).
    # Change it after first login with `passwd`, or remove once SSH key works.
    initialPassword = "changeme";

    openssh.authorizedKeys.keys = [
      # >>> REPLACE with your real public key: cat ~/.ssh/id_ed25519.pub <<<
      "ssh-ed25519 ..."
    ];
  };
  security.sudo.wheelNeedsPassword = false;

  ##### Vault HA module — per-host parameters ################################
  vault-ha = {
    nodeId      = "vault-1";
    fqdn        = "vault-1.elnurbda.com";
    peers       = [ "vault-2.elnurbda.com" "vault-3.elnurbda.com" ];
    bindAddress = "192.168.110.11";
  };

  ##### Disk-pressure mitigation (30 GB disk is tight) #######################
  swapDevices = lib.mkForce [ ];

  nix.gc = {
    automatic = true;
    dates     = "weekly";
    options   = "--delete-older-than 14d";
  };
  nix.settings.auto-optimise-store = true;

  services.journald.extraConfig = ''
    SystemMaxUse=500M
    MaxRetentionSec=7day
  '';

  services.logrotate.settings."/var/log/vault/audit.log" = {
    frequency  = "daily";
    rotate     = 7;
    compress   = true;
    postrotate = "systemctl kill -s HUP vault.service";
  };

  ##### Flakes + basics ######################################################
  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  environment.systemPackages = with pkgs; [
    vim git tmux htop jq curl
    vault-bin
  ];

  # DO NOT change after install.
  system.stateVersion = "25.11";
}
