// Copyright 2026 The FlutterWatch Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io' as io;

import '../../src/common.dart';

/// `bin/internal/shared.sh` of this checkout; tests run from its root.
final String _sharedSh = '${io.Directory.current.path}/bin/internal/shared.sh';

/// Keeps this machine's git settings out of the tests.
const _gitEnvironment = <String, String>{
  'GIT_CONFIG_GLOBAL': '/dev/null',
  'GIT_CONFIG_NOSYSTEM': '1',
};

/// Makes a repository in the directory `$1` that stands in for
/// flutter/flutter on GitHub.
///
/// It has four commits: 3.50.0, which has a second tag; 3.50.4, whose tag is
/// annotated; 3.51.0-0.1.pre; and the tip of `master`, which has no tag.
const _makeFlutterRepo = r'''
set -e
git init --quiet --initial-branch=master "$1"
cd "$1"
git config user.name Test
git config user.email test@example.com
mkdir bin
cat > bin/flutter <<'END'
#!/bin/bash
# Leaves the stamp that the real tool leaves once it has set itself up.
cd "$(dirname "$0")"
mkdir -p cache
echo "$(git rev-parse HEAD):" > cache/flutter_tools.stamp
END
chmod +x bin/flutter
git add bin/flutter
git commit --quiet --message=3.50.0
git tag 3.50.0
git tag 3.50.0-0.4.pre
git commit --quiet --message=3.50.4 --allow-empty
git tag --annotate --message=3.50.4 3.50.4
git commit --quiet --message=3.51.0-0.1.pre --allow-empty
git tag 3.51.0-0.1.pre
git commit --quiet --message='After 3.51.0-0.1.pre' --allow-empty
''';

