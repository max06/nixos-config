# monster: physical desktop. AMD CPU + AMD GPU, LUKS root unlocked via TPM2,
# Secure Boot through lanzaboote. Also hosts VMs (libvirt), containers
# (docker) and a GNS3 lab.
{
  inputs,
  lib,
  pkgs,
  pkgs-master,
  modulesPath,
  ...
}:
{
  imports = [
    # No generated hardware-configuration.nix; keep the broad module set so
    # the initrd can find the disks.
    (modulesPath + "/profiles/all-hardware.nix")
    inputs.nixos-hardware.nixosModules.common-cpu-amd
    inputs.nixos-hardware.nixosModules.common-cpu-amd-pstate
    inputs.nixos-hardware.nixosModules.common-cpu-amd-zenpower
    inputs.nixos-hardware.nixosModules.common-gpu-amd
    inputs.nixos-hardware.nixosModules.common-pc-ssd
    ../../system/secureboot.nix
    ../../system/logitech
    # picon GPU worker as an nspawn container (macvlan on enp45s0.20).
    ../../system/picon-gpu-node
  ];

  # ---------------------------------------------------------------- storage
  fileSystems = {
    "/" = {
      device = "/dev/disk/by-uuid/a0a11869-5de8-4a71-95cc-46cdc207c1d7";
      fsType = "btrfs";
    };
    "/boot" = {
      device = "/dev/disk/by-uuid/13AE-1DAE";
      fsType = "vfat";
      options = [
        "fmask=0022"
        "dmask=0022"
      ];
    };
  };

  # zram first (priority 100), swapfile as overflow (priority 10).
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 25; # ~16 GB of compressed capacity, uses ~5-8 GB RAM at typical ratios
    priority = 100;
  };
  swapDevices = [
    {
      device = "/var/lib/swapfile";
      size = 16 * 1024;
      options = [ "discard" ];
      priority = 10;
    }
  ];

  # ------------------------------------------------------------------- boot
  boot = {
    initrd = {
      availableKernelModules = [
        "sd_mod"
        "sr_mod"
      ];
      kernelModules = [ "lz4" ];
      luks.devices."crypted" = {
        device = "/dev/disk/by-uuid/c7d11b07-5448-42d3-a861-4d53ae58b563";
        allowDiscards = true;
        crypttabExtraOpts = [
          "tpm2-device=auto"
          "tpm2-measure-pcr=yes" # extend PCR 15 with volume key -> detectable
        ];
      };
    };

    kernelPackages = pkgs.linuxPackages_latest;
    kernelParams = [ "zswap.enabled=0" ]; # zram is used instead of zswap
    kernel.sysctl = {
      "vm.swappiness" = 150; # >100 is fine for zram (kernel allows up to 200): swap early and cheaply
      "vm.page-cluster" = 0; # no swap readahead; zram has no seek cost
    };
    supportedFilesystems = [ "ntfs" ];

    loader = {
      systemd-boot.enable = true;
      systemd-boot.configurationLimit = 8;
      systemd-boot.consoleMode = "max";
      efi.canTouchEfiVariables = true;
    };

    # Run aarch64 binaries (docker buildx etc.) through a static qemu-user.
    # Taken from nixpkgs master because the fix landed there first and
    # Hydra already built it.
    binfmt.emulatedSystems = [ "aarch64-linux" ];
    binfmt.preferStaticEmulators = true; # Make it work with Docker
    binfmt.registrations."aarch64-linux" = {
      interpreter = "${pkgs-master.pkgsStatic.qemu-user}/bin/qemu-aarch64";
      fixBinary = true;
      matchCredentials = true;
    };
  };

  # --------------------------------------------------------------- hardware
  hardware.amdgpu.initrd.enable = true;
  hardware.amdgpu.overdrive.enable = true; # For fan control
  services.lact.enable = true; # For fan control
  # Declarative LACT config (/etc/lact/config.yaml becomes a read-only link;
  # the GUI still shows everything but can't save). LACT reapplies it on
  # every daemon start.
  services.lact.settings = {
    # Current schema version of LACT 0.10.x. Without it LACT migrates the
    # file from version 0 at startup and tries to save the result, which
    # fails on the read-only link. Bump when a LACT update migrates further
    # (the log then says "migrated config version 7 to 8" and lactd fails).
    version = 7;
    daemon = {
      log_level = "info";
      admin_group = "wheel";
      disable_clocks_cleanup = false;
    };
    apply_settings_timer = 5;
    gpus = {
      # ASUS Radeon AI PRO R9700 (device 1002:7551, subsystem 1043:0626).
      # Also serves picon's srv-gpu01 (Radiance inference).
      "1002:7551-1043:0626-0000:34:00.0" = {
        # Power cap in W (card: 210-330, default 300). Long inference runs
        # took the VRAM to 100 °C at 300 W and 98 °C at 250 W; LLM decode is
        # memory-bandwidth bound, so the lower cap costs relatively few
        # tokens/s.
        power_cap = 230.0;
        performance_level = "auto";
        # The card refuses zero-RPM; leave the fans to the firmware.
        fan_control_enabled = false;
      };
    };
  };

  hardware.ksm.enable = true; # same-page merging across VMs

  systemd.coredump.settings.Coredump = {
    ProcessSizeMax = "4G";
    ExternalSizeMax = "4G";
    Compress = "yes";
  };

  # ---------------------------------------------------------------- network
  networking.nftables.enable = true;
  networking.useNetworkd = true;
  systemd.network = {
    enable = true;
    netdevs."30-br0" = {
      netdevConfig = {
        Kind = "bridge";
        Name = "br0";
        MACAddress = "none";
      };
    };
    # VLAN 20 (server network, picon lives there) on the bridge port, not on
    # br0. Carries no address for monster itself: it is only the parent link
    # for the picon GPU node container's macvlan (systemd-nspawn
    # MACVLAN=enp45s0.20), so that node sits on the same L2 as the Pis, which
    # Cilium's native routing (autoDirectNodeRoutes) requires. Tagged frames
    # are split off to the VLAN before the bridge sees them.
    #
    # Not on br0: the macvlan's MAC would propagate to br0, which has no
    # unicast filter and turns promiscuous. With br_netfilter loaded
    # (docker), a promiscuous bridge strips conntrack from every multicast
    # and broadcast it passes up, and the firewall drops those as ct state
    # invalid: no RAs (IPv6 dies), no mDNS. enp45s0 is promiscuous anyway as
    # a bridge port. Same effect while tcpdump/Wireshark captures on br0.
    netdevs."40-enp45s0.20" = {
      netdevConfig = {
        Kind = "vlan";
        Name = "enp45s0.20";
      };
      vlanConfig.Id = 20;
    };
    networks = {
      "30-enp45s0" = {
        name = "enp45s0";
        bridge = [ "br0" ];
        vlan = [ "enp45s0.20" ];
      };
      "40-enp45s0.20" = {
        name = "enp45s0.20";
        networkConfig = {
          DHCP = "no";
          LinkLocalAddressing = "no";
          IPv6AcceptRA = false;
        };
        # No address here by design; don't let it delay network-online.
        linkConfig.RequiredForOnline = "no";
      };
      "30-br0" = {
        name = "br0";
        DHCP = "yes";
        # Search domain for the server VLAN, so `ssh rancher` and
        # `--target-host rancher` resolve. The VLAN's resolver only answers
        # for the FQDN.
        domains = [ "srv.hive.internal" ];
        dhcpV4Config.UseDomains = true;
        ipv6AcceptRAConfig.UseDNS = false;
        dhcpV6Config.UseDNS = false;
      };
    };
    links."30-br0" = {
      matchConfig.OriginalName = "br0";
      linkConfig.MACAddressPolicy = "none";
    };
  };
  networking.interfaces.enp45s0.wakeOnLan.enable = true;
  networking.interfaces.br0.wakeOnLan.enable = true;

  networking.firewall.interfaces."virbr0" = {
    allowedUDPPorts = [
      53
      67
    ];
    allowedTCPPorts = [ 53 ];
  };

  services.avahi.enable = true;

  services.openiscsi = {
    enable = true;
    name = "iqn.2020-08.internal.hive.monster:initiator";
    discoverPortal = "192.168.30.11:3260";
    enableAutoLoginOut = true;
  };
  # iscsi.service logs out of every LUN when it stops. Guests with disks on
  # srv-pm01 must be shut down before that.
  systemd.services.libvirt-guests = {
    wants = [ "iscsi.service" ];
    after = [ "iscsi.service" ];
  };

  # Extension disk on srv-pm01 (LUN monster-disk-0), as fast as the network
  # link to it. Subvolume `flo` is linked as ~/ext. nofail: monster boots
  # without srv-pm01; requires: unmount before iscsi.service logs out.
  fileSystems."/srv/ext" = {
    device = "/dev/disk/by-uuid/25636323-e3a9-4b2c-b67d-d5b7adc47b56";
    fsType = "btrfs";
    options = [
      "compress=zstd"
      "noatime"
      "nofail"
      "_netdev"
      "x-systemd.requires=iscsi.service"
    ];
  };

  # --------------------------------------------------------- virtualisation
  virtualisation.docker = {
    enable = true;
    # Docker >= 27 manages ip6tables by default and, being the one that has
    # to enable IPv6 forwarding, sets the ip6 FORWARD policy to drop. It also
    # loads br_netfilter, which sends frames bridged between enp45s0 and the
    # libvirt taps on br0 through that same chain, so VMs lose every IPv6
    # packet beyond the host (no RAs, no neighbour discovery). IPv4 is spared
    # only because libvirt enables IPv4 forwarding first. Docker networks
    # here carry no IPv6, so dropping its ip6tables management costs nothing.
    daemon.settings.ip6tables = false;
  };
  virtualisation.libvirtd = {
    enable = true;
    qemu = {
      package = pkgs-master.qemu_kvm;
      runAsRoot = true;
      swtpm.enable = true;
    };
    onShutdown = "shutdown";
    onBoot = "ignore";
  };
  programs.virt-manager.enable = true;
  virtualisation.waydroid.enable = true;

  services.gns3-server = {
    enable = true;
    ubridge.enable = true;
    dynamips.enable = true;
  };

  # --------------------------------------------------------- speech-to-text
  # whisper.cpp server on the GPU (Vulkan/RADV) for LAN clients, endpoint
  # POST /inference. It has no authentication, so the port is open on br0 only.
  systemd.services.whisper-server =
    let
      model = pkgs.fetchurl {
        url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin";
        sha256 = "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69";
      };
    in
    {
      description = "whisper.cpp speech-to-text server";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      # Mesa needs a writable shader cache; a DynamicUser has no home.
      environment.MESA_SHADER_CACHE_DIR = "/var/cache/whisper-server";
      serviceConfig = {
        ExecStart = "${pkgs.whisper-cpp-vulkan}/bin/whisper-server -m ${model} --host 0.0.0.0 --port 8099 -l auto -fa";
        DynamicUser = true;
        SupplementaryGroups = [
          "render"
          "video"
        ];
        CacheDirectory = "whisper-server";
        Restart = "on-failure";
        RestartSec = 5;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
      };
    };
  networking.firewall.interfaces."br0".allowedTCPPorts = [
    8099
    # Obsidian Local REST API / MCP (user/flo/home/obsidian.nix); reached by
    # picon's Traefik, which serves it with a valid certificate.
    27124
  ];

  # API key of the Obsidian Local REST API plugin, merged into its data.json
  # by home-manager (user/flo/home/obsidian.nix).
  sops.secrets."obsidian/api-key" = lib.mkIf (builtins.pathExists ../../secrets/obsidian.yaml) {
    sopsFile = ../../secrets/obsidian.yaml;
    key = "api-key";
    owner = "flo";
  };

  users.users.flo.extraGroups = [
    "libvirtd"
    "docker"
    "ubridge"
    "wireshark"
  ];

  # ------------------------------------------------------------------- sudo
  # sudo also accepts a signature from flo's ssh-agent, made with a key from
  # user/flo/sudo-keys.nix. Loaded with `ssh-add -c -t 8h ~/.ssh/id_sudo`,
  # every sudo pops a ksshaskpass confirm dialog instead of a password prompt,
  # which works without a tty (Claude Code). Without the key in the agent, sudo
  # asks for the password as before. The keys file is a root-owned copy (0444)
  # like sshd's authorized_keys.d, not a symlink into the store.
  security.pam.sshAgentAuth = {
    enable = true;
    authorizedKeysFiles = [ "/etc/ssh/sudo_authorized_keys.d/%u" ];
  };
  security.pam.services.sudo.sshAgentAuth = true;
  environment.etc."ssh/sudo_authorized_keys.d/flo" = {
    mode = "0444";
    text = lib.concatLines (import ../../user/flo/sudo-keys.nix);
  };

  # ------------------------------------------------------------------ tools
  programs.nh = {
    enable = true;
    clean.enable = true;
    clean.extraArgs = "--keep 8";
    flake = "/home/flo/SynoDrive/nixos-config";
  };

  programs.wireshark = {
    enable = true;
    package = pkgs.wireshark; # Qt GUI
  };

  # Run unpatched binaries (ROCm-linked ML tooling, downloaded CLIs).
  programs.nix-ld.enable = true;
  programs.nix-ld.libraries = with pkgs; [
    rocmPackages.clr
    rocmPackages.rocblas
    rocmPackages.hipblas
    stdenv.cc.cc.lib
    gcc
    pkgs-master.util-linux
    alsa-lib
    numactl
    zstd
    libdrm
    elfutils
  ];
  # Many ROCm-linked binaries hardcode /opt/rocm.
  systemd.tmpfiles.rules = [ "L+ /opt/rocm - - - - ${pkgs.rocmPackages.clr}" ];

  # System-level tools: needed by root, services, or hardware setup.
  environment.systemPackages = with pkgs; [
    tpm2-tools
    tpm2-tss
    docker-compose
    vulkan-tools
    gdb
    inetutils
  ];

  # DO NOT TOUCH
  system.stateVersion = "23.11";
}
