final _ansi = RegExp(r'\x1B\[[0-9;?]*[ -/]*[@-~]');

/// Strips ANSI escape sequences (空分助手 and node colour their output).
String stripAnsi(String line) => line.replaceAll(_ansi, '');
