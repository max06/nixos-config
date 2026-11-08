# picon GPU worker node: a systemd-nspawn container on monster.
#
# Goal: a Rancher-registered rke2 worker in the picon cluster that can use
# monster's AMD GPU. The container gets its own address in VLAN 20 (server
# network, same L2 as the Pis) through a macvlan on br0.20, so Cilium's
# native routing works as for any other node.
#
# Why nspawn and a Debian rootfs: Rancher's rancher-system-agent installs rke2
# by writing systemd units, which NixOS keeps read-only, so the node can't be
# a NixOS container. nspawn runs the Debian tree with its own systemd as PID 1
# and its own systemd-networkd, which takes the address by DHCP (reservation
# on the router by MAC; nspawn derives the macvlan MAC from the machine name,
# so it stays stable).
#
# Privileges are kind-style (like `docker run --privileged`): real root, all
# capabilities, no seccomp filter. kubelet, containerd and Cilium need that,
# and the container is fully trusted anyway. /sys stays read-only, unlike in
# kind: networkd inside takes a writable /sys as "udev is running" and then
# waits forever for udev to initialize the links. Its cgroup tree is delegated
# (nspawn default), so the kubelet's kubepods slices and Cilium's cgroup
# programs stay inside the container's subtree.
#
# GPU: the R9700 via /dev/kfd (ROCm compute) and /dev/dri. The desktop keeps
# using it; pods have no DRM master, so they can render and compute but not
# touch the display.
{ pkgs, ... }:
let
  name = "srv-gpu01";
  root = "/var/lib/machines/${name}";
  keyring = "${pkgs.debian-archive-keyring}/share/keyrings/debian-archive-keyring.pgp";

  # Creates the Debian trixie rootfs once. Idempotent: does nothing when the
  # tree exists. Builds in a temporary directory and moves it into place only
  # when complete, so an interrupted run never leaves a half tree behind.
  bootstrap = pkgs.writeShellApplication {
    name = "${name}-bootstrap";
    runtimeInputs = with pkgs; [
      debootstrap
      coreutils
    ];
    text = ''
      root=${root}
      if [ -e "$root/etc/os-release" ]; then
        echo "${name}: rootfs exists, nothing to do"
        exit 0
      fi
      tmp="$root.bootstrap"
      rm -rf "$tmp"
      debootstrap \
        --keyring=${keyring} \
        --variant=minbase \
        --include=systemd,systemd-sysv,systemd-resolved,dbus,iproute2,iputils-ping,ca-certificates,curl,procps,less \
        trixie "$tmp" https://deb.debian.org/debian

      echo ${name} > "$tmp/etc/hostname"
      # minbase has no /etc/hosts (the installer writes it); containerd copies
      # it into every pod sandbox and fails without it.
      printf '%s\n' \
        "127.0.0.1 localhost" \
        "127.0.1.1 ${name}" \
        "::1 localhost ip6-localhost ip6-loopback" \
        > "$tmp/etc/hosts"

      # DHCP on the macvlan nspawn creates (named mv-<parent>). The client
      # identifier is the MAC, so the router's reservation matches it.
      cat > "$tmp/etc/systemd/network/80-macvlan.network" <<'EOF'
      [Match]
      Name=mv-*

      [Network]
      DHCP=yes

      [DHCPv4]
      ClientIdentifier=mac
      EOF

      # Static symlinks instead of a chroot: works without the container's
      # mounts and is exactly what `systemctl enable` would create.
      wants="$tmp/etc/systemd/system/multi-user.target.wants"
      mkdir -p "$wants" "$tmp/etc/systemd/system/sockets.target.wants"
      ln -sf /usr/lib/systemd/system/systemd-networkd.service "$wants/systemd-networkd.service"
      ln -sf /usr/lib/systemd/system/systemd-resolved.service "$wants/systemd-resolved.service"
      ln -sf /usr/lib/systemd/system/systemd-networkd.socket \
        "$tmp/etc/systemd/system/sockets.target.wants/systemd-networkd.socket"
      ln -sf /run/systemd/resolve/stub-resolv.conf "$tmp/etc/resolv.conf"

      mv "$tmp" "$root"
      echo "${name}: rootfs created at $root"
    '';
  };

  # Node-local rke2 settings, merged after the 50-rancher.yaml that
  # rancher-system-agent writes (`+` appends to its kubelet-arg list).
  # monster has swap (zram + swapfile); pods still get none, since the
  # kubelet's default swap behaviour is NoSwap.
  rke2Config = pkgs.writeText "${name}-rke2.yaml" ''
    kubelet-arg+:
      - fail-swap-on=false
  '';
