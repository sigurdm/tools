// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:io';

import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/file_system/physical_file_system.dart';
// ignore: implementation_imports
import 'package:analyzer/src/dart/analysis/analysis_context_collection.dart';
// ignore: implementation_imports
import 'package:analyzer/src/dart/analysis/byte_store.dart';
// ignore: implementation_imports
import 'package:analyzer/src/dart/analysis/file_content_cache.dart';
// ignore: implementation_imports
import 'package:analyzer/src/dart/analysis/unlinked_unit_store.dart';
import 'package:cli_util/cli_util.dart' show sdkPath;
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'src/api_builder.dart';
import 'src/api_declaration.dart';
import 'src/api_summary_customizer.dart';
export 'model.dart' show apiSummaryToolVersion, apiSummaryVersion;
export 'src/api_declaration.dart';
export 'src/api_diff.dart';
export 'src/api_facet.dart';
export 'src/api_summary_customizer.dart'
    show ApiSummaryContext, ApiSummaryCustomizer;
export 'src/api_type.dart';
export 'src/js_facet.dart';
export 'src/meta_facet.dart';
export 'src/verify.dart'
    show
        ApiSummaryFormat,
        ApiSummaryVerificationException,
        expectApiSummaryClean;

/// Creates canonical [ApiSummary] models for multiple [packagePaths] sharing a
/// single analyzer context collection and shared caches.
///
/// If a package directory does not have a `lib/` directory, an [ApiSummary]
/// with empty [ApiSummary.libraries] is returned for that package.
Future<List<ApiSummary>> apiSummaries(
  List<String> packagePaths, {
  String? sdkPathOverride,
  ApiSummaryCustomizer? customizer,
}) async {
  final provider = PhysicalResourceProvider.INSTANCE;
  final resolvedCustomizer = customizer ?? const ApiSummaryCustomizer();
  final entries = <({_PubspecDetails pubspec, String libPath, bool hasLib})>[];
  final includedPaths = <String>[];

  for (final packagePath in packagePaths) {
    final canonicalPkgPath = p.canonicalize(packagePath);
    final pubspec = _extractPubspecDetails(canonicalPkgPath);
    final libPath = provider.pathContext.join(canonicalPkgPath, 'lib');
    final hasLib = provider.getFolder(libPath).exists;
    if (hasLib) {
      includedPaths.add(libPath);
    }
    entries.add((pubspec: pubspec, libPath: libPath, hasLib: hasLib));
  }

  AnalysisContextCollectionImpl? collection;
  if (includedPaths.isNotEmpty) {
    collection = AnalysisContextCollectionImpl(
      resourceProvider: provider,
      includedPaths: includedPaths,
      sdkPath: sdkPathOverride ?? _defaultSdkPath,
      byteStore: MemoryByteStore(),
      fileContentCache: FileContentCache(provider),
      unlinkedUnitStore: UnlinkedUnitStoreImpl(),
    );
  }

  final results = <ApiSummary>[];
  for (final entry in entries) {
    if (!entry.hasLib) {
      results.add(
        ApiSummary(
          name: entry.pubspec.name,
          environment: entry.pubspec.environment,
          executables: entry.pubspec.executables,
          libraries: const [],
        ),
      );
      continue;
    }
    final context = collection!.contextFor(entry.libPath);
    results.add(
      await buildApiPackage(
        entry.pubspec.name,
        context,
        resolvedCustomizer,
        environment: entry.pubspec.environment,
        executables: entry.pubspec.executables,
      ),
    );
  }
  return results;
}

/// Creates a canonical [ApiSummary] model of the public API of a package.
///
/// [packagePath] is the path to the directory containing the package's
/// `pubspec.yaml` file.
///
/// [packageName] is the name of the package, or extracted from `pubspec.yaml`
/// if omitted.
///
/// If [customizer] is provided, it will be used to customize the behavior of
/// the tool.
Future<ApiSummary> apiSummary(
  String packagePath, {
  String? packageName,
  ApiSummaryCustomizer? customizer,
}) async {
  final pubspec = _extractPubspecDetails(packagePath);
  final resolvedPackageName = packageName ?? pubspec.name;
  final provider = PhysicalResourceProvider.INSTANCE;
  final libPath = provider.pathContext.join(packagePath, 'lib');
  if (!provider.getFolder(libPath).exists) {
    throw ArgumentError('No "lib" directory found for "$packagePath".');
  }
  final collection = AnalysisContextCollection(
    resourceProvider: provider,
    includedPaths: [libPath],
    sdkPath: _defaultSdkPath,
  );
  final context = collection.contextFor(libPath);
  return buildApiPackage(
    resolvedPackageName,
    context,
    customizer ?? const ApiSummaryCustomizer(),
    environment: pubspec.environment,
    executables: pubspec.executables,
  );
}

String? get _defaultSdkPath {
  final binDir = p.dirname(Platform.resolvedExecutable);
  final dartExe = File(
    p.join(binDir, Platform.isWindows ? 'dart.exe' : 'dart'),
  );
  if (dartExe.existsSync()) {
    return p.dirname(binDir);
  }
  return sdkPath;
}

typedef _PubspecDetails = ({
  String name,
  Map<String, String> environment,
  Map<String, String?> executables,
});

_PubspecDetails _extractPubspecDetails(String packagePath) {
  final pubspecFile = File(p.join(packagePath, 'pubspec.yaml'));
  if (!pubspecFile.existsSync()) {
    throw ArgumentError('No pubspec.yaml found at "$packagePath".');
  }
  final content = pubspecFile.readAsStringSync();
  final YamlMap yaml;
  try {
    yaml = switch (loadYaml(content, sourceUrl: pubspecFile.uri)) {
      final YamlMap map => map,
      _ => throw FormatException('Expected pubspec to be a YAML map.', content),
    };
  } on FormatException catch (e) {
    throw FormatException(
      'Failed to parse pubspec.yaml at ${pubspecFile.path}: ${e.message}',
      content,
      e.offset,
    );
  }

  final name = switch (yaml['name']) {
    final String name => name,
    _ => throw FormatException(
      'Failed to parse pubspec.yaml at ${pubspecFile.path}: '
      'Expected pubspec to contain a "name" string.',
      content,
    ),
  };

  final environment = switch (yaml['environment']) {
    final Map<dynamic, dynamic> envMap => {
      for (final MapEntry(:key, :value) in envMap.entries)
        if (key is String && value != null)
          key: switch (value) {
            final String s => s,
            final num n => n.toString(),
            final bool b => b.toString(),
            _ => throw FormatException(
              'Failed to parse pubspec.yaml at ${pubspecFile.path}: '
              'Expected environment constraint for "$key" to be a string or '
              'scalar.',
              content,
            ),
          },
    },
    null => const <String, String>{},
    _ => throw FormatException(
      'Failed to parse pubspec.yaml at ${pubspecFile.path}: '
      'Expected "environment" to be a YAML map.',
      content,
    ),
  };

  final executables = switch (yaml['executables']) {
    final Map<dynamic, dynamic> execMap => {
      for (final MapEntry(:key, :value) in execMap.entries)
        if (key is String)
          key: switch (value) {
            final String? s => s,
            _ => throw FormatException(
              'Failed to parse pubspec.yaml at ${pubspecFile.path}: '
              'Expected executable target for "$key" to be a string or null.',
              content,
            ),
          },
    },
    null => const <String, String?>{},
    _ => throw FormatException(
      'Failed to parse pubspec.yaml at ${pubspecFile.path}: '
      'Expected "executables" to be a YAML map.',
      content,
    ),
  };

  return (name: name, environment: environment, executables: executables);
}
