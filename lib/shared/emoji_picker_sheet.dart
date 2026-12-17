// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../core/l10n/app_l10n.dart';
import '../core/state/app_providers.dart';

/// Inserts [inserted] at the current cursor/selection of [controller] cleanly.
void insertEmojiAtCursor(TextEditingController controller, String inserted) {
  final text = controller.text;
  final sel = controller.selection;
  final start = sel.isValid && sel.start >= 0 ? sel.start : text.length;
  final end = sel.isValid && sel.end >= 0 ? sel.end : text.length;
  final next = text.replaceRange(start, end, inserted);
  controller.value = TextEditingValue(
    text: next,
    selection: TextSelection.collapsed(offset: start + inserted.length),
  );
}

/// Opens a responsive Emoji Picker (Dialog on Desktop, BottomSheet on Mobile)
/// supporting Search, Recents, categorized Unicode Emojis, and optional Custom
/// Server Emojis (`:shortcode:` from `/api/v1/custom_emojis`).
Future<String?> showEmojiPicker(
  BuildContext context, {
  bool includeCustomServerEmojis = true,
}) {
  final isWide = MediaQuery.sizeOf(context).width >= 680;
  if (isWide) {
    return showDialog<String>(
      context: context,
      builder: (ctx) => Dialog(
        insetPadding: const EdgeInsets.all(24),
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        child: SizedBox(
          width: 440,
          height: 460,
          child: _EmojiPickerBody(includeCustom: includeCustomServerEmojis),
        ),
      ),
    );
  }
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (ctx) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
      child: SizedBox(
        height: MediaQuery.sizeOf(ctx).height * 0.60,
        child: _EmojiPickerBody(includeCustom: includeCustomServerEmojis),
      ),
    ),
  );
}

class _EmojiEntry {
  const _EmojiEntry(this.char, this.keywords);
  final String char;
  final String keywords;
}

class _EmojiCategory {
  const _EmojiCategory({
    required this.icon,
    required this.labelDe,
    required this.labelEn,
    required this.items,
  });
  final IconData icon;
  final String labelDe;
  final String labelEn;
  final List<_EmojiEntry> items;
}

