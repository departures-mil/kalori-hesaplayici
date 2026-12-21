import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;

import 'package:kalori_hesaplayici/core/app_info.dart';
import 'package:kalori_hesaplayici/services/update_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('doğrulanmış yeni APK çevrimdışı kalır ve yeniden indirilmez', () async {
    final directory =
        await Directory.systemTemp.createTemp('kalori-update-test');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    messenger.setMockMethodCallHandler(channel, (_) async => directory.path);
    addTearDown(() async {
      messenger.setMockMethodCallHandler(channel, null);
      await directory.delete(recursive: true);
    });

    final version = '${int.parse(kAppVersion.split('.').first) + 1}.0.0';
    final data = utf8.encode('test APK');
    final updates = await Directory(p.join(directory.path, 'updates')).create();
    final apk = await File(p.join(updates.path, 'kalori-$version.apk'))
        .writeAsBytes(data);
    final plan = UpdatePlan(
      version,
      const {'tr': 'Test'},
      UpdateAsset('KaloriHesaplayici-v$version.apk', data.length,
          sha256.convert(data).toString()),
      null,
    );

    final reused = await http.runWithClient(
      () => UpdateService.obtain(plan, (_) {}),
      () => MockClient(
          (_) => throw StateError('Yerel APK yeniden indirilmemeli.')),
    );
    expect(reused.path, apk.path);
    await UpdateService.cleanup();
    expect(apk.existsSync(), isTrue);

    Future<UpdatePlan?> checkOffline() => http.runWithClient(
          UpdateService.check,
          () => MockClient((_) => throw const SocketException('offline')),
        );
    expect((await checkOffline())?.version, version);
    await apk.writeAsString('changed!');
    await expectLater(checkOffline(), throwsA(isA<SocketException>()));
  });
}
