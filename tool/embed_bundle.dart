/// Fill in the EmbeddingManifest of a built KB bundle by calling local Ollama.
///
/// Reads the bundle produced by `build_bundle.dart` (which has an empty
/// EmbeddingManifest), embeds each entry's `detection_signals.embed_chunks`
/// via Ollama's `/api/embeddings`, fills the manifest, recomputes the SHA-256
/// checksum over the canonical JSON, gzips, and overwrites the bundle.
///
/// Idempotent: if the bundle's manifest already has all expected vectors
/// for the same model, the script reports "no work to do" and exits 0.
///
/// Requirements:
///   - Ollama running at OLLAMA_URL (default http://127.0.0.1:11434)
///   - The configured embedding model pulled (default nomic-embed-text)
///
/// Usage:
///   dart run tool/embed_bundle.dart --bundle dist/jankdoc-kb-1.0.0.jankdoc-kb
///   dart run tool/embed_bundle.dart --bundle dist/jankdoc-kb-1.0.0.jankdoc-kb \
///       --ollama-url http://127.0.0.1:11434 --model nomic-embed-text
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:jankdoc_core/jankdoc_core.dart';

Future<void> main(List<String> args) async {
  final parser = ArgParser()
    ..addOption('bundle',
        help: 'Path to the .jankdoc-kb file to embed. Required.')
    ..addOption('ollama-url',
        defaultsTo: 'http://127.0.0.1:11434',
        help: 'Base URL for the local Ollama instance.')
    ..addOption('model',
        defaultsTo: 'nomic-embed-text',
        help: 'Embedding model. Must match the daemon\'s --embed-model flag.')
    ..addFlag('force',
        defaultsTo: false,
        negatable: false,
        help: 'Re-embed even if the manifest already has vectors for the same model.')
    ..addFlag('help', abbr: 'h', negatable: false);

  final opts = parser.parse(args);
  if (opts['help'] as bool) {
    stdout.writeln('Fill in the EmbeddingManifest of a KB bundle via Ollama.\n');
    stdout.writeln(parser.usage);
    return;
  }

  final bundlePath = opts['bundle'] as String?;
  if (bundlePath == null) {
    stderr.writeln('[embed] --bundle is required');
    exit(2);
  }
  final ollamaUrl = opts['ollama-url'] as String;
  final modelId = opts['model'] as String;
  final force = opts['force'] as bool;

  // ── Load bundle ───────────────────────────────────────────────────────────
  final bundleFile = File(bundlePath);
  if (!bundleFile.existsSync()) {
    stderr.writeln('[embed] bundle not found: $bundlePath');
    exit(2);
  }

  final bundle = _readBundle(bundleFile);
  stdout.writeln('[embed] loaded bundle ${bundle.version} '
      '(${bundle.entries.length} entries)');

  // ── Inventory work ────────────────────────────────────────────────────────
  // Build a list of (entryId, chunkIndex, text) tuples to embed.
  final pending = <_ChunkRef>[];
  var totalChunks = 0;
  for (final entry in bundle.activeEntries) {
    final chunks = entry.detectionSignals.embedChunks;
    for (var i = 0; i < chunks.length; i++) {
      totalChunks++;
      final key = '${entry.id}/$i';
      final alreadyHasVector =
          !force &&
              bundle.embeddings.modelId == modelId &&
              bundle.embeddings.vectors.containsKey(key);
      if (!alreadyHasVector) {
        pending.add(_ChunkRef(entry.id, i, chunks[i]));
      }
    }
  }

  if (pending.isEmpty) {
    stdout.writeln('[embed] bundle is already fully embedded with model "$modelId" '
        '(${bundle.embeddings.vectors.length} vectors). Use --force to re-embed.');
    return;
  }

  stdout.writeln('[embed] embedding ${pending.length} of $totalChunks chunks '
      'against $modelId @ $ollamaUrl');

  // ── Ollama health check ──────────────────────────────────────────────────
  final client = http.Client();
  try {
    final tagsResp =
        await client.get(Uri.parse('$ollamaUrl/api/tags')).timeout(
              const Duration(seconds: 3),
            );
    if (tagsResp.statusCode != 200) {
      stderr.writeln('[embed] Ollama /api/tags returned ${tagsResp.statusCode}. '
          'Is Ollama running?');
      exit(1);
    }
  } catch (e) {
    stderr.writeln('[embed] failed to reach Ollama at $ollamaUrl: $e');
    stderr.writeln('[embed] start Ollama (https://ollama.com) then retry.');
    exit(1);
  }

  // ── Embed each chunk ──────────────────────────────────────────────────────
  final vectors = Map<String, List<double>>.from(bundle.embeddings.vectors);
  if (force || bundle.embeddings.modelId != modelId) {
    // Different model means existing vectors are stale; wipe.
    vectors.clear();
  }

  var dimensions = bundle.embeddings.dimensions;
  final sw = Stopwatch()..start();
  for (final ref in pending) {
    final vector = await _embed(client, ollamaUrl, modelId, ref.text);
    if (dimensions == 0) {
      dimensions = vector.length;
    } else if (vector.length != dimensions) {
      stderr.writeln('[embed] dimension mismatch for ${ref.key}: '
          'got ${vector.length}, expected $dimensions');
      exit(1);
    }
    vectors[ref.key] = vector;
    stdout.writeln('[embed] ✓ ${ref.key} (dim=${vector.length})');
  }
  sw.stop();
  stdout.writeln('[embed] embedded ${pending.length} chunks '
      'in ${sw.elapsed.inSeconds}s');

  // ── Rebuild bundle with updated embeddings ────────────────────────────────
  final newBundle = KbBundle(
    version: bundle.version,
    publishedAt: bundle.publishedAt,
    flutterVersionRange: bundle.flutterVersionRange,
    dartSdkConstraint: bundle.dartSdkConstraint,
    entries: bundle.entries,
    embeddings: EmbeddingManifest(
      modelId: modelId,
      dimensions: dimensions,
      vectors: vectors,
    ),
    checksum: '', // recomputed below
  );

  // Recompute canonical checksum.
  final json = newBundle.toJson();
  final canonical = _canonicalJson(json);
  final checksum = sha256.convert(utf8.encode(canonical)).toString();
  json['checksum'] = checksum;

  final finalJson = jsonEncode(json);
  final gzipBytes = Uint8List.fromList(gzip.encode(utf8.encode(finalJson)));
  bundleFile.writeAsBytesSync(gzipBytes);

  client.close();
  stdout
    ..writeln('[embed] wrote $bundlePath')
    ..writeln('[embed] vectors:  ${vectors.length}')
    ..writeln('[embed] checksum: $checksum')
    ..writeln('[embed] size:     ${_humanSize(gzipBytes.length)}');
}

