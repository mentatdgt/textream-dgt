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

## Run on the phone

1. Open the `personal/apple-log2-probe` branch in Xcode 27.2 or later. Select your signing team in **Signing & Capabilities** for the **TextreamiOS** and **TextreamiOSTests** targets. If Textream Personal has already been installed and granted camera access, the probe can reuse that permission.
2. Select the **Apple Log 2 Probe** scheme and your connected iPhone at the top of Xcode. Unlock the iPhone, hold it sideways, and press **⌘U**. This scheme runs the front and rear tests in sequence and opts in to the short captures. Allow camera access if prompted. The simulator and ordinary test runs skip the capture.
3. In Xcode’s Report navigator, open the test result for each camera. Save the **Apple Log 2 evidence** text and the attached original `.mov` if the capture reached file inspection. A format, configuration, or recording failure may prevent an attachment. Clips are silent, around two seconds long and attached to the test result. They are never sent to Photos.

Run on a physical iPhone even if the GitHub Actions build is green. The device probe is a video-only experiment using the same camera discovery order, format selection, fixed exposure and `AVCaptureMovieFileOutput` API as the app. It prefers a known 10-bit source format, requests HEVC Main 10 where the output accepts compression settings, and reads the written asset. A passing probe establishes this video-only configuration for the tested camera and OS. The full in-app session with microphone, live preview, speech and Photos still needs an original-file check before enabling the mode.

## Read the result

- A missing matching format means this app's current camera selection exposes no 3840 × 2160 Apple Log 2 movie format with 25 fps and 1/50 s in its declared ranges. The front and rear results are independent.
- A passing result requires a 10-bit active camera format, Log 2 and the fixed shutter on the device, and a written HEVC track that plays at 3840 × 2160 landscape at nominal 25 fps. The test accounts for the orientation tag on front-camera files. Its HEVC decoder configuration must report 10 bits for both luma and chroma. Core Media must report the exact Apple Log 2 log transfer identifier in each video sample description. Neither the camera setting nor the requested Main 10 encoder profile establishes the file result on its own. [Core Media Log Transfer Function](https://developer.apple.com/documentation/coremedia/kcmformatdescriptionextension_logtransferfunction) · [Apple Log 2 identifier](https://developer.apple.com/documentation/coremedia/kcmformatdescriptionlogtransferfunction_applelog2)
- If a file is attached, use `ffprobe` if available to verify the encoded stream independently. Expect `hevc`, landscape 4K after rotation, about 25 fps, and a decoded 10-bit pixel format such as `yuv420p10le`. Generic FFmpeg colour fields may not expose Apple’s Log Transfer Function identifier. Use the test’s Core Media report for that tag. An 8-bit result, a first-generation Apple Log tag or an absent tag leaves the path unverified.

```sh
ffprobe -v error -select_streams v:0 \
  -show_entries stream=codec_name,profile,pix_fmt,width,height,r_frame_rate,avg_frame_rate,color_primaries,color_transfer,color_space \
  -of json 'Textream Log 2 probe - front.mov'
```

## If the movie output drops Log 2

If the camera exposes a usable format, compare against a short 4K/25 HEVC Log 2 reference from Final Cut Camera on the same lens, if that app offers the combination. Compare unmodified originals. Apple’s Log 2 definition uses Apple Gamut and the Log 2 curve. Its Core Video guidance keeps standard primaries and standard transfer-function attachments undefined or absent, uses the BT.2020 YCbCr matrix, and carries the Log 2 identifier separately. A generic BT.2020, PQ, or HLG tag would identify a different colour space. [AVFoundation Apple Log 2 colour space](https://developer.apple.com/documentation/avfoundation/avcapturecolorspace/applelog2) · [Core Video Log 2 attachment](https://developer.apple.com/documentation/corevideo/kcvimagebufferlogtransferfunction_applelog2)

If movie output repeatedly loses the native bit depth or tag despite a supported source, the next candidate is a Log 2-specific path with `AVCaptureVideoDataOutput` and `AVAssetWriter`. Inspect the camera’s native 10-bit buffers and Log 2 attachment, then use the source format description as a writer hint and request HEVC Main 10. Verify that the writer preserves the tag and that timestamps stay in sync with audio. An eventual implementation can hand completed files to the existing Photos and recovery path. Confirm a short native file before doing that integration. [AVCaptureVideoDataOutput](https://developer.apple.com/documentation/avfoundation/avcapturevideodataoutput) · [AVAssetWriterInput](https://developer.apple.com/documentation/avfoundation/avassetwriterinput)
