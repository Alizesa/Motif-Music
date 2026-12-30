import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../audio/audio_effects_controller.dart';
import '../../audio/audio_engine.dart';

Future<void> showPlayerAudioEffects(
  BuildContext context,
  AudioEffectsController effects,
) => showModalBottomSheet<void>(
  context: context,
  showDragHandle: true,
  useSafeArea: true,
  isScrollControlled: true,
  builder: (context) => ConstrainedBox(
    constraints: BoxConstraints(
      maxHeight: MediaQuery.sizeOf(context).height * .85,
      maxWidth: 640,
    ),
    child: PlayerAudioEffectsSheet(effects: effects),
  ),
);

class PlayerAudioEffectsSheet extends StatefulWidget {
  const PlayerAudioEffectsSheet({super.key, required this.effects});

  final AudioEffectsController effects;

  @override
  State<PlayerAudioEffectsSheet> createState() =>
      _PlayerAudioEffectsSheetState();
}

class _PlayerAudioEffectsSheetState extends State<PlayerAudioEffectsSheet> {
  late List<double> _gains = widget.effects.gainsDb.toList();
  late double _preamp = widget.effects.preampDb;

  Future<void> _apply({
    bool? enabled,
    List<double>? gains,
    double? preamp,
  }) async {
    await widget.effects.apply(
      enabled: enabled ?? true,
      gainsDb: gains ?? _gains,
      preampDb: preamp ?? _preamp,
    );
    if (!mounted) return;
    setState(() {
      _gains = widget.effects.gainsDb.toList();
      _preamp = widget.effects.preampDb;
    });
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: widget.effects,
    builder: (context, _) {
      final effects = widget.effects;
      final theme = Theme.of(context);
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('音效设置', style: theme.textTheme.titleLarge),
            SwitchListTile(
              key: const Key('player-effects-enabled'),
              contentPadding: EdgeInsets.zero,
              title: const Text('启用音效'),
              subtitle: const Text('10 段均衡器与前级增益，调节后启用'),
              value: effects.enabled,
              onChanged: effects.isApplying
                  ? null
                  : (value) => unawaited(_apply(enabled: value)),
            ),
            if (effects.error case final error?)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(
                  error,
                  key: const Key('player-effects-error'),
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              ),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final preset in _presets)
                  ActionChip(
                    label: Text(preset.name),
                    onPressed: effects.isApplying
                        ? null
                        : () => unawaited(
                            _apply(gains: preset.gains, preamp: preset.preamp),
                          ),
                  ),
                ActionChip(
                  label: const Text('重置并关闭'),
                  onPressed: effects.isApplying
                      ? null
                      : () => unawaited(
                          _apply(
                            enabled: false,
                            gains: List.filled(equalizerCentersHz.length, 0),
                            preamp: 0,
                          ),
                        ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            _gainControl(
              label: '前级',
              value: _preamp,
              key: const Key('player-effects-preamp'),
              onChanged: effects.isApplying
                  ? null
                  : (value) => setState(() => _preamp = value),
            ),
            const Divider(),
            for (final (index, hz) in equalizerCentersHz.indexed)
              _gainControl(
                label: hz >= 1000
                    ? '${(hz / 1000).round()}k Hz'
                    : '${hz.round()} Hz',
                value: _gains[index],
                key: ValueKey('player-effects-band-$index'),
                onChanged: effects.isApplying
                    ? null
                    : (value) => setState(() => _gains[index] = value),
              ),
            const SizedBox(height: 8),
            Text(
              '本次运行内保留设置。提升频段时可降低前级增益，减少削波失真。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    },
  );

  Widget _gainControl({
    required String label,
    required double value,
    required Key key,
    required ValueChanged<double>? onChanged,
  }) => Row(
    children: [
      SizedBox(width: 58, child: Text(label, maxLines: 1)),
      Expanded(
        child: Slider(
          key: key,
          min: -12,
          max: 12,
          divisions: 48,
          value: value,
          label: '${value.toStringAsFixed(1)} dB',
          onChanged: onChanged,
          onChangeEnd: onChanged == null ? null : (_) => unawaited(_apply()),
        ),
      ),
      SizedBox(
        width: 56,
        child: Text(
          '${value.toStringAsFixed(1)} dB',
          maxLines: 1,
          textAlign: TextAlign.end,
          style: Theme.of(context).textTheme.labelSmall,
        ),
      ),
    ],
  );
}

// Basic, editable tone curves for the existing octave bands.
const _presets = <({String name, List<double> gains, double preamp})>[
  (name: '平直', gains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0], preamp: 0),
  (name: '低音', gains: [4, 4, 3, 1, 0, 0, 0, 0, 0, 0], preamp: -4),
  (name: '人声', gains: [-2, -2, -1, 0, 1, 3, 3, 1, 0, -1], preamp: -3),
  (name: '明亮', gains: [0, 0, 0, 0, 0, 0, 1, 2, 3, 3], preamp: -3),
];
