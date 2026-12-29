part of 'app_toast.dart';

enum ToastType { success, warning, error, hint, info }

class ToastRecord {
  final String id;
  final String message;
  final ToastType type;
  final DateTime timestamp;
  final String? actionLabel;
  final String? actionKey;
  bool isRead;

  ToastRecord({
    required this.id,
    required this.message,
    required this.type,
    required this.timestamp,
    this.actionLabel,
    this.actionKey,
    this.isRead = false,
  });
}
