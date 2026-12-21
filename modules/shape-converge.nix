# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/shape-converge.nix
#
# nixstorage.shapeConverge -- runs the `zfs set` half of what
# modules/shape.nix declares. It reads `nixstorage.shape.{classes,datasets}`
# (there is no second copy of any value here), renders them to
# /etc/nixstorage/shape.json, and ships a oneshot plus an optional timer that
# apply them (shape-converge.sh).
#
# INVARIANT: convergence changes properties of datasets that already exist,
# and nothing else. It never creates one and never destroys one. A declared
# dataset that is missing is logged and stays missing: provisioning is a
# separate, deliberate act, and a typo here must not turn into one.
#
# WHAT IS LEFT ALONE:
#   - a dataset with `class = null`, and, when an ancestor walks its children,
#     that dataset and everything below it;
#   - everything at or below a prune path. The list is the one the ownership
#     reconciler builds (lib/reconcile-modes.nix): `shape.datasets.*.prune`,
#     plus, when modules/reconciler.nix is composed, `reconciler.prune` and
#     every root or leaf whose effective `reconcile` is false. Its paths are
#     matched against dataset names on the same assumption the reconciler
#     makes: dataset "tank/x" is mounted at "/tank/x".
#
# `probeFact` is closed over when the module is exported (outputs.nix), as for
# modules/reconciler.nix, so both resolve identities the same way.
{ probeFact }:
{
  config,
  lib,
  pkgs,
  options,
  ...
}:

with lib;

let
  cfg = config.nixstorage.shapeConverge;

  shapeComposed = options.nixstorage ? shape;
  shape =
    config.nixstorage.shape or {
      classes = { };
      datasets = { };
    };
  reconciler =
    config.nixstorage.reconciler or {
      ownership = { };
      leaves = { };
      prune = [ ];
    };

  probes = import ../lib/reconcile-probes.nix { inherit probeFact config; };
  resolve = import ../lib/reconcile-resolve.nix {
    inherit lib;
    inherit (probes) identities groups posixDeclared;
  };
  modes = import ../lib/reconcile-modes.nix {
    inherit lib;
    shapeDatasets = shape.datasets;
    inherit (reconciler) ownership leaves prune;
    inherit (resolve) rootReconcile leafReconcile;
  };

  # An unknown class name is modules/shape.nix's assertion to report; it is
  # filtered out here so that the render cannot fail first with a worse error.
  classed = filterAttrs (_: d: d.class != null && shape.classes ? ${d.class}) shape.datasets;

  renderedModel = {
    datasets = mapAttrs (_: d: {
      inherit (shape.classes.${d.class}) recordsize compression properties;
      inherit (d) children prune;
    }) classed;
    unclassed = attrNames (filterAttrs (_: d: d.class == null) shape.datasets);
    prune = modes.allPrune;
  };

  configFile = pkgs.writeText "nixstorage-shape.json" (builtins.toJSON renderedModel);
in
{
  options.nixstorage.shapeConverge = {
    enable = mkEnableOption "convergence of the ZFS properties declared in nixstorage.shape";

    package = mkOption {
      type = types.package;
      default = pkgs.writeShellScriptBin "nixstorage-shape-converge" (
        builtins.readFile ./shape-converge.sh
      );
      defaultText = literalExpression "the nixstorage-shape-converge wrapper";
      description = "Package run by the unit; override only to pin or patch a build.";
    };

    onCalendar = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "daily";
      description = "systemd `OnCalendar=` for the optional timer; `null` means manual invocation only.";
    };

    dryRun = mkOption {
      type = types.bool;
      default = false;
      description = "Adds `--dry-run` to the unit: log the plan, change nothing.";
    };

    zfsPackage = mkOption {
      type = types.package;
      default = pkgs.zfs;
      defaultText = literalExpression "pkgs.zfs";
      description = "Package providing the `zfs` command on the unit's `PATH`.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = shapeComposed;
        message = ''
          nixstorage.shapeConverge.enable is set, but modules/shape.nix is not
          composed: there is no nixstorage.shape to converge. Import
          nixosModules.shape.
        '';
      }
    ];

    environment.etc."nixstorage/shape.json".source = configFile;

    # Manual invocation (`nixstorage-shape-converge --dry-run`).
    environment.systemPackages = [ cfg.package ];

    systemd.services.nixstorage-shape-converge = {
      description = "Set the ZFS properties declared in nixstorage.shape";
      # No sandboxing directives, for the reason modules/reconciler/service.nix
      # gives: the whole job is `zfs set` on declared datasets.
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${cfg.package}/bin/nixstorage-shape-converge" + optionalString cfg.dryRun " --dry-run";
      };
      path = [
        pkgs.jq
        pkgs.coreutils
        cfg.zfsPackage
      ];
    };

    systemd.timers.nixstorage-shape-converge = mkIf (cfg.onCalendar != null) {
      description = "Periodic trigger for nixstorage-shape-converge.service";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.onCalendar;
        Persistent = true;
        RandomizedDelaySec = "5m";
      };
    };
  };
}
