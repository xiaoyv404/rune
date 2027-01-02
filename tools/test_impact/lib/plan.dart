import 'dart:collection';

import 'dart_graph.dart';
import 'repository.dart';
import 'rust_graph.dart';

/// A selection is either the complete suite or an explained set of targets.
class Selection {
  final reasons = SplayTreeMap<String, String>();
  String? fullReason;
  bool get full => fullReason != null;
  bool get selected => full || reasons.isNotEmpty;

  void all(String reason) => fullReason ??= reason;
  void add(String target, String reason) =>
      reasons.putIfAbsent(target, () => reason);

  Map<String, Object?> toJson() => full
      ? {'all': true, 'reason': fullReason}
      : {'all': false, 'targets': reasons};
}

/// Packages without a target restriction run in full. A source change always
/// dominates a test-only change, regardless of which path sorted first.
class RustSelection extends Selection {
  final _targets = SplayTreeMap<String, Set<String>>();

  /// Names for repeated --test flags, or empty for the whole package.
  Iterable<String> testsFor(String package) =>
      _targets[package] ?? const <String>{};

  /// Restrict a package to a Cargo integration target unless already widened.
  void addTest(String package, String name, String path) {
    if (full ||
        (reasons.containsKey(package) && !_targets.containsKey(package))) {
      return;
    }
    _targets.putIfAbsent(package, () => SplayTreeSet<String>()).add(name);
    super.add(package, 'Cargo integration test: $path');
  }

  @override
  void add(String target, String reason) {
    if (_targets.remove(target) != null) reasons.remove(target);
    super.add(target, reason);
  }

  @override
  void all(String reason) {
    _targets.clear();
    super.all(reason);
  }

  @override
  Map<String, Object?> toJson() => {
    ...super.toJson(),
    if (_targets.isNotEmpty)
      'tests': _targets.map((k, v) => MapEntry(k, v.toList())),
  };
}

/// Run edited tests and one-hop consumers before the remaining Flutter files.
class FlutterSelection extends Selection {
  final _changed = SplayTreeSet<String>();
  final _direct = SplayTreeSet<String>();

  /// First batch, in submission order. A test can only appear once.
  Iterable<String> get priority => _changed.followedBy(_direct);

  /// All other selected files, including any added by broad fan-out.
  Iterable<String> get remaining => reasons.keys.where(
    (file) => !_changed.contains(file) && !_direct.contains(file),
  );

  /// Promote a weaker match even when an earlier edit selected the same test.
  void prioritize(String test, String path) {
    if (full) return;
    if (test == path) {
      _direct.remove(test);
      _changed.add(test);
      reasons[test] = 'Changed test: $path';
    } else if (!_changed.contains(test) && _direct.add(test)) {
      reasons[test] = 'Direct Dart dependency: $path';
    }
  }

  @override
  void all(String reason) {
    _changed.clear();
    _direct.clear();
    super.all(reason);
  }

  /// Fan-out is not a graph failure: retain the first batch and expand the rest.
  void widen(Iterable<String> inventory) {
    const reason = 'At least 60% of Flutter files selected';
    if (priority.isNotEmpty) {
      for (final file in inventory) {
        add(file, reason);
      }
    }
    super.all(reason);
  }

  @override
  Map<String, Object?> toJson() => {
    ...super.toJson(),
    if (priority.isNotEmpty)
      'priority': {'changed': _changed.toList(), 'direct': _direct.toList()},
  };
}

/// Only Cargo and Flutter behavior tests are executable in this first version.
/// Device/fixture-dependent checks are reported separately, never as passed.
class Plan {
  final rust = RustSelection();
  final flutter = FlutterSelection();
  final e2e = Selection();
  final manual = SplayTreeSet<String>();

  void all(String reason) {
    rust.all(reason);
    flutter.all(reason);
    e2e.all(reason);
  }

  Map<String, Object> toJson() => {
    'rust': rust.toJson(),
    'flutter': flutter.toJson(),
    'e2eManual': e2e.toJson(),
    'otherManual': manual.toList(),
  };
}

/// Supplement imports with runtime relationships not visible in a Dart AST.
const _domains = {
  'playback': [
    'playback',
    'queue',
    'seek_',
    'controller_',
    'progress_bar',
    'stopped_seek',
  ],
  'library': [
    'library',
    'scan_',
    'collection_',
    'history_',
    'playlist',
    'search_',
  ],
  'visualizer': [
    'visualizer',
    'shader',
    'spectrum_',
    'gradient_',
    'lens_flare',
  ],
  'sync': ['sync', 'offline_', 'peer_', 'library_'],
};

