{
  description = "BaoCode desktop for Linux";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/32495c760d5d963a175b0048d9447612acc3574f";

  outputs =
    { nixpkgs, ... }:
    let
      release = builtins.fromJSON (builtins.readFile ./nix/release.json);
      platforms = {
        x86_64-linux = "linux-x64";
        aarch64-linux = "linux-arm64";
      };
    in
    {
      packages = builtins.mapAttrs (
        system: platform:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          baocode = pkgs.callPackage ./nix/package.nix {
            inherit (release) version;
            asset = release.platforms.${platform};
          };
        in
        {
          inherit baocode;
          default = baocode;
        }
      ) platforms;
    };
}
