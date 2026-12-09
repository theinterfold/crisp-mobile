import 'dart:io';

import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

/// The ZKPassport app's Android package. Its Digital Asset Links file (`https://zkpassport.id/.well-known/assetlinks.json`, and the one of
/// `verify.zkpassport.id`) names it for both hosts.
const zkPassportAndroidPackage = 'app.zkpassport.zkpassport';

/// The hosts a ZKPassport request link may carry. The SDK builds `https://zkpassport.id/r?...`, which the site redirects to
/// `https://verify.zkpassport.id/r?...`; the app is verified for both.
const _requestHosts = ['zkpassport.id', 'verify.zkpassport.id'];

/// How a ZKPassport request link was opened, for the trace.
enum PassportLaunch { app, appViaVerifyHost, nonBrowserApp, browser, failed }

/// Opens a ZKPassport request link in the ZKPassport app, and in the browser only when the app cannot take it.
///
/// On Android an https link opens an app only when the link is verified for it, and a link launched the usual way can end in a browser or
/// Custom Tab, which shows the web page ("Get ZKPassport", "I already have the app") even when the app is installed. So Android tries, in order:
/// 1. an explicit intent to the ZKPassport app's package with the link (this needs no link verification and no browser in between);
/// 2. the same with the link's `verify.zkpassport.id` form, in case the app registered only that host;
/// 3. any app but a browser that handles the link (`LaunchMode.externalNonBrowserApplication`);
/// 4. the browser, which shows the page that explains how to get the app.
/// iOS opens the universal link as before.
class PassportLauncher {
  PassportLauncher({
    MethodChannel? channel,
    bool? android,
    Future<bool> Function(Uri, LaunchMode)? launch,
    void Function(String)? trace,
  }) : _channel =
           channel ??
           const MethodChannel('com.theinterfold.crisp/passport_link'),
       _android = android ?? Platform.isAndroid,
       _launch = launch ?? ((uri, mode) => launchUrl(uri, mode: mode)),
       // ignore: prefer_initializing_formals
       _trace = trace;

  final MethodChannel _channel;
  final bool _android;
  final Future<bool> Function(Uri, LaunchMode) _launch;
  final void Function(String)? _trace;

  Future<PassportLaunch> open(String link) async {
    final uri = Uri.parse(link);
    if (!_android) {
      final opened = await _guarded(() => _launch(uri, LaunchMode.externalApplication));
      return opened ? PassportLaunch.app : PassportLaunch.failed;
    }

    final forms = <(Uri, PassportLaunch)>[
      (uri, PassportLaunch.app),
      if (_requestHosts.contains(uri.host))
        for (final host in _requestHosts.where((h) => h != uri.host))
          (uri.replace(host: host), PassportLaunch.appViaVerifyHost),
    ];
    for (final (form, result) in forms) {
      if (await _openInPackage(form)) {
        _trace?.call('passport: opened in the ZKPassport app (${form.host})');
        return result;
      }
    }
    if (await _guarded(
      () => _launch(uri, LaunchMode.externalNonBrowserApplication),
    )) {
      _trace?.call('passport: opened in an app that is not a browser');
      return PassportLaunch.nonBrowserApp;
    }
    if (await _guarded(() => _launch(uri, LaunchMode.externalApplication))) {
      _trace?.call(
        'passport: the ZKPassport app did not take the link; opened in the browser',
      );
      return PassportLaunch.browser;
    }
    _trace?.call('passport: nothing could open the link');
    return PassportLaunch.failed;
  }

  Future<bool> _openInPackage(Uri uri) async {
    try {
      return (await _channel.invokeMethod<bool>('openInPackage', {
            'url': uri.toString(),
            'package': zkPassportAndroidPackage,
          })) ??
          false;
    } on MissingPluginException {
      return false;
    } catch (error) {
      _trace?.call('passport: the explicit launch failed: $error');
      return false;
    }
  }

  Future<bool> _guarded(Future<bool> Function() launch) async {
    try {
      return await launch();
    } catch (_) {
      return false;
    }
  }
}
