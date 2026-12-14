import 'dart:io' show Platform, Process;

import 'package:flutter/material.dart';

import '../config/memo_theme_presets.dart';
import '../data/models.dart';

class MemoSettingsSheet extends StatefulWidget {
  const MemoSettingsSheet({
    required this.initial,
    required this.appLocale,
    required this.onAppLocaleChanged,
    this.onOpenSyncHub,
    this.syncLineApple = '',
    this.syncLineGoogle = '',
    super.key,
  });

  /// Locales offered for app writing / dictation alignment (also used as `MaterialApp.supportedLocales`).
  static const List<Locale> supportedWritingLocales = <Locale>[
    Locale('en', 'US'),
    Locale('en', 'GB'),
    Locale('ko', 'KR'),
    Locale('ja', 'JP'),
    Locale('zh', 'CN'),
    Locale('zh', 'TW'),
    Locale('es', 'ES'),
    Locale('fr', 'FR'),
    Locale('de', 'DE'),
    Locale('pt', 'BR'),
    Locale('vi', 'VN'),
    Locale('th', 'TH'),
    Locale('it', 'IT'),
  ];

  static Locale resolveSupportedWritingLocale(Locale candidate) {
    for (final Locale s in supportedWritingLocales) {
      if (s.languageCode == candidate.languageCode &&
          s.countryCode == candidate.countryCode) {
        return s;
      }
    }
    for (final Locale s in supportedWritingLocales) {
      if (s.languageCode == candidate.languageCode) {
        return s;
      }
    }
    return supportedWritingLocales.first;
  }

  static String writingLocaleDisplayName(Locale l) {
    final String key = '${l.languageCode}_${l.countryCode ?? ''}';
    return switch (key) {
      'en_US' => 'English (United States)',
      'en_GB' => 'English (United Kingdom)',
      'ko_KR' => 'Korean',
      'ja_JP' => 'Japanese',
      'zh_CN' => 'Chinese (Simplified)',
      'zh_TW' => 'Chinese (Traditional)',
      'es_ES' => 'Spanish',
      'fr_FR' => 'French',
      'de_DE' => 'German',
      'pt_BR' => 'Portuguese (Brazil)',
      'vi_VN' => 'Vietnamese',
      'th_TH' => 'Thai',
      'it_IT' => 'Italian',
      _ => l.toLanguageTag(),
    };
  }

  final MemoUiSettings initial;
  final Locale appLocale;
  final ValueChanged<Locale> onAppLocaleChanged;

  /// Opens the full sync sheet (iCloud where supported, Google, file backup).
  final VoidCallback? onOpenSyncHub;
  final String syncLineApple;
  final String syncLineGoogle;

  @override
  State<MemoSettingsSheet> createState() => _MemoSettingsSheetState();
}

class _MemoSettingsSheetState extends State<MemoSettingsSheet> {
  late MemoUiSettings _draft;
  static const List<String> _fontFamilies = <String>[
    'System',
    'SF Pro Text',
    'Helvetica Neue',
    'Arial',
    'Times New Roman',
    'Courier New',
  ];

  static const List<Color> _palette = <Color>[
    Color(0xFFEFF5FF),
    Color(0xFFFFF4E6),
    Color(0xFFEEFCE8),
    Color(0xFFFFEDF2),
    Color(0xFFE8EEFF),
    Color(0xFFEAFBF8),
  ];

