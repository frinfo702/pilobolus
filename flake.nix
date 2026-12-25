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
          # The notebook plugin runs kernels with the python3 on PATH.
          packages = [
            pkgs.zig_0_17
            (pkgs.python3.withPackages (ps: [ ps.jupyter-client ps.ipykernel ]))
          ];
        };
      });
    };
}
