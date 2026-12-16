import 'package:flutter/material.dart';

import 'app_scope.dart';
import 'theme.dart';

const tipsSeenFlag = 'tips_seen_v1';

/// Brief first-run tips over the canvas.
class TipsCard extends StatelessWidget {
  const TipsCard({super.key, required this.onDismiss, required this.wide});

  final VoidCallback onDismiss;
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final desktop = context.isDesktop;
    final tips = <(IconData, String)>[
      desktop
          ? (
              Icons.mouse_outlined,
              'Rueda: zoom. Arrastra con el botón central o con Espacio pulsado para moverte, con cualquier herramienta.',
            )
          : (
              Icons.pinch_outlined,
              'Dos dedos para moverte y hacer zoom, con cualquier herramienta.',
            ),
      wide
          ? (
              Icons.view_sidebar_outlined,
              'Herramientas a la izquierda; ajustes y capas a la derecha.',
            )
          : (
              Icons.space_dashboard_outlined,
              'Herramientas, ajustes y capas están en la barra inferior.',
            ),
      (
        Icons.layers_outlined,
        'Pincel, ajustes y movimientos se aplican a la capa seleccionada.',
      ),
      desktop
          ? (
              Icons.keyboard_outlined,
              'Ctrl+Z deshace, Ctrl+S guarda el proyecto y Ctrl+E exporta. Cada herramienta tiene su letra: pasa el ratón por encima para verla.',
            )
          : (
              Icons.save_outlined,
              'Guarda en «Mis proyectos» para seguir más tarde; también se hace una copia automática.',
            ),
    ];
    return Material(
      color: AppColors.panelHigh,
      elevation: 3,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: AppColors.outline),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.lightbulb_outline,
                  size: 18,
                  color: AppColors.accent,
                ),
                const SizedBox(width: 8),
                Text('Primeros pasos', style: text.titleSmall),
              ],
            ),
            const SizedBox(height: 10),
            for (final (icon, tip) in tips)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(icon, size: 16, color: AppColors.textMuted),
                    const SizedBox(width: 10),
                    Expanded(child: Text(tip, style: text.bodyMedium)),
                  ],
                ),
              ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: onDismiss,
                child: const Text('Entendido'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
