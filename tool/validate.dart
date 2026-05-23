/// Validate a built KB bundle for CI gating.
///
/// Runs three categories of checks:
///   1. **Structural** — every entry has required non-empty fields.
///   2. **Embedding coverage** — if the bundle ships embeddings, every entry's
///      `embed_chunks` must have a matching vector in the manifest.
///   3. **Channel gate** — pass-rate thresholds differ by channel:
///        stable      → 100% pass required (blocking)
///        candidate   → ≥95% pass required (blocking)
///        experimental → ≥80% pass required (advisory, but exit-1 on failure)
///
/// Exit codes:
///   0 — all checks passed for the declared channel gate.
///   1 — one or more checks failed above the gate threshold.
///   2 — usage error (bad flags, missing bundle).
///
/// Usage:
///   dart run tool/validate.dart --bundle dist/jankdoc-kb-1.0.0.jankdoc-kb
///   dart run tool/validate.dart --bundle dist/jankdoc-kb-1.0.0.jankdoc-kb \
///       --channel stable --require-embeddings
///   dart run tool/validate.dart --bundle dist/jankdoc-kb-1.0.0.jankdoc-kb \
///       --channel candidate --format json
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:jankdoc_core/jankdoc_core.dart';

// ─── Entry point ──────────────────────────────────────────────────────────────

Future<void> main(List<String> args) async {
  final parser = ArgParser()
    ..addOption(
      'bundle',
      help: 'Path to the .jankdoc-kb file to validate. Required.',
    )
    ..addOption(
      'channel',
      defaultsTo: 'stable',
      allowed: ['stable', 'candidate', 'experimental'],
      help: 'Channel gate to apply. Determines pass-rate threshold.',
    )
    ..addFlag(
      'require-embeddings',
      defaultsTo: false,
      negatable: false,
      help: 'Fail if the bundle has no embeddings (manifest is empty).',
    )
    ..addOption(
      'format',
      defaultsTo: 'text',
      allowed: ['text', 'json'],
      help: 'Output format. "json" is machine-readable for CI dashboards.',
    )
    ..addFlag('help', abbr: 'h', negatable: false);

  final opts = parser.parse(args);
  if (opts['help'] as bool) {
    stdout.writeln('Validate a jankdoc-kb bundle for CI gating.\n');
    stdout.writeln(parser.usage);
    return;
  }

  final bundlePath = opts['bundle'] as String?;
  if (bundlePath == null) {
    stderr.writeln('[validate] --bundle is required');
    exit(2);
  }

  final channel = KbChannel.values.byName(opts['channel'] as String);
  final requireEmbeddings = opts['require-embeddings'] as bool;
  final format = opts['format'] as String;

  // ── Load bundle ──────────────────────────────────────────────────────────
  final bundleFile = File(bundlePath);
  if (!bundleFile.existsSync()) {
    stderr.writeln('[validate] bundle not found: $bundlePath');
    exit(2);
  }

  final KbBundle bundle;
  try {
    bundle = _readBundle(bundleFile);
  } catch (e) {
    stderr.writeln('[validate] failed to load bundle: $e');
    exit(2);
  }

  // ── Run all checks ────────────────────────────────────────────────────────
  final results = <EntryValidation>[];
  for (final entry in bundle.activeEntries) {
    results.add(_validateEntry(entry, bundle.embeddings));
  }

  final bundleIssues = _validateBundleLevel(bundle, requireEmbeddings);

  // ── Compute pass rate ─────────────────────────────────────────────────────
  final passed = results.where((r) => r.passed).length;
  final total = results.length;
  final passRate = total == 0 ? 1.0 : passed / total;
  final threshold = _thresholdFor(channel);
  final gatePass = bundleIssues.isEmpty && passRate >= threshold;

  // ── Output ────────────────────────────────────────────────────────────────
  if (format == 'json') {
    _printJson(
      bundle: bundle,
      results: results,
      bundleIssues: bundleIssues,
      channel: channel,
      passRate: passRate,
      threshold: threshold,
      gatePass: gatePass,
    );
  } else {
    _printText(
      bundle: bundle,
      results: results,
      bundleIssues: bundleIssues,
      channel: channel,
      passRate: passRate,
      threshold: threshold,
      gatePass: gatePass,
    );
  }

  exit(gatePass ? 0 : 1);
}

// ─── Validation logic ─────────────────────────────────────────────────────────

