{
  description = "pilobolus development environment";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { nixpkgs, ... }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f (import nixpkgs { inherit system; }));
    in
    {
      devShells = forAllSystems (pkgs: {
        # build.zig.zon's `minimum_zig_version` must match this pin.
        default = pkgs.mkShell {
          packages = [ pkgs.zig_0_17 ];
        };
      });
    };
}
