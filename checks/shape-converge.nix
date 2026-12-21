# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/shape-converge.nix -- the shape convergence script, run for real against a fake `zfs`.
#
# ./default.nix proves what the module RENDERS; this runs the rendered script on the rendered JSON, with a `zfs` that
# only knows a list of dataset names and records every `set` it is asked for. The exact record is compared, so a call
# that should not happen (into a pruned or `class = null` subtree, on an absent dataset, a recordsize pushed down to a
# child) fails as surely as a missing one.
{
  pkgs,
  evalShape,
}:
let
  cfg = evalShape {
    nixstorage.shapeConverge.enable = true;
    nixstorage.shape.classes.media = {
      recordsize = "1M";
      compression = "zstd";
      properties.exec = "off";
    };
    nixstorage.shape.classes.database = {
      recordsize = "16K";
      compression = "lz4";
    };
    nixstorage.shape.datasets = {
      "tank/kept" = {
        class = "database";
        children = "inherit";
      };
      "tank/media" = {
        class = "media";
        children = "reconcile";
      };
      "tank/media/cold" = {
        class = "media";
        prune = true;
      };
      "tank/media/db".class = "database";
      "tank/media/manual".class = null;
      "tank/missing".class = "media";
    };
    nixstorage.reconciler.ownership."/tank/media/carved" = {
      owner = "0";
      group = "0";
      mode = "0750";
      recurse = true;
      reconcile = false;
    };
  };

  model = cfg.environment.etc."nixstorage/shape.json".source;
  script = "${cfg.nixstorage.shapeConverge.package}/bin/nixstorage-shape-converge";

  pool = pkgs.writeText "fake-pool" ''
    tank/kept
    tank/kept/child
    tank/media
    tank/media/carved
    tank/media/cold
    tank/media/cold/old
    tank/media/db
    tank/media/manual
    tank/media/manual/inner
    tank/media/plain
    tank/media/with space
  '';

  fakeZfs = pkgs.writeShellScriptBin "zfs" ''
    last=''${!#}
    case "$1" in
      list)
        case " $* " in
          *" -r "*) grep -E "^$last(/|\$)" ${pool} ;;
          *) grep -qxF "$last" ${pool} ;;
        esac
        ;;
      *)
        echo "$*" >> "$CALLS"
        [ "$*" != "''${FAIL_ON:-}" ]
        ;;
    esac
  '';

  expected = pkgs.writeText "expected-calls" ''
    set recordsize=16K compression=lz4 tank/kept
    set recordsize=1M compression=zstd tank/media
    set exec=off tank/media
    set compression=zstd tank/media/db
    set compression=zstd tank/media/plain
    set compression=zstd tank/media/with space
    set recordsize=16K compression=lz4 tank/media/db
  '';
in
pkgs.runCommand "shape-converge-runtime"
  {
    nativeBuildInputs = [
      pkgs.jq
      fakeZfs
    ];
  }
  ''
    export NIXSTORAGE_SHAPE_CONFIG=${model}

    CALLS=$PWD/calls ${script} 2> log
    diff -u ${expected} calls
    grep -q 'tank/missing declared but absent' log

    # One refused `set` is logged and the run carries on to every later dataset.
    CALLS=$PWD/failing FAIL_ON='set recordsize=1M compression=zstd tank/media' ${script} 2> log
    diff -u ${expected} failing
    grep -q 'FAILED: zfs set recordsize=1M' log

    # Both dry-run switches: the plan is printed, nothing is set.
    CALLS=$PWD/dry ${script} --dry-run 2> log
    grep -q 'PLAN zfs set recordsize=1M' log
    CALLS=$PWD/dry NIXSTORAGE_SHAPE_DRYRUN=1 ${script} 2> log
    grep -q 'PLAN zfs set recordsize=1M' log
    test ! -e dry

    # A missing, empty, malformed or wrong-shaped model is fatal.
    : > empty
    echo '{' > malformed
    echo '{}' > wrong
    for bad in absent empty malformed wrong; do
      status=0
      CALLS=$PWD/bad NIXSTORAGE_SHAPE_CONFIG=$PWD/$bad ${script} 2> log || status=$?
      test "$status" = 1 || { echo "FAIL: model '$bad' exited $status, expected 1" >&2; exit 1; }
    done
    test ! -e bad

    touch $out
  ''
