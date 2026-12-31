import 'package:flutter/foundation.dart';

import 'audio_engine.dart';

/// Editable curves for the existing octave bands, including preamp compensation.
const audioEffectPresets = <({String name, List<double> gains, double preamp})>[
  (name: '平直', gains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0], preamp: 0),
  (name: '低音', gains: [4, 4, 3, 1, 0, 0, 0, 0, 0, 0], preamp: -4),
  (name: '人声', gains: [-2, -2, -1, 0, 1, 3, 3, 1, 0, -1], preamp: -3),
  (name: '明亮', gains: [0, 0, 0, 0, 0, 0, 1, 2, 3, 3], preamp: -3),
];

/// Session-wide settings shared by the player and the audio test page.
class AudioEffectsController extends ChangeNotifier {
  AudioEffectsController(this.engine);

  final AudioEngine engine;
  List<double> _gains = List.filled(equalizerCentersHz.length, 0);
  double _preamp = 0;
  bool _enabled = false;
  bool _applying = false;
  bool _known = true;
  bool _disposed = false;
  String? _error;
  Future<void> _tail = Future.value();

  List<double> get gainsDb => List.unmodifiable(_gains);
  double get preampDb => _preamp;
  bool get enabled => _enabled;
  bool get isApplying => _applying;
  bool get isStateKnown => _known;
  String? get error => _error;

  /// Only report confirmed settings, including changes from the audio test page.
  String? get activeName {
    if (!_enabled || !_known || _applying) return null;
    for (final preset in audioEffectPresets) {
      if (_preamp == preset.preamp && listEquals(_gains, preset.gains)) {
        return preset.name;
      }
    }
    return '自定义';
  }

  Future<bool> apply({bool? enabled, List<double>? gainsDb, double? preampDb}) {
    final gains = gainsDb == null ? null : List<double>.of(gainsDb);
    if (gains != null) {
      if (gains.length != equalizerCentersHz.length) {
        throw ArgumentError('需要 ${equalizerCentersHz.length} 个均衡器频段。');
      }
      for (final gain in gains) {
        _validateGain(gain);
      }
    }
    if (preampDb != null) _validateGain(preampDb);
    final result = _tail.then((_) async {
      if (_disposed) return false;
      final nextEnabled = enabled ?? _enabled;
      final nextGains = gains ?? _gains;
      final nextPreamp = preampDb ?? _preamp;
      _applying = true;
      _error = null;
      notifyListeners();
      try {
        await _write(nextEnabled, nextGains, nextPreamp);
        _enabled = nextEnabled;
        _gains = nextGains;
        _preamp = nextPreamp;
        _known = true;
        return true;
      } catch (_) {
        try {
          await _write(_enabled, _gains, _preamp);
          _known = true;
          _error = '音效应用失败，已恢复之前的设置，请重试。';
        } catch (_) {
          _known = false;
          _error = '音效应用失败，当前状态无法确认，请关闭音效后重试。';
        }
        return false;
      } finally {
        _applying = false;
        if (!_disposed) notifyListeners();
      }
    });
    _tail = result.then<void>((_) {});
    return result;
  }

  Future<void> reset() async {
    await apply(
      enabled: false,
      gainsDb: List.filled(equalizerCentersHz.length, 0),
      preampDb: 0,
    );
  }

  Future<void> _write(bool enabled, List<double> gains, double preamp) async {
    await engine.setEqualizer(
      enabled ? gains : List.filled(equalizerCentersHz.length, 0),
    );
    await engine.setPreamp(enabled ? preamp : 0);
  }

  static void _validateGain(double value) {
    if (!value.isFinite || value < -12 || value > 12) {
      throw RangeError('音效增益需在 -12 到 12 dB 之间。');
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
