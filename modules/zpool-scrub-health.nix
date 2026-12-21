# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/zpool-scrub-health.nix
#
# nixstorage.zpoolScrubHealth -- evaluates ZFS pool scrub cycle health on a
# schedule and publishes status to a heartbeat push endpoint.
#
# Scrub-cycle health model (evaluated independently per pool; overall status is
# the logical AND across all configured pools):
#   1. Clean always: any pool with scrub/read/write/checksum errors is unhealthy
#      immediately, regardless of scrub timing.
#   2. In-flight pass age: a scrub pass currently in progress (or paused between
#      gated windows) is healthy as long as it started fewer than `passMaxDays`
#      ago. Windowed, idle-/RAM-/temperature-gated scrubbing (such as
#      `nixstorage.scrub`) intentionally spans multiple windows for large pools,
#      so judging health solely by a recent completion stamp produces chronic
#      false alarms during healthy multi-window passes.
#   3. Completed cycle age: when no pass is in flight, the last completed scrub
#      pass must be younger than `cycleMaxDays`, catching a scrubber that has
#      stopped cycling altogether.
#
# SCOPE: NixOS-only (systemd oneshot service + timer). The evaluator script
# itself (e.g. `contrib/scrub/zpool-scrub-health.sh` from a `czfs` release) and
# all heartbeat endpoint coordinates are passed in explicitly as options so this
# module has no coupling to any monitoring module or host-specific layout.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixstorage.zpoolScrubHealth;
  inherit (lib)
    mkEnableOption
    mkIf
    mkOption
    types
    ;
in
{
  options.nixstorage.zpoolScrubHealth = {
    enable = mkEnableOption "zpool scrub cycle health evaluator";

    script = mkOption {
      type = types.path;
      description = "Path to the zpool-scrub-health.sh evaluator script (e.g., from a czfs release package).";
    };

    pools = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "ZFS pools to evaluate. Each pool is judged independently; overall status is the logical AND of all.";
    };

    passMaxDays = mkOption {
      type = types.int;
      default = 35;
      description = "Maximum age in days for an in-flight scrub pass before it is considered stalled.";
    };

    cycleMaxDays = mkOption {
      type = types.int;
      default = 60;
      description = "Maximum age in days since the last completed scrub pass before cycling is considered stopped.";
    };

    pushUrl = mkOption {
      type = types.str;
      description = "Heartbeat push base URL.";
    };

    pushUrlSuffix = mkOption {
      type = types.str;
      default = "";
      description = "Optional suffix appended to the heartbeat push URL.";
    };

    group = mkOption {
      type = types.str;
      description = "Heartbeat group name.";
    };

    tokenFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "Path to the file containing the heartbeat authentication token.";
    };

    after = mkOption {
      type = types.listOf types.str;
      default = [ "network-online.target" ];
      description = "Systemd units that zpool-scrub-health.service should start after.";
    };

    onCalendar = mkOption {
      type = types.str;
      default = "*-*-* 00/6:20:00";
      description = "systemd.time OnCalendar schedule for evaluating zpool scrub cycle health.";
    };

    randomizedDelaySec = mkOption {
      type = types.str;
      default = "5min";
      description = "RandomizedDelaySec jitter applied to the evaluator timer.";
    };

    zfsPackage = mkOption {
      type = types.package;
      default = pkgs.zfs;
      description = "ZFS userland package providing the zpool command.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.tokenFile != null;
        message = "nixstorage.zpoolScrubHealth.tokenFile must be set when enabled.";
      }
      {
        assertion = cfg.pools != [ ];
        message = "nixstorage.zpoolScrubHealth.pools must be non-empty when enabled.";
      }
      {
        assertion = cfg.passMaxDays > 0;
        message = "nixstorage.zpoolScrubHealth.passMaxDays must be positive.";
      }
      {
        assertion = cfg.cycleMaxDays > 0;
        message = "nixstorage.zpoolScrubHealth.cycleMaxDays must be positive.";
      }
    ];

    systemd.services.zpool-scrub-health = {
      description = "Evaluate zpool scrub cycle health and publish status";
      after = cfg.after;
      wants = [ "network-online.target" ];
      path = [ pkgs.bash ];
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "5min";
      };
      environment = {
        TOKENFILE = toString cfg.tokenFile;
        PUSHURL = cfg.pushUrl;
        PUSHSUFFIX = cfg.pushUrlSuffix;
        GROUP = cfg.group;
        PASS_MAX_DAYS = toString cfg.passMaxDays;
        CYCLE_MAX_DAYS = toString cfg.cycleMaxDays;
      };
      script = ''
        export PATH=${
          lib.makeBinPath [
            cfg.zfsPackage
            pkgs.coreutils
            pkgs.jq
            pkgs.curl
          ]
        }:$PATH
        exec bash ${cfg.script} ${lib.escapeShellArgs cfg.pools}
      '';
    };

    systemd.timers.zpool-scrub-health = {
      description = "Evaluate zpool scrub cycle health";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.onCalendar;
        Persistent = true;
        RandomizedDelaySec = cfg.randomizedDelaySec;
      };
    };
  };
}
