# JankDoc Knowledge Base

The antipattern catalog behind **JankDoc**, a Flutter DevTools extension that diagnoses jank at the code level, with local analysis and no data leaving your machine.

Each entry describes a performance antipattern, how to spot it and how to fix it. Entries are plain YAML, validated in CI and compiled into a versioned bundle that JankDoc ships with.

**Coverage:** 26 entries across 8 categories: rebuilds, main-thread jank, raster and overdraw, shader compilation, Impeller, image loading, lists and grids, and platform channels.

## Layout
- `entries/<category>/*.yaml`: one antipattern per file (format in [SCHEMA.md](SCHEMA.md))
- `tool/`: Dart scripts to validate, build and embed the bundle
- `.github/workflows/`: `validate.yml` gates every PR; `publish.yml` releases a bundle on tag

## Build
```bash
dart run tool/validate.dart
dart run tool/build_bundle.dart
```
