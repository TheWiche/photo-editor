import 'package:flutter/material.dart' hide BlendMode;
import 'package:flutter/services.dart';

import '../editor/editor_controller.dart';
import '../editor/tools.dart';
import '../engine/engine.dart';
import 'adjustments_panel.dart';
import 'ai_tools.dart';
import 'app_scope.dart';
import 'canvas_view.dart';
import 'crop.dart';
import 'layers_panel.dart';
import 'text_dialog.dart';
import 'theme.dart';
import 'tips.dart';
import 'tool_options.dart';

/// Width from which side panels are shown instead of bottom sheets.
const wideLayoutBreakpoint = 820.0;

class EditorScreen extends StatefulWidget {
  const EditorScreen({super.key});

  @override
  State<EditorScreen> createState() => _EditorScreenState();
}

class _EditorScreenState extends State<EditorScreen> {
  CropController? _crop;
  bool _showTips = false;
  _PhonePanel _phonePanel = _PhonePanel.none;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadTips());
  }

  Future<void> _loadTips() async {
    if (!mounted) return;
    final services = AppScope.of(context).services;
    try {
      final seen = await services.readFlag(tipsSeenFlag);
      if (!seen && mounted) setState(() => _showTips = true);
    } catch (_) {
      // Tips are optional.
    }
  }

  void _dismissTips() {
    setState(() => _showTips = false);
    AppScope.of(context).services.writeFlag(tipsSeenFlag, true).ignore();
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onCropKey);
    _crop?.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------- crop

  void _startCrop(EditorController c) {
    final info = c.info;
    if (info == null || _crop != null) return;
    setState(() {
      _phonePanel = _PhonePanel.none;
      _crop = CropController(
        Size(info.width.toDouble(), info.height.toDouble()),
      );
    });
    HardwareKeyboard.instance.addHandler(_onCropKey);
  }

  /// Escape cancels and Enter applies while cropping, wherever focus is.
  bool _onCropKey(KeyEvent e) {
    if (e is! KeyDownEvent || _crop == null) return false;
    if (e.logicalKey == LogicalKeyboardKey.escape) {
      _cancelCrop();
      return true;
    }
    if (e.logicalKey == LogicalKeyboardKey.enter ||
        e.logicalKey == LogicalKeyboardKey.numpadEnter) {
      _applyCrop(AppScope.of(context).controller);
      return true;
    }
    return false;
  }

  void _cancelCrop() {
    HardwareKeyboard.instance.removeHandler(_onCropKey);
    final crop = _crop;
    setState(() => _crop = null);
    crop?.dispose();
  }

  Future<void> _applyCrop(EditorController c) async {
    final crop = _crop;
    if (crop == null) return;
    final full = crop.isFullImage;
    final (x, y, w, h) = crop.pixelRect;
    _cancelCrop();
    if (!full) await c.crop(x, y, w, h);
  }

  // ---------------------------------------------------------------- text

  /// Text tool: edit the tapped text layer or add a new one at [at].
  Future<void> _onTextRequest(LayerInfo? layer, DocPoint? at) async {
    final scope = AppScope.of(context);
    final c = scope.controller;
    if (layer != null) {
      await c.setActive(layer.id);
      if (!mounted) return;
      await editTextLayer(context, c, layer);
      return;
    }
    await addTextFlow(context, c, scope.tools, at: at);
  }

  // --------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final c = scope.controller;
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= wideLayoutBreakpoint;
        final body = _canvasArea(c, scope.tools, wide);
        return wide ? _wideLayout(c, body) : _phoneLayout(c, body);
      },
    );
  }

  Widget _canvasArea(EditorController c, ToolController tools, bool wide) {
    final crop = _crop;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (crop == null)
          ToolOptionsBar(
            controller: c,
            tools: tools,
            onAddText: () => _onTextRequest(null, null),
          ),
        Expanded(
          child: Stack(
            children: [
              Positioned.fill(
                child: ListenableBuilder(
                  listenable: Listenable.merge([c, tools]),
                  builder: (context, _) => CanvasView(
                    controller: c,
                    tools: tools,
                    crop: crop,
                    onTextRequest: _onTextRequest,
                    onSmartTap: (at, {required exclude}) => runSmartSelectTap(
                      context,
                      c,
                      tools,
                      at,
                      exclude: exclude,
                    ),
                    onDepthFocus: (at) {
                      tools.depthFocus = Offset(at.x, at.y);
                      AppScope.of(context).actions.depthPreview();
                    },
                  ),
                ),
              ),
              if (_showTips && crop == null)
                Positioned(
                  top: 12,
                  left: 12,
                  right: wide ? null : 12,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 380),
                    child: TipsCard(onDismiss: _dismissTips, wide: wide),
                  ),
                ),
              if (crop != null)
                Positioned(
                  left: 12,
                  right: 12,
                  bottom: 12,
                  child: Center(
                    child: CropBar(
                      controller: crop,
                      onCancel: _cancelCrop,
                      onApply: () => _applyCrop(c),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  List<_Tool> _toolButtons(ToolController tools) => [
    for (final t in Tool.values)
      _Tool(
        toolIcons[t]!,
        toolInfo[t]!.label,
        context.withShortcut(toolInfo[t]!.label, toolInfo[t]!.shortcut),
        () {
          if (_crop != null) _cancelCrop();
          tools.tool = t;
        },
        selected: tools.tool == t && _crop == null,
      ),
  ];

  List<_Tool> _imageActions(EditorController c) {
    final actions = AppScope.of(context).actions;
    return [
      _Tool(
        Icons.crop,
        'Recortar',
        'Recortar la imagen',
        () => _crop == null ? _startCrop(c) : _cancelCrop(),
        selected: _crop != null,
      ),
      _Tool(
        Icons.rotate_left,
        'Girar izq.',
        'Girar 90° a la izquierda',
        () => c.rotate(clockwise: false),
      ),
      _Tool(
        Icons.rotate_right,
        'Girar der.',
        'Girar 90° a la derecha',
        () => c.rotate(clockwise: true),
      ),
      _Tool(
        Icons.flip,
        'Voltear H',
        'Voltear horizontalmente (espejo)',
        () => c.flip(horizontal: true),
      ),
      _Tool(
        Icons.flip,
        'Voltear V',
        'Voltear verticalmente',
        () => c.flip(horizontal: false),
        quarterTurns: 1,
      ),
      _Tool(
        Icons.auto_fix_high_outlined,
        'Quitar fondo',
        'Quitar el fondo de la capa seleccionada',
        actions.removeBackground,
        accent: true,
      ),
      _Tool(
        Icons.zoom_out_map,
        'Ampliar',
        'Ampliar la imagen ×2 o ×4 con IA',
        actions.upscale,
        accent: true,
      ),
    ];
  }

  // ---------------------------------------------------------- wide layout

  Widget _wideLayout(EditorController c, Widget canvas) {
    final tools = AppScope.of(context).tools;
    final cropping = _crop != null;
    return Scaffold(
      appBar: PreferredSize(
        preferredSize: const Size.fromHeight(52),
        child: _TopBar(controller: c),
      ),
      body: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            width: 96,
            color: AppColors.panel,
            child: ListenableBuilder(
              listenable: tools,
              builder: (context, _) {
                final toolButtons = _toolButtons(tools);
                final actions = _imageActions(c);
                Widget group(List<Widget> buttons) =>
                    Wrap(spacing: 2, runSpacing: 2, children: buttons);
                Widget button(_Tool t, {bool enabled = true}) =>
                    _RailButton(tool: t, enabled: enabled);
                const divider = Padding(
                  padding: EdgeInsets.symmetric(vertical: 4, horizontal: 10),
                  child: Divider(),
                );
                // Two columns so every tool stays visible in short windows.
                return SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(
                    vertical: 8,
                    horizontal: 3,
                  ),
                  child: Column(
                    children: [
                      group([for (final t in toolButtons) button(t)]),
                      divider,
                      group([
                        for (final t in actions)
                          button(
                            t,
                            enabled:
                                !cropping || (t.selected && t != actions.last),
                          ),
                      ]),
                    ],
                  ),
                );
              },
            ),
          ),
          const VerticalDivider(width: 1),
          Expanded(child: canvas),
          const VerticalDivider(width: 1),
          const SizedBox(
            width: 320,
            child: ColoredBox(color: AppColors.panel, child: _SidePanel()),
          ),
        ],
      ),
    );
  }

  // --------------------------------------------------------- phone layout

  Widget _phoneLayout(EditorController c, Widget canvas) {
    final scope = AppScope.of(context);
    final tools = scope.tools;
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 12,
        title: ListenableBuilder(
          listenable: c,
          builder: (context, _) => _DocTitle(controller: c, compact: true),
        ),
        actions: [
          ListenableBuilder(
            listenable: c,
            builder: (context, _) => Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: 'Deshacer',
                  onPressed: c.canUndo ? c.undo : null,
                  icon: const Icon(Icons.undo),
                ),
                IconButton(
                  tooltip: 'Rehacer',
                  onPressed: c.canRedo ? c.redo : null,
                  icon: const Icon(Icons.redo),
                ),
                IconButton(
                  tooltip: 'Guardar proyecto',
                  onPressed: () => scope.actions.saveProject(),
                  icon: Icon(
                    c.isDirty ? Icons.save_outlined : Icons.cloud_done_outlined,
                  ),
                ),
              ],
            ),
          ),
          PopupMenuButton<String>(
            tooltip: 'Más opciones',
            onSelected: (v) {
              switch (v) {
                case 'export':
                  scope.actions.exportImage();
                case 'saveAs':
                  scope.actions.saveProject(asNew: true);
                case 'projects':
                  scope.actions.showProjects();
                case 'open':
                  scope.actions.openPhoto();
                case 'add':
                  scope.actions.addLayerFromFile();
                case 'models':
                  scope.actions.showModels();
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: 'export',
                child: ListTile(
                  leading: Icon(Icons.ios_share),
                  title: Text('Exportar imagen'),
                ),
              ),
              PopupMenuItem(
                value: 'saveAs',
                child: ListTile(
                  leading: Icon(Icons.save_as_outlined),
                  title: Text('Guardar como proyecto nuevo'),
                ),
              ),
              PopupMenuItem(
                value: 'projects',
                child: ListTile(
                  leading: Icon(Icons.collections_outlined),
                  title: Text('Mis proyectos'),
                ),
              ),
              PopupMenuItem(
                value: 'open',
                child: ListTile(
                  leading: Icon(Icons.folder_open_outlined),
                  title: Text('Abrir otra foto'),
                ),
              ),
              PopupMenuItem(
                value: 'add',
                child: ListTile(
                  leading: Icon(Icons.add_photo_alternate_outlined),
                  title: Text('Añadir imagen como capa'),
                ),
              ),
              PopupMenuItem(
                value: 'models',
                child: ListTile(
                  leading: Icon(Icons.memory),
                  title: Text('Modelos de IA'),
                ),
              ),
            ],
          ),
        ],
      ),
      // Panels are docked under the canvas (not modal) so the photo stays
      // visible while adjusting.
      body: Column(
        children: [
          Expanded(child: canvas),
          if (_phonePanel != _PhonePanel.none && _crop == null)
            _DockedPanel(
              height: MediaQuery.sizeOf(context).height * 0.42,
              onClose: () => setState(() => _phonePanel = _PhonePanel.none),
              child: _phonePanel == _PhonePanel.adjustments
                  ? const AdjustmentsPanel()
                  : const LayersPanel(),
            ),
        ],
      ),
      bottomNavigationBar: _crop != null
          ? null
          : ListenableBuilder(
              listenable: tools,
              builder: (context, _) => _PhoneToolbar(
                items: [
                  _Tool(
                    toolIcons[tools.tool]!,
                    toolInfo[tools.tool]!.label,
                    'Elegir herramienta',
                    () => _openSheet(
                      _ToolGrid(tools: _toolButtons(tools)),
                      title: 'Herramientas',
                    ),
                    selected: tools.tool != Tool.hand,
                  ),
                  _Tool(
                    Icons.tune,
                    'Ajustes',
                    'Brillo, contraste, saturación y curva',
                    () => _togglePanel(_PhonePanel.adjustments),
                    selected: _phonePanel == _PhonePanel.adjustments,
                  ),
                  _Tool(
                    Icons.layers_outlined,
                    'Capas',
                    'Capas, opacidad y fusión',
                    () => _togglePanel(_PhonePanel.layers),
                    selected: _phonePanel == _PhonePanel.layers,
                  ),
                  _Tool(Icons.crop, 'Recortar', 'Recortar la imagen', () {
                    _startCrop(c);
                  }),
                  _Tool(
                    Icons.more_horiz,
                    'Más',
                    'Girar, voltear, quitar fondo y ampliar',
                    () => _openSheet(
                      _ActionList(tools: _imageActions(c).sublist(1)),
                    ),
                  ),
                ],
              ),
            ),
    );
  }

  void _togglePanel(_PhonePanel p) =>
      setState(() => _phonePanel = _phonePanel == p ? _PhonePanel.none : p);

  void _openSheet(Widget child, {String? title}) {
    final scope = AppScope.of(context);
    showModalBottomSheet<void>(
      context: context,
      barrierColor: Colors.black26,
      builder: (_) => AppScope(
        controller: scope.controller,
        services: scope.services,
        actions: scope.actions,
        tools: scope.tools,
        child: SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (title != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                  child: Text(
                    title,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
              Flexible(child: SingleChildScrollView(child: child)),
            ],
          ),
        ),
      ),
    );
  }
}

