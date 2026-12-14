import 'dart:ui' show Color;

import 'package:uuid/uuid.dart';

const _uuid = Uuid();

String memoGenerateId() => _uuid.v4();

/// Persisted per open memo window (simulated desktop window inside the app).
class MemoWindowState {
  const MemoWindowState({
    required this.offsetX,
    required this.offsetY,
    required this.width,
    required this.height,
    required this.minimized,
    required this.maximized,
    this.restoreOffsetX,
    this.restoreOffsetY,
    this.restoreWidth,
    this.restoreHeight,
    required this.zOrder,
  });

  final double offsetX;
  final double offsetY;
  final double width;
  final double height;
  final bool minimized;
  final bool maximized;
  final double? restoreOffsetX;
  final double? restoreOffsetY;
  final double? restoreWidth;
  final double? restoreHeight;
  final int zOrder;

  MemoWindowState copyWith({
    double? offsetX,
    double? offsetY,
    double? width,
    double? height,
    bool? minimized,
    bool? maximized,
    double? restoreOffsetX,
    double? restoreOffsetY,
    double? restoreWidth,
    double? restoreHeight,
    int? zOrder,
  }) {
    return MemoWindowState(
      offsetX: offsetX ?? this.offsetX,
      offsetY: offsetY ?? this.offsetY,
      width: width ?? this.width,
      height: height ?? this.height,
      minimized: minimized ?? this.minimized,
      maximized: maximized ?? this.maximized,
      restoreOffsetX: restoreOffsetX ?? this.restoreOffsetX,
      restoreOffsetY: restoreOffsetY ?? this.restoreOffsetY,
      restoreWidth: restoreWidth ?? this.restoreWidth,
      restoreHeight: restoreHeight ?? this.restoreHeight,
      zOrder: zOrder ?? this.zOrder,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'offsetX': offsetX,
      'offsetY': offsetY,
      'width': width,
      'height': height,
      'minimized': minimized,
      'maximized': maximized,
      'restoreOffsetX': restoreOffsetX,
      'restoreOffsetY': restoreOffsetY,
      'restoreWidth': restoreWidth,
      'restoreHeight': restoreHeight,
      'zOrder': zOrder,
    };
  }

  factory MemoWindowState.fromJson(Map<String, dynamic> json) {
    return MemoWindowState(
      offsetX: (json['offsetX'] as num?)?.toDouble() ?? 80,
      offsetY: (json['offsetY'] as num?)?.toDouble() ?? 80,
      width: (json['width'] as num?)?.toDouble() ?? 520,
      height: (json['height'] as num?)?.toDouble() ?? 420,
      minimized: json['minimized'] as bool? ?? false,
      maximized: json['maximized'] as bool? ?? false,
      restoreOffsetX: (json['restoreOffsetX'] as num?)?.toDouble(),
      restoreOffsetY: (json['restoreOffsetY'] as num?)?.toDouble(),
      restoreWidth: (json['restoreWidth'] as num?)?.toDouble(),
      restoreHeight: (json['restoreHeight'] as num?)?.toDouble(),
      zOrder: (json['zOrder'] as num?)?.toInt() ?? 0,
    );
  }

  static MemoWindowState defaultOpen({
    required int cascadeIndex,
    required double maxW,
    required double maxH,
  }) {
    const baseW = 520.0;
    const baseH = 420.0;
    final w = baseW.clamp(320.0, maxW * 0.92).toDouble();
    final h = baseH.clamp(280.0, maxH * 0.85).toDouble();
    final step = 28.0 * cascadeIndex;
    final maxLeft = (maxW - w).clamp(0.0, double.infinity).toDouble();
    final maxTop = (maxH - h).clamp(0.0, double.infinity).toDouble();
    final left = (40 + step).clamp(0.0, maxLeft).toDouble();
    final top = (60 + step).clamp(0.0, maxTop).toDouble();
    return MemoWindowState(
      offsetX: left,
      offsetY: top,
      width: w,
      height: h,
      minimized: false,
      maximized: false,
      zOrder: cascadeIndex,
    );
  }
}

