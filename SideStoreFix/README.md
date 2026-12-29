# Strata 4.0 with SideStore sign-in fixes

Unofficial: not made or supported by the Strata, SideStore, LiveContainer or BariStore teams.
It has not been compiled or tested on a Mac or iPhone yet.

## Build (macOS)

You need Xcode 27.2 (with the iOS platform), Homebrew, about 20 GB free, and an internet connection.
Keep this folder in a path without spaces. In Terminal, from the Strata folder:

    bash Scripts/build-ipa.sh --check
    bash Scripts/build-ipa.sh --test

The IPA appears in `dist/`. Or double-click `Build IPA.command`.
Install it as an update over your existing Strata and choose Keep All Extensions. Back up first.

## What changed

- SideStore is built from source at commit 6c257acf with `patches/` applied
  (503, -29004, -20970 and server failover fixes). The published Strata 4.0 bundles an older SideStore (ee3cc16a).
- `Vendor/StosSign` (Strata's memory-capability sign-in): accepted device string and the app-name headers.
  The automatic retry/failover for -29004 was not ported here.
- From newer LiveContainer: SideStore is stopped 5s after a refresh (#1821), it opens outside
  multitasking, and the version overlay shows the device model.
- `LiveContainer/Info.plist`: added the background refresh ID that the published app has.
- `.github/build_github.sh`: accepts a locally built SideStore through `SIDESTORE_IPA`.
  The GitHub workflow does not set it, so it still bundles the unpatched nightly.
- `JITHelper.appex`: copied unchanged from StrataJIT.ipa (Strata 2.0, revision 25) and used in place of the
  compiled one.
- Built-in JIT now follows StrataJIT: the game runs in Strata's own process and JITHelper attaches to it.
  This was rebuilt from StrataJIT's compiled code, not its original source. It covers the `StrataHostJITEnabled`
  switch (on by default, in JIT setup), the relaunch request, the 180s wait and the status file.
  Turning the switch off uses the LiveProcess route. It replaces 4.0's per-app HostJIT experiment, whose Runtime Manager
  options are removed.
  Kept from 4.0: the data lock, the VPN "in use" marker, the diagnostics file, and leaving 32-bit apps
  on the other route.
- `entitlements/`: copied from the published Strata 4.0 IPA.

The SideStore patches are from livecontainer-sidestore-fix 1.0.1; retry rules ported from BariStore (MIT).
