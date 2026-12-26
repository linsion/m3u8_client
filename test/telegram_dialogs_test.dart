import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/ui/screens/telegram_dialogs.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test(
    'search and contact requests use the same account and exact user',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requests = <String>[];
      server.listen((req) async {
        final payload = jsonDecode(await utf8.decoder.bind(req).join());
        requests.add('${req.method} ${req.uri} ${jsonEncode(payload)}');
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'users': [
              {'peer': 'user:7', 'title': '小明', 'username': 'example'},
              {'peer': 'user:8', 'title': '自己', 'self': true},
              {'peer': 'channel:7', 'title': '频道'},
            ],
          }),
        );
        await req.response.close();
      });
      final api = ApiClient(
        ServerConfig(baseUrl: 'http://127.0.0.1:${server.port}'),
      );
      final result = await api.searchTelegramUsers(
        accountId: 'second',
        query: '@example',
      );
      expect(result.single.username, 'example');
      await api.performTelegramConversationAction(
        accountId: 'second',
        peer: result.single.peer,
        action: 'add_contact',
      );
      expect(requests, [
        'POST /api/telegram/search-users?account_id=second {"query":"@example"}',
        'POST /api/telegram/conversation-action?account_id=second {"peer":"user:7","action":"add_contact"}',
      ]);
    },
  );

  test('normalize profile links and handles without following actions', () {
    for (final value in [
      ' @alice_42 ',
      'alice_42',
      'https://t.me/alice_42?start=payload',
      't.me/alice_42/',
      'https://telegram.me/alice_42',
    ]) {
      expect(telegramSearchUsername(value), 'alice_42');
    }
    for (final value in ['@', 't.me/+invite', 't.me/c/123', 't.me.evil/name']) {
      expect(telegramSearchUsername(value), isEmpty);
    }
  });

  test(
    'pins beyond five survive restart and stay scoped to each folder and account',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final pins = TelegramLocalPins();
      final chats = List.generate(
        8,
        (i) => TelegramChat(
          peer: 'user:${i + 1}',
          title: '会话 $i',
          preview: 'private text',
          pinned: i == 0,
          unread: i == 1 ? 5 : 0,
        ),
      );
      for (final chat in chats.skip(2)) {
        pins.toggle('a|0', chat);
      }
      pins.toggle('b|0', chats[2]);
      expect(await pins.save(), isTrue);
      final restored = TelegramLocalPins()..restore(prefs);
      final firstPage = chats.take(3).toList();
      restored.includeMissing('a|0', firstPage, []);
      expect(firstPage, hasLength(8));
      expect(firstPage.last.preview, isEmpty);
      final sorted = restored.ordered('a|0', firstPage);
      expect(sorted.map((c) => c.peer), [
        ...chats.skip(2).toList().reversed.map((c) => c.peer),
        'user:1',
        'user:2',
      ]);
      expect(restored.ordered('b|0', firstPage).first.peer, 'user:3');
      expect(restored.ordered('a|1', firstPage).first.peer, 'user:1');
      restored.toggle('a|0', chats.last);
      expect(restored.ordered('a|0', firstPage).first.peer, 'user:7');
      restored.removeDialog('a', chats[2]);
      expect(restored.contains('a|0', chats[2]), isFalse);
      expect(restored.contains('b|0', chats[2]), isTrue);
    },
  );

  test(
    'ordered selection matches canonical effectivePeer without duplicating rows',
    () {
      final pins = TelegramLocalPins();
      const canonical = TelegramChat(
        peer: 'channel:42',
        title: '群组',
        date: 100,
      );
      const aliasedSelection = TelegramChat(
        peer: 'supergroup:42',
        title: '群组',
        date: 100,
      );
      const other = TelegramChat(
        peer: 'user:1',
        title: '未读好友',
        unread: 3,
        date: 50,
      );
      final ordered = pins.ordered(
        'a|0',
        const [canonical, other],
        selection: (chat: aliasedSelection, index: 1),
      );
      expect(ordered.map((c) => c.effectivePeer), ['channel:42', 'user:1']);
    },
  );

  test(
    'ordered never reorders unpinned conversations by read or unread state',
    () {
      final pins = TelegramLocalPins();
      const pinned = TelegramChat(
        peer: 'user:1',
        title: '官方置顶',
        pinned: true,
        date: 10,
      );
      const readNewest = TelegramChat(
        peer: 'user:2',
        title: '最新已读',
        unread: 0,
        date: 100,
      );
      const unreadOlder = TelegramChat(
        peer: 'user:3',
        title: '较早未读',
        unread: 5,
        date: 70,
      );
      const readOldest = TelegramChat(
        peer: 'user:4',
        title: '最早已读',
        unread: 0,
        date: 40,
      );

      final before = pins.ordered(
        'a|0',
        const [pinned, readNewest, unreadOlder, readOldest],
      );
      expect(before.map((c) => c.peer), ['user:1', 'user:2', 'user:3', 'user:4']);

      final afterRead = pins.ordered(
        'a|0',
        [pinned, readNewest, unreadOlder.copyWith(unread: 0), readOldest],
      );
      expect(afterRead.map((c) => c.peer), ['user:1', 'user:2', 'user:3', 'user:4']);
    },
  );
}
