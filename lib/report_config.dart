/// In-app bug reports go to the ermchatbot `POST /report` endpoint.
class ReportConfig {
  static const String endpoint =
      'https://erm-machine-1.tail834800.ts.net/report';

  /// Second host for queued reports when the primary is down, as a full
  /// `POST /report` URL. Empty disables the fallback. Override with
  /// `--dart-define=ERMCHAT_REPORT_FALLBACK=<url>`.
  static const String fallbackEndpoint = String.fromEnvironment(
    'ERMCHAT_REPORT_FALLBACK',
  );

  /// Optional `X-Report-Secret` gate. It ships in the binary, so it only
  /// filters casual traffic; the server's Twitch token check is the auth.
  static const String secret = String.fromEnvironment('ERMCHAT_REPORT_SECRET');
}
