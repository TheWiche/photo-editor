import 'package:flutter/material.dart';

import 'app_scope.dart';
import 'projects_view.dart';
import 'theme.dart';

class WelcomeScreen extends StatelessWidget {
  const WelcomeScreen({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: AppScope.of(context).controller,
    builder: (context, _) => _build(context),
  );

  Widget _build(BuildContext context) {
    final scope = AppScope.of(context);
    final text = Theme.of(context).textTheme;
    final desktop = context.isDesktop;
    final hasProjects = scope.controller.projects.isNotEmpty;

    return Scaffold(
      backgroundColor: AppColors.canvas,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: hasProjects ? 720 : 460),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const _AppMark(),
                  const SizedBox(height: 28),
                  Text(
                    'Estudio Foto',
                    style: text.headlineMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.5,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Edita tus fotos por capas. Todo se procesa en tu '
                    'dispositivo: tus imágenes no se suben a ningún sitio.',
                    style: text.bodyLarge?.copyWith(
                      color: AppColors.textMuted,
                      height: 1.45,
                    ),
                  ),
                  const SizedBox(height: 28),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: scope.actions.openPhoto,
                      icon: const Icon(Icons.photo_library_outlined),
                      label: const Text('Abrir foto'),
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 18),
                        textStyle: text.titleMedium,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    desktop
                        ? 'JPG, PNG o WebP · Atajo: Ctrl+O'
                        : 'Formatos admitidos: JPG, PNG y WebP',
                    style: text.bodySmall?.copyWith(color: AppColors.textMuted),
                  ),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(
                      onPressed: () => showLicensePage(
                        context: context,
                        applicationName: 'Estudio Foto',
                      ),
                      child: const Text('Licencias'),
                    ),
                  ),
                  const SizedBox(height: 24),
                  if (hasProjects) ...[
                    Text(
                      'Mis proyectos',
                      style: text.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Continúa donde lo dejaste.',
                      style: text.bodySmall?.copyWith(
                        color: AppColors.textMuted,
                      ),
                    ),
                    ProjectsGrid(
                      controller: scope.controller,
                      onOpen: scope.actions.openProject,
                      shrinkWrap: true,
                    ),
                  ] else ...[
                    const _Feature(
                      icon: Icons.layers_outlined,
                      title: 'Capas, texto y pincel',
                      body:
                          'Combina imágenes, escribe, pinta y borra con '
                          'opacidad y modos de fusión.',
                    ),
                    const _Feature(
                      icon: Icons.tune,
                      title: 'Ajustes y selecciones',
                      body:
                          'Brillo, contraste, saturación y curva sin '
                          'estropear el original. Selecciona con lazo o '
                          'varita mágica.',
                    ),
                    const _Feature(
                      icon: Icons.auto_fix_high_outlined,
                      title: 'Quitar fondo',
                      body:
                          'Recorta personas y objetos automáticamente con '
                          'un modelo que funciona sin conexión.',
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AppMark extends StatelessWidget {
  const _AppMark();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 56,
      height: 56,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF8FB5FF), Color(0xFF4F6FD8)],
        ),
      ),
      child: const Icon(
        Icons.filter_hdr_outlined,
        color: Colors.white,
        size: 30,
      ),
    );
  }
}

class _Feature extends StatelessWidget {
  const _Feature({required this.icon, required this.title, required this.body});

  final IconData icon;
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: AppColors.panelHigh,
              borderRadius: BorderRadius.circular(9),
              border: Border.all(color: AppColors.outlineSoft),
            ),
            child: Icon(icon, size: 19, color: AppColors.accent),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: text.titleSmall),
                const SizedBox(height: 2),
                Text(
                  body,
                  style: text.bodyMedium?.copyWith(
                    color: AppColors.textMuted,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
