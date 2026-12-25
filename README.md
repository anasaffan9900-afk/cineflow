# CineFlow — Universal Offline Video Player & File Sharing Platform

Contains both:
- **`CineFlowMobile/`** — Flutter Android app (`v1.0.36+37`, `media_kit` MX-style player + `CFTP/1.0` universal offline transfer engine + UDP discovery + `SHARE THIS APP` APK/split-APK sharing).
- **`CineFlow60/`** — Windows Desktop Python app (`PySide6` + `libmpv` + `transfer_server.py` + `cftp_engine.py` with live InShare-style transfer UI).

## Architecture & Docs
- `CineFlowMobile/ARCHITECTURE.md`
- `CineFlowMobile/DEVELOPMENT_STATUS.md`
- `CineFlowMobile/TESTING_PLAN.md`

## Automated Tests
- `cd CineFlowMobile && flutter test test/transfer_engine_test.dart` (7/7 passing)
- `python -m py_compile CineFlow60/cineflow60.py CineFlow60/transfer_server.py CineFlow60/cftp_engine.py`
