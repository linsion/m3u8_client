import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/services/proxy_routing_service.dart';

void main() {
  final loopback = InternetAddress.loopbackIPv4;

  test('unwrapEmbeddedDirectStreamUrl unwraps query, base64, fragment and nested stream URLs', () {
    final res1 = ApiClient.unwrapEmbeddedDirectStreamUrl(
      'https://jx.example.com/player/?url=https%3A%2F%2Fcdn.example.com%2Fvideo%2Findex.m3u8%3Ftoken%3D1',
      const {},
    );
    expect(res1.url, 'https://cdn.example.com/video/index.m3u8?token=1');
    expect(res1.headers['Referer'], 'https://jx.example.com/');

    final b64Url = base64.encode(utf8.encode('https://v.example.com/live/1.m3u8'));
    final res2 = ApiClient.unwrapEmbeddedDirectStreamUrl(
      'https://parse.example.com/dp.php?vid=$b64Url',
      const {},
    );
    expect(res2.url, 'https://v.example.com/live/1.m3u8');

    final res3 = ApiClient.unwrapEmbeddedDirectStreamUrl(
      'https://player.example.com/index.html#url=https://stream.example.com/ep1.mp4@User-Agent=CustomUA',
      const {},
    );
    expect(res3.url, 'https://stream.example.com/ep1.mp4');
    expect(res3.headers['User-Agent'], 'CustomUA');
  });

  test('tryDecryptMacCmsPlayerAaaaUrl handles encrypt 0/1/2, share var main, and atob', () {
    const htmlEnc0 = '''
      <script type="text/javascript">
      var player_aaaa={"flag":"play","encrypt":0,"url":"https:\\/\\/cdn.example.com\\/2025\\/index.m3u8"};
      </script>
    ''';
    expect(
      ApiClient.tryDecryptMacCmsPlayerAaaaUrl(htmlEnc0),
      'https://cdn.example.com/2025/index.m3u8',
    );

    final rawTarget = 'https://vod.example.com/stream/ep02.m3u8?sign=abc';
    final enc2 = base64.encode(utf8.encode(Uri.encodeComponent(rawTarget)));
    final htmlEnc2 = '<script>var player_aaaa = {"encrypt": 2, "url": "$enc2"};</script>';
    expect(
      ApiClient.tryDecryptMacCmsPlayerAaaaUrl(htmlEnc2),
      rawTarget,
    );

    const shareHtml = '''
      <!DOCTYPE html>
      <html>
      <script>
        var main = "/20250215/98765_abc/index.m3u8?token=99";
      </script>
      </html>
    ''';
    expect(
      ApiClient.tryDecryptMacCmsPlayerAaaaUrl(
        shareHtml,
        baseUri: Uri.parse('https://share.ffzy.example.com/share/abcdef123'),
      ),
      'https://share.ffzy.example.com/20250215/98765_abc/index.m3u8?token=99',
    );

    final atobB64 = base64.encode(utf8.encode('/ppvod/stream99.m3u8'));
    final atobHtml = '<script>const play = atob("$atobB64");</script>';
    expect(
      ApiClient.tryDecryptMacCmsPlayerAaaaUrl(
        atobHtml,
        baseUri: Uri.parse('https://play.lzzy.example.com/share/xyz'),
      ),
      'https://play.lzzy.example.com/ppvod/stream99.m3u8',
    );
  });

  test('VodDetail.parsePlayGroups prioritizes direct m3u8 lines over share HTML lines', () {
    final groups = VodDetail.parsePlayGroups(
      'feifan,ffm3u8',
      r'第1集$https://ffzy.example.com/share/11111$$$第1集$https://ffzy.example.com/2025/1/index.m3u8',
    );
    expect(groups.length, 2);
    expect(groups.first.name, 'ffm3u8');
    expect(groups.first.episodes.first.rawUrl, 'https://ffzy.example.com/2025/1/index.m3u8');
    expect(groups.last.name, 'feifan');
  });

  test('resolveVodPlayback races client-side sniffer against slow backend /api/vod/play', () async {
    final origin = await HttpServer.bind(loopback, 0);
    addTearDown(() => origin.close(force: true));

    origin.listen((req) async {
      if (req.uri.path == '/api/vod/play') {
        // Simulate a slow/stalled backend server (e.g. 4 seconds)
        await Future<void>.delayed(const Duration(seconds: 4));
        req.response.statusCode = HttpStatus.gatewayTimeout;
        await req.response.close();
        return;
      }
      if (req.uri.path == '/share/ep1') {
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType.html;
        req.response.write('''
          <!DOCTYPE html>
          <html><script>
            var main = "/2025/ep1/index.m3u8?sign=fast";
          </script></html>
        ''');
        await req.response.close();
        return;
      }
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
    });

    final api = ApiClient(
      ServerConfig(
        baseUrl: 'http://127.0.0.1:${origin.port}',
        secret: '',
        preferDirectPlayback: true,
      ),
    );

    const tvboxSource = VodSource(
      id: 'tvbox_0_1',
      name: '测试TVBox源',
      api: 'csp_Test',
      isTvBox: true,
      tvboxType: 3,
      tvboxSiteIndex: 1,
      tvboxSourceIndex: 0,
    );

    final sw = Stopwatch()..start();
    final resolved = await api.resolveVodPlayback(
      tvboxSource,
      playGroup: 'feifan',
      episodeUrl: 'http://127.0.0.1:${origin.port}/share/ep1',
    );
    sw.stop();

    expect(
      resolved.directUrl,
      'http://127.0.0.1:${origin.port}/2025/ep1/index.m3u8?sign=fast',
    );
    expect(sw.elapsedMilliseconds, lessThan(2000));
  });

  test('LocalProxyTunnelBridge unwraps HTML /share/ var main response into #EXTM3U playlist', () async {
    final origin = await HttpServer.bind(loopback, 0);
    addTearDown(() => origin.close(force: true));

    origin.listen((req) async {
      if (req.uri.path == '/share/wrap') {
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType.html;
        req.response.write('''
          <!DOCTYPE html>
          <html><script>
            var main = "/real/playlist.m3u8";
          </script></html>
        ''');
        await req.response.close();
        return;
      }
      if (req.uri.path == '/real/playlist.m3u8') {
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set('content-type', 'application/vnd.apple.mpegurl');
        req.response.write(
          '#EXTM3U\n'
          '#EXT-X-VERSION:3\n'
          '#EXT-X-TARGETDURATION:10\n'
          '#EXTINF:10.0,\n'
          'seg0.ts\n'
          '#EXT-X-ENDLIST\n',
        );
        await req.response.close();
        return;
      }
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
    });

    final bridge = LocalProxyTunnelBridge(resolveDefaultNode: () => null);
    addTearDown(bridge.stop);
    await bridge.ensureStarted();

    final relayUrl = bridge.buildStreamRelayUrl(
      targetUrl: 'http://127.0.0.1:${origin.port}/share/wrap',
      forceDirect: true,
    );

    final hc = HttpClient();
    addTearDown(() => hc.close(force: true));
    final req = await hc.getUrl(Uri.parse(relayUrl));
    final resp = await req.close();
    final body = await utf8.decoder.bind(resp).join();

    expect(resp.statusCode, HttpStatus.ok);
    expect(body, contains('#EXTM3U'));
    expect(body, contains('/__m3u8_proxy__/'));
  });
}
