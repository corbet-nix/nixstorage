# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/drbd-init.nix
#
# nixstorage.drbdInit -- DRBD node initialisation, verification, maintenance,
# promotion guard, role labelling and orphan demotion for a node, driven by
# the prebuilt `drbd-init` binary. This module only declares options and
# renders systemd units that invoke that binary directly; it never builds
# the binary, fetches it, or carries any deployment-specific values. The
# deploying repository supplies the package and every node- or
# deployment-specific setting.
#
# Switch-safety invariants are preserved by invoking the packaged binary
# directly for every action (no copied shell scripts for drbd-init-driven
# units) and by the restartIfChanged/stopIfChanged, KeyringMode and
# manual-start settings rendered below.
#
# SCOPE: NixOS-only (systemd services, timers, targets and tmpfiles), like
# `scrub`, `csrm` and `zpoolScrubHealth` -- deliberately absent from
# systemManagerModules.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixstorage.drbdInit;
  inherit (lib)
    mkEnableOption
    mkIf
    mkOption
    types
    ;

  drbdInitBin = "${cfg.package}/bin/drbd-init";
  roleKubectl = "${cfg.k3sPackage}/bin/k3s kubectl --kubeconfig ${cfg.kubeconfig}";
  systemctlBin = "${config.systemd.package}/bin/systemctl";

  reconcileEnv = {
    DRBD_DOMAIN = cfg.domain;
    DRBD_INIT_DOMAIN = cfg.domain;
    KUBECTL = roleKubectl;
    NODE = cfg.nodeName;
    DRBDSETUP = "${cfg.drbdPackage}/bin/drbdsetup";
    DATE = "${pkgs.coreutils}/bin/date";
    SYSTEMCTL = systemctlBin;
    JOURNALCTL = "${config.systemd.package}/bin/journalctl";
    SYSTEMD_ESCAPE = "${config.systemd.package}/bin/systemd-escape";
  };

  mdServices = lib.listToAttrs (
    map (name: {
      name = "drbd-md-${name}";
      value = {
        description = "drbd-init: prepare DRBD metadata for ${name}";
        before = [
          "drbd.service"
          "drbd-heal-${name}.service"
        ];
        wantedBy = [
          "drbd.service"
          "multi-user.target"
        ];
        after = cfg.mdAfter;
        wants = cfg.mdAfter ++ [ "drbd-heal-${name}.service" ];
        restartIfChanged = false;
        stopIfChanged = false;
        path = [ cfg.drbdPackage ];
        environment = {
          DRBD_INIT_DOMAIN = cfg.domain;
        };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          KeyringMode = "shared";
          ExecStart = "${drbdInitBin} md ${name}";
        };
      };
    }) cfg.resources
  );

  initServices = lib.listToAttrs (
    map (name: {
      name = "drbd-init-${name}";
      value = {
        description = "drbd-init: initialise DRBD resource ${name} on ${cfg.nodeName}";
        after = [
          "drbd.service"
          "drbd-heal-${name}.service"
        ];
        wantedBy = [
          "drbd.service"
          "multi-user.target"
        ];
        path = [
          cfg.drbdPackage
          pkgs.util-linux
          pkgs.e2fsprogs
        ];
        environment = {
          DRBD_INIT_DOMAIN = cfg.domain;
        };
        serviceConfig = {
          Type = "simple";
          Restart = "no";
          ExecStart = "${drbdInitBin} ${name} --node ${cfg.nodeName}";
        };
      };
    }) cfg.resources
  );

  verifyServices = lib.listToAttrs (
    map (name: {
      name = "drbd-verify-${name}";
      value = {
        description = "drbd-init: verify DRBD resource ${name} on ${cfg.nodeName}";
        after = [ "drbd.service" ];
        wants = [ "drbd.service" ];
        restartIfChanged = false;
        path = [ cfg.drbdPackage ];
        environment = {
          DRBD_INIT_DOMAIN = cfg.domain;
        };
        serviceConfig = {
          Type = "oneshot";
          KeyringMode = "shared";
          TimeoutStartSec = "3h";
          ExecStart = "${drbdInitBin} verify ${name} --node ${cfg.nodeName}";
        };
      };
    }) cfg.resources
  );

  verifyTimers = lib.listToAttrs (
    map (name: {
      name = "drbd-verify-${name}";
      value = {
        description = "Periodically verify DRBD resource ${name}";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = cfg.verifyOnBootSec;
          OnCalendar = cfg.verifyOnCalendar;
          RandomizedDelaySec = cfg.verifyRandomizedDelaySec;
          Persistent = false;
        };
      };
    }) cfg.resources
  );

  roleServices = lib.listToAttrs (
    map (name: {
      name = "drbd-role-${name}";
      value = {
        description = "drbd-init: label the ${name} pod role on ${cfg.nodeName}";
        after = [
          "drbd-mount-${name}.service"
          "k3s.service"
        ];
        restartIfChanged = false;
        stopIfChanged = false;
        environment = {
          DRBD_DOMAIN = cfg.domain;
          DRBD_INIT_DOMAIN = cfg.domain;
          KUBECTL = roleKubectl;
          NODE = cfg.nodeName;
          DRBDSETUP = "${cfg.drbdPackage}/bin/drbdsetup";
          DATE = "${pkgs.coreutils}/bin/date";
        };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          TimeoutStopSec = "180s";
          ExecStartPre = "${drbdInitBin} role-guard ${name}";
          ExecStart = "${drbdInitBin} role-up ${name}";
          ExecStop = [
            "-${drbdInitBin} role-down ${name}"
            "-${roleKubectl} wait --for=delete pod -A -l ${cfg.domain}/resource=${name} --field-selector spec.nodeName=${cfg.nodeName} --timeout=${cfg.podDeleteWaitTimeout}"
          ];
        };
      };
    }) cfg.resources
  );

  healServices = lib.listToAttrs (
    map (name: {
      name = "drbd-heal-${name}";
      value = {
        description = "drbd-init: heal and demote orphaned DRBD resource ${name}";
        after = [
          "drbd.service"
          "drbd-md-${name}.service"
        ];
        requires = [ "drbd-md-${name}.service" ];
        path = [ cfg.drbdPackage ];
        environment = reconcileEnv;
        serviceConfig = {
          Type = "oneshot";
          KeyringMode = "shared";
          ExecStartPre = "${pkgs.coreutils}/bin/sleep 5";
          ExecStart = [
            "${drbdInitBin} heal-demote ${name}"
            "${cfg.drbdPackage}/bin/drbdadm adjust ${name}"
            "-${drbdInitBin} role-reconcile ${name}"
          ];
        };
      };
    }) cfg.resources
  );
