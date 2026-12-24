# SPDX-License-Identifier: MIT OR Apache-2.0
{
  layoutWithDisksBuildFails,
  check,
  validImages,
  ...
}:
# Control for check-verify-fromDisk-unresolved: the same helper accepts a valid configuration, so that
# refusal does not pass on a typo.
(check "verify/fromDisk-resolved-builds"
  (
    !(layoutWithDisksBuildFails {
      nixstorage.layout.images = validImages;
      nixstorage.disks.pool0.device = "/dev/disk/by-id/example-pool0";
      nixstorage.layout.verify.targets.fixture = {
        fromDisk = "pool0";
        image = "fixture";
      };
    })
  )
  "expected fromDisk naming a declared nixstorage.disks entry to build, but it failed"
)
