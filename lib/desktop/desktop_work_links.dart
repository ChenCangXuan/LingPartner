part of 'desktop_works_page.dart';

/// Optional connections resolved by work ID, never by title or workspace.
@immutable
class DesktopWorkLinks {
  const DesktopWorkLinks({
    this.threads = const [],
    this.leadName,
    this.leadId,
    this.onChangeLead,
    this.onDiscuss,
    this.onDecide,
    this.onOpenResults,
    this.resultNames = const [],
    this.readResult,
    this.versions = const [],
    this.workspace,
    this.runError,
    this.onRun,
    this.onAdopt,
    this.onPractices,
    this.onNewThread,
  });
  final List<WorkThread> threads;

  /// Display names of verified files for this revision, never local paths.
  final List<String> resultNames;
  final DesktopWorkCall? readResult;

  /// Historical entries are requirements, with no current-file handles.
  final List<DesktopWorkVersion> versions;
  final String? leadName;
  final String? leadId;
  final VoidCallback? onChangeLead;
  final VoidCallback? onDiscuss;
  final VoidCallback? onDecide;
  final VoidCallback? onOpenResults, onRun, onAdopt, onPractices;
  final String? workspace, runError;
  final Future<String?> Function()? onNewThread;
}

typedef DesktopWorkVersion = ({int number, int created, String request});
