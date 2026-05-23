# jankdoc-kb Schema (v1)

Canonical format for KB entries that get compiled into `.jankdoc-kb` bundle artifacts.

## Repo Layout

```
jankdoc-kb/
├── SCHEMA.md                       ← this file
├── entries/                        ← one YAML per KB entry, grouped by category
│   ├── rebuild/
│   │   ├── animated-builder-rebuild-storm.yaml
│   │   ├── setstate-in-build.yaml
│   │   └── ...
│   ├── raster/
│   ├── impeller/
│   ├── async/
│   └── list-grid/
├── rules/                          ← (reserved, see "Rules" section below)
├── tool/                           ← Dart scripts: build, embed, validate, migrate
│   ├── migrate_catalog_to_yaml.dart
│   ├── build_bundle.dart
│   ├── embed_bundle.dart
│   └── validate.dart
├── dist/                           ← built bundles (gitignored except manifest)
└── .github/workflows/
    ├── validate.yml                ← PR gate
    └── publish.yml                 ← tag → release
```

## Entry YAML format

Each file under `entries/<category>/<entry-id>.yaml` represents one `KbEntry`. The YAML field names map 1:1 to the snake_case JSON output of `KbEntry.toJson()` — see `packages/jankdoc_core/lib/src/kb/kb_entry.dart`.

### Example

```yaml
# entries/rebuild/animated-builder-rebuild-storm.yaml
id: animated-builder-rebuild-storm
category: rebuild              # build | rebuild | raster | impeller | async | list | grid | shader | gc | platform
channel: stable                # experimental | candidate | stable | local
severity: high                 # info | low | medium | high | critical

title: AnimatedBuilder rebuild storm

description: |
  AnimatedBuilder is wrapping too high in the widget tree, triggering
  excessive rebuilds on list items every frame. Move AnimatedBuilder
  to wrap only the animated child.

flutter_version_range: ">=3.0.0"
introduced_in: "1.0.0"

detection_signals:
  widget_types:
    - AnimatedBuilder
  stack_patterns: []
  min_ui_thread_ms: 16.0
  min_rebuild_count: 60
  embed_chunks:
    - |
      AnimatedBuilder triggers a rebuild every animation tick. Wrapping
      it high in the tree forces every descendant to rebuild ~60 times
      per second, dominating UI thread time on list items.
    - |
      Fix: move AnimatedBuilder down so it wraps only the widget that
      actually changes per tick. The siblings stay static and are not
      rebuilt.

sources:
  - https://docs.flutter.dev/perf/best-practices
  - https://api.flutter.dev/flutter/widgets/AnimatedBuilder-class.html

fix_guidance: |
  Move AnimatedBuilder to wrap only the animated child widget, not the
  whole list item. Static parts (Text titles, leading icons) should be
  outside the AnimatedBuilder.

expected_improvement:
  min_reduction_percent: 30
  max_reduction_percent: 70
  description: >
    Eliminates per-frame rebuild of non-animated siblings. Typical
    improvement is 4–12ms reduction in UI thread time for a list with
    50+ visible items.

# Optional — deprecation fields (omit when not deprecated)
# deprecated: false
# deprecation_reason: null
# superseded_by: null
```

### Field reference

| Field | Type | Required | Notes |
|-------|------|----------|-------|
| `id` | string | yes | URL-safe slug, unique. Lowercase, hyphenated. |
| `category` | enum | yes | One of: `rebuild`, `layout`, `shaderCompilation`, `overdraw`, `mainThreadJank`, `platformChannel`, `memoryPressure`, `impeller`, `listGrid`, `animation`, `imageLoading`. See `KbCategory` in `jankdoc_core`. |
| `channel` | enum | yes | `experimental` \| `candidate` \| `stable` \| `local`. Beta ships only `stable`. |
| `severity` | enum | yes | `info` \| `low` \| `medium` \| `high` \| `critical`. |
| `title` | string | yes | UI display name, <60 chars. |
| `description` | string | yes | 1–2 paragraphs. Used in detail panel and as primary RAG content. |
| `flutter_version_range` | pub_semver constraint | yes | e.g. `">=3.0.0"`, `">=3.27.0 <4.0.0"`, `"any"`. |
| `introduced_in` | KB semver string | yes | `KbVersion.toString()` format, e.g. `"1.0.0"`, `"1.1.0-candidate.2"`. |
| `detection_signals` | object | yes | See below. |
| `sources` | list of URLs | yes | At least one. Accepted hosts: `docs.flutter.dev`, `api.flutter.dev`, `github.com/flutter/flutter`, peer-reviewed benchmark posts. |
| `fix_guidance` | string | yes | Plain-text fix instruction. Shown in fix panel. |
| `expected_improvement` | object | yes | See below. |
| `deprecated` | bool | no | Default `false`. |
| `deprecation_reason` | string | iff `deprecated: true` | Required when `deprecated`. |
| `superseded_by` | string | no | ID of the replacement entry. |

