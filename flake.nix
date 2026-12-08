{
  description = "pilobolus development environment";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    { nixpkgs, rust-overlay, ... }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forAllSystems =
        f:
        nixpkgs.lib.genAttrs systems (
          system:
          f (
            import nixpkgs {
              inherit system;
              overlays = [ rust-overlay.overlays.default ];
            }
          )
        );
    in
    {
      devShells = forAllSystems (pkgs: {
        # Rust and Zig side by side while the code moves to Zig (see zig/README.md). Zig is
        # pinned by minor version; build.zig.zon's `minimum_zig_version` must match it.
        default = pkgs.mkShell {
          packages = [
            (pkgs.rust-bin.fromRustupToolchainFile ./rust-toolchain.toml)
            pkgs.zig_0_17
          ];
        };
        # Oldest toolchain `editor_core`'s `rust-version` claims; CI checks it still builds.
        msrv = pkgs.mkShell {
          packages = [ pkgs.rust-bin.stable."1.91.1".minimal ];
        };
      });
    };
}