class MemoInnerTab {
  MemoInnerTab({
    required this.id,
    required this.title,
    required this.content,
    this.galleryImages = const <String>[],
  });

  final String id;
  final String title;
  final String content;

  /// `data:image/...;base64,...` URIs shown below the text field on iPhone.
  final List<String> galleryImages;

  factory MemoInnerTab.newTab({required int index}) {
    return MemoInnerTab(
      id: memoGenerateId(),
      title: 'Tab $index',
      content: '',
    );
  }

  MemoInnerTab copyWith({
    String? id,
    String? title,
    String? content,
    List<String>? galleryImages,
  }) {
    return MemoInnerTab(
      id: id ?? this.id,
      title: title ?? this.title,
      content: content ?? this.content,
      galleryImages: galleryImages ?? this.galleryImages,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'id': id,
      'title': title,
      'content': content,
      if (galleryImages.isNotEmpty)
        'galleryImages': galleryImages,
    };
  }

  factory MemoInnerTab.fromJson(Map<String, dynamic> json) {
    final rawGallery = json['galleryImages'];
    final gallery = rawGallery is List
        ? rawGallery.whereType<String>().toList(growable: false)
        : const <String>[];
    return MemoInnerTab(
      id: json['id'] as String? ?? memoGenerateId(),
      title: json['title'] as String? ?? 'Tab',
      content: json['content'] as String? ?? '',
      galleryImages: gallery,
    );
  }
}

class MemoSquare {
  MemoSquare({
    required this.id,
    required this.name,
    required this.tabs,
    required this.selectedTabIndex,
    required this.updatedAtIso,
  });

  final String id;
  final String name;
  final List<MemoInnerTab> tabs;
  final int selectedTabIndex;
  final String updatedAtIso;

  MemoInnerTab get activeTab => tabs[selectedTabIndex.clamp(0, tabs.length - 1)];

  factory MemoSquare.newMemo({required int index}) {
    return MemoSquare(
      id: memoGenerateId(),
      name: 'App Idea $index',
      tabs: <MemoInnerTab>[MemoInnerTab.newTab(index: 1)],
      selectedTabIndex: 0,
      updatedAtIso: DateTime.now().toIso8601String(),
    );
  }

  MemoSquare copyWith({
    String? id,
    String? name,
    List<MemoInnerTab>? tabs,
    int? selectedTabIndex,
    String? updatedAtIso,
  }) {
    return MemoSquare(
      id: id ?? this.id,
      name: name ?? this.name,
      tabs: tabs ?? this.tabs,
      selectedTabIndex: selectedTabIndex ?? this.selectedTabIndex,
      updatedAtIso: updatedAtIso ?? this.updatedAtIso,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'id': id,
      'name': name,
      'tabs': tabs.map((tab) => tab.toJson()).toList(growable: false),
      'selectedTabIndex': selectedTabIndex,
      'updatedAtIso': updatedAtIso,
    };
  }

  factory MemoSquare.fromJson(Map<String, dynamic> json) {
    final legacyContent = json['content'] as String?;
    final parsedTabs =
        (json['tabs'] as List<dynamic>?)
            ?.whereType<Map>()
            .map((raw) => MemoInnerTab.fromJson(Map<String, dynamic>.from(raw)))
            .toList();
    final tabs = (parsedTabs == null || parsedTabs.isEmpty)
        ? <MemoInnerTab>[
            MemoInnerTab(
              id: memoGenerateId(),
              title: 'Main',
              content: legacyContent ?? '',
            ),
          ]
        : parsedTabs;
    final selected = (json['selectedTabIndex'] as num?)?.toInt() ?? 0;

    return MemoSquare(
      id: json['id'] as String? ?? memoGenerateId(),
      name: json['name'] as String? ?? 'Untitled App Memo',
      tabs: tabs,
      selectedTabIndex: selected.clamp(0, tabs.length - 1),
      updatedAtIso: json['updatedAtIso'] as String? ?? DateTime.now().toIso8601String(),
    );
  }
}

