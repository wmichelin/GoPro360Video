# MAX Reframe FxPlug
#
# Full Xcode + FxPlug SDK is required to build and install this plugin.
# This folder contains a complete source scaffold that links ReframeCore.
#
# When Xcode is installed:
#   1. Open Apps/ReframePlugin/MAXReframe.xcodeproj (or create from FxPlug Filter template)
#   2. Add the repo root as a local Swift package dependency
#   3. Build & run Scripts/install_plugin.sh
#
# Parameters (keyframable): pan, tilt, roll, fov, projection, horizonLock
# On-screen control: drag to pan/tilt (implemented in MAXReframeFilter.mm)

See Sources/MAXReframeFilter.h and Sources/MAXReframeFilter.mm for the FxPlug shell.
The Metal reframe math lives entirely in ReframeCore (do not reimplement here).
