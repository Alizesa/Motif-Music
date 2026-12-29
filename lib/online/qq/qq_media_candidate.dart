part of 'qq_music_client.dart';

/// One ticket candidate owns its media evidence. The signed address itself is
/// never included in diagnostics or used as a lasting negative cache key.
final class _QqMediaCandidate {
  _QqMediaCandidate(
    Uri address,
    PcmCancellation owner,
    LxMediaOpen? opener, {
    required this.work,
    required this.quality,
    required this.ms,
    required this.signed,
    required this.channel,
    required this.attempt,
    required this.candidates,
    required this.trace,
    required this.budget,
  }) : transport = LxMediaTransport.qq(
         address,
         owner,
         open: opener,
         trace: trace,
       ),
       inspection = trace?.active == true ? LxMediaInspection() : null;
  final LxMediaTransport transport;
  final LxMediaInspection? inspection;
  final PcmCancellation work;
  final OnlineQuality quality;
  final int ms, attempt, candidates;
  final bool signed;
  final QqTicketChannel channel;
  final DiagnosticTrace? trace;
  final LxPreloadBudget? budget;
  String get expectedCodec =>
      quality.index <= OnlineQuality.high.index ? 'mp3' : 'flac';
  bool get allowAacPlayback => signed && expectedCodec == 'mp3';

  Future<ControlledAudioInput> open() async {
    final input = await work.until<ControlledAudioInput>(
      openLxAudio(
        transport,
        work,
        check: LxAudioCheck(
          ms,
          expectedCodec: expectedCodec,
          allowAacPlayback: allowAacPlayback,
          playbackQuality: quality,
          inspection: inspection,
        ),
        preload: budget,
        keepCountedMp3: true,
        frameCountTimeout: budget == null ? const Duration(seconds: 3) : null,
      ),
      discard: (late) => late.close(),
    );
    // Separate probe acceptance from stream binding and decoder startup.
    if (budget == null &&
        input is ControlledEncodedInput &&
        input.format == ControlledAudioFormat.mp3) {
      _record(DiagnosticEvent.qqMediaChecked, seekable: input.seekable);
    }
    return input;
  }

  void report(Object error) =>
      _record(DiagnosticEvent.qqMediaFailure, error: error);

  void _record(DiagnosticEvent event, {Object? error, bool? seekable}) {
    final inspection = this.inspection, trace = this.trace;
    if (trace == null ||
        !trace.active ||
        inspection == null ||
        work.cancelled) {
      return;
    }
    trace.record(event, {
      if (error != null) DiagnosticField.stage: inspection.stage,
      DiagnosticField.seekable: seekable,
      DiagnosticField.quality: quality,
      DiagnosticField.expectedMedium: expectedCodec == 'mp3'
          ? DiagnosticMedium.mp3
          : DiagnosticMedium.flac,
      DiagnosticField.durationMs: ms,
      DiagnosticField.measuredMs: inspection.measuredMs,
      DiagnosticField.medium: inspection.measuredMedium,
      DiagnosticField.signedTicket: signed,
      DiagnosticField.cached: false,
      DiagnosticField.candidate: attempt,
      DiagnosticField.candidates: candidates,
      DiagnosticField.ticketChannel: channel,
      DiagnosticField.contentType: inspection.contentType,
      DiagnosticField.contentLength: inspection.contentLength,
      DiagnosticField.rangeStart: inspection.rangeStart,
      DiagnosticField.rangeEnd: inspection.rangeEnd,
      DiagnosticField.rangeTotal: inspection.rangeTotal,
      DiagnosticField.signature: inspection.signature,
      DiagnosticField.probeBytes: inspection.probeBytes,
      DiagnosticField.audioOffset: inspection.audioOffset,
      DiagnosticField.timingHeader: inspection.timingHeader,
      DiagnosticField.timingMethod: inspection.timingMethod,
      DiagnosticField.timingStep: inspection.timingStep,
      DiagnosticField.timingIssue: inspection.timingIssue,
      DiagnosticField.prefixFrames: inspection.prefixFrames,
      DiagnosticField.strongEtag: inspection.strongEtag,
      DiagnosticField.sampleRate: inspection.sampleRate,
      DiagnosticField.audioBitrate: inspection.audioBitrate,
      DiagnosticField.declaredFrames: inspection.declaredFrames,
      DiagnosticField.declaredBytes: inspection.declaredBytes,
      DiagnosticField.readError: inspection.readIssue,
      if (error != null) ...diagnosticFailure(error),
    });
  }
}
