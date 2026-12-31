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
  builder: (context) => SafeArea(
    top: false,
    child: ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * .85,
        maxWidth: 640,
      ),
      child: PlayerAudioEffectsSheet(effects: effects),
    ),
  ),
);

class PlayerAudioEffectsSheet extends StatelessWidget {
  const PlayerAudioEffectsSheet({super.key, required this.effects});

  final AudioEffectsController effects;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: effects,
    builder: (context, _) {
      final theme = Theme.of(context);
      final colors = theme.colorScheme;
      final active = effects.activeName;
      final status = effects.isApplying
          ? '正在应用音效…'
          : !effects.isStateKnown
          ? '音效状态未确认'
          : active == null
          ? '音效已关闭'
          : '当前生效 · $active';
      final title = Text('音效设置', style: theme.textTheme.titleLarge);
      final subtitle = Text(
        status,
        key: const Key('player-effects-status'),
        style: theme.textTheme.titleSmall?.copyWith(
          color: active == null ? colors.onSurfaceVariant : colors.primary,
        ),
      );
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (effects.isStateKnown)
              SwitchListTile(
                key: const Key('player-effects-enabled'),
                contentPadding: EdgeInsets.zero,
                title: title,
                subtitle: subtitle,
                value: effects.enabled,
                onChanged: effects.isApplying
                    ? null
                    : (value) => unawaited(effects.apply(enabled: value)),
              )
            else
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: title,
                subtitle: subtitle,
                trailing: TextButton(
                  onPressed: effects.isApplying
                      ? null
                      : () => unawaited(effects.apply(enabled: false)),
                  child: const Text('关闭音效'),
                ),
              ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.only(top: 8, bottom: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (effects.error case final error?)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Text(
                          error,
                          key: const Key('player-effects-error'),
                          style: TextStyle(color: colors.error),
                        ),
                      ),
                    _presets(active),
                    const SizedBox(height: 16),
                    _Equalizer(effects: effects),
                    const SizedBox(height: 8),
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      children: [
                        Text(
                          '调节后自动启用音效',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                        TextButton.icon(
                          onPressed: effects.isApplying ? null : effects.reset,
                          icon: const Icon(Icons.restart_alt_rounded),
                          label: const Text('重置并关闭'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    },
  );

  Widget _presets(String? active) => LayoutBuilder(
    builder: (context, constraints) {
      const spacing = 8.0;
      final minimum = MediaQuery.textScalerOf(context).scale(14) * 2 + 48;
      final columns = constraints.maxWidth >= minimum * 4 + spacing * 3
          ? 4
          : constraints.maxWidth >= minimum * 2 + spacing
          ? 2
          : 1;
      final width = (constraints.maxWidth - (columns - 1) * spacing) / columns;
      return Wrap(
        spacing: spacing,
        runSpacing: 4,
        children: [
          for (final preset in audioEffectPresets)
            SizedBox(
              width: width,
              child: ChoiceChip(
                label: Center(child: Text(preset.name)),
                labelPadding: const EdgeInsets.symmetric(horizontal: 4),
                selected: active == preset.name,
                showCheckmark: true,
                onSelected: effects.isApplying
                    ? null
                    : (_) => unawaited(
                        effects.apply(
                          enabled: true,
                          gainsDb: preset.gains,
                          preampDb: preset.preamp,
                        ),
                      ),
              ),
            ),
        ],
      );
    },
  );
}

class _Equalizer extends StatelessWidget {
  const _Equalizer({required this.effects});

  final AudioEffectsController effects;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final gains = effects.gainsDb;
    return Material(
      color: theme.colorScheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(20),
      clipBehavior: Clip.antiAlias,
      child: ExpansionTile(
        key: const Key('player-effects-equalizer'),
        shape: const Border(),
        leading: const Icon(Icons.tune_rounded),
        title: const Text('10 段均衡器'),
        subtitle: Text('前级增益 · ${_decibels(effects.preampDb)}'),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        children: [
          _GainControl(
            sliderKey: const Key('player-effects-preamp'),
            label: '前级增益',
            value: effects.preampDb,
            onCommit: effects.isApplying
                ? null
                : (value) => effects.apply(enabled: true, preampDb: value),
          ),
          const Divider(),
          for (final (index, hz) in equalizerCentersHz.indexed)
            _GainControl(
              sliderKey: ValueKey('player-effects-band-$index'),
              label: hz >= 1000
                  ? '${(hz / 1000).round()} kHz'
                  : '${hz.round()} Hz',
              value: gains[index],
              onCommit: effects.isApplying
                  ? null
                  : (value) => effects.apply(
                      enabled: true,
                      gainsDb: effects.gainsDb.toList()..[index] = value,
                    ),
            ),
          const SizedBox(height: 8),
          Text(
            '设置仅在本次运行内保留。提升频段时可降低前级增益，减少削波失真。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

String _decibels(double value) => '${value.toStringAsFixed(1)} dB';

class _GainControl extends StatefulWidget {
  const _GainControl({
    required this.sliderKey,
    required this.label,
    required this.value,
    required this.onCommit,
  });

  final Key sliderKey;
  final String label;
  final double value;
  final Future<void> Function(double)? onCommit;

  @override
  State<_GainControl> createState() => _GainControlState();
}

class _GainControlState extends State<_GainControl> {
  // Only the in-progress gesture is local. The controller owns accepted values.
  double? _preview;

  @override
  Widget build(BuildContext context) {
    final value = _preview ?? widget.value;
    final commit = widget.onCommit;
    final slider = Semantics(
      label: widget.label,
      child: Slider(
        key: widget.sliderKey,
        min: -12,
        max: 12,
        divisions: 48,
        inactiveColor: Theme.of(context).colorScheme.outlineVariant,
        value: value,
        label: _decibels(value),
        semanticFormatterCallback: _decibels,
        onChanged: commit == null ? null : (v) => setState(() => _preview = v),
        onChangeEnd: commit == null
            ? null
            : (v) async {
                await commit(v);
                if (mounted) setState(() => _preview = null);
              },
      ),
    );
    final style = Theme.of(context).textTheme.bodySmall;
    final label = Text(widget.label, style: style);
    final gain = Text(_decibels(value), style: style, textAlign: TextAlign.end);
    return LayoutBuilder(
      builder: (context, constraints) {
        final unit = MediaQuery.textScalerOf(context).scale(12);
        if (constraints.maxWidth < 130 + unit * 11) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                spacing: 8,
                children: [label, gain],
              ),
              slider,
            ],
          );
        }
        return Row(
          children: [
            SizedBox(width: unit * 5, child: label),
            Expanded(child: slider),
            SizedBox(width: unit * 6, child: gain),
          ],
        );
      },
    );
  }
}
