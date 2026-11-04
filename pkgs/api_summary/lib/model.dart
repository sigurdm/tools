// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

/// Pure-Dart data model, text renderer, and structural differ for
/// `package:api_summary`, without any dependency on `package:analyzer`.
library;

export 'src/api_declaration.dart';
export 'src/api_diff.dart';
export 'src/api_facet.dart';
export 'src/api_type.dart';
export 'src/js_facet.dart';
export 'src/meta_facet.dart';
export 'src/text_renderer.dart' show renderTextSummary;

/// Version of the `api_summary` extractor and model schema.
const String apiSummaryVersion = '1.1.0';

/// Identifier stamped on generated summaries and diff reports.
const String apiSummaryToolVersion = 'api_summary:$apiSummaryVersion';
