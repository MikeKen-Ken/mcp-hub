/// Built-in Hub MCP (Streamable HTTP) conventions.
abstract final class HubMcpConstants {
  static const serverKey = 'hubMCP';
  static const defaultPort = 18766;
  static const host = '127.0.0.1';
  static const path = '/mcp';
  static const implementationName = 'mcp-hub';
  static const implementationVersion = '0.1.0';

  static String endpointUrl([int port = defaultPort]) =>
      'http://$host:$port$path';
}

/// Allowlist validator for Git repository URLs accepted by Hub / MCP tools.
abstract final class RepoUrlValidator {
  static final RegExp _scpPattern = RegExp(
    r'^git@([A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?):([^\s]+)$',
  );
  static final RegExp _controlOrWhitespace = RegExp(r'[\s\x00-\x1F\x7F]');

  static bool isValid(String? raw) {
    try {
      validate(raw);
      return true;
    } on FormatException {
      return false;
    }
  }

  /// Validates [raw] against the safe Git remote URL allowlist (`https://`,
  /// `ssh://`, or SCP-style `git@host:path`) and returns the trimmed URL.
  static String validate(String? raw) {
    if (raw == null) {
      throw const FormatException('repoUrl cannot be empty');
    }
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('repoUrl cannot be empty');
    }
    if (trimmed.startsWith('-')) {
      throw const FormatException('repoUrl cannot start with "-"');
    }
    if (_controlOrWhitespace.hasMatch(trimmed)) {
      throw const FormatException(
        'repoUrl cannot contain whitespace or control characters',
      );
    }

    final lower = trimmed.toLowerCase();
    if (lower.startsWith('file:') ||
        lower.startsWith('http:') ||
        lower.startsWith('ext::') ||
        lower.startsWith('fd::')) {
      throw FormatException('Unsupported or unsafe repoUrl scheme: $trimmed');
    }

    if (lower.startsWith('https://') || lower.startsWith('ssh://')) {
      final uri = Uri.tryParse(trimmed);
      if (uri == null ||
          (uri.scheme != 'https' && uri.scheme != 'ssh') ||
          uri.host.isEmpty ||
          uri.host.startsWith('-') ||
          uri.userInfo.startsWith('-') ||
          !uri.pathSegments.any((segment) => segment.isNotEmpty)) {
        throw FormatException('Invalid repoUrl: $trimmed');
      }
      return trimmed;
    }

    final scpMatch = _scpPattern.firstMatch(trimmed);
    if (scpMatch != null) {
      final path = scpMatch.group(2)!;
      if (path.startsWith('-') || path.startsWith('/')) {
        throw FormatException('Invalid SCP repoUrl path: $trimmed');
      }
      return trimmed;
    }

    throw FormatException(
      'repoUrl must use https://, ssh://, or git@host:path: $trimmed',
    );
  }
}