in
{
  systemd.nspawn.${name} = {
    execConfig = {
      Boot = true;
      Hostname = name;
      # rke2 will need real root; switching an nspawn tree from user
      # namespacing back later means re-chowning the whole rootfs.
      PrivateUsers = "no";
      # DNS comes from the container's own DHCP lease (systemd-resolved).
      ResolvConf = "off";
      Capability = "all";
    };
    filesConfig = {
      Bind = [
        # kubelet's OOM watcher reads the kernel log.
        "/dev/kmsg"
        "/dev/kfd"
        # All of it, not just renderD128: AMD's device plugin also hands the
        # card node to pods whenever sysfs shows one.
        "/dev/dri"
      ];
      BindReadOnly = [
        # Cilium mounts /lib/modules from the node. The tree's symlinks into
        # /nix/store dangle in here, which is fine: modules are loaded on the
        # host (boot.kernelModules below, or kernel autoload), and BTF comes
        # from /sys/kernel/btf/vmlinux.
        "/run/booted-system/kernel-modules/lib/modules:/lib/modules"
        # nspawn's /sys has no module/; AMD's device plugin finds the GPUs
        # through /sys/module/amdgpu/drivers.
        "/sys/module"
        "${rke2Config}:/etc/rancher/rke2/config.yaml.d/90-nspawn.yaml"
        # Masked: with CAP_SYS_MODULE it runs, and libkmod fails on that
        # module tree ("Operation not supported"). It has nothing to load.
        "/dev/null:/etc/systemd/system/systemd-modules-load.service"
      ];
      # Mount point for the bpffs Cilium mounts itself; the read-only /sys
      # has none.
      TemporaryFileSystem = [ "/sys/fs/bpf" ];
    };
    networkConfig.MACVLAN = "br0.20";
  };

  # rke2 modprobes these itself, which can't work from inside the container.
  boot.kernelModules = [
    "overlay"
    "br_netfilter"
  ];

  # The kubelet refuses to start unless these have its values, and it can't
  # write them from the container (/proc/sys is read-only apart from net).
  # They aren't namespaced, so they apply to all of monster: it reboots 10 s
  # after a kernel oops instead of limping on.
  boot.kernel.sysctl = {
    "vm.overcommit_memory" = 1;
    "vm.panic_on_oom" = 0;
    "kernel.panic" = 10;
    "kernel.panic_on_oops" = 1;
    "kernel.keys.root_maxkeys" = 1000000;
    "kernel.keys.root_maxbytes" = 25000000;
  };

  systemd.services."${name}-rootfs" = {
    description = "Create the ${name} nspawn rootfs (Debian trixie)";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    before = [ "systemd-nspawn@${name}.service" ];
    requiredBy = [ "systemd-nspawn@${name}.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${bootstrap}/bin/${name}-bootstrap";
    };
  };

  # Start the container at boot. NixOS doesn't enable machines.target itself.
  systemd.targets.machines.wantedBy = [ "multi-user.target" ];
  systemd.services."systemd-nspawn@${name}" = {
    overrideStrategy = "asDropin";
    wantedBy = [ "machines.target" ];
    # nspawn's syscall allowlist blocks what containerd, runc and Cilium use
    # (keyrings, bpf, perf events, nested mounts).
    environment.SYSTEMD_SECCOMP = "0";
    serviceConfig.DeviceAllow = [
      "/dev/kmsg rw"
      "/dev/kfd rw"
      "char-drm rw"
    ];
  };
}
