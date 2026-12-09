import 'package:app/src/aztec/passport_link.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:url_launcher/url_launcher.dart';

const _link = 'https://zkpassport.id/r?d=poll.theinterfold.com&t=abc';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/passport_link');

  void answer(bool Function(Map<Object?, Object?> args) handler) =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            channel,
            (call) async => handler(call.arguments as Map<Object?, Object?>),
          );

  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );

  test(
    'Android opens the ZKPassport app by package before anything else',
    () async {
      final urls = <String>[];
      answer((args) {
        expect(args['package'], zkPassportAndroidPackage);
        urls.add(args['url'] as String);
        return true;
      });
      final launches = <LaunchMode>[];
      final result = await PassportLauncher(
        channel: channel,
        android: true,
        launch: (uri, mode) async {
          launches.add(mode);
          return true;
        },
      ).open(_link);
      expect(result, PassportLaunch.app);
      expect(urls, [_link]);
      expect(launches, isEmpty);
    },
  );

  test('Android tries the verify host when the app takes only that', () async {
    final urls = <String>[];
    answer((args) {
      urls.add(args['url'] as String);
      return (args['url'] as String).startsWith(
        'https://verify.zkpassport.id/',
      );
    });
    final result = await PassportLauncher(
      channel: channel,
      android: true,
      launch: (uri, mode) async => false,
    ).open(_link);
    expect(result, PassportLaunch.appViaVerifyHost);
    expect(urls, [
      _link,
      'https://verify.zkpassport.id/r?d=poll.theinterfold.com&t=abc',
    ]);
  });

  test(
    'Android without the app: a non-browser app first, the browser last',
    () async {
      answer((_) => false);
      final modes = <LaunchMode>[];
      final result = await PassportLauncher(
        channel: channel,
        android: true,
        launch: (uri, mode) async {
          modes.add(mode);
          return mode == LaunchMode.externalApplication;
        },
      ).open(_link);
      expect(result, PassportLaunch.browser);
      expect(modes, [
        LaunchMode.externalNonBrowserApplication,
        LaunchMode.externalApplication,
      ]);
    },
  );

  test('Android: a launch that throws counts as not opened', () async {
    answer((_) => false);
    final result = await PassportLauncher(
      channel: channel,
      android: true,
      launch: (uri, mode) async => throw PlatformException(code: 'x'),
    ).open(_link);
    expect(result, PassportLaunch.failed);
  });

  test('without the platform channel (tests, desktop) the app falls back to the launcher', () async {
    final result = await PassportLauncher(
      channel: const MethodChannel('nobody'),
      android: true,
      launch: (uri, mode) async =>
          mode == LaunchMode.externalNonBrowserApplication,
    ).open(_link);
    expect(result, PassportLaunch.nonBrowserApp);
  });

  test('iOS opens the universal link as before', () async {
    final modes = <LaunchMode>[];
    final result = await PassportLauncher(
      channel: channel,
      android: false,
      launch: (uri, mode) async {
        modes.add(mode);
        expect(uri.toString(), _link);
        return true;
      },
    ).open(_link);
    expect(result, PassportLaunch.app);
    expect(modes, [LaunchMode.externalApplication]);
  });
}
