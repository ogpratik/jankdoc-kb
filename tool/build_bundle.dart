/// Build a KB bundle artifact from the YAML entries in this repo.
///
/// Reads `entries/**/*.yaml`, filters by channel, serializes to canonical
/// JSON, computes a SHA-256 checksum over the canonical form, then writes
/// a gzipped JSON file under `dist/`.
///
/// The output bundle has an EMPTY EmbeddingManifest. Run `embed_bundle.dart`
/// next to fill in the vectors from a local Ollama instance.
///
/// Usage:
///   dart run tool/build_bundle.dart --version 1.0.0 --channel stable
///   dart run tool/build_bundle.dart --version 1.1.0-candidate.2 --channel candidate
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:crypto/crypto.dart';
import 'package:jankdoc_core/jankdoc_core.dart';
import 'package:yaml/yaml.dart';

Future<void> main(List<String> args) async {
  final parser = ArgParser()
    ..addOption('version',
        help: 'Bundle semver. Required. e.g. "1.0.0" or "1.1.0-candidate.2".')
    ..addOption('channel',
        defaultsTo: 'stable',
        allowed: ['stable', 'candidate', 'experimental'],
        help: 'Target channel. Determines which entries are included.')
    ..addOption('entries',
        defaultsTo: 'entries',
        help: 'Root directory containing entries/<category>/<id>.yaml.')
    ..addOption('out',
        defaultsTo: 'dist',
        help: 'Output directory for the bundle file.')
    ..addOption('flutter-range',
        defaultsTo: '>=3.0.0',
        help: 'pub_semver constraint for Flutter versions this bundle targets.')
    ..addOption('dart-sdk-constraint',
        defaultsTo: '>=3.6.0 <4.0.0',
        help: 'Minimum Dart SDK this bundle is compatible with.')
    ..addFlag('help', abbr: 'h', negatable: false);

  final opts = parser.parse(args);
  if (opts['help'] as bool) {
    stdout.writeln('Build a jankdoc-kb bundle artifact.\n');
    stdout.writeln(parser.usage);
    return;
  }

  final versionStr = opts['version'] as String?;
  if (versionStr == null) {
    stderr.writeln('[build] --version is required');
    exit(2);
  }

  final KbVersion version;
  try {
    version = KbVersion.parse(versionStr);
  } catch (e) {
    stderr.writeln('[build] invalid --version "$versionStr": $e');
    exit(2);
  }

  final targetChannel =
      KbChannel.values.byName(opts['channel'] as String);
  final entriesDir = Directory(opts['entries'] as String).absolute;
  final outDir = Directory(opts['out'] as String).absolute;
  final flutterRange = opts['flutter-range'] as String;
  final dartSdk = opts['dart-sdk-constraint'] as String;

  if (!entriesDir.existsSync()) {
    stderr.writeln('[build] entries dir not found: ${entriesDir.path}');
    exit(2);
  }
  outDir.createSync(recursive: true);

  // ── Load all YAML entries ─────────────────────────────────────────────────
  final yamlFiles = entriesDir
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.yaml'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));

  if (yamlFiles.isEmpty) {
    stderr.writeln('[build] no entries found under ${entriesDir.path}');
    exit(2);
  }

  final all = <KbEntry>[];
  for (final file in yamlFiles) {
    final raw = file.readAsStringSync();
    final node = loadYaml(raw);
    if (node is! Map) {
      stderr.writeln('[build] ${file.path}: not a YAML mapping');
      exit(1);
    }
    final json = _toPlainMap(node) as Map<String, dynamic>;
    try {
      all.add(KbEntry.fromJson(json));
    } catch (e) {
      stderr.writeln('[build] ${file.path}: KbEntry.fromJson failed: $e');
      exit(1);
    }
  }

  // ── Channel inclusion ─────────────────────────────────────────────────────
  // ADR-0013: higher channels are supersets of lower channels.
  //   stable bundle  → entries with channel = stable
  //   candidate      → stable ∪ candidate
  //   experimental   → stable ∪ candidate ∪ experimental
  final included = all
      .where((e) => targetChannel.includes(e.channel) && !e.deprecated)
      .toList()
    ..sort((a, b) => a.id.compareTo(b.id));

  stdout.writeln('[build] loaded ${all.length} entries, '
      'included ${included.length} for channel "$targetChannel"');

  // ── Build bundle ──────────────────────────────────────────────────────────
  // Embeddings are empty here. embed_bundle.dart fills them in afterwards.
  final bundle = KbBundle(
    version: version,
    publishedAt: DateTime.now().toUtc(),
    flutterVersionRange: flutterRange,
    dartSdkConstraint: dartSdk,
    entries: included,
    embeddings: const EmbeddingManifest(
      modelId: '',
      dimensions: 0,
      vectors: <String, List<double>>{},
    ),
    checksum: '', // placeholder; computed below
  );

  // ── Compute checksum over canonical JSON ──────────────────────────────────
  // The checksum field is zeroed for canonicalisation, keys sorted alphabetically.
  final rawJson = bundle.toJson();
  final canonical = _canonicalJson(rawJson);
  final checksum = sha256.convert(utf8.encode(canonical)).toString();

  // Re-emit with the computed checksum.
  rawJson['checksum'] = checksum;
  final finalJson = jsonEncode(rawJson);

  // ── Gzip + write ──────────────────────────────────────────────────────────
  final gzipBytes = Uint8List.fromList(
    gzip.encode(utf8.encode(finalJson)),
  );

  final outPath = '${outDir.path}/jankdoc-kb-$version.jankdoc-kb';
  File(outPath).writeAsBytesSync(gzipBytes);

  stdout
    ..writeln('[build] wrote $outPath')
    ..writeln('[build] entries:   ${included.length}')
    ..writeln('[build] checksum:  $checksum')
    ..writeln('[build] size:      ${_humanSize(gzipBytes.length)}')
    ..writeln('[build] next step: dart run tool/embed_bundle.dart '
        '--bundle $outPath');
}

// ─── Helpers ──────────────────────────────────────────────────────────────────

dynamic _toPlainMap(dynamic node) {
  if (node is YamlMap) {
    return <String, dynamic>{
      for (final entry in node.entries)
        entry.key.toString(): _toPlainMap(entry.value),
    };
  }
  if (node is YamlList) {
    return node.map(_toPlainMap).toList();
  }
  return node;
}

/// Canonical JSON: zero the `checksum` key, sort all map keys alphabetically.
/// Matches the verifier in `FilesystemKbBundleLoader._verifyChecksum`.
String _canonicalJson(Map<String, dynamic> json) {
  final mutable = Map<String, dynamic>.from(json);
  mutable['checksum'] = '';
  return jsonEncode(_sortKeys(mutable));
}

dynamic _sortKeys(dynamic value) {
  if (value is Map) {
    final sorted = <String, dynamic>{};
    final keys = value.keys.map((k) => k.toString()).toList()..sort();
    for (final k in keys) {
      sorted[k] = _sortKeys(value[k]);
    }
    return sorted;
  }
  if (value is List) {
    return value.map(_sortKeys).toList();
  }
  return value;
}

String _humanSize(int bytes) {
  if (bytes < 1024) return '${bytes}B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)}KB';
  return '${(bytes / 1024 / 1024).toStringAsFixed(2)}MB';
}
