import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../models/models.dart';

final _username = RegExp(r'^[a-zA-Z][a-zA-Z0-9_]{2,31}$');
final _profileLink = RegExp(
  r'^(?:https?://)?(?:www\.)?(?:t\.me|telegram\.me)/([a-z0-9_]+)/?(?:\?[^#]*)?$',
  caseSensitive: false,
);

/// Only look up public usernames. Never follow invite links or bot commands.
String telegramSearchUsername(String input) {
  final value = input.trim();
  final name =
      _profileLink.firstMatch(value)?.group(1) ??
      value.replaceFirst(RegExp(r'^@'), '');
  return _username.hasMatch(name) ? name : '';
}

/// Local pins are independent of Telegram's dialog flags. Store just enough
/// identity to restore a pin that is outside the first page after a restart.
class TelegramLocalPins {
  static const _key = 'm3u8_tg_custom_dialog_pins_v1';
  final _folders = <String, Map<String, TelegramChat>>{};

  void restore(SharedPreferences prefs) {
    final raw = prefs.getString(_key);
    if (raw == null) return;
    final data = jsonDecode(raw);
    if (data is! Map) return;
    for (final entry in data.entries) {
      final list = entry.value;
      if (list is! List) continue;
      final pins = <String, TelegramChat>{};
      for (final item in list.whereType<Map<String, dynamic>>()) {
        final chat = TelegramChat.fromJson(item);
        if (chat.effectivePeer.isNotEmpty) pins[chat.effectivePeer] = chat;
      }
      _folders[entry.key] = pins;
    }
  }

  bool contains(String folder, TelegramChat chat) =>
      _folders[folder]?.containsKey(chat.effectivePeer) ?? false;

  void toggle(String folder, TelegramChat chat) {
    final pins = _folders.putIfAbsent(folder, () => {});
    if (pins.remove(chat.effectivePeer) == null) {
      pins[chat.effectivePeer] = chat;
    }
  }

  void removeDialog(String account, TelegramChat chat) {
    for (final entry in _folders.entries) {
      if (entry.key.startsWith('$account|')) {
        entry.value.remove(chat.effectivePeer);
      }
    }
  }

  Future<bool> save() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.setString(
      _key,
      jsonEncode({
        for (final entry in _folders.entries)
          if (entry.value.isNotEmpty)
            entry.key: [
              for (final chat in entry.value.values)
                {
                  'peer': chat.effectivePeer,
                  'title': chat.title,
                  'username': chat.username,
                  'kind': chat.kind,
                  'self': chat.self,
                  'read_only': chat.readOnly,
                  'broadcast': chat.broadcast,
                  'bot': chat.isBot,
                  'contact': chat.contact,
                },
            ],
      }),
    );
  }

  /// Prefer the live row, then session data, then a saved identity.
  void includeMissing(
    String folder,
    List<TelegramChat> chats,
    List<TelegramChat> previous,
  ) {
    final pins = _folders[folder];
    if (pins == null || pins.isEmpty) return;
    final seen = chats.map((c) => c.effectivePeer).toSet();
    for (final chat in previous.followedBy(pins.values)) {
      final peer = chat.effectivePeer;
      if (pins.containsKey(peer) && seen.add(peer)) chats.add(chat);
    }
  }

  /// The input already has server pins in server order and the other rows
  /// in date order. Partition without changing the server's pinned order.
  /// While a desktop dialog is open, reading it must not move its row off
  /// screen. Keep just that row at the clicked index, below any pinned rows.
  List<TelegramChat> ordered(
    String folder,
    Iterable<TelegramChat> chats, {
    ({TelegramChat chat, int index})? selection,
  }) {
    final pins = _folders[folder];
    final local = <String, TelegramChat>{};
    final official = <TelegramChat>[];
    final unread = <TelegramChat>[];
    final read = <TelegramChat>[];
    // A refreshed unread-only folder can omit the just-read conversation.
    // Use it only for display, without adding it back to the folder cache.
    var active = selection?.chat;
    final selectionPeer = selection == null
        ? ''
        : (selection.chat.effectivePeer.isNotEmpty
            ? selection.chat.effectivePeer
            : selection.chat.peer);
    for (final chat in chats) {
      final chatPeer = chat.effectivePeer.isNotEmpty
          ? chat.effectivePeer
          : chat.peer;
      final selected = selection != null && chatPeer == selectionPeer;
      if (selected) active = null;
      if (pins != null && pins.containsKey(chat.effectivePeer)) {
        local[chat.effectivePeer] = chat;
      } else if (chat.pinned) {
        official.add(chat);
      } else if (selected) {
        active = chat;
      } else if (chat.unread > 0) {
        unread.add(chat);
      } else {
        read.add(chat);
      }
    }
    final rows = [
      if (local.isNotEmpty)
        for (final peer in pins!.keys.toList().reversed)
          if (local[peer] case final chat?) chat,
      ...official,
      ...unread,
      ...read,
    ];
    if (selection != null && active != null) {
      final firstUnpinned = local.length + official.length;
      rows.insert(selection.index.clamp(firstUnpinned, rows.length), active);
    }
    return rows;
  }
}
