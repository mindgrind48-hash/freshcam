# FreshCam

A clean-room, zero-bloat computational still camera built from scratch for **iPhone 17 Pro Max (iOS 26 / iOS 27)** with **Swift 6** and **Metal**.

## Key Architecture & Engineering Fixes

1. **Genuine 12MP Bayer RAW on All 3 Rear Cameras (`0.5×`, `1×`, `4×`)**
   - Keeps `session.sessionPreset = .photo` on single physical rear lenses (never switches to `.inputPriority` during Photo/HDR/Night Sight) and clamps genuine Bayer RAW to 12MP for 48MP Quad-Bayer compatibility.
2. **Zero Pink / Magenta RAW Output**
   - Walks raw TIFF IFD0 + SubIFD (`0x014A`) tags directly to extract `BlackLevel` (`0xC61A`) and `WhiteLevel` (`0xC61D`), subtracts per-channel black levels before white balance, normalizes `ColorMatrix` rows to exact D50 white, enforces even-CFA parity shifts, and applies Metal highlight color-propagation recovery.
3. **Hybrid Apple Adaptive HDR + GCam HDR+ / HDR+ Enhanced + DSLR Metal Pipeline**
   - Selectable **3 / 6 / 9 / 12 frames** (chained legally across AVFoundation's 4-frame bracket cap).
   - Incremental `r32Float` Bayer RAW Metal accumulator + **RCD directional demosaicing** + noise-variance-gated **Capture Sharpening** + **AgX** scene-referred DSLR tone mapping.
   - Exports a true **Apple / ISO 21496-1 Adaptive HDR Gain Map** (`CIImageRepresentationOption.hdrImage`) alongside the AgX SDR base so highlights shine on XDR displays while shadows stay GCam/DSLR clean.
4. **True 4× (100mm) Portrait Depth + ZEISS Optical Bokeh + Night Portrait**
   - Maps `0.5× / 1× / 2× / 4×` onto `.builtInTripleCamera.virtualDeviceSwitchOverVideoZoomFactors` for real stereo depth + face/skin/hair semantic mattes at 100mm.
   - Supports **Portrait + Night Sight** on both Back and Front cameras by running `.accurate` Vision segmentation directly on the final merged Night Sight image + Metal RGB-guided premultiplied bokeh (**Circular**, **ZEISS Biotar** swirl cat's-eye, **ZEISS Sonnar** creamy).
5. **Back & Front Night Sight (iOS 27 TrueDepth Fix)**
   - Works around iOS 27's `setExposureModeCustom` front-camera bug via confirmed `setExposureTargetBias (+3.0 EV)` + multi-frame `RGBA16Float` stacking + adaptive linear luminance boost + chroma-first denoising.
6. **Non-Destructive Skin/Texture Editor & iOS 27 Styles 3 Export**
   - Built-in Vault & Editor with pore-preserving frequency-separated Skin Smoothing, Micro-Texture, Redness, Glow, Film Grain, Bokeh, and AgX tone sliders.
   - Automatically vendors `StylePortCore` (`nathanatgit/Shalielie` / `HAS_STYLE_PORT_CORE`) in GitHub Actions so exported HEICs unlock native iOS 27 Photos Styles 3 (`Soft Skin`, `Glow`, `Film`, `Grain`) via zero-reencode `PHAssetCreationRequest`.

## Build via GitHub Actions (Linux ARM64 + iDroid Xcode 27.3)

Push this repository to `https://github.com/mindgrind48-hash/freshcam` on branch `main`.
`.github/workflows/ios-build.yml` runs on `ubuntu-24.04-arm` with `owngoal-dev/xcodebuild-linux-action-arm64@v1` (Xcode 27.3) and produces `FreshCam-unsigned-ipa` (`FreshCam.ipa`, Bundle ID `com.mindgrind.freshcam`).