/// Validates a single [KbEntry] against structural rules.
EntryValidation _validateEntry(KbEntry entry, EmbeddingManifest embeddings) {
  final issues = <String>[];

  // Required non-empty string fields.
  if (entry.id.isEmpty) issues.add('id is empty');
  if (entry.title.isEmpty) issues.add('title is empty');
  if (entry.description.isEmpty) issues.add('description is empty');
  if (entry.fixGuidance.isEmpty) issues.add('fix_guidance is empty');
  if (entry.flutterVersionRange.isEmpty) {
    issues.add('flutter_version_range is empty');
  }

  // Every entry must cite at least one source.
  if (entry.sources.isEmpty) issues.add('sources list is empty');
  for (final src in entry.sources) {
    if (!src.startsWith('https://') && !src.startsWith('http://')) {
      issues.add('source URL is not http(s): "$src"');
    }
  }

  // embed_chunks must be non-empty (required for RAG tier).
  if (entry.detectionSignals.embedChunks.isEmpty) {
    issues.add('detection_signals.embed_chunks is empty');
  }

  // Rule pre-filter needs at least one signal to act on.
  final ds = entry.detectionSignals;
  final hasAnySignal = ds.widgetTypes.isNotEmpty ||
      ds.stackPatterns.isNotEmpty ||
      ds.minUiThreadMs != null ||
      ds.minRasterThreadMs != null ||
      ds.requiresImpeller != null ||
      ds.minRebuildCount != null;
  if (!hasAnySignal) {
    issues.add(
      'detection_signals has no rule-tier signals '
      '(need at least one of: widget_types, stack_patterns, '
      'min_ui_thread_ms, min_raster_thread_ms, requires_impeller, '
      'min_rebuild_count)',
    );
  }

  // expected_improvement range check.
  final ei = entry.expectedImprovement;
  if (ei.minReductionPercent < 0 || ei.minReductionPercent > 100) {
    issues.add(
      'expected_improvement.min_reduction_percent out of range: '
      '${ei.minReductionPercent}',
    );
  }
  if (ei.maxReductionPercent < ei.minReductionPercent) {
    issues.add(
      'expected_improvement.max_reduction_percent < min_reduction_percent',
    );
  }
  if (ei.description.isEmpty) {
    issues.add('expected_improvement.description is empty');
  }

  // Embedding coverage: if the manifest is non-empty, every embed_chunk
  // must have a corresponding vector.
  if (embeddings.vectors.isNotEmpty) {
    for (var i = 0; i < ds.embedChunks.length; i++) {
      final key = '${entry.id}/$i';
      if (!embeddings.vectors.containsKey(key)) {
        issues.add('missing embedding vector for chunk key "$key"');
      }
    }
  }

  // Stable-channel entries have stricter requirements.
  if (entry.channel == KbChannel.stable) {
    if (ei.minReductionPercent < 10) {
      issues.add(
        'stable entry: expected_improvement.min_reduction_percent should be '
        '≥ 10% (got ${ei.minReductionPercent}%)',
      );
    }
  }

  return EntryValidation(entryId: entry.id, issues: issues);
}

/// Bundle-level checks that aren't tied to a single entry.
List<String> _validateBundleLevel(
  KbBundle bundle,
  bool requireEmbeddings,
) {
  final issues = <String>[];

  // No duplicate entry IDs.
  final ids = bundle.activeEntries.map((e) => e.id).toList();
  final seen = <String>{};
  for (final id in ids) {
    if (!seen.add(id)) {
      issues.add('duplicate entry id: "$id"');
    }
  }

  // Bundle must have at least one entry.
  if (bundle.activeEntries.isEmpty) {
    issues.add('bundle has no active entries');
  }

  // Embedding manifest self-consistency.
  final emb = bundle.embeddings;
  if (emb.vectors.isNotEmpty) {
    if (emb.modelId.isEmpty) {
      issues.add('embedding manifest has vectors but modelId is empty');
    }
    if (emb.dimensions <= 0) {
      issues.add(
        'embedding manifest has vectors but dimensions = ${emb.dimensions}',
      );
    }
    // All vectors must have the declared dimension.
    for (final kv in emb.vectors.entries) {
      if (kv.value.length != emb.dimensions) {
        issues.add(
          'vector "${kv.key}" has ${kv.value.length} dims, '
          'expected ${emb.dimensions}',
        );
      }
    }
  }

  if (requireEmbeddings && emb.vectors.isEmpty) {
    issues.add(
      '--require-embeddings: bundle has no embeddings '
      '(run tool/embed_bundle.dart first)',
    );
  }

  return issues;
}

// ─── Channel thresholds ───────────────────────────────────────────────────────

