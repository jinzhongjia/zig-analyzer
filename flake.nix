{
  description = "A language server for Zig";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
      packageVersion = builtins.head (
        builtins.match ".*\\.version = \"([^\"]+)\".*" (builtins.readFile ./build.zig.zon)
      );
    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        {
          default = pkgs.stdenv.mkDerivation (finalAttrs: {
            pname = "zig-analyzer";
            version = packageVersion;
            src = self;

            nativeBuildInputs = [
              pkgs.zig_0_17
              pkgs.git
            ];

            preBuild = ''
              export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
              git init --quiet
              git -c user.name=builder -c user.email=builder@localhost commit --quiet --allow-empty -m source
              git tag "v${finalAttrs.version}"
            '';

            buildPhase = ''
              runHook preBuild
              zig build -Doptimize=ReleaseSafe -Dcpu=baseline
              runHook postBuild
            '';

            installPhase = ''
              runHook preInstall
              install -Dm755 zig-out/bin/zig-analyzer "$out/bin/zig-analyzer"
              runHook postInstall
            '';

            meta = {
              description = "A language server for Zig";
              homepage = "https://github.com/jinzhongjia/zig-analyzer";
              license = pkgs.lib.licenses.mit;
              mainProgram = "zig-analyzer";
              platforms = systems;
            };
          });
        }
      );
    };
}