/// Classify every path independently: one well-covered edit must not mask a
/// second, unmapped edit. Graphs are lazy so docs and full runs need no AST.
Plan selectTests(Set<String> changes, Repository repo, {Diff? diff}) {
  final plan = Plan();
  late final files = repo.dartFiles();
  late final tests = files
      .where(
        (p) =>
            p.endsWith('_test.dart') &&
            (p.startsWith('lib/test/') ||
                p.startsWith('test/') ||
                p.startsWith('integration_test/')),
      )
      .toSet();
  late final List<DartGraph> graphs = repo.graphs(files, diff);
  late final RustGraph rust = repo.rustGraph();

  bool select(Iterable<String> paths, String reason, {String? source}) {
    final direct = {
      if (source != null)
        for (final graph in graphs) ...graph.directDependents(source),
    };
    var local = false;
    for (final test in paths.where(tests.contains)) {
      if (test.startsWith('integration_test/')) {
        plan.e2e.add(
          test,
          source == null ? reason : 'Dart dependency: $source',
        );
      } else {
        local = true;
        if (source != null && (test == source || direct.contains(test))) {
          plan.flutter.prioritize(test, source);
        } else {
          plan.flutter.add(test, reason);
        }
      }
    }
    return local;
  }

  void domain(String name, String path) {
    final keywords = _domains[name]!;
    if (!select(
      tests.where((file) => keywords.any(file.contains)),
      '$name: $path',
    )) {
      plan.flutter.all('No tests for $name: $path');
    }
  }

  for (final path in changes.toList()..sort()) {
    if (path == 'README.md' ||
        (path.startsWith('documents/') && path.endsWith('.md'))) {
      continue;
    }
    if (isAppDart(path)) {
      if (plan.flutter.full && plan.e2e.full) continue;
      final affected = {
        for (final graph in graphs) ...graph.affected([path]),
      };
      final hasTests = select(
        affected,
        'Transitive Dart dependency: $path',
        source: path,
      );
      if (path.startsWith('integration_test/')) {
        if (!affected.any(
          (f) => tests.contains(f) && f.startsWith('integration_test/'),
        )) {
          plan.e2e.all('Unmapped integration change: $path');
        }
      } else if (!hasTests) {
        plan.flutter.all('No reachable Flutter tests: $path');
      }
      if (path == 'lib/providers/status.dart' ||
          path == 'lib/providers/playback_controller.dart') {
        domain('playback', path);
      }
      continue;
    }
    if (path.endsWith('.rs') && !path.endsWith('/build.rs')) {
      if (plan.rust.full && plan.flutter.full && plan.e2e.full) continue;
      final owner = rust.owner(path);
      if (owner == null) {
        plan.all('Outside Cargo workspace: $path');
        plan.manual.add('Check non-workspace Rust code: $path');
        continue;
      }
      if (rust.isIntegrationTest(owner, path)) {
        final target = rust.integrationTarget(owner, path);
        if (target != null) {
          plan.rust.addTest(owner, target, path);
        } else {
          // Helpers can be included from other packages via #[path], e.g.
          // database/tests includes fixtures from sync-orm and chart_analyzer.
          for (final package in rust.affected([owner])) {
            plan.rust.add(package, 'Shared or removed Cargo test: $path');
          }
        }
        continue;
      }
      final closure = rust.affected([owner]);
      for (final name in closure) {
        plan.rust.add(name, 'Cargo dependency: $path');
      }
      // The generated Rinf bindings are intentionally not in Git. Widen the
      // Flutter side for unknown contracts rather than treating them as leaves.
      if (path.startsWith('native/hub/src/messages/') || owner == 'requests') {
        plan.flutter.all('Rinf contract: $path');
        plan.e2e.all('Rinf contract: $path');
      } else if (closure.contains('hub')) {
        switch (owner) {
          case 'playback':
            domain('playback', path);
            domain('visualizer', path);
          case 'visualizer' || 'visualizer-gl':
            domain('visualizer', path);
          case 'database' || 'sync' || 'sync-orm':
            domain('library', path);
            domain('sync', path);
          default:
            plan.flutter.all('Unmapped Hub dependency: $path');
            plan.e2e.all('Unmapped Hub dependency: $path');
        }
      }
      continue;
    }
    if (path.startsWith('lib/shaders/')) {
      if (plan.rust.full && plan.flutter.full && plan.e2e.full) continue;
      // visualizer checks shader indices; visualizer-gl embeds GLSL in Rust.
      for (final name in rust.affected(['visualizer', 'visualizer-gl'])) {
        plan.rust.add(name, 'Shared shader: $path');
      }
      domain('visualizer', path);
      continue;
    }
    if (path == 'pubspec.yaml') {
      plan.rust.add('hub', 'Hub reads the app version from $path');
    }
    // Root assets are shared with Rust (e.g. include_bytes! audio fixtures),
    // so leave them to the full fallback rather than treating them as Dart.
    if (path.startsWith('lib/') ||
        path.startsWith('test/') ||
        path.startsWith('integration_test/') ||
        const {
          'pubspec.yaml',
          'pubspec.lock',
          '.flutter-version',
          'l10n.yaml',
        }.contains(path)) {
      plan.flutter.all('Flutter configuration or resource: $path');
      plan.e2e.all('Flutter configuration or resource: $path');
      continue;
    }
    plan.all('Global or unclassified change: $path');
    final top = path.split('/').first;
    if (const {
      'android',
      'ios',
      'macos',
      'linux',
      'windows',
      'packages',
      'scripts',
      'tools',
    }.contains(top)) {
      plan.manual.add('Check $top separately');
    }
  }
  // Only widen, never use these thresholds to discard a selected target.
  late final inventory = tests.where((p) => !p.startsWith('integration_test/'));
  if (!plan.flutter.full &&
      plan.flutter.selected &&
      plan.flutter.reasons.length >= 0.60 * inventory.length) {
    plan.flutter.widen(inventory);
  }
  if (!plan.rust.full &&
      plan.rust.selected &&
      plan.rust.reasons.length >= 0.70 * rust.packages.length) {
    plan.rust.all('At least 70% of Cargo packages selected');
  }
  return plan;
}
