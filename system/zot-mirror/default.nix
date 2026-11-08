# zot as a pull-through registry mirror for the LAN, reachable by IP.
#
# Why: picon's nodes resolve DNS only through Pi-hole, which runs on picon
# itself. When the Pi-hole pod moves to a node that doesn't hold its images,
# the pull needs DNS for docker.io and fails. Nodes reach this mirror by IP
# (no DNS, plain HTTP), and it keeps the images on its own disk.
#
# One instance serves several upstreams. Clients address an image as
# <upstream>/<repo> (rke2/k3s `registries.yaml` mirrors with a rewrite
# "^(.*)$" -> "<upstream>/$1"); zot fetches it on demand and caches it.
# Clients fall back to the upstream registry when the mirror is down.
#
# Disk: the cache lives on a dedicated filesystem at /var/lib/zot. The
# service refuses to start without it (RequiresMountsFor), so a full cache
# can never fill the root disk. Retention drops images not pulled for 30 days,
# except the ones listed in `keepAlways`; the GC then frees their blobs.
{ pkgs, lib, ... }:
let
  version = "2.1.23";

  # Upstream's release build (includes the sync extension). It is dynamically
  # linked against glibc, so autoPatchelfHook points its loader and libraries
  # at the Nix store; NixOS has no /lib64/ld-linux for it otherwise. Bump
  # `version` and `hash`; the hash matches upstream's checksums.sha256.txt.
  zot = pkgs.stdenv.mkDerivation {
    pname = "zot";
    inherit version;
    src = pkgs.fetchurl {
      url = "https://github.com/project-zot/zot/releases/download/v${version}/zot-linux-amd64";
      hash = "sha256-H2urC57uQm0Hhd5wH/UQ31wCvbjXKHSUpYJjSr/F1jg=";
    };
    dontUnpack = true;
    nativeBuildInputs = [ pkgs.autoPatchelfHook ];
    installPhase = ''
      install -Dm755 $src $out/bin/zot
    '';
    meta = {
      description = "OCI-native container image registry";
      homepage = "https://zotregistry.dev";
      license = lib.licenses.asl20;
      platforms = [ "x86_64-linux" ];
      mainProgram = "zot";
    };
  };

  storageDir = "/var/lib/zot";
  port = 5000;

  # Upstreams served on demand. The key is the path prefix clients use.
  upstreams = {
    "docker.io" = "https://registry-1.docker.io";
    "ghcr.io" = "https://ghcr.io";
    "quay.io" = "https://quay.io";
    "registry.k8s.io" = "https://registry.k8s.io";
  };

  # Never expired by retention: images whose absence breaks DNS for the
  # whole network when their pod has to move (Pi-hole and its DoH sidecar).
  keepAlways = [
    "docker.io/pihole/**"
    "docker.io/crazymax/cloudflared"
  ];

  config = {
    distSpecVersion = "1.1.1";
    storage = {
      rootDirectory = storageDir;
      dedupe = true;
      gc = true;
      gcDelay = "1h";
      gcInterval = "24h";
      retention = {
        delay = "24h";
        policies = [
          {
            repositories = keepAlways;
            deleteReferrers = false;
            deleteUntagged = true;
            keepTags = [ { patterns = [ ".*" ]; } ];
          }
          {
            repositories = [ "**" ];
            deleteReferrers = true;
            deleteUntagged = true;
            keepTags = [
              {
                patterns = [ ".*" ];
                pulledWithin = "720h";
              }
            ];
          }
        ];
      };
    };
    http = {
      address = "0.0.0.0";
      port = toString port;
      # Many images (quay.io, registry.k8s.io, older Docker Hub ones) still
      # use Docker schema-2 manifests; without this zot rejects them.
      compat = [ "docker2s2" ];
      # Anonymous clients may only read. Without this, anyone on the LAN
      # could push images under upstream names that the nodes then pull.
      # On-demand sync is internal and unaffected.
      accessControl.repositories."**".anonymousPolicy = [ "read" ];
    };
    log.level = "info";
    extensions.sync = {
      enable = true;
      registries = lib.mapAttrsToList (prefix: url: {
        urls = [ url ];
        onDemand = true;
        tlsVerify = true;
        content = [
          {
            prefix = "**";
            destination = "/${prefix}";
          }
        ];
      }) upstreams;
    };
  };

  configFile = pkgs.writeText "zot-config.json" (builtins.toJSON config);
in
{
  users.users.zot = {
    isSystemUser = true;
    group = "zot";
    home = storageDir;
  };
  users.groups.zot = { };

  systemd.services.zot = {
    description = "zot pull-through registry mirror";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    # Only on the dedicated cache filesystem, never on the root disk.
    unitConfig.RequiresMountsFor = storageDir;
    serviceConfig = {
      ExecStartPre = "${lib.getExe zot} verify ${configFile}";
      ExecStart = "${lib.getExe zot} serve ${configFile}";
      User = "zot";
      Group = "zot";
      # Owns the mount's root directory, which StateDirectory chowns.
      StateDirectory = "zot";
      StateDirectoryMode = "0750";
      Restart = "on-failure";
      RestartSec = 5;
      LimitNOFILE = 65536;

      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ReadWritePaths = [ storageDir ];
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictNamespaces = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      CapabilityBoundingSet = "";
      SystemCallArchitectures = "native";
    };
  };
}