/// Pass-rate floor for the given channel.
///
/// - stable      → 100% (every entry must pass)
/// - candidate   → 95% (up to 1 failing entry in 20 is tolerated)
/// - experimental → 80% (advisory; still exits 1 on failure)
double _thresholdFor(KbChannel channel) => switch (channel) {
      KbChannel.stable => 1.00,
      KbChannel.candidate => 0.95,
      KbChannel.experimental => 0.80,
      KbChannel.local => 0.00, // unrestricted
    };

// ─── Output ───────────────────────────────────────────────────────────────────

void _printText({
  required KbBundle bundle,
  required List<EntryValidation> results,
  required List<String> bundleIssues,
  required KbChannel channel,
  required double passRate,
  required double threshold,
  required bool gatePass,
}) {
  final pct = (passRate * 100).toStringAsFixed(1);
  final thresholdPct = (threshold * 100).toStringAsFixed(0);

  stdout.writeln(
    '══════════════════════════════════════════════════════════',
  );
  stdout.writeln(' JankDoc KB Validate — ${bundle.version}');
  stdout.writeln(
    '══════════════════════════════════════════════════════════',
  );
  stdout.writeln(' Entries:    ${results.length} active');
  stdout.writeln(
    ' Embeddings: '
    '${bundle.embeddings.vectors.isEmpty ? "none" : "${bundle.embeddings.vectors.length} vectors (${bundle.embeddings.modelId})"}',
  );
  stdout.writeln(' Channel:    ${channel.name}');
  stdout.writeln(' Gate:       ≥$thresholdPct% required');
  stdout.writeln(
    ' Pass rate:  $pct% (${results.where((r) => r.passed).length}/${results.length})',
  );
  stdout.writeln(
    '──────────────────────────────────────────────────────────',
  );

  // Bundle-level issues.
  if (bundleIssues.isNotEmpty) {
    stdout.writeln(' BUNDLE-LEVEL ISSUES:');
    for (final issue in bundleIssues) {
      stdout.writeln('   ✗ $issue');
    }
    stdout.writeln(
      '──────────────────────────────────────────────────────────',
    );
  }

  // Per-entry failures.
  final failed = results.where((r) => !r.passed).toList();
  if (failed.isNotEmpty) {
    stdout.writeln(' ENTRY FAILURES:');
    for (final r in failed) {
      stdout.writeln('  ✗ ${r.entryId}');
      for (final issue in r.issues) {
        stdout.writeln('      • $issue');
      }
    }
    stdout.writeln(
      '──────────────────────────────────────────────────────────',
    );
  } else {
    stdout.writeln(' All entries passed structural checks.');
    stdout.writeln(
      '──────────────────────────────────────────────────────────',
    );
  }

  final verdict = gatePass ? '✓ PASS' : '✗ FAIL';
  final channelName = channel.name;
  stdout.writeln(' Gate verdict: $verdict ($channelName requires ≥$thresholdPct%)');
  stdout.writeln(
    '══════════════════════════════════════════════════════════',
  );
}

void _printJson({
  required KbBundle bundle,
  required List<EntryValidation> results,
  required List<String> bundleIssues,
  required KbChannel channel,
  required double passRate,
  required double threshold,
  required bool gatePass,
}) {
  final output = {
    'version': bundle.version.toString(),
    'channel': channel.name,
    'gate': {
      'passed': gatePass,
      'pass_rate': passRate,
      'threshold': threshold,
    },
    'summary': {
      'total': results.length,
      'passed': results.where((r) => r.passed).length,
      'failed': results.where((r) => !r.passed).length,
      'bundle_issues': bundleIssues.length,
    },
    'bundle_issues': bundleIssues,
    'entries': [
      for (final r in results)
        {
          'id': r.entryId,
          'passed': r.passed,
          if (r.issues.isNotEmpty) 'issues': r.issues,
        },
    ],
  };
  stdout.writeln(
    const JsonEncoder.withIndent('  ').convert(output),
  );
}

// ─── Data types ───────────────────────────────────────────────────────────────

final class EntryValidation {
  EntryValidation({required this.entryId, required this.issues});

  final String entryId;
  final List<String> issues;

  bool get passed => issues.isEmpty;
}

// ─── Bundle loader ────────────────────────────────────────────────────────────

KbBundle _readBundle(File file) {
  final bytes = file.readAsBytesSync();
  final jsonBytes = gzip.decode(bytes);
  final json = jsonDecode(utf8.decode(jsonBytes)) as Map<String, dynamic>;
  return KbBundle.fromJson(json);
}
