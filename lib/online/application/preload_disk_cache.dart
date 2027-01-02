import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../audio/controlled_encoded.dart';
import '../../audio/controlled_pcm.dart';
import '../domain/playback_source.dart';

/// Session-only storage for the checked next-track representation. It never
/// indexes URLs and never deletes media files, downloads or an adopted entry.
final class PreloadDiskCache extends ChangeNotifier {
  PreloadDiskCache(
    this.directory, {
    Future<void> Function(RandomAccessFile, Uint8List)? writeChunk,
  }) : _writeChunk = writeChunk ?? _writeAll;

  final Future<void> Function(RandomAccessFile, Uint8List) _writeChunk;

  static Future<void> _writeAll(RandomAccessFile file, Uint8List bytes) async {
    await file.writeFrom(bytes);
  }

  final Future<Directory> Function() directory;
  final _entries = <CachedPreloadInput>{};
  static final _fileName = RegExp(r'^next-[0-9a-f]{32}\.part$');
  Future<Directory>? _opening;
  Directory? _root;
  RandomAccessFile? _lock;
  Future<void>? _clearing;
  Future<void>? _closing;
  bool _closed = false;

  bool get isClearing => _clearing != null;
  int get bytes => _entries.fold(0, (total, entry) => total + entry._written);
  int get _reserved =>
      _entries.fold(0, (total, entry) => total + entry._budget);

  // LX Music X reserves room for current playback and never fills more than
  // 64 MiB for a single next track, even with a much larger cache setting.
  static int trackBudget(int capacityBytes) =>
      min(64 * 1024 * 1024, capacityBytes ~/ 2);

  ControlledOnlineStream wrap(ControlledOnlineStream stream, int limit) {
    final input = stream.input;
    if (_closed ||
        isClearing ||
        stream.owner.cancelled ||
        input is! ControlledEncodedInput ||
        input.size <= 0) {
      return stream;
    }
    final budget = min(input.size, min(trackBudget(limit), limit - _reserved));
    if (budget <= 0) return stream;
    final entry = CachedPreloadInput._(this, input, stream.owner, budget);
    _entries.add(entry);
    entry._filled = entry._fill();
    return ControlledOnlineStream(
      uri: stream.uri,
      sourceId: stream.sourceId,
      requestedQuality: stream.requestedQuality,
      reportedQuality: stream.reportedQuality,
      effectiveQuality: stream.effectiveQuality,
      accountStandardOnly: stream.accountStandardOnly,
      media: stream.media,
      input: entry,
      owner: stream.owner,
      requireSeekable: stream.requireSeekable,
    );
  }

  Future<void> clearUnused() {
    if (_closed) return Future.value();
    if (_clearing case final pending?) return pending;
    final pending =
        Future<void>.microtask(() async {
          final idle = _entries.where((entry) => !entry.claimed).toList();
          for (final entry in idle) {
            entry.close();
          }
          await Future.wait(idle.map((entry) => entry.released));
          final root = await _getRoot();
          await _deleteUnused(root);
        }).whenComplete(() {
          _clearing = null;
          _changed();
        });
    _clearing = pending;
    _changed();
    return pending;
  }

  Future<Directory> _getRoot() async {
    if (_root case final root?) return root;
    return _opening ??= _openRoot().whenComplete(() => _opening = null);
  }

  Future<Directory> _openRoot() async {
    final root = await directory();
    if (_closed) throw const PcmCancelled();
    final kind = await FileSystemEntity.type(root.path, followLinks: false);
    if (kind != FileSystemEntityType.notFound &&
        kind != FileSystemEntityType.directory) {
      throw const FileSystemException('Invalid preload directory');
    }
    await root.create(recursive: true);
    final lockFile = File.fromUri(root.uri.resolve('.preload.lock'));
    final lockKind = await FileSystemEntity.type(
      lockFile.path,
      followLinks: false,
    );
    if (lockKind != FileSystemEntityType.notFound &&
        lockKind != FileSystemEntityType.file) {
      throw const FileSystemException('Invalid preload lock');
    }
    final lock = await lockFile.open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.exclusive);
      if (_closed) throw const PcmCancelled();
      // An interrupted session's partial data is never a cache hit. Cleanup
      // happens only under the directory's exclusive process lock.
      await _deleteUnused(root);
      _lock = lock;
      return _root = root;
    } catch (_) {
      await lock.close();
      rethrow;
    }
  }

  Future<void> _deleteUnused(Directory root) async {
    final active = {for (final entry in _entries) entry._file?.path};
    await for (final item in root.list(followLinks: false)) {
      if (item is File &&
          _fileName.hasMatch(item.uri.pathSegments.last) &&
          !active.contains(item.path)) {
        await item.delete();
      }
    }
  }

  Future<File> _newFile() async {
    final root = await _getRoot();
    if (_closed) throw const PcmCancelled();
    final random = Random.secure();
    final id = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    return File.fromUri(root.uri.resolve('next-$id.part'))
        .create(exclusive: true);
  }

  void _changed() {
    if (!_closed) notifyListeners();
  }

  Future<void> close() => _closing ??= _disposeCache();

  Future<void> _disposeCache() async {
    _closed = true;
    final entries = _entries.toList();
    for (final entry in entries) {
      entry.close();
    }
    await Future.wait(entries.map((entry) => entry.released));
    try {
      await _clearing;
    } catch (_) {
      /* No UI after shutdown. */
    }
    try {
      await _opening;
    } catch (_) {
      /* An unused directory is harmless. */
    }
    try {
      await _lock?.close();
    } on FileSystemException {
      /* OS also releases the lock. */
    }
    super.dispose();
  }
}