const _emojiCategories = <_EmojiCategory>[
  _EmojiCategory(
    icon: Icons.sentiment_satisfied_alt_rounded,
    labelDe: 'Smileys',
    labelEn: 'Smileys',
    items: [
      _EmojiEntry('😀', 'grin smile freude lachen'),
      _EmojiEntry('😃', 'smile happy froh'),
      _EmojiEntry('😄', 'laugh happy lachen'),
      _EmojiEntry('😁', 'grin zähne'),
      _EmojiEntry('😆', 'xd haha lachen'),
      _EmojiEntry('😅', 'sweat schwitzen uff'),
      _EmojiEntry('🤣', 'rofl haha totlachen'),
      _EmojiEntry('😂', 'joy tears haha tränen'),
      _EmojiEntry('🙂', 'slight smile leicht'),
      _EmojiEntry('😉', 'wink zwinkern'),
      _EmojiEntry('😊', 'blush freundlich'),
      _EmojiEntry('😇', 'angel engel'),
      _EmojiEntry('🥰', 'love herzen verliebt'),
      _EmojiEntry('😍', 'heart eyes liebe'),
      _EmojiEntry('🤩', 'star eyes begeistert'),
      _EmojiEntry('😘', 'kiss kuss'),
      _EmojiEntry('😋', 'yum lecker'),
      _EmojiEntry('😛', 'tongue zunge'),
      _EmojiEntry('😜', 'wink tongue spaß'),
      _EmojiEntry('🤪', 'zany verrückt'),
      _EmojiEntry('🤨', 'raised eyebrow skeptisch'),
      _EmojiEntry('🧐', 'monocle prüfen'),
      _EmojiEntry('🤓', 'nerd brille geek'),
      _EmojiEntry('😎', 'cool sonnenbrille'),
      _EmojiEntry('🥳', 'party feiern geburtstag'),
      _EmojiEntry('😏', 'smirk schmunzeln'),
      _EmojiEntry('🤔', 'thinking nachdenken hmm'),
      _EmojiEntry('🤫', 'shush leise geheim'),
      _EmojiEntry('🤭', 'oops huch'),
      _EmojiEntry('🤗', 'hug umarmung'),
      _EmojiEntry('😐', 'neutral egal'),
      _EmojiEntry('🙄', 'eyeroll augenrollen'),
      _EmojiEntry('😬', 'grimace peinlich'),
      _EmojiEntry('😌', 'relieved erleichtert'),
      _EmojiEntry('😴', 'sleep müde schlafen'),
      _EmojiEntry('🤒', 'sick krank'),
      _EmojiEntry('🤯', 'mindblown kopf explodiert'),
      _EmojiEntry('😳', 'flushed rot erstaunt'),
      _EmojiEntry('🥺', 'pleading bitte süß'),
      _EmojiEntry('😢', 'cry traurig weinen'),
      _EmojiEntry('😭', 'sob stark weinen'),
      _EmojiEntry('😤', 'huff genervt'),
      _EmojiEntry('😠', 'angry wütend'),
      _EmojiEntry('🤬', 'cursing fluchen'),
      _EmojiEntry('😱', 'scream schock'),
      _EmojiEntry('😨', 'fear angst'),
      _EmojiEntry('🫠', 'melting schmelzen'),
      _EmojiEntry('🫡', 'salute salutieren'),
      _EmojiEntry('🫣', 'peek gucken'),
      _EmojiEntry('🫶', 'heart hands herz'),
    ],
  ),
  _EmojiCategory(
    icon: Icons.waving_hand_outlined,
    labelDe: 'Gesten',
    labelEn: 'Gestures',
    items: [
      _EmojiEntry('👍', 'thumbs up gut ja ok super'),
      _EmojiEntry('👎', 'thumbs down schlecht nein'),
      _EmojiEntry('👏', 'clap applaus bravo'),
      _EmojiEntry('🙌', 'hooray jubeln yay'),
      _EmojiEntry('🤝', 'handshake deal abgemacht'),
      _EmojiEntry('🙏', 'please thanks danke bitte'),
      _EmojiEntry('👋', 'wave hallo tschüss winken'),
      _EmojiEntry('✌️', 'peace frieden'),
      _EmojiEntry('🤞', 'crossed fingers daumen drücken'),
      _EmojiEntry('🤟', 'love you rock'),
      _EmojiEntry('🤘', 'metal rock'),
      _EmojiEntry('👌', 'ok perfekt'),
      _EmojiEntry('💪', 'muscle stark kraft'),
      _EmojiEntry('✊', 'fist solidarität'),
      _EmojiEntry('👀', 'eyes augen schauen'),
      _EmojiEntry('🧠', 'brain gehirn idee'),
      _EmojiEntry('🤦', 'facepalm ohje'),
      _EmojiEntry('🤷', 'shrug achselzucken egal'),
      _EmojiEntry('🙋', 'raise hand frage'),
      _EmojiEntry('🫂', 'hug umarmen trost'),
    ],
  ),
  _EmojiCategory(
    icon: Icons.favorite_border_rounded,
    labelDe: 'Herzen & Symbole',
    labelEn: 'Hearts & Symbols',
    items: [
      _EmojiEntry('❤️', 'red heart liebe herz'),
      _EmojiEntry('🧡', 'orange heart'),
      _EmojiEntry('💛', 'yellow heart'),
      _EmojiEntry('💚', 'green heart'),
      _EmojiEntry('💙', 'blue heart'),
      _EmojiEntry('💜', 'purple heart'),
      _EmojiEntry('🖤', 'black heart'),
      _EmojiEntry('🤍', 'white heart'),
      _EmojiEntry('💔', 'broken heart'),
      _EmojiEntry('✨', 'sparkles glitzer neu magie'),
      _EmojiEntry('🔥', 'fire feuer heiß top'),
      _EmojiEntry('⭐', 'star stern favorit'),
      _EmojiEntry('🌟', 'glowing star'),
      _EmojiEntry('⚡', 'zap blitz schnell'),
      _EmojiEntry('💥', 'boom knall'),
      _EmojiEntry('💯', '100 perfekt'),
      _EmojiEntry('✅', 'check erledigt ja'),
      _EmojiEntry('❌', 'cross nein fehler'),
      _EmojiEntry('⚠️', 'warning achtung'),
      _EmojiEntry('💡', 'bulb idee tipp'),
      _EmojiEntry('📌', 'pin anheften'),
      _EmojiEntry('🔒', 'lock sicher privat'),
      _EmojiEntry('🔓', 'unlock offen'),
      _EmojiEntry('💬', 'speech kommentar chat'),
      _EmojiEntry('📢', 'megaphone ankündigung'),
      _EmojiEntry('🏳️‍🌈', 'rainbow regenbogen pride'),
      _EmojiEntry('♾️', 'infinity unendlich'),
      _EmojiEntry('❓', 'question frage'),
      _EmojiEntry('❗', 'exclamation wichtig'),
    ],
  ),
  _EmojiCategory(
    icon: Icons.park_outlined,
    labelDe: 'Natur & Tiere',
    labelEn: 'Nature & Animals',
    items: [
      _EmojiEntry('🐶', 'dog hund'),
      _EmojiEntry('🐱', 'cat katze'),
      _EmojiEntry('🦊', 'fox fuchs'),
      _EmojiEntry('🐻', 'bear bär'),
      _EmojiEntry('🐼', 'panda'),
      _EmojiEntry('🦉', 'owl eule'),
      _EmojiEntry('🐧', 'penguin pinguin linux'),
      _EmojiEntry('🦋', 'butterfly schmetterling'),
      _EmojiEntry('🐝', 'bee biene'),
      _EmojiEntry('🐘', 'elephant elefant mastodon'),
      _EmojiEntry('🌱', 'seedling pflanze wachstum'),
      _EmojiEntry('🌿', 'herb natur blatt'),
      _EmojiEntry('🌳', 'tree baum wald'),
      _EmojiEntry('🌻', 'sunflower sonnenblume'),
      _EmojiEntry('🌹', 'rose blume'),
      _EmojiEntry('☀️', 'sun sonne wetter'),
      _EmojiEntry('🌤️', 'partly sunny wolke'),
      _EmojiEntry('🌧️', 'rain regen'),
      _EmojiEntry('❄️', 'snow schnee winter'),
      _EmojiEntry('🌈', 'rainbow regenbogen'),
      _EmojiEntry('🌙', 'moon mond nacht'),
      _EmojiEntry('🌍', 'earth erde welt fediverse'),
      _EmojiEntry('⛰️', 'mountain berg wandern'),
      _EmojiEntry('🌊', 'wave meer wasser'),
    ],
  ),
  _EmojiCategory(
    icon: Icons.local_cafe_outlined,
    labelDe: 'Essen & Objekte',
    labelEn: 'Food & Objects',
    items: [
      _EmojiEntry('☕', 'coffee kaffee guten morgen'),
      _EmojiEntry('🍵', 'tea tee'),
      _EmojiEntry('🍺', 'beer bier prost'),
      _EmojiEntry('🍷', 'wine wein'),
      _EmojiEntry('🥂', 'cheers anstoßen'),
      _EmojiEntry('🍕', 'pizza'),
      _EmojiEntry('🍔', 'burger'),
      _EmojiEntry('🍰', 'cake kuchen geburtstag'),
      _EmojiEntry('🍪', 'cookie keks'),
      _EmojiEntry('🍎', 'apple apfel'),
      _EmojiEntry('🎉', 'party konfetti'),
      _EmojiEntry('🎊', 'confetti'),
      _EmojiEntry('🎁', 'gift geschenk'),
      _EmojiEntry('📷', 'camera foto kamera'),
      _EmojiEntry('📸', 'photo blitz'),
      _EmojiEntry('🎥', 'video film'),
      _EmojiEntry('🎵', 'music musik'),
      _EmojiEntry('🎧', 'headphones kopfhörer podcast'),
      _EmojiEntry('💻', 'laptop computer code'),
      _EmojiEntry('📱', 'phone handy smartphone'),
      _EmojiEntry('🛠️', 'tools werkzeug fix'),
      _EmojiEntry('📚', 'books bücher lesen'),
      _EmojiEntry('📝', 'memo notiz schreiben'),
      _EmojiEntry('🚀', 'rocket rakete release start'),
      _EmojiEntry('🚲', 'bike fahrrad'),
      _EmojiEntry('🚆', 'train zug bahn'),
      _EmojiEntry('✈️', 'plane flugzeug reise'),
      _EmojiEntry('🏠', 'home zuhause'),
    ],
  ),
];

