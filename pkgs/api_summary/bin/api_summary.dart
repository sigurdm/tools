// Copyright (c) 2026, the Dart project authors. Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

// ignore_for_file: avoid_catching_errors

import 'dart:convert';
import 'dart:io';

import 'package:api_summary/api_summary.dart';
import 'package:args/args.dart';
import 'package:path/path.dart' as p;

const _toolVersion = apiSummaryToolVersion;

Future<void> main(List<String> arguments) async {
  try {
    final normalizedArgs = (arguments.isNotEmpty && arguments.first == 'diff')
        ? arguments.sublist(1)
        : arguments;
    final results = _parser.parse(normalizedArgs);

    if (results.flag('help')) {
      print('Usage: api_summary [diff] [options]');
      print(_parser.usage);
      return;
    }

    await _run(results);
  } on ApiSummaryVerificationException catch (e) {
    stderr.writeln(e.message);
    exitCode = 1;
  } on FormatException catch (e) {
    _usageError(e.message);
  } on ArgumentError catch (e) {
    _usageError('${e.message}');
  }
}

void _usageError(String message) {
  stderr.writeln('Error: $message');
  stderr.writeln('\nUsage: api_summary [diff] [options]');
  stderr.writeln(_parser.usage);
  exitCode = 64;
}

Future<void> _run(ArgResults results) async {
  if (results.rest.isNotEmpty) {
    throw FormatException(
      'Unexpected positional arguments: "${results.rest.join(' ')}". '
      'Use --package-path (-p) to specify a package directory.',
    );
  }

  final oldPath = results.option('old');
  final newPath = results.option('new');
  if (oldPath != null || newPath != null) {
    if (oldPath == null || newPath == null) {
      throw const FormatException(
        'Both --old and --new must be provided when computing an API diff.',
      );
    }
    final resolvedOld = p.normalize(p.absolute(oldPath));
    final resolvedNew = p.normalize(p.absolute(newPath));
    final oldIsJson =
        resolvedOld.endsWith('.json') && File(resolvedOld).existsSync();
    final newIsJson =
        resolvedNew.endsWith('.json') && File(resolvedNew).existsSync();

    final pathsToAnalyze = <String>[
      if (!oldIsJson) resolvedOld,
      if (!newIsJson) resolvedNew,
    ];
    final analyzed = pathsToAnalyze.isEmpty
        ? const <ApiSummary>[]
        : await apiSummaries(
            pathsToAnalyze,
            sdkPathOverride: results.option('sdk-path'),
          );

    var analyzedIndex = 0;
    final oldSummary = oldIsJson
        ? ApiSummary.fromJson(
            json.decode(File(resolvedOld).readAsStringSync())
                as Map<String, dynamic>,
          )
        : analyzed[analyzedIndex++];
    final newSummary = newIsJson
        ? ApiSummary.fromJson(
            json.decode(File(resolvedNew).readAsStringSync())
                as Map<String, dynamic>,
          )
        : analyzed[analyzedIndex++];

    if (results.option('new-summary-output') case final newSummaryOut?) {
      _writeOutputFile(
        p.normalize(p.absolute(newSummaryOut)),
        ApiSummaryFormat.json.format(newSummary),
      );
    }

    final diff = diffApiSummaries(oldSummary, newSummary);
    final jsonReport = const JsonEncoder.withIndent('  ').convert({
      'toolVersion': _toolVersion,
      'requiredVersionBump': diff.requiredVersionBump.name,
      'breakingChanges': [for (final c in diff.breakingChanges) c.toJson()],
      'nonBreakingChanges': [
        for (final c in diff.nonBreakingChanges) c.toJson(),
      ],
      if (diff.textDiff.isNotEmpty) 'textDiff': diff.textDiff,
    });
    final outputPath = results.option('output');
    if (outputPath != null) {
      _writeOutputFile(p.normalize(p.absolute(outputPath)), '$jsonReport\n');
    } else {
      stdout.writeln(jsonReport);
    }
    return;
  }

  final packagePath = results.option('package-path') ?? Directory.current.path;
  final absolutePath = p.normalize(p.absolute(packagePath));
  final formatName = results.option('format')!;
  final format = ApiSummaryFormat.values.byName(formatName);

  switch ((
    write: results.flag('write'),
    check: results.flag('check'),
    output: results.option('output'),
  )) {
    case (write: true, check: true, output: _):
      throw const FormatException('Cannot specify both --write and --check.');
    case (write: true, check: false, output: _?):
      throw const FormatException('Cannot specify both --write and --output.');
    case (write: false, check: true, output: _?):
      throw const FormatException('Cannot specify both --check and --output.');
    case (write: false, check: true, output: null):
      await expectApiSummaryClean(packagePath: absolutePath, format: format);
    case (write: false, check: false, output: null):
      final package = await apiSummary(absolutePath);
      stdout.write(format.format(package));
    case (write: true, check: false, output: null):
      final package = await apiSummary(absolutePath);
      _writeOutputFile(
        p.join(absolutePath, format.defaultFileName),
        format.format(package),
      );
    case (write: false, check: false, output: final outputPath?):
      final package = await apiSummary(absolutePath);
      final targetPath = p.isAbsolute(outputPath)
          ? p.normalize(outputPath)
          : p.normalize(p.join(absolutePath, outputPath));
      _writeOutputFile(targetPath, format.format(package));
  }
}

void _writeOutputFile(String targetPath, String content) {
  final outFile = File(targetPath);
  outFile.parent.createSync(recursive: true);
  outFile.writeAsStringSync(content);
}

final _parser = ArgParser()
  ..addOption(
    'package-path',
    abbr: 'p',
    help:
        'The path to the package to summarize. Defaults to the current '
        'directory.',
  )
  ..addOption(
    'old',
    help:
        'Path to the baseline (older) package directory or api.json file for '
        'API diffing.',
  )
  ..addOption(
    'new',
    help:
        'Path to the current (newer) package directory or api.json file for '
        'API diffing.',
  )
  ..addOption(
    'new-summary-output',
    help:
        'Optional path to write the canonical api.json summary of --new '
        'during a diff run.',
  )
  ..addOption('sdk-path', help: 'Optional explicit path to the Dart SDK.')
  ..addOption(
    'format',
    abbr: 'f',
    help: 'The output format for the summary.',
    allowed: [for (final f in ApiSummaryFormat.values) f.name],
    defaultsTo: ApiSummaryFormat.text.name,
  )
  ..addOption(
    'output',
    abbr: 'o',
    help: 'Write the summary to a file path instead of stdout.',
  )
  ..addFlag(
    'write',
    abbr: 'w',
    help:
        'Write the summary to the default golden file (api.txt, api.json, or '
        'api.yaml) in the package directory.',
    negatable: false,
  )
  ..addFlag(
    'check',
    abbr: 'c',
    help:
        'Verify that the golden file (api.txt, api.json, or api.yaml) matches '
        'the current public API.',
    negatable: false,
  )
  ..addFlag(
    'help',
    abbr: 'h',
    help: 'Print this usage information.',
    negatable: false,
  );
