# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/default.nix
#
# Two kinds of test, the same split nixboot's own checks/default.nix draws:
#
#   EVAL-TIME tests (`eval-tests`, `modules-evaluate`): each evaluates a real
#   configuration through NixOS's own eval-config.nix and inspects what the
#   module RENDERS, or whether forcing `system.build.toplevel` fails. Nothing
#   here boots anything -- these are entirely about selection and
#   validation, which are eval-time properties.
#
# A third kind, BUILD-level proofs against a real produced artifact
# (`layout-image-build-proof`, `layout-partuuid-proof`, `layout-verify-detects-drift`, in
# `./layout.nix`) --
# `nixstorage.layout` is the one module in this repo that produces a real disk image and
# reads real (if fake, for testing) media back. It lives here rather than in its own pre-pool
# repo because "pre-pool vs post-pool" is a ZFS-SHAPED boundary, and under LVM -- or any of the
# many other storage architectures a public module family cannot enumerate in advance --
# there is no equivalent line in the same place. See modules/layout.nix's own header for the
# full argument. `shape`/`delivery` remain pure schema, `reconciler` acts on ownership/mode
# via a real script (proving THAT script's own idempotence needs a real filesystem tree, not
# a build sandbox -- see `modules/reconcile.sh`'s own header), and `disks` is a pure table
# with no acting surface at all -- so every check in THIS file outside of `./layout.nix`'s own
# two build proofs remains eval-only.
#
# `disks-purity` (below, via `nixtest.lib.mkPurityChecks` inline) is a fourth kind, specific to `modules/disks.nix`
# only -- a generalisation of nixiam/modules/posix.nix's own `posix-purity` check group,
# mechanically proving the "pure table, no acting surface" claim two paragraphs up rather than
# leaving it as prose. Deliberately NOT applied to `shape`/`delivery` (in scope, but not asked
# for in this pass) or `reconciler` (a real systemd oneshot -- this check would be WRONG there).
{
  pkgs,
  lib,
  nixpkgs,
  self,
  system,
  nixiam,
  nixtest,
  shapeModule,
  deliveryModule,
  reconcilerModule,
  shapeConvergeModule,
  disksModule,
  layoutModule,
  scrubModule,
  csrmModule,
  zpoolScrubHealthModule,
  drbdInitModule,
  officeViewsModule,
}:

