# Auxiliary Face Detectors

This directory contains auxiliary face-detection resources kept **strictly separate** from the protected classification models in `assets/models/`.

## `lbpcascade_animeface.xml`

- **Source:** https://github.com/nagadomi/lbpcascade_animeface
- **Author:** nagadomi (`nagadomi@nurs.or.jp`, 2011)
- **License:** MIT License (embedded in the XML header)
- **Purpose:** Separate stylized/anime/manga/cartoon face-region detection pathway (`lib/services/stylized_face_detector.dart`). It is used solely to locate illustrated facial regions so they are not silently rejected as "no face detected" and are not misrouted into the human-face REAL/A.I. classifier without validation.
