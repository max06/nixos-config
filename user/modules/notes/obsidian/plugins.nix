# Obsidian community plugins, built from their GitHub release assets (the
# same three files Obsidian's own installer downloads; it only appends a
# `/* nosourcemap */` comment to main.js).
#
# `manifestId` lets home-manager name the plugin directory without reading
# manifest.json at evaluation time (no import-from-derivation).
#
# To update: bump `version`, set the hashes to "" and copy the real ones
# from the build error, or prefetch:
#   nix store prefetch-file https://github.com/<repo>/releases/download/<version>/main.js
{ fetchurl, runCommand }:
let
  mkPlugin =
    {
      id,
      repo,
      version,
      hashes,
    }:
    let
      asset =
        file:
        fetchurl {
          url = "https://github.com/${repo}/releases/download/${version}/${file}";
          hash = hashes.${file};
        };
    in
    runCommand "obsidian-plugin-${id}-${version}"
      {
        passthru.manifestId = id;
      }
      ''
        mkdir -p $out
        cp ${asset "main.js"} $out/main.js
        cp ${asset "manifest.json"} $out/manifest.json
        cp ${asset "styles.css"} $out/styles.css
      '';
in
{
  # "Local REST API with MCP": REST API and MCP server for the vault.
  local-rest-api = mkPlugin {
    id = "obsidian-local-rest-api";
    repo = "coddingtonbear/obsidian-local-rest-api";
    version = "5.5.2";
    hashes = {
      "main.js" = "sha256-kElLZETF/t5dEvlzRqq4OSZbXHoJUg/oe078IjYLbNg=";
      "manifest.json" = "sha256-LORt+h7pthUN2N0NvMaGNu4V1UM/mj+iTptsyERuviU=";
      "styles.css" = "sha256-GZVt6vTRQUI4H4H9+SyugkH9CqCKGjpUZLDQB7rhkk0=";
    };
  };

  tasks = mkPlugin {
    id = "obsidian-tasks-plugin";
    repo = "obsidian-tasks-group/obsidian-tasks";
    version = "8.6.0";
    hashes = {
      "main.js" = "sha256-UA+BBtBd20g7v+wTXKx5SAIr9rpzhtGFGyj00IeGbo8=";
      "manifest.json" = "sha256-LvyI356XMkc2DUhrQgeRwmbIgkUWkZMDuUjQGS4VkSc=";
      "styles.css" = "sha256-1w2OvUH8I7/V1Zhzsak+2VVLFUVGo+Y3vU4ELmLRzyM=";
    };
  };

  excalidraw = mkPlugin {
    id = "obsidian-excalidraw-plugin";
    repo = "zsviczian/obsidian-excalidraw-plugin";
    version = "2.29.2";
    hashes = {
      "main.js" = "sha256-Sd/FZnp3MNvBJM38KkqOiRiBAGNkk6OdZJO/VpalVUE=";
      "manifest.json" = "sha256-joKCj9kSVhXoo2HQ8VVT5UjKwu56MD5VOHN4pTuSX9k=";
      "styles.css" = "sha256-bHqZFPgzBdCfmVckiJf/LyXPLC1LRrLZq0Lzx+4dKfA=";
    };
  };
}
