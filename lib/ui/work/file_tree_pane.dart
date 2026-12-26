import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/i18n.dart';
import '../../core/util.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/code_block.dart';
import '../widgets/common.dart';

/// Read-only remote workspace file tree browser with path breadcrumbs, live
/// search filter, and syntax-highlighted file preview.
class FileTreePane extends StatefulWidget {
  const FileTreePane({super.key, required this.workspaceId, this.transport, this.initialEntries, this.onMentionFile});

  final String workspaceId;
  final WorkTransportClient? transport;
  final List<WorkFileEntry>? initialEntries;
  final ValueChanged<String>? onMentionFile;

  @override
  State<FileTreePane> createState() => _FileTreePaneState();
}

class _FileTreePaneState extends State<FileTreePane> {
  final _searchCtrl = TextEditingController();
  String _currentPath = '';
  String _query = '';
  List<WorkFileEntry> _entries = const [];
  bool _loading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (widget.initialEntries != null) {
      _entries = widget.initialEntries!;
    } else if (widget.transport != null && widget.workspaceId.isNotEmpty) {
      unawaited(_loadPath(''));
    }
  }

  @override
  void didUpdateWidget(FileTreePane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialEntries != null && widget.initialEntries != oldWidget.initialEntries) {
      _entries = widget.initialEntries!;
    } else if (widget.workspaceId != oldWidget.workspaceId || widget.transport != oldWidget.transport) {
      _currentPath = '';
      if (widget.transport != null && widget.workspaceId.isNotEmpty) {
        unawaited(_loadPath(''));
      }
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadPath(String path) async {
    final transport = widget.transport;
    if (transport == null) {
      setState(() => _currentPath = path);
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
      _currentPath = path;
    });
    try {
      final list = await transport.listFiles(widget.workspaceId, path: path, depth: 2);
      if (mounted) {
        setState(() => _entries = list);
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _openFile(WorkFileEntry entry) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final transport = widget.transport;
    if (transport == null) {
      toast(context, t('节点离线，无法读取远程文件内容', 'Node offline; cannot read remote file'), error: true);
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => _RemoteFileViewerSheet(
        transport: transport,
        workspaceId: widget.workspaceId,
        entry: entry,
        onMention: widget.onMentionFile == null
            ? null
            : () {
                Navigator.of(ctx).pop();
                widget.onMentionFile!(entry.path);
              },
      ),
    );
  }

  List<WorkFileEntry> _visibleEntries() {
    List<WorkFileEntry> base;
    if (widget.transport == null && _currentPath.isNotEmpty) {
      base = _findChildrenAt(_entries, _currentPath) ?? _entries;
    } else {
      base = _entries;
    }

    final q = _query.trim().toLowerCase();
    final filtered = q.isEmpty
        ? [...base]
        : _flatten(base).where((e) => e.name.toLowerCase().contains(q) || e.path.toLowerCase().contains(q)).toList();

    filtered.sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return filtered;
  }

  List<WorkFileEntry>? _findChildrenAt(List<WorkFileEntry> items, String targetPath) {
    for (final item in items) {
      if (item.path == targetPath) return item.children;
      if (item.children.isNotEmpty) {
        final found = _findChildrenAt(item.children, targetPath);
        if (found != null) return found;
      }
    }
    return null;
  }

  List<WorkFileEntry> _flatten(List<WorkFileEntry> items) {
    final out = <WorkFileEntry>[];
    for (final item in items) {
      out.add(item);
      if (item.children.isNotEmpty) out.addAll(_flatten(item.children));
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final segments = _currentPath.split('/').where((s) => s.isNotEmpty).toList();
    final visible = _visibleEntries();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 6),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('file-tree-search'),
                  controller: _searchCtrl,
                  autofocus: false,
                  onChanged: (v) => setState(() => _query = v),
                  style: theme.textTheme.bodySmall,
                  decoration: InputDecoration(
                    isDense: true,
                    prefixIcon: const Icon(Icons.search_rounded, size: 17),
                    suffixIcon: _query.isEmpty
                        ? null
                        : IconButton(
                            iconSize: 16,
                            onPressed: () {
                              _searchCtrl.clear();
                              setState(() => _query = '');
                            },
                            icon: const Icon(Icons.close_rounded),
                          ),
                    hintText: t('搜索文件或路径…', 'Filter files or paths…'),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    border: OutlineInputBorder(
                      borderRadius: MewRadius.rPill,
                      borderSide: BorderSide(color: mew.cardBorder),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: MewRadius.rPill,
                      borderSide: BorderSide(color: mew.cardBorder),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                tooltip: t('刷新文件树', 'Refresh tree'),
                visualDensity: VisualDensity.compact,
                onPressed: _loading ? null : () => unawaited(_loadPath(_currentPath)),
                icon: _loading
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.refresh_rounded, size: 19),
              ),
            ],
          ),
        ),
        SizedBox(
          key: const ValueKey('file-tree-breadcrumbs'),
          height: 32,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            children: [
              _crumb(context, label: t('根目录', 'root'), active: segments.isEmpty, onTap: () => unawaited(_loadPath(''))),
              for (var i = 0; i < segments.length; i++) ...[
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: Icon(Icons.chevron_right_rounded, size: 15, color: scheme.onSurfaceVariant),
                ),
                _crumb(
                  context,
                  label: segments[i],
                  active: i == segments.length - 1,
                  onTap: () => unawaited(_loadPath(segments.sublist(0, i + 1).join('/'))),
                ),
              ],
            ],
          ),
        ),
        const Divider(height: 1),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(14),
            child: Text(_error!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
          ),
        Expanded(
          child: visible.isEmpty
              ? EmptyState(
                  icon: Icons.folder_open_rounded,
                  title: _loading
                      ? t('正在加载文件树…', 'Loading workspace files…')
                      : (_query.isNotEmpty ? t('没有匹配的文件', 'No matching files') : t('目录为空', 'Directory is empty')),
                )
              : ListView.separated(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                  itemCount: visible.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 2),
                  itemBuilder: (context, index) {
                    final entry = visible[index];
                    return ListTile(
                      key: ValueKey('file-entry-${entry.path}'),
                      dense: true,
                      visualDensity: const VisualDensity(vertical: -2),
                      shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                      leading: Icon(
                        entry.isDir ? Icons.folder_rounded : _iconForFile(entry.name),
                        size: 19,
                        color: entry.isDir ? scheme.primary : scheme.onSurfaceVariant,
                      ),
                      title: Text(
                        entry.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontWeight: entry.isDir ? FontWeight.w600 : FontWeight.w500,
                        ),
                      ),
                      subtitle: _query.isNotEmpty && entry.path != entry.name
                          ? Text(
                              entry.path,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                            )
                          : null,
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (entry.gitStatus != null && entry.gitStatus!.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(right: 6),
                              child: MewPillBadge(
                                label: entry.gitStatus!,
                                color: entry.gitStatus == 'D'
                                    ? scheme.error
                                    : entry.gitStatus == 'A'
                                    ? mew.success
                                    : mew.warning,
                                compact: true,
                              ),
                            ),
                          if (!entry.isDir && entry.size > 0)
                            Text(
                              formatBytes(entry.size),
                              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          if (entry.isDir) Icon(Icons.chevron_right_rounded, size: 17, color: scheme.onSurfaceVariant),
                        ],
                      ),
                      onTap: () {
                        if (entry.isDir) {
                          unawaited(_loadPath(entry.path));
                        } else {
                          unawaited(_openFile(entry));
                        }
                      },
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _crumb(BuildContext context, {required String label, required bool active, required VoidCallback onTap}) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: MewRadius.rPill,
      onTap: active ? null : onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelMedium?.copyWith(
            color: active ? scheme.primary : scheme.onSurfaceVariant,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
      ),
    );
  }

  IconData _iconForFile(String name) {
    final lower = name.toLowerCase();
    if (lower.endsWith('.dart') || lower.endsWith('.go') || lower.endsWith('.ts') || lower.endsWith('.py')) {
      return Icons.code_rounded;
    }
    if (lower.endsWith('.md') || lower.endsWith('.txt')) return Icons.article_outlined;
    if (lower.endsWith('.json') || lower.endsWith('.yaml') || lower.endsWith('.yml') || lower.endsWith('.toml')) {
      return Icons.data_object_rounded;
    }
    if (lower.endsWith('.png') || lower.endsWith('.jpg') || lower.endsWith('.svg')) {
      return Icons.image_outlined;
    }
    return Icons.insert_drive_file_outlined;
  }
}

