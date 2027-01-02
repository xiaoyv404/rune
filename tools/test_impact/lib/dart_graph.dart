import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:path/path.dart' as p;

/// Reverse Dart dependencies for a single snapshot of the Rune repository.
class DartGraph {
  final _dependents = <String, Set<String>>{};

  /// Parses repository-relative POSIX paths and their source text.
  ///
  /// Throws [FormatException] for invalid syntax or unresolved local references
  /// so the planner can fall back to a full run rather than miss a test.
  DartGraph(Map<String, String> sources) {
    final libraries = <String, Set<String>>{};
    final namedParts = <String, String>{};

    for (final entry in sources.entries) {
      final file = entry.key;
      final parsed = parseString(
        content: entry.value,
        path: file,
        throwIfDiagnostics: false,
      );
      if (parsed.errors.isNotEmpty) {
        final error = parsed.errors.first;
        final location = parsed.lineInfo.getLocation(error.offset);
        throw FormatException('$file:$location: ${error.message}');
      }

      void reference(StringLiteral literal, {bool part = false}) {
        final target = _resolve(file, literal.stringValue);
        if (target == null) return;
        if (!sources.containsKey(target)) {
          // Rinf and Flutter localization outputs are absent in clean checkouts.
          if (target.startsWith('lib/bindings/') ||
              target.startsWith('lib/l10n/')) {
            return;
          }
          throw FormatException('$file: missing local dependency $target');
        }
        _link(file, target, part: part);
      }

      for (final directive in parsed.unit.directives) {
        switch (directive) {
          case NamespaceDirective():
            reference(directive.uri);
            // Selection must cover every target platform, not just this host.
            for (final condition in directive.configurations) {
              reference(condition.uri);
            }
          case PartDirective():
            reference(directive.uri, part: true);
          case PartOfDirective(:final uri?):
            reference(uri, part: true);
          case PartOfDirective():
            namedParts[file] = directive.libraryName!.toSource();
          case LibraryDirective(:final name):
            if (name != null) {
              libraries.putIfAbsent(name.toSource(), () => {}).add(file);
            }
        }
      }
    }

    for (final part in namedParts.entries) {
      final owners = libraries[part.value];
      if (owners == null) {
        throw FormatException('${part.key}: unknown library ${part.value}');
      }
      for (final owner in owners) {
        _link(part.key, owner, part: true);
      }
    }
  }

  void _link(String file, String target, {required bool part}) {
    _dependents.putIfAbsent(target, () => {}).add(file);
    // A part and its owner form one library, sharing declarations/imports.
    if (part) _dependents.putIfAbsent(file, () => {}).add(target);
  }

  /// Files one import, export or part edge away from [path].
  Iterable<String> directDependents(String path) =>
      _dependents[path] ?? const <String>{};

  /// Returns [paths] and their transitive dependents, including cycles once.
  Set<String> affected(Iterable<String> paths) {
    final seen = paths.toSet();
    final pending = seen.toList();
    while (pending.isNotEmpty) {
      final file = pending.removeLast();
      for (final dependent in directDependents(file)) {
        if (seen.add(dependent)) pending.add(dependent);
      }
    }
    return seen;
  }

  static String? _resolve(String file, String? value) {
    if (value == null || value.isEmpty || value.contains(r'\')) {
      throw FormatException('$file: invalid Dart URI $value');
    }
    final uri = Uri.parse(value);
    if (uri.hasAuthority ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.path.startsWith('/')) {
      throw FormatException('$file: unsupported Dart URI $value');
    }
    if (uri.scheme == 'dart') return null;
    final segments = uri.pathSegments;
    if (segments.any((segment) => segment.contains('/'))) {
      throw FormatException('$file: invalid Dart URI $value');
    }
    if (uri.scheme == 'package') {
      if (segments.length < 2 || segments.first == '..') {
        throw FormatException('$file: malformed package URI $value');
      }
      if (segments.first != 'rune') return null;
      return p.posix.joinAll(['lib', ...segments.skip(1)]);
    }
    if (uri.hasScheme) {
      throw FormatException('$file: unsupported Dart URI $value');
    }
    return p.posix.normalize(
      p.posix.joinAll([p.posix.dirname(file), ...segments]),
    );
  }
}
