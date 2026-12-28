import 'dart:convert';
import 'dart:io';
import 'dart:math';

Future<Map<String, Object?>?> readSettingsJson(File file, int maxBytes) async {
  if (!await file.exists()) return null;
  if (await file.length() > maxBytes) {
    throw const FormatException('Oversized preferences');
  }
  final json = jsonDecode(await file.readAsString());
  if (json is! Map<String, Object?>) {
    throw const FormatException('Invalid preferences');
  }
  return json;
}

Future<void> writeSettingsJson(File file, Map<String, Object?> value) async {
  await file.parent.create(recursive: true);
  final suffix = Random.secure().nextInt(0x7fffffff);
  final temporary = File('${file.path}.$suffix.tmp');
  try {
    await temporary.writeAsString(jsonEncode(value), flush: true);
    await temporary.rename(file.path);
  } finally {
    if (await temporary.exists()) await temporary.delete();
  }
}