/// A bounded tee of the *same validated representation*: a consumer can play
/// the stored prefix while the last write drains, then continue on the original
/// cursor. Only a complete representation permits local seeking.
final class CachedPreloadInput
    implements ControlledEncodedInput, VerifiedAudioDuration {
  CachedPreloadInput._(this._cache, this._source, this._owner, this._budget);

  final PreloadDiskCache _cache;
  final ControlledEncodedInput _source;
  final PcmCancellation _owner;
  final int _budget;
  final _lifetime = PcmCancellation();
  final _readers = <_CacheRead>{};
  late final Future<void> _filled;
  Future<void>? _released;
  File? _file;
  ControlledPcmRead? _cursor;
  bool _cursorBusy = false;
  Completer<void>? _handoff;
  Uint8List? _spill;
  int _written = 0;
  bool _stop = false;
  bool _taken = false;
  bool _closed = false;
  bool _readFailed = false;
  bool _claimed = false;
  bool get claimed => _claimed;

  Future<void> get released => _released ?? Future.value();
  bool get complete => _written == size && !_readFailed;
  @override
  int get size => _source.size;
  @override
  Duration? get verifiedDuration => VerifiedAudioDuration.of(_source);
  @override
  ControlledAudioFormat get format => _source.format;
  @override
  bool get seekable => complete || _source.seekable;

  /// Stop filling without aborting the original response needed by playback.
  void stopFilling() => _stop = true;

  void claim() {
    _claimed = true;
    stopFilling();
  }

  // A claimant only waits for an actual open/read on the shared cursor.
  // Directory setup, the pending chunk write and writer cleanup can finish
  // independently. After claim() the fill loop cannot start another read.
  void _releaseCursor() {
    _cursorBusy = false;
    _handoff?.complete();
    _handoff = null;
  }

  Future<void> _fill() async {
    RandomAccessFile? writer;
    try {
      if (_stop) return;
      // Let a late open finish so release can delete exactly the file created.
      final file = _file = await _cache._newFile();
      _lifetime.check();
      if (_stop) return;
      writer = await file.open(mode: FileMode.write);
      _lifetime.check();
      if (_stop) return;
      try {
        _cursorBusy = true;
        _cursor = await _lifetime.until<ControlledPcmRead>(
          _source.openAt(0, _lifetime),
          discard: (late) => late.close(),
        );
        _releaseCursor();
        final proof = CompletionCheckedAudio.start(_source);
        while (!_stop && _written < _budget) {
          final limit = min(32 * 1024, _budget - _written);
          _cursorBusy = true;
          final chunk = await _lifetime.until(_cursor!.read(limit));
          if (chunk.isEmpty || chunk.length > limit) {
            throw const FormatException('Truncated preload');
          }
          proof?.add(chunk);
          if (_written + chunk.length == size) {
            proof?.close(); // Before exposing complete/seekable.
          }
          _spill = chunk;
          _releaseCursor();
          if (_stop) break;
          try {
            await _cache._writeChunk(writer, chunk);
          } on FileSystemException {
            // Keep the already-read chunk and cursor for streaming handoff.
            break;
          }
          _written += chunk.length;
          _spill = null;
          if (_written % (256 * 1024) == 0) _cache._changed();
        }
        if (complete) {
          _cursor?.close();
          _cursor = null;
        }
      } on PcmCancelled {
        // Shutdown, not a failure of the candidate.
      } catch (_) {
        _readFailed = true;
        if (!claimed) _owner.cancel();
      }
    } on FileSystemException {
      // Storage disabled/unavailable: keep the checked initial source.
    } on PcmCancelled {
      // Closed while creating the scratch file.
    } catch (_) {
      // Missing platform cache provider. Playback does not depend on it.
    } finally {
      _releaseCursor();
      try {
        await writer?.close();
      } on FileSystemException {
        /* Release also reaps the file. */
      }
      _cache._changed();
    }
  }

  @override
  Future<ControlledPcmRead> openAt(
    int offset,
    PcmCancellation cancellation,
  ) async {
    cancellation.check();
    if (_closed || _owner.cancelled) throw const PcmCancelled();
    if (offset < 0 || offset >= size) {
      throw const FormatException('Invalid preload offset');
    }
    claim();
    if (complete) return _newReader(offset, false, cancellation);
    if (offset != 0 || _taken) return _source.openAt(offset, cancellation);
    _taken = true;
    return _newReader(0, true, cancellation);
  }

  _CacheRead _newReader(
    int offset,
    bool useCursor,
    PcmCancellation cancellation,
  ) {
    final reader = _CacheRead(this, offset, useCursor, cancellation);
    _readers.add(reader);
    return reader;
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    stopFilling();
    _lifetime.cancel();
    _source.close();
    _cursor?.close();
    _cursor = null;
    final readers = _readers.toList();
    for (final reader in readers) {
      reader.close();
    }
    _released = () async {
      await _filled;
      await Future.wait(readers.map((reader) => reader.released));
      try {
        await _file?.delete();
      } on FileSystemException {
        // Clear/next directory lease can retry orphan cleanup.
      } finally {
        _cache._entries.remove(this);
        _cache._changed();
      }
    }();
  }
}