class _RemoteFileViewerSheet extends StatefulWidget {
  const _RemoteFileViewerSheet({
    required this.transport,
    required this.workspaceId,
    required this.entry,
    this.onMention,
  });

  final WorkTransportClient transport;
  final String workspaceId;
  final WorkFileEntry entry;
  final VoidCallback? onMention;

  @override
  State<_RemoteFileViewerSheet> createState() => _RemoteFileViewerSheetState();
}

class _RemoteFileViewerSheetState extends State<_RemoteFileViewerSheet> {
  late final Future<WorkFileContent> _future = widget.transport.readFile(widget.workspaceId, widget.entry.path);

  String? _ext(String path) {
    final dot = path.lastIndexOf('.');
    return dot > 0 && dot < path.length - 1 ? path.substring(dot + 1) : null;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.78,
      maxChildSize: 0.96,
      minChildSize: 0.4,
      builder: (ctx, scroll) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 0, 10, 8),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(widget.entry.name, style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
                      Text(
                        widget.entry.path,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                if (widget.onMention != null)
                  TextButton.icon(
                    onPressed: widget.onMention,
                    icon: const Icon(Icons.alternate_email_rounded, size: 16),
                    label: Text(t('引用路径', 'Mention')),
                  ),
                IconButton(
                  tooltip: t('复制路径', 'Copy path'),
                  onPressed: () => unawaited(copyText(ctx, widget.entry.path)),
                  icon: const Icon(Icons.copy_rounded, size: 18),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: FutureBuilder<WorkFileContent>(
              future: _future,
              builder: (context, snapshot) {
                if (snapshot.connectionState == ConnectionState.waiting) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (snapshot.hasError) {
                  return Center(
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Text('${snapshot.error}', style: TextStyle(color: theme.colorScheme.error)),
                    ),
                  );
                }
                final file = snapshot.data!;
                if (file.isBinary) {
                  return Center(
                    child: Text(
                      t('二进制文件（${formatBytes(file.size)}），不支持文本预览', 'Binary file (${formatBytes(file.size)})'),
                    ),
                  );
                }
                return SingleChildScrollView(
                  controller: scroll,
                  padding: const EdgeInsets.all(12),
                  child: CodeBlock(code: file.content, language: _ext(file.path), lineNumbers: true, wrap: false),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
