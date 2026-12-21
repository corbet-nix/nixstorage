# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/office-views.nix
#
# nixstorage.officeViews -- ID-mapped office-view bind mounts.
#
# A view is a bind mount that presents human-owned data under different
# numeric identities: the data on disk keeps its own uid/gid, while the
# view at the target path appears owned by the view uid/gid. That lets a
# consumer reach the data without the data having to be owned by the
# consumer's identity.
#
# This module renders the mechanism only: for each declared view, one
# oneshot service that brings the view up at boot and takes it down on
# stop, by invoking a caller-supplied mount helper script. The helper
# itself is not built, fetched, or vendored here -- the deploying
# repository supplies its path via `mountScript`, in the same way
# `nixstorage.zpoolScrubHealth.script` is supplied by the caller. The
# numeric identities are likewise the caller's to resolve from its own
# identity source; this module invents none.
#
# Ordering: each view service is wanted by multi-user.target and by
# k3s.service, and is ordered before k3s.service, so the view is in
# place before the container runtime starts workloads that read it. It
# is wanted (not required) by k3s.service, and this module never defines
# a k3s.service unit: the container runtime's own unit belongs to
# whoever deploys it, and a view that cannot be established must not be
# able to hard-fail it. The views do require and follow
# zfs-mount.service, because the datasets they map must be mounted first.
#
# SCOPE: NixOS-only (systemd services and /etc entries), like `scrub`,
# `csrm`, `zpoolScrubHealth` and `drbdInit` -- deliberately absent from
# systemManagerModules.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.nixstorage.officeViews;
  inherit (lib)
    mkIf
    mkOption
    types
    ;

  viewModule =
    { ... }:
    {
      options = {
        dataset = mkOption {
          type = types.str;
          example = "tank/app";
          description = "ZFS dataset the view is taken from.";
        };

        source = mkOption {
          type = types.str;
          example = "/tank/app/data";
          description = "Path within the mounted dataset that the view presents. Must be non-empty.";
        };

        target = mkOption {
          type = types.str;
          example = "/run/views/app";
          description = "Path at which the view is mounted. Must be unique across views.";
        };

        diskUid = mkOption {
          type = types.int;
          example = 1000;
          description = "Numeric uid of the data on disk, as resolved by the caller.";
        };

        diskGid = mkOption {
          type = types.int;
          example = 1000;
          description = "Numeric gid of the data on disk, as resolved by the caller.";
        };

        viewUid = mkOption {
          type = types.int;
          example = 2000;
          description = "Numeric uid the view presents, as resolved by the caller.";
        };

        viewGid = mkOption {
          type = types.int;
          example = 2000;
          description = "Numeric gid the view presents, as resolved by the caller.";
        };
      };
    };

  # The mount helper wrapper. Installed at a stable /etc path even when
  # no view is declared, so the helper is always present for inspection
  # or manual use. A mount script is therefore always required (not only
  # when views are declared): without one the wrapper must fail loudly at
  # evaluation time instead of rendering an `exec bash "$@"` shell that
  # would run whatever arguments -- or stdin -- a caller feeds it. The
  # failure is raised before any runtime input (including the ZFS
  # userland) is pulled into the wrapper.
  mountPackage =
    if cfg.mountScript == null then
      throw ''
        nixstorage.officeViews.mountScript must be set: the office-view mount wrapper is always installed at /etc/nixstorage/office-view-mount and needs the caller-supplied mount helper script path. This repo neither builds, fetches, nor vendors the helper -- set nixstorage.officeViews.mountScript to its path.
      ''
    else
      pkgs.writeShellApplication {
        name = "nixstorage-office-view-mount";
        runtimeInputs = [
          cfg.zfsPackage
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.util-linux
        ];
        text = ''
          exec ${lib.getExe pkgs.bash} "${cfg.mountScript}" "$@"
        '';
      };

  viewServices = lib.mapAttrs' (
    name: view:
    lib.nameValuePair "nixstorage-office-view-${name}" {
      description = "ID-mapped ${name} view of human-owned data";
      wantedBy = [
        "multi-user.target"
        "k3s.service"
      ];
      before = [ "k3s.service" ];
      requires = [ "zfs-mount.service" ];
      after = [ "zfs-mount.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutStartSec = 30;
        TimeoutStopSec = 30;
        ExecStart = "${mountPackage}/bin/nixstorage-office-view-mount ${
          lib.escapeShellArgs [
            "up"
            view.dataset
            view.source
            view.target
            (toString view.diskUid)
            (toString view.diskGid)
            (toString view.viewUid)
            (toString view.viewGid)
          ]
        }";
        ExecStop = "${mountPackage}/bin/nixstorage-office-view-mount ${
          lib.escapeShellArgs [
            "down"
            view.target
          ]
        }";
      };
    }
  ) cfg.views;

  viewTargets = lib.mapAttrsToList (_: view: view.target) cfg.views;
in
{
  options.nixstorage.officeViews = {
    views = mkOption {
      type = types.attrsOf (types.submodule viewModule);
      default = { };
      example = {
        app = {
          dataset = "tank/app";
          source = "/tank/app/data";
          target = "/run/views/app";
          diskUid = 1000;
          diskGid = 1000;
          viewUid = 2000;
          viewGid = 2000;
        };
      };
      description = ''
        ID-mapped views to establish at boot, keyed by view name. Each
        view renders one `nixstorage-office-view-<name>` service.
      '';
    };

    mountScript = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Path to the caller-supplied mount helper script that the
        wrapper invokes with `up`/`down` and the view's dataset, source,
        target and disk/view identities. Always required: the wrapper is
        installed at /etc/nixstorage/office-view-mount even when no view
        is declared, and evaluating the module without a mount script
        fails instead of pulling the wrapper's runtime inputs (including
        `zfsPackage`) onto hosts that may not need them. This repo
        neither builds nor vendors the helper.
      '';
    };

    zfsPackage = mkOption {
      type = types.package;
      default = pkgs.zfs;
      defaultText = lib.literalExpression "pkgs.zfs";
      description = "ZFS userland package put on the wrapper's PATH.";
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.mountScript != null || cfg.views == { };
        message = "nixstorage.officeViews.mountScript must be set when views are declared.";
      }
      {
        assertion = lib.length (lib.unique viewTargets) == lib.length viewTargets;
        message = "nixstorage.officeViews: view targets must be unique.";
      }
      {
        assertion = lib.all (view: view.source != "") (lib.attrValues cfg.views);
        message = "nixstorage.officeViews: every view's source must be non-empty.";
      }
    ];

    # Always installed, even with no views declared, so the helper sits
    # at a stable path for inspection or manual use. The source is the
    # wrapper's executable file, not its package directory: callers exec
    # /etc/nixstorage/office-view-mount directly, and a directory there
    # would break them (the executable lives at bin/ inside the package).
    environment.etc."nixstorage/office-view-mount".source = lib.getExe mountPackage;

    systemd.services = mkIf (cfg.views != { }) viewServices;
  };
}