  @override
  void initState() {
    super.initState();
    _draft = widget.initial;
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Container(
          margin: const EdgeInsets.all(12),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: const Color(0xFFE2E8F3)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                widget.onOpenSyncHub != null ? 'Settings' : 'Customize',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 14),
              Text(
                'Writing & dictation',
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: const Color(0xFF15243A),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Apple dictation follows the keyboard language you use while typing. '
                'Pick the same language here so the app’s spelling and formatting match what you dictate. '
                'This choice is saved on this device.',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  height: 1.35,
                  color: const Color(0xFF4A5D73),
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'Current: ${MemoSettingsSheet.writingLocaleDisplayName(widget.appLocale)}',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: const Color(0xFF2B3F55),
                ),
              ),
              const SizedBox(height: 8),
              DropdownMenu<Locale>(
                key: ValueKey<String>(widget.appLocale.toLanguageTag()),
                initialSelection:
                    MemoSettingsSheet.resolveSupportedWritingLocale(
                      widget.appLocale,
                    ),
                label: const Text('App writing language'),
                expandedInsets: EdgeInsets.zero,
                dropdownMenuEntries: MemoSettingsSheet.supportedWritingLocales
                    .map(
                      (Locale loc) => DropdownMenuEntry<Locale>(
                        value: loc,
                        label: MemoSettingsSheet.writingLocaleDisplayName(loc),
                      ),
                    )
                    .toList(),
                onSelected: (Locale? next) {
                  if (next == null) {
                    return;
                  }
                  final Locale resolved =
                      MemoSettingsSheet.resolveSupportedWritingLocale(next);
                  widget.onAppLocaleChanged(resolved);
                },
              ),
              if (Platform.isMacOS) ...<Widget>[
                const SizedBox(height: 6),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () async {
                      try {
                        await Process.run('open', <String>[
                          'x-apple.systempreferences:com.apple.preference.keyboard?Dictation',
                        ]);
                      } catch (_) {}
                    },
                    icon: const Icon(Icons.keyboard_outlined, size: 20),
                    label: const Text('Open Keyboard & Dictation (macOS)'),
                  ),
                ),
              ],
              if (Platform.isIOS) ...<Widget>[
                const SizedBox(height: 4),
                Text(
                  'To add dictation languages: Settings → General → Keyboard → Dictation → Dictation Languages.',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    height: 1.35,
                    color: const Color(0xFF4A5D73),
                  ),
                ),
              ],
              if (widget.onOpenSyncHub != null) ...<Widget>[
                const SizedBox(height: 16),
                Text(
                  'Sync & backup',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: const Color(0xFF15243A),
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  widget.syncLineApple,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    height: 1.35,
                    color: const Color(0xFF2B3F55),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  widget.syncLineGoogle,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    height: 1.35,
                    color: const Color(0xFF2B3F55),
                  ),
                ),
                const SizedBox(height: 10),
                FilledButton.tonalIcon(
                  onPressed: widget.onOpenSyncHub,
                  icon: const Icon(Icons.cloud_sync_rounded),
                  label: const Text('Choose sync (iCloud / Google / files)'),
                ),
                const SizedBox(height: 6),
                Text(
                  'Pick iCloud on iPhone & Mac, Google on other platforms, or export a file.',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    height: 1.35,
                    color: const Color(0xFF4A5D73),
                  ),
                ),
                const SizedBox(height: 18),
                Text(
                  'Look & feel',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ] else ...[
                const SizedBox(height: 12),
              ],
              if (widget.onOpenSyncHub == null) const SizedBox(height: 12),
              Text(
                'Color preset',
                style: Theme.of(
                  context,
                ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: MemoThemePresets.all
                    .map(
                      (MemoThemePreset preset) => ChoiceChip(
                        label: Text(preset.label),
                        selected: _draft.themePresetId == preset.id,
                        onSelected: (bool selected) {
                          if (!selected) {
                            return;
                          }
                          setState(() {
                            _draft = preset.settings.copyWith(
                              transparency: _draft.transparency,
                              tileScale: _draft.tileScale,
                              fontScale: _draft.fontScale,
                              fontFamily: _draft.fontFamily,
                              confirmTrash: _draft.confirmTrash,
                              themePresetId: preset.id,
                            );
                          });
                        },
                      ),
                    )
                    .toList(),
              ),
              const SizedBox(height: 12),
              Text(
                'Square tint',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: _palette
                    .map(
                      (color) => _ColorCircle(
                        color: color,
                        selected:
                            _draft.primaryColor.toARGB32() == color.toARGB32(),
                        onTap: () => setState(
                          () => _draft = _draft.copyWith(primaryColor: color),
                        ),
                      ),
                    )
                    .toList(),
              ),
              const SizedBox(height: 12),
              Text('Accent', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children:
                    <Color>[
                          const Color(0xFF3F7BFF),
                          const Color(0xFF23A559),
                          const Color(0xFFFF7A2F),
                          const Color(0xFF5C6BC0),
                          const Color(0xFF00897B),
                        ]
                        .map(
                          (color) => _ColorCircle(
                            color: color,
                            selected:
                                _draft.accentColor.toARGB32() ==
                                color.toARGB32(),
                            onTap: () => setState(
                              () =>
                                  _draft = _draft.copyWith(accentColor: color),
                            ),
                          ),
                        )
                        .toList(),
              ),
              const SizedBox(height: 12),
              Text('Square transparency'),
              Slider(
                value: _draft.transparency,
                min: 0.35,
                max: 1.0,
                onChanged: (value) => setState(
                  () => _draft = _draft.copyWith(transparency: value),
                ),
              ),
              Text('Square size'),
              Slider(
                value: _draft.tileScale,
                min: 0.8,
                max: 1.25,
                onChanged: (value) =>
                    setState(() => _draft = _draft.copyWith(tileScale: value)),
              ),
              const SizedBox(height: 12),
              Text(
                'Reading size',
                style: Theme.of(
                  context,
                ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 4),
              Text(
                'Larger text helps on small screens and for tired eyes. This only '
                'changes note body size inside memos (not the home board tiles).',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  height: 1.35,
                  color: const Color(0xFF4A5D73),
                ),
              ),
              const SizedBox(height: 6),
              Text('Note text size'),
              Slider(
                value: _draft.fontScale.clamp(0.75, 1.75),
                min: 0.75,
                max: 1.75,
                divisions: 20,
                label: '${(_draft.fontScale.clamp(0.75, 1.75) * 100).round()}%',
                onChanged: (value) => setState(
                  () => _draft = _draft.copyWith(
                    fontScale: value.clamp(0.75, 1.75),
                  ),
                ),
              ),
              Text('Font family'),
              DropdownButtonFormField<String>(
                initialValue: _fontFamilies.contains(_draft.fontFamily)
                    ? _draft.fontFamily
                    : 'System',
                items: _fontFamilies
                    .map(
                      (name) => DropdownMenuItem<String>(
                        value: name,
                        child: Text(name),
                      ),
                    )
                    .toList(),
                onChanged: (value) {
                  if (value == null) return;
                  setState(() => _draft = _draft.copyWith(fontFamily: value));
                },
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 16),
              const Divider(),
              const SizedBox(height: 8),
              Text(
                'Advanced',
                style: Theme.of(
                  context,
                ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 6),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                value: _draft.confirmTrash,
                onChanged: (v) =>
                    setState(() => _draft = _draft.copyWith(confirmTrash: v)),
                title: const Text(
                  'Ask before moving to Trash',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                subtitle: const Text(
                  'Off (default): trashing is instant with an Undo snackbar.\n'
                  'On: a confirmation dialog appears each time you tap the '
                  'trashcan icon — useful if you accidentally hit it a lot.',
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: <Widget>[
                  OutlinedButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('Cancel'),
                  ),
                  const Spacer(),
                  FilledButton(
                    onPressed: () => Navigator.of(
                      context,
                    ).pop(_draft.copyWith(useLightChrome: true)),
                    child: const Text('Apply'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ColorCircle extends StatelessWidget {
  const _ColorCircle({
    required this.color,
    required this.selected,
    required this.onTap,
  });

  final Color color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 28,
        height: 28,
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          border: Border.all(
            color: selected ? Colors.black87 : Colors.black12,
            width: selected ? 2 : 1,
          ),
        ),
      ),
    );
  }
}
