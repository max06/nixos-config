# Public keys that may authorize sudo through flo's ssh-agent (see the sudo
# section in inventory/desktop/monster.nix). Kept apart from ./keys.nix so the
# login key never grants root. The private key is ~/.ssh/id_sudo on monster,
# passphrase protected.
[
  "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOSFO9JQnZr87DJ8TDmg+1kn+PVMXuStpfoda5irIhrC flo@monster sudo"
]