class _EmojiPickerBody extends ConsumerStatefulWidget {
  const _EmojiPickerBody({required this.includeCustom});
  final bool includeCustom;

  @override
  ConsumerState<_EmojiPickerBody> createState() => _EmojiPickerBodyState();
}

class _EmojiPickerBodyState extends ConsumerState<_EmojiPickerBody> {
  final _searchCtrl = TextEditingController();
  int _selectedTab = 0; // 0 = Recents, 1..N = Unicode categories, last = Custom Server Emojis

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  void _pick(String text) {
    ref.read(recentEmojisProvider.notifier).record(text);
    Navigator.of(context).pop(text);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final recents = ref.watch(recentEmojisProvider);
    final customAsync = widget.includeCustom
        ? ref.watch(customEmojisProvider)
        : const AsyncValue<List<({String shortcode, String url, String category})>>.data([]);
    final customEmojis = customAsync.asData?.value ?? const [];
    final hasCustomTab = widget.includeCustom && customEmojis.isNotEmpty;
    final customTabIdx = 1 + _emojiCategories.length;
    final query = _searchCtrl.text.trim().toLowerCase();

    return Column(
      children: [
        // Top Search & Close
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 8, 6),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _searchCtrl,
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    hintText: context.tr('Emoji suchen…', 'Search emoji…'),
                    prefixIcon: const Icon(Icons.search_rounded, size: 18),
                    suffixIcon: query.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.close_rounded, size: 16),
                            onPressed: () {
                              _searchCtrl.clear();
                              setState(() {});
                            },
                          )
                        : null,
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                tooltip: context.tr('Schließen', 'Close'),
                icon: const Icon(Icons.close_rounded, size: 20),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
        ),

        // Category Icon Strip
        if (query.isEmpty)
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              children: [
                _CatBtn(
                  icon: Icons.history_rounded,
                  tooltip: context.tr('Zuletzt verwendet', 'Recent'),
                  selected: _selectedTab == 0,
                  onTap: () => setState(() => _selectedTab = 0),
                ),
                for (int i = 0; i < _emojiCategories.length; i++)
                  _CatBtn(
                    icon: _emojiCategories[i].icon,
                    tooltip: context.tr(
                      _emojiCategories[i].labelDe,
                      _emojiCategories[i].labelEn,
                    ),
                    selected: _selectedTab == i + 1,
                    onTap: () => setState(() => _selectedTab = i + 1),
                  ),
                if (hasCustomTab)
                  _CatBtn(
                    icon: Icons.auto_awesome_rounded,
                    tooltip: context.tr(
                      'Server-Emojis (${customEmojis.length})',
                      'Server emojis (${customEmojis.length})',
                    ),
                    selected: _selectedTab == customTabIdx,
                    onTap: () => setState(() => _selectedTab = customTabIdx),
                  ),
              ],
            ),
          ),

        const Divider(height: 1),

        // Grid Body
        Expanded(
          child: query.isNotEmpty
              ? _buildSearchResults(context, query, customEmojis, cs)
              : _selectedTab == 0
                  ? _buildUnicodeGrid(
                      recents.where((e) => !e.startsWith(':')).toList(),
                      customShortcodes: recents.where((e) => e.startsWith(':')).toList(),
                      customEmojis: customEmojis,
                    )
                  : hasCustomTab && _selectedTab == customTabIdx
                      ? _buildCustomGrid(customEmojis)
                      : _buildUnicodeGrid(
                          _emojiCategories[(_selectedTab - 1).clamp(0, _emojiCategories.length - 1)]
                              .items
                              .map((e) => e.char)
                              .toList(),
                        ),
        ),
      ],
    );
  }

  Widget _buildSearchResults(
    BuildContext context,
    String query,
    List<({String shortcode, String url, String category})> customEmojis,
    ColorScheme cs,
  ) {
    final matchedUnicode = <String>[];
    for (final cat in _emojiCategories) {
      for (final item in cat.items) {
        if (item.keywords.contains(query) || item.char.contains(query)) {
          matchedUnicode.add(item.char);
        }
      }
    }
    final matchedCustom = customEmojis
        .where((e) => e.shortcode.toLowerCase().contains(query))
        .take(60)
        .toList();

    if (matchedUnicode.isEmpty && matchedCustom.isEmpty) {
      return Center(
        child: Text(
          context.tr('Keine passenden Emojis gefunden.', 'No matching emojis found.'),
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.all(10),
      children: [
        if (matchedUnicode.isNotEmpty)
          Wrap(
            spacing: 4,
            runSpacing: 4,
            children: matchedUnicode.map(_unicodeTile).toList(),
          ),
        if (matchedCustom.isNotEmpty) ...[
          if (matchedUnicode.isNotEmpty) const Divider(height: 20),
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Text(
              context.tr('Server-Emojis', 'Server emojis'),
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: matchedCustom.map(_customTile).toList(),
          ),
        ],
      ],
    );
  }

  Widget _buildUnicodeGrid(
    List<String> chars, {
    List<String> customShortcodes = const [],
    List<({String shortcode, String url, String category})> customEmojis = const [],
  }) {
    final customByCode = {for (final c in customEmojis) ':${c.shortcode}:': c};
    final recentCustom = [
      for (final code in customShortcodes)
        if (customByCode[code] != null) customByCode[code]!,
    ];
    return SingleChildScrollView(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 4,
            runSpacing: 4,
            children: [
              for (final c in chars) _unicodeTile(c),
              for (final ce in recentCustom) _customTile(ce),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildCustomGrid(List<({String shortcode, String url, String category})> customEmojis) {
    return GridView.builder(
      padding: const EdgeInsets.all(10),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 48,
        mainAxisSpacing: 6,
        crossAxisSpacing: 6,
      ),
      itemCount: customEmojis.length,
      itemBuilder: (_, i) => _customTile(customEmojis[i]),
    );
  }

  Widget _unicodeTile(String char) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => _pick(char),
      child: SizedBox(
        width: 42,
        height: 42,
        child: Center(
          child: Text(char, style: const TextStyle(fontSize: 24)),
        ),
      ),
    );
  }

  Widget _customTile(({String shortcode, String url, String category}) emoji) {
    final token = ':${emoji.shortcode}:';
    return Tooltip(
      message: token,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () => _pick('$token '),
        child: SizedBox(
          width: 42,
          height: 42,
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: CachedNetworkImage(
              imageUrl: emoji.url,
              fit: BoxFit.contain,
              memCacheWidth: 80,
              errorWidget: (_, _, _) => const Icon(Icons.emoji_emotions_outlined, size: 18),
            ),
          ),
        ),
      ),
    );
  }
}

class _CatBtn extends StatelessWidget {
  const _CatBtn({
    required this.icon,
    required this.tooltip,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
      child: Tooltip(
        message: tooltip,
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: Container(
            width: 38,
            decoration: BoxDecoration(
              color: selected ? cs.primary.withValues(alpha: 0.16) : Colors.transparent,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(
              icon,
              size: 19,
              color: selected ? cs.primary : cs.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }
}
