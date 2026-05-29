# vault-ha.nix
# Production-grade HashiCorp Vault module for NixOS.
# Raft integrated storage, TLS, 3-node HA cluster.
#
# Per-host usage:
#
#   imports = [ ./vault-ha.nix ];
#   vault-ha = {
#     nodeId = "vault-1";                       # unique per host
#     fqdn   = "vault-1.example.com";           # how peers + clients reach THIS host
#     peers  = [ "vault-2.example.com"          # the OTHER two nodes
#                "vault-3.example.com" ];
#     bindAddress = "10.0.0.11";                # private IP, NOT 0.0.0.0 in prod
#   };
#
# Secrets:
#   /var/lib/vault-secrets/{cert.pem,key.pem,ca.pem}
# must be deployed out-of-band (agenix / sops-nix) and owned by the `vault` user.
# DO NOT put them in the Nix store.

{ config, lib, pkgs, ... }:

let
  cfg = config.vault-ha;
in
{
  options.vault-ha = {
    nodeId = lib.mkOption {
      type        = lib.types.str;
      description = "Unique Raft node_id for this host.";
    };

    fqdn = lib.mkOption {
      type        = lib.types.str;
      description = "DNS name clients and peers use to reach this node.";
    };

    peers = lib.mkOption {
      type        = lib.types.listOf lib.types.str;
      description = "FQDNs of the OTHER two Vault nodes (used for raft retry_join).";
    };

    bindAddress = lib.mkOption {
      type        = lib.types.str;
      default     = "0.0.0.0";
      description = "IP to bind the API/cluster listener on. Use a private IP in prod.";
    };

    tls.certFile = lib.mkOption {
      type    = lib.types.path;
      default = "/var/lib/vault-secrets/cert.pem";
    };

    tls.keyFile = lib.mkOption {
      type    = lib.types.path;
      default = "/var/lib/vault-secrets/key.pem";
    };

    tls.caFile = lib.mkOption {
      type        = lib.types.path;
      default     = "/var/lib/vault-secrets/ca.pem";
      description = "CA the peers use to verify each other on retry_join.";
    };
  };

  config = {
    # 8200 = client API, 8201 = raft cluster traffic.
    networking.firewall.allowedTCPPorts = [ 8200 8201 ];

    services.vault = {
      enable  = true;
      package = pkgs.vault-bin;                 # official HashiCorp build; OSS `vault` also works.

      # Listener
      address              = "${cfg.bindAddress}:8200";
      tlsCertFile          = cfg.tls.certFile;
      tlsKeyFile           = cfg.tls.keyFile;
      listenerExtraConfig  = ''
        tls_min_version                  = "tls12"
        tls_client_ca_file               = "${cfg.tls.caFile}"
        x_forwarded_for_authorized_addrs = "127.0.0.1/32"
      '';

      # Storage: Raft (integrated). storagePath is /var/lib/vault by default.
      storageBackend = "raft";
      storagePath    = "/var/lib/vault";
      storageConfig  = ''
        node_id = "${cfg.nodeId}"
        ${lib.concatMapStringsSep "\n" (peer: ''
          retry_join {
            leader_api_addr     = "https://${peer}:8200"
            leader_ca_cert_file = "${cfg.tls.caFile}"
          }
        '') cfg.peers}
      '';

      # Cluster-wide settings: api_addr / cluster_addr are mandatory for HA.
      extraConfig = ''
        ui            = true
        api_addr      = "https://${cfg.fqdn}:8200"
        cluster_addr  = "https://${cfg.fqdn}:8201"
        disable_mlock = false
        log_level     = "info"

        # Auto-unseal example (recommended in prod). Pick ONE seal stanza and
        # delete the others. Without one of these you must manually unseal
        # every node after every restart.
        #
        # seal "awskms" {
        #   region     = "us-east-1"
        #   kms_key_id = "alias/vault-unseal"
        # }
        #
        # seal "gcpckms" {
        #   project    = "my-proj"
        #   region     = "global"
        #   key_ring   = "vault"
        #   crypto_key = "vault-unseal"
        # }
        #
        # seal "transit" {
        #   address    = "https://vault-transit.example.com:8200"
        #   token      = "..."   # load via extraSettingsPaths, not here
        #   key_name   = "autounseal"
        #   mount_path = "transit/"
        # }
      '';

      telemetryConfig = ''
        prometheus_retention_time = "12h"
        disable_hostname          = true
      '';

      # Use this for any HCL fragments that contain secrets (e.g. transit
      # auto-unseal token). Files are read at vault start, not baked into the
      # store, so they can come from agenix/sops.
      #
      # extraSettingsPaths = [ "/run/secrets/vault-autounseal.hcl" ];
    };

    # Service hardening.
    systemd.services.vault.serviceConfig = {
      LimitMEMLOCK   = "infinity";    # mlock is enabled above; without this Vault won't start.
      LimitCORE      = 0;
      OOMScoreAdjust = -1000;
      Restart        = "on-failure";
      RestartSec     = "5s";
    };

    # Make sure the secrets dir exists and is owned by vault before the unit starts.
    systemd.tmpfiles.rules = [
      "d /var/lib/vault-secrets 0750 vault vault -"
    ];
  };
}
