import '../../data/db/databases.dart';

typedef DesktopSampleResult = ({
  bool ok,
  int tasks,
  int records,
  int assignments,
});
typedef DesktopSampleChange = Future<DesktopSampleResult> Function(bool inject);
typedef DesktopSampleFactory = DesktopSampleChange Function({
  required TaskDatabase tasks,
  required RecordsDatabase records,
  required PartnerDatabase partner,
  required Future<String> Function(String) readSampleAsset,
});

/// Only the owner's Windows entry point installs the sample-data factory.
/// No sample data or personal provider implementation is required by the host.
abstract final class DesktopSamples {
  static DesktopSampleFactory? create;
}
