import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// The first (2^21 + 1) points of Aztec's SRS, downloaded once into the app's storage. Returns the
/// path of the `.dat` file that `initSrs` reads.
Future<String> ensureSrs({void Function(String message)? onStatus}) async {
  final dir = await getApplicationSupportDirectory();
  final file = File('${dir.path}/srs-g1.dat');
  const bytes = ((1 << 21) + 1) * 64;
  if (await file.exists() && await file.length() == bytes) return file.path;
  onStatus?.call('Downloading the SRS (128 MiB, once)…');
  final client = HttpClient();
  try {
    final request = await client.getUrl(Uri.parse('https://crs.aztec.network/g1.dat'));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${bytes - 1}');
    final response = await request.close();
    if (response.statusCode != 206 && response.statusCode != 200) {
      throw HttpException('SRS download failed: HTTP ${response.statusCode}');
    }
    final partial = File('${file.path}.part');
    final sink = partial.openWrite();
    var received = 0;
    await for (final chunk in response) {
      received += chunk.length;
      if (received > bytes) {
        sink.add(chunk.sublist(0, chunk.length - (received - bytes)));
        break;
      }
      sink.add(chunk);
    }
    await sink.close();
    if (await partial.length() != bytes) {
      await partial.delete();
      throw const HttpException('SRS download incomplete; run again');
    }
    await partial.rename(file.path);
  } finally {
    client.close();
  }
  return file.path;
}