let
  # Shared by every NixOS-eval fixture in this file, including the purity check's own bare/alone
  # comparison -- one definition, so the purity check's "bare" baseline is never allowed to
  # silently drift from the baseline every other eval-test in this file already uses.
  bareStubs = {
    boot.loader.grub.enable = false;
    fileSystems."/" = {
      device = "none";
      fsType = "tmpfs";
    };
    system.stateVersion = "25.05";
  };

  # ── NixOS eval fixtures ──────────────────────────────────────────────────
  # `evalShapeDeliveryReconciler`: shape+delivery+reconciler+shapeConverge, WITHOUT
  # nixiam -- every fixture below leaves nixstorage.reconciler disabled and names no
  # identity (no leaves, numeric owners only), which reconciler.nix's own header
  # states is the one case that needs no nixiam import at all.
  evalShapeDeliveryReconciler =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        shapeModule
        deliveryModule
        reconcilerModule
        shapeConvergeModule
        extraConfig
        bareStubs
      ];
    }).config;

  # NixOS enforces assertions when `system.build.toplevel` is forced, not on
  # a bare read of `config.assertions` (a passive list) -- same reasoning as
  # every sibling project's own `nixosBuildFails` in this family. `seq`
  # reaches the wrapping throw without deep-forcing the whole system
  # closure.
  buildFails =
    extraConfig:
    !(builtins.tryEval (
      builtins.seq (evalShapeDeliveryReconciler extraConfig).system.build.toplevel.drvPath true
    )).success;

  # One valid class and dataset with convergence enabled; the baseline the
  # shapeConverge cases vary.
  shapeConvergeConfig = {
    nixstorage.shapeConverge.enable = true;
    nixstorage.shape.classes.media = {
      recordsize = "1M";
      compression = "zstd";
      properties.atime = "off";
    };
    nixstorage.shape.datasets."tank/media" = {
      class = "media";
      children = "reconcile";
    };
  };

  shapeConvergeModelOf =
    cfg: builtins.fromJSON cfg.environment.etc."nixstorage/shape.json".source.text;

  evalShapeConvergeAlone =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        shapeConvergeModule
        extraConfig
        bareStubs
      ];
    }).config;

  shapeConvergeAloneBuildFails =
    extraConfig:
    !(builtins.tryEval (builtins.seq (evalShapeConvergeAlone extraConfig).system.build.toplevel.drvPath true))
    .success;

  # `evalDisksOnly`: `nixstorage.disks` on its own -- this table has no
  # dependency on shape/delivery/reconciler (see modules/disks.nix's own
  # header: "nothing here partitions, formats, mounts, opens, or touches a
  # device in any way"), so its own assertions are exercised against the
  # smallest fixture that can force them, not the full composition.
  evalDisksOnly =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        disksModule
        extraConfig
        bareStubs
      ];
    }).config;

  disksBuildFails =
    extraConfig:
    !(builtins.tryEval (builtins.seq (evalDisksOnly extraConfig).system.build.toplevel.drvPath true)).success;

  # `evalScrubOnly`: `nixstorage.scrub` on its own -- no dependency on
  # shape/delivery/reconciler/disks, same reasoning as `evalDisksOnly`
  # above.
  evalScrubOnly =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        scrubModule
        extraConfig
        bareStubs
      ];
    }).config;

  scrubBuildFails =
    extraConfig:
    !(builtins.tryEval (builtins.seq (evalScrubOnly extraConfig).system.build.toplevel.drvPath true)).success;

  evalZpoolScrubHealthOnly =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        zpoolScrubHealthModule
        extraConfig
        bareStubs
      ];
    }).config;

  zpoolScrubHealthBuildFails =
    extraConfig:
    !(builtins.tryEval (builtins.seq (evalZpoolScrubHealthOnly extraConfig).system.build.toplevel.drvPath true))
    .success;

  stubScrubHealthScript = pkgs.writeScript "stub-scrub-health.sh" "#!/bin/sh\nexit 0\n";

  evalDrbdInitOnly =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        drbdInitModule
        extraConfig
        bareStubs
      ];
    }).config;

  drbdInitBuildFails =
    extraConfig:
    !(builtins.tryEval (builtins.seq (evalDrbdInitOnly extraConfig).system.build.toplevel.drvPath true))
    .success;

  stubDrbdInitPackage = pkgs.writeShellScriptBin "drbd-init" "exit 0";

  evalOfficeViewsOnly =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        officeViewsModule
        extraConfig
        bareStubs
      ];
    }).config;

  officeViewsBuildFails =
    extraConfig:
    !(builtins.tryEval (builtins.seq (evalOfficeViewsOnly extraConfig).system.build.toplevel.drvPath true))
    .success;

  # The published default module set, exactly as a caller importing
  # `nixosModules.default` sees it -- used to prove that set stays inert
  # (and evaluates) when the caller never sets `officeViews.mountScript`.
  evalDefaultOnly =
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        self.nixosModules.default
        bareStubs
      ];
    }).config;

  stubOfficeViewMountScript = pkgs.writeScript "stub-office-view-mount.sh" "#!/bin/sh\nexit 0\n";

  officeViewFixture = {
    nixstorage.officeViews = {
      mountScript = stubOfficeViewMountScript;
      views.app = {
        dataset = "tank/app";
        source = "/tank/app/data";
        target = "/run/views/app";
        diskUid = 1000;
        diskGid = 1000;
        viewUid = 2000;
        viewGid = 2000;
      };
    };
  };

  stubDrbdInitConfig = {
    nixstorage.drbdInit = {
      enable = true;
      package = stubDrbdInitPackage;
      nodeName = "node-0";
      domain = "drbd.example";
      maintLabel = "example.ch/maintenance";
      resources = [ "app-a" ];
      drbdPackage = pkgs.hello;
      drbdReactorPackage = pkgs.hello;
      k3sPackage = pkgs.hello;
    };
  };

  check = name: ok: detail: { inherit name ok detail; };

  # ── Mechanical purity: modules/disks.nix stays pure data, provably ────────────────────────────
  # See this file's own header for what this proves and why it is
  # scoped to `disks.nix` alone. `populatedConfig` is a realistic, non-default use of the table
  # (one real-shaped disk) -- not the composed-host example, which never declares
  # `nixstorage.disks` at all (see examples/host/configuration.nix).
  purityResults = nixtest.lib.mkPurityChecks {
    inherit
      lib
      nixpkgs
      system
      bareStubs
      ;
    label = "disks";
    modulePath = disksModule;
    populatedConfig = {
      nixstorage.disks.pool0 = {
        device = "/dev/disk/by-id/example-pool0";
        role = "pool-member";
      };
    };
    # Without `factPaths`, a derivation sitting in nixstorage.disks -- a package accidentally
    # assigned to `role`, say -- would pass silently. `nixstorage.disks` is precisely the fact
    # consumers read BY NAME, so it must be provably plain data or the by-name discipline rests on
    # nothing.
    factPaths = [ "nixstorage.disks" ];
  };

  # ── nixstorage.layout: eval-time checks + the two build-level proofs ────────────────────
  # Its eval-time checks feed the SAME combined `results`/`eval-tests` every other module in
  # this file already contributes to, rather than a standalone derivation of their own.
  layoutChecks = import ./layout.nix {
    inherit
      pkgs
      lib
      nixpkgs
      system
      disksModule
      bareStubs
      layoutModule
      ;
  };

  results =
    purityResults
    ++ layoutChecks.results
    ++ import ./rights.nix { inherit lib check; }
    ++ [
      # --- nixstorage.shapeConverge: disabled by default emits nothing ---
      (
        let
          disabled = evalShapeDeliveryReconciler { };
        in
        check "shape-converge/disabled-by-default-emits-no-units" (
          !(disabled.systemd.services ? nixstorage-shape-converge)
          && !(disabled.systemd.timers ? nixstorage-shape-converge)
          && !(disabled.environment.etc ? "nixstorage/shape.json")
        ) "expected nixstorage.shapeConverge to emit no service, timer or model when disabled"
      )

      # --- nixstorage.shapeConverge: valid fixture builds (baseline for the failing cases) ---
      (check "shape-converge/valid-config-builds-fine" (
        !(buildFails shapeConvergeConfig)
      ) "a valid class and dataset with shapeConverge enabled should never fail the build")

      (check "shape-converge/undeclared-class-fails-the-build" (buildFails {
        nixstorage.shapeConverge.enable = true;
        nixstorage.shape.datasets."tank/media".class = "undeclared";
      }) "expected a dataset naming an undeclared class to fail the build, but it succeeded")

      (check "shape-converge/without-shape-module-fails-the-build" (
        !(shapeConvergeAloneBuildFails { })
        && shapeConvergeAloneBuildFails { nixstorage.shapeConverge.enable = true; }
      ) "expected shapeConverge alone to build when disabled and to fail the build when enabled")

      # --- nixstorage.shapeConverge: unit and rendered model ---
      (
        let
          cfg = evalShapeDeliveryReconciler shapeConvergeConfig;
          svc = cfg.systemd.services.nixstorage-shape-converge;
        in
        check "shape-converge/renders-service-and-model" (
          svc.serviceConfig.Type == "oneshot"
          && lib.hasSuffix "/bin/nixstorage-shape-converge" svc.serviceConfig.ExecStart
          && lib.elem cfg.nixstorage.shapeConverge.zfsPackage svc.path
          && !(cfg.systemd.timers ? nixstorage-shape-converge)
          &&
            shapeConvergeModelOf cfg == {
              datasets."tank/media" = {
                recordsize = "1M";
                compression = "zstd";
                properties.atime = "off";
                children = "reconcile";
                prune = false;
              };
              unclassed = [ ];
              prune = [ ];
            }
        ) "expected the oneshot, no timer, and the declared values in /etc/nixstorage/shape.json"
      )

      (
        let
          cfg = evalShapeDeliveryReconciler (
            lib.recursiveUpdate shapeConvergeConfig {
              nixstorage.shapeConverge = {
                onCalendar = "daily";
                dryRun = true;
              };
            }
          );
        in
        check "shape-converge/on-calendar-and-dry-run" (
          cfg.systemd.timers.nixstorage-shape-converge.timerConfig.OnCalendar == "daily"
          && cfg.systemd.timers.nixstorage-shape-converge.wantedBy == [ "timers.target" ]
          && lib.hasSuffix " --dry-run" cfg.systemd.services.nixstorage-shape-converge.serviceConfig.ExecStart
        ) "expected a daily timer and --dry-run on the unit"
      )

      # --- nixstorage.shapeConverge: the reconciler's prune list, and class = null ---
      (
        let
          model = shapeConvergeModelOf (
            evalShapeDeliveryReconciler (
              lib.recursiveUpdate shapeConvergeConfig {
                nixstorage.shape.datasets = {
                  "tank/archive" = {
                    class = "media";
                    prune = true;
                  };
                  "tank/manual".class = null;
                };
                nixstorage.reconciler = {
                  prune = [ "/tank/scratch" ];
                  ownership."/tank/carved" = {
                    owner = "0";
                    group = "0";
                    mode = "0750";
                    recurse = true;
                    reconcile = false;
                  };
                };
              }
            )
          );
        in
        check "shape-converge/shares-the-prune-list-and-skips-unclassed"
          (
            lib.sort lib.lessThan model.prune == [
              "/tank/archive"
              "/tank/carved"
              "/tank/scratch"
            ]
            && !(model.datasets ? "tank/manual")
            && model.unclassed == [ "tank/manual" ]
          )
          "expected shape, reconciler and carve-out prune paths in the model, and no class = null dataset to set"
      )

      # --- nixstorage.shapeConverge: the script only ever lists and sets ---
      (
        let
          text = (evalShapeDeliveryReconciler shapeConvergeConfig).nixstorage.shapeConverge.package.text;
        in
        check "shape-converge/script-never-provisions" (
          lib.hasInfix "zfs set recordsize=" text
          && lib.hasInfix "is_pruned \"$ds\"" text
          && lib.hasInfix "is_pruned \"$child\"" text
          && lib.all (verb: !(lib.hasInfix "zfs ${verb}" text)) [
            "create"
            "destroy"
            "recv"
            "receive"
            "set -r"
          ]
        ) "expected zfs set behind a prune guard, and no create/destroy/recv or recursive set in the script"
      )

      # --- nixstorage.disks: /dev/sdX is refused, /dev/disk/by-* is fine ------
      (check "disks/raw-devnode-fails-the-build" (disksBuildFails {
        nixstorage.disks.pool0.device = "/dev/sdb";
      }) "expected a raw /dev/sdb device path in nixstorage.disks to fail the build, but it succeeded")

      (check "disks/by-id-device-builds-fine" (
        !(disksBuildFails { nixstorage.disks.pool0.device = "/dev/disk/by-id/example-pool0"; })
      ) "a /dev/disk/by-id/* nixstorage.disks entry should never fail the build on its own")

      # --- nixstorage.disks: one device, two names is refused -----------------
      # The exact anti-pattern this table exists to remove (see
      # modules/disks.nix's own header) -- two names resolving to the same
      # physical disk means two consumers can each believe they own it.
      (check "disks/duplicate-device-fails-the-build" (disksBuildFails
        {
          nixstorage.disks.pool0.device = "/dev/disk/by-id/example-same-disk";
          nixstorage.disks.pool1.device = "/dev/disk/by-id/example-same-disk";
        }
      ) "expected two nixstorage.disks names sharing one device path to fail the build, but it succeeded")

      (check "disks/distinct-devices-build-fine" (
        !(disksBuildFails {
          nixstorage.disks.pool0.device = "/dev/disk/by-id/example-pool0";
          nixstorage.disks.pool1.device = "/dev/disk/by-id/example-pool1";
        })
      ) "two nixstorage.disks entries naming two different devices should never fail the build")

      # --- nixstorage.scrub: a job's `group` must be declared in `groups` -----
      (check "scrub/undeclared-group-fails-the-build"
        (scrubBuildFails {
          nixstorage.scrub.enable = true;
          nixstorage.scrub.jobs.root = {
            fsType = "btrfs";
            target = "/";
            minCycleDays = 7;
            group = "missing";
          };
        })
        "expected a job referencing an undeclared nixstorage.scrub.groups name to fail the build, but it succeeded"
      )

      (check "scrub/declared-group-builds-fine" (
        !(scrubBuildFails {
          nixstorage.scrub.enable = true;
          nixstorage.scrub.groups.shared = { };
          nixstorage.scrub.jobs.root = {
            fsType = "btrfs";
            target = "/";
            minCycleDays = 7;
            group = "shared";
          };
        })
      ) "a job whose group IS declared in nixstorage.scrub.groups should never fail the build on its own")

      # --- nixstorage.scrub: no field may carry the internal ':'/',' job-line delimiter ---
      (check "scrub/delimiter-in-target-fails-the-build"
        (scrubBuildFails {
          nixstorage.scrub.enable = true;
          nixstorage.scrub.jobs.root = {
            fsType = "btrfs";
            target = "/tank:evil";
            minCycleDays = 7;
          };
        })
        "expected a nixstorage.scrub target containing ':' to fail the build (it would corrupt the internal job-line encoding), but it succeeded"
      )

      (check "scrub/plain-target-builds-fine"
        (
          !(scrubBuildFails {
            nixstorage.scrub.enable = true;
            nixstorage.scrub.jobs.root = {
              fsType = "btrfs";
              target = "/tank/archive";
              minCycleDays = 7;
            };
          })
        )
        "a plain nixstorage.scrub target with no delimiter characters should never fail the build on its own"
      )

      # --- nixstorage.scrub: the group-lock's own bash ${...} survives Nix's antiquotation ---
      # Regression pin for a real incident: the lockfile line's
      # `${group:-__solo-$name}` was written WITHOUT the `''$` escape this module's
      # heartbeat string needs for a literal bash `${...}` (see the sibling
      # `''${nibble_min}min''${temp_devices:+...}` a few lines below it, which already
      # gets this right). Nix silently treats the un-escaped form as string interpolation of
      # something it can't actually parse as an expression, and rather than erroring, it strips
      # the braces and leaves the raw text behind -- so the rendered script read
      # `groups/group:-__solo-$name.lock`, not a real expansion. Bash still happily expanded the
      # bare `$name` in that leftover text (valid on its own), so every job silently got its own
      # unique, never-shared lockfile regardless of its declared `group` -- no eval error, no build
      # failure, fully invisible until the actual runtime lock files were inspected on a live host.
      # This is exactly the cross-job double-load protection the group mechanism exists for (see
      # the module header's ASM1166-port-multiplier rationale), so a silent regression here is not
      # cosmetic.
      (
        let
          grouped = evalScrubOnly {
            nixstorage.scrub = {
              enable = true;
              groups.relay = { };
              jobs.a = {
                fsType = "zfs";
                target = "poolA";
                group = "relay";
                minCycleDays = 7;
              };
            };
          };
          scriptText = builtins.readFile grouped.systemd.services.nixstorage-scrub-heartbeat.serviceConfig.ExecStart;
          expected = "groups/\${group:-__solo-$name}.lock";
        in
        check "scrub/group-lockfile-expansion-survives-antiquotation"
          (lib.strings.hasInfix expected scriptText)
          "expected the heartbeat script to contain the literal bash expansion 'groups/\${group:-__solo-\$name}.lock' -- if this fails, an un-escaped \${...} is being silently stripped again, and every job (grouped or not) is getting its own private, never-contended lockfile"
      )

      # --- nixstorage.zpoolScrubHealth: disabled by default emits no units ---
      (
        let
          disabled = evalZpoolScrubHealthOnly { };
        in
        check "zpool-scrub-health/disabled-by-default-emits-no-units" (
          !(disabled.systemd.services ? zpool-scrub-health) && !(disabled.systemd.timers ? zpool-scrub-health)
        ) "expected nixstorage.zpoolScrubHealth to emit no service or timer when disabled"
      )

      # Control for the refusals below: the same helper accepts a valid configuration, so they do not pass on a typo.
      (check "zpool-scrub-health/valid-configuration-builds" (!(zpoolScrubHealthBuildFails {
        nixstorage.zpoolScrubHealth = {
          enable = true;
          script = stubScrubHealthScript;
          pools = [ "tank" ];
          pushUrl = "http://127.0.0.1:8481";
          group = "storage";
          tokenFile = "/run/secrets/token";
        };
      })) "expected a valid nixstorage.zpoolScrubHealth configuration to build, but it failed")

      # --- nixstorage.zpoolScrubHealth: enabled with null tokenFile fails build ---
      (check "zpool-scrub-health/null-tokenfile-fails-the-build" (zpoolScrubHealthBuildFails {
        nixstorage.zpoolScrubHealth = {
          enable = true;
          script = stubScrubHealthScript;
          pools = [ "tank" ];
          pushUrl = "http://127.0.0.1:8481";
          group = "storage";
          tokenFile = null;
        };
      }) "expected nixstorage.zpoolScrubHealth with tokenFile = null to fail the build, but it succeeded")

      # --- nixstorage.zpoolScrubHealth: enabled with empty pools fails build ---
      (check "zpool-scrub-health/empty-pools-fails-the-build" (zpoolScrubHealthBuildFails {
        nixstorage.zpoolScrubHealth = {
          enable = true;
          script = stubScrubHealthScript;
          pools = [ ];
          pushUrl = "http://127.0.0.1:8481";
          group = "storage";
          tokenFile = "/run/secrets/token";
        };
      }) "expected nixstorage.zpoolScrubHealth with pools = [] to fail the build, but it succeeded")

      # --- nixstorage.zpoolScrubHealth: non-positive deadlines fail build ---
      (check "zpool-scrub-health/non-positive-pass-max-days-fails-the-build" (zpoolScrubHealthBuildFails {
        nixstorage.zpoolScrubHealth = {
          enable = true;
          script = stubScrubHealthScript;
          pools = [ "tank" ];
          passMaxDays = 0;
          pushUrl = "http://127.0.0.1:8481";
          group = "storage";
          tokenFile = "/run/secrets/token";
        };
      }) "expected nixstorage.zpoolScrubHealth with passMaxDays = 0 to fail the build, but it succeeded")

      (check "zpool-scrub-health/non-positive-cycle-max-days-fails-the-build" (zpoolScrubHealthBuildFails
        {
          nixstorage.zpoolScrubHealth = {
            enable = true;
            script = stubScrubHealthScript;
            pools = [ "tank" ];
            cycleMaxDays = 0;
            pushUrl = "http://127.0.0.1:8481";
            group = "storage";
            tokenFile = "/run/secrets/token";
          };
        }
      ) "expected nixstorage.zpoolScrubHealth with cycleMaxDays = 0 to fail the build, but it succeeded")

      # --- nixstorage.drbdInit: disabled by default emits no units ---
      (
        let
          disabled = evalDrbdInitOnly { };
        in
        check "drbd-init/disabled-by-default-emits-no-units" (
          !(disabled.systemd.services ? drbd-maintenance)
          && !(disabled.systemd.services ? "drbd-promote@")
          && !(disabled.systemd.services ? drbd-heal-safety)
        ) "expected nixstorage.drbdInit to emit no units when disabled"
      )

      # --- nixstorage.drbdInit: stubs supplied (no drbd-reactor in plain nixpkgs) ---
      # Every failing case below carries the stub packages from
      # stubDrbdInitConfig so a bare `system.build.toplevel` failure from a
      # missing pkgs.drbd-reactor can never masquerade as an assertion
      # failure; the baseline check (valid stubbed config builds fine) guards
      # the same direction.

      # --- nixstorage.drbdInit: valid stubbed config builds fine (baseline) ---
      (check "drbd-init/stubbed-valid-config-builds-fine" (
        !(drbdInitBuildFails stubDrbdInitConfig)
      ) "a valid nixstorage.drbdInit config with stub packages should never fail the build on its own")

      # --- nixstorage.drbdInit: empty resources fails build ---
      (check "drbd-init/empty-resources-fails-the-build" (drbdInitBuildFails {
        nixstorage.drbdInit = stubDrbdInitConfig.nixstorage.drbdInit // {
          resources = [ ];
        };
      }) "expected nixstorage.drbdInit with empty resources to fail the build, but it succeeded")

      # --- nixstorage.drbdInit: empty nodeName fails build ---
      (check "drbd-init/empty-node-name-fails-the-build" (drbdInitBuildFails {
        nixstorage.drbdInit = stubDrbdInitConfig.nixstorage.drbdInit // {
          nodeName = "";
        };
      }) "expected nixstorage.drbdInit with empty nodeName to fail the build, but it succeeded")

      # --- nixstorage.drbdInit: empty domain fails build ---
      (check "drbd-init/empty-domain-fails-the-build" (drbdInitBuildFails {
        nixstorage.drbdInit = stubDrbdInitConfig.nixstorage.drbdInit // {
          domain = "";
        };
      }) "expected nixstorage.drbdInit with empty domain to fail the build, but it succeeded")

      # --- nixstorage.drbdInit: empty maintLabel fails build ---
      (check "drbd-init/empty-maint-label-fails-the-build" (drbdInitBuildFails {
        nixstorage.drbdInit = stubDrbdInitConfig.nixstorage.drbdInit // {
          maintLabel = "";
        };
      }) "expected nixstorage.drbdInit with empty maintLabel to fail the build, but it succeeded")

      # --- nixstorage.drbdInit: every drbd-init unit renders DRBD_INIT_DOMAIN; the
      # maintenance unit renders both settings ---
      (
        let
          cfg = evalDrbdInitOnly stubDrbdInitConfig;
          svc = cfg.systemd.services;
          domainUnits = [
            "drbd-md-app-a"
            "drbd-init-app-a"
            "drbd-verify-app-a"
            "drbd-role-app-a"
            "drbd-heal-app-a"
            "drbd-reconcile-labels"
            "drbd-promote@"
            "drbd-promote-refused@"
            "drbd-maintenance"
          ];
          missingDomain = lib.filter (
            name: svc.${name}.environment.DRBD_INIT_DOMAIN or null != "drbd.example"
          ) domainUnits;
        in
        check "drbd-init/render-both-settings"
          (
            missingDomain == [ ]
            && svc.drbd-maintenance.environment.DRBD_DOMAIN == "drbd.example"
            && svc.drbd-maintenance.environment.DRBD_INIT_DOMAIN == "drbd.example"
            && svc.drbd-maintenance.environment.DRBD_INIT_MAINT_LABEL == "example.ch/maintenance"
          )
          "expected every drbd-init unit to render DRBD_INIT_DOMAIN, and drbd-maintenance to render DRBD_INIT_MAINT_LABEL; missing on: ${lib.concatStringsSep ", " missingDomain}"
      )

      # --- nixstorage.drbdInit: over-long resource name fails build ---
      (check "drbd-init/overlong-resource-fails-the-build"
        (drbdInitBuildFails {
          nixstorage.drbdInit = stubDrbdInitConfig.nixstorage.drbdInit // {
            resources = [ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ];
          };
        })
        "expected nixstorage.drbdInit with a resource name over 54 characters to fail the build, but it succeeded"
      )

      # --- nixstorage.drbdInit: invalid resource name fails build ---
      (check "drbd-init/invalid-resource-name-fails-the-build" (drbdInitBuildFails {
        nixstorage.drbdInit = stubDrbdInitConfig.nixstorage.drbdInit // {
          resources = [ "Bad_Name" ];
          prefers = [ ];
        };
      }) "expected nixstorage.drbdInit with an invalid resource name to fail the build, but it succeeded")

      # --- nixstorage.officeViews: baseline -- the one-view fixture builds ---
      # Every negative office-views check below asserts a build *fails*, and a
      # config that always fails would pass all of them vacuously. This
      # baseline makes the fixture's success explicit, so a regression that
      # breaks the module outright is caught here rather than hiding behind
      # the negative checks.
      (check "office-views/one-view-fixture-builds" (
        !(officeViewsBuildFails officeViewFixture)
      ) "expected the one-view office-views fixture to build, but it failed")

      # --- nixstorage.officeViews: no views (mount script set) -> only the etc entry, no services ---
      (
        let
          cfg = evalOfficeViewsOnly {
            nixstorage.officeViews.mountScript = stubOfficeViewMountScript;
          };
          viewUnitNames = lib.filter (name: lib.hasPrefix "nixstorage-office-view-" name) (
            lib.attrNames cfg.systemd.services
          );
        in
        check "office-views/no-views-only-etc" (
          cfg.environment.etc ? "nixstorage/office-view-mount"
          && lib.hasSuffix "/bin/nixstorage-office-view-mount" (
            builtins.unsafeDiscardStringContext (
              toString cfg.environment.etc."nixstorage/office-view-mount".source
            )
          )
          && viewUnitNames == [ ]
          && !(cfg.systemd.services ? k3s)
        ) "expected no views to install only the etc executable entry and zero view units"
      )

      # --- nixstorage.officeViews: no mount script, no views -> inert ---
      # With `mountScript` unset the module renders nothing: no /etc entry,
      # no view units, and `system.build.toplevel` evaluates cleanly. This
      # is the `nixosModules.default` contract -- a caller importing the
      # default set without setting `mountScript` must not break (the
      # wrapper is only built, and ZFS only pulled in, once a caller sets
      # `mountScript`). Proven twice: on the officeViews module alone,
      # and on the published default module set itself, forcing
      # `system.build.toplevel.drvPath`.
      (
        let
          cfg = evalOfficeViewsOnly { };
          viewUnitNames = lib.filter (name: lib.hasPrefix "nixstorage-office-view-" name) (
            lib.attrNames cfg.systemd.services
          );
          toplevel = builtins.tryEval (builtins.seq cfg.system.build.toplevel.drvPath true);
        in
        check "office-views/no-mount-script-no-views-is-inert"
          (
            !(cfg.environment.etc ? "nixstorage/office-view-mount")
            && viewUnitNames == [ ]
            && !(cfg.systemd.services ? k3s)
            && toplevel.success
          )
          "expected officeViews without a mountScript and no views to be inert (no etc entry, no view units, toplevel evaluates)"
      )

      # --- nixosModules.default: no mountScript -> toplevel drvPath evaluates ---
      (
        let
          cfg = evalDefaultOnly;
          viewUnitNames = lib.filter (name: lib.hasPrefix "nixstorage-office-view-" name) (
            lib.attrNames cfg.systemd.services
          );
          drvPath = builtins.tryEval (
            builtins.seq cfg.system.build.toplevel.drvPath cfg.system.build.toplevel.drvPath
          );
        in
        check "office-views/default-without-mount-script-evaluates"
          (drvPath.success && !(cfg.environment.etc ? "nixstorage/office-view-mount") && viewUnitNames == [ ])
          "expected nixosModules.default without a mountScript to evaluate system.build.toplevel.drvPath cleanly, with no etc entry and no view units"
      )

      # --- nixstorage.officeViews: no mount script fails with views ---
      # Declaring a view without a mount script must fail the build (the
      # assertion), never render an `exec bash "$@"` shell.
      (check "office-views/no-mount-script-fails-the-build" (officeViewsBuildFails {
        nixstorage.officeViews.views.app = {
          dataset = "tank/app";
          source = "/tank/app/data";
          target = "/run/views/app";
          diskUid = 1000;
          diskGid = 1000;
          viewUid = 2000;
          viewGid = 2000;
        };
      }) "expected a view declared without mountScript to fail the build, but it succeeded")

      # --- nixstorage.officeViews: one neutral view renders the exact service ---
      (
        let
          cfg = evalOfficeViewsOnly officeViewFixture;
          svc = cfg.systemd.services.nixstorage-office-view-app;
          expectedUp =
            "up "
            + lib.escapeShellArg "tank/app"
            + " "
            + lib.escapeShellArg "/tank/app/data"
            + " "
            + lib.escapeShellArg "/run/views/app"
            + " "
            + lib.escapeShellArg "1000"
            + " "
            + lib.escapeShellArg "1000"
            + " "
            + lib.escapeShellArg "2000"
            + " "
            + lib.escapeShellArg "2000";
          expectedDown = "down " + lib.escapeShellArg "/run/views/app";
        in
        check "office-views/one-view-renders-service" (
          svc.description == "ID-mapped app view of human-owned data"
          &&
            svc.wantedBy == [
              "multi-user.target"
              "k3s.service"
            ]
          && svc.before == [ "k3s.service" ]
          && svc.requires == [ "zfs-mount.service" ]
          && svc.after == [ "zfs-mount.service" ]
          && svc.serviceConfig.Type == "oneshot"
          && svc.serviceConfig.RemainAfterExit == true
          && svc.serviceConfig.TimeoutStartSec == 30
          && svc.serviceConfig.TimeoutStopSec == 30
          && lib.hasInfix expectedUp svc.serviceConfig.ExecStart
          && lib.hasInfix expectedDown svc.serviceConfig.ExecStop
          && cfg.environment.etc ? "nixstorage/office-view-mount"
          && lib.hasSuffix "/bin/nixstorage-office-view-mount" (
            builtins.unsafeDiscardStringContext (
              toString cfg.environment.etc."nixstorage/office-view-mount".source
            )
          )
          && lib.hasPrefix "/nix/store/" (builtins.unsafeDiscardStringContext svc.serviceConfig.ExecStart)
          && lib.hasInfix "/bin/nixstorage-office-view-mount " (
            builtins.unsafeDiscardStringContext svc.serviceConfig.ExecStart
          )
          && !(cfg.systemd.services ? k3s)
        ) "expected the exact office-view service fields, the etc executable, and no k3s.service definition"
      )

      # --- nixstorage.officeViews: duplicate target fails build ---
      (check "office-views/duplicate-target-fails-the-build" (officeViewsBuildFails {
        nixstorage.officeViews = {
          mountScript = stubOfficeViewMountScript;
          views.a = {
            dataset = "tank/app";
            source = "/tank/app/data";
            target = "/run/views/app";
            diskUid = 1000;
            diskGid = 1000;
            viewUid = 2000;
            viewGid = 2000;
          };
          views.b = {
            dataset = "tank/app";
            source = "/tank/app/data";
            target = "/run/views/app";
            diskUid = 1000;
            diskGid = 1000;
            viewUid = 2000;
            viewGid = 2000;
          };
        };
      }) "expected two office views sharing one target to fail the build, but it succeeded")

      # --- nixstorage.officeViews: missing mountScript with a view fails build ---
      (check "office-views/missing-mount-script-fails-the-build" (officeViewsBuildFails {
        nixstorage.officeViews.views.app = {
          dataset = "tank/app";
          source = "/tank/app/data";
          target = "/run/views/app";
          diskUid = 1000;
          diskGid = 1000;
          viewUid = 2000;
          viewGid = 2000;
        };
      }) "expected a view declared without mountScript to fail the build, but it succeeded")

      # --- nixstorage.officeViews: empty source fails build ---
      (check "office-views/empty-source-fails-the-build" (officeViewsBuildFails {
        nixstorage.officeViews = {
          mountScript = stubOfficeViewMountScript;
          views.app = {
            dataset = "tank/app";
            source = "";
            target = "/run/views/app";
            diskUid = 1000;
            diskGid = 1000;
            viewUid = 2000;
            viewGid = 2000;
          };
        };
      }) "expected a view with an empty source to fail the build, but it succeeded")

      # --- nixstorage.drbdInit: prefers outside resources fails build ---
      (check "drbd-init/undeclared-prefers-fails-the-build"
        (drbdInitBuildFails {
          nixstorage.drbdInit = stubDrbdInitConfig.nixstorage.drbdInit // {
            prefers = [ "app-missing" ];
          };
        })
        "expected nixstorage.drbdInit with prefers listing an undeclared resource to fail the build, but it succeeded"
      )
    ];

  failed = builtins.filter (r: !r.ok) results;
  report = lib.concatMapStringsSep "\n" (r: "  - ${r.name}: ${r.detail}") failed;

  eval-tests =
    if failed != [ ] then
      throw ''
        nixstorage eval-tests FAILED (${toString (builtins.length failed)}/${toString (builtins.length results)}):
        ${report}
      ''
    else
      # Depending on `passedCount` forces `results`, so the tests genuinely
      # run under `nix flake check` rather than merely being defined.
      pkgs.runCommand "nixstorage-eval-tests" { passedCount = toString (builtins.length results); } ''
        echo "all $passedCount nixstorage eval tests passed"
        touch $out
      '';

  # ── the composed-host check: every real, implemented option, once ───────
  # A `lib.nixosSystem` composing all five modules plus nixiam's posix module against
  # examples/host/configuration.nix, discarding the drvPath's string context so this evaluates a
  # system rather than building one. nixiam.nixosModules.posix is a real, shipped module (see
  # README's Status) -- if that ever regresses, this is the one check that will say so by
  # refusing to evaluate.
  composedHost = lib.nixosSystem {
    inherit system;
    modules = [
      shapeModule
      deliveryModule
      reconcilerModule
      layoutModule
      scrubModule
      nixiam.nixosModules.posix
      ../examples/host/configuration.nix
    ];
  };

  modules-evaluate = pkgs.writeText "nixstorage-host-drvpath" (
    builtins.unsafeDiscardStringContext composedHost.config.system.build.toplevel.drvPath
  );
