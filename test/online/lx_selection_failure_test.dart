import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/diagnostics/diagnostic_failure.dart';
import 'package:motif/diagnostics/diagnostic_recorder.dart';
import 'package:motif/online/domain/music_source_registry.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/domain/playback_source.dart';
import 'package:motif/online/lx/lx_audio_check.dart';
import 'package:motif/online/lx/lx_music_platform.dart';
import 'package:motif/online/lx/lx_ordered_source.dart';
import 'package:motif/online/lx/lx_request_error.dart';
import 'package:motif/online/lx/lx_selection_failure.dart';

import 'playback_fakes.dart';

void main() {
  const short = LxAudioCheckFailure(
    LxAudioCheckIssue.wrongDuration,
    expectedMs: 265000,
    measuredMs: 24607,
  );

  test(
    'empty selection uses its explicit fallback without inventing failures',
    () {
      const fallback = OnlineException(OnlineErrorKind.unsupportedQuality);
      expect(LxSelectionFailures().finish(fallback), same(fallback));
      expect(LxSelectionFailures().finish().kind, OnlineErrorKind.unavailable);
    },
  );

  test('repeated audio rejection preserves measured evidence and source', () {
    final failures = LxSelectionFailures()
      ..record(short, source: DiagnosticSource.qq)
      ..record(short, source: DiagnosticSource.qq);
    final result = failures.finish();
    expect(result, isA<LxAudioCheckFailure>());
    final audio = result as LxAudioCheckFailure;
    expect(audio.issue, LxAudioCheckIssue.wrongDuration);
    expect(audio.failedSource, DiagnosticSource.qq);
    expect(audio.expectedMs, 265000);
    expect(audio.measuredMs, 24607);
  });

  test('an audio rejection and a catalog miss report playback exhaustion', () {
    final failures = LxSelectionFailures()
      ..record(short, source: DiagnosticSource.lx)
      ..record(const OnlineException(OnlineErrorKind.unavailable));
    final result = failures.finish() as LxPlaybackSelectionFailure;
    expect(result.kind, OnlineErrorKind.unavailable);
    expect(result.source, DiagnosticSource.lx);
    expect(result.audio, same(short));
    expect(result.candidates, 2);
    expect(result.timedOut, isFalse);
    expect(result.toString(), startsWith('已选音源均未能播放。'));
    expect(result.toString(), contains('实测 24.607 秒，原曲 265 秒'));
    expect(
      diagnosticFailure(result)[DiagnosticField.reason],
      OnlineErrorKind.unavailable,
    );
  });

  test('nested selection retains audio and timeout evidence when the outer source also misses', () {
    final inner = LxSelectionFailures()
      ..record(short, source: DiagnosticSource.qq)
      ..record(const LxRequestException(LxRequestFailure.timeout));
    final outer = LxSelectionFailures()
      ..record(inner.finish(), source: DiagnosticSource.lx)
      ..record(const OnlineException(OnlineErrorKind.unavailable));
    final result = outer.finish() as LxPlaybackSelectionFailure;
    expect(result.source, DiagnosticSource.qq);
    expect(result.audio, same(short));
    expect(result.candidates, 3);
    expect(result.timedOut, isTrue);
    expect(result.toString(), contains('另有请求超时'));
    expect(diagnosticFailure(result), {
      DiagnosticField.reason: OnlineErrorKind.unavailable,
      DiagnosticField.source: DiagnosticSource.qq,
      DiagnosticField.timedOut: true,
      DiagnosticField.audioIssue: LxAudioCheckIssue.wrongDuration,
      DiagnosticField.durationMs: 265000,
      DiagnosticField.measuredMs: 24607,
    });
  });

  test('a mixed result still retires a failed script for this selection', () {
    final script = FakePlaybackSource('A');
    final failures = LxSelectionFailures()
      ..record(short)
      ..record(
        lxPlaybackCandidateFailure(
          const LxRequestException(LxRequestFailure.privateAddress),
        ),
      );
    final result = failures.finish();
    final scripts = LxScriptFailures()..record(script, result);
    expect(result, isA<LxPlaybackSelectionFailure>());
    expect(scripts.allows(script), isFalse);
    expect(scripts.allows(FakePlaybackSource('B')), isTrue);
    expect(canTryNextSource(result), isTrue);
  });

  for (final legacy in [true, false]) {
    test('a backup miss preserves the QQ evidence (legacy=$legacy)', () async {
      final qq = FakePlaybackSource('qq')..reply = (_, _) async => throw short;
      final backup = FakePlaybackSource('backup')
        ..reply = (_, _) async =>
            throw const LxRequestException(LxRequestFailure.timeout);
      final sources = MusicSourceRegistry(
        qq: qq,
        thirdPartySources: [
          MusicSourceRegistration(name: 'backup', resolver: backup),
        ],
      );
      addTearDown(sources.close);
      await expectLater(
        sources.resolve(
          playbackTrack(1),
          OnlineQuality.high,
          fallbackOrder: legacy ? null : ['backup'],
          fallbackSourceId: legacy ? 'backup' : null,
        ),
        throwsA(
          isA<LxPlaybackSelectionFailure>()
              .having((e) => e.audio, 'short candidate', same(short))
              .having((e) => e.source, 'source', DiagnosticSource.qq)
              .having((e) => e.timedOut, 'timeout', isTrue),
        ),
      );
      expect(qq.calls, hasLength(1));
      expect(backup.calls, hasLength(1));
    });
  }

  test('summary is a snapshot and prefers a measured audio rejection', () {
    final failures = LxSelectionFailures()
      ..record(const LxAudioCheckFailure(LxAudioCheckIssue.unknownDuration))
      ..record(short, source: DiagnosticSource.qq);
    final first = failures.finish() as LxPlaybackSelectionFailure;
    failures.record(const LxRequestException(LxRequestFailure.scriptTimeout));
    final last = failures.finish() as LxPlaybackSelectionFailure;
    expect(first.audio, same(short));
    expect(first.source, DiagnosticSource.qq);
    expect(first.candidates, 2);
    expect(first.timedOut, isFalse);
    expect(last.candidates, 3);
    expect(last.timedOut, isTrue);
  });

  test('different non-media failures still explain exhaustion and timeout', () {
    final failures = LxSelectionFailures()
      ..record(const OnlineException(OnlineErrorKind.unavailable))
      ..record(const LxRequestException(LxRequestFailure.timeout));
    final result = failures.finish() as LxPlaybackSelectionFailure;
    expect(result.audio, isNull);
    expect(result.toString(), '已选音源均未能播放。部分请求超时。');
  });

  test('scoped causes keep audio measurements and timeout classification', () {
    final failures = LxSelectionFailures()
      ..record(LxPlaybackCandidateFailure(short), source: DiagnosticSource.lx)
      ..record(
        LxPlatformCatalogFailure(
          LxPlatform.kw,
          const LxRequestException(LxRequestFailure.scriptTimeout),
        ),
      );
    final result = failures.finish() as LxPlaybackSelectionFailure;
    expect(result.audio, same(short));
    expect(result.timedOut, isTrue);
  });

  test('scope wrappers preserve diagnostic categories, codes and certificate hints', () {
    final candidate = LxPlaybackCandidateFailure(
      const LxRequestException.certificate(LxCertificateHint.unknown),
    );
    final facts = diagnosticFailure(
      LxPlatformCatalogFailure(LxPlatform.kw, candidate),
    );
    expect(facts[DiagnosticField.reason], LxRequestFailure.certificate);
    expect(facts[DiagnosticField.certificateHint], LxCertificateHint.unknown);
    expect(facts[DiagnosticField.platform], LxPlatform.kw);
    expect(
      diagnosticFailure(
        LxPlaybackCandidateFailure(short),
      )[DiagnosticField.reason],
      LxAudioCheckIssue.wrongDuration,
    );
    final coded = diagnosticFailure(
      LxPlaybackCandidateFailure(const _CodedFailure()),
    );
    expect(coded[DiagnosticField.status], 503);
    expect(coded[DiagnosticField.code], 17);
  });

  test('one outer candidate preserves its nested mixed failure', () async {
    final inner = LxSelectionFailures()
      ..record(short, source: DiagnosticSource.qq)
      ..record(const OnlineException(OnlineErrorKind.unavailable));
    final source = FakePlaybackSource('qq');
    final pending = trySourceOrder<OnlineStream>(
      sources: [source],
      quality: OnlineQuality.high,
      registered: (_) => true,
      owner: PcmCancellation(),
      allowQualityFallback: true,
      attempt: (_, _, _, _, _) async => throw inner.finish(),
    );
    await expectLater(
      pending,
      throwsA(
        isA<LxPlaybackSelectionFailure>()
            .having((e) => e.audio?.measuredMs, 'measurement', 24607)
            .having((e) => e.source, 'source', DiagnosticSource.qq),
      ),
    );
  });

  for (final playback in [false, true]) {
    test(
      'mixed source errors keep download behavior (playback=$playback)',
      () async {
        final first = FakePlaybackSource('first');
        final second = FakePlaybackSource('second');
        final pending = trySourceOrder<OnlineStream>(
          sources: [first, second],
          quality: OnlineQuality.high,
          registered: (_) => true,
          owner: PcmCancellation(),
          allowQualityFallback: playback,
          attempt: (source, _, _, _, _) async {
            if (identical(source, first)) throw short;
            throw const LxRequestException(LxRequestFailure.scriptTimeout);
          },
        );
        await expectLater(
          pending,
          throwsA(
            playback
                ? isA<LxPlaybackSelectionFailure>().having(
                    (e) => e.timedOut,
                    'timeout',
                    isTrue,
                  )
                : isA<LxAudioCheckFailure>().having(
                    (e) => e.issue,
                    'audio issue',
                    LxAudioCheckIssue.wrongDuration,
                  ),
          ),
        );
      },
    );
  }
}

final class _CodedFailure extends OnlineException
    implements OnlineResponseCodes {
  const _CodedFailure() : super(OnlineErrorKind.unavailable);

  @override
  int get httpStatus => 503;

  @override
  int get apiCode => 17;
}
