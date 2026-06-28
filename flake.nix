{
  description = "QMD - Quick Markdown Search";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    {
      homeModules.default = { config, lib, pkgs, ... }:
        with lib;
        let
          cfg = config.programs.qmd;
        in
        {
          options.programs.qmd = {
            enable = mkEnableOption "QMD - on-device search engine for markdown notes";

            package = mkOption {
              type = types.package;
              default = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
              defaultText = literalExpression "inputs.qmd.packages.\${pkgs.stdenv.hostPlatform.system}.default";
              description = "The qmd package to use.";
            };
          };

          config = mkIf cfg.enable {
            home.packages = [ cfg.package ];
          };
        };
    } //
    flake-utils.lib.eachDefaultSystem (system:
      let
        # allowUnfree is required so the optional CUDA acceleration path can
        # reference the (unfree) NVIDIA CUDA redistributables. It only affects
        # evaluation when `acceleration = "cuda"` is actually selected.
        pkgs = import nixpkgs {
          inherit system;
          config.allowUnfree = true;
        };
        packageJson = builtins.fromJSON (builtins.readFile ./package.json);
        version = packageJson.version;

        # SQLite with loadable extension support for sqlite-vec
        sqliteWithExtensions = pkgs.sqlite.overrideAttrs (old: {
          configureFlags = (old.configureFlags or []) ++ [
            "--enable-load-extension"
          ];
        });

        nodeModulesHashes = {
          x86_64-linux = "sha256-jvq2TO0SxEV1BHyT6C32VQ916wMTM/D1nsV2rNcJQSo=";
          aarch64-darwin = "sha256-9vvR3KLmBc+4bfyWEyyM8FHWg+DfiDzUlwqUlm3NFc8=";

          # Populate these on first build for additional hosts if/when needed.
          aarch64-linux = pkgs.lib.fakeHash;
          x86_64-darwin = pkgs.lib.fakeHash;
        };

        nodeModules = pkgs.stdenvNoCC.mkDerivation {
          pname = "qmd-node-modules";
          inherit version;

          src = ./.;

          impureEnvVars = pkgs.lib.fetchers.proxyImpureEnvVars ++ [
            "GIT_PROXY_COMMAND"
            "SOCKS_SERVER"
          ];

          nativeBuildInputs = [
            pkgs.bun
          ];

          dontConfigure = true;

          buildPhase = ''
            export HOME=$(mktemp -d)

            bun install \
              --backend copyfile \
              --frozen-lockfile \
              --ignore-scripts \
              --no-progress \
              --production
          '';

          installPhase = ''
            mkdir -p $out
            cp -R node_modules $out/
          '';

          dontFixup = true;

          outputHash = nodeModulesHashes.${system};
          outputHashAlgo = "sha256";
          outputHashMode = "recursive";
        };

        # qmd bundles node-llama-cpp, whose prebuilt binaries are dlopen'd at
        # runtime. They NEED libstdc++.so.6 (always), and the GPU prebuilts
        # additionally need their backend runtime libs (CUDA 13 / Vulkan) plus
        # the system driver libs. If any required lib is missing the prebuilt
        # fails to load and node-llama-cpp tries to compile llama.cpp into the
        # read-only Nix store -> EROFS. We put every needed lib on
        # LD_LIBRARY_PATH so the bundled prebuilt loads without recompiling.
        #
        # `acceleration` mirrors nixpkgs' `ollama` override:
        #   null       -> CPU only (default; GPU disabled, CPU prebuilt used)
        #   "cuda"     -> NVIDIA CUDA backend
        #   "vulkan"   -> Vulkan backend
        # Override with e.g. `qmd.override { acceleration = "cuda"; }`.
        mkQmd = { acceleration ? null }:
          let
            inherit (pkgs) lib;
            cuda = pkgs.cudaPackages_13;

            # Backend-specific runtime libraries needed by the GPU prebuilts.
            accelLibs =
              if acceleration == "cuda" then [
                cuda.libcublas    # libcublas.so.13 / libcublasLt.so.13
                cuda.cuda_cudart  # libcudart.so.13
              ]
              else if acceleration == "vulkan" then [
                pkgs.vulkan-loader  # libvulkan.so.1
              ]
              else [ ];

            # System driver libs (libcuda.so.1, Vulkan ICDs) live here on NixOS.
            driverLibs =
              lib.optionalString
                (acceleration != null && pkgs.stdenv.hostPlatform.isLinux)
                ":${pkgs.addDriverRunpath.driverLink}/lib";

            # Default GPU backend qmd/node-llama-cpp should select. Disabling GPU
            # for the CPU build prevents a runtime GPU build attempt (EROFS).
            gpuMode =
              if acceleration == null then "false"
              else if acceleration == "cuda" then "cuda"
              else if acceleration == "vulkan" then "vulkan"
              else throw "qmd: invalid acceleration `${toString acceleration}`; expected one of: cpu (null), \"cuda\", \"vulkan\"";

            runtimeLibs =
              lib.makeLibraryPath (
                [
                  pkgs.sqlite          # libsqlite3 for sqlite-vec
                  pkgs.stdenv.cc.cc.lib # libstdc++.so.6 (always required)
                ]
                ++ accelLibs
              )
              + driverLibs;
          in
          pkgs.stdenv.mkDerivation {
            pname = "qmd";
            inherit version;

            src = ./.;

            nativeBuildInputs = [
              pkgs.bun
              pkgs.makeWrapper
              pkgs.nodejs
              pkgs.node-gyp
              pkgs.python3  # needed by node-gyp to compile better-sqlite3
            ] ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isDarwin [
              pkgs.darwin.cctools  # provides libtool needed by node-gyp on macOS
            ];

            buildInputs = [ pkgs.sqlite ];

            buildPhase = ''
              export HOME=$(mktemp -d)

              cp -R ${nodeModules}/node_modules ./
              chmod -R u+w node_modules

              (cd node_modules/better-sqlite3 && node-gyp rebuild --release)
            '';

            installPhase = ''
              mkdir -p $out/lib/qmd
              mkdir -p $out/bin

            cp -r node_modules $out/lib/qmd/
            cp -r src $out/lib/qmd/
            cp -r skills $out/lib/qmd/
            cp package.json $out/lib/qmd/

            # Set native library paths before Bun loads node-llama-cpp. Keep
            # upstream's MCP and Darwin Metal safeguards intact.
            makeWrapper ${pkgs.bun}/bin/bun $out/bin/qmd \
              --add-flags "$out/lib/qmd/src/cli/qmd.ts" \
              --set DYLD_LIBRARY_PATH "${runtimeLibs}" \
              --set LD_LIBRARY_PATH "${runtimeLibs}" \
              --set-default QMD_LLAMA_GPU "${gpuMode}" \
              --run 'if [ "$1" = mcp ]; then export LLAMA_LOG_LEVEL="''${LLAMA_LOG_LEVEL:-error}"; export GGML_LOG_LEVEL="''${GGML_LOG_LEVEL:-error}"; export GGML_BACKEND_SILENT="''${GGML_BACKEND_SILENT:-1}"; fi; if [ "$(uname -s)" = Darwin ] && [ "''${QMD_METAL_KEEP_RESIDENCY:-}" != 1 ]; then export GGML_METAL_NO_RESIDENCY="''${GGML_METAL_NO_RESIDENCY:-1}"; fi'
            '';

            meta = with pkgs.lib; {
              description = "On-device search engine for markdown notes, meeting transcripts, and knowledge bases";
              homepage = "https://github.com/tobi/qmd";
              license = licenses.mit;
              platforms = platforms.unix;
            };
          };

        # makeOverridable exposes `.override { acceleration = ...; }` on the
        # resulting package, just like `pkgs.callPackage`-built derivations.
        qmd = pkgs.lib.makeOverridable mkQmd { };
      in
      {
        packages = {
          default = qmd;
          qmd = qmd;
        };

        apps.default = {
          type = "app";
          program = "${qmd}/bin/qmd";
        };

        devShells.default = pkgs.mkShell {
          buildInputs = [
            pkgs.bun
            sqliteWithExtensions
          ];

          shellHook = ''
            export BREW_PREFIX="''${BREW_PREFIX:-${sqliteWithExtensions.out}}"
            echo "QMD development shell"
            echo "Run: bun src/cli/qmd.ts <command>"
          '';
        };
      }
    );

}