final class _CacheRead implements ControlledPcmRead {
  _CacheRead(
    this.entry,
    this.offset,
    this.useCursor,
    PcmCancellation cancellation,
  ) {
    _unlink = cancellation.listen(close);
  }

  final CachedPreloadInput entry;
  int offset;
  final bool useCursor;
  final _scope = PcmCancellation();
  void Function()? _unlink;
  RandomAccessFile? _disk;
  int _diskPosition = 0;
  Future<Uint8List>? _diskRead;
  ControlledPcmRead? _live;
  Future<void>? _released;
  Future<void> get released => _released ?? Future.value();

  @override
  Future<Uint8List> read(int maximum) async {
    _scope.check();
    if (entry._closed || entry._owner.cancelled) throw const PcmCancelled();
    if (offset == entry.size) return Uint8List(0);
    if (maximum <= 0) throw ArgumentError.value(maximum, 'maximum');
    final count = min(maximum, min(32 * 1024, entry.size - offset));
    if (offset >= entry._written && useCursor && entry._cursorBusy) {
      final ready = entry._handoff ??= Completer<void>();
      await _scope.until(ready.future);
      _scope.check();
    }
    if (offset < entry._written) {
      final limit = min(count, entry._written - offset);
      final pending = _diskRead = () async {
        final file = _disk ??= await entry._file!.open();
        _scope.check();
        // A partial read of the in-memory spill can become a disk read
        // when its write finishes. Otherwise sequential reads need no seek.
        if (_diskPosition != offset) await file.setPosition(offset);
        final bytes = await file.read(limit);
        _diskPosition = offset + bytes.length;
        return bytes;
      }();
      final bytes = await _scope.until(pending);
      if (bytes.length != limit) {
        throw const FormatException('Truncated preload cache');
      }
      offset += bytes.length;
      return bytes;
    }
    if (!useCursor || entry._readFailed) {
      throw const FormatException('Truncated preload');
    }
    if (entry._spill case final spill?) {
      final start = offset - entry._written;
      if (start < spill.length) {
        final end = min(start + count, spill.length);
        offset += end - start;
        return Uint8List.sublistView(spill, start, end);
      }
    }
    final cursor =
        _live ??
        entry._cursor ??
        await _scope.until<ControlledPcmRead>(
          entry._source.openAt(offset, _scope),
          discard: (late) => late.close(),
        );
    _live = cursor;
    if (identical(entry._cursor, cursor)) entry._cursor = null;
    final bytes = await _scope.until(cursor.read(count));
    if (bytes.isEmpty || bytes.length > count) {
      throw const FormatException('Truncated preload');
    }
    offset += bytes.length;
    return bytes;
  }

  @override
  void close() {
    if (_scope.cancelled) return;
    _scope.cancel();
    _unlink?.call();
    _live?.close();
    // Close only after a pending disk open/read retires (Windows will refuse
    // to delete the file while that handle is still open).
    _released = () async {
      try {
        await _diskRead;
      } catch (_) {
        /* Only cleanup remains. */
      }
      try {
        await _disk?.close();
      } on FileSystemException {
        /* Reap on clear. */
      }
      entry._readers.remove(this);
    }();
  }
}
