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
    required bool Function(Uri)? isRejected,
  }) : transport = LxMediaTransport.qq(
         address,
         owner,
         open: opener,
         trace: trace,
         onRedirect: (target) {
           if (isRejected?.call(target) == true) {
             throw const OnlineException(OnlineErrorKind.unavailable);
           }
         },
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

  Future<ControlledAudioInput> open({required bool hasAlternative}) async {
    if (budget != null || !hasAlternative) return _open(work);
    // A stalled redirect or slow body must leave time for the next URL,
    // channel or tier. Do not cancel the selection or the accepted input.
    final probe = PcmCancellation();
    final unlink = work.listen(probe.cancel);
    final timer = Timer(const Duration(seconds: 5), probe.cancel);
    try {
      return await _open(probe);
    } on PcmCancelled {
      work.check();
      if (timer.isActive) rethrow;
      throw const LxRequestException(LxRequestFailure.timeout);
    } finally {
      timer.cancel();
      unlink();
    }
  }

  Future<ControlledAudioInput> _open(PcmCancellation probe) async {
    final input = await probe.until<ControlledAudioInput>(
      openLxAudio(
        transport,
        probe,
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
      DiagnosticField.toleranceMs: LxAudioCheck.toleranceMs(ms),
      ...inspection.facts,
      DiagnosticField.signedTicket: signed,
      DiagnosticField.cached: false,
      DiagnosticField.candidate: attempt,
      DiagnosticField.candidates: candidates,
      DiagnosticField.ticketChannel: channel,
      if (error != null) ...diagnosticFailure(error),
    });
  }
}
