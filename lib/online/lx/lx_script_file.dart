import 'dart:typed_data';

/// Script source is a document, not one broker message. Keep this cap in sync
/// with ScriptTransfer.MAX_BYTES and kLxScriptBytes in the isolated runners.
const lxScriptLimitMiB = 8;
const lxScriptLimit = lxScriptLimitMiB * 1024 * 1024;

enum LxScriptFileError implements Exception {
  tooLarge,
  wrongExtension,
  empty,
  unreadable;

  String get message => switch (this) {
    tooLarge => '音源脚本超过 $lxScriptLimitMiB MiB，请选择更小的 .js 文件。',
    wrongExtension => '请选择 .js 格式的音源文件。',
    empty => '所选音源文件为空。',
    unreadable => '无法读取音源文件，请检查文件权限或重新选择。',
  };
}

void checkLxScriptSize(int length) {
  if (length > lxScriptLimit) throw LxScriptFileError.tooLarge;
  if (length == 0) throw LxScriptFileError.empty;
}

/// Enforce the actual byte count, even when the picker has no size metadata.
Future<Uint8List> readLxScript(Stream<List<int>> input) async {
  // A stream may reuse a mutable chunk after the consumer advances.
  final bytes = BytesBuilder();
  await for (final part in input) {
    if (part.length > lxScriptLimit - bytes.length) {
      throw LxScriptFileError.tooLarge;
    }
    bytes.add(part);
  }
  checkLxScriptSize(bytes.length);
  return bytes.takeBytes();
}
