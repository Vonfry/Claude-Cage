{
  description = "Claude Cage source package with a native Nix runtime";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };
  };

  outputs =
    inputs:
    inputs.flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [ "x86_64-linux" ];

      perSystem =
        { pkgs, ... }:
        let
          inherit (pkgs) lib;
          src = inputs.self;
          version = lib.trim (builtins.readFile "${src}/VERSION");
          pin = builtins.fromJSON (builtins.readFile "${src}/packaging/proxy-core.json");
          coreFile = lib.replaceStrings [ "{version}" ] [ pin.version ] pin.assets.linux-amd64.file;
          sourceFile = "mihomo-${pin.version}-source.tar.gz";
          core = pkgs.fetchurl {
            url = "${pin.repository}/releases/download/${pin.version}/${coreFile}";
            sha256 = pin.assets.linux-amd64.sha256;
          };
          coreSource = pkgs.fetchurl {
            url = "${pin.repository}/archive/refs/tags/${pin.version}.tar.gz";
            sha256 = pin.source.sha256;
          };

          # File-backed proxies support tailnet cross-builds and scripts that clear
          # GOFLAGS. Local third_party replacements remain in the source tree.
          goModules =
            name: modRoot: vendorHash:
            (pkgs.buildGoModule {
              pname = "claude-cage-${name}";
              inherit
                version
                src
                modRoot
                vendorHash
                ;
              proxyVendor = true;
            }).goModules;

          # Update these hashes when the corresponding dependency lockfiles change.
          mainModules = goModules "main" "." "sha256-wt7mGXUkZy4ijBGNXcKhN0XXbwk6fKKccCb6u3tdh1Y=";
          tailnetModules =
            goModules "tailnet" "tools/tailnet"
              "sha256-EXSFJs+PRVq77CRaRoMSRNZauYlP+pjCdXk9ntTBS8A=";
          npmDeps = pkgs.fetchNpmDeps {
            src = "${src}/ui";
            hash = "sha256-keBNS70pTbYpydn2BBFn0CNGpKke/9K99N4AKdF6g0c=";
          };

          # Match desktop/linux/media-plugins.h: these codecs crash WebKit's
          # sandbox. Explicit Nix plugin paths bypass its /usr/lib discovery.
          mediaPlugins = pkgs.symlinkJoin {
            name = "claude-cage-media-plugins";
            paths = with pkgs.gst_all_1; [
              (lib.getLib gstreamer)
              gst-plugins-base
              gst-plugins-bad
            ];
            postBuild = ''
              rm -f "$out/lib/gstreamer-1.0/libgstnvcodec.so" "$out/lib/gstreamer-1.0/libgstlibav.so"
            '';
          };

          cage = pkgs.stdenv.mkDerivation {
            pname = "claude-cage";
            inherit version src npmDeps;
            strictDeps = true;
            nativeBuildInputs = with pkgs; [
              go
              nodejs
              npmHooks.npmConfigHook
              pkg-config
              python3
              uv
            ];
            buildInputs = with pkgs; [
              gtk3
              webkitgtk_4_1
              json-glib
            ];

            npmRoot = "ui";
            makeCacheWritable = true;
            env = {
              GOTOOLCHAIN = "local";
              GOSUMDB = "off";
              GOPROXY = "file://${mainModules},file://${tailnetModules},off";
              UV_PYTHON = "${pkgs.python3}/bin/python3";
              UV_PYTHON_DOWNLOADS = "never";
              UV_OFFLINE = "1";
            };

            # Native NixOS has neither path. Patch only the build copy, leaving
            # Cage's executable ownership checks and sanitized SSH environment intact.
            postPatch = ''
              substituteInPlace cmd/cage/environment_dir.go \
                --replace-fail 'exec.Command("/bin/pwd", "-P")' 'exec.Command("${pkgs.coreutils}/bin/pwd", "-P")'
              substituteInPlace internal/keepawake/keepawake_linux.go \
                --replace-fail '"/usr/bin/systemd-inhibit"' '"${pkgs.systemd}/bin/systemd-inhibit"'
            '';

            configurePhase = ''
              runHook preConfigure
              export GOCACHE="$TMPDIR/go-cache"
              export GOPATH="$TMPDIR/go"

              # The upstream downloader validates existing artifacts and stays offline.
              mkdir -p _output/linux-deps
              cp ${core} _output/linux-deps/${coreFile}
              cp ${coreSource} _output/linux-deps/${sourceFile}
              runHook postConfigure
            '';

            buildPhase = ''
              runHook preBuild
              # npmConfigHook installed dependencies offline and patched shebangs.
              # Build the UI once; do not let make reinstall node_modules afterward.
              npm run --prefix ui build
              MAKEFLAGS="--old-file=cage-ui" bash scripts/build-linux.sh
              runHook postBuild
            '';

            installPhase = ''
              runHook preInstall
              mkdir -p "$out/lib/claude-cage"
              cp -a _output/linux-amd64/app/. "$out/lib/claude-cage/"
              # Ship the corresponding GPL source promised by the Mihomo notice.
              cp ${coreSource} "$out/lib/claude-cage/licenses/mihomo/${sourceFile}"
              runHook postInstall
            '';

            passthru = {
              inherit mainModules tailnetModules npmDeps;
            };
            meta = {
              description = "Claude Cage desktop and backend built from source";
              platforms = [ "x86_64-linux" ];
            };
          };
        in
        {
          # Keep host UIDs intact: buildFHSEnv's user namespace makes root-owned
          # OpenSSH appear owned by nobody, so Cage correctly refuses to run it.
          # Workbench SSH must be installed in the NixOS system profile; putting
          # it on PATH serves Lima but does not bypass the workbench trust check.
          packages.default = pkgs.stdenvNoCC.mkDerivation {
            pname = "claude-cage";
            inherit version;
            dontUnpack = true;
            nativeBuildInputs = [ pkgs.wrapGAppsHook3 ];
            buildInputs = with pkgs; [
              gtk3
              webkitgtk_4_1
              json-glib
            ];
            installPhase = ''
              runHook preInstall
              mkdir -p "$out/bin"
              cat > "$out/bin/claude-cage" <<'EOF'
              #!${pkgs.runtimeShell}
              # nix run opens the desktop; arguments invoke the backend, e.g. -- stop.
              if [ "$#" -eq 0 ]; then
                exec ${cage}/lib/claude-cage/cage-desktop
              fi
              exec ${cage}/lib/claude-cage/cage "$@"
              EOF
              chmod +x "$out/bin/claude-cage"
              runHook postInstall
            '';
            preFixup = ''
              gappsWrapperArgs+=(
                --prefix PATH : ${
                  lib.makeBinPath [
                    pkgs.qemu
                    pkgs.openssh
                    pkgs.iproute2
                    pkgs.glib
                    pkgs.coreutils
                    pkgs.xz
                    pkgs.bzip2
                  ]
                }
                --set FONTCONFIG_FILE /etc/fonts/fonts.conf
                # WebKit 2.54's WebCodecs probe aborts without a GL display when
                # Cage's NVIDIA heuristic disables DMA-BUF. Keep the sandbox on.
                --set-default WEBKIT_DISABLE_DMABUF_RENDERER 0
                --set GST_PLUGIN_SYSTEM_PATH_1_0 ${mediaPlugins}/lib/gstreamer-1.0
                --set QEMU_SYSTEM_X86_64 ${pkgs.qemu}/bin/qemu-system-x86_64
              )
            '';
            meta.mainProgram = "claude-cage";
          };
        };
    };
}
