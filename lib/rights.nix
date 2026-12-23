# SPDX-License-Identifier: MIT OR Apache-2.0
# lib/rights.nix -- pure projections from an identity table and a caller's placement rows to the
# ownership a path gets and the uids an office view maps. No paths, names or modes of its own:
# every one of them is the caller's.
#
# `identities` is shaped like `nixiam.posix.identities`: each has `uid`, `gid` (null: the user
# private group, gid = uid) and `reconcile`.
{ lib }:
rec {
  resolvedGid = identity: if identity.gid == null then identity.uid else identity.gid;

  # "uid:gid:mode"
  spec =
    user: group: mode:
    "${toString user.uid}:${toString (resolvedGid group)}:${mode}";

  # One `path = "uid:gid:mode"` per path of every row that is reconciled. A row names its
  # `identity` and may set `mode`, `paths` and `reconcile = false`; an identity with
  # `reconcile = false` is left alone too.
  owners =
    {
      identities,
      rows,
      defaultPaths,
      defaultMode,
    }:
    let
      identity = name: identities.${rows.${name}.identity};
      reconciled = name: (rows.${name}.reconcile or true) && (identity name).reconcile;
    in
    lib.listToAttrs (
      lib.concatMap (
        name:
        map (
          path:
          lib.nameValuePair path (spec (identity name) (identity name) (rows.${name}.mode or defaultMode))
        ) (rows.${name}.paths or (defaultPaths name))
      ) (lib.filter reconciled (lib.attrNames rows))
    );

  # The rows of `nixstorage.officeViews` for views that show `disk`'s data as `viewIdentity`, each
  # at `targetDir/<name>`.
  officeViews =
    {
      identities,
      disk,
      specs,
      targetDir,
    }:
    lib.mapAttrs (
      name: view:
      let
        shown = identities.${view.viewIdentity};
      in
      view
      // {
        target = "${targetDir}/${name}";
        diskUid = disk.uid;
        diskGid = resolvedGid disk;
        viewUid = shown.uid;
        viewGid = resolvedGid shown;
      }
    ) specs;

  # The row names whose `field` names no identity.
  missingIdentities =
    identities: field: rows:
    lib.filter (name: !(identities ? ${rows.${name}.${field}})) (lib.attrNames rows);

  # Every view's source lies below `sourcePrefix` and no two views share a target.
  officeViewsSound =
    sourcePrefix: views:
    let
      all = lib.attrValues views;
    in
    lib.all (view: lib.hasPrefix sourcePrefix view.source) all
    && lib.length (lib.unique (map (view: view.target) all)) == lib.length all;
}
