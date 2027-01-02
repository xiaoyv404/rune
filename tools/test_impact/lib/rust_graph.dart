import 'package:path/path.dart' as p;

/// Workspace ownership and reverse path dependencies from Cargo metadata v1.
final class RustGraph {
  RustGraph._(this._owners, this._dependents, this._tests);

  final Map<String, Map<String, String>> _tests;

  final Map<String, String?> _owners;
  final Map<String, Set<String>> _dependents;

  /// Parses workspace members from cargo metadata --no-deps.
  ///
  /// Includes all dependency kinds and targets, even optional dependencies.
  /// Throws [FormatException] for incomplete or ambiguous workspace data.
  factory RustGraph.fromMetadata(Map<String, dynamic> metadata) {
    if (metadata['version'] != null && metadata['version'] != 1) {
      throw const FormatException('Expected Cargo metadata version 1');
    }
    final root = _string(metadata['workspace_root'], 'workspace_root');
    final paths = p.posix.isAbsolute(root) ? p.posix : p.windows;
    if (!paths.isAbsolute(root)) {
      throw const FormatException('Expected absolute workspace_root');
    }

    String relative(String path) {
      if (!paths.isAbsolute(path)) {
        throw FormatException('Expected absolute Cargo path: $path');
      }
      final result = paths.relative(paths.normalize(path), from: root);
      return paths.separator == '/' ? result : result.replaceAll('\\', '/');
    }

    final members = <String>{};
    for (final id in _list(
      metadata['workspace_members'],
      'workspace_members',
    )) {
      if (!members.add(_string(id, 'workspace member id'))) {
        throw FormatException('Duplicate workspace member: $id');
      }
    }
    if (members.isEmpty) throw const FormatException('Empty Cargo workspace');

    final owners = <String, String?>{};
    final dependents = <String, Set<String>>{};
    final dependencies = <String, List<dynamic>>{};
    final tests = <String, Map<String, String>>{};
    final seen = <String>{};
    for (final package in _list(metadata['packages'], 'packages')) {
      if (package is! Map<String, dynamic>) {
        throw const FormatException('Invalid Cargo package');
      }
      final id = _string(package['id'], 'package id');
      if (!members.contains(id)) continue;
      final name = _string(package['name'], 'package name');
      final manifest = _string(package['manifest_path'], 'manifest_path');
      final directory = relative(paths.dirname(manifest));
      if (package['source'] != null ||
          paths.basename(manifest) != 'Cargo.toml' ||
          directory == '..' ||
          directory.startsWith('../') ||
          paths.isAbsolute(directory)) {
        throw FormatException('Invalid workspace member manifest: $manifest');
      }
      if (!seen.add(id) ||
          owners.containsKey(directory) ||
          dependents.containsKey(name)) {
        throw FormatException(
          'Ambiguous workspace package: $name at $directory',
        );
      }
      // Cargo target names need not match the filename (explicit [[test]]).
      // Ambiguous or feature-gated roots cannot safely use a single --test.
      final roots = <String, String>{};
      tests[name] = roots;
      for (final target in _list(
        package['targets'] ?? const [],
        'targets of $name',
      )) {
        if (target is! Map<String, dynamic>) {
          throw FormatException('Invalid target of $name');
        }
        if (!_list(target['kind'], 'kind of $name').contains('test')) continue;
        final path = relative(_string(target['src_path'], 'test source'));
        final targetName = _string(target['name'], 'test name');
        final features = _list(
          target['required-features'] ?? const [],
          'required features',
        );
        roots[path] = roots.containsKey(path) || features.isNotEmpty
            ? ''
            : targetName;
      }
      owners[directory] = name;
      dependents[name] = <String>{};
      dependencies[name] = _list(
        package['dependencies'],
        'dependencies of $name',
      );
    }
    if (seen.length != members.length) {
      throw const FormatException(
        'Cargo workspace members do not match packages',
      );
    }

    for (final entry in dependencies.entries) {
      for (final dep in entry.value) {
        if (dep is! Map<String, dynamic>) {
          throw FormatException('Invalid dependency of ${entry.key}');
        }
        final name = _string(dep['name'], 'dependency name');
        if (dep['path'] == null) {
          _string(dep['source'], 'source of $name');
          continue;
        }
        final directory = relative(_string(dep['path'], 'dependency path'));
        // Cargo's name is the package, not its optional rename in this crate.
        // A non-member path is not an edge, even for a namesake.
        final target = owners[directory];
        if (target == null) {
          owners[directory] = null;
        } else if (target != name) {
          throw FormatException('Expected $target at $directory, found $name');
        } else {
          dependents[target]!.add(entry.key);
        }
      }
    }
    return RustGraph._(owners, dependents, tests);
  }

  /// Actual Cargo names accepted by cargo test -p.
  Set<String> get packages => Set.unmodifiable(_dependents.keys);

  /// Finds the deepest owning member, or null for a non-member path.
  String? owner(String repoRelativePath) {
    var path = p.posix.normalize(repoRelativePath.replaceAll('\\', '/'));
    if (repoRelativePath.isEmpty ||
        p.windows.isAbsolute(path) ||
        p.posix.isAbsolute(path) ||
        path == '..' ||
        path.startsWith('../')) {
      return null;
    }
    while (!_owners.containsKey(path)) {
      if (path == '.') return null;
      path = p.posix.dirname(path);
    }
    return _owners[path];
  }

  /// Only the crate's own tests/ is private, not modules like src/tests/.
  bool isIntegrationTest(String package, String path) {
    final dir = _owners.keys.firstWhere((dir) => _owners[dir] == package);
    return p.posix.isWithin(p.posix.join(dir, 'tests'), path);
  }

  /// Select only actual, unambiguous Cargo test roots, never a helper module.
  String? integrationTarget(String package, String path) {
    final name = _tests[package]?[path];
    return name == null || name.isEmpty ? null : name;
  }

  /// Includes the named members and all direct and transitive dependents.
  /// Throws [FormatException] if a seed is not a workspace package name.
  Set<String> affected(Iterable<String> packageNames) {
    final pending = packageNames.toList();
    final result = <String>{};
    while (pending.isNotEmpty) {
      final name = pending.removeLast();
      if (!result.add(name)) continue;
      final next = _dependents[name];
      if (next == null) throw FormatException('Unknown Cargo package: $name');
      pending.addAll(next);
    }
    return result;
  }
}

String _string(Object? value, String field) {
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('Invalid Cargo $field');
  }
  return value;
}

List<dynamic> _list(Object? value, String field) {
  if (value is! List) throw FormatException('Invalid Cargo $field');
  return value;
}
