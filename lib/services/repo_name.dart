/// Derive a display / folder name from a git remote URL.
abstract final class RepoName {
  static final RegExp _safeServerIdPattern = RegExp(
    r'^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}$',
  );

  static final RegExp _windowsReservedDevicePattern = RegExp(
    r'^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\..*)?$',
    caseSensitive: false,
  );

  static final RegExp _scpRepoUrlPattern = RegExp(
    r'^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:[A-Za-z0-9._~/-]+(?:\.git)?$',
  );

  /// Validate that a server ID is a safe single path segment across platforms.
  static bool isValidServerId(String id) {
    if (id.isEmpty || id == '.' || id == '..') return false;
    if (id.endsWith('.') || id.endsWith(' ')) return false;
    for (var i = 0; i < id.length; i++) {
      final code = id.codeUnitAt(i);
      if (code < 32 || code == 127) return false;
      if (code == 0x2F || code == 0x5C || code == 0x3A) {
        return false;
      }
    }
    if (!_safeServerIdPattern.hasMatch(id)) return false;
    if (_windowsReservedDevicePattern.hasMatch(id)) return false;
    return true;
  }

  /// Allowlist `https://`, `ssh://`, or SCP-style `git@<host>:<path>` URLs.
  static bool isValidRepoUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed != raw) return false;
    if (trimmed.startsWith('-')) return false;
    for (var i = 0; i < trimmed.length; i++) {
      final code = trimmed.codeUnitAt(i);
      if (code <= 32 || code == 127) return false;
    }
    if (_scpRepoUrlPattern.hasMatch(trimmed)) {
      final atIndex = trimmed.indexOf('@');
      final colonIndex = trimmed.indexOf(':', atIndex + 1);
      final host = trimmed.substring(atIndex + 1, colonIndex);
      if (host.isEmpty || host.startsWith('-')) return false;
      final pathPart = trimmed.substring(colonIndex + 1);
      if (pathPart.isEmpty || pathPart.startsWith('/')) return false;
      if (pathPart.split('/').any((s) => s == '..')) return false;
      return true;
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return false;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'https' && scheme != 'ssh') return false;
    if (uri.host.isEmpty || uri.host.startsWith('-')) return false;
    if (uri.path.isEmpty || uri.path == '/') return false;
    return true;
  }

  /// `https://github.com/org/foo-bar.git` → `foo-bar`
  /// `git@github.com:org/foo-bar.git` → `foo-bar`
  static String? fromGitUrl(String? raw) {
    if (raw == null) return null;
    var url = raw.trim();
    if (url.isEmpty) return null;

    // git@host:path/repo.git
    final scp = RegExp(r'^git@[^:]+:(.+)$').firstMatch(url);
    if (scp != null) {
      url = scp.group(1)!;
    } else {
      // strip scheme + host for https://...
      final uri = Uri.tryParse(url);
      if (uri != null && uri.path.isNotEmpty) {
        url = uri.path;
      }
    }

    url = url.replaceAll(RegExp(r'\\'), '/');
    url = url.replaceFirst(RegExp(r'^/+'), '');
    url = url.replaceFirst(RegExp(r'/$'), '');
    url = url.replaceFirst(RegExp(r'\.git$', caseSensitive: false), '');
    if (url.isEmpty) return null;

    final segments = url.split('/').where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty) return null;
    return segments.last;
  }

  static String slug(String name) {
    final cleaned = name
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    return cleaned;
  }
}
