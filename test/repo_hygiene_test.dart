import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

Directory _findRepoRoot() {
  var dir = Directory.current.absolute;
  while (true) {
    final pubspec = File(p.join(dir.path, 'pubspec.yaml'));
    if (pubspec.existsSync()) {
      return dir;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) {
      throw StateError(
        'Could not locate repository root from ${Directory.current.path}',
      );
    }
    dir = parent;
  }
}

Map<String, String> _extractTopLevelPermissions(String yamlContent) {
  final lines = yamlContent.replaceAll('\r\n', '\n').split('\n');
  final result = <String, String>{};
  var inTopLevelPermissions = false;

  for (final rawLine in lines) {
    final line = rawLine.trimRight();
    if (line.trim().isEmpty || line.trimLeft().startsWith('#')) {
      continue;
    }

    if (!line.startsWith(' ')) {
      inTopLevelPermissions = line == 'permissions:';
      continue;
    }

    if (inTopLevelPermissions) {
      final match = RegExp(r'^  ([a-zA-Z0-9_-]+):\s*(\S+)\s*$').firstMatch(line);
      if (match != null) {
        result[match.group(1)!] = match.group(2)!;
      }
    }
  }

  return result;
}

Map<String, String> _extractTopLevelConcurrency(String yamlContent) {
  final lines = yamlContent.replaceAll('\r\n', '\n').split('\n');
  final result = <String, String>{};
  var inConcurrency = false;

  for (final rawLine in lines) {
    final line = rawLine.trimRight();
    if (line.trim().isEmpty || line.trimLeft().startsWith('#')) {
      continue;
    }

    if (!line.startsWith(' ')) {
      inConcurrency = line == 'concurrency:';
      continue;
    }

    if (inConcurrency) {
      final match = RegExp(r'^  ([a-zA-Z0-9_-]+):\s*(.+?)\s*$').firstMatch(line);
      if (match != null) {
        result[match.group(1)!] = match.group(2)!;
      }
    }
  }

  return result;
}

Map<String, Map<String, String>> _extractJobPermissions(String yamlContent) {
  final lines = yamlContent.replaceAll('\r\n', '\n').split('\n');
  final jobs = <String, Map<String, String>>{};
  var inJobs = false;
  String? currentJob;
  var inJobPermissions = false;

  for (final rawLine in lines) {
    final line = rawLine.trimRight();
    if (line.trim().isEmpty || line.trimLeft().startsWith('#')) {
      continue;
    }

    if (!line.startsWith(' ')) {
      inJobs = line == 'jobs:';
      currentJob = null;
      inJobPermissions = false;
      continue;
    }

    if (!inJobs) {
      continue;
    }

    final jobMatch = RegExp(r'^  ([a-zA-Z0-9_-]+):\s*$').firstMatch(line);
    if (jobMatch != null) {
      currentJob = jobMatch.group(1)!;
      jobs[currentJob] = <String, String>{};
      inJobPermissions = false;
      continue;
    }

    if (currentJob == null) {
      continue;
    }

    if (RegExp(r'^    [a-zA-Z0-9_-]+:').hasMatch(line)) {
      inJobPermissions = line.trim() == 'permissions:';
      continue;
    }

    if (inJobPermissions) {
      final permMatch = RegExp(
        r'^      ([a-zA-Z0-9_-]+):\s*(\S+)\s*$',
      ).firstMatch(line);
      if (permMatch != null) {
        jobs[currentJob]![permMatch.group(1)!] = permMatch.group(2)!;
      }
    }
  }

  return jobs;
}

void main() {
  final repoRoot = _findRepoRoot();

  group('Repository hygiene', () {
    test('personal HKLM .reg files do not exist at repo root', () {
      const removedRegFiles = <String>[
        'change_cursor_context_menu_to_english.reg',
        'Mona-Medium-Windows-System-Font.reg',
        'Restore-Windows-System-Font.reg',
      ];

      for (final fileName in removedRegFiles) {
        final file = File(p.join(repoRoot.path, fileName));
        expect(
          file.existsSync(),
          isFalse,
          reason: '$fileName should not be present in repo root',
        );
      }

      final rootRegFiles = repoRoot
          .listSync(followLinks: false)
          .whereType<File>()
          .where((f) => p.extension(f.path).toLowerCase() == '.reg')
          .map((f) => p.basename(f.path))
          .toList();
      expect(
        rootRegFiles,
        isEmpty,
        reason: 'No personal .reg files should remain at repo root',
      );
    });

    test('.gitignore ignores .cursor/ and .skill-staging/', () {
      final gitignoreFile = File(p.join(repoRoot.path, '.gitignore'));
      expect(gitignoreFile.existsSync(), isTrue);

      final entries = gitignoreFile
          .readAsLinesSync()
          .map((line) => line.trim())
          .where((line) => line.isNotEmpty && !line.startsWith('#'))
          .toSet();

      expect(entries, contains('.cursor/'));
      expect(entries, contains('.skill-staging/'));
    });

    test('push_build.yml uses least-privilege permissions and safe concurrency', () {
      final workflowFile = File(
        p.join(repoRoot.path, '.github', 'workflows', 'push_build.yml'),
      );
      expect(workflowFile.existsSync(), isTrue);
      final content = workflowFile.readAsStringSync();

      final topPermissions = _extractTopLevelPermissions(content);
      expect(topPermissions['contents'], equals('read'));

      final concurrency = _extractTopLevelConcurrency(content);
      expect(concurrency['cancel-in-progress'], equals('false'));

      final jobPermissions = _extractJobPermissions(content);
      expect(
        jobPermissions.keys,
        containsAll(<String>[
          'version',
          'build_windows',
          'build_linux',
          'upload_release',
          'sync_pubspec_version',
        ]),
      );

      expect(jobPermissions['version']?['contents'], isNot('write'));
      expect(jobPermissions['build_windows']?['contents'], isNot('write'));
      expect(jobPermissions['build_linux']?['contents'], isNot('write'));
      expect(jobPermissions['upload_release']?['contents'], equals('write'));
      expect(
        jobPermissions['sync_pubspec_version']?['contents'],
        equals('write'),
      );
    });

    test('release.yml uses least-privilege permissions and safe concurrency', () {
      final workflowFile = File(
        p.join(repoRoot.path, '.github', 'workflows', 'release.yml'),
      );
      expect(workflowFile.existsSync(), isTrue);
      final content = workflowFile.readAsStringSync();

      final topPermissions = _extractTopLevelPermissions(content);
      expect(topPermissions['contents'], equals('read'));

      final concurrency = _extractTopLevelConcurrency(content);
      expect(concurrency['cancel-in-progress'], isNot('true'));

      final jobPermissions = _extractJobPermissions(content);
      expect(
        jobPermissions.keys,
        containsAll(<String>[
          'build',
          'build_windows_zip_x86_64',
          'build_tar_x86_64',
          'upload_windows',
          'upload_linux_tar_x64',
        ]),
      );

      expect(jobPermissions['build']?['contents'], isNot('write'));
      expect(
        jobPermissions['build_windows_zip_x86_64']?['contents'],
        isNot('write'),
      );
      expect(jobPermissions['build_tar_x86_64']?['contents'], isNot('write'));
      expect(jobPermissions['upload_windows']?['contents'], equals('write'));
      expect(
        jobPermissions['upload_linux_tar_x64']?['contents'],
        equals('write'),
      );
    });
  });
}
