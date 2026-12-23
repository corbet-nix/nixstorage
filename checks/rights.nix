# SPDX-License-Identifier: MIT OR Apache-2.0
# lib/rights.nix over fixture identities.
{ lib, check }:
let
  rights = import ../lib/rights.nix { inherit lib; };
  identities = {
    upg = {
      uid = 1000;
      gid = null;
      reconcile = true;
    };
    split = {
      uid = 105;
      gid = 107;
      reconcile = true;
    };
    frozen = {
      uid = 999;
      gid = null;
      reconcile = false;
    };
  };
  owners = rights.owners {
    inherit identities;
    defaultPaths = name: [ "tank/data/${name}" ];
    defaultMode = "2775";
    rows = {
      a.identity = "upg";
      b = {
        identity = "split";
        mode = "0750";
        paths = [
          "tank/b1"
          "tank/b2"
        ];
      };
      c.identity = "frozen";
      d = {
        identity = "upg";
        reconcile = false;
      };
    };
  };
  views = rights.officeViews {
    inherit identities;
    disk = identities.upg;
    targetDir = "/run/views";
    specs.v = {
      viewIdentity = "split";
      source = "/tank/office/v";
    };
  };
in
[
  (check "rights/owners" (
    owners == {
      "tank/data/a" = "1000:1000:2775";
      "tank/b1" = "105:107:0750";
      "tank/b2" = "105:107:0750";
    }
  ) (builtins.toJSON owners))
  (check "rights/office-views" (
    views == {
      v = {
        viewIdentity = "split";
        source = "/tank/office/v";
        target = "/run/views/v";
        diskUid = 1000;
        diskGid = 1000;
        viewUid = 105;
        viewGid = 107;
      };
    }
  ) (builtins.toJSON views))
  (check "rights/missing-identity" (
    rights.missingIdentities identities "identity" {
      x.identity = "nobody-here";
      y.identity = "upg";
    } == [ "x" ]
  ) "expected only x")
  (check "rights/office-views-sound" (
    rights.officeViewsSound "/tank/office/" views && !(rights.officeViewsSound "/other/" views)
  ) "prefix rule")
]
