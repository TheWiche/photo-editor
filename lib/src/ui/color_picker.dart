import 'package:flutter/material.dart';

import 'theme.dart';

const paletteColors = <int>[
  0xFFFFFFFF, 0xFFC8CCD2, 0xFF8A8F98, 0xFF4A4E56, 0xFF1E2025, 0xFF000000, //
  0xFFFF5A5F, 0xFFFF8A3D, 0xFFFFC93C, 0xFFB7E34A, 0xFF4CD787, 0xFF2EC4B6, //
  0xFF3FA7FF, 0xFF4F6FD8, 0xFF7B61FF, 0xFFC86DD7, 0xFFFF6FB1, 0xFFA0522D, //
  0xFFFFE3C4, 0xFFF4B183, 0xFFD08C60, 0xFF8D5524, 0xFF5B3A1E, 0xFF2F1B0C, //
];

String hexOf(int argb) =>
    '#${(argb & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

int? parseHex(String s) {
  var t = s.trim();
  if (t.startsWith('#')) t = t.substring(1);
  if (t.length == 3) t = t.split('').map((c) => '$c$c').join();
  if (t.length != 6) return null;
  final v = int.tryParse(t, radix: 16);
  return v == null ? null : 0xFF000000 | v;
}

/// A round swatch that opens [showColorPicker].
class ColorSwatchButton extends StatelessWidget {
  const ColorSwatchButton({
    super.key,
    required this.color,
    required this.onChanged,
    this.tooltip = 'Color',
  });

  final int color;
  final ValueChanged<int> onChanged;
  final String tooltip;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: '$tooltip: ${hexOf(color)}',
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: () async {
          final c = await showColorPicker(context, color);
          if (c != null) onChanged(c);
        },
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Container(
            width: 26,
            height: 26,
            decoration: BoxDecoration(
              color: Color(color),
              shape: BoxShape.circle,
              border: Border.all(color: AppColors.outline, width: 2),
            ),
          ),
        ),
      ),
    );
  }
}

Future<int?> showColorPicker(BuildContext context, int initial) =>
    showDialog<int>(
      context: context,
      builder: (_) => _ColorPickerDialog(initial: initial),
    );

class _ColorPickerDialog extends StatefulWidget {
  const _ColorPickerDialog({required this.initial});

  final int initial;

  @override
  State<_ColorPickerDialog> createState() => _ColorPickerDialogState();
}

class _ColorPickerDialogState extends State<_ColorPickerDialog> {
  late int _color = widget.initial;
  late final _hex = TextEditingController(text: hexOf(widget.initial));

  @override
  void dispose() {
    _hex.dispose();
    super.dispose();
  }

  void _pick(int c) {
    setState(() => _color = c);
    _hex.text = hexOf(c);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Elegir color'),
      content: SizedBox(
        width: 300,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final c in paletteColors)
                  Semantics(
                    button: true,
                    label: hexOf(c),
                    child: InkWell(
                      key: ValueKey('swatch-${hexOf(c)}'),
                      customBorder: const CircleBorder(),
                      onTap: () => _pick(c),
                      child: Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: Color(c),
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: c == _color
                                ? AppColors.accent
                                : AppColors.outline,
                            width: c == _color ? 3 : 1,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: Color(_color),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: AppColors.outline),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: _hex,
                    decoration: const InputDecoration(
                      labelText: 'Código hexadecimal',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                    onChanged: (v) {
                      final c = parseHex(v);
                      if (c != null) setState(() => _color = c);
                    },
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancelar'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _color),
          child: const Text('Aceptar'),
        ),
      ],
    );
  }
}