#### `detection_signals` object

| Field | Type | Notes |
|-------|------|-------|
| `widget_types` | list<string> | Widget class names that appear in rebuilds. Used by rule pre-filter and RAG. |
| `stack_patterns` | list<string> | Dart symbol fragments. Used to score relevance. |
| `min_ui_thread_ms` | double, nullable | UI thread floor below which this entry is irrelevant. |
| `min_raster_thread_ms` | double, nullable | Raster thread floor. |
| `requires_impeller` | bool, nullable | When set, restrict matching to Impeller on/off. |
| `min_rebuild_count` | int, nullable | Per-frame rebuild count floor. |
| `embed_chunks` | list<string> | Text chunks to embed independently. Each becomes one vector in the bundle's `EmbeddingManifest`. |

#### `expected_improvement` object

| Field | Type | Notes |
|-------|------|-------|
| `min_reduction_percent` | double 0–100 | Conservative lower bound. |
| `max_reduction_percent` | double ≥ `min_reduction_percent` | Optimistic upper bound. |
| `description` | string | One-sentence rationale shown to the user. |

## Rules

**Out of scope for KB bundles in v1.0.** Rule logic (`Condition` AST) stays compiled into the `jankdoc` Dart package.

Rationale ([decision log entry 2026-05-22](../jankdoc/LAUNCH_PLAN.md#decision-log)): the `Condition` hierarchy is a sealed Dart type. Serializing it to YAML and reviving it safely requires a hand-written interpreter + extensive validation. A malformed rule in a hot-reloaded bundle could brick the daemon. The user-facing payload (entry text, fix guidance, sources, embeddings) carries ~90% of the value and is safe to hot-reload.

A rule update therefore requires a `jankdoc` pub package bump. The KB bundle ships only `entries` + `embeddings`.

The `rules/` directory in this repo is reserved for a future v2.0 schema. For now it stays empty.

## Bundle Output Format

`tool/build_bundle.dart` emits `dist/jankdoc-kb-<version>.jankdoc-kb`:

1. Walk `entries/**/*.yaml`, parse each into a `KbEntry`.
2. Filter by channel (e.g. when building a `stable` bundle, include `stable`-channel entries only; for `candidate`, include `stable`+`candidate`; for `experimental`, include all).
3. Serialize to canonical JSON (keys sorted alphabetically, `checksum` field zeroed).
4. Compute SHA-256 of canonical JSON, write back into `checksum` field.
5. Gzip the result.
6. Write to `dist/jankdoc-kb-<version>.jankdoc-kb`.

`tool/embed_bundle.dart` post-processes the bundle:

1. Decompress, parse.
2. For each entry, for each `embed_chunks[i]`:
   - Call `POST /api/embeddings` on local Ollama with `nomic-embed-text`.
   - Store the vector under key `"<entry-id>/<chunk-index>"` in `embeddings.vectors`.
3. Set `embeddings.model_id` and `embeddings.dimensions`.
4. Recompute checksum, gzip, overwrite.

Idempotency: `embed_bundle.dart` skips entries that already have vectors for all their chunks under the same model ID.

## Versioning

KB bundle version is a `KbVersion` (semver wrapping `pub_semver.Version`). The pre-release tag denotes channel:

- `1.0.0` — stable
- `1.1.0-candidate.1` — candidate
- `1.1.0-exp.3` — experimental
- `local.*` — never published; for developer testing

Compatibility: a daemon at `jankdoc` package version `M.m.p` is guaranteed to load any bundle whose `dart_sdk_constraint` is satisfied and whose schema major version matches.

## Adding a new entry

1. Create `entries/<category>/<new-id>.yaml` following the schema above.
2. Set `channel: experimental` and `introduced_in: <next-experimental-version>`.
3. Run `dart run tool/validate.dart` — must pass.
4. Open a PR. CI runs `validate.yml` and gates merge.
5. Maintainer cuts an `-exp.N` tag → bundle published.
6. After bake-in period and eval threshold met, promote to `candidate`, then `stable`.

See `../jankdoc/docs/adr/0013-four-promotion-channels.md` for the full promotion process.
