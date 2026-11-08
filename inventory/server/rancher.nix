# rancher: Proxmox VM running a single-node RKE2 cluster.
{ pkgs, lib, ... }:
{
  imports = [
    ../../profiles/virtual
    # Pull-through registry mirror for picon (cache on its own disk).
    ../../system/zot-mirror
  ];

  # Installed with disko: ESP + LVM volume group "pool" with an ext4 root.
  services.lvm.enable = true;
  disko.devices = {
    disk.main = {
      device = "/dev/sda";
      type = "disk";
      content = {
        type = "gpt";
        partitions = {
          ESP = {
            type = "EF00";
            size = "500M";
            content = {
              type = "filesystem";
              format = "vfat";
              mountpoint = "/boot";
              mountOptions = [ "umask=0077" ];
            };
          };
          primary = {
            size = "100%";
            content = {
              type = "lvm_pv";
              vg = "pool";
            };
          };
        };
      };
    };
    lvm_vg.pool = {
      type = "lvm_vg";
      lvs.root = {
        size = "100%FREE";
        content = {
          type = "filesystem";
          format = "ext4";
          mountpoint = "/";
          mountOptions = [ "defaults" ];
        };
      };
    };
  };

  # Second Proxmox disk (50 GB) for the zot registry cache (system/zot-mirror).
  # Formatted once by hand: `mkfs.ext4 -L zot /dev/sdb`. Kept out of disko
  # because it only holds a cache that can be rebuilt at any time. `nofail`:
  # a missing disk never blocks booting; zot then stays down (it requires
  # this mount) instead of filling the root disk.
  fileSystems."/var/lib/zot" = {
    device = "/dev/disk/by-label/zot";
    fsType = "ext4";
    options = [
      "nofail"
      "x-systemd.device-timeout=10s"
    ];
  };

  # RKE2 with Cilium: stay on the LTS kernel instead of the server group's
  # linuxPackages_latest. On 2026-11-07 that jumped to 7.3, whose BPF verifier
  # rejects Cilium's startup probe ("failed to probe helper ... FnSetRetval
  # for CGroupSock"), so cilium-agent crashed and the node lost networking.
  boot.kernelPackages = lib.mkForce pkgs.linuxPackages;

  services.rke2 = {
    enable = true;
    cni = "cilium";
    extraFlags = [
      "--write-kubeconfig-mode=0644"
      "--write-kubeconfig=/root/.kube/config"
      "--cluster-cidr=10.44.0.0/16"
      "--service-cidr=10.45.0.0/16"
      "--cluster-dns=10.45.0.10"
      "--cluster-domain=cluster.local"
      "--ingress-controller=traefik"
      "--enable-servicelb"
    ];
  };
  # RKE2 / cilium manage their own rules; the NixOS firewall gets in the way.
  networking.firewall.enable = false;
  networking.domain = "srv.hive.internal";

  environment.systemPackages = [ pkgs.kubectl ];

  # DO NOT TOUCH: first generation was installed from 25.11.
  system.stateVersion = "25.11";
}
