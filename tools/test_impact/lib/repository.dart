import 'dart:convert';
import 'dart:io';

import 'dart_graph.dart';
import 'rust_graph.dart';

/// Paths are always relative to the repository, using Git's forward slashes.
bool isAppDart(String path) =>
    path.endsWith('.dart') &&
    (path.startsWith('lib/') ||
        path.startsWith('test/') ||
        path.startsWith('integration_test/'));

/// A working tree diff, including index changes and non-ignored new files.
class Diff {
  final String base;
  final Set<String> paths;
  final Set<String> added;
  Diff(this.base, this.paths, this.added);
}

/// Git and Cargo access. No checking out, stashing or modifying the index.
class Repository {
  final String root;
  Repository(this.root);

  String _run(String command, List<String> args) {
    final result = Process.runSync(
      command,
      args,
      workingDirectory: root,
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (result.exitCode != 0) {
      throw ProcessException(
        command,
        args,
        result.stderr as String,
        result.exitCode,
      );
    }
    return result.stdout as String;
  }

  Set<String> _paths(List<String> args) =>
      _run('git', args).split('\x00').where((s) => s.isNotEmpty).toSet();

  /// Resolve a commit, not a user-supplied Git option or pathspec.
  String get head => _run('git', ['rev-parse', 'HEAD']).trim();

  Diff diff(String ref) {
    final commit = _run('git', [
      'rev-parse',
      '--verify',
      '--end-of-options',
      '$ref^{commit}',
    ]).trim();
    final base = _run('git', ['merge-base', commit, 'HEAD']).trim();
    // Treat a rename as deletion + addition, so both sides participate.
    Set<String> tracked(String filter) => _paths([
      'diff',
      '--no-renames',
      '--name-only',
      '-z',
      '--diff-filter=$filter',
      base,
      '--',
    ]);
    final added = {
      ...tracked('A'),
      ..._paths(['ls-files', '-z', '--others', '--exclude-standard']).where(
        (p) =>
            !p.startsWith('.dsh-plugins/.cache/') &&
            !RegExp(r'^Rune-[^/]+\.dmg$').hasMatch(p),
      ),
    };
    // A staged deletion can reappear as an untracked file with the same name.
    // It still has a base version and must not disappear from the old graph.
    final existing = tracked('CDMRTUXB');
    return Diff(base, {...existing, ...added}, added.difference(existing));
  }

  /// Both Flutter test roots and E2E helpers are included, not generated code.
  Set<String> dartFiles() => _paths([
    'ls-files',
    '-z',
    '--cached',
    '--others',
    '--exclude-standard',
    '--',
    'lib',
    'test',
    'integration_test',
  ]).where(isAppDart).where((p) => File('$root/$p').existsSync()).toSet();

  /// Only changed sources need to be read from Git to reconstruct the old graph.
  List<DartGraph> graphs(Set<String> files, Diff? diff) {
    final sources = {
      for (final path in files) path: File('$root/$path').readAsStringSync(),
    };
    final current = DartGraph(sources);
    if (diff == null) return [current];
    for (final path in diff.paths.where(isAppDart)) {
      if (diff.added.contains(path)) {
        sources.remove(path);
      } else {
        sources[path] = _run('git', ['show', '${diff.base}:$path']);
      }
    }
    return [current, DartGraph(sources)];
  }

  /// Include all local dependency kinds without downloading third-party crates.
  RustGraph rustGraph() => RustGraph.fromMetadata(
    jsonDecode(
      _run('cargo', [
        'metadata',
        '--format-version',
        '1',
        '--no-deps',
        '--locked',
        '--offline',
      ]),
    ) as Map<String, dynamic>,
  );
}
