import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart' show PlatformException;
import 'package:mpv_audio_kit/mpv_audio_kit.dart' show MpvCommandException;

import '../audio/audio_engine.dart';
import '../audio/controlled_pcm.dart';
import '../downloads/download_storage_error.dart';
import '../library/domain/library_playback_error.dart';
import '../online/domain/online_error.dart';
import '../online/network/source_tls_failure.dart';
import '../online/lx/fixture/lx_fixture_wave.dart';
import '../online/lx/lx_audio_check.dart';
import '../online/lx/lx_request_error.dart';
import '../online/lx/lx_selection_failure.dart';
import 'diagnostic_recorder.dart';

enum _Failure {
  cancelled,
  timeout,
  fileSystem,
  connection,
  io,
  destination,
  platform,
  nativeCommand,
  malformed,
  illegalState,
  invalidArgument,
  unknown,
}

/// Extract a fixed category/numeric code from known failures. Never render
/// [error], [PlatformException.details] or a native error message to a report.
DiagnosticFacts diagnosticFailure(Object error) {
  if (error case LxPlaybackCandidateFailure(:final cause)) {
    return diagnosticFailure(cause);
  }
  if (error case LxPlatformCatalogFailure(:final platform, :final cause)) {
    return {DiagnosticField.platform: platform, ...diagnosticFailure(cause)};
  }
  if (error is LxPlaybackSelectionFailure) {
    final audio = error.audio;
    return {
      DiagnosticField.reason: error.kind,
      DiagnosticField.timedOut: error.timedOut,
      DiagnosticField.source: ?error.source,
      DiagnosticField.audioIssue: ?audio?.issue,
      DiagnosticField.durationMs: ?audio?.expectedMs,
      DiagnosticField.measuredMs: ?audio?.measuredMs?.round(),
    };
  }
  return {
    DiagnosticField.reason: switch (error) {
      DownloadStorageException(:final problem) => problem,
      LxApiReplyException(:final issue) => issue,
      LxRequestException(:final reason) => reason,
      LxAudioCheckFailure(:final issue) => issue,
      PlaybackOpenFailure() => PlaybackFault.media,
      AudioOutputFailure() => PlaybackFault.audioOutput,
      OnlineException(:final kind) => kind,
      LibraryPlaybackException(:final kind) => kind,
      FixtureMediaException(:final kind) => kind,
      PcmCancelled() => _Failure.cancelled,
      TimeoutException() => _Failure.timeout,
      FileSystemException() => _Failure.fileSystem,
      SocketException() => _Failure.connection,
      IOException() => _Failure.io,
      PlatformException(code: 'download_io' || 'download_directory') =>
        _Failure.destination,
      PlatformException() => _Failure.platform,
      MpvCommandException() => _Failure.nativeCommand,
      FormatException() => _Failure.malformed,
      StateError() => _Failure.illegalState,
      ArgumentError() => _Failure.invalidArgument,
      _ => _Failure.unknown,
    },
    if (error case LxRequestException(
      reason: LxRequestFailure.certificate,
      :final certificateHint,
    ))
      DiagnosticField.certificateHint:
          certificateHint ?? LxCertificateHint.unknown,
    if (error case SourceTlsFailure(hint: final hint?))
      DiagnosticField.certificateHint: hint,
    if (error case LxApiReplyException(status: final status?))
      DiagnosticField.status: status,
    if (error case OnlineResponseCodes(:final httpStatus))
      DiagnosticField.status: httpStatus,
    DiagnosticField.code: switch (error) {
      OnlineResponseCodes(:final apiCode) => apiCode,
      DownloadStorageException(:final osCode) => osCode,
      MpvCommandException(:final code) => code,
      FileSystemException(:final osError) => osError?.errorCode,
      SocketException(:final osError) => osError?.errorCode,
      _ => null,
    },
  };
}
