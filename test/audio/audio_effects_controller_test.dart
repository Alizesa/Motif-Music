import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/audio_effects_controller.dart';

import '../support/library_fixtures.dart';

class _Engine extends FakeAudioEngine {
  final eqWrites = <List<double>>[];
  final preampWrites = <double>[];
  int failingPreamps = 0;
  Future<void>? wait;

  @override
  Future<void> setEqualizer(List<double> gainsDb) async {
    eqWrites.add(List.of(gainsDb));
    await wait;
  }

  @override
  Future<void> setPreamp(double gainDb) async {
    preampWrites.add(gainDb);
    if (failingPreamps > 0) {
      failingPreamps--;
      throw StateError('refused');
    }
  }
}

void main() {
  late _Engine engine;
  late AudioEffectsController effects;
  final curve = <double>[4, 4, 3, 1, 0, 0, 0, 0, 0, 0];
  final flat = List<double>.filled(10, 0);

  setUp(() {
    engine = _Engine();
    effects = AudioEffectsController(engine);
  });
  tearDown(() async {
    effects.dispose();
    await engine.dispose();
  });

  test('active name matches the accepted curve and preamp together', () async {
    expect(effects.activeName, isNull);
    for (final preset in audioEffectPresets) {
      await effects.apply(
        enabled: true,
        gainsDb: preset.gains,
        preampDb: preset.preamp,
      );
      expect(effects.activeName, preset.name);
      await effects.apply(preampDb: preset.preamp + .5);
      expect(effects.activeName, '自定义');
      await effects.apply(
        preampDb: preset.preamp,
        gainsDb: [...preset.gains.take(9), preset.gains.last + .5],
      );
      expect(effects.activeName, '自定义');
    }
  });

  test('pending changes never claim to be the active effect', () async {
    await effects.apply(enabled: true);
    expect(effects.activeName, '平直');
    final wait = Completer<void>();
    engine.wait = wait.future;
    final applying = effects.apply(gainsDb: curve, preampDb: -4);
    await Future<void>.delayed(Duration.zero);
    expect(effects.isApplying, isTrue);
    expect(effects.activeName, isNull);
    wait.complete();
    expect(await applying, isTrue);
    expect(effects.activeName, '低音');
  });

  test(
    'bypass writes flat/zero and restores saved settings on enable',
    () async {
      expect(
        await effects.apply(enabled: true, gainsDb: curve, preampDb: -4),
        isTrue,
      );
      expect(effects.enabled, isTrue);
      expect(await effects.apply(enabled: false), isTrue);
      expect(effects.activeName, isNull);
      expect(engine.eqWrites.last, flat);
      expect(engine.preampWrites.last, 0);
      expect(effects.gainsDb, curve);
      expect(effects.preampDb, -4);
      expect(await effects.apply(enabled: true), isTrue);
      expect(effects.activeName, '低音');
      expect(engine.eqWrites.last, curve);
      expect(engine.preampWrites.last, -4);
    },
  );

  test('reset clears retained gains and disables effects', () async {
    await effects.apply(enabled: true, gainsDb: curve, preampDb: -4);
    await effects.reset();
    expect(effects.enabled, isFalse);
    expect(effects.gainsDb, flat);
    expect(effects.preampDb, 0);
    expect(engine.eqWrites.last, flat);
    expect(engine.preampWrites.last, 0);
  });

  test('refused preamp rolls EQ back and preserves accepted state', () async {
    await effects.apply(enabled: true, gainsDb: curve, preampDb: -4);
    engine.failingPreamps = 1;
    expect(await effects.apply(enabled: false), isFalse);
    expect(effects.enabled, isTrue);
    expect(effects.gainsDb, curve);
    expect(engine.eqWrites.last, curve);
    expect(engine.preampWrites.last, -4);
    expect(effects.isStateKnown, isTrue);
    expect(effects.activeName, '低音');
    expect(effects.error, contains('已恢复'));
  });

  test('failed rollback is visible and successful bypass recovers', () async {
    engine.failingPreamps = 2;
    expect(await effects.apply(enabled: true, gainsDb: curve), isFalse);
    expect(effects.isStateKnown, isFalse);
    expect(effects.activeName, isNull);
    expect(effects.error, contains('无法确认'));
    expect(await effects.apply(enabled: false), isTrue);
    expect(effects.isStateKnown, isTrue);
    expect(effects.error, isNull);
  });

  test(
    'serialized changes snapshot inputs and preserve unrelated fields',
    () async {
      final input = List<double>.of(curve);
      final waiting = Completer<void>();
      engine.wait = waiting.future;
      final first = effects.apply(enabled: true, gainsDb: input, preampDb: -4);
      input[0] = 12;
      final second = effects.apply(preampDb: -6);
      waiting.complete();
      expect(await first, isTrue);
      expect(await second, isTrue);
      expect(engine.eqWrites, [curve, curve]);
      expect(engine.preampWrites, [-4, -6]);
    },
  );

  test('invalid values fail before any native command', () {
    for (final value in [double.nan, double.infinity, -12.1, 12.1]) {
      expect(() => effects.apply(preampDb: value), throwsRangeError);
      expect(
        () => effects.apply(gainsDb: [value, ...flat.skip(1)]),
        throwsRangeError,
      );
    }
    expect(() => effects.apply(gainsDb: [0]), throwsArgumentError);
    expect(engine.eqWrites, isEmpty);
    expect(engine.preampWrites, isEmpty);
  });
}