// ─── Helpers ──────────────────────────────────────────────────────────────────

class _ChunkRef {
  _ChunkRef(this.entryId, this.index, this.text);
  final String entryId;
  final int index;
  final String text;
  String get key => '$entryId/$index';
}

KbBundle _readBundle(File file) {
  final bytes = file.readAsBytesSync();
  final jsonBytes = gzip.decode(bytes);
  final json = jsonDecode(utf8.decode(jsonBytes)) as Map<String, dynamic>;
  return KbBundle.fromJson(json);
}

Future<List<double>> _embed(
  http.Client client,
  String baseUrl,
  String model,
  String text,
) async {
  final resp = await client
      .post(
        Uri.parse('$baseUrl/api/embeddings'),
        headers: const {'Content-Type': 'application/json'},
        body: jsonEncode({'model': model, 'prompt': text}),
      )
      .timeout(const Duration(seconds: 30));
  if (resp.statusCode != 200) {
    throw StateError('Ollama /api/embeddings ${resp.statusCode}: ${resp.body}');
  }
  final body = jsonDecode(resp.body) as Map<String, dynamic>;
  final embedding = body['embedding'] as List?;
  if (embedding == null) {
    throw StateError('Ollama response missing "embedding" field: ${resp.body}');
  }
  return embedding.map((e) => (e as num).toDouble()).toList();
}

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
