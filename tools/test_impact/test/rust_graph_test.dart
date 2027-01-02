import 'package:test/test.dart';
import 'package:test_impact/rust_graph.dart';

Map<String, dynamic> _member(
  String name,
  String dir, [
  List<Object?> dependencies = const [],
]) => {
  'id': 'id:$name',
  'name': name,
  'manifest_path': '/repo/$dir/Cargo.toml',
  'dependencies': dependencies,
};

Map<String, dynamic> _workspace(List<Map<String, dynamic>> packages) => {
  'version': 1,
  'workspace_root': '/repo',
  'workspace_members': [for (final package in packages) package['id']],
  'packages': packages,
};

void main() {
  test('uses real names, nested ownership and path boundaries', () {
    final graph = RustGraph.fromMetadata(
      _workspace([
        _member('hub', 'native/hub'),
        _member('native-lib', 'native'),
        _member('rune-cli', 'cli'),
      ]),
    );
    expect(graph.packages, {'hub', 'native-lib', 'rune-cli'});
    expect(graph.owner('native/hub/src/lib.rs'), 'hub');
    expect(graph.owner('native/hub'), 'hub');
    expect(graph.isIntegrationTest('hub', 'native/hub/tests/a.rs'), isTrue);
    expect(graph.isIntegrationTest('rune-cli', 'cli/tests/a.rs'), isTrue);
    expect(
      graph.isIntegrationTest('hub', 'native/hub/src/tests/a.rs'),
      isFalse,
    );
    expect(graph.owner('native/hub-other/src/lib.rs'), 'native-lib');
    expect(graph.owner('./cli/Cargo.toml'), 'rune-cli');
    expect(graph.owner('client/src/main.rs'), isNull);
    expect(graph.owner('Cargo.toml'), isNull);
    expect(graph.owner('../cli/Cargo.toml'), isNull);
    expect(graph.owner('/repo/cli/Cargo.toml'), isNull);
    expect(() => graph.packages.clear(), throwsUnsupportedError);
  });

  test(
    'walks reverse edges across aliases, optional, build and dev cycles',
    () {
      final graph = RustGraph.fromMetadata(
        _workspace([
          _member('hub', 'native/hub', [
            {
              'name': 'engine-gl',
              'rename': 'engine_gl',
              'path': '/repo/gl',
              'optional': true,
            },
          ]),
          _member('engine-gl', 'gl', [
            {'name': 'engine', 'kind': 'build', 'path': '/repo/core'},
          ]),
          _member('engine', 'core', [
            {'name': 'engine-gl', 'kind': 'dev', 'path': '/repo/gl'},
            {'name': 'util', 'path': '/repo/util', 'target': 'cfg(windows)'},
          ]),
          _member('util', 'util'),
          _member('other', 'other'),
        ]),
      );
      expect(graph.affected(['util']), {'util', 'engine', 'engine-gl', 'hub'});
      expect(graph.affected(['engine-gl']), {'engine-gl', 'engine', 'hub'});
      expect(graph.affected(['other', 'hub', 'hub']), {'other', 'hub'});
      expect(graph.affected([]), isEmpty);
      expect(() => graph.affected(['hub', 'engine_gl']), throwsFormatException);
    },
  );

  test('external and registry dependencies never match by name', () {
    final metadata = _workspace([
      _member('root', '.', [
        {'name': 'shared', 'source': 'registry+https://example.test'},
        {'name': 'shared', 'path': '/repo/vendor/shared'},
        {'name': 'outside', 'path': '/other/outside'},
      ]),
      _member('shared', 'shared'),
    ]);
    (metadata['packages'] as List).add(_member('outside', 'outside'));
    final graph = RustGraph.fromMetadata(metadata);
    expect(graph.packages, {'root', 'shared'});
    expect(graph.affected(['shared']), {'shared'});
    expect(graph.owner('src/lib.rs'), 'root');
    expect(graph.owner('shared/src/lib.rs'), 'shared');
    expect(graph.owner('vendor/shared/src/lib.rs'), isNull);
  });

  test('only unique, ungated test roots can use Cargo target names', () {
    Map<String, Object> target(String file, String name) => {
      'kind': ['test'],
      'name': name,
      'src_path': '/repo/core/tests/$file.rs',
    };
    final graph = RustGraph.fromMetadata(
      _workspace([
        _member('core', 'core')
          ..['targets'] = [
            target('custom', 'custom-target'),
            target('shared', 'a'),
            target('shared', 'b'),
            target('optional', 'optional')..['required-features'] = ['extra'],
            target('benchmark', 'benchmark')..['kind'] = ['bench'],
          ],
      ]),
    );
    expect(
      graph.integrationTarget('core', 'core/tests/custom.rs'),
      'custom-target',
    );
    for (final file in ['shared', 'optional', 'benchmark', 'missing']) {
      expect(graph.integrationTarget('core', 'core/tests/$file.rs'), isNull);
    }
  });

  test('supports Windows metadata and repository paths', () {
    final metadata = _workspace([
      _member('hub', 'native/hub')
        ..['manifest_path'] = r'C:\repo\native\hub\Cargo.toml',
    ])..['workspace_root'] = r'C:\repo';
    final graph = RustGraph.fromMetadata(metadata);
    expect(graph.owner('native/hub/src/lib.rs'), 'hub');
    expect(graph.owner(r'native\hub\src\lib.rs'), 'hub');
  });

  test('rejects incomplete, ambiguous or contradictory metadata', () {
    for (final metadata in <Map<String, dynamic>>[
      {},
      _workspace([]),
      _workspace([_member('a', 'a')])..['workspace_members'] = ['missing'],
      _workspace([_member('a', 'a')])..['version'] = 2,
      _workspace([_member('a', 'a')..remove('dependencies')]),
      _workspace([_member('a', '../outside')]),
      _workspace([_member('a', 'a'), _member('b', 'a')]),
      _workspace([_member('a', 'a'), _member('a', 'b')..['id'] = 'id:b']),
      _workspace([
        _member('a', 'a', [null]),
      ]),
      _workspace([
        _member('a', 'a', [
          {'name': 'b', 'source': null},
        ]),
      ]),
      _workspace([
        _member('a', 'a', [
          {'name': 'b', 'path': '/repo/a'},
        ]),
      ]),
    ]) {
      expect(
        () => RustGraph.fromMetadata(metadata),
        throwsFormatException,
        reason: '$metadata',
      );
    }
  });
}
