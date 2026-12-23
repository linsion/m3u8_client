import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/screens/media_library_screen.dart';
import 'package:m3u8_client/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

FileDirectoryListing _listing(int usedGiB) => FileDirectoryListing.fromJson({
  'path': '',
  'root': 'videos',
  'entries': [],
  'disk_usage': {
    'total_bytes': 1 << 40,
    'used_bytes': usedGiB << 30,
    'available_bytes': (1024 - usedGiB - 4) << 30,
  },
});

class _LibraryApi extends ApiClient {
  _LibraryApi() : super(const ServerConfig(baseUrl: 'http://one.test'));
  FileDirectoryListing listing = _listing(256);
  Completer<FileDirectoryListing>? pending;
  @override
  Future<FileDirectoryListing> fetchFiles({String path = ''}) async {
    if (pending != null) return pending!.future;
    return listing;
  }
}

void main() {
  test('legacy or invalid capacity never prevents listing files', () {
    for (final disk in [
      null,
      'unknown',
      {'total_bytes': 0, 'used_bytes': 0, 'available_bytes': 0},
      {'total_bytes': 5, 'used_bytes': 6, 'available_bytes': 0},
      {'total_bytes': 5, 'used_bytes': 4, 'available_bytes': 3},
      {'total_bytes': 5, 'used_bytes': -4, 'available_bytes': 3},
    ]) {
      final listing = FileDirectoryListing.fromJson({
        if (disk != null) 'disk_usage': disk,
        'entries': [
          {'name': 'movie.mp4'},
        ],
      });
      expect(listing.diskUsage, isNull);
      expect(listing.entries.single.name, 'movie.mp4');
    }
  });

  testWidgets('local and peer receive mounts query their own directory', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final state = AppState(customApi: _LibraryApi());
    addTearDown(state.dispose);
    final parent = Directory.systemTemp.createTempSync('media_usage_');
    addTearDown(() => parent.deleteSync(recursive: true));
    const channel = MethodChannel('com.linsion.m3u8_client/native_utils');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        theme: VideoPlatformTheme.buildTheme(),
        home: Scaffold(body: MediaLibraryScreen(appState: state)),
      ),
    );
    await tester.pumpAndSettle();
    for (final (id, label, used) in [
      ('builtin_local', '本机磁盘', 100),
      ('builtin_peer_receive', '接收目录磁盘', 200),
    ]) {
      final dir = Directory('${parent.path}/$id')..createSync();
      late Completer<String> query;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'getDiskUsage') return null;
        query.complete(call.arguments['path'] as String);
        return {
          'total_bytes': 1 << 40,
          'used_bytes': used << 30,
          'available_bytes': (1024 - used) << 30,
        };
      });
      final queried = await tester.runAsync(() async {
        query = Completer<String>();
        state.openLocalDirectoryInMediaLibrary(dir.path, mountId: id);
        return query.future.timeout(const Duration(seconds: 3));
      });
      expect(queried, dir.path);
      await tester.pumpAndSettle();
      expect(find.text(label), findsOneWidget);
      expect(find.text('已用 $used.00 GB'), findsOneWidget);
      expect(find.text('服务器磁盘'), findsNothing);
    }
  });

  for (final width in [360.0, 1280.0]) {
    testWidgets(
      'server disk on ${width}px, refresh, legacy and switch mounts',
      (tester) async {
        await tester.binding.setSurfaceSize(Size(width, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        SharedPreferences.setMockInitialValues({});
        final api = _LibraryApi();
        final state = AppState(customApi: api);
        addTearDown(state.dispose);
        await tester.pumpWidget(
          MaterialApp(
            theme: VideoPlatformTheme.buildTheme(),
            home: Scaffold(body: MediaLibraryScreen(appState: state)),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('已用 256.00 GB'), findsOneWidget);
        expect(find.text('总容量 1.00 TB'), findsOneWidget);
        expect(find.text('可用 764.00 GB'), findsOneWidget);
        expect(find.text('25.0%'), findsOneWidget);
        final meter = find.descendant(
          of: find.byKey(const ValueKey('server_disk_usage')),
          matching: find.byType(LinearProgressIndicator),
        );
        expect(tester.widget<LinearProgressIndicator>(meter).value, 0.25);

        api.listing = _listing(512);
        await tester.tap(find.byTooltip('刷新目录'));
        await tester.pumpAndSettle();
        expect(find.text('50.0%'), findsOneWidget);
        final stale = api.pending = Completer<FileDirectoryListing>();
        await tester.tap(find.byTooltip('刷新目录'));
        await tester.pump();
        api.pending = null;
        api.updateConfig(const ServerConfig(baseUrl: 'http://two.test'));
        api.listing = _listing(768);
        state.notifyListeners();
        await tester.pumpAndSettle();
        stale.complete(_listing(128));
        await tester.pumpAndSettle();
        expect(find.text('75.0%'), findsOneWidget);
        expect(find.text('12.5%'), findsNothing);

        api.listing = FileDirectoryListing.fromJson({'entries': []});
        await tester.tap(find.byTooltip('刷新目录'));
        await tester.pumpAndSettle();
        expect(find.text('服务器磁盘'), findsNothing);
        api.listing = _listing(64);
        await tester.tap(find.byTooltip('刷新目录'));
        await tester.pumpAndSettle();
        expect(find.text('服务器磁盘'), findsOneWidget);
        await tester.tap(find.text('115 网盘直连'));
        await tester.pump();
        expect(find.text('服务器磁盘'), findsNothing);
      },
    );
  }
}
