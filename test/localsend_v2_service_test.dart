import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/services/localsend_v2_service.dart';
import 'package:m3u8_client/services/peer_mesh_service.dart';

void main() {
  group('LocalSend v2 TLS & Path Sanitization', () {
    test('generates valid EC P-256 X.509 v3 cert accepted by SecurityContext', () {
      final identity = LocalSendTlsIdentity.generate();
      expect(identity.certPem, contains('BEGIN CERTIFICATE'));
      expect(identity.privateKeyPem, contains('BEGIN PRIVATE KEY'));
      expect(identity.fingerprint, hasLength(64));
      expect(
        matchesLocalSendCertFingerprint(identity.fingerprint, identity.certDer),
        isTrue,
      );
      expect(
        matchesLocalSendCertFingerprint('deadbeef', identity.certDer),
        isFalse,
      );
      // Verifies Dart TLS stack parses both cert & PKCS#8 key PEM cleanly.
      final ctx = identity.createServerSecurityContext();
      expect(ctx, isNotNull);
    });

    test('sanitizes incoming relative paths and blocks traversal', () {
      final nested = sanitizeLocalSendRelativePath('相册/2024/00001.webp');
      expect(nested.dirs, ['相册', '2024']);
      expect(nested.fileName, '00001.webp');

      final traversal = sanitizeLocalSendRelativePath('../../escape.txt');
      expect(traversal.dirs, isEmpty);
      expect(traversal.fileName, 'escape.txt');

      final winDrive = sanitizeLocalSendRelativePath(r'C:\Windows\note.txt');
      expect(winDrive.dirs, ['Windows']);
      expect(winDrive.fileName, 'note.txt');
    });
  });

  group('LocalSend v2 End-to-End HTTPS Protocol', () {
    late Directory recvDir;
    late Directory sendDir;
    late LocalSendV2Service receiver;
    late LocalSendV2Service sender;

    setUp(() async {
      recvDir = await Directory.systemTemp.createTemp('ls_recv_');
      sendDir = await Directory.systemTemp.createTemp('ls_send_');

      receiver = LocalSendV2Service(
        alias: 'TestReceiver',
        deviceModel: 'macOS',
        deviceType: 'desktop',
        resolveReceiveDir: () async => recvDir,
      );
      sender = LocalSendV2Service(
        alias: 'TestSender',
        deviceModel: 'Windows',
        deviceType: 'desktop',
        resolveReceiveDir: () async => sendDir,
      );

      final recvOk = await receiver.start(
        port: 0,
        enableMulticast: false,
        preferHttps: true,
        bindAddress: InternetAddress.loopbackIPv4,
        identityOverride: LocalSendTlsIdentity.generate(),
      );
      final sendOk = await sender.start(
        port: 0,
        enableMulticast: false,
        preferHttps: true,
        bindAddress: InternetAddress.loopbackIPv4,
        identityOverride: LocalSendTlsIdentity.generate(),
      );
      expect(recvOk, isTrue, reason: receiver.lastError);
      expect(sendOk, isTrue, reason: sender.lastError);
      expect(receiver.isHttps, isTrue);
      expect(sender.isHttps, isTrue);
    });

    tearDown(() async {
      await sender.stop();
      await receiver.stop();
      if (recvDir.existsSync()) await recvDir.delete(recursive: true);
      if (sendDir.existsSync()) await sendDir.delete(recursive: true);
    });

    test('probes over HTTPS, transfers file with cert pinning & handles duplicates', () async {
      final peer = await sender.probeAndRegisterPeer(
        '127.0.0.1',
        port: receiver.port,
        preferHttps: true,
      );
      expect(peer, isNotNull);
      expect(peer!.alias, 'TestReceiver');
      expect(peer.https, isTrue);
      expect(peer.fingerprint, receiver.fingerprint);

      final payload = Uint8List.fromList(
        List.generate(200 * 1024, (i) => i % 251),
      );
      final srcFile = File('${sendDir.path}${Platform.pathSeparator}video_clip.bin');
      await srcFile.writeAsBytes(payload, flush: true);

      final askCompleter = Completer<LocalSendIncomingRequest>();
      receiver.onIncomingRequest = (req) {
        if (!askCompleter.isCompleted) askCompleter.complete(req);
        receiver.respondIncomingRequest(req.requestId, accept: true);
      };

      final res = await sender.sendFiles(
        peer: peer,
        files: [
          LocalSendOutgoingFile(
            fileName: 'video_clip.bin',
            localFilePath: srcFile.path,
            size: payload.length,
          ),
        ],
      );
      expect(res.ok, isTrue, reason: res.error);
      expect(res.bytesTransferred, payload.length);

      final asked = await askCompleter.future.timeout(const Duration(seconds: 5));
      expect(asked.senderName, 'TestSender');

      final saved = File('${recvDir.path}${Platform.pathSeparator}video_clip.bin');
      expect(saved.existsSync(), isTrue);
      expect(await saved.readAsBytes(), payload);

      // Sending same filename again creates `video_clip (1).bin`
      receiver.updateProfile(autoAccept: true);
      final res2 = await sender.sendFiles(
        peer: peer,
        files: [
          LocalSendOutgoingFile(
            fileName: 'video_clip.bin',
            localFilePath: srcFile.path,
            size: payload.length,
          ),
        ],
      );
      expect(res2.ok, isTrue);
      expect(
        File('${recvDir.path}${Platform.pathSeparator}video_clip (1).bin').existsSync(),
        isTrue,
      );
    });

    test('rejects transfer when user declines or TLS fingerprint mismatches', () async {
      final peer = await sender.probeAndRegisterPeer(
        '127.0.0.1',
        port: receiver.port,
        preferHttps: true,
      );
      expect(peer, isNotNull);

      receiver.onIncomingRequest = (req) {
        receiver.respondIncomingRequest(req.requestId, accept: false);
      };

      final declinedRes = await sender.sendFiles(
        peer: peer!,
        files: [
          LocalSendOutgoingFile(
            fileName: 'note.txt',
            rawBytes: Uint8List.fromList(utf8.encode('hello')),
            size: 5,
          ),
        ],
      );
      expect(declinedRes.ok, isFalse);
      expect(declinedRes.declined, isTrue);

      // Tampered fingerprint must fail TLS verification
      receiver.updateProfile(autoAccept: true);
      final spoofed = LocalSendPeer(
        id: peer.id,
        fingerprint: '0' * 64,
        alias: peer.alias,
        deviceModel: peer.deviceModel,
        deviceType: peer.deviceType,
        host: peer.host,
        port: peer.port,
        https: true,
        lastSeenAt: DateTime.now(),
      );
      final mismatchRes = await sender.sendFiles(
        peer: spoofed,
        files: [
          LocalSendOutgoingFile(
            fileName: 'note.txt',
            rawBytes: Uint8List.fromList(utf8.encode('hello')),
            size: 5,
          ),
        ],
      );
      expect(mismatchRes.ok, isFalse);
    });

    test('handles zero-byte batch and rejects bad SHA-256 on nested folder', () async {
      receiver.updateProfile(autoAccept: true);
      final client = HttpClient();
      client.findProxy = (_) => 'DIRECT';
      client.badCertificateCallback =
          (cert, _, __) =>
              matchesLocalSendCertFingerprint(receiver.fingerprint, cert.der);
      try {
        final uri = Uri.parse(
          'https://127.0.0.1:${receiver.port}${kLocalSendApiV2}prepare-upload',
        );
        final req = await client.postUrl(uri);
        req.headers.contentType = ContentType.json;
        req.write(
          jsonEncode({
            'info': sender.buildDeviceInfo(includePort: true),
            'files': {
              'f1': {
                'fileName': 'docs/sub/empty.txt',
                'size': 0,
                'sha256': sha256.convert(const <int>[]).toString(),
              },
              'f2': {'fileName': '../../escape.txt', 'size': 0},
            },
          }),
        );
        final resp = await req.close();
        await resp.drain<void>();
        expect(resp.statusCode, HttpStatus.noContent);
        expect(
          File(
            '${recvDir.path}${Platform.pathSeparator}docs${Platform.pathSeparator}sub${Platform.pathSeparator}empty.txt',
          ).existsSync(),
          isTrue,
        );
        expect(
          File('${recvDir.path}${Platform.pathSeparator}escape.txt').existsSync(),
          isTrue,
        );

        // Bad SHA-256 must return 422
        final req2 = await client.postUrl(uri);
        req2.headers.contentType = ContentType.json;
        req2.write(
          jsonEncode({
            'info': sender.buildDeviceInfo(includePort: true),
            'files': {
              'f1': {
                'fileName': 'bad.txt',
                'size': 0,
                'sha256': 'f' * 64,
              },
            },
          }),
        );
        final resp2 = await req2.close();
        await resp2.drain<void>();
        expect(resp2.statusCode, 422);
      } finally {
        client.close(force: true);
      }
    });

    test('PeerMeshService routes LocalSend peer transfers seamlessly', () async {
      receiver.updateProfile(autoAccept: true);
      final mesh = PeerMeshService.instance;
      mesh.attachLocalSendServiceForTesting(sender);

      final discovered = await mesh.probeLocalSendPeer(
        '127.0.0.1',
        port: receiver.port,
      );
      expect(discovered, isNotNull);
      expect(discovered!.isLocalSendPeer, isTrue);
      expect(discovered.connectionModeLabel, 'LocalSend 互传');

      final content = Uint8List.fromList(utf8.encode('hello from PeerMesh via LocalSend!'));
      final task = await mesh.sendFileToPeer(
        peer: discovered,
        fileName: 'bridge_test.txt',
        rawBytes: content,
      );
      expect(task.status, 'completed', reason: task.error);
      expect(task.transferredBytes, content.length);

      final saved = File('${recvDir.path}${Platform.pathSeparator}bridge_test.txt');
      expect(saved.existsSync(), isTrue);
      expect(await saved.readAsBytes(), content);

      mesh.removePeerForTesting(discovered.deviceId);
    });
  });
}