/// Visual + density preferences (bright-first; dark optional).
class MemoUiSettings {
  MemoUiSettings({
    required this.primaryColor,
    required this.secondaryColor,
    required this.accentColor,
    required this.textColor,
    required this.transparency,
    required this.tileScale,
    required this.fontScale,
    required this.fontFamily,
    required this.useLightChrome,
    this.confirmTrash = false,
    this.themePresetId = 'classic',
  });

  final Color primaryColor;
  final Color secondaryColor;
  final Color accentColor;
  final Color textColor;
  final double transparency;
  final double tileScale;
  final double fontScale;
  final String fontFamily;
  final bool useLightChrome;
  /// When `false` (default), moving a memo to Trash is silent and the user
  /// gets a snackbar with an Undo action instead of a blocking dialog.
  /// Power users who want the safety prompt back can flip this in Settings →
  /// Advanced → "Ask before moving to Trash".
  final bool confirmTrash;
  final String themePresetId;

  factory MemoUiSettings.defaults() {
    return MemoUiSettings(
      primaryColor: const Color(0xFFEFF5FF),
      secondaryColor: const Color(0xFFDDE9FF),
      accentColor: const Color(0xFF3F7BFF),
      textColor: const Color(0xFF0B1626),
      transparency: 0.76,
      tileScale: 0.95,
      fontScale: 1.0,
      fontFamily: 'System',
      useLightChrome: true,
      themePresetId: 'classic',
    );
  }

  MemoUiSettings copyWith({
    Color? primaryColor,
    Color? secondaryColor,
    Color? accentColor,
    Color? textColor,
    double? transparency,
    double? tileScale,
    double? fontScale,
    String? fontFamily,
    bool? useLightChrome,
    bool? confirmTrash,
    String? themePresetId,
  }) {
    return MemoUiSettings(
      primaryColor: primaryColor ?? this.primaryColor,
      secondaryColor: secondaryColor ?? this.secondaryColor,
      accentColor: accentColor ?? this.accentColor,
      textColor: textColor ?? this.textColor,
      transparency: transparency ?? this.transparency,
      tileScale: tileScale ?? this.tileScale,
      fontScale: fontScale ?? this.fontScale,
      fontFamily: fontFamily ?? this.fontFamily,
      useLightChrome: useLightChrome ?? this.useLightChrome,
      confirmTrash: confirmTrash ?? this.confirmTrash,
      themePresetId: themePresetId ?? this.themePresetId,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'primaryColor': primaryColor.toARGB32(),
      'secondaryColor': secondaryColor.toARGB32(),
      'accentColor': accentColor.toARGB32(),
      'textColor': textColor.toARGB32(),
      'transparency': transparency,
      'tileScale': tileScale,
      'fontScale': fontScale,
      'fontFamily': fontFamily,
      'useLightChrome': useLightChrome,
      'confirmTrash': confirmTrash,
      'themePresetId': themePresetId,
    };
  }

  factory MemoUiSettings.fromJson(Map<String, dynamic> json) {
    return MemoUiSettings(
      primaryColor: Color((json['primaryColor'] as num?)?.toInt() ?? const Color(0xFFEFF5FF).toARGB32()),
      secondaryColor: Color((json['secondaryColor'] as num?)?.toInt() ?? const Color(0xFFDDE9FF).toARGB32()),
      accentColor: Color((json['accentColor'] as num?)?.toInt() ?? const Color(0xFF3F7BFF).toARGB32()),
      textColor: Color((json['textColor'] as num?)?.toInt() ?? const Color(0xFF0B1626).toARGB32()),
      transparency: ((json['transparency'] as num?)?.toDouble() ?? 0.76).clamp(0.35, 1.0),
      tileScale: ((json['tileScale'] as num?)?.toDouble() ??
              (json['iconSize'] as num?)?.toDouble() ??
              0.95)
          .clamp(0.8, 1.25),
      fontScale: ((json['fontScale'] as num?)?.toDouble() ?? 1.0).clamp(0.75, 1.75),
      fontFamily: json['fontFamily'] as String? ?? 'System',
      useLightChrome: true,
      confirmTrash: (json['confirmTrash'] as bool?) ?? false,
      themePresetId: json['themePresetId'] as String? ?? 'classic',
    );
  }
}