in
{
  options.nixstorage.drbdInit = {
    enable = mkEnableOption "drbd-init DRBD node initialisation and role labelling";

    package = mkOption {
      type = types.package;
      description = "The prebuilt drbd-init release package, supplied by the deploying repository.";
    };

    nodeName = mkOption {
      type = types.str;
      default = "";
      description = "Kubernetes/DRBD node name of this host.";
    };

    domain = mkOption {
      type = types.str;
      default = "";
      description = "Kubernetes label/annotation domain prefix (e.g. drbd.example), passed as DRBD_DOMAIN and DRBD_INIT_DOMAIN.";
    };

    maintLabel = mkOption {
      type = types.str;
      default = "";
      description = "Maintenance label passed to the maintenance unit as DRBD_INIT_MAINT_LABEL.";
    };

    resources = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Active DRBD resource names on this node.";
    };

    prefers = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Subset of resources whose preferred slot is this node (passed via --prefers to drbd-init maintenance).";
    };

    drbdPackage = mkOption {
      type = types.package;
      default = pkgs.drbd;
      description = "DRBD userland package providing drbdsetup and drbdadm.";
    };

    drbdReactorPackage = mkOption {
      type = types.package;
      default = pkgs.drbd-reactor;
      description = "drbd-reactor package put on the maintenance unit's PATH.";
    };

    k3sPackage = mkOption {
      type = types.package;
      default = pkgs.k3s;
      description = "k3s package providing k3s and kubectl.";
    };

    kubeconfig = mkOption {
      type = types.str;
      default = "/var/lib/rancher/k3s/agent/kubelet.kubeconfig";
      description = "Node-scoped kubeconfig used by the role and node-watch units.";
    };

    noPromoteFlag = mkOption {
      type = types.str;
      default = "/run/drbd-no-promote";
      description = "Flag file whose presence refuses promotion until the node has read its own state.";
    };

    mdAfter = mkOption {
      type = types.listOf types.str;
      default = [
        "drbd-module.service"
        "drbd-tls-keys.service"
      ];
      description = "Units ordered before each drbd-md-<resource> service.";
    };

    verifyOnBootSec = mkOption {
      type = types.str;
      default = "15min";
      description = "OnBootSec of each drbd-verify timer.";
    };

    verifyOnCalendar = mkOption {
      type = types.str;
      default = "Sun *-*-* 03:00:00";
      description = "OnCalendar of each drbd-verify timer.";
    };

    verifyRandomizedDelaySec = mkOption {
      type = types.str;
      default = "30min";
      description = "RandomizedDelaySec of each drbd-verify timer.";
    };

    healSafetyOnBootSec = mkOption {
      type = types.str;
      default = "90s";
      description = "OnBootSec of the drbd-heal-safety timer.";
    };

    healSafetyOnUnitActiveSec = mkOption {
      type = types.str;
      default = "1h";
      description = "OnUnitActiveSec of the drbd-heal-safety timer.";
    };

    podDeleteWaitTimeout = mkOption {
      type = types.str;
      default = "150s";
      description = "Timeout for waiting for resource pods to be deleted when the role goes down.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.nodeName != "";
        message = "nixstorage.drbdInit.nodeName must be non-empty when enabled.";
      }
      {
        assertion = cfg.domain != "";
        message = "nixstorage.drbdInit.domain must be non-empty when enabled.";
      }
      {
        assertion = cfg.maintLabel != "";
        message = "nixstorage.drbdInit.maintLabel must be non-empty when enabled.";
      }
      {
        assertion = cfg.resources != [ ];
        message = "nixstorage.drbdInit.resources must be non-empty when enabled.";
      }
      {
        assertion = lib.all (name: builtins.stringLength "promoted-${name}" <= 63) cfg.resources;
        message = "nixstorage.drbdInit.resources: each name with the promoted- prefix must fit the 63-character annotation key limit.";
      }
      {
        assertion = lib.all (name: builtins.match "[a-z0-9][a-z0-9-]*" name != null) cfg.resources;
        message = "nixstorage.drbdInit.resources: each resource name must match [a-z0-9][a-z0-9-]* (lowercase letters, digits and hyphens, starting with a letter or digit).";
      }
      {
        assertion = lib.all (p: lib.elem p cfg.resources) cfg.prefers;
        message = "nixstorage.drbdInit.prefers must be a subset of nixstorage.drbdInit.resources.";
      }
    ];

    systemd.services =
      mdServices
      // initServices
      // verifyServices
      // roleServices
      // healServices
      // {
        drbd-reconcile-labels = {
          description = "drbd-init: reconcile DRBD role labels on ${cfg.nodeName}";
          environment = reconcileEnv;
          serviceConfig = {
            Type = "oneshot";
            ExecStart = map (name: "-${drbdInitBin} role-reconcile ${name}") cfg.resources;
          };
        };

        drbd-node-watch = {
          description = "drbd-init: watch this node and reconcile DRBD role labels on change";
          after = [ "k3s.service" ];
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            Type = "simple";
            Restart = "always";
            RestartSec = "30s";
          };
          script = ''
            ${roleKubectl} get node ${lib.escapeShellArg cfg.nodeName} --watch --output name | while read -r _; do
              ${systemctlBin} start --no-block drbd-reconcile-labels.service
            done
          '';
        };

        drbd-heal-safety = {
          description = "drbd-init: start every drbd-heal service on ${cfg.nodeName}";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${systemctlBin} start --no-block ${
              lib.concatMapStringsSep " " (name: "drbd-heal-${name}.service") cfg.resources
            }";
          };
        };

        drbd-maintenance = {
          description = "drbd-init: DRBD resource maintenance on ${cfg.nodeName}";
          after = [
            "k3s.service"
            "drbd-reactor.service"
          ];
          wantedBy = [ "multi-user.target" ];
          path = [
            cfg.drbdPackage
            cfg.drbdReactorPackage
            pkgs.systemd
          ];
          environment = {
            DRBD_DOMAIN = cfg.domain;
            DRBD_INIT_DOMAIN = cfg.domain;
            DRBD_INIT_MAINT_LABEL = cfg.maintLabel;
          };
          serviceConfig = {
            Type = "simple";
            Restart = "always";
            RestartSec = "5s";
            ExecStart = "${drbdInitBin} maintenance --node ${cfg.nodeName} --k3s ${cfg.k3sPackage}/bin/k3s --resources ${lib.concatStringsSep "," cfg.resources}${
              lib.optionalString (cfg.prefers != [ ]) " --prefers ${lib.concatStringsSep "," cfg.prefers}"
            }";
          };
        };

        "drbd-promote@" = {
          description = "drbd-init: guard DRBD promotion for %i";
          partOf = [ "drbd-services@%i.target" ];
          restartIfChanged = false;
          stopIfChanged = false;
          unitConfig = {
            CollectMode = "inactive-or-failed";
            OnFailure = "drbd-promote-refused@%i.service";
          };
          environment = {
            DRBD_INIT_DOMAIN = cfg.domain;
            DRBD_NO_PROMOTE_FLAG = cfg.noPromoteFlag;
            DRBDSETUP = "${cfg.drbdPackage}/bin/drbdsetup";
          };
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${drbdInitBin} promote %I";
            ExecStop = "${cfg.drbdPackage}/bin/drbdsetup secondary %I";
          };
        };

        "drbd-promote-refused@" = {
          description = "drbd-init: demote after a refused DRBD promotion for %i";
          environment = {
            DRBD_INIT_DOMAIN = cfg.domain;
            DRBDSETUP = "${cfg.drbdPackage}/bin/drbdsetup";
            SYSTEMCTL = systemctlBin;
          };
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${drbdInitBin} promote-refused drbd-promote@%i.service";
          };
        };
      };

    systemd.timers = verifyTimers // {
      drbd-heal-safety = {
        description = "Periodically start every drbd-heal service";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = cfg.healSafetyOnBootSec;
          OnUnitActiveSec = cfg.healSafetyOnUnitActiveSec;
          AccuracySec = "1min";
        };
      };
    };

    systemd.targets."drbd-services@" = {
      description = "DRBD services target for %i";
      unitConfig = {
        BindsTo = "drbd-promote@%i.service";
        X-OnlyManualStart = true;
      };
    };

    systemd.tmpfiles.rules = [
      "d /var/lib/drbd 0755 root root -"
      "f! ${cfg.noPromoteFlag} 0644 root root - booting: the node has not read its own state yet"
    ];
  };
}
