# CineFlow Universal Offline Sharing Platform — Testing Plan

## 1. Automated Engine Tests (`test/transfer_engine_test.dart`)
Run via `flutter test`:
- [ ] **Safe Filename Sanitization:** Strips `../`, `\`, `:`, null bytes, and Windows reserved names.
- [ ] **PIN Authentication Rejection:** Wrong PIN returns `PAIR_DENY` and blocks transfer.
- [ ] **Unauthorized Offer Rejection:** `FILE_OFFER` without valid session token fails cleanly.
- [ ] **Loopback Streaming + SHA-256 Verification:** Sends binary payload over real `127.0.0.1` TCP socket, verifies byte-for-byte match and SHA-256 equality.
- [ ] **Chunked Resume Recovery:** Pre-creates partial `.cfpart` file with first N bytes; engine negotiates `offset = N`, resumes remaining bytes, and passes SHA-256 verification.
- [ ] **Duplicate File Handling:** Sending the same file twice creates `<name> (1).<ext>` without overwriting existing data.
- [ ] **Tamper / Corruption Detection:** Mismatched SHA-256 deletes/rejects unverified output and reports error.
- [ ] **Cancel Support:** Cancelling mid-flight cleanly closes socket and marks status `cancelled`.
- [ ] **QR Payload Round-Trip:** Encodes and parses `CFTP/1.0` QR JSON accurately.

## 2. Static Analysis & Build Checks
- [ ] `flutter pub get`
- [ ] `flutter analyze` (zero errors)
- [ ] `flutter test` (all pass)
- [ ] Python `py_compile` + loopback test on `c:\test\CineFlow60\cftp_engine.py`

## 3. Physical Device & Cross-Platform Tests (Requires Real Hardware)
- [ ] Android → Android (same Wi-Fi & Hotspot, airplane/no-internet mode)
- [ ] Android → Windows (`CineFlow60`)
- [ ] Windows → Android (`CineFlow60`)
- [ ] Windows → Windows
- [ ] Share This App (install on fresh phone with zero internet)
- [ ] Share Installed Apps (regular APK + split APK handling)
- [ ] Large File Tests: `100 MB`, `500 MB`, `1 GB`, `4 GB`, `10 GB` (verify speed MB/s, constant RAM, and final SHA-256)
