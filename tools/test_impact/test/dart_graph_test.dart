import 'dart:io';

import 'package:test/test.dart';
import 'package:test_impact/dart_graph.dart';
import 'package:test_impact/repository.dart';

void main() {
  test('walks reverse imports and exports across all test roots', () {
    final graph = DartGraph({
      'lib/src/a.dart': 'class A {}',
      'lib/api.dart': "export './src/a.dart' show A;",
      'lib/test/a_test.dart': "import '../api.dart';",
      'test/b_test.dart': "import 'package:rune/api.dart' as api;",
      'integration_test/c_test.dart': "import 'package:rune/test/a_test.dart';",
      'lib/unrelated.dart': "// import 'api.dart';",
    });
    expect(graph.directDependents('lib/src/a.dart'), ['lib/api.dart']);
    expect(
      graph.directDependents('lib/api.dart'),
      unorderedEquals(['lib/test/a_test.dart', 'test/b_test.dart']),
    );
    expect(graph.directDependents('lib/deleted.dart'), isEmpty);
    expect(graph.affected(['lib/src/a.dart']), {
      'lib/src/a.dart',
      'lib/api.dart',
      'lib/test/a_test.dart',
      'test/b_test.dart',
      'integration_test/c_test.dart',
    });
    expect(graph.affected(['test/b_test.dart']), {'test/b_test.dart'});
    expect(graph.affected([]), isEmpty);
  });

  test('normalizes POSIX URI paths and unions independent roots', () {
    final graph = DartGraph({
      'lib/sub/view.dart': "library; import '../util/a%20b.dart';",
      'lib/util/a b.dart': '',
      'lib/other.dart': '',
      'test/check_test.dart': "import 'package:rune/other.dart';",
    });
    expect(graph.affected(['lib/util/a b.dart', 'lib/other.dart']), {
      'lib/util/a b.dart',
      'lib/sub/view.dart',
      'lib/other.dart',
      'test/check_test.dart',
    });
  });

  test('considers every branch of conditional imports and exports', () {
    final graph = DartGraph({
      'lib/stub.dart': '',
      'lib/io.dart': '',
      'lib/web.dart': '',
      'lib/api.dart': '''
        import 'stub.dart' if (dart.library.io) 'io.dart'
          if (dart.library.js_interop) 'package:rune/web.dart';
        export 'stub.dart' if (dart.library.io) 'other.dart';
      ''',
      'lib/other.dart': '',
    });
    for (final name in ['stub', 'io', 'web', 'other']) {
      final file = 'lib/$name.dart';
      expect(graph.affected([file]), {file, 'lib/api.dart'});
    }
  });

  test('treats parts as one library, including named part-of declarations', () {
    final sources = {
      'lib/parts/a.dart': "part of '../owner.dart';",
      'lib/parts/b.dart': 'part of rune.example;',
      'lib/owner.dart':
          "library rune.example; part 'parts/a.dart'; part 'parts/b.dart';",
      'test/owner_test.dart': "import 'package:rune/owner.dart';",
    };
    final graph = DartGraph(sources);
    for (final file in sources.keys.where((f) => f.startsWith('lib/'))) {
      expect(graph.affected([file]), sources.keys.toSet());
    }
  });

  test(
    'handles cycles, repeated roots, and roots absent from this snapshot',
    () {
      final graph = DartGraph({
        'lib/a.dart': "import 'b.dart';",
        'lib/b.dart': "import 'a.dart';",
        'lib/c.dart': '',
      });
      expect(graph.affected(['lib/a.dart', 'lib/a.dart', 'lib/old.dart']), {
        'lib/a.dart',
        'lib/b.dart',
        'lib/old.dart',
      });
    },
  );

  test('allows SDK, other packages and missing generator outputs', () {
    final graph = DartGraph({
      'lib/view.dart': '''
        import 'dart:io';
        import 'package:flutter/widgets.dart';
        import 'package:rune_gl_texture/view.dart';
        import 'package:rune/bindings/bindings.dart';
        import 'l10n/app_localizations.dart';
        import 'l10n/present.dart';
      ''',
      'lib/l10n/present.dart': '',
    });
    expect(
      graph.affected(['lib/l10n/present.dart']),
      contains('lib/view.dart'),
    );
  });

  for (final source in [
    'void broken( {',
    "import 'missing.dart';",
    "export 'package:rune/missing.dart';",
    "import 'dart:io' if (dart.library.io) 'missing.dart';",
    "part 'missing.dart';",
    "part of 'missing.dart';",
    'part of unknown.name;',
    "import 'package:rune/l10n_extra/missing.dart';",
    "import 'file:///tmp/foo.dart';",
    "import 'package:rune/../outside/file.dart';",
    r"import '$path.dart';",
  ]) {
    test('falls back for $source', () {
      expect(() => DartGraph({'lib/a.dart': source}), throwsFormatException);
    });
  }

  if (Platform.environment['RUNE_VERIFY_DART_GRAPH'] == '1') {
    test('the app graph resolves a known direct consumer without codegen', () {
      final repo = Repository('../..');
      final graph = repo.graphs(repo.dartFiles(), null).single;
      expect(
        graph.directDependents('lib/providers/status.dart'),
        contains('lib/test/providers/playback_status_frame_test.dart'),
      );
    });
  }
}
