# Textream Personal for iPhone

The fork targets solo tripod recording on iPhone 17 Pro Max. Open or create a script, choose **Record**, and put the phone in landscape before starting. Textream starts with the front camera. Use the existing camera switch if you need the rear camera.

## Recording settings

- **Standard SDR** uses an AVFoundation capture format that can deliver 3840 × 2160 at 25 fps with a fixed 1/50-second shutter. Textream sets sRGB, turns off HDR and movie stabilization, uses continuous autofocus where available, and locks automatic white balance before each take. Recording is blocked with an explanation if the settings cannot be applied.
- **ISO** starts at 100, within the current format’s range. The app remembers your last choice and clamps it for the current camera. Adjust it while framing the shot. The shutter stays fixed.
- **Apple Log 2** appears as an unavailable option. Textream checks the selected camera’s movie formats at runtime and reports whether it advertises a matching Log 2 format. Even when it does, the option stays disabled until the movie output can be verified to preserve Apple Log 2 colour metadata and encode at 10 bits. Selecting a 10-bit encoder profile alone would leave the capture bit depth and tagging unverified.
- Plug in the Hollyland receiver before opening Record. **Automatic** microphone selection prefers Hollyland/LARK by name, then USB, then another external input. A microphone explicitly chosen in Textream’s settings takes priority. Textream requests 48 kHz from the audio session and shows the current input. The route and movie output determine the actual file sample rate. If the receiver disconnects mid-take, the app warns you and the system can reroute or interrupt the recording.

## Install from your MacBook

1. Install **Xcode 27.2** or later with the iOS platform support. The upstream iPhone Duo APIs require an SDK of iOS 27.1 or later. The app’s iPhone deployment target is iOS 26.0.
2. If you received the Git bundle, save it and run these commands from the directory containing the bundle.

   ```sh
   git clone --branch personal/iphone-recording ./textream-personal.bundle textream-personal
   open textream-personal/Textream/Textream.xcodeproj
   ```

   If you have the branch in a GitHub fork, clone that fork at `personal/iphone-recording` and open the same project.
3. In Xcode, choose the **TextreamiOS** scheme. Open the **TextreamiOS** target’s **Signing & Capabilities** tab, keep automatic signing on, and select your team or Personal Team. Sign in through **Xcode → Settings → Accounts** if needed. The app uses `net.textream.personal.mentatdgt`. If your team needs a different identifier, use a unique value there and update the test bundle identifier to match its prefix.
4. Connect and unlock the iPhone, trust the Mac if prompted, and select the iPhone as the run destination. Enable **Settings → Privacy & Security → Developer Mode** on the iPhone if Xcode requests it. Run with **⌘R**. Open **Textream Personal** and grant camera, microphone, speech and Photos access as prompted. Personal Team signing may require periodic reinstallation through Xcode.

## Build and test

The branch’s [workflow](../.github/workflows/ios-personal.yml) uses GitHub’s `macos-26-intel` runner with Xcode 26.5. It builds for a generic iOS device without signing and runs the `TextreamiOS` tests on the iPhone 17 simulator. This workflow sets `TEXTREAM_IOS26_SDK` to compile without the iPhone Duo APIs introduced in iOS 27.1. The local Xcode 27.2 commands below use the full SDK. It uploads the test result bundle. The simulator has no physical camera or microphone coverage.

To run the checks on your Mac, from the repository root use the selected Xcode 27.2 installation and a corresponding installed simulator runtime.

```sh
xcodebuild build -project Textream/Textream.xcodeproj -scheme TextreamiOS \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
xcodebuild test -project Textream/Textream.xcodeproj -scheme TextreamiOS \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.2' \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO
```

For GitHub Actions, enable workflows in a writable fork or private mirror before pushing `personal/iphone-recording`. A push to that branch triggers the workflow. The workflow does not require signing secrets.

## Physical-device acceptance

1. Open a script in Record with the Hollyland attached. Confirm the front-camera preview, the active receiver name and the Apple Log 2 explanation. Try Record in portrait, then repeat with the phone on a landscape tripod.
2. Set ISO, close and relaunch the app, and check that the value persists. Record at two ISO settings under steady lighting. Check that exposure changes with ISO and that focus tracks a change in subject distance.
3. Record a short word-tracking take. Confirm script highlighting, video orientation and audio sync. Change lighting during a take and check the white balance stays fixed. Repeat with the other landscape orientation.
4. Export the unmodified original from Photos. In QuickTime Player’s Movie Inspector or with `ffprobe`, check 3840 × 2160, 25 fps, HEVC, SDR and the recorded audio sample rate. Listen for the Hollyland signal. 48 kHz depends on the live route and encoding pipeline.
5. Disconnect the receiver during a disposable take. Check the warning and displayed input, then reconnect and repeat. Confirm Photos saving and gallery playback. For recovery, revoke Photos add access after starting a disposable take if iOS allows it, then restore access and try **Retry Save** with the pending clip.