in
{
  inherit eval-tests modules-evaluate;

  # The shared private-pattern scan over this repo's own source, from the same nixtest fixture
  # `disks-purity` above comes from -- a fast-failing backstop against publishing the family's
  # already-known private values. It reads `self`, so it scans exactly what `nix flake check`
  # would publish.
  leak-check = nixtest.lib.mkLeakCheck {
    inherit pkgs;
    src = self;
  };
  # the heartbeat's idle gate, run for real against fixture /proc files (see ./scrub-idle-gate.nix)
  scrub-idle-gate = import ./scrub-idle-gate.nix {
    inherit
      pkgs
      lib
      nixpkgs
      system
      scrubModule
      bareStubs
      ;
  };
  # csrm renders its two oneshots and two timers, never a destructive subcommand, with the hardening that keeps it a reader (eval-time proof)
  csrm-renders =
    let
      cfg =
        (import (nixpkgs + "/nixos/lib/eval-config.nix") {
          inherit system;
          modules = [
            csrmModule
            {
              nixstorage.csrm = {
                enable = true;
                package = pkgs.hello;
                catalogue = pkgs.writeText "csrm-catalogue.toml" "";
                s3 = true;
              };
            }
            bareStubs
          ];
        }).config;
      exec = cfg.systemd.services.csrm.serviceConfig.ExecStart;
      deepExec = cfg.systemd.services.csrm-deep.serviceConfig.ExecStart;
      ok =
        lib.hasInfix "csrm run --s3 " exec
        && lib.hasInfix "--textfile /var/lib/node-exporter-textfile/csrm.prom" exec
        && lib.hasInfix "--deep" deepExec
        && !(lib.hasInfix "evict" exec)
        && !(lib.hasInfix "evict" deepExec)
        && cfg.systemd.services.csrm.serviceConfig.NoNewPrivileges
        && cfg.systemd.services.csrm.serviceConfig.ProtectSystem == "strict"
        && cfg.systemd.timers.csrm.timerConfig.OnUnitActiveSec == "10min"
        && cfg.systemd.timers.csrm-deep.timerConfig.OnCalendar == "*-*-* 03:40:00";
    in
    assert lib.assertMsg ok "nixstorage.csrm did not render the expected dry-run units and timers";
    pkgs.writeText "csrm-renders" "ok";
  # zpoolScrubHealth renders its oneshot service, environment, script invocation, and 6h timer (eval-time proof)
  zpool-scrub-health-renders =
    let
      cfg = evalZpoolScrubHealthOnly {
        nixstorage.zpoolScrubHealth = {
          enable = true;
          pools = [
            "tank"
            "archive"
          ];
          pushUrl = "http://127.0.0.1:8481";
          group = "storage";
          tokenFile = "/run/secrets/token";
          script = stubScrubHealthScript;
        };
      };
      svc = cfg.systemd.services.zpool-scrub-health;
      tmr = cfg.systemd.timers.zpool-scrub-health;
      expectedExec = builtins.unsafeDiscardStringContext "exec bash ${stubScrubHealthScript} tank archive";
      ok =
        builtins.removeAttrs svc.environment [ "PATH" ] == {
          TOKENFILE = "/run/secrets/token";
          PUSHURL = "http://127.0.0.1:8481";
          PUSHSUFFIX = "";
          GROUP = "storage";
          PASS_MAX_DAYS = "35";
          CYCLE_MAX_DAYS = "60";
        }
        && svc.environment ? PATH
        && lib.hasInfix expectedExec svc.script
        && lib.hasInfix "unit-script-zpool-scrub-health-start" svc.serviceConfig.ExecStart
        && svc.serviceConfig.Type == "oneshot"
        && svc.serviceConfig.TimeoutStartSec == "5min"
        && svc.after == [ "network-online.target" ]
        && svc.wants == [ "network-online.target" ]
        && tmr.wantedBy == [ "timers.target" ]
        && tmr.timerConfig.OnCalendar == "*-*-* 00/6:20:00"
        && tmr.timerConfig.Persistent == true
        && tmr.timerConfig.RandomizedDelaySec == "5min";
    in
    assert lib.assertMsg ok "nixstorage.zpoolScrubHealth did not render the expected service and timer";
    pkgs.writeText "zpool-scrub-health-renders" "ok";
  # drbdInit renders every drbd-init-driven unit with its exact subcommands and
  # switch-safety settings (eval-time proof; nothing heavy is built)
  drbd-init-renders =
    let
      cfg = evalDrbdInitOnly {
        nixstorage.drbdInit = {
          enable = true;
          package = stubDrbdInitPackage;
          nodeName = "node-0";
          domain = "drbd.example";
          maintLabel = "example.ch/maintenance";
          resources = [
            "app-a"
            "app-b"
          ];
          prefers = [ "app-a" ];
          drbdPackage = pkgs.hello;
          drbdReactorPackage = pkgs.hello;
          k3sPackage = pkgs.hello;
        };
      };
      bin = "${stubDrbdInitPackage}/bin/drbd-init";
      svc = cfg.systemd.services;
      tmr = cfg.systemd.timers;
      ok =
        # per-resource units for app-a
        (svc ? drbd-md-app-a)
        && (svc ? drbd-init-app-a)
        && (svc ? drbd-verify-app-a)
        && (svc ? drbd-role-app-a)
        && (svc ? drbd-heal-app-a)
        && (svc ? drbd-md-app-b)
        && (tmr ? drbd-verify-app-a)
        && (tmr ? drbd-verify-app-b)
        # exact drbd-init subcommands
        && lib.hasInfix " md app-a" svc.drbd-md-app-a.serviceConfig.ExecStart
        && lib.hasInfix " app-a --node node-0" svc.drbd-init-app-a.serviceConfig.ExecStart
        && lib.hasInfix " verify app-a --node node-0" svc.drbd-verify-app-a.serviceConfig.ExecStart
        && lib.hasInfix " role-guard app-a" svc.drbd-role-app-a.serviceConfig.ExecStartPre
        && lib.hasInfix " role-up app-a" svc.drbd-role-app-a.serviceConfig.ExecStart
        && lib.hasInfix "heal-demote app-a" (
          lib.concatStringsSep " " (lib.toList svc.drbd-heal-app-a.serviceConfig.ExecStart)
        )
        && lib.hasInfix " role-reconcile app-a" (
          lib.concatStringsSep " " (lib.toList svc.drbd-heal-app-a.serviceConfig.ExecStart)
        )
        && lib.hasInfix "role-reconcile app-a" (
          lib.concatStringsSep " " (lib.toList svc.drbd-reconcile-labels.serviceConfig.ExecStart)
        )
        && lib.hasInfix "role-reconcile app-b" (
          lib.concatStringsSep " " (lib.toList svc.drbd-reconcile-labels.serviceConfig.ExecStart)
        )
        && lib.hasInfix "maintenance --node node-0" svc.drbd-maintenance.serviceConfig.ExecStart
        && lib.hasInfix "--resources app-a,app-b" svc.drbd-maintenance.serviceConfig.ExecStart
        && lib.hasInfix "--prefers app-a" svc.drbd-maintenance.serviceConfig.ExecStart
        && lib.hasInfix " promote %I" svc."drbd-promote@".serviceConfig.ExecStart
        &&
          lib.hasInfix "promote-refused drbd-promote@%i.service"
            svc."drbd-promote-refused@".serviceConfig.ExecStart
        && lib.hasInfix "drbd-heal-app-a.service" svc.drbd-heal-safety.serviceConfig.ExecStart
        && lib.hasInfix "drbd-heal-app-b.service" svc.drbd-heal-safety.serviceConfig.ExecStart
        && lib.hasInfix "drbd-reconcile-labels.service" svc.drbd-node-watch.script
        && lib.hasInfix "/bin/k3s kubectl --kubeconfig /var/lib/rancher/k3s/agent/kubelet.kubeconfig" svc.drbd-role-app-a.environment.KUBECTL
        && svc.drbd-heal-app-a.environment.KUBECTL == svc.drbd-role-app-a.environment.KUBECTL
        && svc.drbd-reconcile-labels.environment.KUBECTL == svc.drbd-role-app-a.environment.KUBECTL
        && lib.hasInfix "--watch --output name" svc.drbd-node-watch.script
        && lib.hasInfix "/bin/k3s kubectl --kubeconfig /var/lib/rancher/k3s/agent/kubelet.kubeconfig" svc.drbd-node-watch.script
        # environment and selectors
        && svc.drbd-role-app-a.environment.DRBD_DOMAIN == "drbd.example"
        && svc.drbd-role-app-a.environment.NODE == "node-0"
        && svc.drbd-heal-app-a.environment.DRBD_DOMAIN == "drbd.example"
        && svc.drbd-reconcile-labels.environment.DRBD_DOMAIN == "drbd.example"
        && svc."drbd-promote@".environment.DRBD_NO_PROMOTE_FLAG == "/run/drbd-no-promote"
        && lib.hasInfix "drbd.example/resource=app-a" (
          lib.concatStringsSep " " (lib.toList svc.drbd-role-app-a.serviceConfig.ExecStop)
        )
        && lib.hasInfix "spec.nodeName=node-0" (
          lib.concatStringsSep " " (lib.toList svc.drbd-role-app-a.serviceConfig.ExecStop)
        )
        && lib.hasInfix " role-down app-a" (
          lib.concatStringsSep " " (lib.toList svc.drbd-role-app-a.serviceConfig.ExecStop)
        )
        # types and switch-safety invariants
        && svc.drbd-md-app-a.serviceConfig.Type == "oneshot"
        && svc.drbd-md-app-a.serviceConfig.RemainAfterExit == true
        && svc.drbd-md-app-a.restartIfChanged == false
        && svc.drbd-md-app-a.stopIfChanged == false
        && svc.drbd-md-app-a.serviceConfig.KeyringMode == "shared"
        && svc.drbd-init-app-a.serviceConfig.Type == "simple"
        && svc.drbd-init-app-a.serviceConfig.Restart == "no"
        && svc.drbd-verify-app-a.serviceConfig.Type == "oneshot"
        && svc.drbd-verify-app-a.restartIfChanged == false
        && svc.drbd-verify-app-a.serviceConfig.KeyringMode == "shared"
        && svc.drbd-verify-app-a.serviceConfig.TimeoutStartSec == "3h"
        && tmr.drbd-verify-app-a.timerConfig.OnBootSec == "15min"
        && tmr.drbd-verify-app-a.timerConfig.OnCalendar == "Sun *-*-* 03:00:00"
        && tmr.drbd-verify-app-a.timerConfig.RandomizedDelaySec == "30min"
        && tmr.drbd-verify-app-a.timerConfig.Persistent == false
        && svc.drbd-role-app-a.serviceConfig.Type == "oneshot"
        && svc.drbd-role-app-a.serviceConfig.RemainAfterExit == true
        && svc.drbd-role-app-a.restartIfChanged == false
        && svc.drbd-role-app-a.stopIfChanged == false
        && svc.drbd-role-app-a.serviceConfig.TimeoutStopSec == "180s"
        && svc.drbd-heal-app-a.serviceConfig.Type == "oneshot"
        && svc.drbd-heal-app-a.serviceConfig.KeyringMode == "shared"
        && svc.drbd-reconcile-labels.serviceConfig.Type == "oneshot"
        && svc.drbd-node-watch.serviceConfig.Type == "simple"
        && svc.drbd-node-watch.serviceConfig.Restart == "always"
        && svc.drbd-node-watch.serviceConfig.RestartSec == "30s"
        && svc.drbd-maintenance.serviceConfig.Restart == "always"
        && svc.drbd-maintenance.serviceConfig.RestartSec == "5s"
        && svc."drbd-promote@".restartIfChanged == false
        && svc."drbd-promote@".stopIfChanged == false
        && svc."drbd-promote@".serviceConfig.Type == "oneshot"
        && svc."drbd-promote@".serviceConfig.RemainAfterExit == true
        && svc."drbd-promote@".unitConfig.CollectMode == "inactive-or-failed"
        && svc."drbd-promote@".unitConfig.OnFailure == "drbd-promote-refused@%i.service"
        && svc."drbd-promote@".partOf == [ "drbd-services@%i.target" ]
        && svc."drbd-promote-refused@".serviceConfig.Type == "oneshot"
        && tmr.drbd-heal-safety.timerConfig.OnBootSec == "90s"
        && tmr.drbd-heal-safety.timerConfig.OnUnitActiveSec == "1h"
        && tmr.drbd-heal-safety.timerConfig.AccuracySec == "1min"
        # ordering and wantedBy
        &&
          svc.drbd-md-app-a.before == [
            "drbd.service"
            "drbd-heal-app-a.service"
          ]
        &&
          svc.drbd-md-app-a.wantedBy == [
            "drbd.service"
            "multi-user.target"
          ]
        &&
          svc.drbd-md-app-a.after == [
            "drbd-module.service"
            "drbd-tls-keys.service"
          ]
        && svc.drbd-maintenance.wantedBy == [ "multi-user.target" ]
        &&
          svc.drbd-maintenance.after == [
            "k3s.service"
            "drbd-reactor.service"
          ]
        && svc.drbd-node-watch.wantedBy == [ "multi-user.target" ]
        && svc.drbd-node-watch.after == [ "k3s.service" ]
        # target and tmpfiles
        && cfg.systemd.targets."drbd-services@".unitConfig.X-OnlyManualStart == true
        && cfg.systemd.targets."drbd-services@".unitConfig.BindsTo == "drbd-promote@%i.service"
        && lib.any (r: lib.hasInfix "f! /run/drbd-no-promote" r) cfg.systemd.tmpfiles.rules
        && lib.any (r: lib.hasPrefix "d /var/lib/drbd" r) cfg.systemd.tmpfiles.rules
        # binary is the stub package's drbd-init, nothing copied
        && lib.hasPrefix bin svc.drbd-md-app-a.serviceConfig.ExecStart;
    in
    assert lib.assertMsg ok "nixstorage.drbdInit did not render the expected drbd-init units";
    pkgs.writeText "drbd-init-renders" "ok";
  # the DRBD overlay evaluates and carries both fixes: drbd has the host keyutils, coccinelle no broken pcre input (eval-time proof; nothing is built)
  drbd-overlay =
    let
      overlaid = pkgs.extend self.overlays.drbd;
      hasKeyutils = lib.any (d: (d.pname or "") == "keyutils") overlaid.drbd.buildInputs;
      noBrokenPcre = lib.all (
        d: (d.pname or "") != "pcre" || !(d.meta.broken or false)
      ) overlaid.coccinelle.buildInputs;
    in
    assert lib.assertMsg hasKeyutils "overlays.drbd: drbd does not take the host keyutils library";
    assert lib.assertMsg noBrokenPcre "overlays.drbd: coccinelle still has a broken pcre input";
    pkgs.writeText "drbd-overlay-drvpaths" (
      builtins.unsafeDiscardStringContext (
        lib.concatMapStringsSep "\n" (p: p.drvPath) [
          overlaid.drbd
          overlaid.drbd-reactor
          overlaid.coccinelle
        ]
      )
    );
  # the shape convergence script, run for real against a fake `zfs` (see ./shape-converge.nix)
  shape-converge-runtime = import ./shape-converge.nix {
    inherit pkgs;
    evalShape = evalShapeDeliveryReconciler;
  };
  layout-image-build-proof = layoutChecks.layoutImageBuildProof;
  layout-partuuid-proof = layoutChecks.layoutPartUuidProof;
  layout-verify-detects-drift = layoutChecks.layoutVerifyDriftProof;
}
