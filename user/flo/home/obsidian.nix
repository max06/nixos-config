# flo's Obsidian vault "Artificial brain": the central store for todos,
# projects and knowledge, served to agents by the Local REST API with MCP
# plugin.
#
# home-manager links community-plugins.json and the plugin files read-only
# from the Nix store, so plugins are enabled, disabled and updated here, not
# in Obsidian's UI. The plugins' data.json files stay ordinary files: the REST
# API plugin keeps its generated TLS key and the API key there, and both must
# stay out of the world-readable store.
#
# Network path: plugin on 0.0.0.0:27124 (HTTPS, self-signed) -> firewall
# opening on br0 (inventory/desktop/monster.nix) -> picon traefik, public
# route `obsidian` in the deployments repo (external-services), open only to
# Anthropic's outbound ranges. Agents use it through the account-wide
# claude.ai connector, which sends the API key as a bearer token.
{
  config,
  lib,
  osConfig,
  pkgs,
  ...
}:
let
  plugins = pkgs.callPackage ../../modules/notes/obsidian/plugins.nix { };
  vaultPlugins = with plugins; [
    local-rest-api
    tasks
    excalidraw
  ];

  vaultTarget = "SynoDrive/Documents/Artificial brain";
  vaultDir = "${config.home.homeDirectory}/${vaultTarget}";
  restApiData = "${vaultDir}/.obsidian/plugins/obsidian-local-rest-api/data.json";

  # The API key comes from sops on hosts that define the secret (monster);
  # elsewhere the key set in the plugin's settings is left alone.
  apiKeySecret = osConfig.sops.secrets."obsidian/api-key" or null;

  # Files a manual install left in the vault are replaced by the links.
  forcedFiles = [
    ".obsidian/community-plugins.json"
  ]
  ++ map (p: ".obsidian/plugins/${p.manifestId}") vaultPlugins;
in
{
  programs.obsidian.vaults.artificial-brain = {
    target = vaultTarget;
    settings.communityPlugins = vaultPlugins;
  };

  home.file = lib.genAttrs (map (f: "${vaultTarget}/${f}") forcedFiles) (_: {
    force = true;
  });

  # Merge the declarative parts into the REST API plugin's data.json: listen
  # on all addresses (the firewall decides who gets in) and, where sops
  # provides it, the API key. Everything else in the file stays the plugin's.
  # Obsidian reads the file at start, so restart it after a change.
  home.activation.obsidianRestApi = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    data=${lib.escapeShellArg restApiData}
    key=${lib.escapeShellArg (if apiKeySecret != null then apiKeySecret.path else "")}
    if [ -d "$(dirname "$data")" ]; then
      filter='.bindingHost = "0.0.0.0"'
      args=()
      if [ -n "$key" ] && [ -r "$key" ]; then
        filter="$filter | .apiKey = (\$key | rtrimstr(\"\n\"))"
        args=(--rawfile key "$key")
      elif [ -n "$key" ]; then
        warnEcho "Obsidian API key $key not readable; keeping the plugin's key"
      fi
      base="$data"
      [ -s "$base" ] || base=<(echo '{}')
      tmp="$(mktemp "$data.XXXXXX")"
      ${lib.getExe pkgs.jq} "''${args[@]}" "$filter" "$base" > "$tmp"
      chmod 600 "$tmp"
      if cmp -s "$tmp" "$data"; then
        rm -f "$tmp"
        run chmod 600 "$data"
      else
        run mv $VERBOSE_ARG "$tmp" "$data"
      fi
    fi
  '';
}
