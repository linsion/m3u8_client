import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/local_115_direct_service.dart';
import 'package:m3u8_client/services/remote_storage_service.dart';
import 'package:m3u8_client/services/smb_client_service.dart';

void main() {
  test(
    '115 account quota handles nested sizes without mistaking counts for bytes',
    () {
      final quota = Local115DirectService.parse115Usage({
        'state': true,
        'data': {
          'space_info': {
            'all_total': {'size': '1099511627776'},
            'all_use': {'size': 1073741824.0},
            'all_remain': {'size': 1098437885952},
          },
        },
      });
      expect(quota!.summary, '已用 1.00 GB / 1.00 TB');
      expect(quota.availableBytes, 1098437885952);
      expect(Local115DirectService.parse115Usage({'state': false}), isNull);
      expect(StorageUsage.fromQuota(used: -1, available: 100), isNull);
      expect(StorageUsage.fromQuota(used: 0, available: 0), isNull);
      expect(StorageUsage.fromQuota(total: 100, used: 100)!.availableBytes, 0);
    },
  );

  test('SMB filesystem size uses allocation units and validates offsets', () {
    final data =
        ByteData(96)
          ..setUint16(66, 72, Endian.little)
          ..setUint32(68, 24, Endian.little)
          ..setInt64(72, 2000000, Endian.little)
          ..setInt64(80, 500000, Endian.little)
          ..setUint32(88, 8, Endian.little)
          ..setUint32(92, 512, Endian.little);
    final packet = data.buffer.asUint8List();
    final volume = SmbClientService.parseVolumeSize(packet)!;
    expect(volume.totalBytes, 8192000000);
    expect(volume.usedBytes, 6144000000);
    expect(volume.availableBytes, 2048000000);
    data.setUint16(66, 84, Endian.little);
    expect(SmbClientService.parseVolumeSize(packet), isNull);
    expect(SmbClientService.parseVolumeSize(Uint8List(8)), isNull);
  });

  test(
    'OpenList mount details and WebDAV quota for the current collection',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      const details = {
        'total_space': 1000,
        'used_space': 300,
        'free_space': 700,
      };
      final requests = <String>[];
      server.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        final response = request.response;
        if (request.method == 'PROPFIND') {
          requests.add('${request.uri.path}:${request.headers.value('Depth')}');
          expect(body, contains('quota-used-bytes'));
          expect(body, contains('quota-available-bytes'));
          response.statusCode = 207;
          response.write('''<D:multistatus xmlns:D="DAV:"><D:response>
        <D:href>/media/</D:href>
        <D:propstat><D:prop><D:quota-used-bytes>999</D:quota-used-bytes></D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat>
        <D:propstat><D:prop><D:quota-used-bytes>45</D:quota-used-bytes><D:quota-available-bytes>55</D:quota-available-bytes></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
        </D:response></D:multistatus>''');
        } else {
          final path = jsonDecode(body)['path'];
          requests.add('${request.uri.path}:$path');
          response.write(
            jsonEncode({
              'code': 200,
              'data': {
                if (request.uri.path == '/api/fs/list') ...{
                  'total': 2,
                  'content': [
                    {'name': 'drive', 'is_dir': true, 'mount_details': details},
                    {'name': 'folder', 'is_dir': true, 'size': 10},
                  ],
                },
                if (path == '/drive') 'mount_details': details,
                if (path == '/drive/nested')
                  'mount_details': {'total_space': 800, 'free_space': 500},
              },
            }),
          );
        }
        await response.close();
      });
      final base = 'http://127.0.0.1:${server.port}';
      final remote = RemoteStorageService.instance;
      final alist = StorageMount(
        id: 'alist-test',
        name: 'OpenList',
        kind: StorageSourceKind.alist,
        baseUrl: base,
      );
      final root = await remote.listAlistDirectory(alist, '/');
      expect(root.diskUsage, isNull);
      expect(root.entries.first.mountUsage!.usedBytes, 300);
      expect(root.entries.last.mountUsage, isNull);
      final usage = await remote.fetchAlistUsage(alist, '/drive/movies');
      expect(usage!.availableBytes, 700);
      final nested = await remote.fetchAlistUsage(
        alist,
        '/drive/nested/movies',
      );
      expect(nested!.availableBytes, 500);
      final scoped = StorageMount(
        id: 'scoped',
        name: 'scoped',
        kind: StorageSourceKind.alist,
        baseUrl: base,
        rootPath: '/drive/limited',
      );
      expect(
        await remote.fetchAlistUsage(scoped, '/drive/limited/videos'),
        isNull,
      );
      final dav = StorageMount(
        id: 'dav-test',
        name: 'WebDAV',
        kind: StorageSourceKind.webdav,
        baseUrl: base,
      );
      final quota = await remote.fetchWebdavUsage(dav, '/media');
      expect(quota!.totalBytes, 100);
      expect(quota.usedBytes, 45);
      expect(requests, [
        '/api/fs/list:/',
        '/api/fs/get:/drive/movies',
        '/api/fs/get:/drive',
        '/api/fs/get:/drive/nested/movies',
        '/api/fs/get:/drive/nested',
        '/api/fs/get:/drive/limited/videos',
        '/api/fs/get:/drive/limited',
        '/media/:0',
      ]);
    },
  );
}