enum _PhonePanel { none, adjustments, layers }

class _DockedPanel extends StatelessWidget {
  const _DockedPanel({
    required this.height,
    required this.onClose,
    required this.child,
  });

  final double height;
  final VoidCallback onClose;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: height,
      decoration: const BoxDecoration(
        color: AppColors.panel,
        border: Border(top: BorderSide(color: AppColors.outlineSoft)),
      ),
      child: Stack(
        children: [
          Positioned.fill(top: 12, child: child),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: Center(
              child: Tooltip(
                message: 'Cerrar panel',
                child: InkWell(
                  onTap: onClose,
                  borderRadius: BorderRadius.circular(8),
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 18, vertical: 2),
                    child: Icon(
                      Icons.keyboard_arrow_down,
                      size: 20,
                      color: AppColors.textMuted,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Tool {
  const _Tool(
    this.icon,
    this.label,
    this.tooltip,
    this.onPressed, {
    this.selected = false,
    this.accent = false,
    this.quarterTurns = 0,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback onPressed;
  final bool selected;
  final bool accent;
  final int quarterTurns;
}

class _RailButton extends StatelessWidget {
  const _RailButton({required this.tool, required this.enabled});

  final _Tool tool;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tool.tooltip,
      preferBelow: false,
      child: IconButton(
        isSelected: tool.selected,
        onPressed: enabled ? tool.onPressed : null,
        style: IconButton.styleFrom(
          fixedSize: const Size(40, 40),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
          backgroundColor: tool.selected ? const Color(0xFF23314D) : null,
          foregroundColor: tool.selected || tool.accent
              ? AppColors.accent
              : AppColors.text,
        ),
        icon: RotatedBox(
          quarterTurns: tool.quarterTurns,
          child: Icon(tool.icon, size: 20),
        ),
      ),
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({required this.controller});

  final EditorController controller;

  @override
  Widget build(BuildContext context) {
    final actions = AppScope.of(context).actions;
    final c = controller;
    return Material(
      color: AppColors.panel,
      child: Container(
        decoration: const BoxDecoration(
          border: Border(bottom: BorderSide(color: AppColors.outlineSoft)),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: ListenableBuilder(
          listenable: c,
          builder: (context, _) => Row(
            children: [
              Image.asset(
                'assets/brand/vora_mark.png',
                width: 24,
                height: 24,
                filterQuality: FilterQuality.medium,
              ),
              const SizedBox(width: 10),
              Text(
                'Vora',
                style: Theme.of(
                  context,
                ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 18),
              Expanded(child: _DocTitle(controller: c)),
              IconButton(
                tooltip: 'Modelos de IA descargados',
                onPressed: actions.showModels,
                icon: const Icon(Icons.memory),
              ),
              IconButton(
                tooltip: 'Mis proyectos',
                onPressed: actions.showProjects,
                icon: const Icon(Icons.collections_outlined),
              ),
              IconButton(
                tooltip: context.withShortcut('Abrir otra foto', 'Ctrl+O'),
                onPressed: actions.openPhoto,
                icon: const Icon(Icons.folder_open_outlined),
              ),
              const SizedBox(width: 4),
              IconButton(
                tooltip: context.withShortcut('Deshacer', 'Ctrl+Z'),
                onPressed: c.canUndo ? c.undo : null,
                icon: const Icon(Icons.undo),
              ),
              IconButton(
                tooltip: context.withShortcut('Rehacer', 'Ctrl+Mayús+Z'),
                onPressed: c.canRedo ? c.redo : null,
                icon: const Icon(Icons.redo),
              ),
              const SizedBox(width: 8),
              Tooltip(
                message: context.withShortcut(
                  'Guardar en «Mis proyectos»',
                  'Ctrl+S',
                ),
                child: OutlinedButton.icon(
                  onPressed: () => actions.saveProject(),
                  icon: const Icon(Icons.save_outlined, size: 18),
                  label: const Text('Guardar'),
                ),
              ),
              const SizedBox(width: 8),
              Tooltip(
                message: context.withShortcut('Exportar imagen', 'Ctrl+E'),
                child: FilledButton.icon(
                  onPressed: actions.exportImage,
                  icon: const Icon(Icons.file_download_outlined, size: 18),
                  label: const Text('Exportar'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DocTitle extends StatelessWidget {
  const _DocTitle({required this.controller, this.compact = false});

  final EditorController controller;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final info = controller.info;
    final name = controller.documentName ?? '';
    final size = info == null ? '' : '${info.width} × ${info.height} px';
    final status = controller.isDirty
        ? 'Sin guardar'
        : (controller.project != null ? 'Guardado' : '');
    final statusWidget = status.isEmpty
        ? const SizedBox.shrink()
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: controller.isDirty
                      ? const Color(0xFFFFC93C)
                      : const Color(0xFF4CD787),
                ),
              ),
              const SizedBox(width: 5),
              Text(
                status,
                key: const ValueKey('save-status'),
                style: text.bodySmall?.copyWith(color: AppColors.textMuted),
              ),
            ],
          );
    if (compact) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: text.titleSmall,
          ),
          Row(
            children: [
              Flexible(
                child: Text(
                  size,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodySmall?.copyWith(color: AppColors.textMuted),
                ),
              ),
              const SizedBox(width: 8),
              statusWidget,
            ],
          ),
        ],
      );
    }
    return Row(
      children: [
        Flexible(
          child: Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: text.bodyMedium,
          ),
        ),
        const SizedBox(width: 10),
        Text(size, style: text.bodySmall?.copyWith(color: AppColors.textMuted)),
        const SizedBox(width: 12),
        statusWidget,
      ],
    );
  }
}

class _SidePanel extends StatelessWidget {
  const _SidePanel();

  @override
  Widget build(BuildContext context) {
    return const DefaultTabController(
      length: 2,
      child: Column(
        children: [
          TabBar(
            tabs: [
              Tab(height: 42, text: 'Ajustes'),
              Tab(height: 42, text: 'Capas'),
            ],
          ),
          Expanded(
            child: TabBarView(
              physics: NeverScrollableScrollPhysics(),
              children: [AdjustmentsPanel(), LayersPanel()],
            ),
          ),
        ],
      ),
    );
  }
}

class _PhoneToolbar extends StatelessWidget {
  const _PhoneToolbar({required this.items});

  final List<_Tool> items;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Material(
      color: AppColors.panel,
      child: SafeArea(
        top: false,
        child: Container(
          height: 64,
          decoration: const BoxDecoration(
            border: Border(top: BorderSide(color: AppColors.outlineSoft)),
          ),
          child: Row(
            children: [
              for (final t in items)
                Expanded(
                  child: Tooltip(
                    message: t.tooltip,
                    child: InkWell(
                      onTap: t.onPressed,
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            t.icon,
                            size: 22,
                            color: t.selected ? AppColors.accent : null,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            t.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: text.labelSmall?.copyWith(
                              color: t.selected ? AppColors.accent : null,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Phone: grid of tools in a sheet.
class _ToolGrid extends StatelessWidget {
  const _ToolGrid({required this.tools});

  final List<_Tool> tools;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      child: Wrap(
        alignment: WrapAlignment.spaceEvenly,
        runSpacing: 8,
        children: [
          for (final t in tools)
            SizedBox(
              width: 104,
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () {
                  Navigator.pop(context);
                  t.onPressed();
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(12),
                    color: t.selected ? const Color(0xFF23314D) : null,
                  ),
                  child: Column(
                    children: [
                      Icon(
                        t.icon,
                        color: t.selected ? AppColors.accent : AppColors.text,
                      ),
                      const SizedBox(height: 6),
                      Text(
                        t.label,
                        style: text.labelMedium,
                        textAlign: TextAlign.center,
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ActionList extends StatelessWidget {
  const _ActionList({required this.tools});

  final List<_Tool> tools;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final t in tools)
            ListTile(
              leading: RotatedBox(
                quarterTurns: t.quarterTurns,
                child: Icon(t.icon, color: t.accent ? AppColors.accent : null),
              ),
              title: Text(t.tooltip),
              onTap: () {
                Navigator.pop(context);
                t.onPressed();
              },
            ),
        ],
      ),
    );
  }
}
