# Four-finger trackpad probe

The probe and JIKA use the same public IOKit virtual touchpad. The probe moves four contacts left over 1.2 seconds, holds for 1.2 seconds, moves them back, then releases them.

From the repository root, this checks the HID descriptor and report bytes entirely offline.

```sh
xcrun swiftc -D DEBUG -D JIKA_EXPERIMENTAL_TRACKPAD mac/JIKA/MacVirtualTrackpad.swift \
    mac/Tools/TrackpadProbe/Probe.swift -o /tmp/jika-trackpad-probe
/tmp/jika-trackpad-probe --verify
```

## Interactive test

Use a dedicated probe app ID and an Apple Development provisioning profile that grants the virtual HID device capability. The signing script prints the path to the executable. [Apple entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.hid.virtual.device) · [Request a capability](https://developer.apple.com/help/account/capabilities/capability-requests/)

```sh
sh mac/Tools/TrackpadProbe/sign-probe.sh /path/to/Probe.provisionprofile "Apple Development: Your Name (…)"
```

On the test Mac, enable four-finger swiping between full-screen apps, add a second Space, and check that a physical trackpad can move to it. Run the printed executable with `--swipe`. The process checks its signed entitlement before creating a device. Ctrl-C releases the contacts. Observe whether the desktop follows continuously, holds at partial progress and returns. A successful write only confirms that IOKit accepted the HID report. Recognition by macOS as a trackpad for system gestures needs this visual test.

## Experimental JIKA build

Once the **JIKA Debug app ID** also has a matching approved development profile, build into a separate DerivedData directory. From the repository root:

```sh
trackpad_build=$(mktemp -d)
cp mac/Configuration/Mac.entitlements "$trackpad_build/Mac.entitlements"
/usr/libexec/PlistBuddy -c 'Add :com.apple.developer.hid.virtual.device bool true' "$trackpad_build/Mac.entitlements"
xcodebuild -project mac/JIKA.xcodeproj -scheme JIKA -configuration Debug \
    -derivedDataPath "$trackpad_build/DerivedData" \
    CODE_SIGN_ENTITLEMENTS="$trackpad_build/Mac.entitlements" \
    SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) DEBUG JIKA_EXPERIMENTAL_TRACKPAD' build
```

The capability requires both the compile flag and the entitlement on the running process. Ordinary JIKA builds use the normal signing configuration. [IOHIDUserDevice](https://developer.apple.com/documentation/iokit/3334952-iohiduserdevicecreatewithpropert)
