# Third-Party Open Source Licenses & Notices

This project (`ScrcpyKit-120Hz`) is licensed under the **MIT License** (see `LICENSE`) and strictly respects the licensing boundaries of all upstream and reference components.

## 1. Upstream Base Project
- **Name:** `scrcpy-ios-client` (`ScrcpyKit`)
- **Repository:** https://github.com/TheCodeboy12/scrcpy-ios-client
- **Pinned Commit:** `31a1fa9d3892a0675fdc031838bc4bc9671a9a1f`
- **License:** MIT License (declared in upstream `README.md`; formal `LICENSE` file added in this derivative repository).

## 2. Bundled Android Server Binary (`scrcpy-server.jar`)
- **Name:** `scrcpy` server by Genymobile / Romain Vimont
- **Repository:** https://github.com/Genymobile/scrcpy
- **Bundled Baseline Asset:** `Sources/ScrcpyKit/Resources/scrcpy-server.jar` and `Sources/ScrcpyApp/Resources/scrcpy-server.jar`
  - Version: `4.1` (Git revision `fa57d7c6b47139797a8e103f87719740718887d4`)
  - SHA-256: `deacb991ed2509715160ffdc7907e47b4160eb30d1566217e9047fd5b8850cae`
- **Verified Upstream Upgrade Target:** `03_scrcpy_Official` v`5.2` (Commit `ac19d5fc07d4fa6c14afd90c9f882952f7a5b59b`, prebuilt SHA-256 `24c077cb675b72adfa759e9d46a561585201a999fba172e196de85c71aae7e56`)
- **License:** **Apache License, Version 2.0** (Copyright (C) 2018 Genymobile; Copyright (C) 2018-2026 Romain Vimont).
  Full Apache-2.0 text is preserved verbatim in `originals_extracted/03_scrcpy_Official/LICENSE` and `LICENSES/Apache-2.0-scrcpy.txt`.

## 3. Optional Native Cryptographic Module (Only Linked When `ENABLE_BORINGSSL=1`)
- **Name:** Google BoringSSL (for standalone on-device Android 11–17 TLS 1.3 `STLS`, RFC 5705 `SSL_export_keying_material`, and `SPAKE2` pairing)
- **Pinned Commit:** `9cffd74fdb65c69506a0ce1b19420a67ad0cb19e` (matching archived manifest)
- **License:** OpenSSL / SSLeay / ISC / BSD permissive licenses. Not bundled as a binary in the default zero-dependency source tree; built cleanly from source on macOS via `scripts/build_boringssl_xcframework.sh`.

## 4. Strict GPL Isolation Statement
- **Moonlight iOS** (`moonlight-stream/moonlight-ios`, commit `e4ba712ac79d5821d16c907625ce9e8f5fd89bcc`, **GPL-3.0**) was studied strictly at the architectural and public Apple SDK documentation level (`CADisableMinimumFrameDurationOnPhone`, `UIScreen.maximumFramesPerSecond`, `CADisplayLink.preferredFrameRateRange`).
- **Zero lines of GPL-3.0 source code** from Moonlight iOS or its submodules were copied, translated, or incorporated into `ScrcpyKit-120Hz`.