void main() {
  late io.Directory root;

  setUp(() {
    root = io.Directory(
      io.Directory.systemTemp.createTempSync('watchos_wrapper_test.').resolveSymbolicLinksSync(),
    );
    io.Directory('${root.path}/bin').createSync();
  });

  tearDown(() {
    root.deleteSync(recursive: true);
  });

  /// Writes an executable script at [path] under the root.
  void script(String path, String body) {
    final file = io.File('${root.path}/$path')
      ..createSync(recursive: true)
      ..writeAsStringSync('#!/bin/bash\n$body\n');
    io.Process.runSync('chmod', <String>['+x', file.path]);
  }

  /// Sources the wrapper's shared.sh for a clone at the root, and runs
  /// [function] from it in [workingDirectory]. Flutter comes from the
  /// repository at [flutterRepo].
  io.ProcessResult run(String function, {String flutterRepo = 'none', String? workingDirectory}) =>
      io.Process.runSync(
        'bash',
        <String>[
          '-c',
          r'set -e; BIN_DIR="$1"; source "$2"; FLUTTER_REPO="$4"; "$3"',
          'bash',
          '${root.path}/bin',
          _sharedSh,
          function,
          flutterRepo,
        ],
        workingDirectory: workingDirectory,
        environment: _gitEnvironment,
      );

  group('update_flutter', () {
    late io.Directory flutterRepo;

    setUpAll(() {
      flutterRepo = io.Directory.systemTemp.createTempSync('watchos_wrapper_flutter_repo.');
      final io.ProcessResult result = io.Process.runSync('bash', <String>[
        '-c',
        _makeFlutterRepo,
        'bash',
        flutterRepo.path,
      ], environment: _gitEnvironment);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    });

    tearDownAll(() {
      flutterRepo.deleteSync(recursive: true);
    });

    /// The lines git prints for [arguments] in [directory].
    List<String> git(String directory, List<String> arguments) {
      final io.ProcessResult result = io.Process.runSync(
        'git',
        arguments,
        workingDirectory: directory,
        environment: _gitEnvironment,
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      return LineSplitter.split(result.stdout as String).toList();
    }

    /// The commit [name], a tag or a branch, stands for.
    String commit(String name) =>
        git(flutterRepo.path, <String>['rev-parse', '$name^{commit}']).single;

    /// Pins the commit [name] stands for, and brings the checkout to it.
    io.ProcessResult update(String name, {String? url, String? workingDirectory}) {
      io.File('${root.path}/bin/internal/flutter.version')
        ..createSync(recursive: true)
        ..writeAsStringSync('${commit(name)}\n');
      return run(
        'update_flutter',
        flutterRepo: url ?? 'file://${flutterRepo.path}',
        workingDirectory: workingDirectory,
      );
    }

    /// Expects a checkout that is at the commit [name] stands for, was set up
    /// there, holds [tags], and has downloaded [commits] in all.
    void expectCheckout(String name, {required List<String> tags, required List<String> commits}) {
      final flutter = '${root.path}/flutter';
      expect(git(flutter, <String>['rev-parse', 'HEAD']), <String>[commit(name)]);
      expect(
        io.File('$flutter/bin/cache/flutter_tools.stamp').readAsStringSync(),
        '${commit(name)}:\n',
      );
      expect(git(flutter, <String>['tag']), tags);
      expect(
        git(flutter, <String>[
          'cat-file',
          '--batch-all-objects',
          '--batch-check=%(objecttype) %(objectname)',
        ]).where((String object) => object.startsWith('commit ')),
        unorderedEquals(<String>[for (final String name in commits) 'commit ${commit(name)}']),
      );
    }

    test('a first run downloads the pinned commit with its tags and nothing else', () {
      final io.ProcessResult result = update('3.50.0');

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout, isEmpty);
      expect(LineSplitter.split(result.stderr as String), <String>[
        'Setting up flutter-watchos (first run)...',
        'Downloading Flutter SDK source...',
        'Bootstrapping Flutter SDK (one-time setup, this may take a few minutes)...',
      ]);
      expectCheckout(
        '3.50.0',
        tags: <String>['3.50.0', '3.50.0-0.4.pre'],
        commits: <String>['3.50.0'],
      );
      // Where Flutter reads the URL of its repository.
      expect(git('${root.path}/flutter', <String>['remote', 'get-url', 'origin']), <String>[
        'file://${flutterRepo.path}',
      ]);
    });

    test('a first run ignores the git settings of the app it is run in', () {
      final app = '${root.path}/app';
      git(root.path, <String>['init', '--quiet', app]);
      git(app, <String>[
        'config',
        'url.file:///unreachable.insteadOf',
        'file://${flutterRepo.path}',
      ]);
      final io.ProcessResult result = update('3.50.0', workingDirectory: app);

      expect(result.exitCode, 0, reason: '${result.stderr}');
    });

    test('a later run at the pin needs no network', () {
      expect(update('3.50.0').exitCode, 0);
      final io.ProcessResult again = update('3.50.0', url: 'file://${root.path}/unreachable');

      expect(again.exitCode, 0, reason: '${again.stderr}');
      expect(again.stderr, isEmpty);
    });

    test('a first run without network fails and leaves no checkout behind', () {
      final io.ProcessResult result = update('3.50.0', url: 'file://${root.path}/unreachable');

      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('unreachable'));
      expect(io.Directory('${root.path}/flutter').existsSync(), isFalse);
    });

    test('a checkout moves to a new pin and downloads only that', () {
      expect(update('3.50.0').exitCode, 0);
      final io.ProcessResult result = update('3.50.4');

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expectCheckout(
        '3.50.4',
        tags: <String>['3.50.0', '3.50.0-0.4.pre', '3.50.4'],
        commits: <String>['3.50.0', '3.50.4'],
      );
    });

    test('a checkout with every tag moves to a new pin', () {
      // What flutter-watchos 0.2.0 and older set up.
      final url = 'file://${flutterRepo.path}';
      final flutter = '${root.path}/flutter';
      git(root.path, <String>['clone', '--depth=1', '--quiet', url, flutter]);
      git(flutter, <String>['fetch', '--depth=1', '--quiet', '--tags', url, commit('3.50.0')]);
      git(flutter, <String>['checkout', '--quiet', 'FETCH_HEAD']);
      final io.ProcessResult result = update('3.50.4');

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expectCheckout(
        '3.50.4',
        tags: <String>['3.50.0', '3.50.0-0.4.pre', '3.50.4', '3.51.0-0.1.pre'],
        commits: <String>['3.50.0', '3.50.4', '3.51.0-0.1.pre', 'master'],
      );
    });

    test('a pinned commit without a tag comes with the newest tag', () {
      final io.ProcessResult result = update('master');

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expectCheckout(
        'master',
        tags: <String>['3.51.0-0.1.pre'],
        commits: <String>['3.51.0-0.1.pre', 'master'],
      );
    });

    test('a download drops the snapshot, which another Flutter SDK compiled', () {
      final snapshot = io.File('${root.path}/bin/cache/flutter-watchos.snapshot');
      // A first run, a new pin, and a run at that pin.
      for (final (String name, bool kept) in <(String, bool)>[
        ('3.50.0', false),
        ('3.50.4', false),
        ('3.50.4', true),
      ]) {
        snapshot.createSync(recursive: true);
        expect(update(name).exitCode, 0);
        expect(snapshot.existsSync(), kept);
      }
    });
  });

  group('setup_proxy_root', () {
    /// Where the link at [path] under proxy_root points.
    String link(String path) => io.Link('${root.path}/proxy_root/$path').targetSync();

    test('links the five entries an IDE reads', () {
      final io.ProcessResult result = run('setup_proxy_root');

      expect(result.exitCode, 0, reason: '${result.stderr}');
      final flutter = '${root.path}/flutter';
      expect(link('packages'), '$flutter/packages');
      expect(link('bin/dart'), '$flutter/bin/cache/dart-sdk/bin/dart');
      expect(link('bin/cache/dart-sdk'), '$flutter/bin/cache/dart-sdk');
      expect(link('bin/cache/flutter.version.json'), '$flutter/bin/cache/flutter.version.json');
      final String proxy = io.File('${root.path}/proxy_root/bin/flutter').readAsStringSync();
      expect(proxy, contains('exec "${root.path}/bin/flutter-watchos" "\$@"'));
    });

    test('a second run replaces the links instead of nesting them', () {
      io.Directory('${root.path}/flutter/bin/cache/dart-sdk/bin').createSync(recursive: true);

      expect(run('setup_proxy_root').exitCode, 0);
      final io.ProcessResult again = run('setup_proxy_root');

      expect(again.exitCode, 0, reason: '${again.stderr}');
      expect(link('bin/cache/dart-sdk'), '${root.path}/flutter/bin/cache/dart-sdk');
      // With a plain `ln -sf`, the second link lands inside the SDK.
      expect(io.Link('${root.path}/flutter/bin/cache/dart-sdk/dart-sdk').existsSync(), isFalse);
    });
  });

  group('update_flutter_watchos', () {
    setUp(() {
      io.File('${root.path}/pubspec.yaml').writeAsStringSync('name: flutter_watchos\n');
      io.File('${root.path}/pubspec.lock').writeAsStringSync('packages: {}\n');
      io.File('${root.path}/bin/flutter_watchos.dart').writeAsStringSync('void main() {}\n');
      // A stale stamp: the snapshot is rebuilt.
      io.Directory('${root.path}/bin/cache').createSync();
      io.File('${root.path}/bin/cache/flutter-watchos.stamp').writeAsStringSync('stale\n');
      // The pinned SDK's tools print on stdout, as pub and dart do.
      script(
        'flutter/bin/flutter',
        'echo "Resolving dependencies..."\n'
            'mkdir -p .dart_tool && echo "{}" > .dart_tool/package_config.json',
      );
      script(
        'flutter/bin/cache/dart-sdk/bin/dart',
        'echo "Compiling..."\n'
            'for arg in "\$@"; do\n'
            '  case "\$arg" in --snapshot=*) touch "\${arg#--snapshot=}";; esac\n'
            'done',
      );
    });

    test('prints its progress on stderr, none on stdout', () {
      final io.ProcessResult result = run('update_flutter_watchos');

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout, isEmpty);
      expect(result.stderr, contains('Running pub get...'));
      expect(result.stderr, contains('Resolving dependencies...'));
      expect(result.stderr, contains('Compiling flutter-watchos...'));
      expect(io.File('${root.path}/bin/cache/flutter-watchos.snapshot').existsSync(), isTrue);
      expect(
        io.File('${root.path}/bin/cache/flutter-watchos.stamp').readAsStringSync(),
        isNot('stale\n'),
      );
    });

    test('a failing pub get still exits non-zero with its error on stderr', () {
      script('flutter/bin/flutter', 'echo "network down"; exit 1');

      final io.ProcessResult result = run('update_flutter_watchos');

      expect(result.exitCode, isNot(0));
      expect(result.stdout, isEmpty);
      expect(result.stderr, contains('Unable to resolve flutter-watchos dependencies'));
    });
  });
}
