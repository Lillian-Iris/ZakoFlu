/// Error raised by [KikoeruApiService] when a server request fails.
///
/// Kept in the model layer so UI helpers and tests can classify API failures
/// without importing the service implementation.
class KikoeruApiException implements Exception {
  final String message;
  final Object? originalError;

  const KikoeruApiException(this.message, [this.originalError]);

  @override
  String toString() => 'KikoeruApiException: $message';
}
