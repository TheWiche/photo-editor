import 'package:flutter/material.dart';

import '../editor/editor_controller.dart';
import '../services/project_store.dart';
import 'app_scope.dart';
import 'theme.dart';

const _months = [
  'ene', 'feb', 'mar', 'abr', 'may', 'jun', //
  'jul', 'ago', 'sep', 'oct', 'nov', 'dic',
];

String formatDate(DateTime d, {DateTime? now}) {
  final n = now ?? DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  final time = '${two(d.hour)}:${two(d.minute)}';
  final today = DateTime(n.year, n.month, n.day);
  final day = DateTime(d.year, d.month, d.day);
  final diff = today.difference(day).inDays;
  if (diff == 0) return 'Hoy, $time';
  if (diff == 1) return 'Ayer, $time';
  final year = d.year == n.year ? '' : ' ${d.year}';
  return '${d.day} ${_months[d.month - 1]}$year, $time';
}

Future<String?> askProjectName(
  BuildContext context, {
  required String initial,
  required String title,
  required String action,
}) => showDialog<String>(
  context: context,
  builder: (_) => _NameDialog(initial: initial, title: title, action: action),
);

class _NameDialog extends StatefulWidget {
  const _NameDialog({
    required this.initial,
    required this.title,
    required this.action,
  });

  final String initial;
  final String title;
  final String action;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  // Owned by the state so it outlives the closing animation.
  late final _ctrl = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final v = _ctrl.text.trim();
    if (v.isNotEmpty) Navigator.pop(context, v);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 360,
        child: TextField(
          key: const ValueKey('project-name'),
          controller: _ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Nombre del proyecto',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (_) => _submit(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancelar'),
        ),
        FilledButton(onPressed: _submit, child: Text(widget.action)),
      ],
    );
  }
}

/// Grid of saved projects with open / rename / delete.
class ProjectsGrid extends StatelessWidget {
  const ProjectsGrid({
    super.key,
    required this.controller,
    required this.onOpen,
    this.shrinkWrap = false,
  });

  final EditorController controller;
  final ValueChanged<ProjectEntry> onOpen;
  final bool shrinkWrap;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final items = controller.projects;
        if (items.isEmpty) {
          return Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              'Aún no has guardado ningún proyecto. Usa «Guardar» en el '
              'editor para conservar capas y texto y seguir más tarde.',
              textAlign: TextAlign.center,
              style: Theme.of(
                context,
              ).textTheme.bodyMedium?.copyWith(color: AppColors.textMuted),
            ),
          );
        }
        return GridView.builder(
          shrinkWrap: shrinkWrap,
          physics: shrinkWrap ? const NeverScrollableScrollPhysics() : null,
          padding: const EdgeInsets.all(12),
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: 220,
            mainAxisSpacing: 12,
            crossAxisSpacing: 12,
            childAspectRatio: 0.92,
          ),
          itemCount: items.length,
          itemBuilder: (context, i) => _ProjectCard(
            entry: items[i],
            controller: controller,
            onOpen: onOpen,
          ),
        );
      },
    );
  }
}

class _ProjectCard extends StatelessWidget {
  const _ProjectCard({
    required this.entry,
    required this.controller,
    required this.onOpen,
  });

  final ProjectEntry entry;
  final EditorController controller;
  final ValueChanged<ProjectEntry> onOpen;

  Future<void> _rename(BuildContext context) async {
    final name = await askProjectName(
      context,
      initial: entry.name,
      title: 'Renombrar proyecto',
      action: 'Renombrar',
    );
    if (name != null && name != entry.name) {
      await controller.renameProject(entry, name);
    }
  }

  Future<void> _delete(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('¿Eliminar el proyecto?'),
        content: Text(
          '«${entry.name}» se borrará de este dispositivo. Esta acción no se '
          'puede deshacer.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.danger,
              foregroundColor: const Color(0xFF3A0B07),
            ),
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Eliminar'),
          ),
        ],
      ),
    );
    if (ok == true) await controller.deleteProject(entry);
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final thumb = entry.thumbnail;
    return Material(
      color: AppColors.panelHigh,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: AppColors.outlineSoft),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => onOpen(entry),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: ColoredBox(
                color: AppColors.canvas,
                child: thumb == null
                    ? const _ThumbPlaceholder()
                    : Image.memory(
                        thumb,
                        fit: BoxFit.contain,
                        gaplessPlayback: true,
                        errorBuilder: (_, _, _) => const _ThumbPlaceholder(),
                      ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 2, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          entry.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: text.titleSmall,
                        ),
                        Text(
                          formatDate(entry.modified),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: text.bodySmall?.copyWith(
                            color: AppColors.textMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                  PopupMenuButton<String>(
                    tooltip: 'Opciones de «${entry.name}»',
                    icon: const Icon(Icons.more_vert, size: 20),
                    onSelected: (v) {
                      switch (v) {
                        case 'open':
                          onOpen(entry);
                        case 'rename':
                          _rename(context);
                        case 'delete':
                          _delete(context);
                      }
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: 'open', child: Text('Abrir')),
                      PopupMenuItem(value: 'rename', child: Text('Renombrar')),
                      PopupMenuItem(value: 'delete', child: Text('Eliminar')),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ThumbPlaceholder extends StatelessWidget {
  const _ThumbPlaceholder();

  @override
  Widget build(BuildContext context) => const Center(
    child: Icon(Icons.image_outlined, color: AppColors.textMuted, size: 32),
  );
}

/// Full-screen "Mis proyectos", opened from the editor.
class ProjectsPage extends StatelessWidget {
  const ProjectsPage({super.key, required this.scope});

  final AppScope scope;

  @override
  Widget build(BuildContext context) {
    return AppScope(
      controller: scope.controller,
      services: scope.services,
      actions: scope.actions,
      tools: scope.tools,
      child: Scaffold(
        appBar: AppBar(title: const Text('Mis proyectos')),
        body: ProjectsGrid(
          controller: scope.controller,
          onOpen: (e) {
            Navigator.pop(context);
            scope.actions.openProject(e);
          },
        ),
      ),
    );
  }
}
