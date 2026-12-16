import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../editor/editor_controller.dart';
import 'adjustments_panel.dart';
import 'app_scope.dart';
import 'canvas_view.dart';
import 'crop.dart';
import 'layers_panel.dart';
import 'theme.dart';
import 'tips.dart';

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

  // --------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final c = scope.controller;
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= wideLayoutBreakpoint;
        final body = _canvasArea(c, wide);
        return wide ? _wideLayout(c, body) : _phoneLayout(c, body);
      },
    );
  }

  Widget _canvasArea(EditorController c, bool wide) {
    final crop = _crop;
    return Stack(
      children: [
        Positioned.fill(
          child: ListenableBuilder(
            listenable: c,
            builder: (context, _) => CanvasView(controller: c, crop: crop),
          ),
        ),
        if (_showTips && crop == null)
          Positioned(
            top: 12,
            left: 12,
            right: wide ? null : 12,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 360),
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
    );
  }

  List<_Tool> _tools(EditorController c) {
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
    ];
  }

  // ---------------------------------------------------------- wide layout

  Widget _wideLayout(EditorController c, Widget canvas) {
    final tools = _tools(c);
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
            width: 60,
            color: AppColors.panel,
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              children: [
                for (final (i, t) in tools.indexed) ...[
                  if (i == tools.length - 1)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 8, horizontal: 14),
                      child: Divider(),
                    ),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: _RailButton(
                      tool: t,
                      enabled: !cropping || t.selected,
                    ),
                  ),
                ],
              ],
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
    return Scaffold(
      appBar: AppBar(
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
              ],
            ),
          ),
          IconButton(
            tooltip: 'Exportar',
            onPressed: scope.actions.exportImage,
            icon: const Icon(Icons.ios_share),
          ),
          PopupMenuButton<String>(
            tooltip: 'Más opciones',
            onSelected: (v) {
              if (v == 'open') scope.actions.openPhoto();
              if (v == 'add') scope.actions.addLayerFromFile();
            },
            itemBuilder: (_) => const [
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
            ],
          ),
        ],
      ),
      // The panel is docked under the canvas (not a modal sheet) so the
      // photo stays visible while adjusting.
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
          : _PhoneToolbar(
              items: [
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
                  Icons.rotate_90_degrees_ccw_outlined,
                  'Girar',
                  'Girar y voltear',
                  () => _openSheet(
                    _TransformSheet(tools: _tools(c).sublist(1, 5)),
                  ),
                ),
                _Tool(
                  Icons.auto_fix_high_outlined,
                  'Quitar fondo',
                  'Quitar el fondo de la capa seleccionada',
                  scope.actions.removeBackground,
                ),
              ],
            ),
    );
  }

  void _togglePanel(_PhonePanel p) =>
      setState(() => _phonePanel = _phonePanel == p ? _PhonePanel.none : p);

  void _openSheet(Widget child) {
    final scope = AppScope.of(context);
    showModalBottomSheet<void>(
      context: context,
      barrierColor: Colors.black26,
      builder: (_) => AppScope(
        controller: scope.controller,
        services: scope.services,
        actions: scope.actions,
        child: SafeArea(child: child),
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
          fixedSize: const Size(44, 44),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          backgroundColor: tool.selected ? const Color(0xFF23314D) : null,
          foregroundColor: tool.accent ? AppColors.accent : AppColors.text,
        ),
        icon: RotatedBox(
          quarterTurns: tool.quarterTurns,
          child: Icon(tool.icon, size: 22),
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
              const Icon(Icons.filter_hdr_outlined, color: AppColors.accent, size: 22),
              const SizedBox(width: 10),
              Text(
                'Estudio Foto',
                style: Theme.of(context).textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: 18),
              Expanded(child: _DocTitle(controller: c)),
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
              const SizedBox(width: 10),
              Tooltip(
                message: context.withShortcut('Exportar imagen', 'Ctrl+S'),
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
    if (compact) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: text.titleSmall),
          Text(size, style: text.bodySmall?.copyWith(color: AppColors.textMuted)),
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

class _TransformSheet extends StatelessWidget {
  const _TransformSheet({required this.tools});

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
              leading: RotatedBox(quarterTurns: t.quarterTurns, child: Icon(t.icon)),
              title: Text(t.tooltip),
              onTap: t.onPressed,
            ),
        ],
      ),
    );
  }
}
