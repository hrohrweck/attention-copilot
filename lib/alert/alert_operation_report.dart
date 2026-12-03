import 'package:flutter/foundation.dart';

/// The broad category of an alert operation that failed.
enum AlarmFailureReason {
  /// A window could not be created, shown, updated, or closed.
  windowUnavailable,

  /// Audio could not be started, adjusted, or stopped.
  audioUnavailable,

  /// The alarm is already ringing.
  alreadyRinging,

  /// The failure does not fit a more specific category.
  unknown,
}

/// A single failed alert operation, reported with its alarm context.
final class AlertOperationFailure {
  const AlertOperationFailure({
    required this.reason,
    required this.alarmId,
    this.message,
  });

  final AlarmFailureReason reason;
  final String alarmId;
  final String? message;
}

/// Receives failures from asynchronous alert-surface operations.
abstract interface class AlertFailureReporter {
  void report(AlertOperationFailure failure);
}

/// Logs each failure and retains it for diagnostics and tests.
final class LoggingAlertFailureReporter implements AlertFailureReporter {
  final List<AlertOperationFailure> _failures = [];

  /// All reported failures, in reporting order.
  List<AlertOperationFailure> get failures => List.unmodifiable(_failures);

  @override
  void report(AlertOperationFailure failure) {
    _failures.add(failure);
    debugPrint(
      'Alert operation failed: alarm=${failure.alarmId}, '
      'reason=${failure.reason.name}, message=${failure.message ?? 'none'}',
    );
  }
}
