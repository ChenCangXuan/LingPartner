/// Separate a short subject from instructions, without splitting decimal
/// values or file extensions. The edit field and search keep the source.
String desktopWorkHeading(String source) {
  final text = source.trim();
  final stop = RegExp(r'[。！？!\r\n]|[.?](?=\s|$|[\u3400-\u9fff])')
      .firstMatch(text);
  if (stop == null) return text;
  final first = text.substring(0, stop.start).trim();
  return first.isEmpty ? text : first;
}
