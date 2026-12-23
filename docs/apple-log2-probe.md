# Apple Log 2 on iPhone 17 Pro Max

Apple lists Log 2 for the front and rear camera systems on the iPhone 17 Pro Max, and Final Cut Camera supports Log 2 in HEVC. The result below is specific to Textream's `AVCaptureMovieFileOutput` configuration. [iPhone camera specifications](https://www.apple.com/iphone-17-pro/specs/) · [Final Cut Camera announcement](https://images.apple.com/newsroom/2025/09/apple-announces-final-cut-camera-2-0/)

## Physical iPhone result

On December 23, 2026, the two probes built and ran on an **iPhone 17 Pro Max with iOS 27.3**. For the chosen 4K Apple Log 2 formats and requested 25 fps and 1/50 s, the video connection was active on both cameras. The movie output reported these codecs on each camera:

| FourCC | Codec |
| --- | --- |
| `apch` | Apple ProRes 422 HQ |
| `apcn` | Apple ProRes 422 |
| `apcs` | Apple ProRes 422 LT |
| `apco` | Apple ProRes 422 Proxy |

With no HEVC codec advertised, both probes stopped before capture. No Log 2 clip was written, and the test did not establish the file's bit depth, colour metadata, or timing. The in-app Apple Log 2 option stays disabled for the HEVC MVP. A separate writer using native camera buffers is a candidate for testing 10-bit HEVC Log 2.

## Run the separate HEVC writer lab

**Textream Log 2 Lab** uses the separate bundle ID `net.textream.personal.mentatdgt.log2lab` so it can be installed alongside the verified Textream Personal app and use its own settings.

On your Mac, open a separate checkout:

```sh
git clone --branch personal/apple-log2-lab https://github.com/mentatdgt/textream-dgt.git "$HOME/textream-log2-lab"
open -a Xcode "$HOME/textream-log2-lab/Textream/Textream.xcodeproj"
```

1. Use Xcode 27.2 or later. If signing is required, choose your **Personal Team** in **Signing & Capabilities** for both **TextreamiOS** and **TextreamiOSTests** in the lab checkout.
2. Select **Apple Log 2 Probe** and your connected iPhone at the top of Xcode. Unlock the iPhone, hold it sideways, and press **⌘U**. Allow the lab's camera access if prompted.
3. In Xcode’s Report navigator (**⌘9**), open the latest test results. The front and rear tests run in sequence. Send the result or the **Apple Log 2 evidence** text. The silent two-second `.mov` attachments are optional and stay in the Xcode report.

The lab uses `AVCaptureVideoDataOutput` to receive native-resolution 10-bit YCbCr buffers. It checks the Apple Log 2 attachment on each frame and sends the original samples to `AVAssetWriter` with HEVC Main 10. The saved file is checked for landscape 4K, 25 fps, the Apple Log 2 identifier, and 10 bits for both luma and chroma. Audio, speech-following, and Photos integration remain to be exercised on this recording path after the video test passes.

The first writer run on the iPhone 17 Pro Max wrote a rear-camera clip that passed the Log 2, 10-bit HEVC and landscape checks, with 21.57 fps reported. The front camera supplied native portrait-shaped 4K Log 2 frames, and the initial orientation check rejected them. The updated probe rotates those frames through the file's track transform and starts its 50-frame measurement after setting up the encoder. The timing check keeps the camera's original timestamps and reports capture drops and encoder backpressure if the clip misses 25 fps.

Both updated hardware probes passed on iPhone 17 Pro Max with iOS 27.3. Each verified native 10-bit Log 2 frames, the fixed 1/50 s shutter, and a landscape 4K HEVC file with the Apple Log 2 tag, 10-bit luma and chroma, and 25 fps.

To record in the Lab app, choose **TextreamiOS** and your iPhone in Xcode, then press **⌘R**. In **Record → Open Camera**, switch **Standard SDR** to **Apple Log 2**, wait for the preview, and record a short script with your microphone attached. In Photos, play the clip and confirm that the image is upright and the sound is in sync. Inspect the original for 4K, 25 fps, 10-bit HEVC, Apple Log 2, and the actual audio sample rate. Confirm speech-following during the take and that the mode is still selected after reopening the app. A saved Apple Log 2 file passes colour and bit-depth verification before entering the existing Photos save and retry flow. The two video-only probes have passed. Recording with the in-app Record button and the Hollyland receiver still needs a device test.

## Read the result

- A missing matching format means the selected camera does not expose a 3840 × 2160 Apple Log 2 video-data format with 25 fps and 1/50 s in its declared ranges. The front and rear results are independent.
- A passing result requires actual 10-bit camera buffers carrying the Log 2 attachment and a fixed shutter on the device, and a written HEVC track that plays at 3840 × 2160 landscape at nominal 25 fps. The test accounts for the orientation tag on front-camera files. Its HEVC decoder configuration must report 10 bits for both luma and chroma. Core Media must report the exact Apple Log 2 log transfer identifier in each video sample description. Neither the camera setting nor the requested Main 10 encoder profile establishes the file result on its own. [Core Media Log Transfer Function](https://developer.apple.com/documentation/coremedia/kcmformatdescriptionextension_logtransferfunction) · [Apple Log 2 identifier](https://developer.apple.com/documentation/coremedia/kcmformatdescriptionlogtransferfunction_applelog2)
- If a file is attached, use `ffprobe` if available to verify the encoded stream independently. Expect `hevc`, landscape 4K after rotation, about 25 fps, and a decoded 10-bit pixel format such as `yuv420p10le`. Generic FFmpeg colour fields may not expose Apple’s Log Transfer Function identifier. Use the test’s Core Media report for that tag. An 8-bit result, a first-generation Apple Log tag or an absent tag leaves the path unverified.

```sh
ffprobe -v error -select_streams v:0 \
  -show_entries stream=codec_name,profile,pix_fmt,width,height,r_frame_rate,avg_frame_rate,color_primaries,color_transfer,color_space \
  -of json 'Textream Log 2 probe - front.mov'
```

## If the movie output drops Log 2

If the camera exposes a usable format, compare against a short 4K/25 HEVC Log 2 reference from Final Cut Camera on the same lens, if that app offers the combination. Compare unmodified originals. Apple’s Log 2 definition uses Apple Gamut and the Log 2 curve. Its Core Video guidance keeps standard primaries and standard transfer-function attachments undefined or absent, uses the BT.2020 YCbCr matrix, and carries the Log 2 identifier separately. A generic BT.2020, PQ, or HLG tag would identify a different colour space. [AVFoundation Apple Log 2 colour space](https://developer.apple.com/documentation/avfoundation/avcapturecolorspace/applelog2) · [Core Video Log 2 attachment](https://developer.apple.com/documentation/corevideo/kcvimagebufferlogtransferfunction_applelog2)

The lab uses the native format description as the writer hint and requests the explicit Log 2 compression property with the iOS 27 SDK. A passing video-only probe is the point at which to integrate the writer with Textream’s existing microphone, timing, Photos, and recovery paths. [AVCaptureVideoDataOutput](https://developer.apple.com/documentation/avfoundation/avcapturevideodataoutput) · [AVAssetWriterInput](https://developer.apple.com/documentation/avfoundation/avassetwriterinput)
