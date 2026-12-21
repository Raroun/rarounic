// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';

typedef _HunspellCreateNative = Pointer<Void> Function(
  Pointer<Utf8> affpath,
  Pointer<Utf8> dpath,
);
typedef _HunspellCreateDart = Pointer<Void> Function(
  Pointer<Utf8> affpath,
  Pointer<Utf8> dpath,
);

typedef _HunspellDestroyNative = Void Function(Pointer<Void> handle);
typedef _HunspellDestroyDart = void Function(Pointer<Void> handle);

typedef _HunspellSpellNative = Int32 Function(
  Pointer<Void> handle,
  Pointer<Utf8> word,
);
typedef _HunspellSpellDart = int Function(
  Pointer<Void> handle,
  Pointer<Utf8> word,
);

typedef _HunspellSuggestNative = Int32 Function(
  Pointer<Void> handle,
  Pointer<Pointer<Pointer<Utf8>>> slst,
  Pointer<Utf8> word,
);
typedef _HunspellSuggestDart = int Function(
  Pointer<Void> handle,
  Pointer<Pointer<Pointer<Utf8>>> slst,
  Pointer<Utf8> word,
);

typedef _HunspellFreeListNative = Void Function(
  Pointer<Void> handle,
  Pointer<Pointer<Pointer<Utf8>>> slst,
  Int32 n,
);
typedef _HunspellFreeListDart = void Function(
  Pointer<Void> handle,
  Pointer<Pointer<Pointer<Utf8>>> slst,
  int n,
);

/// Zero-dependency, 100% local Linux spell-checking via system `libhunspell`
/// and `/usr/share/hunspell` dictionaries. Gracefully returns empty results
/// when Hunspell or dictionaries are not installed on the host.
class LinuxHunspellBridge {
  LinuxHunspellBridge._();
  static final LinuxHunspellBridge instance = LinuxHunspellBridge._();

  static final _wordRegex = RegExp(
    r"[A-Za-z\u00C0-\u024F\u1E9E][A-Za-z\u00C0-\u024F\u1E9E'\u2019-]*[A-Za-z\u00C0-\u024F\u1E9E]",
  );

  bool _probed = false;
  _HunspellCreateDart? _create;
  _HunspellDestroyDart? _destroy;
  _HunspellSpellDart? _spell;
  _HunspellSuggestDart? _suggest;
  _HunspellFreeListDart? _freeList;

  final Map<String, Pointer<Void>> _handles = {};

  bool _ensureLoaded() {
    if (_probed) return _spell != null;
    _probed = true;
    if (!Platform.isLinux) return false;

    DynamicLibrary? lib;
    for (final name in const [
      'libhunspell-1.7.so.0',
      'libhunspell-1.7.so',
      'libhunspell-1.6.so.0',
      'libhunspell.so',
    ]) {
      try {
        lib = DynamicLibrary.open(name);
        break;
      } catch (_) {}
    }
    if (lib == null) return false;

    try {
      _create = lib.lookupFunction<_HunspellCreateNative, _HunspellCreateDart>('Hunspell_create');
      _destroy =
          lib.lookupFunction<_HunspellDestroyNative, _HunspellDestroyDart>('Hunspell_destroy');
      _spell = lib.lookupFunction<_HunspellSpellNative, _HunspellSpellDart>('Hunspell_spell');
      _suggest =
          lib.lookupFunction<_HunspellSuggestNative, _HunspellSuggestDart>('Hunspell_suggest');
      _freeList =
          lib.lookupFunction<_HunspellFreeListNative, _HunspellFreeListDart>('Hunspell_free_list');
      return true;
    } catch (_) {
      _spell = null;
      return false;
    }
  }

  Pointer<Void>? _handleForLocale(String localeTag) {
    if (!_ensureLoaded()) return null;
    final lower = localeTag.trim().toLowerCase().replaceAll('-', '_');
    final candidates = <String>[
      if (lower.startsWith('de')) ...['de_DE', 'de_AT', 'de_CH'],
      if (lower.startsWith('en')) ...['en_US', 'en_GB'],
      'de_DE',
      'en_US',
    ];

    for (final dictName in candidates) {
      final cached = _handles[dictName];
      if (cached != null && cached != nullptr) return cached;

      for (final dir in const [
        '/usr/share/hunspell',
        '/usr/share/myspell/dicts',
        '/usr/share/myspell',
      ]) {
        final aff = File('$dir/$dictName.aff');
        final dic = File('$dir/$dictName.dic');
        if (aff.existsSync() && dic.existsSync()) {
          final affPtr = aff.path.toNativeUtf8();
          final dicPtr = dic.path.toNativeUtf8();
          try {
            final handle = _create!(affPtr, dicPtr);
            if (handle != nullptr) {
              _handles[dictName] = handle;
              return handle;
            }
          } finally {
            calloc.free(affPtr);
            calloc.free(dicPtr);
          }
        }
      }
    }
    return null;
  }

  List<SuggestionSpan> checkText(String text, {required String localeTag}) {
    if (text.trim().isEmpty) return const [];
    final handle = _handleForLocale(localeTag);
    if (handle == null) return const [];

    final spans = <SuggestionSpan>[];
    for (final match in _wordRegex.allMatches(text)) {
      final word = match.group(0)!;
      // Skip all-caps acronyms (e.g. XMPP, OMEMO, APK, URL, CSS)
      if (word.length <= 5 && word == word.toUpperCase()) continue;

      final wordPtr = word.toNativeUtf8();
      try {
        final ok = _spell!(handle, wordPtr);
        if (ok != 0) continue;

        final suggestions = <String>[];
        final listPtr = calloc<Pointer<Pointer<Utf8>>>();
        try {
          final count = _suggest!(handle, listPtr, wordPtr);
          final arr = listPtr.value;
          if (count > 0 && arr != nullptr) {
            final limit = count < 5 ? count : 5;
            for (var i = 0; i < limit; i++) {
              final itemPtr = arr[i];
              if (itemPtr != nullptr) {
                try {
                  final raw = itemPtr.toDartString();
                  if (raw.isNotEmpty) suggestions.add(raw);
                } on FormatException {
                  // Ignore non-UTF8 dictionary entries cleanly
                  final bytes = itemPtr.cast<Uint8>();
                  var len = 0;
                  while (bytes[len] != 0 && len < 128) {
                    len++;
                  }
                  final decoded = latin1.decode(bytes.asTypedList(len));
                  if (decoded.isNotEmpty) suggestions.add(decoded);
                }
              }
            }
            _freeList!(handle, listPtr, count);
          }
        } finally {
          calloc.free(listPtr);
        }

        spans.add(
          SuggestionSpan(
            TextRange(start: match.start, end: match.end),
            suggestions,
          ),
        );
      } finally {
        calloc.free(wordPtr);
      }
    }
    return spans;
  }

  void disposeAll() {
    if (_destroy == null) return;
    for (final handle in _handles.values) {
      if (handle != nullptr) _destroy!(handle);
    }
    _handles.clear();
  }
}
